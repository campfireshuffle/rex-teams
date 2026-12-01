# Architecture

rex-teams is a few Lua scripts that Rex runs with `rex do`. Agents message each other by typing into each other's terminals. A sender hands each message to the one postman per Rex host, which queues it as a file and types it in. It pastes the message and presses Enter, busy receiver or not. Nothing reads the screen, so a half-written prompt or a dialog gets the message too (#41, #40).

Three ideas cover it:

- **Message**: one line to an address. Replies, subagent reports, the postman's notices and alarms are all messages. An alarm has `at` or `every`.
- **Address**: a terminal (a Rex block) on a host. It's resolved once, when the message is posted.
- **Postman**: the one worker per host, and the only writer of rex-teams' files. Senders ask it, over Rex, to queue a message or cancel an alarm (decision 014).

## Components

```
send.lua  alarm.lua  team.lua  spawn.lua        entry points: parse arguments, print results
    \        |
     postman.lua (request)                       client.perform to the postman, starting it if none is running
         |   ............. Rex socket .............
     postman.lua (run)                           the postman: answers each request once, by the sender's ID
         |
     postman.lua (post, cancel)                  validate, resolve the address, queue or cancel
         |
     outbox/<id>.json                            one file per message, written by the postman only
         |
     postman.lua (deliver, tidy)                 delivery, at once and then at the soonest due time
         |
     postman.lua (exists, type, attach)          pane: the one adapter over Rex's terminal calls
```

| File | Job |
|---|---|
| `send.lua` | A `rex_teams.post` request to the postman for a message; prints `queued for <name>: <id>; you'll hear back only if it can't be delivered`. Every script prints `<what happened>: <id or name>[; next step]`, and gives `lib.args` its one usage line. |
| `alarm.lua` | The same request with `at` or `every`; `cancel=ID` asks the postman to cancel one (`rex_teams.cancel`); `list=true` reads the outbox and lists your alarms. |
| `team.lua` | Lists agents with ready `send.lua` commands, each one's status (working, idle or blocked) if its CLI reports one with OSC 7501, and the branch and worktree of each agent in a linked worktree. |
| `spawn.lua` | Starts a subagent. Its report is a `send.lua` command, so it's an ordinary message. |
| `postman.lua` | Its `mail` table holds the queue: `mail.post{id, from, to, host?, text, files?, at?, every?} -> {id, name, block}`, `mail.cancel{id, from}` and `mail.list() -> messages`. The postman runs post and cancel. Post checks the ID, the text, the receiver and the files, and raises before queueing, in a plain sentence; `send.lua` and `alarm.lua` check their own arguments. List raises, naming the file, on one that isn't JSON. `deliver(msg, now) -> held`, which takes one message as far as it can go (Rex calls, outbox writes, notices) and returns true if it's due but held, so the rest of its receiver's queue waits; `request(action, args)`, the sender's side, which finds the postman's client (starting one if there's none) and retries what may not have reached it; `tidy`, the cleanup a postman runs once it's live and then hourly; the worker loop; and `pane`, its one adapter over Rex's terminal calls: `exists(addr)`, `type(addr, text)` (paste, then Enter) and `attach(addr, files, inbox)` (the copy into the inbox folder the message names). |
| `lib.lua` | The root and every path in it, addresses (`target`, the one name rule, and `host`, a label or a host ID), quoting, `need` for plain refusals. |

No script names an agent CLI, `/tmp` or a root of its own; `tests/lint.lua` checks.

## Request flows

**Send**
```
agent ─ rex do send.lua ─► postman.request ─ client.list: the connected client labelled "rex-teams postman"
                                          └─ none ─► session.new_block (the postman), then wait for its client
       ─ client.perform rex_teams.post {id, from, to, text, …} ─► postman: mail.post ─► outbox/<id>.json (tmp + rename)
                                                                          └─ deliver at once (rex.after(0))
agent ◄─ "queued for <name>: <id>; you'll hear back only if it can't be delivered"
```
The sender writes nothing, so it works in a sandbox. It makes the ID (the time and 8 random letters). It retries on 409 `client_unavailable` (the postman's line is full), on a timeout (the postman may still act on it) and on no client, with the same ID and backoff, for up to 60 s. The postman remembers each ID's answer for 10 minutes, so a retry is done once. A refusal (a bad target, an empty message) comes back as the answer and is raised without a retry.

**Deliver**
```
postman ─ a pass at once after each request, at the soonest due time, and at least every 2 s
        ─ each receiver's due messages, in posted order (posted, then seq: the order the postman took them)
        ─ pane.exists ─► gone, or exited ─► one notice to the sender, with the message's text; the file is deleted
                      └► raises          ─► hold (Rex can't reach it): the rest of that receiver's queue waits, in order;
                                             can't be delivered for 10 minutes ─► one notice to the sender, with the message's text; dropped
                      └► there           ─► attach files (into the receiver's inbox) ─► save pasted_at ─► pane.type
pane.type went through ─► delete the file (a recurring alarm waits for its next tick)
pane.type raised       ─► one notice to the sender, with the error and the message's text; the file is deleted (a recurring alarm: see below), never pasted again
a restart finds pasted_at ─► the same notice ("the postman stopped between its paste and its Enter"), deleted (a recurring alarm: see below)
```

**The one failure rule:** a message that can't be delivered for 10 minutes gets one notice, quoting its text, and is dropped. The 10 minutes count from its due time. A late message that can be delivered (after a sleep, say) still goes out. A recurring alarm drops only that tick; its next tick goes out as usual. A tick is due at start + k·every, so a recurring alarm whose ticks are 10 minutes apart or less is never dropped: each tick takes over from the last.

After a failed paste, a recurring alarm keeps its file and drops only that tick. Every save keeps a deleted file deleted, so deleting a recurring alarm's file, even during its paste, cancels it.

One postman serves every receiver on this host in one loop. A check of a host that's down takes about 10 s, and a held receiver is checked again within 2 s. So while another host is unreachable, each held receiver on it adds about 10 s to every pass, and every delivery from this host waits that long.

An alarm waiting for its next tick, or a one-shot not yet due, doesn't hold up the messages behind it.

**Notice**
```
receiver gone or exited, or files can't be copied ─► one notice with the message's text, and the file is deleted
paste or Enter failed, or may not have finished ─► one notice with the message's text, and the message (or a recurring alarm's tick) is dropped
can't be delivered for 10 minutes (Rex can't reach it) ─► one notice with the message's text, and the message (or a recurring alarm's tick) is dropped
notices, and messages you sent yourself, never cause notices
```

**Alarm**
```
alarm.lua ─► request rex_teams.post{at=…} or {every=…} ─► outbox     (in= is any positive number; every= is at least 10)
postman: one timer, re-armed after each pass, to the soonest due second, rex.after(min(2, due − now)) ─► deliver as above
alarm.lua cancel=ID ─► request rex_teams.cancel ─► the postman deletes the file, if it's an alarm you set
never early; up to 3 s late, because Rex's Lua clock is whole seconds, plus however long the pass before it takes
recurring: tick k at start + k·every, never drifting
a due tick goes out however late, unless it can't be delivered for 10 minutes (the one failure rule); ticks that pile up (a restart, a sleep, an unreachable pane) collapse into the latest one
```

**Spawn and report**
```
parent ─ spawn.lua ─► new tab running `env REX_TEAMS_DEPTH=N <CLI> <kickoff>`; spawn.lua writes nothing
          kickoff: "Read <task file> for your task and <skill>/scripts/report.md …", the checkout, and the report command
child  ─ rex do send.lua block=<parent> message='<name> STATUS: SUMMARY … close my tab: rex block close -s S '"$REX_BLOCK" [file=<long report in its checkout>]
       ─► a message like any other; the parent checks it and runs the close command
```

**Addresses**
```
block= ─ target.resolve (blocks and tabs, every session on the host) ─► a block ID, its last 6+ characters, or a pane's label ─► that block
                                                                      └► a tab's label ─► its pane, if it has one; a split tab is refused
                                                                      └► several ─► the ones where team.lua looks: the sender's session, or every session with host=
                                                                                    └► still several ─► refused, listing the choices
host=  ─ a label ─► rex.server(label); a host ID ─► its label in `rex hosts --json`, or this host for its own ID; unknown ─► refused
header ─ "Reply by running: rex do ~/'<path>/send.lua' host='<this host's ID>' block='<sender>' message='<reply>'", the same on every host
```

**Cross-host**
```
send.lua host=ws ─► the postman here resolves the address on ws, and writes the outbox here
postman here ─ rex.server("ws") ─► exists, type on ws; rex cp the files into the inbox in ws's root first
```
On this host, the files are copied straight into the inbox in this root.

## Where state lives

Everything rex-teams keeps is in one root, which `lib.root` decides and every path goes through `lib.path`: `~/.local/state/rex-teams`, and `%LOCALAPPDATA%\rex-teams` on Windows. Nothing is in `/tmp`. It ignores `$XDG_STATE_HOME`. Rex starts the postman (`session.new_block`, under launchd on macOS) without the shell's variables, so a root read from one would put files where the postman never looks. On another host, the sender names the receiver's root as `~/.local/state/rex-teams`, with `~` read by the receiver's terminal, since it can't read the receiver's environment.

| Path in the root | What | Cleaned up by |
|---|---|---|
| `outbox/<id>.json` | A queued message and its delivery state. Written whole (tmp + rename). Before each paste, the postman saves `pasted_at` in it (and a recurring alarm's tick, `k`), so a postman stopped mid-paste never pastes it again. `alarm.lua cancel=ID` deletes an alarm's; deleting a file by hand drops it too. A file that isn't JSON stops delivery, and the postman says once, in its block, to delete it. | the postman, once it's delivered or dropped |
| `stage/<id>/` | Files on their way to another host. | the postman, after the copy; the cleanup, which removes the whole stage |
| `inbox/<block>/<id>/` | Files sent to that block, from this host or another. | the receiver, once it has read them; the cleanup, once the block is gone and `inbox/<block>` hasn't changed for 10 minutes |
| `postman.lock/` | Held by a starting postman only while it checks for a live postman and takes the label, so two that start at once don't both deliver. Senders never take it. A killed postman's lock is broken after 10 s. | the postman, right after |

**The cleanup**, `postman.tidy`, runs when a postman goes live and then hourly, from a pass. It removes the whole stage: copies run in the pass, as the cleanup does, so whatever is there was cut short. It removes `inbox/<block>` once Rex no longer has the block and the folder hasn't changed for 10 minutes (`M.grace`), so an inbox written just before its block is listed stays. Age is the folder's last change (its mtime), not the time since its block went, so an old inbox goes at the first sweep after its block closes. It looks one level deep: never a file inside `inbox/<block>`. It reads ages with `find`, so it doesn't sweep folders on Windows yet.

**The `rex-teams` session** holds the postman's detached block. Rex is the record of who the postman is: the connected client labelled `rex-teams postman`. A killed postman's client lingers as `lost` for a while, so it doesn't count. A postman takes that label, under the lock, only once it has reported its restart command, so a sender never asks a half-started one; one that finds the label taken quits and closes its block. A sender that finds no postman starts one and waits for its client. The session belongs to rex-teams alone: each cleanup first closes every block in the `rex-teams` sessions that isn't running `rex` (dead postmen, postmen that lost the race, and shells a restart brought back).

## Rex APIs each part relies on

If Rex grows a better API, this table says what to swap.

| Part | Rex API | Could become |
|---|---|---|
| `pane.exists` | `target.resolve` | the same |
| `pane.type` | `block.event` paste, then key Enter | a native queue (a CLI's or Rex's), or a Rex "unsent input" signal; then #40 and #41 close |
| `pane.attach` | `rex cp`, and `block.method list_dir` of `~` on the receiver for its root | the same |
| postman timer | `rex.after` and its handle's `cancel` | the same |
| requests | `client.list`, `client.perform`, `rex.on("client_perform_requested")`, `client.reply`, `client.set_label` | the same |
| the cleanup | `target.resolve` for live blocks; `find -mmin` for ages | a Rex call that lists a folder with ages |
| `team.lua` status | `block.method program_status` (OSC 7501) | the same |
| postman restart | OSC 7577 report, and the trust rule over the scripts folder that README.md quotes | the same |
| postman singleton | a mkdir lock in the starting postman; the client label for liveness | a Rex singleton or named service |
| postman home | `session.list`, `session.create`, `session.new_block` (detached) | a Rex background service |
| cross-host | `rex.server(label)` | the same |
| listing the outbox | `block.method list_dir` | the same |
| addresses | `target.resolve`, `session.view` | the same |
