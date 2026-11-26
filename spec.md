# sup — design spec

Run several coding agents on different tasks, watch what they're doing the way
you'd watch `docker compose logs`, and jump into any one of them when it needs
you.

This document records the decisions and why they were made. The README covers
usage.

---

## 1. Scope

**In:** launching agents on tasks, seeing their activity in real time, knowing
which one is blocked, attaching to any of them.

**Out:** sandboxing, git worktree management, scheduling, cost control,
multi-machine fleets. Every one of those is a real problem; none of them is
*this* problem, and folding them in was what made the first two drafts of this
tool worse than the third.

Supported agents: Claude Code and pi. Adding a third means writing an
event→state mapping, not touching the core.

---

## 2. Decisions

### 2.1 Log events, not terminal bytes

**Decision:** each agent appends structured JSONL to its own log file. `sup
logs` reads those files. The terminal output is never captured.

**Why:** the obvious implementation is `tmux pipe-pane -o -t <pane> 'cat >>
log'`, which tees a pane's raw output to a file. It fails here for a specific
reason: both Claude Code and pi are full-screen TUIs that redraw. What lands in
the file is cursor-positioning escapes and repainted frames, not a transcript.
`tmux capture-pane` has the complementary problem — it renders the screen
correctly but returns only the current viewport, because alternate-screen
programs have no scrollback to read.

Both agents already emit exactly what we want out-of-band:

| | mechanism | delivery |
|---|---|---|
| Claude Code | hooks configured via `--settings` | spawns a command per event, JSON on stdin |
| pi | TypeScript extension (`pi -e file.ts`) | in-process callbacks |

So the log line is `Bash pytest -x tests/test_webhook.py`, not a screenful of
ANSI. That is closer to what `docker logs` gives you than a terminal capture
would have been.

**Cost:** activity is only as granular as the events the agent emits. Model
reasoning, token streaming, and anything between two tool calls are invisible.
Accepted — for supervision, "what is it doing and is it stuck" is the question,
and tool calls answer it.

### 2.2 No daemon

**Decision:** there is no long-running supervisor process. State lives in files.

**Why:** an earlier draft ran an asyncio server on a Unix socket, with an
in-memory store, an event bus and subscriber fan-out. Once logging moved to
append-only files (2.1), every one of those existed only to hold state that the
files already held. `sup ps` reads the last line of each log; `sup logs -f`
tails them. Deleting the daemon removed ~250 lines and the entire class of
"supervisor died, fleet is now unobservable" failures.

**Consequences:**
- Nothing to start, supervise, or restart. State survives reboots for free.
- Multiple writers append concurrently. Line-buffered appends under `PIPE_BUF`
  are atomic on Linux and macOS, so interleaving is safe in practice.
- No server-side `wait` primitive. If you want to block until an agent
  finishes, poll `sup ps` or tail the log. Deliberate: nothing needed it.
- Logs grow without bound and are never rotated. `sup start`/`sup add` truncate
  the log for that ref on each run, which is the whole retention policy.

### 2.3 State is derived, not stored

**Decision:** an agent's state is the `state` field of the last line of its log.

**Why:** one source of truth, no reconciliation, no way for a stored state to
drift from the event history that produced it. Restarting `sup` cannot lose
state because `sup` holds none.

**Exception:** `sup ps` cross-checks tmux. A log whose last line says `working`
but whose tmux window no longer exists is reported `gone` — because a crashed
agent stops emitting events by definition, and the absence of events is not
itself an event. If tmux can't be queried at all, `ps` leaves the state alone
rather than claiming everything is dead.

### 2.4 The state vocabulary

`starting` → `idle` → `working` → `blocked` → `done` → `gone`

`idle` and `done` are separate on purpose. An earlier version collapsed them and
produced a real bug: waiting for "idle" resolved instantly, because both agents
pass through a ready-but-not-yet-working state at session open. `idle` means
alive and not in a turn; `done` means a turn completed. Anything that fans out
work and waits for results needs that distinction.

Mappings:

| Claude Code hook | state | | pi event | state |
|---|---|---|---|---|
| `SessionStart` | idle | | `session_start` | idle |
| `UserPromptSubmit` | working | | `agent_start` | working |
| `PreToolUse` | working | | `tool_call` | working |
| `Notification` | blocked | | | |
| `Stop` | done | | `agent_settled` | done |
| `SessionEnd` | gone | | | |

Two notes on that table:

`PreToolUse` carries the tool name and its input, which is what makes the log
readable. The relay pulls `command`, `file_path` or `pattern` out of
`tool_input` and truncates to 100 characters.

pi uses `agent_settled`, not `agent_end`. `agent_end` can be followed by an
automatic retry, a compaction, or a queued continuation; settling is the point
at which nothing further is pending. Reporting `done` at `agent_end` hands work
downstream while the agent is still going.

### 2.5 `Notification` is disambiguated on message text

**Decision:** Claude's `Notification` hook maps to `blocked`, except when the
message contains "waiting for your input", which maps to `idle`.

**Why:** the event fires both for "needs permission to use Bash" and for "has
been idle a while". Only the message distinguishes them.

**This is the weakest line in the tool** and is documented as such. If it
misfires, the fix is not better string matching — it's a `PreToolUse` hook that
returns a permission decision, which converts most blocks into automatic
approvals and leaves only genuine decisions to surface. See 2.8.

### 2.6 tmux for interaction, logs for observation

**Decision:** agents run interactively in tmux windows, one per agent, grouped
into sessions — one tmux session per `sup` session. `sup attach` selects a
window and execs into the session.

**Why:** headless mode (`claude -p`, `pi --mode json`) yields cleaner machine
output but gives up the pane. When an agent blocks on a decision only a human
can make, there has to be something to attach to. Keeping the TUI and pushing
state out-of-band gets both.

The division of labour: **tmux is where you act, `sup logs` is where you
watch.** Neither replaces the other.

tmux sessions are created as `sup/<session>`, not `<session>`. The prefix
(overridable with `SUP_TMUX`) keeps the namespace disjoint from the user's own
sessions, which matters because `sup stop <session>` kills a tmux session by
name and would otherwise be able to destroy unrelated work that happened to
share it. It also makes "which sessions are mine" a prefix match in
`list-windows -a` rather than a guess.

`attach` picks its verb from `$TMUX`. Outside tmux it `select-window`s and then
`exec`s `tmux attach`. Inside tmux — including inside the `sup` session — it
uses `switch-client`, because `attach` refuses to nest and would otherwise
replace the caller's shell with a process that immediately errors out. The
target window is checked against the live window list first, so a typo produces
a message rather than a tmux error.

### 2.7 CLI arguments, no config file

**Decision:** `sup start <ref> "<task>" --cwd <dir> --agent <claude|pi>`.
Every parameter is a flag.

**Why:** an earlier draft used a `jobs.toml` with per-job isolation modes,
branch names and environment blocks. It made the common case — launch one agent
on one task right now — require editing a file first. Agents are started ad hoc,
one at a time, in response to something you just noticed. That is a command
line, not a manifest.

**Cost:** re-running a fleet of five means five commands or a shell script. If
that becomes routine, a shell script is the right answer, not a new file format.

### 2.8 Prompts are typed into the pane

**Decision:** after launching the agent, `sup start` waits `--delay` seconds
(default 2) and then `tmux send-keys -l <task>` followed by `Enter`.

**Why:** it's the only way to seed an interactive TUI with a prompt. `-l` sends
the text literally so that words like `Enter` or `Space` in the task aren't
parsed as key names.

**Cost:** the delay is a guess. Too short and the prompt is typed before the TUI
is ready and lands nowhere. `--delay` exists because the right value depends on
the machine and on whether the agent is resuming a session. This is the ugliest
part of the design and the direct price of keeping the pane interactive.

### 2.9 The relay fails silently

**Decision:** the hook relay wraps its socket/file write in a bare `except` and
always exits 0.

**Why:** it runs inside the agent's execution path, once per lifecycle event. A
relay that raises, blocks, or returns nonzero degrades or stalls the agent it
was meant to observe. Losing a log line is strictly better than wedging a
running agent. Observability must never be load-bearing.

### 2.10 Isolation is out of scope

**Decision:** `--cwd` points at any directory. `sup` does not create worktrees,
copy directories, or run containers.

**Why:** an earlier draft had three isolation modes and it was the single
largest source of complexity, for a decision that belongs to the user and their
repo layout. `git worktree add ../feat-x` before `sup start --cwd ../feat-x` is
one extra command and infinitely more flexible.

**Understand what this means:** agents started in the same directory will edit
the same files, and agents in different directories still share ports,
databases, and Docker state. `-e PORT=4001` is passed through to the pane for
exactly this reason. If you need real isolation, put it around `--cwd` — a
worktree, a container, a VM — and `sup` neither knows nor cares.

### 2.11 One ref grammar, `session[:agent]`

**Decision:** every subcommand takes the same ref. `develop` is a session;
`develop:pr-review` is one agent in it. A bare session defaults to the agent
`main` where a single target is needed (`start`, `attach`) and means "all of
them" where a set is (`logs`, `stop`).

**Why:** the first version had a flat namespace — one tmux session, one window
per agent, names unique across the whole machine. That is fine for three agents
and wrong for the way the tool is actually used: work arrives grouped. You are
reviewing a bug, and while doing it you want a second agent on the PR that might
be related. Those two belong together — you want to watch them together, attach
between them with `ctrl-b n`, and stop them together — and they have nothing to
do with the docs agent running in the next session over.

The colon is not a new idea to learn: it is exactly how tmux spells
`session:window`, which is what a ref resolves to.

**Why `start` and `add` are separate verbs** when they are one code path with
opposite guards: `start` errors if the session exists, `add` errors if it
doesn't. Collapsing them into one command that creates on demand would make a
typo — `sup add develp:x` — silently open a second session rather than say the
first one isn't there. The two verbs also state the grouping in the command
itself, which is most of how the model gets taught.

**Why `main`** as the default agent name rather than a slug of the task or a
counter: it is predictable, so `sup attach develop` always lands somewhere
known. A task slug is self-documenting in `ps` but unstable and collision-prone;
a counter means nothing. `add` falls back to `agent-2`, `agent-3`, … only once
`main` is taken.

**Cost:** `stop` gained a destructive mode. `sup stop develop` kills a whole
session, one word away from `sup stop develop:main`. It requires `--all` when
the session holds more than one agent — the only guard rail in the tool, and
justified because it is the only irreversible command.

### 2.12 `$SUP_LOG` is the whole contract with the relay

**Decision:** the Claude relay writes to the path in `$SUP_LOG`, the same
variable the pi extension already used. `$SUP_AGENT` survives only as a display
label.

**Why:** the relay used to take a name and rebuild the path itself. Once the
path was two levels deep (`logs/<session>/<agent>.jsonl`) that would have meant
teaching the hook path about ref grammar — inside the agent's execution path,
where 2.9 says the code should be as close to nothing as possible. Passing the
resolved path removes the resolution instead of duplicating it, and makes both
adapters use one mechanism.

---

## 3. Layout

```
~/.sup/
  logs/<session>/<agent>.jsonl   append-only event log, one per agent
  claude-hooks.json              generated; passed via claude --settings
  pi-sup.ts                      generated; passed via pi -e
```

A directory per session rather than a `session__agent.jsonl` flat file: it makes
"every agent in this session" a glob and keeps ref parsing out of the filename.

Both generated files embed absolute paths computed at write time from
`sys.executable` and `__file__`. Moving or renaming `sup` breaks the hooks of
already-running agents until the next `sup start` regenerates them.

Log record:

```json
{"ts": 1757450855.2, "state": "working", "msg": "Bash pytest -x tests/", "session_id": "abc123"}
```

`session_id` is captured so an agent can be resumed later (`claude --resume`,
`pi --session`). Nothing in `sup` uses it yet.

---

## 4. Known limits

- Activity granularity is bounded by the agents' own event vocabularies (2.1).
- `Notification` disambiguation is text-based and fragile (2.5).
- `--delay` before typing the initial prompt is a race (2.8).
- No log rotation; `sup start`/`sup add` truncate the log for that ref.
- Nothing reconciles a renamed or moved tmux window with its log, so `ps`
  reports it `gone` (2.3).
- No programmatic way to answer a blocked agent — `sup attach` is the answer.
- `sup` is a Python script, not a compiled binary, and Python 3.11+ is required.

---

## 5. Deliberately not built

**Answering blocks automatically.** A `PreToolUse` hook can return
`{"hookSpecificOutput": {"permissionDecision": "allow"}}` for allowlisted
commands, so routine tool calls never block and never interrupt. This is the
highest-value addition and the one that makes 2.5 mostly moot. Left out because
the allowlist is a policy decision, not a tool decision.

**Notification on block.** A terminal bell or OSC 9 escape when a worker enters
`blocked`, so you don't have to be watching the log.

**Waiting.** No `sup wait <name>` to block until `done`. Poll `sup ps` if you
need it.

**PTY ownership.** Owning real PTYs instead of shelling out to tmux would give
persistence across tmux restarts and remove the `send-keys` timing race — the
approach Herdr takes with `portable-pty`. It is also most of a terminal
multiplexer. Not worth it until tmux is demonstrably the thing in the way.
