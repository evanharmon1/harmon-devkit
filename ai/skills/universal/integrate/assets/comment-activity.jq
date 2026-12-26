# How a top-level PR comment enters the review-activity fingerprint, shared by
# readiness-gate.sh and drive-handoff.mjs (harmon-devkit#1787). A registry
# `status_comments` entry names a bot by numeric actor id and leading marker and
# declares the status text of its rolling comment. Only text of a declared form
# at a declared place stops counting, with the update time and blank lines (real
# rewrites move those); with no entry, nothing changes.
#   --arg job rules --argjson rules []     -s agent-registry.json -> usable
#       entries: [] without the key, null when one is malformed (drops the list)
#   --arg job activity --argjson rules R   slurped comment pages -> projection
def only($allowed): type == "object" and (keys - $allowed) == [];
def filled($min): type == "string" and length >= $min;
def spans($name; valid): (has($name) | not) or (.[$name] | type == "array" and all(.[]; valid));
def marks: (.start | filled(1)) and (.end | filled(1));
def block:
  only(["start", "end", "after"]) and marks
  and ((has("after") | not)
    or ([.start, .end] as $own | .after | only(["start", "end"]) and marks and ([.start, .end] - $own | length) == 2));
# A tail compiles alone and anchored at the end, and matches no empty string.
def pattern:
  filled(1) and (. as $tail | try (("" | test($tail) | not) and ("" | test("(?:\($tail))\\z") | not)) catch false);
def entry:
  only(["actor_id", "marker", "blocks", "line_tails"])
  and (.actor_id | type == "string" and test("^[1-9][0-9]*$"))
  and (.marker | filled(1))
  and spans("blocks"; block)
  and spans("line_tails"; only(["prefix", "tail"]) and (.prefix | filled(8)) and (.tail | pattern));

# The index of a line that occurs exactly once, and of the next nonblank one.
def at($line): indices([$line]) | if length == 1 then .[0] else null end;
def blank: test("^[[:space:]]*\\z");
def filled_from($from): . as $lines | first((range($from; $lines | length) | select($lines[.] | blank | not)), null);

# A block goes only when it stands first after the marker, or first after its
# `after` section when that stands first, with start and end once each around
# blank or quoted lines. A carriage return inside a line hides text: it stays.
def without_block($block):
  . as $lines
  | at($block.start) as $start
  | at($block.end) as $end
  | filled_from($block.head) as $first
  | (if $block.after then [at($block.after.start), at($block.after.end)] else [null, null] end) as [$open, $close]
  | if $start != null and $end != null and $start < $end
      and ($start == $first
        or ($open != null and $open == $first and $close != null and $open < $close and $start == filled_from($close + 1)))
      and all($lines[$start + 1:$end][]; test("^(>|[[:space:]]*\\z)") and (test("\r.") | not))
    then $lines[:$start] + $lines[$end + 1:]
    else $lines
    end;

# Cut the text a declared tail matches at the end of a line, once.
def without_tail($tails):
  . as $line
  | first(($tails[] | . as $tail | select($line | startswith($tail.prefix))
      | $line | sub("(?:\($tail.tail))\\z"; "") | select(. != $line) | sub("[[:space:]]+\\z"; "")), $line);

def status_free($entries):
  [$entries[] | (.marker | sub("\n+\\z"; "") | split("\n") | length) as $head | .blocks[]? + {head: $head}] as $blocks
  | [$entries[].line_tails[]?] as $tails
  | reduce $blocks[] as $block (split("\n"); without_block($block))
  | map(without_tail($tails) | select(blank | not))
  | join("\n");

def projected:
  . as $comment
  | [$rules[] | . as $rule
     | select($rule.actor_id == ($comment.user.id | tostring)
         and ($comment.body // "" | startswith($rule.marker)))] as $entries
  | if $entries == [] then {id, u:.user.login, b:.body, t:.updated_at}
    else {id, u:.user.login, b:(.body | status_free($entries))}
    end;

if $job == "activity" then add // [] | map(projected) | sort_by(.id)
elif length != 1 or (.[0] | type) != "object" then error("not one registry object")
else .[0]
  | if has("status_comments") | not then []
    elif .status_comments | type == "array" and all(.[]; entry)
    then [.status_comments[] | select((.blocks // []) + (.line_tails // []) != [])]
    else null
    end
end
