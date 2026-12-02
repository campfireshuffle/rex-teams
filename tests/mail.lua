-- Run from the repo root with `luajit tests/mail.lua` or `lua5.1 tests/mail.lua`.
-- mail.post, which the postman runs for a sender's request, checks
-- everything, resolves the address once, queues one file atomically under
-- the sender's ID, and never touches the receiver.
local json = dofile("tests/lib/json.lua")
local real_dofile = dofile
local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local tmp = os.tmpname()
os.remove(tmp)
local root = tmp .. "/rex-teams"

local calls, renames
local blocks = {
  ["block:me"] = { session = "s:me", tab = "Chief" },
  ["block:peer"] = { session = "s:me", tab = "Helper" },
  ["block:far"] = { session = "s:far", tab = "Builder", host = "ws" },
}
local function server(name)
  local s = {}
  function s.call(method, args)
    calls[#calls + 1] = name .. " " .. method
    if method == "target.resolve" then
      local q = args.queries[1]
      for id, b in pairs(blocks) do
        if (b.host or "") == name:gsub("^local$", "") and (q == id or q == b.tab) then
          return { results = { { status = "resolved", target = { session_id = b.session, block_id = id } } } }
        end
      end
      return { results = { { status = "not_found", reason = "" } } }
    end
    if method == "session.attach" then return {} end
    if method == "server.status" then return { host_id = "id-mac" } end
    if method == "session.view" then
      local out = {}
      for id, b in pairs(blocks) do
        if b.session == args.session_id then out[#out + 1] = { label = b.tab, layers = { { blocks = { { block_id = id, label = "shell" } } } } } end
      end
      return { windows = out }
    end
    if method == "block.method" and args.method == "list_dir" and name == "ws" then
      -- The receiver's root, as its terminal reads ~.
      assert(args.block_id == "block:far" and args.args.path == "~/.local/state/rex-teams", args.args.path)
      return { status = "missing", path = "/home/far/.local/state/rex-teams" }
    end
    if method == "block.method" and args.method == "list_dir" then
      assert(args.block_id == "block:me", "files are found from the sender's terminal")
      local p = args.args.path
      if p == "gone.md" then return { status = "missing", path = "/w/gone.md" } end
      return { status = "ok", path = p:sub(1, 1) == "/" and p or "/w/" .. p, entries = {} }
    end
    error("unexpected call " .. name .. " " .. method)
  end
  return s
end
local servers
local function reset()
  calls, renames = {}, 0
  os.execute("rm -rf " .. quote(tmp))
  servers = { [""] = server("local"), ws = server("ws") }
  rex = {
    json = json,
    call = servers[""].call,
    server = function(label) if not servers[label] or label == "" then error('rex.server: no host named "' .. label .. '"', 0) end return servers[label] end,
    exec = function(argv)
      calls[#calls + 1] = "exec " .. argv[1]
      if argv[1] == "hostname" then return { ok = true, code = 0, stdout = "mac\n" } end
      assert(argv[1] == "mkdir")
      local ok = os.execute("mkdir -p " .. quote(argv[3]))
      return { ok = ok == 0 or ok == true, code = 0, stdout = "", stderr = "" }
    end,
  }
end
reset()
local lib = real_dofile("skills/rex-teams/scripts/lib.lua")
lib.root = root
local real_getenv = os.getenv
os.getenv = function(k) if k == "REX_BLOCK" then return "block:me" end return real_getenv(k) end
local real_rename = os.rename
os.rename = function(a, b)
  renames = renames + 1
  assert(a == b .. ".tmp", "not written to a temp file first: " .. a)
  return real_rename(a, b)
end
local function outbox_files()
  local p = io.popen("ls " .. quote(root .. "/outbox") .. " 2>/dev/null")
  local names = {}
  for name in p:lines() do names[#names + 1] = name end
  p:close()
  return names
end
dofile = function(path)
  if path:match("/lib%.lua$") then return lib end
  return real_dofile(path)
end
local mail = real_dofile("skills/rex-teams/scripts/postman.lua").mail
-- block:me's request, as send.lua makes it: a new ID and its block. The
-- postman makes the outbox when it starts.
local function post(o)
  os.execute("mkdir -p " .. quote(root .. "/outbox"))
  local args = { id = lib.id(), from = "block:me" }
  for k, v in pairs(o) do args[k] = v end
  local r = mail.post(args)
  return r.id, r.name, r.block
end

local n, failed = 0, 0
local function trial(name, f)
  n = n + 1
  reset()
  local ok, err = pcall(f)
  if not ok then failed = failed + 1 end
  print((ok and "ok " or "not ok ") .. n .. " - " .. name .. (ok and "" or ": " .. tostring(err)))
end
local function fails(text, o)
  local ok, err = pcall(post, o)
  assert(not ok and tostring(err):find(text, 1, true), tostring(err))
  local f = io.open(root .. "/outbox")
  local files = 0
  if f then
    f:close()
    local p = io.popen("ls " .. quote(root .. "/outbox"))
    for _ in p:lines() do files = files + 1 end
    p:close()
  end
  assert(files == 0, "a refused message was queued")
end
local function ends(s, suffix) return s:sub(-#suffix) == suffix end
local function only()
  local p = io.popen("ls " .. quote(root .. "/outbox"))
  local names = {}
  for name in p:lines() do names[#names + 1] = name end
  p:close()
  assert(#names == 1, "want one queued file, got " .. #names .. ": " .. table.concat(names, " "))
  local f = assert(io.open(root .. "/outbox/" .. names[1]))
  local msg = json.decode(f:read("*a"))
  f:close()
  assert(names[1] == msg.id .. ".json")
  return msg
end

trial("the message is queued as one file, atomically, named by the sender's ID", function()
  local id, name = post({ to = "Helper", text = "hi" })
  assert(id:match("^%d+%-%a+$") and name == "Helper", id .. " " .. name)
  local msg = only()
  assert(msg.id == id and msg.text == "hi" and msg.to.block == "block:peer" and msg.to.name == "Helper")
  assert(msg.from.block == "block:me" and msg.to.host == nil)
  -- The postman looks the session up at delivery, so none is saved.
  assert(msg.to.session == nil and msg.from.session == nil, "a session was saved")
  assert(msg.head:find("[from Chief · msg " .. id .. ", who can't see this screen. Reply by running: rex do ", 1, true) == 1, msg.head)
  assert(ends(msg.head, " host='id-mac' block='block:me' message='<reply>'] "), msg.head)
  assert(renames == 1, renames .. " renames")
end)
trial("an ID that isn't the sender's lib.id() is refused, so no request names a path", function()
  for _, id in ipairs({ 7, "../x", "1-a/b", "1-a.json", "" }) do
    fails("the message has no valid ID", { id = id, to = "Helper", text = "hi" })
  end
end)
trial("post never types into the receiver", function()
  post({ to = "Helper", text = "hi" })
  for _, c in ipairs(calls) do assert(not c:find("block.event"), c) end
end)
trial("the address is resolved once, at post", function()
  post({ to = "Helper", text = "hi" })
  local n = 0
  for _, c in ipairs(calls) do if c == "local target.resolve" then n = n + 1 end end
  assert(n == 2, "want one lookup for the receiver and one for the sender, got " .. n)
end)
for _, row in ipairs({
  { "two lines", { to = "Helper", text = "a\nb" }, "the message must be one line" },
  { "an empty message", { to = "Helper", text = "" }, "the message is empty" },
  { "a blank message", { to = "Helper", text = "   " }, "the message is empty" },
  { "a blank address", { to = "  ", text = "hi" }, "block= is empty. Say who the message is for" },
  { "an unknown block", { to = "Nobody", text = "hi" }, "block Nobody not found. See the names with team.lua" },
  { "an unknown host", { to = "Builder", host = "nope", text = "hi" }, 'no host named "nope"' },
  { "a missing file", { to = "Helper", text = "hi", files = { "a.md", "gone.md" } }, "file gone.md: missing" },
  { "two files with one name to another host", { to = "Builder", host = "ws", text = "hi", files = { "a.md", "x/a.md" } }, "two files are named a.md" },
}) do
  trial("refused before anything is queued: " .. row[1], function()
    fails(row[3], row[2])
    -- A plain sentence, without the script's file and line.
    local _, err = pcall(post, row[2])
    assert(not tostring(err):find("%.lua:%d"), err)
  end)
end
trial("an unknown host fails with no calls on this host", function()
  fails('no host named "nope"', { to = "Builder", host = "nope", text = "hi" })
  assert(#calls == 0, table.concat(calls, ", "))
end)
trial("R9 files on this host are named where they'll land in the receiver's inbox, and copied at delivery", function()
  local id = post({ to = "Helper", text = "see", files = { "a.md", "/abs/b" } })
  local msg = only()
  local folder = root .. "/inbox/peer/" .. id
  assert(msg.text == "[files in " .. folder .. ": a.md, b; delete that folder once you've read them] see", msg.text)
  assert(msg.files[1] == "/w/a.md" and msg.files[2] == "/abs/b" and #msg.files == 2)
end)
trial("a report reads: header with the full host ID, any files, the summary, and last the parent's close command", function()
  local report = "docs completed: done. For my parent, if this is completed and checks out: rex block close -s session:me block:child"
  post({ to = "Helper", text = report })
  local msg = only()
  assert(msg.text == report, msg.text)
  assert(ends(msg.head, " host='id-mac' block='block:me' message='<reply>'] "), msg.head)
  reset()
  local id = post({ to = "Helper", text = report, files = "a.md" })
  msg = only()
  local folder = root .. "/inbox/peer/" .. id
  assert(msg.text == "[files in " .. folder .. ": a.md; delete that folder once you've read them] " .. report, msg.text)
end)
trial("files for another host are named where they'll land, and copied at delivery", function()
  local id = post({ to = "Builder", host = "ws", text = "see", files = "a.md" })
  local msg = only()
  local folder = "/home/far/.local/state/rex-teams/inbox/far/" .. id
  assert(msg.text == "[files in " .. folder .. ": a.md; delete that folder once you've read them] see", msg.text)
  assert(msg.files[1] == "/w/a.md" and #msg.files == 1)
  assert(msg.to.host == "ws" and msg.to.block == "block:far")
  -- One header on every host: it names this host by ID.
  assert(msg.head:find("[from Chief · msg " .. id .. ", who can't see this screen. Reply by running: rex do ", 1, true) == 1, msg.head)
  assert(ends(msg.head, " host='id-mac' block='block:me' message='<reply>'] "), msg.head)
end)
trial("an alarm to yourself is headed as one, with its time", function()
  post({ to = "block:me", text = "check CI", at = 1795671120 })
  local msg = only()
  assert(msg.head == "[alarm you set · msg " .. msg.id .. "] " and msg.at == 1795671120 and not msg.every, msg.head)
end)
trial("a recurring alarm stores its interval exactly, and starts at the next whole second", function()
  local before = os.time()
  post({ to = "Helper", text = "tick", every = 10.5 })
  local msg = only()
  assert(msg.every == 10.5 and msg.start >= before + 1 and msg.start <= os.time() + 1 and msg.head:find("[from Chief · msg ", 1, true) == 1)
end)
trial("any positive interval is taken, however short", function()
  post({ to = "Helper", text = "tick", every = 0.5 })
  assert(only().every == 0.5)
end)
trial("list reads the queue oldest first, and skips a file removed since it was listed", function()
  local here = mail.list
  os.execute("mkdir -p " .. quote(root .. "/outbox"))
  local function full(m)
    m.seq, m.from, m.head, m.text = 0, { block = "block:me" }, "[from Chief · msg " .. m.id .. "] ", "hi"
    m.to.name = "Peer"
    return m
  end
  mail.write(full({ id = "200-bbbb", posted = 200, to = { block = "block:peer" } }))
  mail.write(full({ id = "100-aaaa", posted = 100, to = { block = "block:far", host = "ws" } }))
  rex.call = function(method, args)
    if method == "block.method" and args.method == "list_dir" then
      return { status = "ok", entries = { { name = "200-bbbb.json" }, { name = "100-aaaa.json" }, { name = "100-aaaa.json.tmp" }, { name = "x" }, { name = "300-cccc.json" } } }
    end
    return servers[""].call(method, args)
  end
  local all = here()
  assert(#all == 2 and all[1].id == "100-aaaa" and all[2].id == "200-bbbb")
  -- A file that isn't JSON was edited by hand: one clear error names it.
  lib.write(root .. "/outbox/100-aaaa.json", "nope")
  local ok, err = pcall(here)
  assert(not ok and err:find("^" .. (root .. "/outbox/100-aaaa.json"):gsub("%p", "%%%0") .. " isn't a message .*%. Delete it$"), tostring(err))
end)
trial("notices to one sender in one second are listed in the order they were written", function()
  os.execute("mkdir -p " .. quote(root .. "/outbox"))
  rex.call = function(method, args)
    if method == "block.method" and args.method == "list_dir" then
      local entries = {}
      for _, name in ipairs(outbox_files()) do entries[#entries + 1] = { name = name } end
      return { status = "ok", entries = entries }
    end
    return servers[""].call(method, args)
  end
  local real_time = os.time
  os.time = function() return 1000 end
  local ok, err = pcall(function()
    local sender = { block = "block:me" }
    for i = 1, 20 do mail.notice(sender, "n" .. i) end
    local got = mail.list()
    assert(#got == 20, #got)
    assert(got[1].notice == nil and got[1].head == "[rex-teams postman · msg " .. got[1].id .. "] ", "a notice carries a notice field")
    for i, msg in ipairs(got) do assert(msg.text == "n" .. i, "notice " .. i .. " is " .. msg.text) end
  end)
  os.time = real_time
  assert(ok, err)
end)
trial("posts in one second are numbered in the order the postman takes them", function()
  os.execute("mkdir -p " .. quote(root .. "/outbox"))
  rex.call = function(method, args)
    if method == "block.method" and args.method == "list_dir" and args.args.path == root .. "/outbox" then
      local entries = {}
      for _, name in ipairs(outbox_files()) do entries[#entries + 1] = { name = name } end
      return { status = "ok", entries = entries }
    end
    return servers[""].call(method, args)
  end
  local real_time = os.time
  os.time = function() return 1000 end
  local ok, err = pcall(function()
    for i = 1, 3 do post({ to = "Builder", host = "ws", text = "part " .. i }) end
    local got = mail.list()
    assert(#got == 3, #got)
    for i, msg in ipairs(got) do assert(msg.text == "part " .. i, "part " .. i .. " is " .. msg.text .. ", seq " .. msg.seq) end
  end)
  os.time = real_time
  assert(ok, err)
end)
trial("a write of a file someone deleted doesn't bring it back", function()
  os.execute("mkdir -p " .. quote(root .. "/outbox"))
  assert(mail.write({ id = "300-cccc" }, true) == false)
  assert(not io.open(root .. "/outbox/300-cccc.json"))
end)

os.execute("rm -rf " .. quote(tmp))
dofile, os.getenv, os.rename = real_dofile, real_getenv, real_rename
if failed > 0 then print(failed .. " of " .. n .. " mail trials failed.") os.exit(1) end
print("Passed " .. n .. " mail trials.")
