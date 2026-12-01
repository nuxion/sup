# sup — design spec

Run several coding agents on different tasks, watch what they're doing the way
you'd watch `docker compose logs`, and jump into any one of them when it needs
you. Then find the session you had last week and pick it back up.

This document records the decisions and why they were made. The README covers
usage.

---

## 1. Scope

**In:** launching agents on tasks, seeing their activity in real time, knowing
which one is blocked, attaching to any of them. Also — since `sup history` —
finding a session that already happened and picking it back up, whether or not
`sup` is the one that started it.

**Out:** sandboxing, git worktree management, scheduling, cost control,
multi-machine fleets. Every one of those is a real problem; none of them is
*this* problem, and folding them in was what made the first two drafts of this
tool worse than the third.

The tool therefore has two halves, and they face opposite directions. The
supervisor half (`start`, `ps`, `logs`, `attach`, `stop`, `prune`) owns agents
it launched and knows their state because it arranged to be told. The reader
half (`history`) owns nothing and knows what the agents already wrote down.
Decisions 2.13–2.15 are about keeping that seam honest.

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
`list-windows -a` rather than a guess — which 2.15 later leans on to tell sup's
own panes apart from every other agent on the machine.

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

This extends to anything later added to the relay path. The session id lookup
of 2.15 is reached through a plain `.get` on the Claude side and optional
chaining inside a `try` on pi's, so an agent whose API has moved logs a line
without an id rather than throwing inside its own event handler. A degraded
join costs a ref in one listing; an exception there costs the user their agent.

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

**Decision:** every subcommand that addresses an agent takes the same ref.
`develop` is a session; `develop:pr-review` is one agent in it. A bare session
defaults to the agent `main` where a single target is needed (`start`,
`attach`) and means "all of them" where a set is (`logs`, `stop`).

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

**Later exception:** `sup history` does not take refs, because most of what it
addresses is not an agent sup owns. See 2.13.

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

### 2.13 Reading sessions is a subcommand, not a second tool

**Decision:** the transcript reader is `sup history`, one command group inside
`sup`. It shipped first as a separate script called `sesh`, which is gone — not
deprecated, not aliased, removed.

**Why:** the two halves overlap on exactly one thing — a session you care
about — and splitting that across two binaries meant neither could answer the
whole question. `sesh ls` could see every session on the machine but had to
*guess* which were alive; `sup ps` knew precisely which were alive but could
only see its own. Both facts live in one process now, and 2.15 is what that
buys.

**Why `history` and not `sessions`:** "session" was already taken. A sup session
is a tmux session holding agents, and `sup ps` lists those. `sup sessions ls`
would have read as "list my sup sessions" while meaning "list every transcript
Claude and pi ever wrote" — the worst kind of name, one that is wrong only on
second reading. `history` says *past*, which is the actual distinction.

**Consequence accepted:** two addressing schemes in one CLI. The supervisor
half takes refs (2.11); `history` takes an index into the last listing, or a
session-id prefix. They are not interchangeable and deliberately don't look
alike — `develop:pr-review` versus `3` or `f242fa45`. A ref names a *window sup
owns*; an index names *a conversation*, most of which sup never touched. Where
both exist for one session, `history ls` prints the ref, because `sup attach
<ref>` is the more useful thing to be told.

### 2.14 `history` reads the agents' transcripts, not sup's logs

**Decision:** `history` derives everything from the JSONL transcripts the
agents keep for themselves — `~/.claude/projects/<slug>/<uuid>.jsonl` and
`~/.pi/agent/sessions/<slug>/<ts>_<uuid>.jsonl`. It never reads `~/.sup/logs`
for content, and it never writes to a transcript.

**Why:** the whole point is the sessions `sup` did not start. Those have no sup
log, and there is no moment at which sup could have created one. The transcripts
are already there, already append-only, already the agents' own record — the
same reasoning as 2.2, applied to files someone else writes.

Three consequences shape the implementation:

*Transcripts are large.* Megabytes each, thousands of them. A listing reads a
bounded head (64KB — enough to find `cwd`) and a bounded tail (256KB — enough
to find the newest title and last prompt) of each file, and walks at most 5000.
The tail is seeked by byte offset, so its first line is dropped as a probable
fragment.

*Search needs a prefilter.* `history grep` shells out to `rg -l` over the whole
corpus before parsing a single line of JSON, in batches of 400 paths to stay
under `ARG_MAX`. Without ripgrep it degrades to parsing everything, which works
and is slow. The prefilter matches raw bytes, so a session can hit on a path or
a diff with no conversational match — reported as "elsewhere in file", because
"did this session touch that?" is a real question with a different answer.

*The cwd in the directory name is lossy.* Both agents slug the cwd by flattening
`/` and `.` to `-`, which cannot be reversed. The real `cwd` is read out of the
transcript body instead; un-slugging is a last-resort guess for a file that
doesn't carry one.

### 2.15 Liveness is known for sup's agents and inferred for everyone else

**Decision:** a transcript is live if sup's own log says so; failing that, the
running agent processes are counted per directory and that many of the most
recently written transcripts are called live.

**Why the two paths:** a transcript records no ending. No agent writes an
"ended" marker, a killed agent writes nothing at all, and no running process
carries its session id in argv, environ or open fds — so from the transcripts
alone, "live" is not observable.

For sup's own agents it doesn't have to be. The Claude hook payload carries
`session_id`, pi exposes `ctx.sessionManager.getSessionId()`, the relay writes
it into the log (3, log record), and `history` joins transcript id → agent ref →
tmux window. That makes state a lookup and location a fact, which is where the
refs in `sup history ls` come from. It is also why the id is now recorded on
*every* pi event rather than once at session start: `/new`, `/resume` and
`/fork` re-fire `session_start` with a new id in the same window, so the log
holds several and the last one wins.

For everything else the count is the best available evidence, and it is kept
deliberately weak: it will say *that* something is live, but a location is
printed only when it is unambiguous — one running agent in that directory means
one possible pane. With two, `where` is left blank and `history where` lists the
candidates instead of picking one. Guessing a pane is worse than not answering,
because the answer is a command the user is about to run.

**The one trap worth recording:** sup's own panes must be excluded from that
count. They are identified by the `sup/` tmux session prefix (2.6). Counting
them would attribute every sup agent twice — once by id, once by `pgrep` — and
each double-count promotes an unrelated transcript in the same directory to
`live`.

### 2.16 Install is a copy, and the installer exists to say so

**Decision:** `install.sh` copies `sup` into a bin directory. There is no
package, no build step, and no entry point. The
non-functional setuptools metadata in `pyproject.toml` was removed rather than
repaired.

**Why not a package:** `pip install sup` would need `sup` to be an importable
module, which means naming it `sup.py` and reaching it through a generated
console script. The file would still be one file; it would just no longer be
the thing you run, and `__file__` in the generated hook config (2.12, 3) would
point into site-packages. A copy keeps the path the user chose the path the
agents report to.

**Why a script at all,** when the honest install is one `install` command: the
checks are the content. The script's real job is the two things a copy can't
tell you — that `$PREFIX` isn't on your `PATH`, and that another `sup` is
sitting further down it. The second one is the whole reason it exists; see
below.

**The failure it's built to prevent:** generated hook config embeds the absolute
path of the file that wrote it, so two copies of `sup` means agents reporting to
whichever one launched them. The symptom is a half-populated `sup ps` after an
upgrade that appeared to work. The installer walks `$PATH` by hand to find the
other copies, because `command -v` stops at the first hit and bash has no `-a`
for it — the copy that matters is precisely the one it wouldn't report. (The
first draft of the installer used `command -v -a`, which is a zsh-ism; it
silently found nothing, including a genuinely stale copy that was sitting
there.)

**Deliberately not done:** the installer does not edit shell config, does not
install tmux or an agent, and does not refuse when something optional is
missing. It reports and continues. `--uninstall` removes only what it put
there — `~/.sup` holds the logs, and deleting someone's history is not an
uninstaller's call.

### 2.17 One version, in the file

**Decision:** `VERSION` near the top of `sup` is the only place the version is
written. `sup --version` prints it, the `starting` log line records it (3), and
CHANGELOG.md explains it. Nothing derives it from git, and no second file
restates it.

**Why not `pyproject.toml`:** two declarations of one number is a drift bug
waiting for the first release someone does in a hurry. Since 2.16 removed the
packaging metadata, the file that gets installed is also the file that knows
what it is.

**Why it's in the log:** the `starting` record carries `sup: <version>` so a log
line is attributable to a copy of the tool. Combined with 2.16's failure mode,
that turns "an old copy is still running the hooks" from a guess into something
you can read off `sup logs`.

**Scheme:** `MAJOR.MINOR.PATCH`, and until 1.0 MINOR means "commands or output
changed". The surfaces that count as breaking once there is a 1.0 are the ones
other things can be built on: the ref grammar (2.11), the existing fields of
the log record (3), `$SUP_LOG` (2.12), and the exit status of anything
scriptable. Activity text is not one of them — it's for reading, and 2.1 bounds
what it can even say.

### 2.18 A release is a tag; the script is the pre-flight

**Decision:** `release.sh` reads the version out of `sup`, checks that
everything else agrees with it, then creates an annotated tag, pushes it, and
publishes a GitHub release whose body is the changelog section and whose asset
is `sup` itself. It edits nothing.

**Why the script doesn't bump the version:** writing `VERSION` and the changelog
section is the part that requires judgement — what changed, and whether that's a
MINOR. A script that did it from commit messages would be inventing the one
thing a human should state. So the split is: you write the claim, it refuses to
publish a claim that isn't true.

**What it refuses, and why each one is a real mistake:** a version that doesn't
match what `sup --version` reports (the asset would disagree with its own
release); a changelog with no section for it (a release with no notes); a dirty
tree (the tag wouldn't describe what you tested); unpushed commits (the tag
points at a commit GitHub hasn't got, and `--verify-tag` would fail *after* the
local tag existed); a tag that already exists here or on the remote (that
release is already cut). Then it prints the notes and asks, because pushing a
tag and publishing a release are the two things in this repo that leave the
machine.

**Why the single file is a release asset:** `sup` is one file, so "install the
released version" can be a `curl` into `~/.local/bin` with no clone and no
package index. That is only true as long as 2.16 holds.

**Deliberately not done:** no CI workflow that publishes on tag push. It would
move the decision to publish from a prompt you answered to a `git push` you
might not have meant, and the thing it would automate is already one command.
There is no build step for it to run, which is the only other reason to want
one.

### 2.19 `--trust` is opt-in, and it writes Claude's own config

**Decision:** `--trust` sets `projects[<cwd>].hasTrustDialogAccepted = true` in
`$CLAUDE_CONFIG_DIR/.claude.json` (or `~/.claude.json`) before launching, and
`sup` does nothing of the kind without the flag.

**Why:** Claude Code's "do you trust the files in this folder?" dialog sits in
front of the input box. The prompt is typed `--delay` seconds after launch
(2.8), so on a folder Claude hasn't seen before the prompt lands on the dialog
and the agent never starts its task. The dialog cannot be answered by a flag on
`claude`, so the only way to clear it ahead of time is the key Claude Code sets
itself when you answer it.

**Opt-in, because this is not sup's file.** `sup` is a generic launcher; it
owns `~/.sup/` and nothing else. Trusting a folder is a security decision, and
a launcher that silently made it for every `--cwd` would be answering a
question that was asked of the user. With no flag, the dialog appears and you
answer it.

**How:** the write is one read–change–rename — temporary file in the same
directory, permissions copied from the original, `os.replace` over it. Running
Claude sessions rewrite that file themselves, so the point is both that a
reader never sees a half-written file and that the window for a lost write
stays in the milliseconds. If the file can't be read, parsed or written, `sup`
exits and launches nothing rather than starting an agent that will sit on the
dialog.

**Cost:** a clash is possible, if small (4). The trust is recorded for `--cwd`
exactly, so a session started by hand in a subdirectory may still ask. It's a
claude flag, so `--agent pi --trust` is an error rather than a silent no-op.

---

## 3. Layout

```
~/.sup/
  logs/<session>/<agent>.jsonl   append-only event log, one per agent
  claude-hooks.json              generated; passed via claude --settings
  pi-sup.ts                      generated; passed via pi -e
  history-last.json              the last `sup history` listing, so an index
                                 means the row the user just looked at
```

Read, never written (2.14):

```
~/.claude/projects/<slug>/<uuid>.jsonl          override the root with CLAUDE_HOME
~/.pi/agent/sessions/<slug>/<ts>_<uuid>.jsonl   override the root with PI_HOME
```

In the repo:

```
sup                            the tool
install.sh                     copies it onto your PATH (2.16)
release.sh                     tags, pushes and publishes a release (2.18)
CHANGELOG.md                   what changed, and what counts as a change (2.17)
LICENSE                        MIT
pyproject.toml                 formatter/type-checker config only (2.16)
README.md / spec.md            usage / this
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

The `starting` line additionally carries `agent`, `cwd` and `sup` (the version
that launched it, 2.17). Readers must tolerate fields they don't know and
fields that aren't there: every record is written by whichever copy of `sup`
was installed at the time.

`session_id` is what makes a log line joinable to a transcript, and so to a
resumable session (`claude --resume`, `pi --session`). It is the only field the
reader half reads out of sup's own logs (2.15).

`history-last.json` is cache, not state: delete it and the next listing rebuilds
it. It holds one listing for the whole machine rather than one per terminal,
which is the compromise noted in 4.

---

## 4. Known limits

- Activity granularity is bounded by the agents' own event vocabularies (2.1).
- `Notification` disambiguation is text-based and fragile (2.5).
- `--delay` before typing the initial prompt is a race (2.8).
- `--trust` can lose a write if a running Claude session rewrites
  `~/.claude.json` between sup's read and its rename (2.19).
- No log rotation; `sup start`/`sup add` truncate the log for that ref.
- Nothing reconciles a renamed or moved tmux window with its log, so `ps`
  reports it `gone` (2.3).
- No programmatic way to answer a blocked agent — `sup attach` is the answer.
- `sup` is a Python script, not a compiled binary, and Python 3.11+ is required.
- Not installable with pip, pipx or uv (2.16). `install.sh` is bash, so
  installing on a machine without bash is the manual `install -m 755`.
- Nothing stops two copies of `sup` at different paths from supervising the
  same machine, and agents keep reporting to the path that launched them.
  `install.sh` warns; it will not delete the other copy.
- The version is only as honest as the install. A copy you moved by hand
  reports whatever `VERSION` it was built with, which is correct, and says
  nothing about what else is on the PATH.
- `install.sh` and `release.sh` are bash, and `release.sh` additionally needs
  `gh` authenticated. Neither is needed to *run* `sup`.
- Nothing tests `sup` automatically. There is no test suite and no CI, so
  "the checks passed" before a release means the checks in `release.sh`, which
  are about the release and not about the code.
- An agent sup just started is invisible to `sup history` until the agent writes
  its first transcript line, which Claude does not do until the first turn. `sup
  ps` covers that window; the two listings are briefly inconsistent.
- `sup prune` deletes the log, and with it the id→ref link, so a pruned agent's
  transcript reverts to the inferred liveness of 2.15 and loses its ref.
- `history` indexes are one listing per machine, not per terminal. Two shells
  taking turns at `history ls` will clobber each other's numbering; id prefixes
  don't have that problem.
- `history` liveness is a count, not an identity (2.15). It cannot be wrong
  about *how many* sessions are live in a directory, and it can be wrong about
  *which*, when several were written within moments of each other.
- `history` reads `/proc` and `pgrep -x`, so liveness and `where` are
  Linux-only. The listing itself is portable.
- `history grep` searches the transcript as the agent wrote it, which includes
  tool output — secrets that passed through a tool call are findable in it. This
  is a property of the transcripts, not of `sup`, but `grep` is what makes it
  easy.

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

**Titles in `sup ps`.** The join of 2.15 runs both ways: `ps` could show the
title Claude gave the session instead of its last tool call. Left out because
it puts a transcript read behind the one command expected to be instant, and
`ps` answers "what is it doing", which the activity line already does better.

**`history resume --into <ref>`.** Resuming a past session into a new
sup-managed window, rather than replacing the current process, is the obvious
next use of the join. Left out until the simple form has been lived with:
`resume` currently has no opinion about tmux at all, which is what makes it
usable from anywhere.

**One merged listing.** No single command that shows sup's agents and every
past session together. The two have different nouns, different addressing
(2.13) and different reliability (2.15); the one honest way to show them in one
table would be to weaken all three.

**PTY ownership.** Owning real PTYs instead of shelling out to tmux would give
persistence across tmux restarts and remove the `send-keys` timing race — the
approach Herdr takes with `portable-pty`. It is also most of a terminal
multiplexer. Not worth it until tmux is demonstrably the thing in the way.
