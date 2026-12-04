-- Run from the repo root with `lua5.1 tests/send_command.lua`.
-- Runs generated send commands through /bin/sh with a fake `rex` that prints its argv.
local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local function read(path)
  local f = assert(io.open(path))
  local value = f:read("*a")
  f:close()
  return value
end
local function write(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end
local function sh(line)
  assert(os.execute(line) == 0, line)
end
local tmp = os.tmpname()
os.remove(tmp)
local root = tmp .. " it's \"$HOME\" `x` $(y) ↳ café"
sh("mkdir -p " .. quote(root .. "/bin") .. " " .. quote(root .. "/scripts"))
write(root .. "/bin/rex", '#!/bin/sh\nfor a in "$@"; do printf "%s\\n" "$a"; done\n')
sh("chmod +x " .. quote(root .. "/bin/rex"))

local lib = dofile("skills/rex-teams/scripts/lib.lua")
lib.dir = root .. "/scripts/"
local canary = root .. "/canary"

-- The words the shell hands to rex when it runs `command`.
local function argv(command)
  local script, out = root .. "/cmd.sh", root .. "/out"
  write(script, command .. "\n")
  sh("PATH=" .. quote(root .. "/bin") .. ':"$PATH" /bin/sh ' .. quote(script) .. " >" .. quote(out))
  local words = {}
  for word in read(out):gmatch("([^\n]*)\n") do words[#words + 1] = word end
  return words
end
-- The keys send.lua takes, as it lists them.
local send_keys = {}
local send_usage = read("skills/rex-teams/scripts/send.lua"):match('lib%.args%("([^"]+)"')
assert(send_usage, "send.lua doesn't give lib.args its usage")
-- HOST, if given, must arrive as host=HOST before block=. send.lua must take
-- every key the command passes.
local function arrives(command, message, host)
  local words = argv(command)
  local args = {}
  for i = 3, #words do
    local key, value = words[i]:match("^(%w+)=(.*)")
    args[assert(key, words[i])] = value
  end
  rex = rex or {}
  rex.args = args
  lib.args(send_usage)
  if host then
    assert(table.remove(words, 3) == "host=" .. host, "host changed: " .. command)
  end
  assert(#words == 4, "expected 4 words, got " .. #words .. ": " .. command)
  assert(words[1] == "do" and words[2] == lib.dir .. "send.lua", "script path changed: " .. tostring(words[2]))
  assert(words[3] == "block=block:b1")
  assert(words[4] == "message=" .. message, "message changed: " .. tostring(words[4]))
  assert(not io.open(canary), "the shell ran text from the command")
end

local count = 0
local function check(name, fn)
  fn()
  count = count + 1
  print("ok " .. count .. " - " .. name)
end
local tricky = {
  "plain words",
  "it's a \"quote\" and 'another'",
  "$HOME ${HOME} $1 $$ $(touch " .. canary .. ")",
  "`touch " .. canary .. "` ; touch " .. canary .. " && echo | cat",
  "↳ café 🚀 naïve \\n \\ back\\slash",
  "* ? [a] ~ # !! %s %",
  "",
}
check("messages and script paths arrive literally through /bin/sh", function()
  for _, message in ipairs(tricky) do
    arrives(lib.send_command("block:b1", message), message)
  end
end)
check("agents can fill in a placeholder by editing the command text", function()
  for _, placeholder in ipairs({ "<reply>", "<message>", "MESSAGE" }) do
    local template = lib.send_command("block:b1", placeholder)
    local filled = template:gsub(placeholder:gsub("%p", "%%%0"), "Done, it'\\''s in /tmp/x $HOME")
    arrives(filled, "Done, it's in /tmp/x $HOME")
  end
end)
check("R8 the reply command in a message header runs as written, naming the sender's host by ID", function()
  local real_dofile = dofile
  dofile = function(path)
    if path:match("/lib%.lua$") then return lib end
    return real_dofile(path)
  end
  local mail = real_dofile("skills/rex-teams/scripts/postman.lua").mail
  dofile = real_dofile
  lib.target = function(_, block) return "session:test", block end
  lib.name = function() return "it's `me` $HOME" end
  lib.locate = function() return {} end
  lib.host_id = function() return "host-id" end
  local msg
  mail.write = function(m) msg = m end
  mail.post({ id = "1-abcd", from = "block:b1", to = "block:peer", text = "hi" })
  assert(msg.head:find("[from it's `me` $HOME", 1, true) == 1, msg.head)
  local command = assert(msg.head:match("Reply by running: (.*)%] $"), msg.head)
  arrives(command, "<reply>", "host-id")
end)
check("a host label runs as written", function()
  for _, message in ipairs(tricky) do
    arrives(lib.send_command("block:b1", message, "ws 1"), message, "ws 1")
  end
end)
check("R8 send.lua under the home folder is named from ~, so the command runs on any host with the skill in the same place", function()
  local home = root .. "/home dir"
  sh("mkdir -p " .. quote(home .. "/.agents/skills/rex-teams/scripts"))
  local real_getenv = os.getenv
  os.getenv = function(k) if k == "HOME" then return home end return real_getenv(k) end
  local l = dofile("skills/rex-teams/scripts/lib.lua")
  os.getenv = real_getenv
  l.dir = home .. "/.agents/skills/rex-teams/scripts/"
  local command = l.send_command("block:b1", "hi")
  assert(command:find("rex do ~/'.agents/skills/rex-teams/scripts/send.lua' ", 1, true) == 1, command)
  -- The shell reads ~ as the receiver's own home.
  local words = argv("HOME=" .. quote(home) .. "; " .. command)
  assert(words[2] == home .. "/.agents/skills/rex-teams/scripts/send.lua", words[2])
end)
sh("rm -rf " .. quote(root))
print("Passed " .. count .. " send command trials through /bin/sh.")
