-- Start a subagent in a background Rex tab, or a pane beside the caller, and
-- tell it how to report back.
--
--   rex do <skill>/scripts/spawn.lua name=NAME cwd=DIR task=FILE command="AGENT [ARGS...]" [depth=N] [split=SIDE]
--
-- command starts the agent CLI; its words are split on spaces. A {prompt}
-- word is replaced with the agent's first prompt; without one, the prompt
-- goes last. depth is how many levels of subagents it may start below
-- itself (default 0). split=right, left, above, or below opens a pane on
-- that side of the caller instead of a tab. It writes nothing, so it works
-- in a sandbox.
local lib = dofile(debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*[/\\])") .. "lib.lua")
local a = lib.args('spawn.lua name=NAME cwd=DIR task=FILE command="AGENT [ARGS...]" [depth=N] [split=SIDE]')
lib.need(a.name and a.cwd and a.task and a.command, lib.usage)
local sides = {
  right = { "horizontal", "after" }, left = { "horizontal", "before" },
  below = { "vertical", "after" }, above = { "vertical", "before" },
}
local split = a.split and sides[tostring(a.split)]
lib.need(not a.split or split, "split must be right, left, above, or below")
local depth = a.depth or 0
-- A subagent's limit came on its command line as REX_TEAMS_DEPTH, since
-- spawn.lua writes nothing (decision 014). Agents the user starts have
-- none, so they have no limit.
local allowed = os.getenv("REX_TEAMS_DEPTH")
if allowed and allowed ~= "" then
  allowed = lib.need(tonumber(allowed), "REX_TEAMS_DEPTH=" .. allowed .. " isn't a number")
  lib.need(allowed > 0, "your parent didn't allow you to start subagents. Do the task yourself, or report blocked")
  depth = math.min(depth, allowed - 1)
end

local session, me = lib.me()

-- Resolve cwd and task the way a program in this terminal would, so . and ~ work.
local dir = lib.call("block.method", { session_id = session, block_id = me, method = "list_dir", args = { path = tostring(a.cwd), limit = 1 } })
assert(dir.status == "ok", "cwd " .. tostring(a.cwd) .. " isn't a folder")
local worktree = lib.worktree(dir.path)
local task = lib.locate(session, me, { tostring(a.task) })[1]
local report = lib.dir .. "report.md"

-- The child reads the parent's task file and the skill's report.md; what's
-- its own goes in the kickoff. The child fills in its block when it reports,
-- because the block doesn't exist until new_window returns.
local nesting = depth > 0
  and ("You may start subagents of your own with the rex-teams skill, up to " .. depth .. " level(s) below you. Report only after they have reported to you.")
  or "Do this task yourself. You can't start subagents."
-- The close command is the parent's, so the report marks it as such: a
-- child reads an unmarked step in its kickoff as its own.
local notify = lib.send_command(me, tostring(a.name) .. " STATUS: SUMMARY. For my parent, if this is completed and checks out: rex block close -s " .. session .. " ")
  .. '"$REX_BLOCK"'
local checkout = ""
if worktree then
  checkout = " It's a linked worktree on " .. (worktree.branch == "detached HEAD" and "a detached HEAD." or "branch " .. worktree.branch .. ".")
end
-- The rule goes first: Rex's own skill tells agents to name their session,
-- and a subagent may do so before reading on.
local kickoff = "You are a subagent. Don't rename the Rex session or your tab or pane, even when Rex asks you to name your session. Read " .. task .. " for your task and " .. report .. " for how to report back."
kickoff = kickoff .. " Work in " .. dir.path .. "." .. checkout .. " " .. nesting .. " Report with: " .. notify

local argv, placed = { "env", "REX_TEAMS_DEPTH=" .. depth }, false
for word in tostring(a.command):gmatch("%S+") do
  if word == "{prompt}" then word, placed = kickoff, true end
  argv[#argv + 1] = word
end
if not placed then argv[#argv + 1] = kickoff end

-- Rex trims leading whitespace; a zero-width space preserves the indent.
local indent_marker = "\226\128\139"
local function level(label)
  local indent = (label or ""):gsub("^" .. indent_marker, ""):match("^( *)↳")
  return indent and #indent / 4 + 1 or 0
end
local windows = lib.tabs(session)
local parent, parent_level = nil, 0
for i, tab in ipairs(windows) do
  for _, b in ipairs(tab.blocks) do
    if b.block_id == me then parent, parent_level = i, level(lib.label(tab, b)) end
  end
end
local label = indent_marker .. ("    "):rep(parent_level) .. "↳ " .. a.name .. (worktree and " (w)" or "")

-- Pane children stack in one column beside the parent (a row for above
-- and below), in spawn order and equal sizes, so the parent keeps half its
-- pane however many it starts (decision 015). The first splits the parent;
-- each later one joins the smallest part of the layout that holds the
-- parent's other pane children and not the parent.
local anchor, axis, side, ratio = me, split and split[1], split and split[2], 0.5
if split and parent then
  local tab, labels, kids = windows[parent], {}, 0
  local function kid(id) return id ~= me and level(labels[id]) == parent_level + 1 end
  for _, b in ipairs(tab.blocks) do
    labels[b.block_id] = lib.label(tab, b)
    if kid(b.block_id) then kids = kids + 1 end
  end
  -- How many of the parent's pane children NODE holds, and whether it holds the parent.
  local function walk(node)
    local n, mine = kid(node.block_id) and 1 or 0, node.block_id == me
    if node.split then
      local n1, mine1 = walk(node.split.before)
      local n2, mine2 = walk(node.split.after)
      n, mine = n1 + n2, mine1 or mine2
    end
    if kids > 0 and n == kids and not mine and anchor == me then
      anchor, side, ratio = node.block_id or node.split.split_id, "after", kids / (kids + 1)
      axis = node.split and node.split.direction or (split[1] == "horizontal" and "vertical" or "horizontal")
    end
    return n, mine
  end
  for _, layer in ipairs(tab.layers or {}) do
    if layer.layout then walk(layer.layout) end
  end
end

local layout = rex.layout.block{
  flavor = "com.superlogical.terminal.shell",
  label = label,
  options = { command = argv, cwd = dir.path, exit = { on_completion = false } },
}
local created
if split then
  created = lib.call("session.new_split", {
    session_id = session, anchor_id = anchor, direction = axis, side = side, ratio = ratio, focus = false, layout = layout,
  })
else
  created = lib.call("session.new_window", { session_id = session, window_label = label, focus = false, layout = layout })
end
local window, block = created.window_id, created.block_ids[1]

-- Rex adds new tabs at the end. Move this one after the parent and the
-- subagents already under it (the deeper tabs that follow it). This runs last
-- and may fail, for example if that tab just closed: the tab then stays at
-- the end, and the subagent still has everything it needs.
if not split then
  local next_tab = (parent or #windows) + 1
  while windows[next_tab] and level(lib.label(windows[next_tab], windows[next_tab].blocks[1])) > parent_level do
    next_tab = next_tab + 1
  end
  if windows[next_tab] then
    rex.call("session.move_window", { session_id = session, window_id = window, before_window_id = windows[next_tab].id })
  end
end

print("started subagent: " .. tostring(a.name) .. "; message it with: " .. lib.send_command(block, "<message>"))
if worktree then
  print("branch: " .. worktree.branch)
  print("worktree: " .. worktree.path)
end
