-- Run from the repo root with `luajit tests/lint.lua` or `lua5.1 tests/lint.lua`.
-- No script names an agent CLI or reads a pane's screen: the postman treats
-- every receiver alike (decision 005). And no script names /tmp or a root
-- of its own: every path goes through lib.path, and lib.lua alone decides
-- the root (decision 012).
local names = { "claude", "codex", "opencode", "anthropic", "openai", "gemini", "aider", "cursor-agent" }
local dir = "skills/rex-teams/scripts/"
local found = {}
local p = io.popen("ls " .. dir)
for name in p:lines() do
  local f = assert(io.open(dir .. name))
  local text = f:read("*a"):lower()
  f:close()
  for _, cli in ipairs(names) do
    if text:find(cli, 1, true) then found[#found + 1] = name .. " names " .. cli end
  end
  -- Pi's name is a common syllable, so look for it as a word.
  if text:find("%f[%w]pi%f[%W]") then found[#found + 1] = name .. " names pi" end
  -- Reading a screen goes through a block's format or capture method, so
  -- no script has either name as a string, however it's quoted.
  for _, call in ipairs({ "format", "capture" }) do
    for _, quoted in ipairs({ "([\"'])" .. call .. "%1", "%[(=*)%[" .. call .. "%]%1%]" }) do
      if text:find(quoted) then found[#found + 1] = name .. " reads a screen (" .. call .. ")" end
    end
  end
end
p:close()
if #found > 0 then
  print("not ok 1 - no script names a CLI or reads a screen: " .. table.concat(found, "; "))
  os.exit(1)
end
print("ok 1 - no script names a CLI or reads a screen")

local roots = {}
p = io.popen("ls " .. dir)
for name in p:lines() do
  local f = assert(io.open(dir .. name))
  local text = f:read("*a")
  f:close()
  local words = { "/tmp", "TEMP", "TMPDIR", "tmpname" }
  if name ~= "lib.lua" then
    for _, w in ipairs({ "rex-teams/", ".local/state", "XDG_STATE_HOME", "LOCALAPPDATA" }) do words[#words + 1] = w end
  end
  for _, w in ipairs(words) do
    if text:find(w, 1, true) then roots[#roots + 1] = name .. " names " .. w end
  end
end
p:close()
if #roots > 0 then
  print("not ok 2 - only lib.lua names the root, and nothing names /tmp: " .. table.concat(roots, "; "))
  os.exit(1)
end
print("ok 2 - only lib.lua names the root, and nothing names /tmp")
-- Rex's Lua has no %f frontier pattern: find returns nil where LuaJIT
-- matches, so a test under LuaJIT passes and the script fails in Rex.
local frontier = {}
p = io.popen("ls " .. dir)
for name in p:lines() do
  local f = assert(io.open(dir .. name))
  if f:read("*a"):find("%f[", 1, true) then frontier[#frontier + 1] = name end
  f:close()
end
p:close()
if #frontier > 0 then
  print("not ok 3 - no script uses %f, which Rex's Lua lacks: " .. table.concat(frontier, ", "))
  os.exit(1)
end
print("ok 3 - no script uses %f, which Rex's Lua lacks")
print("Passed 3 lint trials.")
