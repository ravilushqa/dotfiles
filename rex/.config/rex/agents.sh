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

# Threads of Claude Projects (claude.ai/code), live from the API the Claude app
# uses: GET /v1/code/channels/<project>/threads, with the Claude Code OAuth token
# from the macOS Keychain. The API is undocumented and may change without notice;
# when a call fails the last good answer stays on screen.
# Refreshes at most every $PROJECT_TTL seconds, in the background, so the 2s loop
# never waits on the network.
# "auto": every project you joined; or a space-separated list of chan_ ids.
PROJECT_CHANNELS=${PROJECT_CHANNELS:-auto}
PROJECT_TTL=${PROJECT_TTL:-15}
PROJECT_CACHE=${XDG_CACHE_HOME:-$HOME/.cache}/agents.sh

project_api() {
  curl -fsS --max-time 10 "https://api.anthropic.com$1" \
    -H "Authorization: Bearer $2" -H 'anthropic-version: 2023-06-01' \
    -H 'anthropic-beta: ccr-byoc-2025-07-29' ${3:+-H "x-organization-uuid: $3"}
}

# One refresh: writes $PROJECT_CACHE/<chan>.json as {name, threads, titles}.
project_refresh() {
  local tok org chan chans f dir=$PROJECT_CACHE t name sid title titles
  tok=$(security find-generic-password -s 'Claude Code-credentials' -w 2>/dev/null |
    jq -r '.claudeAiOauth.accessToken // empty') || return
  [ -n "$tok" ] || return
  org=$(jq -r '.oauthAccount.organizationUuid // empty' "$HOME/.claude.json" 2>/dev/null)
  chans=$PROJECT_CHANNELS
  if [ "$chans" = auto ]; then
    chans=$(project_api '/v1/code/channels?scope=joined&limit=100' "$tok" "$org" |
      jq -r '.data[] | select(.archived_at == null) | .id') || return
    # forget projects you left or archived
    for f in "$dir"/chan_*.json; do
      [ -e "$f" ] || continue
      grep -qx "$(basename "$f" .json)" <<<"$chans" || rm -f "$f"
    done
  fi
  for chan in $chans; do
    t=$(project_api "/v1/code/channels/$chan/threads?limit=50" "$tok" "$org") || continue
    name=$(jq -r '.channel.name // .channel.title // empty' "$dir/$chan.json" 2>/dev/null)
    [ -n "$name" ] || name=$(project_api "/v1/code/channels/$chan" "$tok" "$org" |
      jq -r '.channel.name // .channel.title // .channel.display_name // empty')
    # Thread titles live on the thread's session; fetch each once and keep it.
    titles=$(jq -c '.titles // {}' "$dir/$chan.json" 2>/dev/null || echo '{}')
    for sid in $(jq -r '.sections[].data[] | .bound_sessions[0]? | (.session_id? // .id? // empty)' <<<"$t" 2>/dev/null); do
      jq -e --arg s "$sid" 'has($s)' <<<"$titles" >/dev/null && continue
      title=$(project_api "/v1/code/sessions/$sid" "$tok" "$org" | jq -r '(.response_shape // .).title // empty')
      [ -n "$title" ] && titles=$(jq -c --arg s "$sid" --arg t "$title" '. + {($s): $t}' <<<"$titles")
    done
    jq -c --arg n "${name:-Claude Project}" --argjson ti "$titles" \
      '{channel: {name: $n}, titles: $ti, sections: .sections}' <<<"$t" >"$dir/$chan.json.tmp" &&
      mv "$dir/$chan.json.tmp" "$dir/$chan.json"
  done
}

project_threads() {
  local stamp=$PROJECT_CACHE/projects.stamp
  mkdir -p "$PROJECT_CACHE"
  if [ $(( $(date +%s) - $(date -r "$stamp" +%s 2>/dev/null || echo 0) )) -ge "$PROJECT_TTL" ]; then
    touch "$stamp"  # one refresh at a time
    project_refresh </dev/null >/dev/null 2>&1 &
  fi
  cat "$PROJECT_CACHE"/chan_*.json 2>/dev/null | jq -c --arg now "$(date +%s)" '
    def ts: sub("\\.[0-9]+"; "") | fromdate;
    .channel.name as $p | .titles as $ti
    | .sections[].data[]
    | (.bound_sessions[0]? | (.session_id? // .id? // .title? // "")) as $sid
    | select(.thread_status != "archived")
    # finished threads stay for a day
    | select(.thread_status != "resolved" or (($now | tonumber) - ((.resolved_at // .last_reply_at) | ts)) < 86400)
    | {state: (if .thread_waits_on_live_prompt == true then "blocked"
               else {needs_input: "blocked", working: "working", failed: "error",
                     idle: "done", resolved: "done"}[.thread_status] // "idle" end),
       kind: (if .thread_waits_on_live_prompt == true then "permission"
              elif .thread_status == "needs_input" then "question" else null end),
       msg: (.thread_preview // ""),
       updated_at: (.last_reply_at // .created_at),
       title: ($ti[$sid] // .bound_sessions[0]?.title? // (.body // "Thread" | split("\n")[0] | .[0:60])),
       dir: $p,
       # claude:// opens the thread in the Claude app instead of the browser
       url: (.thread_url // null | if . then sub("^https://"; "claude://") else . end),
       src: "Claude Project"}'
}

all() {
  local rex
  rex=$(collect)
  printf '%s\n' "$rex"
  registry "$(printf '%s\n' "$rex" | jq -sc '[.[].owner.pid? // empty | tostring]')"
  project_threads
}

# One list ordered by what it asks of you: Needs you, Working, Failed, Done in
# the last $DONE_HOURS hours. The source (rex pane, Claude app, Claude Project)
# is a column, not a section. Idle sessions and older Done fold into one line.
DONE_HOURS=${DONE_HOURS:-12}

render() {
  local cols
  cols=$({ stty size </dev/tty; } 2>/dev/null | cut -d' ' -f2)
  cols=${cols:-${COLUMNS:-100}}
  jq -rs --arg now "$(date +%s)" --argjson cols "$cols" --argjson hours "$DONE_HOURS" '
    def epoch: (.[0:19] + "Z" | fromdate) - (.[-6:] |
      if test("^[+-][0-9]{2}:[0-9]{2}$")
      then ((.[1:3] | tonumber) * 3600 + (.[4:6] | tonumber) * 60) * (if .[0:1] == "-" then -1 else 1 end)
      else 0 end);
    def age: ($now | tonumber) - (.updated_at | epoch);
    def ago: age | if . < 60 then "now" elif . < 3600 then "\(./60|floor)m"
      elif . < 86400 then "\(./3600|floor)h" else "\(./86400|floor)d" end;
    def cut($n): if length > $n then .[0:([$n - 1, 0] | max)] + "…" else . end;
    def pad($n): . + ($n - length | if . > 0 then " " * . else "" end);
    def where: {"Claude Project": "project", "Claude app": "app"}[.src // ""] // .src // "rex";
    def why: {permission: "needs permission", question: "asks you", auth: "needs login"}[.kind // ""] // "blocked";
    def col: {blocked: "38;5;208", working: "36", done: "32", error: "31"}[.state] // "90";
    def icon: {blocked: "●", working: "◐", done: "✓", error: "✗"}[.state] // "○";
    # OSC 8 hyperlink: Cmd+click the title to open the chat.
    def link($u): if $u then "\u001b]8;;\($u)\u001b\\\(.)\u001b]8;;\u001b\\" else . end;
    def first_line: (. // "") | split("\n")[0] // "";
    # Narrow panes drop the source column and shrink the folder one.
    (if $cols < 70 then 10 else 16 end) as $dw
    | ($cols >= 70) as $src
    | ([([$cols - 8 - $dw - (if $src then 8 else 0 end) - 4, 10] | max),
        ([.[].title | first_line | length] | max // 0)] | min) as $tw
    | def row:
        .url as $u | (.title | first_line | cut($tw)) as $t |
        "  \u001b[\(col)m\(icon)\u001b[0m \($t | link($u))\("" | pad($tw - ($t | length)))  \u001b[90m\(.dir // "" | cut($dw) | pad($dw)) \(if $src then (where | pad(7)) + " " else "" end)\(ago)\u001b[0m",
        ((if .state == "blocked" then why + "  " else "" end) as $w
         | (if .state == "done" then "" else .msg | first_line end) as $m
         | select($w != "" or $m != "")
         | "    \u001b[\(col)m\($w)\u001b[90m\($m | cut([$cols - 5 - ($w | length), 10] | max))\u001b[0m");
      def section($name):
        select(length > 0) | sort_by(.updated_at) | reverse
        | "\u001b[1;\(.[0] | col)m\($name)\u001b[0m \u001b[90m\(length)\u001b[0m", (.[] | row), "";
      . as $all
      | ($hours * 3600) as $win
      | ([$all[] | select(.state == "blocked")] | section("Needs you")),
        ([$all[] | select(.state == "working")] | section("Working")),
        ([$all[] | select(.state == "error")] | section("Failed")),
        ([$all[] | select(.state == "done" and age < $win)] | section("Done · last \($hours)h")),
        ([$all[] | select(.state == "idle")] as $idle
         | [$all[] | select(.state == "done" and age >= $win)] as $old
         | select(($idle | length) + ($old | length) > 0)
         | ([if ($idle | length) > 0 then "idle \($idle | length): " + ($idle | map(.title | first_line | cut(24)) | join(", ")) else empty end,
             if ($old | length) > 0 then "done earlier \($old | length)" else empty end] | join("  ·  ")) as $line
         | "\u001b[90m\($line | cut($cols - 1))\u001b[0m")'
}

# macOS notification for each agent that has just become blocked; argv keeps
# titles out of the AppleScript source.
notify_blocked() {
  jq -r 'select(.state == "blocked") | [.title, (.kind // ""), (.msg // ""), .dir, (.src // "")] | @tsv' |
  while IFS=$'\t' read -r title kind msg dir src; do
    key="$title|$dir|$src"
    printf '%s\n' "$key" >>"$BLOCKED_NOW"
    grep -qxF "$key" "$BLOCKED_SEEN" 2>/dev/null && continue
    [ -n "$FIRST" ] && continue  # agents blocked before start don't ping
    osascript -e 'on run argv' -e 'display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv) sound name "Glass"' -e 'end run' \
      "$title" "$(case $kind in permission) echo Waiting for permission;; question) echo Waiting for answer;; auth) echo Waiting for login;; *) echo Blocked;; esac)${src:+ · $src}" "$msg" >/dev/null 2>&1
  done
}

if [ "${1:-}" = --once ]; then all | render; exit; fi
BLOCKED_SEEN=$(mktemp) BLOCKED_NOW=$(mktemp) FIRST=1
# No line wrap: anything still too wide is clipped at the edge, not wrapped.
printf '\033[?7l'
trap 'printf "\033[?7h"; rm -f "$BLOCKED_SEEN" "$BLOCKED_NOW"' EXIT
trap 'kill "$SLEEP" 2>/dev/null' WINCH  # redraw at once on resize
while :; do
  items=$(all)
  : >"$BLOCKED_NOW"
  printf '%s\n' "$items" | notify_blocked
  mv "$BLOCKED_NOW" "$BLOCKED_SEEN"; BLOCKED_NOW=$(mktemp) FIRST=
  out=$(printf '%s\n' "$items" | render)
  printf '\033[H\033[2J%s\n' "${out:-No agents reporting status}"
  sleep 2 & SLEEP=$!; wait "$SLEEP"
done
