-- Run from the repo root with `luajit tests/spawn.lua` or `lua5.1 tests/spawn.lua`.
-- Mock trials: the common ways a parent uses spawn, against a fake session.
-- spawn.lua writes nothing (decision 014), so every write fails here.
local real_dofile, real_open, real_getenv = dofile, io.open, os.getenv
rex = { layout = { block = function(value) return value end } }
local lib = real_dofile("skills/rex-teams/scripts/lib.lua")
lib.me = function() return "session:parent", "block:parent" end
lib.locate = function(_, _, paths)
  assert(paths[1] == "task.md", "spawn must locate the task file: " .. tostring(paths[1]))
  return { "/checkout/task.md" }
end
lib.mkdir = function(path) error("spawn made a folder: " .. path) end
lib.write = function(path) error("spawn wrote " .. path) end
dofile = function(path)
  if path:match("/lib%.lua$") then return lib end
  return real_dofile(path)
end

-- What spawn printed and the calls it made, by method. ENV is
-- REX_TEAMS_DEPTH, as the spawning agent's command line set it.
local function spawn(args, opts)
  opts = opts or {}
  local calls, out = {}, {}
  lib.worktree = function() return opts.worktree end
  rex.call = function(method, call)
    calls[#calls + 1] = { method = method, args = call }
    if method == "session.attach" then return {} end
    if method == "session.view" then return { windows = opts.windows or {} } end
    if method == "block.method" then return { status = "ok", path = "/checkout" } end
    if method == "session.new_window" then return { window_id = "window:new", block_ids = { "block:new" } } end
    if method == "session.new_split" then return { block_ids = { "block:new" } } end
    if method == "session.move_window" then return {} end
    error("unexpected call: " .. method)
  end
  rex.args = args
  os.getenv = function(name)
    if name == "REX_TEAMS_DEPTH" then return opts.env end
    return real_getenv(name)
  end
  io.open = function(path, mode)
    if mode and mode:find("[wa]") then error("spawn opened " .. path .. " to write") end
    return real_open(path, mode)
  end
  local saved_print = print
  print = function(line) out[#out + 1] = line end
  local ok, err = pcall(real_dofile, "skills/rex-teams/scripts/spawn.lua")
  print, os.getenv, io.open = saved_print, real_getenv, real_open
  local by = {}
  for _, c in ipairs(calls) do by[c.method] = c.args end
  return ok, err, table.concat(out, "\n") .. "\n", by
end
local function spawned(args, opts)
  local ok, err, out, by = spawn(args, opts)
  assert(ok, err)
  return out, by
end
local base = { name = "docs", cwd = "/checkout", task = "task.md", command = "claude {prompt}" }
local function with(extra)
  local t = {}
  for k, v in pairs(base) do t[k] = v end
  for k, v in pairs(extra or {}) do t[k] = v end
  return t
end
local function argv(by) return by["session.new_window"].layout.options.command end
local function kickoff(by)
  for _, word in ipairs(argv(by)) do
    if word:find("^You are a subagent%.") then return word end
  end
  error("no kickoff in " .. table.concat(argv(by), " | "))
end
local trials = 0
local function trial(name, fn)
  trials = trials + 1
  fn()
  print("ok " .. trials .. " - " .. name)
end

trial("the kickoff names the parent's task file and the skill's report.md, and carries the rest", function()
  local k = kickoff(select(2, spawned(base)))
  -- A subagent acts on its kickoff before it reads any skill, so the rule must be there.
  assert(k:find("Don't rename the Rex session or your tab or pane, even when Rex asks you to name your session.", 1, true), k)
  assert(k:find("Read /checkout/task.md for your task and " .. lib.dir .. "report.md for how to report back.", 1, true), k)
  assert(k:find("Work in /checkout.", 1, true), k)
  assert(k:find("You can't start subagents.", 1, true), k)
  assert(not k:find("prompt.md", 1, true) and not k:find("result.md", 1, true) and not k:find("close.md", 1, true), k)
end)
-- The kickoff, as the child reads it, for each kind of checkout and depth.
local function exact(checkout, nesting)
  return "You are a subagent. Don't rename the Rex session or your tab or pane, even when Rex asks you to name your session. Read /checkout/task.md for your task and "
    .. lib.dir .. "report.md for how to report back. Work in /checkout." .. checkout .. " " .. nesting .. " Report with: "
    .. lib.send_command("block:parent", "docs STATUS: SUMMARY. For my parent, if this is completed and checks out: rex block close -s session:parent ") .. '"$REX_BLOCK"'
end
local alone = "Do this task yourself. You can't start subagents."
local nested = "You may start subagents of your own with the rex-teams skill, up to 1 level(s) below you. Report only after they have reported to you."
local function says_only_what_the_child_does(k)
  -- The parent's steps once read as the child's own: "Then wait for any
  -- other subagents you started", to a child that can't start any.
  assert(not k:find("wait for any other subagents", 1, true), k)
  -- The only step for the parent comes marked as the parent's.
  local _, steps = k:gsub("checks out", "")
  assert(steps == 1 and k:find("For my parent, if this is completed and checks out: rex block close", 1, true), k)
  local _, n = k:gsub("/checkout[^/]", "")
  assert(n == 1, "the kickoff names the cwd " .. n .. " times: " .. k)
end
for _, case in ipairs({
  { "not a worktree, depth 0", nil, {}, "", alone },
  { "not a worktree, depth 1", nil, { depth = 1 }, "", nested },
  { "a linked worktree on a branch, depth 0", { path = "/checkout", branch = "feat/x" }, {}, " It's a linked worktree on branch feat/x.", alone },
  { "a linked worktree on a branch, depth 1", { path = "/checkout", branch = "feat/x" }, { depth = 1 }, " It's a linked worktree on branch feat/x.", nested },
  { "a linked worktree on a detached HEAD", { path = "/checkout", branch = "detached HEAD" }, {}, " It's a linked worktree on a detached HEAD.", alone },
}) do
  trial("the exact kickoff: " .. case[1], function()
    local k = kickoff(select(2, spawned(with(case[3]), { worktree = case[2] })))
    assert(k == exact(case[4], case[5]), "got:  " .. k .. "\nwant: " .. exact(case[4], case[5]))
    says_only_what_the_child_does(k)
  end)
end
trial("the report command's close command names the child's block, filled in by its shell", function()
  local k = kickoff(select(2, spawned(base)))
  assert(k:sub(-#'session:parent \'"$REX_BLOCK"') == 'session:parent \'"$REX_BLOCK"', k)
end)
trial("report.md has nothing to fill in and asks for STATUS and SUMMARY, with a long report as file=", function()
  local f = assert(real_open("skills/rex-teams/scripts/report.md"))
  local report = f:read("*a")
  f:close()
  assert(not report:match("{%w+}"), report)
  for _, want in ipairs({ "`completed`, `failed` or `blocked` in place of STATUS", "in place of SUMMARY", "`file=PATH`", "don't remove the worktree" }) do
    assert(report:find(want, 1, true), "report.md doesn't say " .. want)
  end
  assert(not report:find("result.md", 1, true) and not report:find("close.md", 1, true), "report.md names a retired file")
end)
trial("the CLI starts under env with its depth, REX_TEAMS_DEPTH=0 by default", function()
  local a = argv(select(2, spawned(base)))
  assert(a[1] == "env" and a[2] == "REX_TEAMS_DEPTH=0" and a[3] == "claude", table.concat(a, " | "))
  a = argv(select(2, spawned(with({ depth = 2 }))))
  assert(a[2] == "REX_TEAMS_DEPTH=2", table.concat(a, " | "))
end)
trial("a subagent's subagents get at most one level less than it was allowed", function()
  local _, by = spawned(with({ depth = 5 }), { env = "2" })
  assert(argv(by)[2] == "REX_TEAMS_DEPTH=1", table.concat(argv(by), " | "))
  assert(kickoff(by):find("up to 1 level(s) below you", 1, true), kickoff(by))
end)
trial("a subagent allowed no levels can't start one, and asks Rex nothing", function()
  local ok, err, _, by = spawn(base, { env = "0" })
  assert(not ok and tostring(err):find("didn't allow you to start subagents", 1, true), tostring(err))
  assert(not next(by), "a refused spawn called Rex")
end)
trial("an agent the user started, with no REX_TEAMS_DEPTH, has no limit", function()
  local _, by = spawned(with({ depth = 3 }), { env = "" })
  assert(argv(by)[2] == "REX_TEAMS_DEPTH=3", table.concat(argv(by), " | "))
end)
trial("spawn prints what it started, no task folder, and its message-it command targets the new block", function()
  local out = spawned(base)
  local want = "started subagent: docs; message it with: " .. lib.send_command("block:new", "<message>") .. "\n"
  assert(out:sub(1, #want) == want, out)
  assert(not out:find("folder:", 1, true) and not out:find("tab:", 1, true), out)
end)
trial("{prompt} puts the kickoff where the CLI takes it", function()
  local a = argv(select(2, spawned(with({ command = "codex -i {prompt} --yolo" }))))
  assert(a[3] == "codex" and a[4] == "-i" and a[5]:find("^You are a subagent%.") and a[6] == "--yolo", table.concat(a, " | "))
end)
trial("without {prompt}, the kickoff goes last", function()
  local a = argv(select(2, spawned(with({ command = "pi --model x" }))))
  assert(#a == 6 and a[6]:find("^You are a subagent%."), table.concat(a, " | "))
end)
trial("the tab opens in the background, labelled with the name, in the resolved cwd", function()
  local w = select(2, spawned(base))["session.new_window"]
  assert(w.focus == false and w.window_label == "\226\128\139↳ docs", w.window_label)
  assert(w.layout.options.cwd == "/checkout")
end)
trial("a worktree adds (w), prints its branch and path, and the kickoff names them", function()
  local out, by = spawned(base, { worktree = { path = "/wt", branch = "feat/x" } })
  assert(by["session.new_window"].window_label:find("↳ docs (w)", 1, true))
  assert(out:find("branch: feat/x\n", 1, true) and out:find("worktree: /wt\n", 1, true), out)
  assert(kickoff(by):find("Work in /checkout. It's a linked worktree on branch feat/x.", 1, true), kickoff(by))
  assert(not kickoff(by):find("/wt", 1, true), kickoff(by))
end)
trial("the tab moves after the parent and the subagents already under it", function()
  local windows = {
    { window_id = "window:parent", label = "pm", layers = { { blocks = { { block_id = "block:parent" } } } } },
    { window_id = "window:kid", label = "\226\128\139↳ kid", layers = { { blocks = { { block_id = "block:kid", label = "shell" } } } } },
    -- A subagent pane pulled out into its own tab still counts as under the parent.
    { window_id = "window:out", label = "Window 89abcdef", layers = { { blocks = { { block_id = "block:out", label = "\226\128\139↳ out" } } } } },
    { window_id = "window:other", label = "eng", layers = { { blocks = { { block_id = "block:eng", label = "shell" } } } } },
  }
  local _, by = spawned(base, { windows = windows })
  assert(by["session.move_window"] and by["session.move_window"].before_window_id == "window:other")
end)
trial("a subagent's subagent is indented one level more", function()
  local windows = {
    { window_id = "window:parent", label = "\226\128\139↳ lead", layers = { { blocks = { { block_id = "block:parent" } } } } },
  }
  local _, by = spawned(base, { windows = windows })
  assert(by["session.new_window"].window_label == "\226\128\139    ↳ docs", by["session.new_window"].window_label)
  assert(not by["session.move_window"], "a last tab has nothing to move before")
end)
trial("an unknown key, such as session=, is refused before anything is launched", function()
  local ok, err, _, by = spawn(with({ session = "session:parent", depth = 1 }))
  assert(not ok and tostring(err) == 'unknown argument session=. usage: rex do <skill>/scripts/spawn.lua name=NAME cwd=DIR task=FILE command="AGENT [ARGS...]" [depth=N] [split=SIDE]', tostring(err))
  assert(not next(by), "a refused spawn called Rex")
end)
-- The caller's own tab, as session.view gives it.
local function home()
  return { { window_id = "window:parent", label = "pm", layers = { { blocks = { { block_id = "block:parent", label = "shell" } } } } } }
end
-- rex do turns split=false and split=true into booleans.
for _, side in ipairs({ "middle", false, true }) do
  trial("split=" .. tostring(side) .. " is refused before anything is launched", function()
    local ok, err, _, by = spawn(with({ split = side }), { windows = home() })
    assert(not ok and tostring(err) == "split must be right, left, above, or below", tostring(err))
    assert(not next(by), "a refused spawn called Rex")
  end)
end
trial("split= is refused before launch when the caller's pane isn't in the session view", function()
  -- The caller's tab is missing, as while it moves or is re-attached; another tab is there.
  local windows = { { window_id = "window:eng", label = "eng", layers = { { blocks = { { block_id = "block:eng", label = "shell" } } } } } }
  local ok, err, _, by = spawn(with({ split = "right" }), { windows = windows })
  assert(not ok and tostring(err) == "your block block:parent isn't in session session:parent as Rex shows it right now, so spawn can't tell where to open the pane. Try again", tostring(err))
  assert(not by["session.new_split"] and not by["session.new_window"], "a refused spawn launched the agent")
end)
trial("split=below opens a pane beside the parent, in the background, labelled as a subagent", function()
  local _, by = spawned(with({ split = "below" }), { windows = home() })
  local s = by["session.new_split"]
  assert(s and not by["session.new_window"] and not by["session.move_window"])
  assert(s.anchor_id == "block:parent" and s.direction == "vertical" and s.side == "after" and s.focus == false)
  assert(s.layout.label == "\226\128\139↳ docs", s.layout.label)
end)
trial("the tab's pane carries the label too, so the child keeps its name when moved into a split", function()
  local w = select(2, spawned(base))["session.new_window"]
  assert(w.layout.label == w.window_label, tostring(w.layout.label))
end)
for _, case in ipairs({
  { "a pane in a teammate's tab", "pm", "\226\128\139↳ lead" },
  { "a pane pulled out into its own tab", "Window 89abcdef", "\226\128\139↳ lead" },
}) do
  trial("a subagent in " .. case[1] .. " indents its own children one level more", function()
    local windows = {
      { window_id = "window:parent", label = case[2], layers = { { blocks = { { block_id = "block:parent", label = case[3] } } } } },
    }
    local _, by = spawned(with({ split = "right" }), { windows = windows })
    assert(by["session.new_split"].layout.label == "\226\128\139    ↳ docs", by["session.new_split"].layout.label)
  end)
end
-- A tab whose layout splits the parent from NODE, as session.view gives it.
local Z = "\226\128\139"
local function beside(node, blocks, parent_label)
  table.insert(blocks, 1, { block_id = "block:parent", label = parent_label or "shell" })
  return { { window_id = "window:parent", label = "pm", layers = { { blocks = blocks, layout = { split = {
    split_id = "split:0", direction = "horizontal", before = { block_id = "block:parent" }, after = node } } } } } }
end
-- From a tab parent, and from a pane parent split from a teammate.
for _, from in ipairs({
  { "a tab", function() return { { window_id = "window:parent", label = "pm", layers = { { blocks = { { block_id = "block:parent", label = "shell" } } } } } } end, Z .. "↳ docs" },
  { "a pane", function() return beside({ block_id = "block:eng" }, { { block_id = "block:eng", label = "eng" } }, Z .. "↳ lead") end, Z .. "    ↳ docs" },
}) do
  for _, case in ipairs({ { "right", "horizontal", "after" }, { "left", "horizontal", "before" }, { "below", "vertical", "after" }, { "above", "vertical", "before" } }) do
    trial("the first split=" .. case[1] .. " child from " .. from[1] .. " halves the parent on that side", function()
      local s = select(2, spawned(with({ split = case[1] }), { windows = from[2]() }))["session.new_split"]
      assert(s.anchor_id == "block:parent" and s.direction == case[2] and s.side == case[3] and s.ratio == 0.5,
        tostring(s.anchor_id) .. " " .. tostring(s.direction) .. " " .. tostring(s.side) .. " " .. tostring(s.ratio))
      assert(s.layout.label == from[3], s.layout.label)
    end)
  end
end
trial("a second pane child stacks under the first, so the parent keeps its half", function()
  local s = select(2, spawned(with({ split = "right" }), { windows = beside({ block_id = "block:a" }, { { block_id = "block:a", label = Z .. "↳ a" } }) }))["session.new_split"]
  assert(s.anchor_id == "block:a" and s.direction == "vertical" and s.side == "after" and s.ratio == 0.5)
  s = select(2, spawned(with({ split = "below" }), { windows = beside({ block_id = "block:a" }, { { block_id = "block:a", label = Z .. "↳ a" } }) }))["session.new_split"]
  assert(s.anchor_id == "block:a" and s.direction == "vertical" and s.side == "after")
end)
trial("a third joins the stack at the end, with an equal share of it when added, not a teammate pane beside it", function()
  local stack = { split = { split_id = "split:kids", direction = "vertical", before = { block_id = "block:a" }, after = { block_id = "block:b" } } }
  local windows = beside(stack, { { block_id = "block:a", label = Z .. "↳ a" }, { block_id = "block:b", label = Z .. "↳ b" }, { block_id = "block:eng", label = "eng" } })
  local layer = windows[1].layers[1]
  layer.layout = { split = { split_id = "split:root", direction = "horizontal", before = layer.layout, after = { block_id = "block:eng" } } }
  local s = select(2, spawned(with({ split = "right" }), { windows = windows }))["session.new_split"]
  assert(s.anchor_id == "split:kids" and s.direction == "vertical" and s.side == "after" and math.abs(s.ratio - 2 / 3) < 1e-9, tostring(s.ratio))
end)
trial("after a child closes and leaves one child of its own, the next takes an equal half of the stack", function()
  local windows = beside({ block_id = "block:g1" }, { { block_id = "block:g1", label = Z .. "    ↳ g1" } })
  local s = select(2, spawned(with({ split = "right" }), { windows = windows }))["session.new_split"]
  assert(s.anchor_id == "block:g1" and s.direction == "vertical" and s.side == "after" and s.ratio == 0.5, tostring(s.ratio))
  assert(s.layout.label == Z .. "↳ docs", s.layout.label)
end)
trial("after a child closes and leaves two children of its own, the next takes an equal third of the stack", function()
  local stack = { split = { split_id = "split:orphans", direction = "vertical", before = { block_id = "block:g1" }, after = { block_id = "block:g2" } } }
  local windows = beside(stack, { { block_id = "block:g1", label = Z .. "    ↳ g1" }, { block_id = "block:g2", label = Z .. "    ↳ g2" } })
  local s = select(2, spawned(with({ split = "right" }), { windows = windows }))["session.new_split"]
  assert(s.anchor_id == "split:orphans" and s.direction == "vertical" and s.side == "after" and math.abs(s.ratio - 2 / 3) < 1e-9, tostring(s.ratio))
end)
trial("a pane subagent's own children stack beside it, not with a sibling's", function()
  -- The parent ↳ lead has its child ↳ a beside it; its sibling ↳ peer, below, has its own child ↳ p.
  local mine = { split = { split_id = "split:lead", direction = "horizontal", before = { block_id = "block:parent" }, after = { block_id = "block:a" } } }
  local peer = { split = { split_id = "split:peer", direction = "horizontal", before = { block_id = "block:peer" }, after = { block_id = "block:p" } } }
  local blocks = { { block_id = "block:parent", label = Z .. "↳ lead" }, { block_id = "block:a", label = Z .. "    ↳ a" },
    { block_id = "block:peer", label = Z .. "↳ peer" }, { block_id = "block:p", label = Z .. "    ↳ p" } }
  local windows = { { window_id = "window:parent", label = "pm", layers = { { blocks = blocks, layout = { split = {
    split_id = "split:0", direction = "vertical", before = peer, after = mine } } } } } }
  local s = select(2, spawned(with({ split = "right" }), { windows = windows }))["session.new_split"]
  assert(s.anchor_id == "block:a" and s.direction == "vertical" and s.layout.label == Z .. "    ↳ docs", s.anchor_id)
end)
trial("a pane subagent's first child splits it, even when only its sibling has children", function()
  -- The parent ↳ lead is alone in its half; its sibling ↳ peer, beside it, has its own child ↳ p.
  local peer = { split = { split_id = "split:peer", direction = "horizontal", before = { block_id = "block:peer" }, after = { block_id = "block:p" } } }
  local blocks = { { block_id = "block:parent", label = Z .. "↳ lead" }, { block_id = "block:peer", label = Z .. "↳ peer" }, { block_id = "block:p", label = Z .. "    ↳ p" } }
  local windows = { { window_id = "window:parent", label = "pm", layers = { { blocks = blocks, layout = { split = {
    split_id = "split:0", direction = "vertical", before = peer, after = { block_id = "block:parent" } } } } } } }
  local s = select(2, spawned(with({ split = "right" }), { windows = windows }))["session.new_split"]
  assert(s.anchor_id == "block:parent" and s.direction == "horizontal" and s.side == "after" and s.ratio == 0.5, s.anchor_id)
end)
dofile = real_dofile
print("Passed " .. trials .. " spawn mock trials.")
