# Architecture

rex-teams is a few Lua scripts that Rex runs with `rex do`. Agents message each other by typing into each other's terminals. A message is queued as a file, and one postman per Rex host types it in. It pastes the message and presses Enter, busy receiver or not. Nothing reads the screen, so a half-written prompt or a dialog gets the message too (#41, #40).

Three ideas cover it:

- **Message**: one line to an address. Replies, subagent reports, the postman's notices and alarms are all messages. An alarm has `at` or `every`.
- **Address**: a terminal (a Rex block) on a host. It's resolved once, when the message is posted.
- **Postman**: the one worker per host that delivers the queue.

## Components

```
send.lua  alarm.lua  team.lua  spawn.lua        entry points: parse arguments, print results
    \        |
     mail.lua (post, list)                       validate, resolve the address, start the postman if it isn't running, queue
         |
     outbox/<id>.json                            one file per message
         |
     postman.lua (deliver, ensure, tidy, run)    delivery (deliver) and the worker
         |
     pane.lua (exists, type, attach)             the one adapter over Rex's terminal calls
```

| File | Job |
|---|---|
| `send.lua` | `mail.post` for a message; prints `queued message <id> for <name>; you'll hear back only if it can't be delivered`. |
| `alarm.lua` | `mail.post` with `at` or `every`; `list=true` lists your alarms. |
| `team.lua` | Lists agents with ready `send.lua` commands, each one's status (working, idle or blocked) if its CLI reports one with OSC 7501, and the branch and worktree of each agent in a linked worktree. |
| `spawn.lua` | Starts a subagent. Its report is a `send.lua` command, so it's an ordinary message. |
| `mail.lua` | `mail.post{to, host?, text, files?, at?, every?} -> id, name, block` and `mail.list() -> messages`. Post checks the text, the receiver and the files, and raises before queueing, in a plain sentence; `send.lua` and `alarm.lua` check their own arguments. List raises, naming the file, on one that isn't JSON. |
| `postman.lua` | `deliver(msg, now) -> held`, which takes one message as far as it can go (Rex calls, outbox writes, notices) and returns true if it's due but held, so the rest of its receiver's queue waits; `ensure()`, which starts the postman or raises; `tidy`, the collector a postman runs once it's live and then hourly; and the worker loop. |
| `pane.lua` | `exists(addr)`, `type(addr, text)` (paste, then Enter), `attach(addr, files, id)` (file copies across hosts). |
| `lib.lua` | The root and every path in it, addresses, headers, quoting, `need` for plain refusals. |

No script names an agent CLI, `/tmp` or a root of its own; `tests/lint.lua` checks.

## Request flows

**Send**
```
agent ─ rex do send.lua ─► mail.post ─ check, lib.target, postman.ensure ─► (start the postman if it isn't running)
                                     └─ then ─► outbox/<id>.json (tmp + rename); nothing if anything raised
agent ◄─ "queued message <id> for <name>; you'll hear back only if it can't be delivered"
```

**Deliver**
```
postman ─ outbox check every 2 s
        ─ each receiver's due messages, in posted order (posted, then seq)
        ─ pane.exists ─► gone, or exited ─► one notice to the sender, with the message's text; the file is deleted
                      └► raises          ─► hold (Rex can't reach it): the rest of that receiver's queue waits, in order;
                                             can't be delivered for 10 minutes ─► one notice to the sender, with the message's text; dropped
                      └► there           ─► attach files (another host) ─► save pasted_at ─► pane.type
pane.type went through ─► delete the file (a recurring alarm waits for its next tick)
pane.type raised       ─► one notice to the sender, with the error and the message's text; the file is deleted (a recurring alarm: see below), never pasted again
a restart finds pasted_at ─► the same notice ("the postman stopped between its paste and its Enter"), deleted (a recurring alarm: see below)
```

**The one failure rule:** a message that can't be delivered for 10 minutes gets one notice, quoting its text, and is dropped. The 10 minutes count from its due time. A late message that can be delivered (after a sleep, say) still goes out. A recurring alarm drops only that tick; its next tick goes out as usual. A tick is due at start + k·every, so a recurring alarm whose ticks are 10 minutes apart or less is never dropped: each tick takes over from the last.

After a failed paste, a recurring alarm keeps its file and drops only that tick. Every save keeps a deleted file deleted, so deleting a recurring alarm's file, even during its paste, cancels it.

One postman serves every receiver on this host in one loop. A check of a host that's down takes about 10 s, and a held receiver is checked again every 2 s. So while another host is unreachable, each held receiver on it adds about 10 s to every pass, and every delivery from this host waits that long.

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
alarm.lua ─► mail.post{at=…} or {every=…} ─► outbox     (in= is any positive number; every= is at least 10)
postman: the first check at or after the due time (a few seconds late) ─► deliver as above
recurring: tick k at start + k·every, never drifting
a due tick goes out however late, unless it can't be delivered for 10 minutes (the one failure rule); ticks that pile up (a restart, a sleep, an unreachable pane) collapse into the latest one
```

**Spawn and report**
```
parent ─ spawn.lua ─► new tab running the CLI with "Read <task>/prompt.md and follow it."
child  ─ (report.md's notify line) rex do send.lua block=<parent> … ─► a message like any other
```

**Cross-host**
```
send.lua host=ws ─► mail.post resolves the address on ws, writes the outbox here
postman here ─ rex.server("ws") ─► exists, type on ws; rex cp the files into the inbox in ws's root first
```

## Where state lives

Everything rex-teams keeps is in one root, which `lib.root` decides and every path goes through `lib.path`: `~/.local/state/rex-teams`, and `%LOCALAPPDATA%\rex-teams` on Windows. Nothing is in `/tmp`. It ignores `$XDG_STATE_HOME`. Rex starts the postman (`session.new_block`, under launchd on macOS) without the shell's variables, so a root read from one would put the sender's outbox where the postman never looks. On another host, the sender names the receiver's root as `~/.local/state/rex-teams`, with `~` read by the receiver's terminal, since it can't read the receiver's environment.

| Path in the root | What | Cleaned up by |
|---|---|---|
| `outbox/<id>.json` | A queued message and its delivery state. Written whole (tmp + rename). Before each paste, the postman saves `pasted_at` in it (and a recurring alarm's tick, `k`), so a postman stopped mid-paste never pastes it again. Delete it to drop a message or cancel an alarm. A file that isn't JSON stops delivery, and the postman says once, in its block, to delete it. | the postman, once it's delivered or dropped |
| `stage/<id>/` | Files on their way to another host. | the postman, after the copy; the collector, once its message is gone and the folder hasn't changed for 10 minutes |
| `inbox/<block>/<id>/` | Files that arrived from another host. | the receiver, once it has read them; the collector, once the block is gone and `inbox/<block>` hasn't changed for 10 minutes |
| `depth/<block>` | How many levels of subagents a subagent may start. | the collector, once the block is gone and the file hasn't changed for 10 minutes |
| `tasks/<task>/` | A subagent's prompt, report, close command and block ID. | the collector, once its block is gone and the folder hasn't changed for 7 days |
| `postman.lock/` | Held by `ensure` only while it checks for a postman and starts one, so two senders racing to start one start just one. A crashed sender's lock is broken after 30 s. | `ensure`, once the new postman is live, or on failure |

**The collector**, `postman.tidy`, runs when a postman goes live and then hourly from its beat. It's mark and sweep over one table, `M.rows`. Each row names a folder, a grace period, and what owns each entry in it: a block or a queued message. An entry is removed once its owner is gone (Rex no longer has the block, or the message left the outbox) and the entry is older than the grace. Age is the entry's last change (its mtime), not the time since its owner went, so an old task folder goes at the first sweep after its block closes. It looks one level deep: the entry is `inbox/<block>`, never a file inside it. The grace spares an entry written just before its owner exists. A new kind of file is one more row; nothing else cleans up orphans. It reads ages with `find`, so it doesn't sweep on Windows yet.

**The `rex-teams` session** holds the postman's detached block. Rex is the record of who the postman is: the oldest live block labelled `rex-teams postman` (one running `rex`) in any session labelled `rex-teams`. A postman takes that label only once it has reported its restart command, so `ensure` never counts a half-started one. `ensure` starts one if there's none, and a newer one quits at start. Right after a Rex restart, two can rarely overlap. The session belongs to rex-teams alone: each collection first closes every block in the `rex-teams` sessions that isn't running `rex` (dead postmen, postmen that lost the race, and shells a restart brought back). A postman runs `rex` before it takes its label, so one that's starting stays.

## Rex APIs each part relies on

If Rex grows a better API, this table says what to swap.

| Part | Rex API | Could become |
|---|---|---|
| `pane.exists` | `target.resolve` | the same |
| `pane.type` | `block.event` paste, then key Enter | a native queue (a CLI's or Rex's), or a Rex "unsent input" signal; then #40 and #41 close |
| `pane.attach` | `rex cp`, and `block.method list_dir` of `~` on the receiver for its root | the same |
| postman beat | `rex.after` | the same |
| the collector | `target.resolve` for live blocks; `find -mmin` for ages | a Rex call that lists a folder with ages |
| `team.lua` status | `block.method program_status` (OSC 7501) | the same |
| postman restart | OSC 7577 report, and the trust rule over the scripts folder that README.md quotes | the same |
| postman singleton | a mkdir lock in `ensure`; `session.list`, `session.list_blocks`, `block.method process` for liveness | a Rex singleton or named service |
| postman home | `session.list`, `session.create`, `session.new_block` (detached) | a Rex background service |
| cross-host | `rex.server(label)` | the same |
| listing the outbox | `block.method list_dir` | the same |
| addresses | `target.resolve`, `session.view` | the same |
