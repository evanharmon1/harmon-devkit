#!/usr/bin/env python3
"""Validate the .devflow.toml schema-fixture corpus against .devflow.schema.json.

harmon-devkit#2260. Each case in cases.json names a base policy, JSON-pointer
edits to apply to it, and the verdict the schema must give. Schema fixtures
only: no policy reader resolves these files (reader behaviour is #2261 on).

The validator is a port of harmon-init's offline `validate_schema`
(scripts/test-devflow-config.sh at harmon-init
d8a0eb16e50264c3e713cd2b7e50ddb4d93edd2a), the stdlib validator that already
checks this schema upstream. Errors name the instance path so each invalid
case proves why it was rejected.

What the runner checks, and nothing more:

- Keyword names. It evaluates the keywords in SUPPORTED and refuses any other
  keyword, anywhere in the schema: the walk covers every subschema position
  before any fixture runs, so a keyword no fixture reaches is refused too.
- Local references. Every $ref is a local JSON pointer resolved from the
  document root by one resolver (resolve_ref), used by both the walk and
  validate(). A pointer whose target is missing, or is not a schema (an
  object or a boolean), is refused.
- A root-only $id. A $id below the root would change the base URI a Draft
  2020-12 validator resolves $ref against; this runner resolves every $ref
  from the root, so it refuses a nested $id rather than ignore it.
- Finite numbers. Every instance and case schema is checked once, after all
  of a case's edits are applied, for a non-finite number (inf, nan), which
  JSON cannot carry. That refusal, and a malformed `set_toml` document, are a
  runner error (outcome "error"), never a schema verdict.

It does NOT validate keyword VALUES against the Draft 2020-12 metaschema: a
supported keyword with a value the metaschema rejects (a negative minLength,
say) is evaluated as written. Metaschema validity is not this runner's job.

Usage: validate-schema-fixtures.py --repo <repo root>
"""

from __future__ import annotations

import argparse
import copy
import json
import math
import re
import subprocess
import sys
import tomllib
from pathlib import Path

SUPPORTED = {
    "$schema", "$id", "$defs", "$ref", "title", "description", "type", "const", "enum",
    "required", "properties", "additionalProperties", "minProperties", "items", "minItems", "maxItems",
    "uniqueItems", "minLength", "maxLength", "pattern", "minimum", "maximum", "exclusiveMinimum",
    "allOf", "anyOf", "oneOf", "not", "if", "then", "else",
}

# The tables #2260 adds or reshapes. Each needs at least one valid and one
# invalid case, so the corpus cannot quietly lose coverage of one.
NEW_TABLES = {
    "orchestration", "batch", "profile", "rigor.by_risk", "rigor.<level>", "tiers",
    "gates.<name>", "gates.cost", "gates.reuse", "breadth.<level>", "breadth.on_shortfall",
    "rounds.<level>", "stage.lane_pr", "stage.batch_pr", "findings",
}


class Unsupported(RuntimeError):
    """The schema uses a keyword or reference this validator does not evaluate."""


class RunnerError(RuntimeError):
    """The runner refused a case's input before any schema verdict."""


def resolve_ref(ref: str, root, where: str = "#"):
    """The schema a local $ref names, resolved from the document root. The one
    resolver: the keyword walk and validate() both call it, so they cannot
    disagree about a pointer."""
    if not ref.startswith("#/"):
        raise Unsupported(f"non-local schema ref: {ref}")
    target = root
    for part in ref[2:].split("/"):
        part = part.replace("~1", "/").replace("~0", "~")
        if isinstance(target, dict) and part in target:
            target = target[part]
        elif isinstance(target, list) and re.fullmatch(r"0|[1-9][0-9]*", part) and int(part) < len(target):
            target = target[int(part)]
        else:
            raise Unsupported(f"dangling schema ref: {ref} at {where}")
    if not isinstance(target, (dict, bool)):
        raise Unsupported(f"schema ref {ref} at {where} does not name a schema")
    return target


def check_keywords(spec, where="#", root=None, refs=None):
    """Refuse an unsupported keyword, a $ref resolve_ref refuses, or a $id
    below the root anywhere in the schema, reached or not. Each $ref is
    resolved once and never followed, so a recursive schema still terminates
    (its target is walked where it sits)."""
    root = spec if root is None else root
    refs = set() if refs is None else refs
    if isinstance(spec, bool):
        return
    if not isinstance(spec, dict):
        raise Unsupported(f"{where}: a schema must be an object or a boolean")
    unknown = set(spec) - SUPPORTED
    if unknown:
        raise Unsupported(f"unsupported schema keywords: {sorted(unknown)} at {where}")
    if "$id" in spec and where != "#":
        raise Unsupported(f"non-root $id at {where}: every $ref resolves from the root")
    if "$ref" in spec and spec["$ref"] not in refs:
        resolve_ref(spec["$ref"], root, where)
        refs.add(spec["$ref"])
    for key in ("$defs", "properties"):
        for name, sub in spec.get(key, {}).items():
            check_keywords(sub, f"{where}/{key}/{name}", root, refs)
    for key in ("additionalProperties", "items", "not", "if", "then", "else"):
        if key in spec:
            check_keywords(spec[key], f"{where}/{key}", root, refs)
    for key in ("allOf", "anyOf", "oneOf"):
        for i, sub in enumerate(spec.get(key, [])):
            check_keywords(sub, f"{where}/{key}/{i}", root, refs)


def finite(value, where="$"):
    """Refuse a non-finite number (inf, -inf, nan): TOML and Python's JSON
    parser produce them (1e400 overflows to inf), JSON cannot carry them."""
    if isinstance(value, float) and not math.isfinite(value):
        raise RunnerError(f"{where}: non-finite number {value} is not JSON")
    if isinstance(value, dict):
        for key, item in value.items():
            finite(item, f"{where}.{key}")
    elif isinstance(value, list):
        for i, item in enumerate(value):
            finite(item, f"{where}[{i}]")
    return value


def as_json(value, where="$"):
    """The value as JSON carries it, checked once after every edit is applied."""
    try:
        return json.loads(json.dumps(finite(value, where), allow_nan=False))
    except (TypeError, ValueError) as err:
        raise RunnerError(f"{where}: not JSON: {err}") from err


def validate(value, spec, schema, where="$"):
    if isinstance(spec, bool):
        if not spec:
            raise ValueError(f"{where}: not allowed")
        return
    unknown = set(spec) - SUPPORTED
    if unknown:
        raise Unsupported(f"unsupported schema keywords: {sorted(unknown)}")

    def check(v, rule, path=where):
        validate(v, rule, schema, path)

    def matches(rule):
        try:
            check(value, rule)
            return True
        except ValueError:
            return False

    if "$ref" in spec:
        check(value, resolve_ref(spec["$ref"], schema))
    types = {
        "object": isinstance(value, dict),
        "array": isinstance(value, list),
        "string": isinstance(value, str),
        "boolean": isinstance(value, bool),
        "integer": isinstance(value, int) and not isinstance(value, bool),
        "number": isinstance(value, (int, float)) and not isinstance(value, bool),
        "null": value is None,
    }
    if "type" in spec and not types[spec["type"]]:
        raise ValueError(f"{where}: expected {spec['type']}")
    if "const" in spec and value != spec["const"]:
        raise ValueError(f"{where}: const mismatch")
    if "enum" in spec and value not in spec["enum"]:
        raise ValueError(f"{where}: enum mismatch")
    for rule in spec.get("allOf", []):
        check(value, rule)
    if "anyOf" in spec and not any(matches(r) for r in spec["anyOf"]):
        raise ValueError(f"{where}: anyOf")
    if "oneOf" in spec and sum(matches(r) for r in spec["oneOf"]) != 1:
        raise ValueError(f"{where}: oneOf")
    if "not" in spec and matches(spec["not"]):
        raise ValueError(f"{where}: not")
    if "if" in spec:
        check(value, spec.get("then" if matches(spec["if"]) else "else", {}))
    if types["object"]:
        if len(value) < spec.get("minProperties", 0):
            raise ValueError(f"{where}: minProperties")
        for key in spec.get("required", []):
            if key not in value:
                raise ValueError(f"{where}: missing required {key}")
        for key, item in value.items():
            rule = spec.get("properties", {}).get(key, spec.get("additionalProperties", True))
            check(item, rule, f"{where}.{key}")
    if types["array"]:
        if len(value) < spec.get("minItems", 0):
            raise ValueError(f"{where}: minItems")
        if len(value) > spec.get("maxItems", float("inf")):
            raise ValueError(f"{where}: maxItems")
        if spec.get("uniqueItems") and len({json.dumps(v, sort_keys=True) for v in value}) != len(value):
            raise ValueError(f"{where}: uniqueItems")
        for i, item in enumerate(value):
            check(item, spec.get("items", {}), f"{where}[{i}]")
    if types["string"]:
        if not spec.get("minLength", 0) <= len(value) <= spec.get("maxLength", float("inf")):
            raise ValueError(f"{where}: string length")
        if "pattern" in spec:
            pattern = spec["pattern"]
            if r"\p{" in pattern:
                # JSON Schema uses ECMAScript Unicode properties, absent from Python re.
                match = subprocess.check_output(
                    ["node", "-e", """const [pattern, text] = JSON.parse(require('node:fs').readFileSync(0))
                    console.log(new RegExp(pattern, 'u').test(text))"""],
                    input=json.dumps([pattern, value]), text=True).strip() == "true"
            else:
                match = re.search(pattern, value)
            if not match:
                raise ValueError(f"{where}: pattern")
    if types["number"]:
        if not spec.get("minimum", -float("inf")) <= value <= spec.get("maximum", float("inf")):
            raise ValueError(f"{where}: numeric bounds")
        if "exclusiveMinimum" in spec and value <= spec["exclusiveMinimum"]:
            raise ValueError(f"{where}: exclusiveMinimum")


def pointer_parts(pointer: str) -> list[str]:
    if not pointer.startswith("/"):
        raise SystemExit(f"cases.json: JSON pointer must start with '/': {pointer!r}")
    return [p.replace("~1", "/").replace("~0", "~") for p in pointer[1:].split("/")]


def token(node, part: str, pointer: str, append: bool = False):
    """An RFC 6901 reference token: an array index on a list, a key otherwise."""
    if not isinstance(node, list):
        return part
    if append and part == "-":
        return len(node)
    if not re.fullmatch(r"0|[1-9][0-9]*", part):
        raise SystemExit(f"cases.json: {pointer!r}: {part!r} is not an array index")
    return int(part)


def walk(doc, parents: list[str], pointer: str):
    node = doc
    for part in parents:
        node = node[token(node, part, pointer)]
    return node


def apply_edits(doc, case):
    for pointer, value in case.get("set", {}).items():
        *parents, leaf = pointer_parts(pointer)
        node = walk(doc, parents, pointer)
        index = token(node, leaf, pointer, append=True)
        if isinstance(node, list) and index == len(node):
            node.append(value)
        else:
            node[index] = value
    for pointer, text in case.get("set_toml", {}).items():
        *parents, leaf = pointer_parts(pointer)
        node = walk(doc, parents, pointer)
        try:
            node[token(node, leaf, pointer)] = tomllib.loads(text)
        except tomllib.TOMLDecodeError as err:
            raise RunnerError(f"set_toml {pointer}: {err}") from err
    for pointer in case.get("delete", []):
        *parents, leaf = pointer_parts(pointer)
        node = walk(doc, parents, pointer)
        del node[token(node, leaf, pointer)]
    return doc


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    args = parser.parse_args()
    repo = args.repo.resolve()
    here = Path(__file__).resolve().parent
    schema = json.loads((repo / ".devflow.schema.json").read_text())
    corpus = json.loads((here / "cases.json").read_text())
    try:
        bases = {name: tomllib.loads((here / rel).read_text()) for name, rel in corpus["bases"].items()}
    except tomllib.TOMLDecodeError as err:
        print(f"FAIL: base policy: {err}", file=sys.stderr)
        return 1

    # Refuse an unsupported keyword anywhere in the schema before any fixture runs.
    try:
        check_keywords(schema)
    except Unsupported as err:
        print(f"FAIL: .devflow.schema.json: {err}", file=sys.stderr)
        return 1

    failures: list[str] = []
    coverage: dict[str, set[str]] = {}
    for case in corpus["cases"]:
        name, expect = case["name"], case["expect"]
        try:
            # Every edit is applied first; the finite/JSON check then runs once
            # on each result, whichever edit (set, set_toml, schema_set) or
            # base carried the value.
            case_schema = as_json(apply_edits(copy.deepcopy(schema), {"set": case.get("schema_set", {})}), "#")
            doc = as_json(apply_edits(copy.deepcopy(bases[case["base"]]), case))
            check_keywords(case_schema)
            validate(doc, case_schema, case_schema)
            outcome, detail = "valid", ""
        except RunnerError as err:
            outcome, detail = "error", str(err)
        except Unsupported as err:
            outcome, detail = "unsupported", str(err)
        except ValueError as err:
            outcome, detail = "invalid", str(err)
        if outcome != expect:
            failures.append(f"{name}: expected {expect}, got {outcome} {detail}".rstrip())
        elif expect != "valid" and case["error"] not in detail:
            failures.append(f"{name}: rejected for the wrong reason: {detail!r} lacks {case['error']!r}")
        for table in case.get("tables", []):
            coverage.setdefault(table, set()).add(expect)

    for table in sorted(NEW_TABLES):
        missing = {"valid", "invalid"} - coverage.get(table, set())
        if missing:
            failures.append(f"coverage: {table} has no {' or '.join(sorted(missing))} case")

    for failure in failures:
        print(f"FAIL: {failure}", file=sys.stderr)
    if failures:
        return 1
    print(f"devflow schema fixtures OK: {len(corpus['cases'])} cases")
    return 0


if __name__ == "__main__":
    sys.exit(main())
