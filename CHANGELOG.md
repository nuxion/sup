# Changelog

Versions are `MAJOR.MINOR.PATCH`. `sup --version` is the installed copy;
`VERSION` near the top of `sup` is the only place it's written down.

Until 1.0, MINOR is "commands or output changed", PATCH is "it behaves the way
it already claimed to". What counts as a breaking change, once there is a 1.0:
the ref grammar, the log record's existing fields, `$SUP_LOG`, and the exit
status of anything scriptable.

## 0.4.0 — 2026-12-01

- Added: `--trust` on `start` and `add`, which accepts claude's "do you trust
  the files in this folder?" dialog for `--cwd` before launching. That dialog
  sits in front of the input box, so on a folder claude hasn't seen the task —
  typed `--delay` seconds later — landed on the dialog and the agent never
  started. It marks the folder trusted in `$CLAUDE_CONFIG_DIR/.claude.json`,
  or `~/.claude.json`, with a read-change-rename that keeps the file's
  permissions and every other key; an unreadable or unwritable config is an
  error and no agent is launched. Opt-in, because trusting a folder is yours to
  decide — without the flag sup writes nothing outside `~/.sup/`. It's a claude
  flag, so pairing it with `--agent pi` is an error, and it's recorded on the
  `starting` log line.

## 0.3.0 — 2026-11-27

Three things an agent needs to be driven by something other than a person at a
terminal, and the one piece of `sesh` that `sup history` hadn't absorbed yet.

```
sup screen develop --json       # {"ref", "screen", "fingerprint"}
sup send develop --expect 3f2a9c01e4b7 --key 1
sup start develop "…" --permission-mode acceptEdits
sup history status              # Claude Code status line
```

- Added: `sup screen <ref>`, the agent's pane as text. `--json` gives one
  object — `{"ref", "screen", "fingerprint"}` — for callers that would
  otherwise parse the pretty output.
- Added: `sup send <ref> --text/--key`, typing into a pane without attaching:
  `--text` literally and first, then each `--key` in order, by tmux key name.
  `sup ps` says an agent is blocked; this is what answers it.
- Added: `sup send --expect <fingerprint>`, which sends only if the screen is
  still the one the caller read, and exits `3` if it moved — so an answer never
  lands on the question that replaced the one it was meant for. The fingerprint
  ignores digits and spinner glyphs, so a question still waiting keeps it while
  a question replaced does not.
- Added: `--permission-mode` on `start` and `add`, passed through to `claude
  --permission-mode`, and recorded on the `starting` log line. It's a claude
  flag, so pairing it with `--agent pi` is an error rather than a silent no-op.
- Added: `sup history status`, the Claude Code status line — model, context
  loaded against the window, directory — read from the payload Claude Code
  pipes on stdin, or from the transcript when the payload doesn't carry usage.
  This was `sesh status`, the last thing `sesh` did that `sup history` didn't,
  so a `statusLine` pointing at `sesh` can now point at `sup history status`.
  It never fails: no payload, bad JSON or an unreadable transcript prints
  `ctx -`, because a broken status line is worse than an empty one. `--dump`
  saves the payload to `~/.sup/status.json`.

## 0.2.0 — 2026-11-27

**`sup history`** — every session on the machine, live or finished, read from
the transcripts Claude and pi keep for themselves rather than from sup's logs.
So it sees the sessions sup never started, including ones you opened by hand in
a terminal that's long gone.

```
sup history ls           # sessions for this directory; -a for every project
sup history show 3       # read the tail of one
sup history resume 3     # pick it back up where you left off
sup history grep "flaky" # which session was that in?
sup history pick         # fzf with a preview, then resume
sup history where        # which pane each running agent is in
```

This was a separate tool called `sesh`. It's now a command group inside `sup`,
because the two halves each knew half of the same answer: `sesh` could see
every session but had to guess which were alive, and `sup ps` knew exactly
which were alive but only its own. Both facts live in one process now.

`sesh` itself is removed. If you had it installed, delete it — `sup history` is
the whole of what it did, and the old name is not kept as an alias.

- Added: the session-id join. The Claude hook payload and pi's extension
  context both carry the session id, so a transcript can be matched to the
  agent sup started. Sessions sup owns are listed with their ref and a known
  liveness; `sup history resume` on one points you at `sup attach <ref>`
  instead of opening a second view.
- Added: `sup --version` / `-V`, and a `sup` field on the `starting` log line,
  so a log says which copy of sup wrote it.
- Added: `install.sh`, with `--prefix` and `--uninstall`.
- Added: `release.sh` — checks that the version, the changelog and git agree,
  then tags, pushes and publishes a GitHub release with `sup` as its asset.
- Added: a LICENSE file. MIT, which is what the old packaging metadata claimed
  before it was removed.
- Changed: the pi extension records the session id on every event, not just at
  `session_start` — `/new`, `/resume` and `/fork` re-fire it with a new id in
  the same window, and the last one in the log is the live one.
- Changed: `sup`'s `main` handles a `--` separator and exits quietly on ctrl-c
  and a closed pipe.
- Note: an agent sup has just started is invisible to `sup history` until it
  writes its first transcript line, which Claude doesn't do until the first
  turn. `sup ps` covers that window.

## 0.1.0

First working version: `start`, `add`, `ps`, `logs`, `attach`, `stop`, `prune`,
for Claude Code and pi, over tmux, with no daemon.
