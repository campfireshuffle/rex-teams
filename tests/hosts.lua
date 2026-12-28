-- Run from the repo root with `luajit tests/hosts.lua` or `lua5.1 tests/hosts.lua`.
-- Mocks rex.call, rex.server and target.resolve to check
-- send.lua and team.lua on this host and on another one. send.lua queues a
-- message; deliver() then hands it to the postman's deliver and its pane calls, as
-- the postman would, to see where it lands.
local real_dofile = dofile
local json = real_dofile("tests/lib/json.lua")
local tmp = os.tmpname()
os.remove(tmp)
local servers, calls, pasted, events, printed, me

-- A mock Rex server: its sessions, each a list of tabs, each with its panes.
-- target.resolve finds blocks by ID, by their last 6+ characters or by
-- label, and tabs by label, in every session, as Rex does.
local function server(name, host_id, sessions)
  local s = { name = name, host_id = host_id, sessions = sessions, status = {}, exited = {}, hosts = {} }
  function s.call(method, args)
    calls[#calls + 1] = name .. " " .. method
    if method == "session.attach" then return {} end
    -- Like Rex, list_dir always answers with entries: here, an empty outbox.
    if method == "block.method" and args.method == "program_status" then return { records = s.status[args.block_id] or {} } end
    if method == "block.method" and args.method == "process" then return { last_exit = s.exited[args.block_id] } end
    if method == "block.method" then return args.method == "list_dir" and { status = "ok", entries = {} } or {} end
    if method == "server.status" then return { host_id = s.host_id } end
    if method == "session.list" then
      local out = {}
      for id, sess in pairs(s.sessions) do out[#out + 1] = { session_id = id, label = sess.label } end
      table.sort(out, function(a, b) return a.session_id < b.session_id end)
      return { sessions = out }
    end
    if method == "session.view" then
      local windows = {}
      for i, tab in ipairs(s.sessions[args.session_id].tabs) do
        local blocks = {}
        for _, b in ipairs(tab) do blocks[#blocks + 1] = { block_id = b.id, label = b.label or "shell" } end
        windows[i] = { window_id = args.session_id .. "/" .. i, label = tab.label, layers = { { blocks = blocks } } }
      end
      -- Rex leaves windows out of a session with none.
      return { windows = #windows > 0 and windows or nil }
    end
    if method == "target.resolve" then
      local q, found = args.queries[1], {}
      assert(args.scope == nil, "unexpected scope")
      local kinds = {}
      for _, k in ipairs(args.kinds) do kinds[k] = true end
      for id, sess in pairs(s.sessions) do
        for i, tab in ipairs(sess.tabs) do
          local where = "window " .. i .. " of " .. sess.label
          if kinds.window and q == tab.label then
            found[#found + 1] = { kind = "window", session_id = id, window_id = id .. "/" .. i, label = tab.label, where = "in " .. sess.label }
          end
          for _, b in ipairs(tab) do
            if kinds.block and (q == b.id or (#q >= 6 and q == b.id:sub(-#q)) or q == (b.label or "shell")) then
              found[#found + 1] = { kind = "block", session_id = id, block_id = b.id, label = b.label or "shell", where = where }
            end
          end
        end
      end
      if #found == 1 then return { results = { { query = q, status = "resolved", target = found[1] } } } end
      if #found == 0 then return { results = { { query = q, status = "not_found" } } } end
      return { results = { { query = q, status = "ambiguous", candidates = found } } }
    end
    if method == "block.event" then
      events[#events + 1] = { server = name, session = args.session_id, block = args.block_id, event = args.event }
      if args.event.type == "paste" then pasted[#pasted + 1] = { server = name, session = args.session_id, block = args.block_id, text = args.event.payload.text } end
      return {}
    end
    error("unexpected call: " .. method)
  end
  return s
end

local function reset()
  calls, pasted, events, printed = {}, {}, {}, {}
  me = { "session:me", "block:me-000000-aaaaaa" }
  servers = {
    [""] = server("local", "aaaa1111-0000-0000-0000-00000000000a", {
      ["session:me"] = { label = "mine", tabs = {
        { label = "Chief", { id = "block:me-000000-aaaaaa" } },
        { label = "Helper", { id = "block:peer-00000-bbbbbb" } },
        { label = "Pair", { id = "block:left-00000-ffffff", label = "Left" }, { id = "block:right-0000-999999" } },
        { label = "Shells", { id = "block:sh1-00000-131313" }, { id = "block:sh2-00000-242424" } },
      } },
    }),
    ws = server("ws", "bbbb2222-0000-0000-0000-00000000000b", {
      ["session:far"] = { label = "far", tabs = {
        { label = "Builder", { id = "block:far-00000-cccccc" } },
        { label = "Twins", { id = "block:twin1-0000-dddddd", label = "Twin" }, { id = "block:twin2-0000-eeeeee", label = "Twin" } },
        { label = "Dup", { id = "block:dup1-00000-121212" } },
      } },
      ["session:far2"] = { label = "far2", tabs = {
        { label = "Dup", { id = "block:dup2-00000-343434" } },
      } },
    }),
  }
  -- Each host knows the other by its ID, as `rex hosts` would.
  servers[""].hosts = { { label = "ws", host_id = servers.ws.host_id } }
  servers.ws.hosts = { { label = "mac", host_id = servers[""].host_id } }
  os.execute("rm -rf '" .. tmp .. "'")
  rex = {
    json = json,
    call = servers[""].call,
    server = function(label)
      if not servers[label] or label == "" then error('rex.server: no host named "' .. label .. '"', 0) end
      return servers[label]
    end,
    exec = function(argv)
      local line = table.concat(argv, " ")
      calls[#calls + 1] = "exec " .. line
      -- `rex hosts --json` on the host the script runs on.
      if line == "rex hosts --json" then
        local here = rex.call == servers.ws.call and servers.ws or servers[""]
        local hosts = {}
        for i, h in ipairs(here.hosts) do hosts[i] = { host = h, from = "home" } end
        return { ok = true, code = 0, stdout = json.encode({ hosts = hosts }), stderr = "" }
      end
      if argv[1] == "mkdir" then
        os.execute("mkdir -p '" .. argv[3] .. "'")
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end
      error("unexpected exec: " .. line)
    end,
  }
end
local MAC, WS = "aaaa1111-0000-0000-0000-00000000000a", "bbbb2222-0000-0000-0000-00000000000b"

local postman_here, postman_mail = real_dofile("tests/lib/postman_here.lua"), nil
local lib, next_ids
local function load()
  lib = real_dofile("skills/rex-teams/scripts/lib.lua")
  lib.root = tmp
  lib.me = function() return me[1], me[2] end
  lib.block = function() return me[2] end
  if next_ids then lib.id = function() return table.remove(next_ids, 1) end end
  lib.worktree = function() end
  dofile = function(path)
    if path:match("/lib%.lua$") then return lib end
    if path:match("/postman%.lua$") then return postman_here(function()
      -- One postman, one queue, as in Rex: it numbers what it takes.
      postman_mail = postman_mail or real_dofile(lib.dir .. "postman.lua").mail
      return postman_mail
    end) end
    return real_dofile(path)
  end
end
local function run(script, args)
  rex.args = args
  load()
  local real_print = print
  print = function(line) printed[#printed + 1] = line end
  local ok, err = pcall(real_dofile, "skills/rex-teams/scripts/" .. script)
  print, dofile = real_print, real_dofile
  return ok, err
end

-- Deliver the one queued message to a receiver that's there.
local function deliver()
  load()
  local P = real_dofile("skills/rex-teams/scripts/postman.lua")
  local p = io.popen("ls '" .. tmp .. "/outbox'")
  local name = assert(p:read("*l"), "nothing was queued")
  p:close()
  local f = assert(io.open(tmp .. "/outbox/" .. name))
  local msg = json.decode(f:read("*a"))
  f:close()
  P.deliver(msg, os.time())
  dofile = real_dofile
  return msg
end

local count = 0
local function check(name, fn)
  fn()
  count = count + 1
  print("ok " .. count .. " - " .. name)
end
local function has(s, part) return s:find(part, 1, true) ~= nil end
local function none_on(name)
  for _, c in ipairs(calls) do assert(not c:find("^" .. name .. " "), "unexpected call " .. c) end
end
-- Every block.event of one send: a paste, then an Enter press and release,
-- all on the same server, session and block as the paste.
local function sent_once(server_name, session, block)
  assert(#events == 3, "want 3 block.event calls, got " .. #events)
  local want = { { "paste" }, { "key", "press" }, { "key", "release" } }
  for i, e in ipairs(events) do
    assert(e.server == server_name and e.session == session and e.block == block,
      "event " .. i .. " went to " .. e.server .. " " .. tostring(e.session) .. " " .. tostring(e.block))
    assert(e.event.type == want[i][1], "event " .. i .. " is " .. e.event.type)
    if want[i][2] then
      local k = e.event.payload
      assert(k.key == "enter" and k.text == "\r" and k.action == want[i][2], "event " .. i .. " isn't an Enter " .. want[i][2])
    end
  end
end
local function fails(script, args, text)
  local ok, err = run(script, args)
  assert(not ok and has(tostring(err), text), tostring(err))
  assert(#pasted == 0)
end

-- The one name rule (R7): what block= takes, on this host and through host=.
-- Each row is a name and the block it reaches, or the error it gets.
local local_names = {
  { "block:peer-00000-bbbbbb", "block:peer-00000-bbbbbb" }, -- a full ID
  { "bbbbbb", "block:peer-00000-bbbbbb" }, -- its last 6 characters
  { "00-bbbbbb", "block:peer-00000-bbbbbb" }, -- or more
  { "Helper", "block:peer-00000-bbbbbb" }, -- a one-pane tab's label
  { "Left", "block:left-00000-ffffff" }, -- a pane's label in a split tab
  { "Pair", "block:right-0000-999999" }, -- a split tab's label, for the one pane that goes by it
}
local far_names = {
  { "block:far-00000-cccccc", "block:far-00000-cccccc" },
  { "cccccc", "block:far-00000-cccccc" },
  { "Builder", "block:far-00000-cccccc" },
  { "Twin", nil, "block Twin could be block:twin1-0000-dddddd (Twin, window 2 of far), block:twin2-0000-eeeeee (Twin, window 2 of far)" },
  { "Dup", nil, "block Dup could be " },
  { "Twins", nil, "block Twins is a tab with 2 panes; name one of its panes" },
  { "cccc", nil, "block cccc not found. See the names with team.lua" },
}
check("R7 block= takes an ID, its last 6+ characters, a pane's label or a one-pane tab's label", function()
  for _, row in ipairs(local_names) do
    reset()
    assert(run("send.lua", { block = row[1], message = "hi" }), row[1])
    assert(#pasted == 0, "send.lua typed into the receiver")
    deliver()
    local p = assert(pasted[1], row[1])
    assert(p.server == "local" and p.block == row[2] and p.session == "session:me", row[1] .. " reached " .. p.block)
    none_on("ws")
  end
end)
check("R7 the same rule through host=, and an ambiguous name lists the choices", function()
  for _, row in ipairs(far_names) do
    reset()
    local ok, err = run("send.lua", { host = "ws", block = row[1], message = "hi" })
    if row[2] then
      assert(ok, row[1] .. ": " .. tostring(err))
      deliver()
      local p = assert(pasted[1])
      assert(p.server == "ws" and p.block == row[2], row[1] .. " reached " .. p.block)
    else
      assert(not ok and has(tostring(err), row[3]), row[1] .. ": " .. tostring(err))
      assert(not tostring(err):find("%.lua:%d"), err)
    end
  end
  reset()
  local _, err = run("send.lua", { host = "ws", block = "Dup", message = "hi" })
  assert(has(err, "block:dup1-00000-121212 (Dup, in far)") and has(err, "block:dup2-00000-343434 (Dup, in far2)"), err)
end)
check("R7 a name is looked up first where team.lua looks: your session, or every session with host=", function()
  local function more()
    servers[""].sessions["session:other"] = { label = "other", tabs = {
      { label = "Helper", { id = "block:oh-000000-444444" } },
      { label = "Echo", { id = "block:echo1-0000-555555" } },
    } }
    servers[""].sessions["session:third"] = { label = "third", tabs = {
      { label = "Echo", { id = "block:echo2-0000-666666" } },
    } }
    servers.ws.sessions["session:far"].tabs[4] = { label = "Helper", { id = "block:fh1-00000-777777" } }
    -- Session IDs are a host's own, so another host's may match yours.
    servers.ws.sessions["session:me"] = { label = "twin", tabs = { { label = "Helper", { id = "block:fh2-00000-888888" } } } }
  end
  -- Your session's Helper wins over another session's, here or by your own host's ID.
  for _, host in ipairs({ false, MAC }) do
    reset()
    more()
    assert(run("send.lua", { host = host or nil, block = "Helper", message = "hi" }))
    deliver()
    local p = assert(pasted[1])
    assert(p.session == "session:me" and p.block == "block:peer-00000-bbbbbb", p.block)
  end
  -- Only in other sessions, it's found there, or ambiguous if two tie.
  reset()
  servers[""].sessions["session:third"] = { label = "third", tabs = { { label = "Echo", { id = "block:echo2-0000-666666" } } } }
  assert(run("send.lua", { block = "Echo", message = "hi" }))
  deliver()
  assert(assert(pasted[1]).block == "block:echo2-0000-666666", pasted[1].block)
  reset()
  more()
  fails("send.lua", { block = "Echo", message = "hi" }, "block Echo could be ")
  -- With host=, team.lua lists every session there, so two Helpers there tie.
  reset()
  more()
  local _, err = run("send.lua", { host = "ws", block = "Helper", message = "hi" })
  assert(has(err, "block:fh1-00000-777777 (Helper, in far)") and has(err, "block:fh2-00000-888888 (Helper, in twin)"), err)
end)
check("R7 a split tab's label is refused on this host too if several panes go by it, and a one-pane tab and its pane are one choice", function()
  reset()
  fails("send.lua", { block = "Shells", message = "hi" }, "block Shells is a tab with 2 panes; name one of its panes")
  -- Chief's tab and its pane are both named Chief: one block, not two.
  servers[""].sessions["session:me"].tabs[1][1].label = "Chief"
  assert(run("send.lua", { block = "Chief", message = "hi" }))
end)
check("a local send pastes and presses Enter in the same pane", function()
  reset()
  assert(run("send.lua", { block = "Helper", message = "hi" }))
  deliver()
  sent_once("local", "session:me", "block:peer-00000-bbbbbb")
end)
check("a cross-host send pastes and presses Enter in the same pane on that host", function()
  reset()
  assert(run("send.lua", { host = "ws", block = "cccccc", message = "hi" }))
  deliver()
  sent_once("ws", "session:far", "block:far-00000-cccccc")
end)
check("R10 send prints what happened, the name and ID, and the next step", function()
  reset()
  assert(run("send.lua", { block = "Helper", message = "hi" }))
  assert(#printed == 1 and printed[1]:match("^queued for Helper: %d+%-%a+; you'll hear back only if it can't be delivered$"), printed[1])
end)
check("R8 host= takes a host ID: another host's reaches it, this host's own means here", function()
  reset()
  assert(run("send.lua", { host = WS, block = "cccccc", message = "hi" }))
  local msg = deliver()
  assert(msg.to.host == "ws", tostring(msg.to.host))
  assert(assert(pasted[1]).server == "ws")
  reset()
  assert(run("send.lua", { host = MAC, block = "Helper", message = "hi" }))
  msg = deliver()
  assert(msg.to.host == nil and assert(pasted[1]).server == "local")
  none_on("ws")
end)
check("R8 a host ID this Rex doesn't know is a clear error, and nothing is queued", function()
  reset()
  fails("send.lua", { host = "cccc3333-0000-0000-0000-00000000000c", block = "Builder", message = "hi" },
    "this Rex has no host with ID cccc3333-0000-0000-0000-00000000000c. Add it with rex hosts add")
  none_on("ws")
end)
check("an unknown label fails with zero calls on this host", function()
  reset()
  fails("send.lua", { host = "nope", block = "Helper", message = "hi" }, 'no host named "nope"')
  assert(#calls == 0, table.concat(calls, ", "))
end)
check("an empty or blank block= is refused before anything runs", function()
  for _, block in ipairs({ "", "  ", "\t" }) do
    reset()
    local ok = run("send.lua", { host = "ws", block = block, message = "hi" })
    assert(not ok and #calls == 0, block)
  end
end)
check("R8 one header on every host: it names this host by ID, with no fill-in", function()
  for _, host in ipairs({ false, "ws" }) do
    reset()
    assert(run("send.lua", { host = host or nil, block = host and "cccccc" or "Helper", message = "hi" }))
    local msg = deliver()
    local text = assert(pasted[1]).text
    local want = "[from Chief · msg " .. msg.id .. ", who can't see this screen. Reply by running: "
      .. lib.send_command("block:me-000000-aaaaaa", "<reply>", MAC) .. "] hi"
    assert(text == want, text)
    assert(not has(text, "<label>") and not has(text, "fill in") and not has(text, "<rex-teams skill>"), text)
  end
end)
check("R8 the reply in a cross-host header, run as printed on the receiver's host, reaches the sender", function()
  reset()
  assert(run("send.lua", { host = "ws", block = "cccccc", message = "hi" }))
  deliver()
  local reply = assert(pasted[1].text:match("Reply by running: rex do %S+ (.-)%] hi$"), pasted[1].text)
  -- The receiver runs it on ws, whose Rex knows the sender's host by ID.
  local args = {}
  for key, value in reply:gmatch("(%w+)='([^']*)'") do args[key] = value end
  assert(args.host == MAC and args.block == "block:me-000000-aaaaaa", reply)
  args.message = "done"
  local here = servers[""]
  rex.call = servers.ws.call
  rex.server = function(label) assert(label == "mac", label) return here end
  me, pasted = { "session:far", "block:far-00000-cccccc" }, {}
  assert(run("send.lua", args))
  local msg = deliver()
  assert(msg.to.host == "mac" and msg.to.block == "block:me-000000-aaaaaa", tostring(msg.to.host))
  assert(pasted[1].server == "local" and pasted[1].block == "block:me-000000-aaaaaa")
end)
check("a send fails if Rex has no host_id", function()
  reset()
  servers[""].host_id = nil
  fails("send.lua", { host = "ws", block = "cccccc", message = "hi" }, "host_id")
end)
check("team.lua host= lists remote agents with host= in their commands", function()
  reset()
  assert(run("team.lua", { host = "ws" }))
  local all = table.concat(printed, "\n")
  assert(has(all, "session: far\n"), all)
  assert(has(all, "agent: Builder; message it with: rex do "), all)
  assert(has(all, " host='ws' block='block:far-00000-cccccc' message='<message>'"), all)
  assert(not has(all, "you:") and not has(all, "session="), all)
  -- team.lua host= reads only the other host: this host's git can't read
  -- remote checkouts. So no local calls.
  for _, c in ipairs(calls) do assert(not c:find("^local "), "unexpected call " .. c) end
end)
check("R8 team.lua host= takes a host ID too", function()
  reset()
  assert(run("team.lua", { host = WS }))
  assert(has(table.concat(printed, "\n"), " host='ws' block='block:far-00000-cccccc'"), table.concat(printed, "\n"))
end)
check("R7 every name team.lua prints reaches its agent, unless two unlabelled panes in a split tab share their tab's name", function()
  reset()
  assert(run("team.lua", {}))
  local reached = 0
  for _, line in ipairs(printed) do
    local name, block = line:match("^agent: (.-); message it with: .* block='([^']+)'")
    if name then
      local ok, session, found = pcall(lib.target, nil, name)
      if name == "Shells" then
        assert(not ok and has(session, "name one of its panes"), tostring(session))
      else
        assert(ok and found == block, name .. " reached " .. tostring(found))
        reached = reached + 1
      end
    end
  end
  assert(reached == 3, reached)
end)
check("team.lua host= shows the status a remote agent reports, and nothing for one that doesn't", function()
  reset()
  servers.ws.status["block:far-00000-cccccc"] = { { state = "working", updated_at = "2026-11-29T12:00:00Z" } }
  assert(run("team.lua", { host = "ws" }))
  local all = table.concat(printed, "\n")
  assert(has(all, "block='block:far-00000-cccccc' message='<message>'\n  status: working\n"), all)
  assert(select(2, all:gsub("status:", "")) == 1, all)
end)
check("team.lua host= shows a remote agent whose program ended as exited", function()
  reset()
  servers.ws.exited["block:far-00000-cccccc"] = { exit_code = 1 }
  assert(run("team.lua", { host = "ws" }))
  local all = table.concat(printed, "\n")
  assert(has(all, "block='block:far-00000-cccccc' message='<message>'\n  status: exited\n"), all)
  assert(select(2, all:gsub("status:", "")) == 1, all)
end)
check("team.lua host= names an unlabeled session by its ID", function()
  reset()
  servers.ws.sessions["session:bare"] = { tabs = { { label = "Lone", { id = "block:lone-00000-111111" } } } }
  assert(run("team.lua", { host = "ws" }))
  assert(has(table.concat(printed, "\n"), "session: session:bare"))
end)
check("team.lua host= lists a session with no tabs, such as the postman's", function()
  reset()
  servers.ws.sessions["session:pm"] = { label = "rex-teams", tabs = {} }
  assert(run("team.lua", { host = "ws" }))
  local all = table.concat(printed, "\n")
  assert(has(all, "session: rex-teams") and has(all, "agent: Builder;"), all)
end)
check("team.lua refuses an unknown label", function()
  reset()
  local ok, err = run("team.lua", { host = "nope" })
  assert(not ok and has(tostring(err), 'no host named "nope"'), tostring(err))
  assert(#printed == 0 and #calls == 0, table.concat(calls, ", "))
end)
check("team.lua on this host prints commands without host= or session=", function()
  reset()
  assert(run("team.lua", {}))
  local all = table.concat(printed, "\n")
  assert(has(all, "you: Chief"), all)
  assert(has(all, "agent: Helper; message it with: rex do "), all)
  assert(has(all, "block='block:peer-00000-bbbbbb' message='<message>'"), all)
  assert(not has(all, "host=") and not has(all, "session="), all)
end)
check("two sends in one second are listed, and so delivered, in the order they were sent", function()
  reset()
  local plain = servers[""].call
  rex.call = function(method, args)
    if method == "block.method" and args.method == "list_dir" then
      local entries = {}
      local p = io.popen("ls '" .. args.args.path .. "' 2>/dev/null")
      for name in p:lines() do entries[#entries + 1] = { name = name } end
      p:close()
      return { status = "ok", entries = entries }
    end
    return plain(method, args)
  end
  local time = os.time
  os.time = function(t) if t then return time(t) end return 1795671000 end
  next_ids = { "1795671000-zzzz", "1795671000-aaaa" }
  local ok, err = run("send.lua", { block = "Helper", message = "first" })
  local ok2, err2 = run("send.lua", { block = "Helper", message = "second" })
  load()
  local list = real_dofile(lib.dir .. "postman.lua").mail.list()
  os.time, next_ids, dofile = time, nil, real_dofile
  assert(ok and ok2, tostring(err) .. " " .. tostring(err2))
  assert(#list == 2 and list[1].text == "first" and list[2].text == "second", list[1] and list[1].text)
end)
-- Every entry script refuses a key it doesn't take, before it calls Rex or
-- queues anything, and names the keys it does take.
local function queued()
  local p = io.popen("ls '" .. tmp .. "/outbox' 2>/dev/null")
  local n = #p:read("*a"):gsub("[^\n]", "")
  p:close()
  return n
end
local function refused(script, args, key, takes)
  reset()
  local before = queued()
  local ok, err = run(script, args)
  assert(not ok, script .. " took " .. key .. "=")
  assert(tostring(err) == "unknown argument " .. key .. "=. " .. takes, tostring(err))
  assert(#calls == 0 and #printed == 0 and #pasted == 0, table.concat(calls, ", "))
  assert(queued() == before, "a refused send was queued")
end
local send_takes = "usage: rex do <skill>/scripts/send.lua [host=HOST] block=BLOCK message='MESSAGE' [file=PATH]"
check("send.lua refuses session=", function()
  refused("send.lua", { session = "session:me", block = "Helper", message = "hi" }, "session", send_takes)
end)
check("send.lua refuses a misspelt key instead of sending without it", function()
  refused("send.lua", { hots = "ws", block = "cccccc", message = "hi" }, "hots", send_takes)
end)
check("team.lua refuses session=", function()
  refused("team.lua", { session = "session:me" }, "session", "usage: rex do <skill>/scripts/team.lua [host=HOST]")
end)
check("send.lua still queues with host=, block= and message=", function()
  reset()
  local before = queued()
  assert(run("send.lua", { host = "ws", block = "cccccc", message = "hi" }))
  assert(printed[1]:match("^queued for Builder: ") and queued() == before + 1, printed[1])
end)
print("Passed " .. count .. " host trials.")
