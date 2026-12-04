-- Run from the repo root with `luajit tests/docs.lua` or `lua5.1 tests/docs.lua`.
-- SKILL.md claims checked against the scripts it describes.
local function read(path)
  local f = assert(io.open(path))
  local s = f:read("*a")
  f:close()
  return s
end
local skill = read("skills/rex-teams/SKILL.md")
local arch = read("ARCHITECTURE.md")
local count, failed = 0, 0
local function check(name, fn)
  count = count + 1
  local ok, err = pcall(fn)
  if ok then print("ok " .. count .. " - " .. name) else
    failed = failed + 1
    print("not ok " .. count .. " - " .. name .. ": " .. tostring(err))
  end
end

check("SKILL.md quotes the kickoff as spawn.lua writes it", function()
  local expr = assert(read("skills/rex-teams/scripts/spawn.lua"):match("\nlocal kickoff = ([^\n]+)"), "spawn.lua has no kickoff line")
  local build = assert(loadstring("return " .. expr))
  setfenv(build, { task = "<task file>", report = "<skill>/scripts/report.md" })
  local kickoff = build()
  assert(skill:find("`" .. kickoff .. "`", 1, true), "SKILL.md doesn't quote the kickoff: " .. kickoff)
end)

check("SKILL.md mentions -s only if one of its commands uses it", function()
  if not skill:find("`-s`", 1, true) then return end
  for block in skill:gmatch("```sh\n(.-)```") do
    if block:find("%s%-s%s") then return end
  end
  error("SKILL.md describes -s, but none of its commands uses it")
end)

check("every function ARCHITECTURE names for a script is defined in that script", function()
  -- Round 2's redo renamed the delivery policy to deliver(), and the doc kept the old name.
  -- Names come from `script.lua (deliver, run)` lists, and from each
  -- script's row in the File table, `name(` in code spans.
  local named = {}
  for script, list in arch:gmatch("(%w+)%.lua %(([^)]*)%)") do
    for name in list:gmatch("[%w_]+") do table.insert(named, { script, name }) end
  end
  for script, row in arch:gmatch("\n| `(%w+)%.lua` | ([^\n]*)") do
    for span in row:gmatch("`([^`]*)`") do
      for name in span:gmatch("([%w_.]+)%(") do table.insert(named, { script, name:match("[%w_]+$") }) end
    end
  end
  -- And from a script's own section, "## `postman.lua`", whose bullets name its jobs.
  for script, section in arch:gmatch("\n## `(%w+)%.lua`\n(.-)\n## ") do
    for span in section:gmatch("`([^`]*)`") do
      for name in span:gmatch("([%w_.]+)%(") do table.insert(named, { script, name:match("[%w_]+$") }) end
    end
  end
  assert(#named > 0, "ARCHITECTURE.md names no script functions")
  for _, pair in ipairs(named) do
    local script, name = pair[1], pair[2]
    local code = read("skills/rex-teams/scripts/" .. script .. ".lua")
    assert(code:find("function [%w_]+%." .. name .. "%(") or code:find("local function " .. name .. "%("),
      "ARCHITECTURE.md names " .. name .. "() for " .. script .. ".lua, which doesn't define it")
  end
end)

check("SKILL.md gives the reply address for PowerShell too, since Windows is supported", function()
  assert(skill:find("`$env:REX_BLOCK` in PowerShell", 1, true), "SKILL.md names only the POSIX $REX_BLOCK")
end)

check("report.md repeats SKILL.md's don't-rename rule, since a subagent reads report.md", function()
  -- #73: Codex subagents renamed their session; report.md is where they read the rules.
  local rule = assert(skill:match("\n(Don't rename the Rex session[^\n]+)"), "SKILL.md has no don't-rename rule")
  assert(read("skills/rex-teams/scripts/report.md"):find(rule, 1, true), "report.md lacks: " .. rule)
end)

check("SKILL.md explains the worktree marker and branch as the scripts print them", function()
  local marker = assert(read("skills/rex-teams/scripts/spawn.lua"):match('%(worktree and "( %(w%))"'), "spawn.lua has no worktree marker")
  assert(skill:find("`" .. marker .. "`", 1, true), "SKILL.md doesn't explain `" .. marker .. "`")
  local detached = assert(read("skills/rex-teams/scripts/lib.lua"):match('"(detached HEAD)"'), "lib.lua has no detached HEAD branch")
  assert(skill:find("`" .. detached .. "`", 1, true), "SKILL.md doesn't say the branch can read `" .. detached .. "`")
end)

if failed > 0 then os.exit(1) end
print("Passed " .. count .. " doc trials.")
