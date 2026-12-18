#!/usr/bin/env bash
# Grouped overview of the bead tracker. The `area:*` labels are the grouping
# key - each non-closed issue carries exactly one, so this stays in sync with
# the tracker itself (beads is the single source of truth; this only renders it).
# Usage: task beads [area]   (area optional: recovery|continuity|identity|...)
set -euo pipefail
cd "$(dirname "$0")/.."

areas=(
  "recovery:Backups & disaster recovery"
  "continuity:Keeping the house alive (outages, maintenance, runbooks)"
  "identity:Secrets, identity & TLS"
  "observability:Seeing & verifying (monitoring, alerts, drift, tests)"
  "smart-home:The house itself (HA, Zigbee, Node-RED, automations)"
  "resources:Idle-fleet tuning (experiments)"
  "platform:Fleet platform (nixpkgs, state, caches, devshell, docs)"
)

only="${1:-}"

total_open=0
for entry in "${areas[@]}"; do
  area="${entry%%:*}"
  name="${entry#*:}"
  if [[ -n "$only" && "$only" != "$area" ]]; then
    continue
  fi

  rows="$(bd list --label "area:$area" --json --limit 0 --no-pager 2>/dev/null \
    | jq -r 'map(select(type == "object" and .status != "closed"))
        | sort_by(.priority, .id)
        | .[]
        | "  [\(.status) P\(.priority)\(if .issue_type == "epic" then " epic" elif .issue_type == "bug" then " bug" elif .issue_type == "decision" then " decision" elif .issue_type == "spike" then " spike" else "" end)] \(.id) \(.title)"' \
    | sed 's/\[open /[/; s/\[in_progress /[◐ /')"
  n="$(printf '%s\n' "$rows" | grep -c . || true)"
  ready="$(bd ready --label "area:$area" --json --limit 0 2>/dev/null | jq 'length')"
  total_open=$((total_open + n))

  printf '\n== %s (%s) — %s open, %s ready\n' "$name" "$area" "$n" "$ready"
  printf '%s\n' "$rows"
done

if [[ -z "$only" ]]; then
  printf '\nTotal: %s open/in-progress/deferred across 7 areas.\n' "$total_open"
  printf 'Drill into one: task beads -- <area>   |   list one: bd list --label area:<area>\n'
fi
