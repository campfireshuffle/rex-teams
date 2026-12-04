# Rex Teams

![Claude starts three subagents in Rex, and they run side by side](media/hero.webp)

Run subagents inside Superlogical's [Rex terminal](https://rex.superlogical.com), across agent harnesses. A parent agent starts Claude Code, Codex, Pi, OpenCode or another agent CLI in a background tab or a pane beside it, gets its report, and closes it when it's done. The skill also lets agents message long-running teammates and set one-time or recurring alarms.

This is an unofficial community skill. Superlogical doesn't make it, so report bugs here, not to Rex.

> [!TIP]
> I expect Rex to do this better itself one day. When it does, delete the skill.

Rex already gives agents what this skill needs: tabs and terminal input. `rex-teams` does two things: 
1. It runs a "postman" relay inside Rex which delivers messages between agents
2. It sets up conventions for how agents should call and respond

See [ARCHITECTURE.md](ARCHITECTURE.md) to learn more.

## Installation

```sh
npx skills add -g campfireshuffle/rex-teams
```

Requirements:
- Rex 0.1.0-preview.25 or later
- `sha256sum` (macOS 15+ or coreutils) on macOS and Linux.

### Optional 

Rex Teams integrates with Rex's [resume](https://www.superlogical.com/rex/docs/customize/resume-rules) feature to resume alarms after a restart. You can set this up by adding this line to Rex's `init.lua`, replacing `<skill>` with your skill folder's path, and then running `rex config reload`:

```lua
rex.set("resume.trust.rex-teams", { command = { "rex", "do", rex.match.under("<skill>/scripts") }, flags = { ["--args"] = { "keep", values = 1 } } })
```

Without it, queued messages and alarms wait until the next message starts the postman.

## Usage patterns

### Subagents

> /rex-teams Have Codex review this diff and Pi check the docs, then merge their findings.

### Teammates (Grok Bot style)

Open agents in labeled tabs or panes, then talk to one:

> /rex-teams Hi Chief, ask Marketer to create a launch video for my product.

> /rex-teams Ask the Builder agent on my-server to run the test suite.

> /rex-teams Send report.md to the reviewer on my-server and ask for comments.

### Set alarms

> /rex-teams Check in on the Marketer agent in 20 minutes.

> /rex-teams Every 10 minutes, check CI on my PR and stop once it's green.

## Limitations

- Messages are typed into whatever the receiver shows as they arrive, even a half-written prompt or a dialog. A lost Enter ([#40](https://github.com/campfireshuffle/rex-teams/issues/40)) and drafts ([#41](https://github.com/campfireshuffle/rex-teams/issues/41)) are open.
- A busy agent gets messages mid-turn. Its CLI decides what to do with them.
- The postman runs in a session labelled `rex-teams`. Only the trust rule above brings it back after a Rex restart, and on Windows nothing does.
- A subagent that crashes before reporting wakes nobody.
- Messages are one-way. Every header names the sender's host by its Rex host ID, so a reply across hosts works only if the receiver's `rex hosts` lists the sender's host.
- A message that can't be delivered for 10 minutes is dropped, and its sender gets one notice quoting its text. A recurring alarm drops only that tick. A late message still goes out if it can.
- `spawn.lua` starts subagents only on your own host. You can message agents on other hosts and send them files, but not start them there yet ([#37](https://github.com/campfireshuffle/rex-teams/issues/37)).
- A Windows sender can't send files yet, and a Windows postman doesn't clean up after closed panes.
- The folder is always `~/.local/state/rex-teams`, even if you set `$XDG_STATE_HOME`. The postman Rex starts never sees your shell's variables, so it couldn't find messages queued anywhere else.
- `rex do` reads `key=value` by how the value looks, so a short ID like `77e564` or a message like `1.50` arrives as a number, and the scripts refuse it. Pass such values with `--args '{"block":"…","message":"…"}'`.
- Tested with Rex 0.1.0-preview.25, Claude Code 2.1.326, Codex CLI 0.172.0, Pi 1.6.0 and OpenCode 2.4.1.
