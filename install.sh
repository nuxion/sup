#!/usr/bin/env bash
# Install sup. It's one file, so this is a copy with the checks around it:
# the right Python, a directory on your PATH, and a warning about the one
# thing that actually goes wrong — a second copy left somewhere else.
set -euo pipefail

PREFIX="${SUP_PREFIX:-$HOME/.local/bin}"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMUX_PREFIX="${SUP_TMUX:-sup}"
UNINSTALL=0

BOLD=$'\033[1m'; DIM=$'\033[2m'; RESET=$'\033[0m'
GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'
[ -t 1 ] || { BOLD=""; DIM=""; RESET=""; GREEN=""; YELLOW=""; RED=""; }

say()  { printf '%s\n' "$*"; }
ok()   { printf '%s+%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%s!%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die()  { printf '%sx%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

usage() {
    cat <<EOF
usage: ./install.sh [--prefix DIR] [--uninstall]

  --prefix DIR   where to put it (default: \$SUP_PREFIX, else ~/.local/bin)
  --uninstall    remove what this installed; leaves ~/.sup alone

sup is a single file with no dependencies — if you'd rather not run a script,
\`install -m 755 sup ~/.local/bin/\` is the whole of it.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix)    PREFIX="${2:?--prefix needs a directory}"; shift 2 ;;
        --prefix=*)  PREFIX="${1#*=}"; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           usage >&2; die "unknown argument: $1" ;;
    esac
done

PREFIX="${PREFIX/#\~/$HOME}"

# ------------------------------------------------------------------ uninstall

if [ "$UNINSTALL" = 1 ]; then
    if [ -e "$PREFIX/sup" ]; then
        rm -f "$PREFIX/sup"
        ok "removed $PREFIX/sup"
    else
        say "nothing installed in $PREFIX"
    fi
    say ""
    say "${DIM}Logs and generated hook config are left in ~/.sup —"
    say "rm -rf ~/.sup to drop those too.${RESET}"
    exit 0
fi

# ----------------------------------------------------------------- what we need

[ -f "$SRC/sup" ] || die "no 'sup' next to this script (looked in $SRC)"

command -v python3 >/dev/null 2>&1 || die "python3 not found on PATH"
python3 - <<'PY' || die "sup needs Python 3.11+ (found $(python3 -V 2>&1))"
import sys
sys.exit(0 if sys.version_info >= (3, 11) else 1)
PY

VERSION="$(python3 "$SRC/sup" --version 2>/dev/null | awk '{print $NF}')"
[ -n "$VERSION" ] || die "$SRC/sup doesn't run — fix that before installing it"

# ---------------------------------------------------------------- what's nice

if command -v tmux >/dev/null 2>&1; then
    tmux_v="$(tmux -V | awk '{print $2}')"
    case "$tmux_v" in
        1.*|2.*|3.0*|3.1*)
            warn "tmux $tmux_v is older than 3.2 — \`sup start\` may misbehave" ;;
    esac
else
    warn "tmux not found: \`sup history\` will work, everything else won't"
fi

command -v claude >/dev/null 2>&1 || command -v pi >/dev/null 2>&1 \
    || warn "neither \`claude\` nor \`pi\` on PATH — nothing to supervise yet"

for opt in rg fzf; do
    command -v "$opt" >/dev/null 2>&1 \
        || say "${DIM}optional: $opt not found ($([ "$opt" = rg ] \
             && echo 'history grep falls back to reading files itself' \
             || echo 'history pick needs it'))${RESET}"
done

# ------------------------------------- the one thing that actually goes wrong

# The generated hook config embeds the absolute path of the file that wrote it.
# A copy left at another path keeps being the one a running agent reports to.
# Walked by hand rather than asked of the shell: `command -v` stops at the
# first hit and bash has no -a for it, so the copy that matters — the one
# further down PATH — is exactly the one it wouldn't report.
others=""
IFS=: read -r -a path_dirs <<<"$PATH"
for dir in "${path_dirs[@]}"; do
    [ -n "$dir" ] || dir="."
    found="$dir/sup"
    [ -x "$found" ] || continue
    [ "$found" = "$PREFIX/sup" ] && continue
    case " $others " in *" $found "*) continue ;; esac
    others="$others $found"
done

running=0
if command -v tmux >/dev/null 2>&1; then
    running="$(tmux list-sessions -F '#S' 2>/dev/null \
                 | grep -c "^$TMUX_PREFIX/" || true)"
fi

# -------------------------------------------------------------------- install

mkdir -p "$PREFIX"
install -m 755 "$SRC/sup" "$PREFIX/sup"
ok "installed sup $VERSION -> $PREFIX/sup"

# --------------------------------------------------------------- what's left

if [ -n "$others" ]; then
    say ""
    warn "another sup is on your PATH:$others"
    warn "running agents report to whichever path started them — remove the"
    warn "stale copy, or restart those agents after you do."
fi

if [ "$running" != 0 ] && [ "$running" != "" ]; then
    say ""
    warn "$running sup tmux session(s) are live. Their hook config still points"
    warn "at the copy that launched them; they keep logging either way, and"
    warn "the next \`sup start\` regenerates it."
fi

case ":$PATH:" in
    *":$PREFIX:"*) ;;
    *)
        say ""
        warn "$PREFIX is not on your PATH. Add it:"
        if [ -n "${FISH_VERSION:-}" ] || [ "$(basename "${SHELL:-}")" = fish ]; then
            say "    fish_add_path $PREFIX"
        else
            say "    echo 'export PATH=\"$PREFIX:\$PATH\"' >> ~/.profile"
            say "    ${DIM}# fish: fish_add_path $PREFIX${RESET}"
        fi
        ;;
esac

say ""
say "${BOLD}sup $VERSION${RESET} installed. Try:"
say "    sup start develop \"review bug 1\"   ${DIM}# launch an agent${RESET}"
say "    sup ps                             ${DIM}# what is everyone doing${RESET}"
say "    sup history ls                     ${DIM}# every session, sup's or not${RESET}"
