#!/usr/bin/env bash
set -euo pipefail

check_managed_hooks() {
  local stage="$1" result
  # Slurp once so a second valid document cannot hide an earlier failure.
  if ! result=$(jq -sr -L tests/fixtures --arg stage "$stage" '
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

    if length != 1 or (.[0] | valid_settings | not) then "invalid input"
    elif .[0].disableAllHooks then "disabled"
    elif (.[0].hooks | type != "object" or
        any(.[]; type != "array" or any(.[]; valid_group | not))) then "invalid input"
    else
      (.[0] | registrations) as $actual |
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
  ' "$2" 2>/dev/null); then
    result="invalid input"
  fi
  if [ "$result" != ok ]; then
    printf 'FAIL %s managed hooks: %s\n' "$stage" "$result" >&2
    return 1
  fi
}
