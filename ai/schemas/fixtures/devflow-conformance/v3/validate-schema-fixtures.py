#!/usr/bin/env python3
"""Validate the .devflow.toml schema-fixture corpus against .devflow.schema.json.

harmon-devkit#2260. Each case in cases.json names a base policy, JSON-pointer
edits to apply to it, and the verdict the schema must give. Schema fixtures
only: no policy reader resolves these files (reader behaviour is #2261 on).

The validator is a port of harmon-init's offline `validate_schema`
(scripts/test-devflow-config.sh at harmon-init
d8a0eb16e50264c3e713cd2b7e50ddb4d93edd2a), the stdlib validator that already
checks this schema upstream. It covers the keywords the schema uses and
refuses any other keyword, so a schema edit cannot pass by using a keyword this
runner would ignore. The refusal walks the whole schema before any fixture is
validated, so a keyword in a position no fixture reaches is refused too, and so
is a local $ref whose target does not exist. A TOML fixture is converted to
JSON refusing non-finite numbers (inf, nan), which JSON cannot carry. Errors
name the instance path so each invalid case proves why it was rejected.

Usage: validate-schema-fixtures.py --repo <repo root>
"""

from __future__ import annotations

import argparse
import copy
import json
import math
import re
import sys
import tomllib
from pathlib import Path

SUPPORTED = {
    "$schema", "$id", "$defs", "$ref", "title", "description", "type", "const", "enum",
    "required", "properties", "additionalProperties", "minProperties", "items", "minItems",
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
    """The schema uses a keyword this validator does not evaluate."""


def resolve_ref(ref: str, root):
    """The target of a local $ref, or None when it does not exist."""
    target = root
    for part in ref[2:].split("/"):
        part = part.replace("~1", "/").replace("~0", "~")
        if isinstance(target, dict) and part in target:
            target = target[part]
        elif isinstance(target, list) and re.fullmatch(r"0|[1-9][0-9]*", part) and int(part) < len(target):
            target = target[int(part)]
        else:
            return None
    return target


def check_keywords(spec, where="#", root=None, refs=None):
    """Refuse an unsupported keyword or a dangling local $ref anywhere in the
    schema, reached or not. Each $ref is resolved once and never followed, so
    a recursive schema still terminates (its target is walked where it sits)."""
    root = spec if root is None else root
    refs = set() if refs is None else refs
    if isinstance(spec, bool):
        return
    if not isinstance(spec, dict):
        raise Unsupported(f"{where}: a schema must be an object or a boolean")
    unknown = set(spec) - SUPPORTED
    if unknown:
        raise Unsupported(f"unsupported schema keywords: {sorted(unknown)} at {where}")
    if "$ref" in spec:
        ref = spec["$ref"]
        if not ref.startswith("#/"):
            raise Unsupported(f"non-local schema ref: {ref}")
        if ref not in refs:
            if resolve_ref(ref, root) is None:
                raise Unsupported(f"dangling schema ref: {ref} at {where}")
            refs.add(ref)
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
    """Refuse a non-finite number (inf, -inf, nan): TOML has them, JSON does not."""
    if isinstance(value, float) and not math.isfinite(value):
        raise ValueError(f"{where}: non-finite number {value} is not JSON")
    if isinstance(value, dict):
        for key, item in value.items():
            finite(item, f"{where}.{key}")
    elif isinstance(value, list):
        for i, item in enumerate(value):
            finite(item, f"{where}[{i}]")
    return value


def toml_to_json(text: str, where="$"):
    """A TOML document as the JSON instance a consumer receives."""
    return json.loads(json.dumps(finite(tomllib.loads(text), where), allow_nan=False))


def refuse_constant(name: str):
    raise SystemExit(f"cases.json: {name} is not a JSON number")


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
        ref = spec["$ref"]
        if not ref.startswith("#/"):
            raise Unsupported(f"non-local schema ref: {ref}")
        target = schema
        for key in ref[2:].split("/"):
            target = target[key.replace("~1", "/").replace("~0", "~")]
        check(value, target)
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
        if spec.get("uniqueItems") and len({json.dumps(v, sort_keys=True) for v in value}) != len(value):
            raise ValueError(f"{where}: uniqueItems")
        for i, item in enumerate(value):
            check(item, spec.get("items", {}), f"{where}[{i}]")
    if types["string"]:
        if not spec.get("minLength", 0) <= len(value) <= spec.get("maxLength", float("inf")):
            raise ValueError(f"{where}: string length")
        if "pattern" in spec and not re.search(spec["pattern"], value):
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
        node[token(node, leaf, pointer)] = toml_to_json(text, "$" + pointer.replace("/", "."))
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
    corpus = json.loads((here / "cases.json").read_text(), parse_constant=refuse_constant)
    try:
        bases = {name: toml_to_json((here / rel).read_text()) for name, rel in corpus["bases"].items()}
    except ValueError as err:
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
        case_schema = apply_edits(copy.deepcopy(schema), {"set": case.get("schema_set", {})})
        try:
            doc = apply_edits(copy.deepcopy(bases[case["base"]]), case)
            check_keywords(case_schema)
            validate(doc, case_schema, case_schema)
            outcome, detail = "valid", ""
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
