# Architecture

rex-teams is a few Lua scripts that Rex runs with `rex do`. Agents send one-line messages to Rex blocks. One postman per host queues them, pastes each one and presses Enter. It is the only writer of rex-teams' files. It doesn't read the screen, so a busy receiver, a half-written prompt or a dialog gets the message too (#41, #40).

```mermaid
flowchart LR
  A["Agent"] -->|"rex do"| S["send.lua"]
  S -->|"request, over Rex"| P["Postman"]
  P -->|"paste, Enter"| R["Receiver's terminal"]
  P <-->|"one file each"| O[("outbox/")]
```

A **message** is one line to an address. Replies, subagent reports, alarms and the postman's notices are all messages. An **address** is a terminal (a Rex block) on a host, resolved once, when the message is posted. Senders ask the postman over Rex to queue a message or cancel an alarm (decision 014).

## Sending a one-shot message

```mermaid
sequenceDiagram
  participant A as Agent
  participant S as send.lua
  participant P as Postman
  participant O as outbox
  participant R as Receiver
  A->>S: rex do send.lua block=... message=...
  S->>P: client.perform rex_teams.post
  P->>P: mail.post checks it, resolves the address
  P->>O: write ID.json (tmp, then rename)
  P-->>S: id, name, block
  S-->>A: queued for NAME: ID
  Note over P: rex.after(0): a pass at once
  P->>R: pane.exists
  opt the message has files
    P->>R: pane.attach
  end
  P->>O: save pasted_at
  P->>R: paste, then Enter
  P->>O: delete ID.json
```

**The sender writes nothing,** so it works in a sandbox. `request` finds the connected client labelled `rex-teams postman`, or starts one. If that fails, it prints a `rex capture` command.

**Retries.** It retries with the same ID and a backoff on 409 `client_unavailable`, a timeout, `not_found` and no client. The budget is 60 s of sleeps between tries, plus the time the Rex calls take (up to 8 s each). A refusal, such as a bad target or an empty message, stops at once. The postman keeps each ID's answer in memory for 10 minutes, so a retry is done once while the same postman is alive. If it dies between writing the file and answering, a retry can queue the message twice.

**Passes.** A pass runs at once after each request, and at the soonest due time. Between passes the timer waits at most 2 s, counted from the end of the last pass. Each receiver's due messages go in posted order: `posted`, then `seq`.

## Delivery outcomes

```mermaid
flowchart TD
  D["Due message"] --> W{"pasted_at saved?"}
  W -->|"yes: a restart cut it short"| N3
  W -->|"no"| E{"pane.exists"}
  E -->|"raises: Rex can't reach it"| H["Held: its queue waits"]
  H -->|"next pass"| E
  H -->|"10 min past due"| N1["Notice; one-shot deleted, recurring: tick dropped"]
  E -->|"gone, or exited"| N2["Notice; whole file deleted"]
  E -->|"there"| F{"Files copied?"}
  F -->|"no"| N2
  F -->|"yes, or none"| T["Save pasted_at, paste, Enter"]
  T -->|"went through"| OK["One-shot: deleted; recurring: tick done"]
  T -->|"failed"| N3["Notice; never pasted again"]
```

Each rule, once:

- **Delivered:** the paste and Enter went through. A one-shot's file is deleted. A recurring alarm keeps its file for the next tick.
- **Held:** Rex can't reach the receiver, so the rest of its queue waits, in order. If it stays unreachable for 10 minutes past the due time, the sender gets one notice and the message is dropped. A message that Rex can reach goes out however late it is.
- **Notice, whole file deleted:** the pane is gone, its program exited, or its files can't be copied. This removes a recurring alarm too.
- **Notice, never pasted again:** the paste or Enter raised, or a restarted postman finds `pasted_at` saved.

A recurring alarm drops only the current tick in two cases: the host stayed unreachable past the deadline, or the paste failed or may not have arrived. Its file stays and the next tick goes out as usual. Every save keeps a deleted file deleted, so deleting an alarm's file, even mid-paste, cancels it.

A notice quotes the message's text and goes out at once. Notices, and messages to yourself, never cause a notice. A message not yet due doesn't hold up the ones behind it.

**One loop per host.** One postman serves every receiver on its host and delivers serially. Rex has been seen to take about 10 s to time out on a host that's down. So each held receiver on an unreachable host can add about 10 s to every pass, and every delivery from this host waits that long.

## Components

| File | Job |
|---|---|
| `send.lua` | A `rex_teams.post` request for one message. Every script prints `<what happened>: <id or name>[; next step]`, and gives `lib.args` its one usage line and the keys that take something other than text; `lib.args` refuses any other value `rex do` typed as a number, boolean or table. |
| `alarm.lua` | The same request with `at` or `every`. `cancel=ID` sends `rex_teams.cancel`. `list=true` reads the outbox and lists your alarms. |
| `team.lua` | Lists agents with ready `send.lua` commands, each one's status (working, idle or blocked) if its CLI reports it with OSC 7501, and, on this host, the branch and worktree of an agent in a linked worktree. |
| `spawn.lua` | Starts a subagent. Its report is a `send.lua` command, so it's an ordinary message. |
| `postman.lua` | The postman (`deliver()`, `tidy()`, `run()`), and the sender's side of a request (`request()`). |
| `lib.lua` | The root and every path in it, addresses (`target`, the one name rule, and `host`, a label or a host ID), quoting, and `need` for plain refusals. |

No script names an agent CLI, `/tmp` or a root of its own; `tests/lint.lua` checks.

`postman.lua`'s pane adapter is the one place that makes Rex's terminal calls.

## Other flows

**Alarm.** `alarm.lua` sends `rex_teams.post` with `at` (from `in=`, any positive number of seconds) or `every` (at least 10). Alarms reach this host only. One to yourself arrives as `[alarm you set · msg <id>]`. With `cancel=ID`, the postman deletes the file if it's an alarm you set. Alarms are never early. With quick passes they're at most 3 s late, since Rex's Lua clock counts whole seconds. Tick k is due at start + k·every, so ticks never drift. Ticks that pile up (a restart, a sleep, an unreachable pane) collapse into the latest one.

**Address.** The postman resolves `block=` with `target.resolve`, over blocks and tabs in every session on the host.

```mermaid
flowchart TD
  Q["block="] --> K{"What matches?"}
  K -->|"nothing"| Z["Refused: not found"]
  K -->|"one block, a one-pane tab, or a split tab with one pane going by its label"| B["That block"]
  K -->|"a split tab with no pane, or several, going by its label"| X["Refused: name a pane"]
  K -->|"several"| N{"Any in the sender's session?"}
  N -->|"yes: keep those"| C{"How many?"}
  N -->|"no: keep all"| C
  C -->|"one"| B
  C -->|"several"| L["Refused, listing the choices"]
```

A block matches by its ID, its last 6 or more characters, or a pane's label. team.lua names a block by its own label, or by its tab's label if Rex calls it `shell`, so a subagent keeps its name when it moves between a tab and a split, and a parent keeps its tab's name after a pane spawn. The sender's session is preferred only without `host=`. `host=` is a label, for `rex.server(label)`, or a host ID: its label in `rex hosts --json`, or this host for its own ID. An unknown one is refused. Ordinary message headers name the sender and how to reply, the same on every host:

```
Reply by running: rex do ~/'<path>/send.lua' host='<this host's ID>' block='<sender>' message='<reply>'
```

**Spawn and report.** `spawn.lua` opens a background tab, or with `split=` a pane beside the parent, running the agent CLI with its task, checkout, whether it may start subagents, and how to report. The child reports with `send.lua`, so the report is an ordinary message. The parent checks it and closes the child.

**Pane placement.** The first pane child splits the parent in half on the side asked. Later ones join the end of the other half of the split that directly holds the parent, if that half holds only deeper-indented panes, so they stack in one column (or row) in spawn order and the parent keeps half its pane. If that half holds a teammate or a sibling, the parent splits again, so a child never lands in a cousin's stack. Each new child takes an equal share of the stack when it's added; closing one leaves the others as Rex collapses its split. Spawn makes no resize calls.

**Cross-host.** With `send.lua host=ws`, the postman here resolves the address on ws and keeps the message in this host's outbox. It delivers in this order: `exists`, then the copy of any files, then saving `pasted_at`, then `type`. Rex calls go through `rex.server("ws")`, and files go by `rex cp` into the inbox in ws's root. On this host, files are copied straight into this root's inbox.

```mermaid
flowchart LR
  P["Postman, this host"] -->|"rex cp"| I2["inbox/ on ws"]
  P -->|"rex.server: paste, Enter"| R2["Receiver on ws"]
  P -->|"local copy"| I["inbox/ here"]
```

## Where state lives

Everything is in one root, `~/.local/state/rex-teams` (`%LOCALAPPDATA%\rex-teams` on Windows). `lib.root` decides it; every path goes through `lib.path`. It ignores `$XDG_STATE_HOME`, because Rex starts the postman without the shell's variables. On another host, the root is `~/.local/state/rex-teams`, with `~` read by the receiver's terminal.

| Path in the root | What | Cleaned up by |
|---|---|---|
| `outbox/<id>.json` | A message and its delivery state, written whole (tmp + rename). `pasted_at` (and a recurring alarm's tick, `k`) is saved before each paste. `alarm.lua cancel=ID` deletes an alarm's; deleting one by hand drops it too. A file that isn't JSON stops delivery, and the postman says once, in its block, to delete it. | the postman, once delivered or dropped |
| `stage/<id>/` | Files on their way to another host. | the postman, after the copy; the cleanup, which removes the whole stage |
| `inbox/<block>/<id>/` | Files sent to that block, from this host or another. | the receiver, once it has read them; the cleanup, once the block is gone and `inbox/<block>` hasn't changed for 10 minutes |
| `postman.lock/` | Held by a starting postman only while it checks for a live one and takes the label, so two that start at once don't both deliver. Senders never take it. A killed postman's lock is broken after 10 s. | the postman, right after |

**The cleanup,** `postman.tidy`, runs at startup and then hourly. It closes every block in the `rex-teams` sessions that isn't running `rex`. It removes the stage, since any copy there was cut short. It removes `inbox/<block>` once Rex no longer has the block and the folder's mtime is over 10 minutes old. It reads ages with `find`, so it doesn't sweep folders on Windows yet.

**The `rex-teams` session** belongs to rex-teams alone and holds the postman's detached block. The postman is the connected client labelled `rex-teams postman`; a killed one's `lost` client doesn't count. A postman takes the label, under the lock, only after reporting its restart command, so a sender never asks a half-started one. One that finds the label taken closes its block.

## Rex APIs each part relies on

If Rex grows a better API, this table says what to swap.

| Part | Rex API | Could become |
|---|---|---|
| `pane.exists` | `target.resolve`; `block.method process` for an exited program | the same |
| `pane.type` | `block.event` paste, then key Enter | a native queue (a CLI's or Rex's), or a Rex "unsent input" signal; then #40 and #41 close |
| `pane.attach` | `rex cp`; `block.method list_dir` to find the deepest folder of the inbox path that exists | the same |
| `lib.root_on` | `block.method list_dir` of `~/.local/state/rex-teams` on the receiver, for its root | the same |
| postman timer | `rex.after` and its handle's `cancel` | the same |
| requests | `client.list`, `client.perform`, `rex.on("client_perform_requested")`, `client.reply`, `client.set_label` | the same |
| the cleanup | `session.list`, `session.list_blocks`, `block.method process` and `block.close` for old blocks; `target.resolve` for live blocks; `find -mmin` for ages | a Rex call that lists a folder with ages |
| `team.lua` status | `block.method program_status` (OSC 7501) | the same |
| postman restart | OSC 7577 report, and the trust rule over the scripts folder that README.md quotes | the same |
| postman singleton | a mkdir lock in the starting postman; the client label for liveness | a Rex singleton or named service |
| postman home | `session.list`, `session.create`, `session.new_block` (detached) | a Rex background service |
| cross-host | `rex.server(label)` | the same |
| listing the outbox | `block.method list_dir` | the same |
| addresses | `target.resolve`, `session.view` | the same |
