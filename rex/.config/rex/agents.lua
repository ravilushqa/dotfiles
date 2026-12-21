-- Agents grouped by state (Blocked / Working / Done) across all Rex panes,
-- from the OSC 7501 program status each program reports, plus Claude Code
-- sessions outside Rex (e.g. the Claude app) from `claude agents --json`.
-- Usage: rex do ~/.config/rex/agents.lua --all     (live, updates on events)
--        rex do ~/.config/rex/agents.lua once=true (print once and exit)
local T = "com.superlogical.terminal"
local blocks = {}   -- block_id -> {session_id, rec, title, dir}
local labels = {}   -- session_id -> label
local claude = {}   -- records from `claude agents --json`

local function last(path)
  return (path or ""):gsub("/+$", ""):match("([^/]*)$")
end

local function bcall(sid, bid, method)
  return rex.call(T .. "." .. method, { session_id = sid, block_id = bid, args = {} })
end

local function refresh(sid, bid)
  local ps = bcall(sid, bid, "program_status")
  local rec
  for _, r in ipairs(ps and ps.records or {}) do
    if r.id == nil then rec = r; break end
  end
  if not rec then blocks[bid] = nil; return end
  local t, p = bcall(sid, bid, "title"), bcall(sid, bid, "pwd")
  blocks[bid] = { session_id = sid, rec = rec, title = t and t.title or "", dir = last(p and p.pwd) }
end

-- Full scan; events keep it current in between.
-- A script's connection only reaches the sessions it is attached to.
local attached = {}
local function rescan()
  local seen = {}
  for _, s in ipairs(rex.call("session.list").sessions) do
    local sid = s.session_id
    labels[sid] = s.label
    if not attached[sid] then attached[sid] = rex.call("session.attach", { session_id = sid }) ~= nil end
    local lb = rex.call("session.list_blocks", { session_id = sid })
    for _, b in ipairs(lb and lb.blocks or {}) do
      if b.creator_name == T then
        seen[b.block_id] = true
        refresh(sid, b.block_id)
      end
    end
  end
  for bid in pairs(blocks) do
    if not seen[bid] then blocks[bid] = nil end
  end
end

local function read_json(path)
  local f = io.open(path)
  if not f then return nil end
  local ok, v = pcall(rex.json.decode, f:read("*a"))
  f:close()
  return ok and v or nil
end

-- The undocumented ~/.claude/sessions/<pid>.json only adds the source and the
-- last status change; without it this falls back to kind and start time.
-- ponytail: only idle/busy; a status hook would add blocked.
local function poll_claude()
  local r = rex.exec{ "claude", "agents", "--json" }
  local ok, list = pcall(rex.json.decode, r and r.ok and r.stdout or "[]")
  claude = ok and list or {}
  for _, a in ipairs(claude) do
    a.extra = read_json(os.getenv("HOME") .. "/.claude/sessions/" .. a.pid .. ".json") or {}
  end
end

-- ISO 8601 to Unix seconds, independent of the local time zone.
local function epoch(s)
  local y, mo, d, h, mi, sec = s:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then return os.time() end
  local sign, oh, om = s:match("([+-])(%d%d):(%d%d)$")
  local off = sign and (oh * 3600 + om * 60) * (sign == "-" and -1 or 1) or 0
  y, mo = tonumber(y), tonumber(mo)
  if mo <= 2 then y = y - 1 end
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * ((mo + 9) % 12) + 2) / 5) + d - 1
  local days = era * 146097 + yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy - 719468
  return days * 86400 + h * 3600 + mi * 60 + sec - off
end

local function items()
  local out, pids = {}, {}
  for _, b in pairs(blocks) do
    local r = b.rec
    if r.owner and r.owner.pid then pids[r.owner.pid] = true end
    table.insert(out, { state = r.state, kind = r.kind, msg = r.msg or "",
      at = epoch(r.updated_at or ""), dir = b.dir,
      title = b.title ~= "" and b.title or labels[b.session_id] or "" })
  end
  for _, a in ipairs(claude) do
    if not pids[a.pid] then
      local e = a.extra
      local busy_idle = a.status == "busy" or a.status == "idle"
      table.insert(out, { state = a.status == "busy" and "working" or "idle",
        msg = busy_idle and "" or (a.status or ""),
        at = math.floor((e.statusUpdatedAt or e.updatedAt or a.startedAt) / 1000),
        title = a.name or "Claude", dir = last(a.cwd),
        src = e.entrypoint == "claude-desktop" and "Claude app" or e.entrypoint or a.kind })
    end
  end
  return out
end

local function ago(t)
  local d = os.time() - t
  if d < 60 then return "now" elseif d < 3600 then return math.floor(d / 60) .. "m"
  elseif d < 86400 then return math.floor(d / 3600) .. "h" end
  return math.floor(d / 86400) .. "d"
end

local GROUPS = {
  { "blocked", "Blocked", "\27[38;5;208m" }, { "working", "Working", "\27[36m" },
  { "done", "Done", "\27[32m" }, { "error", "Error", "\27[31m" }, { "idle", "Idle", "\27[90m" },
}
local WHY = { permission = "Waiting for permission", question = "Waiting for answer", auth = "Waiting for login" }
local R, B, G = "\27[0m", "\27[1m", "\27[90m"

local function render()
  local all, lines = items(), {}
  for _, g in ipairs(GROUPS) do
    local s, name, c = g[1], g[2], g[3]
    local group = {}
    for _, it in ipairs(all) do
      if it.state == s then table.insert(group, it) end
    end
    if #group > 0 then
      table.sort(group, function(a, b) return a.at > b.at end)
      table.insert(lines, c .. B .. name .. R)
      for _, it in ipairs(group) do
        table.insert(lines, ("  %s●%s %s%s%s  %s%s%s · %s%s"):format(c, R, B, it.title, R, G,
          it.dir, it.src and (" · " .. it.src) or "", ago(it.at), R))
        if s == "blocked" or it.msg ~= "" then
          table.insert(lines, "    " .. (s == "blocked" and (c .. (WHY[it.kind] or "Blocked") .. R .. "  ") or "")
            .. G .. it.msg .. R)
        end
      end
      table.insert(lines, "")
    end
  end
  return #lines > 0 and table.concat(lines, "\n") or "No agents reporting status"
end

rescan()
poll_claude()
if rex.args.once then
  io.write(render(), "\n")
  return
end

local function draw()
  io.write("\27[H\27[2J", render(), "\n")
  io.flush()
end

-- Events arrive in bursts; redraw once after each burst.
local pending
local function soon()
  if pending then pending:cancel() end
  pending = rex.after(0.05, draw)
end

for _, ev in ipairs({ "terminal.program_status_changed", "terminal.program_status_removed",
                      "terminal.title_changed", "terminal.pwd_changed" }) do
  rex.on(ev, function(ctx)
    refresh(ctx.session_id, ctx.block_id)
    soon()
  end)
end
rex.on("block_closed", function(_, ev) blocks[ev.block_id] = nil; soon() end)
rex.on("session_destroyed", function(ctx)
  for bid, b in pairs(blocks) do
    if b.session_id == ctx.session_id then blocks[bid] = nil end
  end
  soon()
end)

-- Claude sessions outside Rex send no events, so poll them; this also ages the timestamps.
rex.every(2, function() poll_claude(); draw() end)
-- ponytail: safety net for missed events (new sessions' labels, etc.).
rex.every(30, function() rescan(); draw() end)
draw()
