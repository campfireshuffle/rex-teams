-- A stand-in for postman.lua: it does each request at once, in this
-- process, as the postman would, with the queue that LOAD returns. What
-- the postman would refuse raises here, as M.request raises it, and leaves
-- no outbox behind.
return function(load)
  local mail = load()
  return { mail = mail, request = function(action, args)
    local act = ({ ["rex_teams.post"] = mail.post, ["rex_teams.cancel"] = mail.cancel })[action]
    assert(act, "unexpected action " .. action)
    -- The postman makes the outbox when it starts.
    os.execute("mkdir -p '" .. mail.dir() .. "'")
    local ok, result = pcall(act, args)
    if not ok then
      os.execute("rmdir '" .. mail.dir() .. "' 2>/dev/null")
      error(result, 0)
    end
    return result
  end }
end
