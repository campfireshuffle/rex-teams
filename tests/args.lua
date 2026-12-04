-- Run from the repo root with `luajit tests/args.lua` or `lua5.1 tests/args.lua`.
-- rex do types key=value by how the value looks (#55, #60): 77e564 arrives
-- as the number inf, 1.50 as 1.5, false as a boolean, {"a":1} as a table.
-- Each script must refuse such a value for a text or ID argument, naming
-- the argument, the type it got and --args, and still take its numbers.
local real_dofile = dofile
rex = { args = {} }
local lib = real_dofile("skills/rex-teams/scripts/lib.lua")
dofile = function(path)
  if path:match("/lib%.lua$") then return lib end
  if path:match("/postman%.lua$") then return { mail = {} } end
  return real_dofile(path)
end
-- Stop each script once lib.args has accepted its arguments.
local real_args = lib.args
lib.args = function(...)
  real_args(...)
  error("accepted", 0)
end

local function run(script, args)
  rex.args = args
  local ok, err = pcall(real_dofile, "skills/rex-teams/scripts/" .. script .. ".lua")
  assert(not ok, script .. " ran past lib.args")
  return err
end
local function accepts(script, args)
  local err = run(script, args)
  assert(err == "accepted", script .. " refused: " .. tostring(err))
end
local function refuses(script, args, key, kind)
  local err = run(script, args)
  assert(err ~= "accepted", script .. " took " .. key .. "= as a " .. kind)
  assert(err:find(key .. "= arrived as a " .. kind, 1, true), "error doesn't name " .. key .. "= and " .. kind .. ": " .. err)
  assert(err:find("--args '{\"" .. key .. "\":", 1, true), "error doesn't show --args: " .. err)
end

local count, failed = 0, 0
local function check(name, fn)
  count = count + 1
  local ok, err = pcall(fn)
  if ok then print("ok " .. count .. " - " .. name) else
    failed = failed + 1
    print("not ok " .. count .. " - " .. name .. ": " .. tostring(err))
  end
end

local inf = math.huge
local retyped = { 1000, 1.5, inf, true, false, { a = 1 } }

check("send.lua refuses a block, host, message or file rex do retyped", function()
  for _, value in ipairs(retyped) do
    for _, key in ipairs({ "block", "host", "message" }) do
      local args = { block = "b", message = "m" }
      args[key] = value
      refuses("send", args, key, type(value))
    end
  end
  refuses("send", { block = "b", message = "m", file = 1 }, "file", "number")
  refuses("send", { block = "b", message = "m", file = true }, "file", "boolean")
end)

check("send.lua names the value rex do gave it", function()
  local err = run("send", { block = inf, message = "m" })
  assert(err:find("block= arrived as a number (inf)", 1, true), err)
end)

check("send.lua takes strings, and a list of paths for file", function()
  accepts("send", { block = "77e564", message = "1.50", host = "h" })
  accepts("send", { block = "b", message = "m", file = "a" })
  accepts("send", { block = "b", message = "m", file = { "a", "b" } })
end)

check("send.lua refuses a file list that isn't a list of strings", function()
  refuses("send", { block = "b", message = "m", file = {} }, "file", "table")
  refuses("send", { block = "b", message = "m", file = { a = "x" } }, "file", "table")
  refuses("send", { block = "b", message = "m", file = { "a", 2 } }, "file", "table")
end)

check("alarm.lua refuses a message, block or cancel rex do retyped", function()
  for _, value in ipairs(retyped) do
    refuses("alarm", { ["in"] = 60, message = value }, "message", type(value))
    refuses("alarm", { ["in"] = 60, message = "m", block = value }, "block", type(value))
    refuses("alarm", { cancel = value }, "cancel", type(value))
  end
end)

check("alarm.lua takes its numbers and list=true", function()
  accepts("alarm", { ["in"] = 60, message = "m", block = "b" })
  accepts("alarm", { every = 10, message = "m" })
  accepts("alarm", { list = true })
  accepts("alarm", { cancel = "1700000000-abcdefgh" })
end)

check("spawn.lua refuses a name, cwd, task, command or split rex do retyped", function()
  for _, value in ipairs(retyped) do
    for _, key in ipairs({ "name", "cwd", "task", "command", "split" }) do
      local args = { name = "n", cwd = ".", task = "t.md", command = "claude" }
      args[key] = value
      refuses("spawn", args, key, type(value))
    end
  end
end)

check("spawn.lua takes depth as a number", function()
  accepts("spawn", { name = "n", cwd = ".", task = "t.md", command = "claude", depth = 2, split = "right" })
end)

check("team.lua refuses a host rex do retyped", function()
  for _, value in ipairs(retyped) do refuses("team", { host = value }, "host", type(value)) end
  accepts("team", { host = "h" })
  accepts("team", {})
end)

dofile = real_dofile
print(count - failed .. "/" .. count .. " passed")
if failed > 0 then os.exit(1) end
