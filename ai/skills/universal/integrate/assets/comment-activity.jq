# How a top-level PR comment enters the review-activity fingerprint, shared by
# readiness-gate.sh and drive-handoff.mjs (harmon-devkit#1787). A registry
# `status_comments` entry names a bot by numeric actor id and leading marker and
# declares the status spans of its rolling comment. Only those spans, blank
# lines and the update time stop counting; with no entry, nothing changes.
#   --arg job rules --argjson rules []     agent-registry.json -> usable entries;
#       [] without the key, null when one entry is malformed (drops the list)
#   --arg job activity --argjson rules R   slurped comment pages -> projection
def only($allowed): type == "object" and (keys - $allowed) == [];
def filled($min): type == "string" and length >= $min;
def spans($name; valid): (has($name) | not) or (.[$name] | type == "array" and all(.[]; valid));
def entry:
  only(["actor_id", "marker", "blocks", "line_tails"])
  and (.actor_id | type == "string" and test("^[1-9][0-9]*$"))
  and (.marker | filled(1))
  and spans("blocks"; only(["start", "end"]) and (.start | filled(1)) and (.end | filled(1)))
  and spans("line_tails"; only(["prefix", "from"]) and (.prefix | filled(8)) and (.from | filled(1)));

# A block goes only when its start and end lines each occur exactly once, in
# order, around blank or quoted lines: a quoted marker or prose keeps the text.
def without_block($block):
  . as $lines
  | [indices([$block.start])[]] as $starts
  | [indices([$block.end])[]] as $ends
  | if ($starts | length) == 1 and ($ends | length) == 1 and $starts[0] < $ends[0]
      and all($lines[$starts[0] + 1:$ends[0]][]; test("^(>|[[:space:]]*$)"))
    then $lines[:$starts[0]] + $lines[$ends[0] + 1:]
    else $lines
    end;

# Cut a declared line at the last occurrence of its separator.
def without_tail($tail):
  if startswith($tail.prefix) and contains($tail.from)
  then split($tail.from)[:-1] | join($tail.from)
  else .
  end;

def status_free($entries):
  reduce $entries[].blocks[]? as $block (split("\n"); without_block($block))
  | map(reduce $entries[].line_tails[]? as $tail (.; without_tail($tail)) | sub("[[:space:]]+$"; ""))
  | map(select(. != ""))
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
elif type != "object" then error("the registry is not an object")
elif has("status_comments") | not then []
elif .status_comments | type == "array" and all(.[]; entry)
then [.status_comments[] | select((.blocks // []) + (.line_tails // []) != [])]
else null
end
