-- Set an alarm: a message to an agent, at a time or repeating.
--
--   rex do <skill>/scripts/alarm.lua in=SECONDS message='MESSAGE' [block=BLOCK]
--   rex do <skill>/scripts/alarm.lua every=SECONDS message='MESSAGE' [block=BLOCK]
--   rex do <skill>/scripts/alarm.lua list=true
--
-- every= is at least 10 seconds; in= is any positive number.
-- The target defaults to the calling agent. Alarms reach this host only, so
-- host=, like any argument not shown above, is refused. An alarm is a queued
-- message with a time; the postman delivers it as it does every message, by
-- the tick rule in ARCHITECTURE.md (Alarm). Cancel one by deleting its file,
-- which it prints.
local dir = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*[/\\])")
local lib = dofile(dir .. "lib.lua")
local mail = dofile(dir .. "mail.lua")
local a = lib.args({ "in", "every", "message", "block", "list" })
local need = lib.need

if a.list then
  local _, me = lib.me()
  for _, msg in ipairs(mail.list()) do
    if (msg.at or msg.every) and msg.from.block == me then
      print(msg.id .. "  " .. (msg.every and ("every " .. msg.every .. "s") or ("at " .. os.date("%H:%M:%S", msg.at)))
        .. "  to " .. msg.to.name .. ": " .. msg.text)
      print("  cancel: rm " .. mail.file(msg.id))
    end
  end
  return
end

local seconds = a["in"] or a.every
need(seconds ~= nil and not (a["in"] and a.every), "pass one of in=SECONDS or every=SECONDS")
need(type(seconds) == "number" and seconds > 0, (a.every and "every" or "in") .. "= must be a positive number of seconds")
-- Timers round to whole seconds, so a shorter repeat could lose a tick.
need(not a.every or a.every >= 10, "every= must be at least 10 seconds")
need(a.message ~= nil, "message= is required")
local _, me = lib.me()
local id, name, to = mail.post({ to = a.block and tostring(a.block) or me, text = tostring(a.message),
  at = a["in"] and os.time() + a["in"], every = a.every })
-- Nobody hears that an alarm to yourself can't be delivered.
local contract = to == me and "it arrives here" or "you'll hear back only if it can't be delivered"
print("queued alarm " .. id .. " for " .. name .. "; " .. contract .. ". Cancel it with: rm " .. lib.quote(mail.file(id)))
