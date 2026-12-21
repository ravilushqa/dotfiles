#!/usr/bin/env bash
# Agents grouped by state (Blocked / Working / Done) across all Rex panes,
# read from the OSC 7501 program status each program reports.
# Usage: agents.sh [--once]
# ponytail: polls every 2s; switch to `rex events --json` if it feels laggy.
set -u

collect() {
  rex ls --json </dev/null | jq -r '.sessions[] | "\(.session_id)\t\(.label)"' |
  while IFS=$'\t' read -r sid slabel; do
    rex window ls -s "$sid" --json </dev/null | jq -r '.windows[].layers[].blocks[].block_id' |
    while read -r b; do
      rec=$(rex block call -b "$b" program_status </dev/null 2>/dev/null |
        jq -c '[.records[]? | select(.id == null)][0] // empty')
      [ -n "$rec" ] || continue
      title=$(rex block call -b "$b" title </dev/null 2>/dev/null | jq -r '.title // ""')
      dir=$(rex block call -b "$b" pwd </dev/null 2>/dev/null | jq -r '.pwd // ""')
      jq -cn --argjson r "$rec" --arg t "$title" --arg d "$dir" --arg s "$slabel" \
        '$r + {title: (if $t == "" then $s else $t end), dir: ($d | rtrimstr("/") | split("/") | last)}'
    done
  done
}

# Claude Code sessions outside Rex (e.g. the Claude app), from `claude agents --json`.
# Skips pids already shown from a Rex pane ($1: JSON array).
# The undocumented ~/.claude/sessions files only add the source and last status
# change; without them it falls back to kind and start time.
# ponytail: only idle/busy; a status hook would add blocked.
registry() {
  claude agents --json </dev/null 2>/dev/null |
  jq -c --argjson seen "$1" --slurpfile extra <(cat "$HOME"/.claude/sessions/*.json 2>/dev/null) '
    ($extra | map({key: (.pid | tostring), value: .}) | from_entries) as $x
    | .[]
    | select((.pid | tostring) as $p | $seen | index($p) | not)
    | ($x[.pid | tostring] // {}) as $e
    | {state: ({busy: "working"}[.status] // "idle"),
       msg: (if .status == "busy" or .status == "idle" then "" else .status end),
       updated_at: (($e.statusUpdatedAt // $e.updatedAt // .startedAt) / 1000 | floor | todate),
       title: (.name // "Claude"), dir: (.cwd | split("/") | last),
       src: ({"claude-desktop": "Claude app"}[$e.entrypoint // ""] // $e.entrypoint // .kind)}'
}

all() {
  local rex
  rex=$(collect)
  printf '%s\n' "$rex"
  registry "$(printf '%s\n' "$rex" | jq -sc '[.[].owner.pid? // empty | tostring]')"
}

render() {
  jq -rs --arg now "$(date +%s)" '
    def epoch: (.[0:19] + "Z" | fromdate) - (.[-6:] |
      if test("^[+-][0-9]{2}:[0-9]{2}$")
      then ((.[1:3] | tonumber) * 3600 + (.[4:6] | tonumber) * 60) * (if .[0:1] == "-" then -1 else 1 end)
      else 0 end);
    def ago: ($now | tonumber) - epoch
      | if . < 60 then "now" elif . < 3600 then "\(./60|floor)m"
        elif . < 86400 then "\(./3600|floor)h" else "\(./86400|floor)d" end;
    def why: {permission: "Waiting for permission", question: "Waiting for answer", auth: "Waiting for login"}[.kind // ""] // "Blocked";
    . as $all
    | [["blocked", "Blocked", "\u001b[38;5;208m"], ["working", "Working", "\u001b[36m"],
       ["done", "Done", "\u001b[32m"], ["error", "Error", "\u001b[31m"], ["idle", "Idle", "\u001b[90m"]][]
    | . as [$s, $name, $c]
    | [$all[] | select(.state == $s)] | sort_by(.updated_at) | reverse | select(length > 0)
    | "\($c)\u001b[1m\($name)\u001b[0m",
      (.[] | "  \($c)●\u001b[0m \u001b[1m\(.title)\u001b[0m  \u001b[90m\(.dir)\(if .src then " · " + .src else "" end) · \(.updated_at | ago)\u001b[0m",
             (select(.state == "blocked" or (.msg // "") != "")
              | "    " + (if .state == "blocked" then "\($c)\(why)\u001b[0m  " else "" end) + "\u001b[90m\(.msg // "")\u001b[0m")),
      ""'
}

if [ "${1:-}" = --once ]; then all | render; exit; fi
while :; do
  out=$(all | render)
  printf '\033[H\033[2J%s\n' "${out:-No agents reporting status}"
  sleep 2
done
