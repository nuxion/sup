# sup

Run coding agents like containers. Launch them on tasks, watch what they're
doing in real time, jump into any one that needs you.

```
$ sup ps
SESSION  AGENT      STATE        AGE  ACTIVITY
develop  main       ! blocked    14s  Claude needs your permission to use Bash
         pr-review  * working     3s  Edit /docs/guide.md
docs     main       + done       41s  turn finished
```

```
$ sup logs -f
develop:main       20:47:35 * working  Bash pytest -x tests/test_webhook.py
develop:pr-review  20:47:36 * working  Edit /docs/guide.md
develop:main       20:47:36 ! blocked  Claude needs your permission to use Bash
docs:main          20:47:38 + done     turn finished
```

One file. No daemon, no config file, no dependencies.

---

## Install

Needs Python 3.11+, tmux 3.2+, and whichever agents you want to run (`claude`,
`pi`).

```bash
chmod +x sup
mv sup ~/.local/bin/
```

Don't move or rename it afterwards — the generated hook config points at its
absolute path, so relocating it silently breaks reporting for agents that are
already running. (Restarting them fixes it.)

---

## Use

### Refs: `session` or `session:agent`

Agents are grouped into sessions — one tmux session per `sup` session, one
window per agent. Everything takes the same ref, parsed the way tmux parses
targets:

| you type | means |
|---|---|
| `develop` | session `develop`, the default agent `main` |
| `develop:pr-review` | session `develop`, agent `pr-review` |

For `logs` and `stop`, a bare session means *every* agent in it.

### Start agents

```bash
sup start develop "review bug 1" --cwd ~/code/api
sup add develop:pr-review "check out pr 239"
sup add develop "fix the changelog"          # auto-named agent-2
```

`start` opens a new session and launches its first agent; it errors if the
session already exists. `add` launches another agent into a session that's
already open; it errors if it isn't. Omit the `:agent` part and `start` calls
it `main`, while `add` takes `main` if it's free and otherwise `agent-2`,
`agent-3`, …

The task is optional — omit it to get an agent sitting at an empty prompt.
You can also pass it as `-p`, and `-p` with no value opens your editor the way
`git commit` does:

```bash
sup start develop -p "review bug 1"
sup start develop -p                         # writes the prompt in $EDITOR
```

The editor is `$SUP_EDITOR`, `$VISUAL`, `$EDITOR`, or `/usr/bin/nvim`, in that
order. Lines starting with `#` are stripped; save an empty file to abort before
anything is launched.

Useful flags, on both `start` and `add`:

| flag | what it does |
|---|---|
| `-p ["<prompt>"]` | the task; with no value, write it in your editor |
| `--agent claude\|pi` | which CLI to run (default `claude`) |
| `--cwd <dir>` | where it runs; any directory, git or not |
| `-e K=V` | environment for that agent — repeatable |
| `--delay <s>` | wait before typing the task (default 2) |

`-e` matters more than it looks. Agents in different directories still share
ports and databases, so if three of them each start a dev server, give them
`-e PORT=4001`, `-e PORT=4002`, `-e PORT=4003`.

### See what's happening

```bash
sup ps                        # every live agent, grouped by session
sup ps -a                     # include stopped ones
sup prune                     # forget the stopped ones for good
sup logs                      # last 20 events, everywhere, interleaved by time
sup logs -f                   # follow
sup logs develop -f           # one whole session
sup logs develop:pr-review -f # one agent
sup logs develop docs -f      # a couple
sup logs -n 100               # more backlog
sup logs -n 0 -f              # only new events
```

When every selected agent is in one session, the gutter drops the session name
and shows just `pr-review`.

States:

| | | |
|---|---|---|
| `.` | `starting` / `idle` | booting, or alive and not working on anything |
| `*` | `working` | in a turn |
| `!` | `blocked` | waiting on you |
| `+` | `done` | turn finished |
| `x` | `error` / `gone` | crashed or stopped |

### Jump in

```bash
sup attach develop:pr-review   # select that agent's window and attach
sup attach develop             # attach to the session as-is
```

`ctrl-b n` / `ctrl-b p` to move between agents in a session, `ctrl-b (` / `)`
to move between sessions, `ctrl-b d` to detach. Detaching leaves everything
running.

Works from inside tmux too — including from within a `sup` session itself.
`tmux attach` refuses to nest, so when `$TMUX` is set `sup` uses `switch-client`
to move your existing client instead. Attaching to something that isn't running
tells you so rather than dumping a tmux error.

### Stop

```bash
sup stop develop:pr-review        # one agent
sup stop develop --all            # the whole session
sup stop develop:main docs:main   # several
```

A bare session ref that holds more than one agent needs `--all`. Killing five
agents mid-turn is one keystroke away from killing one, so it asks you to mean
it.

### Forget

`stop` kills the tmux window but leaves the log, so the agent keeps showing up
in `sup ps -a` as `gone` — the log *is* the state, so nothing else could make it
disappear. `prune` deletes the logs of everything that no longer has a window:

```bash
sup prune                      # everything that isn't live
sup prune -n                   # show what that would remove
sup prune develop              # only within one session
sup prune develop:pr-review    # only that one
```

Live agents are never touched, and if tmux can't be reached it refuses outright
rather than guess that everything is dead. It does throw away that agent's
history, which no other command does — `-n` first if you care.

---

## The workflow it's built for

Two panes. `sup logs -f` in one, your own work in the other. When a line goes
`!  blocked`, `sup attach <ref>`, answer the prompt, `ctrl-b d`, back to what
you were doing.

Sessions are for grouping work, not for isolation: one session per thing you're
working on, one agent per strand of it.

```bash
sup start develop "review bug 1"
sup add develop:pr-review "check out pr 239"
sup add develop:flake "the webhook test fails 1 in 5 runs, find out why"

sup logs develop -f
```

**tmux is where you act. `sup logs` is where you watch.** Don't try to work out
what an agent is doing by staring at its pane — that's what the log is for. And
don't try to answer prompts from the log — that's what attach is for.

---

## Isolation is your job

`sup` runs agents wherever you point `--cwd`. It does not create worktrees or
containers. Two agents pointed at the same directory *will* edit the same files,
whether or not they're in the same session.

For parallel work on one repo:

```bash
git -C ~/code/api worktree add ../api-auth -b agent/auth
git -C ~/code/api worktree add ../api-perf -b agent/perf

sup start api "migrate auth to the new token format" --cwd ~/code/api-auth
sup add api:perf "profile and fix the slow list endpoint" --cwd ~/code/api-perf
```

Two commands instead of one, and you keep full control over branches and base
commits. For stronger isolation, put a container or VM around `--cwd`; `sup`
neither knows nor cares.

---

## How it works

Each agent appends structured events to `~/.sup/logs/<session>/<agent>.jsonl`.
Claude Code does it through hooks (`sup` generates `~/.sup/claude-hooks.json`
and starts Claude with `--settings`); pi does it through a small extension
(`~/.sup/pi-sup.ts`, passed with `-e`). Both are handed the log path in
`$SUP_LOG` and write straight to it. `sup logs` tails those files and `sup ps`
reads the last line of each.

That's why there's no daemon: the files *are* the state. Nothing to start,
nothing to crash, and it survives reboots for free.

The logs are event streams, not terminal captures. Both agents are full-screen
TUIs, so piping their output would give you redraw escape sequences rather than
a transcript. Hooks give you `Bash pytest -x tests/` instead.

tmux sessions are named `sup/<session>`, so `sup stop develop` can't touch a
tmux session of your own that happens to be called `develop`. Set `SUP_TMUX` to
change the prefix.

See `spec.md` for the reasoning behind this and the other design decisions.

---

## Troubleshooting

**Nothing shows up in `sup logs`.** The hooks aren't loading. Run `/hooks`
inside the Claude session to check, and confirm `SUP_LOG` is set in that pane
(`echo $SUP_LOG`). If you moved the `sup` script after starting the agent, the
hook config points at the old path — restart the agent.

**The task never got typed.** The TUI wasn't up yet when `send-keys` fired.
Raise `--delay`. Resuming a session takes longer to boot than starting fresh.

**An agent shows `blocked` when it's just idle.** Claude's `Notification` hook
fires for both, and `sup` disambiguates on the message text. It's the most
fragile part of the tool. The real fix is a `PreToolUse` hook that auto-approves
your allowlisted commands, so routine tool calls stop blocking at all — see the
last section of `spec.md`.

**`sup ps` says `gone` but the agent is alive.** `ps` cross-checks tmux window
names against log names. If you renamed the window, or moved it to another
session, they no longer match.

**`sup add` says there's no session.** Sessions aren't implied — `sup start`
creates one, `sup add` requires one. `sup ps` shows which are open.

**Logs grow forever.** They do. `sup start`/`sup add` truncate the log for that
ref, and `sup prune` drops the logs of agents that are no longer running.
There's no rotation.
