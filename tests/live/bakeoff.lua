-- The bakeoff harness (decision 013): real Rex, either version of the skill.
-- Not run by CI.
--
--   rex do tests/live/bakeoff.lua skill=<checkout>/skills/rex-teams [only=send,alarm,...] [runs=3] [tag=v08]
--
-- Metrics (only= picks some): send (send returns, delivery latency), alarm
-- (accuracy), fanout (Claude, Codex and Pi), load (5 senders x 5 receivers
-- x 20 each), concurrent (5 senders into one pane), failure (closed pane,
-- exited program, missing file) and restart (alarms and queued messages
-- across a restart of a throwaway Rex server).
--
-- Scratch only. It copies SKILL to /tmp/rex-teams-bake/<tag>/rex-teams and
-- renames that copy's state root and postman session, so the real
-- ~/.local/state/rex-teams, /tmp/rex-teams and rex-teams session are never
-- touched: v0.8.0's root becomes ~/.local/state/rex-teams-bake-<tag> and its
-- postman lives in the session rex-teams-bake-<tag>; v0.7.0's root becomes
-- /tmp/rex-teams-bake-<tag>. Panes go in the session rex-teams-bakeoff.
-- Receivers and senders are `catlog` panes: a perl loop that appends each
-- line typed into it, with its arrival time, to pane.log in its folder. They
-- never act on what they get. Only fanout starts real agents.
--
-- restart runs its own Rex server (`rex server run --listen unix://…
-- --state-dir …`) and stops it only with kill -TERM of that server's pid.
--
-- It cleans up every session, copy, root and server it made, and prints a
-- table: one column per run and the median.
local self = debug.getinfo(1, "S").source:gsub("^@", "")
local a = rex.args
local T = "com.superlogical.terminal"
local base = "/tmp/rex-teams-bake"
local home = assert(os.getenv("HOME"))

-- Small helpers ------------------------------------------------------------

local function sh(cmd, opts)
  local r = rex.exec({ "sh", "-c", cmd }, opts or { timeout = 120 })
  if not (r and r.ok) then error("sh: " .. cmd .. ": " .. tostring(r and (r.stderr .. r.stdout))) end
  return r.stdout
end
local function now() return tonumber(sh("perl -MTime::HiRes=time -e 'printf q(%.3f), time'")) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function read(path)
  local f = io.open(path)
  if not f then return "" end
  local t = f:read("*a")
  f:close()
  return t
end
local function write(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end
local function call(method, args)
  local r, err = rex.call(method, args)
  if not r then error(method .. ": " .. tostring(err), 0) end
  return r
end
local function wait_for(f, seconds, step)
  local deadline = now() + seconds
  while now() < deadline do
    local v = f()
    if v then return v end
    rex.sleep(step or 0.2)
  end
  return f()
end
local function replace(text, old, new)
  local i, n = 1, 0
  while true do
    local s, e = text:find(old, i, true)
    if not s then return text, n end
    text = text:sub(1, s - 1) .. new .. text:sub(e + 1)
    i, n = s + #new, n + 1
  end
end
local function median(xs)
  local t = {}
  for _, x in ipairs(xs) do if type(x) == "number" then t[#t + 1] = x end end
  if #t == 0 then return nil end
  table.sort(t)
  return #t % 2 == 1 and t[(#t + 1) / 2] or (t[#t / 2] + t[#t / 2 + 1]) / 2
end
local function p95(xs)
  local t = {}
  for _, x in ipairs(xs) do if type(x) == "number" then t[#t + 1] = x end end
  if #t == 0 then return nil end
  table.sort(t)
  return t[math.ceil(#t * 0.95)]
end
local function loadavg() return (sh("sysctl -n vm.loadavg"):gsub("[{}\n]", ""):gsub("^%s+", ""):gsub("%s+$", "")) end

-- The scratch copy ---------------------------------------------------------

-- Copy SKILL under base/TAG and rename its root and postman session.
-- Returns the copy's scripts folder, its root and whether it's v0.8.0.
local function copy_skill(skill, tag)
  local dst = base .. "/" .. tag .. "/rex-teams"
  sh("rm -rf " .. q(dst) .. " && mkdir -p " .. q(dst) .. " && cp -R " .. q(skill) .. "/. " .. q(dst))
  local scripts = dst .. "/scripts/"
  local v08 = io.open(scripts .. "postman.lua") ~= nil
  local name = "rex-teams-bake-" .. tag
  local root
  for _, file in ipairs({ "lib.lua", "postman.lua", "mail.lua", "pane.lua", "spawn.lua", "send.lua", "alarm.lua", "team.lua" }) do
    local text = read(scripts .. file)
    if text ~= "" then
      local n, m = 0, 0
      if v08 then
        text, n = replace(text, "/.local/state/rex-teams\"", "/.local/state/" .. name .. "\"")
        text, m = replace(text, 'M.session = "rex-teams"', 'M.session = "' .. name .. '"')
      else
        text, n = replace(text, '"/tmp") .. lib.sep .. "rex-teams"', '"/tmp") .. lib.sep .. "' .. name .. '"')
        text, m = replace(text, "/tmp/rex-teams", "/tmp/" .. name)
      end
      if file == "lib.lua" then assert(n > 0, "couldn't rename the root in " .. file) end
      if file == "postman.lua" then assert(m > 0, "couldn't rename the postman session") end
      write(scripts .. file, text)
    end
  end
  root = dofile(scripts .. "lib.lua").root
  assert(root:find(name, 1, true), "the copy's root is still " .. root)
  return scripts, root, v08, name
end

-- Panes ----------------------------------------------------------------------

-- catlog: append each line typed into this pane, with its arrival time, to
-- ./pane.log. It reports itself to Rex (OSC 7577), so a trust rule brings it
-- back after a restart of a throwaway server.
local catlog = base .. "/catlog.sh"
local function write_catlog()
  sh("mkdir -p " .. q(base))
  write(catlog, [[#!/bin/sh
if [ -n "$OSC7577_TOKEN" ]; then
  argv="$(printf %s /bin/sh | base64),$(printf %s "$0" | base64)"
  body="pid=$$:time=$(date +%s):argv=$argv"
  mac=$(printf "%s:%s" "$body" "$OSC7577_TOKEN" | sha256sum | cut -c1-64)
  printf '\033]7577;%s:mac=%s\033\\' "$body" "$mac"
fi
perl -MTime::HiRes=time -ne 'BEGIN{$|=1} printf "%.3f %s", time, $_' >> ./pane.log
]])
end

local Scratch = {}
Scratch.__index = Scratch
function Scratch.new(work)
  sh("rm -rf " .. q(work) .. " && mkdir -p " .. q(work))
  local s = setmetatable({ work = work }, Scratch)
  s.session = call("session.create", { label = "rex-teams-bakeoff" }).session_id
  call("session.attach", { session_id = s.session })
  -- Rex gives a new session a shell; it stays, so the session outlives clear.
  s.keep = {}
  for _, b in ipairs(call("session.list_blocks", { session_id = s.session }).blocks) do s.keep[b.block_id] = true end
  return s
end
-- A catlog pane named NAME; its log is work/NAME/pane.log.
function Scratch:catlog(name)
  local dir = self.work .. "/" .. name
  sh("mkdir -p " .. q(dir))
  local block = self:pane(name, { "/bin/sh", catlog }, dir)
  local p = { name = name, block = block, log = dir .. "/pane.log" }
  -- macOS's /bin/sh is bash, which waits on perl in the foreground.
  local running = { perl = true, bash = true, sh = true }
  assert(wait_for(function() return running[self:foreground(block)] end, 15), name .. " never started")
  rex.sleep(0.3) -- for perl to start reading
  return p
end
function Scratch:pane(name, cmd, cwd)
  return call("session.new_window", { session_id = self.session, window_label = name, focus = false,
    layout = rex.layout.block({ flavor = T .. ".shell", options = { cwd = cwd or self.work, command = cmd, exit = { on_completion = false } } }) }).block_ids[1]
end
function Scratch:process(block)
  return call("block.method", { session_id = self.session, block_id = block, method = "process", args = {} })
end
function Scratch:foreground(block)
  local p = self:process(block)
  return p.foreground and p.foreground.name
end
function Scratch:close(block) call("block.close", { session_id = self.session, block_id = block }) end
function Scratch:destroy() pcall(call, "session.destroy", { session_id = self.session }) end
-- Close every pane in the session, agents included, between metrics.
function Scratch:clear()
  for _, b in ipairs(call("session.list_blocks", { session_id = self.session }).blocks) do
    if not self.keep[b.block_id] then pcall(call, "block.close", { session_id = self.session, block_id = b.block_id }) end
  end
end

-- The lines in P's log: { at, text }.
local function lines(p)
  local out = {}
  for line in read(p.log):gmatch("[^\n]+") do
    local at, text = line:match("^(%d+%.%d+) (.*)$")
    if at then out[#out + 1] = { at = tonumber(at), text = text } end
  end
  return out
end
-- When TOKEN first showed in P's log, waiting up to SECONDS.
local function arrival(p, token, seconds)
  return wait_for(function()
    for _, l in ipairs(lines(p)) do if l.text:find(token, 1, true) then return l.at end end
  end, seconds, 0.05)
end

-- Running the copy's scripts ---------------------------------------------------

-- Run SCRIPT from the copy as the pane AS. Returns ok, output, and the
-- times just before and just after, taken by perl around the rex do.
local function run(ctx, script, args, as)
  local r = rex.exec({ "perl", "-MTime::HiRes=time", "-e",
    'printf "T0 %.3f\\n", time; my $out = `$ARGV[0]`; my $c = $? >> 8; printf "T1 %.3f\\n%s", time, $out; exit $c',
    "rex do " .. q(ctx.scripts .. script) .. " --args " .. q(rex.json.encode(args)) .. " 2>&1" },
    { env = { REX_BLOCK = as.block }, timeout = 600 })
  local out = r.stdout
  return r.ok, out:gsub("^T0 [%d.]+\nT1 [%d.]+\n", ""), tonumber(out:match("T0 ([%d.]+)")), tonumber(out:match("T1 ([%d.]+)"))
end

-- Metrics ------------------------------------------------------------------------
-- Each takes the run's context and returns { [metric name] = value }.

local metrics, order = {}, { "send", "alarm", "failure", "concurrent", "load", "fanout", "restart" }

-- send returns (ms) and delivery latency (ms): 20 sends, one at a time,
-- each timed from just before `rex do send.lua` until the receiver's log
-- shows it.
function metrics.send(ctx)
  local from, to = ctx.s:catlog("lat-sender"), ctx.s:catlog("lat-receiver")
  local returns, latency, lost = {}, {}, 0
  for i = 1, 20 do
    -- A random pause, so a send doesn't always land just after a postman pass.
    rex.sleep(math.random() * 2)
    local token = ("BAKE lat %s n=%d END"):format(ctx.nonce, i)
    local ok, out, t0, t1 = run(ctx, "send.lua", { block = to.block, message = token }, from)
    assert(ok, "send failed: " .. out)
    returns[#returns + 1] = (t1 - t0) * 1000
    local at = arrival(to, token, 30)
    if at then latency[#latency + 1] = (at - t0) * 1000 else lost = lost + 1 end
  end
  return {
    ["send returns, median ms"] = median(returns),
    ["delivery latency, median ms"] = median(latency),
    ["delivery latency, p95 ms"] = p95(latency),
    ["delivery latency, lost of 20"] = lost,
  }
end

-- Alarm accuracy (s): 5 alarms, in=5..9, set back to back; fire is when
-- the receiver's log shows it, due is just before alarm.lua ran + in.
function metrics.alarm(ctx)
  local from, to = ctx.s:catlog("alarm-sender"), ctx.s:catlog("alarm-receiver")
  local due = {}
  for i = 1, 5 do
    local token = ("BAKE alarm %s n=%d END"):format(ctx.nonce, i)
    local ok, out, t0 = run(ctx, "alarm.lua", { ["in"] = 4 + i, block = to.block, message = token }, from)
    assert(ok, "alarm failed: " .. out)
    due[i] = { token = token, at = t0 + 4 + i }
  end
  local late, missed = {}, 0
  for i = 1, 5 do
    local at = arrival(to, due[i].token, 40)
    if at then late[#late + 1] = at - due[i].at else missed = missed + 1 end
  end
  local worst
  for _, x in ipairs(late) do if not worst or math.abs(x) > math.abs(worst) then worst = x end end
  local abs = {}
  for i, x in ipairs(late) do abs[i] = math.abs(x) end
  return {
    ["alarm |fire - due|, median s"] = median(abs),
    ["alarm fire - due, median s"] = median(late),
    ["alarm fire - due, worst s"] = worst,
    ["alarms missed of 5"] = missed,
  }
end

-- Failure feedback: does the sender find out, and how fast? To a closed
-- pane, a pane whose program exited, and with a missing file.
function metrics.failure(ctx)
  local from = ctx.s:catlog("fail-sender")
  local closed = ctx.s:catlog("closed")
  ctx.s:close(closed.block)
  local exited = ctx.s:pane("exited", { "true" })
  wait_for(function() return ctx.s:process(exited).last_exit end, 10)
  local live = ctx.s:catlog("fail-receiver")
  local cases = {
    { "closed pane", { block = closed.block, message = "BAKE fail closed " .. ctx.nonce .. " END" } },
    { "exited program", { block = exited, message = "BAKE fail exited " .. ctx.nonce .. " END" } },
    { "missing file", { block = live.block, message = "BAKE fail file " .. ctx.nonce .. " END", file = ctx.s.work .. "/no-such-file.md" } },
  }
  local out = {}
  for _, c in ipairs(cases) do
    local seen = #lines(from)
    local ok, text, t0, t1 = run(ctx, "send.lua", c[2], from)
    local verdict
    if not ok then
      verdict = ("refused at send, %.2fs"):format(t1 - t0)
    else
      local at = wait_for(function() local l = lines(from)[seen + 1] return l and l.at end, 30, 0.1)
      verdict = at and ("notice, %.2fs"):format(at - t0) or "never told (30s)"
    end
    out["failure: " .. c[1]] = verdict
  end
  return out
end

-- Messages from SENDERS (each a list of { to, token }) sent in parallel,
-- one shell per sender. Returns the number of sends that failed.
local function blast(ctx, senders)
  local jobs = {}
  for i, s in ipairs(senders) do
    local script = { "#!/bin/sh", "export REX_BLOCK=" .. q(s.pane.block) }
    for _, m in ipairs(s.messages) do
      script[#script + 1] = "rex do " .. q(ctx.scripts .. "send.lua") .. " --args "
        .. q(rex.json.encode({ block = m.to.block, message = m.token })) .. " >/dev/null 2>&1 || echo " .. q(m.token) .. " >> fails"
    end
    local path = ctx.s.work .. "/blast-" .. i .. ".sh"
    write(path, table.concat(script, "\n") .. "\n")
    jobs[#jobs + 1] = "sh " .. q(path) .. " &"
  end
  sh("cd " .. q(ctx.s.work) .. " && rm -f fails && " .. table.concat(jobs, " ") .. " wait", { timeout = 1800 })
  local fails = 0
  for _ in read(ctx.s.work .. "/fails"):gmatch("[^\n]+") do fails = fails + 1 end
  return fails
end

-- Wait until RECEIVERS have EXPECTED lines between them, or nothing new
-- has arrived for QUIET seconds.
local function settle(receivers, expected, quiet)
  local last, count, still = now(), -1, now()
  while true do
    local n = 0
    for _, r in ipairs(receivers) do n = n + #lines(r) end
    if n >= expected then return end
    if n ~= count then count, still = n, now() end
    if now() - still > quiet then return end
    rex.sleep(0.5)
  end
end

-- Score what RECEIVERS got: lost, doubled, misordered per sender, wrong
-- pane, and lines that hold anything but one whole message (interleaved).
local function score(receivers, expected)
  local seen, misordered, wrong, interleaved = {}, 0, 0, 0
  for ri, r in ipairs(receivers) do
    local last = {}
    for _, l in ipairs(lines(r)) do
      local found = {}
      for s, n, to in l.text:gmatch("BAKE %a+ %w+ s=(%d+) n=(%d+) r=(%d+) END") do found[#found + 1] = { s, tonumber(n), tonumber(to) } end
      local from = l.text:match("^%[from %a(%d+)[ ,]")
      if l.text:find("%S") and (#found ~= 1 or (from and from ~= found[1][1])) then interleaved = interleaved + 1 end
      for _, m in ipairs(found) do
        local key = m[1] .. ":" .. m[2] .. ":" .. m[3]
        seen[key] = (seen[key] or 0) + 1
        if m[3] ~= ri then wrong = wrong + 1 end
        if last[m[1]] and m[2] < last[m[1]] then misordered = misordered + 1 end
        last[m[1]] = math.max(last[m[1]] or 0, m[2])
      end
    end
  end
  local lost, doubled = 0, 0
  for _, key in ipairs(expected) do
    local c = seen[key] or 0
    if c == 0 then lost = lost + 1 end
    if c > 1 then doubled = doubled + c - 1 end
  end
  return lost, doubled, misordered, wrong, interleaved
end

-- Load: 5 senders, in parallel, each send 20 messages to each of 5
-- receivers, round robin.
function metrics.load(ctx)
  local senders, receivers, expected = {}, {}, {}
  for i = 1, 5 do receivers[i] = ctx.s:catlog("r" .. i) end
  for i = 1, 5 do
    local s = { pane = ctx.s:catlog("s" .. i), messages = {} }
    for n = 1, 20 do
      for r = 1, 5 do
        s.messages[#s.messages + 1] = { to = receivers[r], token = ("BAKE load %s s=%d n=%d r=%d END"):format(ctx.nonce, i, n, r) }
        expected[#expected + 1] = i .. ":" .. n .. ":" .. r
      end
    end
    senders[i] = s
  end
  local t0 = now()
  local fails = blast(ctx, senders)
  local sent = now() - t0
  settle(receivers, #expected, 30)
  local done = now() - t0
  local lost, doubled, misordered, wrong, interleaved = score(receivers, expected)
  return {
    ["load: send failures of 500"] = fails,
    ["load: lost"] = lost, ["load: doubled"] = doubled, ["load: misordered"] = misordered,
    ["load: wrong pane"] = wrong, ["load: interleaved lines"] = interleaved,
    ["load: all sent, s"] = sent, ["load: all arrived, s"] = done,
  }
end

-- Concurrent senders to one pane: 5 senders, in parallel, 20 messages each.
function metrics.concurrent(ctx)
  local to = ctx.s:catlog("one-receiver")
  local senders, expected = {}, {}
  for i = 1, 5 do
    local s = { pane = ctx.s:catlog("c" .. i), messages = {} }
    for n = 1, 20 do
      s.messages[n] = { to = to, token = ("BAKE conc %s s=%d n=%d r=1 END"):format(ctx.nonce, i, n) }
      expected[#expected + 1] = i .. ":" .. n .. ":1"
    end
    senders[i] = s
  end
  local fails = blast(ctx, senders)
  settle({ to }, #expected, 30)
  local lost, doubled, misordered, _, interleaved = score({ to }, expected)
  return {
    ["concurrent: send failures of 100"] = fails, ["concurrent: interleaved lines"] = interleaved,
    ["concurrent: lost"] = lost, ["concurrent: doubled"] = doubled, ["concurrent: misordered"] = misordered,
  }
end

-- Fan-out: spawn Claude, Codex and Pi on a tiny task, from a catlog parent,
-- until all three reports arrive in the parent's log.
local agents = {
  { name = "claude", command = "claude --dangerously-skip-permissions" },
  -- This machine's Codex config refuses danger-full-access; its default
  -- (workspace-write, approvals on request) is what a user runs.
  { name = "codex", command = "codex" },
  { name = "pi", command = "pi" },
}
function metrics.fanout(ctx)
  local parent = ctx.s:catlog("fanout-parent")
  local task = ctx.s.work .. "/fanout-task.md"
  -- Versions before 014 report through result.md; later ones in the message.
  write(task, "# A tiny bakeoff task\nDon't read or change any files except a result.md your instructions name. Report `completed` with the one-line summary `done`, as your instructions say. Nothing else.\n")
  local t0, ids, blocks = now(), {}, {}
  for _, ag in ipairs(agents) do
    local ok, out = run(ctx, "spawn.lua", { name = "bake-" .. ag.name, cwd = ctx.cwd, task = task, command = ag.command }, parent)
    assert(ok, "spawn " .. ag.name .. " failed: " .. out)
    ids[ag.name] = assert(out:match("task: (%S+)") or out:match("started subagent: ([^;]+)"), out)
    blocks[ag.name] = out:match("block='(block:[^']+)'")
  end
  local took = {}
  for _, ag in ipairs(agents) do
    took[ag.name] = arrival(parent, ids[ag.name], 300)
    if not took[ag.name] then
      -- Show what the agent is stuck on.
      local okc, screen = pcall(call, "block.method", { session_id = ctx.s.session, block_id = blocks[ag.name], method = "format", args = { format = "text" } })
      print(ag.name .. " never reported; its screen:\n" .. (okc and screen.content or tostring(screen)):gsub("\n%s*\n", "\n"):sub(-1500))
    end
  end
  local all, missing = 0, {}
  for _, ag in ipairs(agents) do
    if took[ag.name] then all = math.max(all, took[ag.name] - t0) else missing[#missing + 1] = ag.name end
  end
  local each = {}
  for _, ag in ipairs(agents) do each[#each + 1] = ag.name .. " " .. (took[ag.name] and ("%.0f"):format(took[ag.name] - t0) or "-") end
  return {
    ["fan-out: all 3 reports, s"] = #missing == 0 and all or ("missing " .. table.concat(missing, ",")),
    ["fan-out: each, s"] = table.concat(each, " "),
  }
end

-- Restart survival ---------------------------------------------------------------
-- A throwaway Rex server with its own socket, state and config. The config
-- trusts catlog and the version's own resume command, as each version's
-- README says to.

-- The throwaway server's status, or nil while it's down.
local function server_status(sock)
  local r = rex.exec({ "rex", "--autostart=false", "-S", sock, "server", "status", "--json" }, { timeout = 5, env = { REX_BLOCK = false } })
  return r.ok and rex.json.decode(r.stdout) or nil
end
-- Start the throwaway server in DIR. Returns its socket, and its pid and
-- instance as the server itself reports them.
local function start_server(dir)
  local sock = "unix://" .. dir .. "/sock"
  sh("cd " .. q(dir) .. " || exit 1; nohup rex server run --listen " .. q(sock) .. " --state-dir " .. q(dir .. "/state")
    .. " --config " .. q(dir .. "/init.lua") .. " >> server.log 2>&1 < /dev/null &",
    { timeout = 10, env = { REX_SERVER = sock, REX_BLOCK = false } })
  local st = wait_for(function() return server_status(sock) end, 20)
  assert(st, "the throwaway server didn't start; see " .. dir .. "/server.log")
  return sock, tostring(st.pid), st.instance_id
end
-- Stop it with kill -TERM of its own pid, never rex server stop.
local function stop_server(pid)
  rex.exec({ "kill", "-TERM", pid })
  return wait_for(function() return not rex.exec({ "kill", "-0", pid }).ok end, 30)
end

function metrics.restart(ctx)
  local tag = ctx.tag .. "-restart"
  local scripts, root, v08 = copy_skill(ctx.skill, tag)
  local dir = base .. "/" .. tag .. "/server"
  sh("rm -rf " .. q(dir) .. " && mkdir -p " .. q(dir))
  local rules = { ('rex.set("resume.trust.bake-catlog", { command = { "/bin/sh", %q } })'):format(catlog) }
  if v08 then
    rules[2] = ('rex.set("resume.trust.rex-teams", { command = { "rex", "do", %q }, flags = { ["--args"] = { "keep", values = 1 } } })'):format(scripts .. "postman.lua")
  else
    rules[2] = ('rex.set("resume.trust.rex-teams-alarm", { command = { "rex", "do", %q }, flags = { ["--args"] = { "keep", values = 1 } } })'):format(scripts .. "alarm.lua")
  end
  write(dir .. "/init.lua", table.concat(rules, "\n") .. "\n")
  local sock, pid, instance = start_server(dir)
  local out = {}
  local ok, err = pcall(function()
    sh("rex --autostart=false -S " .. q(sock) .. " session new bake-anchor >/dev/null", { timeout = 10, env = { REX_BLOCK = false } })
    -- Set up inside the throwaway server: panes, alarms, then messages.
    local r = rex.exec({ "rex", "--autostart=false", "do", self, "--args", rex.json.encode({ part = "restart-setup", scripts = scripts, work = dir .. "/work", nonce = ctx.nonce }) },
      { env = { REX_SERVER = sock, REX_BLOCK = false }, timeout = 120 })
    assert(r.ok, "restart setup failed: " .. r.stdout .. r.stderr)
    local setup = rex.json.decode(r.stdout:match("SETUP (%b{})"))
    -- Restart at once, so the messages are still queued if they're queued at all.
    local down = now()
    assert(stop_server(pid), "the throwaway server didn't stop on SIGTERM")
    local first = instance
    sock, pid, instance = start_server(dir)
    assert(instance ~= first, "the throwaway server didn't restart")
    local back = now()
    out["restart: downtime, s"] = back - down
    -- Wait for the alarms' due times plus 30 s.
    local receiver = { log = setup.log }
    local last_due = 0
    for _, al in ipairs(setup.alarms) do last_due = math.max(last_due, al.due) end
    wait_for(function() return false end, math.max(0, last_due + 30 - now()), 1)
    local function count(token)
      local c, first = 0, nil
      for _, l in ipairs(lines(receiver)) do
        if l.text:find(token, 1, true) then c = c + 1 first = first or l.at end
      end
      return c, first
    end
    local msgs, doubled, after = 0, 0, 0
    for _, m in ipairs(setup.messages) do
      local c, at = count(m)
      if c > 0 then msgs = msgs + 1 end
      if at and at > down then after = after + 1 end
      if c > 1 then doubled = doubled + c - 1 end
    end
    local alarms, late = 0, {}
    for _, al in ipairs(setup.alarms) do
      local c, at = count(al.token)
      if c > 0 then alarms = alarms + 1 late[#late + 1] = ("%.0f"):format(at - al.due) end
      if c > 1 then doubled = doubled + c - 1 end
    end
    local ticks = 0
    for _, l in ipairs(lines(receiver)) do
      if l.text:find(setup.every, 1, true) and l.at > back then ticks = ticks + 1 end
    end
    out["restart: messages kept of 3"] = msgs
    out["restart: messages still queued at the restart"] = after
    out["restart: alarms kept of 2"] = alarms .. (#late > 0 and (" (late " .. table.concat(late, ",") .. "s)") or "")
    out["restart: recurring ticks after restart"] = ticks
    out["restart: doubled"] = doubled
  end)
  if not stop_server(pid) then print("WARNING: throwaway server " .. pid .. " didn't stop; kill -TERM " .. pid) end
  sh("rm -rf " .. q(base .. "/" .. tag) .. " " .. q(root))
  if not ok then error(err, 0) end
  return out
end

-- Runs inside the throwaway server (part=restart-setup): a sender and a
-- receiver, two one-shot alarms and a recurring one, then three messages.
-- Prints SETUP {json} and returns, leaving everything queued.
local function restart_setup()
  write_catlog()
  local s = Scratch.new(a.work)
  local ctx = { scripts = a.scripts, s = s }
  local from, to = s:catlog("sender"), s:catlog("receiver")
  local setup = { log = to.log, alarms = {}, messages = {}, every = "BAKE every " .. a.nonce .. " END" }
  for i, delay in ipairs({ 25, 30 }) do
    local token = ("BAKE ralarm %s n=%d END"):format(a.nonce, i)
    local ok, out, t0 = run(ctx, "alarm.lua", { ["in"] = delay, block = to.block, message = token }, from)
    assert(ok, "alarm failed: " .. out)
    setup.alarms[i] = { token = token, due = t0 + delay }
  end
  local ok, out = run(ctx, "alarm.lua", { every = 10, block = to.block, message = setup.every }, from)
  assert(ok, "recurring alarm failed: " .. out)
  for i = 1, 3 do
    local token = ("BAKE rmsg %s n=%d END"):format(a.nonce, i)
    ok, out = run(ctx, "send.lua", { block = to.block, message = token }, from)
    assert(ok, "send failed: " .. out)
    setup.messages[i] = token
  end
  print("SETUP " .. rex.json.encode(setup))
end

-- Run ----------------------------------------------------------------------------

math.randomseed(os.time())

if a.part == "restart-setup" then return restart_setup() end

assert(a.skill, "usage: rex do tests/live/bakeoff.lua skill=<checkout>/skills/rex-teams [only=send,alarm,failure,concurrent,load,fanout,restart] [runs=3] [tag=NAME]")
local skill = tostring(a.skill):gsub("/+$", "")
local runs = tonumber(a.runs) or 1
local pick = {}
for name in tostring(a.only or table.concat(order, ",")):gmatch("[^,]+") do
  assert(metrics[name], "unknown metric " .. name)
  pick[name] = true
end
write_catlog()
local tag = a.tag or (io.open(skill .. "/scripts/postman.lua") and "v08" or "v07")
local scripts, root, v08, postman_session = copy_skill(skill, tag)
local repo = self:match("^(.*[/\\])") .. "../.."
print(("bakeoff: %s (%s), copy %s, root %s"):format(skill, v08 and "v0.8.0" or "v0.7.0", scripts, root))

-- Close the copy's postman, which lives in its own session.
local function close_postman()
  for _, s in ipairs(call("session.list", {}).sessions) do
    if s.label == postman_session then pcall(call, "session.destroy", { session_id = s.session_id }) end
  end
end

local results, names = {}, {}
local function record(run_no, values)
  for k, v in pairs(values) do
    if not results[k] then results[k] = {} names[#names + 1] = k end
    results[k][run_no] = v
  end
end
local loads = {}
local failed
for run_no = 1, runs do
  loads[#loads + 1] = "run " .. run_no .. " start " .. loadavg()
  -- One scratch session per run, cleared after each metric.
  local s = Scratch.new(base .. "/" .. tag .. "/work")
  for _, name in ipairs(order) do
    if pick[name] then
      local ctx = { skill = skill, scripts = scripts, tag = tag, s = s, nonce = ("%s%d%d"):format(tag, run_no, os.time() % 100000), cwd = repo }
      print(("run %d: %s (load %s)"):format(run_no, name, loadavg()))
      local ok, values = pcall(metrics[name], ctx)
      pcall(s.clear, s)
      if ok then
        record(run_no, values)
        for k, v in pairs(values) do print(("  %s = %s"):format(k, tostring(v))) end
      else
        failed = true
        print("  " .. name .. " stopped: " .. tostring(values))
        record(run_no, { [name .. ": error"] = tostring(values):sub(1, 80) })
      end
    end
  end
  s:destroy()
  close_postman()
  loads[#loads + 1] = "run " .. run_no .. " end " .. loadavg()
end
close_postman()
sh("rm -rf " .. q(base .. "/" .. tag) .. " " .. q(root))
sh("rmdir " .. q(base) .. " 2>/dev/null || true; [ -d " .. q(base) .. " ] && rm -f " .. q(catlog) .. "; rmdir " .. q(base) .. " 2>/dev/null || true")

local function cell(v)
  if type(v) == "number" then return ((math.abs(v) < 10 and v ~= math.floor(v)) and "%.2f" or "%.0f"):format(v) end
  return v == nil and "" or tostring(v)
end
table.sort(names)
print("")
print(("bakeoff: %s, %d run(s)"):format(v08 and "v0.8.0" or "v0.7.0", runs))
for _, l in ipairs(loads) do print("load average: " .. l) end
local head = "| metric |"
for i = 1, runs do head = head .. " run " .. i .. " |" end
print(head .. " median |")
print(("|---|" .. ("---|"):rep(runs + 1)))
for _, k in ipairs(names) do
  local row = "| " .. k .. " |"
  local vals = {}
  for i = 1, runs do
    row = row .. " " .. cell(results[k][i]) .. " |"
    vals[i] = results[k][i]
  end
  print(row .. " " .. cell(median(vals)) .. " |")
end
if failed then error("bakeoff: a metric stopped early; see above", 0) end
