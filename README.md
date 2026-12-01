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

```
$ sup history ls
  1 * live     f242fa45 claude   3s  develop:main    Rework the webhook retry path
  2 * live     db9bd3fc claude  41s  ghostty(pts/10) Audit the migration scripts
  3 + finished 8e06008c claude  20h                  Why the prompt wasn't sending
```

One file. No daemon, no config file, no dependencies.

---

## Install

```bash
./install.sh                   # -> ~/.local/bin/sup
./install.sh --prefix ~/bin    # somewhere else
./install.sh --uninstall       # remove it; ~/.sup is left alone
```

It's one file with no dependencies, so if you'd rather not run a script,
`install -m 755 sup ~/.local/bin/` is the whole of it. The script just adds the
checks around that: the right Python, a directory that's actually on your PATH,
and a warning if you've left a second copy of `sup` somewhere else — see below
for why that one matters.

Needs Python 3.11+, tmux 3.2+, and whichever agents you want to run (`claude`,
`pi`). `sup history` additionally uses `rg` and `fzf` when they're there — it
falls back to reading the files itself without ripgrep, and `history pick` is
the only thing that needs fzf outright. The installer reports what's missing
rather than refusing.

**Don't move or rename `sup` afterwards.** The generated hook config points at
its absolute path, so relocating it silently breaks reporting for agents that
are already running — and a stale copy at the old path keeps being the one they
report to. (Restarting them fixes it; re-running the installer tells you when
it's a risk.)

`sup --version` prints what you've got, and CHANGELOG.md says what changed.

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
| `--permission-mode <mode>` | claude's permission mode, so it asks less or nothing |
| `--trust` | accept claude's folder trust dialog for `--cwd` before launching |
| `--delay <s>` | wait before typing the task (default 2) |

`--permission-mode` is passed straight through to `claude --permission-mode`:
`manual`, `acceptEdits`, `auto`, `plan`, `dontAsk`, `bypassPermissions`. With no
flag you get claude's own default, which means an unattended agent will sit
`blocked` the first time it wants to run something. It's a claude flag, so
`--agent pi --permission-mode …` is an error rather than a silent no-op, and the
mode is recorded on the `starting` line of the log so a log says what the agent
was allowed to do.

`--trust` is for a `--cwd` claude hasn't been run in before. The first time it
is, claude asks "do you trust the files in this folder?", and that dialog sits
in front of the input box — so the task, typed two seconds later, lands on the
dialog and the agent never starts. `--trust` marks the folder trusted in
`~/.claude.json` (or `$CLAUDE_CONFIG_DIR/.claude.json`) first, so there is no
dialog to land on:

```bash
sup start review "audit this" --cwd ~/code/fresh-clone --trust
```

It's opt-in on purpose. `sup` is a generic launcher and trusting a folder is
your decision, so without the flag nothing outside `~/.sup/` is written. It's a
claude flag, so `--agent pi --trust` is an error; if the config can't be read
or written, `sup` says so and launches nothing. To undo it, drop the folder's
entry under `projects` in that file, or set its `hasTrustDialogAccepted` to
`false`.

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

### Answer a blocked agent without attaching

`sup ps` tells you an agent is `blocked`, but not what it's asking. `screen`
prints the pane as text, and `send` types into it — so a permission prompt can
be answered from a script, or from another agent, without a terminal.

```bash
sup screen develop                            # the question, as text
sup send develop --key 1                      # answer it
sup send develop --text "use the staging db" --key Enter
```

`--text` is typed literally and first; each `--key` is pressed after it, in
order, using tmux key names (`1`, `Enter`, `Escape`, `Up`, `Tab`, `C-u`, …).
Passing neither is an error.

The catch with answering a screen you read a moment ago is that the agent may
have moved on, and a bare `1` would then land on whatever question replaced it.
So `screen` also prints a fingerprint, and `send --expect` refuses to type
unless the screen still has it:

```bash
$ sup screen develop --json
{"ref": "develop:main", "screen": "…", "fingerprint": "3f2a9c01e4b7"}

$ sup send develop --expect 3f2a9c01e4b7 --key 1
sent to develop:main
```

If the screen moved, nothing is sent and `send` exits `3` so a caller can tell
that apart from a real failure. The fingerprint ignores digits and spinner
glyphs, so a question that is merely still waiting — with its timer and token
count ticking — keeps the same fingerprint, while a question that was actually
replaced does not.

`--json` on `screen` is the shape to build on: `{"ref", "screen",
"fingerprint"}`, one object, nothing to parse out of the pretty output.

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

### Every session, not just sup's: `sup history`

`sup ps` shows the agents sup started. `sup history` shows every session on the
machine — including the ones you started by hand, weeks ago, in a terminal
that's long gone — by reading the transcripts Claude and pi already keep for
themselves. There's nothing to enable; it's reading files that are already
there.

```
$ sup history ls
  1 * live     f242fa45 claude   3s  develop:main    Rework the webhook retry path
  2 * live     db9bd3fc claude  41s  ghostty(pts/10) Audit the migration scripts
  3 + finished 8e06008c claude  20h                  Why the prompt wasn't sending
```

A listed session is one conversation, named by the id its agent gave it — not a
tmux session. Rows sup started carry their ref, and `sup attach <ref>` goes
straight there.

```bash
sup history ls                  # sessions for the current directory
sup history ls -a               # every project
sup history ls ~/code/api       # one project
sup history show 3              # read the tail of one
sup history resume 3            # pick it back up where you left off
sup history resume 3 --fork     # branch, leaving the original intact
sup history pick                # fzf with a preview, then resume
sup history where               # which pane each running agent is in
sup history status              # Claude Code status line; reads stdin
```

An index means the row of the last listing, so `resume 3` refers to the
`history ls` you just ran. An id prefix works anywhere an index does.

`resume` replaces the process with the agent, in the directory the session ran
in, so you land back where you left off. It refuses on a live session and tells
you where that session already is — `--force` opens a second view anyway.

Then there's the question of which session something was in:

```bash
sup history grep "flaky test"          # here
sup history grep -a "RetryPolicy"      # everywhere
sup history grep -c "race condition"   # conversation only, no tool output
sup history grep -E "fix.*auth"        # regex
```

It searches what you and the agent said, the commands it ran, and the output it
got back. A row with no snippet matched elsewhere in the file — a path, a diff —
which still answers "did this session touch that?". Results are a listing, so
`sup history show 2` reads the second hit.

#### Claude Code's status line: `sup history status`

The same transcript reading, pointed at the session you're sitting in. Claude
Code pipes a JSON payload on stdin after each turn and shows the first line a
command prints:

```bash
$ echo '{"model":{"display_name":"Opus 5 (1M)","id":"claude-opus-5[1m]"}}' \
    | sup history status
Opus 5 (1M) · ctx 79.2k/1M 8%
```

Wire it up in `~/.claude/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "sup history status",
    "refreshInterval": 5
  }
}
```

It shows the model, how much context is loaded, and the directory — green under
50%, yellow under 80%, red above. "Loaded" is the tokens the model actually saw
on its last turn: newer Claude Code versions hand that over in the payload, and
otherwise it's read off the newest main-thread assistant turn in the transcript,
skipping subagent sidechains since those carry their own context. The window is
taken from the payload when it's there, and inferred from a `[1m]` model id when
it isn't.

It never fails. A missing payload, malformed JSON or an unreadable transcript
prints `ctx -` rather than an error, because a broken status line is worse than
an empty one. `--dump` writes the payload Claude Code sent to
`~/.sup/status.json`, which is how you find out what a new version added.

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

`sup history` is the other half, and it works the other way round: it reads the
agents' own transcripts (`~/.claude/projects`, `~/.pi/agent/sessions`) rather
than sup's logs, so it sees sessions sup never started. Transcripts can be
megabytes, so listing reads only a bounded head and tail of each — enough for
the cwd and the title — and `grep` shells out to ripgrep as a prefilter before
parsing anything.

Liveness is the one thing a transcript doesn't record: no agent writes an
"ended" marker, and no process carries its session id. For sup's own agents
there's no need to guess — the Claude hook payload and pi's extension context
both carry the session id, `relay` writes it into the log, and `history` joins
on it, which is where the refs in `sup history ls` come from. For everything
else it's inferred: count the running agents per directory, call that many of
the most recent transcripts live. A location is only printed when it's certain;
with two agents in one directory `history where` lists the candidates instead
of picking one.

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

---

## Releasing

For whoever maintains this. The version lives in one place — `VERSION` near the
top of `sup`, which `sup --version` prints — so a release is: make the three
places agree, then tag.

```bash
# 1. bump VERSION in sup, add a "## 0.3.0 — <date>" section to CHANGELOG.md
# 2. commit and push
./release.sh --dry-run          # run every check, change nothing
./release.sh                    # tag, push the tag, publish the release
```

`release.sh` doesn't edit anything — writing the version and the changelog is
the part worth doing by hand. What it does is refuse to cut a release that would
be wrong: the version you asked for must match what `sup` reports, the changelog
must have a section for it with something in it, the tree must be clean, HEAD
must already be pushed (or the tag points at a commit GitHub hasn't got), and
the tag must not exist here or on the remote. Then it prints the notes it's
about to publish and asks before anything leaves the machine.

The GitHub release gets the changelog section as its body and `sup` itself as an
asset, which is what makes this work without cloning:

```bash
curl -L https://github.com/nuxion/sup/releases/latest/download/sup \
  -o ~/.local/bin/sup && chmod +x ~/.local/bin/sup
```

Flags: `--draft` to look at it before publishing, `--no-github` to tag without
publishing, `--yes` to skip the confirmation, `0.3.0` to state the version
explicitly and have it checked rather than assumed.
