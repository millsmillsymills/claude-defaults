#!/usr/bin/env bash
set -euo pipefail

# Remove only exact current/retired managed handler identities. A mixed group
# keeps its matcher and every other handler in order; unknown/custom groups
# are not sorted or deduplicated. Appending defaults after stripping their
# exact copies makes a normal reinstall idempotent.
merged_settings() {
  local existing="$1"
  jq -s --slurpfile historical "${REPO_DIR}/scripts/managed-hook-migrations.json" '
        def identity($event; $group): [$event, ($group.matcher // "*"), .];
        .[0] as $existing | .[1] as $new |
        ($existing.hooks // {}) as $eh |
        ($new.hooks // {}) as $nh |
        ($historical[0] + [
            $nh | to_entries[] | .key as $event | .value[] as $group |
            $group.hooks[] | identity($event; $group)
        ]) as $managed |
        $existing * $new |
        .cleanupPeriodDays = ($existing.cleanupPeriodDays // $new.cleanupPeriodDays) |
        .permissions.deny = (
            ($existing.permissions.deny // []) +
            ($new.permissions.deny // []) | unique
        ) |
        .permissions.allow = (
            ($existing.permissions.allow // []) +
            ($new.permissions.allow // []) | unique
        ) |
        .hooks = (
            reduce ((($eh | keys) + ($nh | keys)) | unique[]) as $event ({};
                .[$event] = (
                    [ ($eh[$event] // [])[] as $group |
                      if (($group.hooks | type) != "array") or (($group.hooks | length) == 0)
                      then $group
                      else
                        $group | .hooks |= map(
                            identity($event; $group) as $id |
                            select(any($managed[]; . == $id) | not)
                        ) | select((.hooks | length) > 0)
                      end
                    ]
                    + ($nh[$event] // [])
                )
            )
        )
    ' "$existing" "${REPO_DIR}/settings.json"
}

merge_settings() {
  if ! merged_settings "$1" >"$2" || ! jq -e 'type == "object"' <"$2" >/dev/null; then
    echo "Cannot merge settings. Check the local settings and template." >&2
    return 1
  fi
}
