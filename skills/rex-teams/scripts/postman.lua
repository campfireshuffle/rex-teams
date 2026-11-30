-- One postman per Rex host delivers the queued messages in
-- outbox/<id>.json in the root (lib.root), each of which also holds its delivery
-- state: pasted_at, and a recurring alarm's last tick, k. Every 2 s it reads the outbox and delivers what's due,
-- oldest first per receiver; deleting a file cancels it. The oldest live
-- block labelled "rex-teams postman" is the postman; it takes that label
-- once it has reported, and OSC 7577 lets Rex start it again after a
-- restart.
--
-- The save rule: save a message before its paste, and write the sender's
-- notice before removing the message. Whatever raises leaves the file as
-- it was on disk.
local dir = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*[/\\])")
local lib = dofile(dir .. "lib.lua")
local mail = dofile(dir .. "mail.lua")
local pane = dofile(dir .. "pane.lua")
local M = {}
M.script = dir .. "postman.lua"

M.poll = 2 -- seconds between passes

-- Delivery -------------------------------------------------------------

-- The one failure rule: a message that can't be delivered for this many
-- seconds past due is dropped, and its sender hears once.
M.deadline = 600

-- The last tick of a recurring alarm due at NOW, 0 before the first. Tick
-- k falls at start + k*every. A fractional every can round down (309 / 10.3
-- gives 29.999...), so that tick goes out one beat later.
local function last_tick(msg, now)
  return math.floor((now - msg.start) / msg.every)
end

-- Whether MSG is due at NOW, by the tick rule in ARCHITECTURE.md (Alarm).
-- A due recurring alarm gets its tick in msg.k.
local function due(msg, now)
  if not msg.every then return now >= (msg.at or msg.posted) end
  local k = last_tick(msg, now)
  if k <= (msg.k or 0) then return false end
  msg.k = k
  return true
end

-- Tell MSG's sender WHAT happened to it, quoting its text. The notice
-- rule: never for a message to yourself. A notice is to its sender too, so
-- it never causes one.
local function tell(msg, what)
  if msg.to.block == msg.from.block then return end
  mail.notice(msg.from, "Message " .. msg.id .. " to " .. msg.to.name .. " " .. what .. ". It said: " .. msg.text)
end

-- ERR on one line, as a notice is, though Rex's errors can span several.
local function one_line(err)
  return (tostring(err):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

-- MSG can't go: its sender hears WHAT, and it's deleted.
local function give_up(msg, what)
  tell(msg, what)
  mail.remove(msg.id)
end

-- MSG is over, and is never tried again. WHAT, if set, is what went wrong;
-- its sender hears it. A recurring alarm drops only this tick, and a
-- deleted file stays deleted.
local function finish(msg, what)
  if what then
    print("postman: " .. msg.id .. " " .. what)
    tell(msg, what .. ". It won't be sent again")
  end
  if not msg.every then return mail.remove(msg.id) end
  msg.pasted_at = nil
  mail.write(msg, true)
end

-- Deliver MSG as far as it can go at NOW, os.time(). Returns true if MSG
-- is due and held, so the rest of its receiver's queue waits.
function M.deliver(msg, now)
  if msg.pasted_at then return finish(msg, "may not have arrived: the postman stopped between its paste and its Enter") end
  if not due(msg, now) then return end

  local reached, there, why = pcall(pane.exists, msg.to)
  if not reached then
    -- The one failure rule. A recurring alarm's tick k fell due at start + k*every.
    local due_at = msg.every and msg.start + msg.k * msg.every or msg.at or msg.posted
    if now - due_at < M.deadline then return true end -- held
    return finish(msg, ("can't be delivered: Rex couldn't reach it for %g minutes after it was due: %s"):format(M.deadline / 60, one_line(there)))
  end
  if not there then return give_up(msg, "can't be delivered: " .. why) end
  if msg.files then
    local copied, err = pcall(pane.attach, msg.to, msg.files, msg.id)
    if not copied then return give_up(msg, "wasn't sent, because its files couldn't be copied: " .. one_line(err)) end
  end

  -- Saved first, so a postman that stops mid-paste never pastes it again,
  -- and a message its sender deleted isn't pasted.
  msg.pasted_at = now
  if not mail.write(msg, true) then return end
  local ok, err = pcall(pane.type, msg.to, msg.head .. msg.text)
  if ok then return finish(msg) end
  finish(msg, "may not have arrived: " .. one_line(err))
end

-- Singleton ------------------------------------------------------------

-- The label of the sessions that belong to rex-teams alone.
M.session = "rex-teams"

-- Whether BLOCK, in SESSION, is running `rex`. After a Rex restart, a
-- postman that had stopped comes back as a shell. A block that closed since
-- it was listed isn't running anything; any other failure raises.
local function runs_rex(session, block)
  local ok, p = pcall(lib.call, "block.method", { session_id = session, block_id = block, method = "process", args = {} })
  if not ok then
    if tostring(p):find("code=not_found", 1, true) then return false end
    error(p, 0)
  end
  return not p.last_exit and p.foreground ~= nil and p.foreground.name == "rex"
end

-- Every block in the rex-teams sessions, as { session, block, live }. Rex
-- is the record: a postman is a block labelled "rex-teams postman", and
-- it's live while it runs `rex`. It takes the label only after it has
-- reported, so a postman that fails at start never counts. Labels can
-- repeat, so every rex-teams session counts.
local function blocks()
  local out = {}
  for _, s in ipairs(lib.call("session.list", {}).sessions) do
    if s.label == M.session then
      lib.attach(s.session_id)
      for _, b in ipairs(lib.call("session.list_blocks", { session_id = s.session_id }).blocks) do
        local live = b.label == "rex-teams postman" and runs_rex(s.session_id, b.block_id)
        out[#out + 1] = { session = s.session_id, block = b.block_id, live = live }
      end
    end
  end
  return out
end

-- The live postmen's block IDs, oldest first.
function M.live()
  local out = {}
  for _, b in ipairs(blocks()) do
    if b.live then out[#out + 1] = b.block end
  end
  -- Block IDs are time-ordered.
  table.sort(out)
  return out
end

-- The collector (decision 012). The owner of each file cleans it up when
-- its job is done; this reclaims what's left. Each row is a folder in the
-- root and the owner that keeps an entry in it, a block or a queued
-- message. An entry whose owner is gone goes once it's older than the
-- row's grace, so one written just before its block or message exists
-- stays. A kind of file is one more row.
local function block_named(name) return "block:" .. name end
M.rows = {
  { folder = "stage", grace = 10 * 60, owner = function(id) return id end },
  { folder = "inbox", grace = 10 * 60, owner = block_named },
  { folder = "depth", grace = 10 * 60, owner = block_named },
  -- spawn.lua writes the task's block in it.
  { folder = "tasks", grace = 7 * 24 * 3600, owner = function(task)
    local f = io.open(lib.path("tasks", task, "block"))
    if not f then return end
    local block = f:read("*l")
    f:close()
    return block
  end },
}
M.tidy_every = 3600 -- seconds between collections

-- Whether OWNER, a block ID or a message ID, is still there: a block Rex
-- has, or a message in the outbox.
local function there(owner)
  if not owner then return false end
  if owner:find("^block:") then
    return lib.call("target.resolve", { queries = { owner }, kinds = { "block" } }).results[1].status == "resolved"
  end
  local f = io.open(mail.file(owner))
  if f then f:close() end
  return f ~= nil
end

-- Clean up: close every block in the rex-teams sessions that isn't
-- running `rex` (dead postmen, losers, shells a restart brought back),
-- then sweep the rows. A postman runs `rex` before it takes its label, so
-- one that's starting, or that went live since the listing, stays.
-- Windows has no find, so its rows aren't swept yet.
function M.tidy()
  for _, b in ipairs(blocks()) do
    if not runs_rex(b.session, b.block) then
      lib.call("block.close", { session_id = b.session, block_id = b.block })
    end
  end
  if lib.windows then return end
  for _, row in ipairs(M.rows) do
    local folder = lib.path(row.folder)
    lib.mkdir(folder)
    local old = assert(rex.exec({ "find", folder, "-mindepth", "1", "-maxdepth", "1", "-mmin", "+" .. row.grace / 60 }))
    lib.need(old.ok, "can't list " .. folder .. ": " .. tostring(old.stderr))
    for path in old.stdout:gmatch("[^\n]+") do
      if not there(row.owner(path:sub(#folder + 2))) then rex.exec({ "rm", "-rf", path }) end
    end
  end
end

-- The session that holds the postman's block, made if it's missing.
local function home()
  for _, s in ipairs(lib.call("session.list", {}).sessions) do
    if s.label == M.session then return s.session_id end
  end
  return lib.call("session.create", { label = M.session }).session_id
end

-- The lock ensure holds while it starts a postman, so senders that find
-- none at once start just one between them. A sender holds it for about a
-- second, and at most the 5 s its start can take, so a lock held for 30 s
-- was left by a sender that was killed: break it.
local lock_path = lib.path("postman.lock")
local function unlock()
  rex.exec(lib.windows and { "cmd", "/c", "rmdir", lock_path } or { "rmdir", lock_path })
end
local function lock()
  lib.mkdir(lib.root)
  local waited = 0
  while not assert(rex.exec(lib.windows and { "cmd", "/c", "mkdir", lock_path } or { "mkdir", lock_path })).ok do
    if waited >= 30 then
      print("postman: breaking a lock held for 30s: " .. lock_path)
      unlock()
    end
    rex.sleep(0.05)
    waited = waited + 0.05
  end
end

-- Start a postman and wait until it's live, unless one went live while
-- ensure waited for the lock. Returns why it didn't start, or nil.
local function start()
  if M.live()[1] then return end
  local session = home()
  lib.attach(session)
  local block = lib.call("session.new_block", {
    session_id = session,
    flavor = "com.superlogical.terminal.shell",
    -- A postman that stops leaves its block, and its error, in place.
    options = { command = { "rex", "do", M.script, "--args", "{}" }, exit = { on_completion = false } },
  }).block_id
  local hint = " See why with: rex capture -s " .. session .. " -b " .. block
  for _ = 1, 100 do
    if M.live()[1] then return end
    -- A postman that finds an older one closes its own block, so this call
    -- can fail; the next check then finds the older one.
    local asked, p = pcall(lib.call, "block.method", { session_id = session, block_id = block, method = "process", args = {} })
    if asked and p.last_exit then return "the postman didn't start, so nothing was queued." .. hint end
    rex.sleep(0.05)
  end
  return "the postman didn't start within 5s, so nothing was queued." .. hint
end

-- Make sure this host's postman is running, starting it if not. Raises if
-- it doesn't start.
function M.ensure()
  if M.live()[1] then return end
  lock()
  local why = start()
  unlock()
  if why then error(why, 0) end
end

-- OSC 7577 -------------------------------------------------------------

local function b64(s)
  local abc = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  local out = {}
  for i = 1, #s, 3 do
    local x, y, z = s:byte(i, i + 2)
    local n = x * 65536 + (y or 0) * 256 + (z or 0)
    local function digit(shift) local d = math.floor(n / shift) % 64 return abc:sub(d + 1, d + 1) end
    out[#out + 1] = digit(262144) .. digit(4096) .. (y and digit(64) or "=") .. (z and digit(1) or "=")
  end
  return table.concat(out)
end

-- Tell Rex how to start the postman again (OSC 7577). The owner is this
-- `rex do`, the shell's parent. The token stays in the shell's environment,
-- never on a command line. Rex doesn't resume programs on Windows.
function M.report()
  if lib.windows then return end
  if not os.getenv("OSC7577_TOKEN") then error("postman failed: OSC7577_TOKEN isn't set, so Rex can't resume the postman", 0) end
  local argv = {}
  for i, word in ipairs({ "rex", "do", M.script, "--args", "{}" }) do argv[i] = b64(word) end
  local r = assert(rex.exec({ "sh", "-c", 'body="pid=$PPID:time=$1:$2"; printf "%s:mac=" "$body"; '
    .. 'printf "%s:%s" "$body" "$OSC7577_TOKEN" | sha256sum | cut -c1-64', "sh", tostring(os.time()), "argv=" .. table.concat(argv, ",") }))
  local body = r.ok and r.stdout:match("^(pid=%d+:.*:mac=%x+)%s*$")
  if not body then
    error("postman failed: its OSC 7577 report failed: " .. tostring(r.stderr ~= "" and r.stderr or r.stdout), 0)
  end
  io.stdout:write("\27]7577;", body, "\27\\")
  io.stdout:flush()
end

-- The worker ---------------------------------------------------------------

function M.run()
  local me_session, me = lib.me()
  lib.attach(me_session)
  local function quit(why)
    print("postman: " .. why)
    lib.call("block.close", { session_id = me_session, block_id = me })
    rex.stop(0)
  end
  -- The oldest live postman delivers; a newer one quits before it reports.
  local live = M.live()
  if live[1] and live[1] < me then return quit("an older postman is running") end
  M.report()
  lib.call("session.set_block_label", { session_id = me_session, block_id = me, label = "rex-teams postman" })
  -- At start, then hourly. A failed cleanup mustn't stop delivery.
  local tidied_at
  local function tidy()
    tidied_at = os.time()
    local tidied, err = pcall(M.tidy)
    if not tidied then print("postman: cleanup failed: " .. tostring(err)) end
  end
  tidy()
  print("postman: delivering " .. mail.dir())

  local said -- the error the last pass stopped on
  local function pass()
    if os.time() - tidied_at >= M.tidy_every then tidy() end
    local ok, err = pcall(function()
      -- A receiver is held once a message to it is due and isn't over, so
      -- its messages arrive in order.
      local held = {}
      for _, msg in ipairs(mail.list()) do
        local key = (msg.to.host or "") .. " " .. msg.to.block
        if not held[key] then
          local done, holds = pcall(M.deliver, msg, os.time())
          -- Its file is as it was, so the next pass tries it again, before
          -- the rest of its queue.
          if not done then print("postman: " .. msg.id .. ": " .. tostring(holds)) end
          held[key] = not done or holds
        end
      end
    end)
    -- A file someone broke stops every pass until it's deleted: say so once.
    if ok then
      said = nil
    elseif err ~= said then
      print("postman: " .. tostring(err))
      said = err
    end
    rex.after(M.poll, pass)
  end

  pass()
end

if debug.getinfo(2) then return M end
M.run()
