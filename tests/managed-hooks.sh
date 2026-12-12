#!/usr/bin/env bash
set -euo pipefail

# jq accepts malformed numbers and replaces invalid UTF-8. Pass it only the bytes we checked.
read_settings_json() {
  python3 -I -S -c '
import json
import sys


def invalid_number(_token: str) -> None:
    raise ValueError("invalid JSON number")


data = sys.stdin.buffer.read()
json.loads(data.decode("utf-8"), parse_constant=invalid_number)
sys.stdout.buffer.write(data)
' 2>/dev/null <"$1"
}

check_managed_hooks() {
  local stage="$1" result
  if ! result=$(read_settings_json "$2" | jq -r -L tests/fixtures --arg stage "$stage" '
    include "managed-hooks";

    def valid_group:
      type == "object" and (.matcher == null or (.matcher | type) == "string") and
      (.hooks | type == "array" and all(.[]; type == "object"));

    def valid_settings:
      type == "object" and
      ((has("disableAllHooks") | not) or (.disableAllHooks | type == "boolean"));

    def registrations:
      [.hooks | to_entries[] | .key as $event | .value[] as $group |
        $group.hooks[] | [$event, ($group.matcher // "*"), .]];

    if (valid_settings | not) then "invalid input"
    elif .disableAllHooks then "disabled"
    elif (.hooks | type != "object" or
        any(.[]; type != "array" or any(.[]; valid_group | not))) then "invalid input"
    else
      registrations as $actual |
      expected_hooks as $required |
      [ $required | to_entries[] | . as $rule |
        select([$actual[] | select(. == $rule.value)] | length != 1) | .key
      ] as $failures |
      if ($failures | length) > 0 then $failures[0]
      elif $stage == "template" and ($actual | length) != ($required | length)
        then "unexpected registration"
      else "ok"
      end
    end
  ' 2>/dev/null); then
    result="invalid input"
  fi
  if [ "$result" != ok ]; then
    printf 'FAIL %s managed hooks: %s\n' "$stage" "$result" >&2
    return 1
  fi
}
