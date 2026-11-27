#!/usr/bin/env bash
# Cut a release. Reads the version out of `sup` — it is not written here, and
# this script never edits it. Bumping VERSION and writing the changelog section
# is the human part; this is the part that must not be done from memory at the
# end of it.
#
#   ./release.sh              # release the version sup already claims
#   ./release.sh 0.3.0        # and check sup agrees before doing anything
#   ./release.sh --dry-run    # say what it would do, touch nothing
set -euo pipefail

DRY=0; DRAFT=0; NO_GITHUB=0; ASSUME_YES=0
VERSION=""

BOLD=$'\033[1m'; DIM=$'\033[2m'; RESET=$'\033[0m'
GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'
[ -t 1 ] || { BOLD=""; DIM=""; RESET=""; GREEN=""; YELLOW=""; RED=""; }

say()  { printf '%s\n' "$*"; }
ok()   { printf '%s+%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%s!%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die()  { printf '%sx%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }
step() { printf '%s›%s %s\n' "$DIM" "$RESET" "$*"; }

usage() {
    cat <<EOF
usage: ./release.sh [VERSION] [--dry-run] [--draft] [--no-github] [--yes]

  VERSION       the version to release (default: whatever \`sup --version\`
                says). Given explicitly, it must match — that's the point.
  --dry-run     run every check, make no tag, push nothing, publish nothing
  --draft       create the GitHub release as a draft
  --no-github   tag and push the tag only; no GitHub release
  --yes         don't ask before the parts that leave this machine

Bumping VERSION in \`sup\` and adding the CHANGELOG.md section are yours to do
first; this checks that you did, then tags, pushes and publishes.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)    DRY=1; shift ;;
        --draft)      DRAFT=1; shift ;;
        --no-github)  NO_GITHUB=1; shift ;;
        --yes|-y)     ASSUME_YES=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        -*)           usage >&2; die "unknown argument: $1" ;;
        *)            [ -z "$VERSION" ] || die "more than one version given"
                      VERSION="${1#v}"; shift ;;
    esac
done

cd "$(dirname "${BASH_SOURCE[0]}")"

# ----------------------------------------------------------- the three numbers

# 1. what the tool says it is
[ -f sup ] || die "no 'sup' here"
SUP_VERSION="$(python3 ./sup --version 2>/dev/null | awk '{print $NF}')" \
    || die "./sup --version failed"
[ -n "$SUP_VERSION" ] || die "./sup --version printed nothing"

[ -n "$VERSION" ] || VERSION="$SUP_VERSION"
case "$VERSION" in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *) die "'$VERSION' isn't MAJOR.MINOR.PATCH" ;;
esac
[ "$VERSION" = "$SUP_VERSION" ] \
    || die "you asked for $VERSION but sup says $SUP_VERSION — bump VERSION in sup"
TAG="v$VERSION"
ok "sup says $VERSION"

# 2. what the changelog says about it
[ -f CHANGELOG.md ] || die "no CHANGELOG.md"
NOTES="$(awk -v v="$VERSION" '
    $1 == "##" && $2 == v { f = 1; next }
    $1 == "##" { f = 0 }
    f' CHANGELOG.md)"
# strip the blank lines the section starts and ends with
NOTES="$(printf '%s\n' "$NOTES" | sed -e '/./,$!d' -e ':a' -e '/^\n*$/{$d;N;ba' -e '}')"
[ -n "$NOTES" ] || die "CHANGELOG.md has no '## $VERSION' section with anything under it"
ok "changelog section found ($(printf '%s\n' "$NOTES" | wc -l | tr -d ' ') lines)"

DATED="$(awk -v v="$VERSION" '$1 == "##" && $2 == v { print $NF; exit }' CHANGELOG.md)"
TODAY="$(date +%F)"
[ "$DATED" = "$TODAY" ] || warn "changelog dates $VERSION $DATED, today is $TODAY"

# 3. what git thinks
git rev-parse --git-dir >/dev/null 2>&1 || die "not a git repo"
[ -z "$(git status --porcelain)" ] \
    || die "working tree isn't clean — commit or stash first ($(git status --porcelain | wc -l | tr -d ' ') paths)"

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
[ "$BRANCH" = main ] || warn "releasing from '$BRANCH', not main"

git rev-parse -q --verify "refs/tags/$TAG" >/dev/null \
    && die "tag $TAG already exists here — bump the version, or 'git tag -d $TAG'"
if git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null 2>&1; then
    die "tag $TAG already exists on origin — that release is already cut"
fi

UPSTREAM="$(git rev-parse -q --abbrev-ref --symbolic-full-name '@{upstream}' || true)"
if [ -n "$UPSTREAM" ]; then
    AHEAD="$(git rev-list --count "$UPSTREAM..HEAD")"
    [ "$AHEAD" = 0 ] \
        || die "$AHEAD commit(s) not pushed — a tag on them would point at nothing on GitHub"
    ok "HEAD is pushed ($UPSTREAM)"
else
    warn "no upstream for '$BRANCH' — can't tell whether HEAD is pushed"
fi

if [ "$NO_GITHUB" = 0 ]; then
    command -v gh >/dev/null 2>&1 || die "gh not found (or pass --no-github)"
    gh auth status >/dev/null 2>&1 || die "gh isn't logged in (or pass --no-github)"
    ok "gh is authenticated"
fi

[ -f LICENSE ] || warn "no LICENSE file, and this is going somewhere public"

# -------------------------------------------------------------------- confirm

say ""
say "${BOLD}$TAG${RESET}  $(git log -1 --format='%h %s')"
say ""
printf '%s\n' "$NOTES" | sed 's/^/  /'
say ""

plan="tag $TAG, push it to origin"
if [ "$NO_GITHUB" = 0 ]; then
    if [ "$DRAFT" = 1 ]; then
        plan="$plan, publish a draft GitHub release with sup attached"
    else
        plan="$plan, publish a GitHub release with sup attached"
    fi
fi

if [ "$DRY" = 1 ]; then
    say "${DIM}dry run: would $plan${RESET}"
    exit 0
fi

if [ "$ASSUME_YES" = 0 ]; then
    printf 'This will %s. Continue? [y/N] ' "$plan"
    read -r reply
    case "$reply" in [yY]|[yY][eE][sS]) ;; *) die "nothing done" ;; esac
fi

# --------------------------------------------------------------------- do it

step "git tag -a $TAG"
git tag -a "$TAG" -m "sup $VERSION"
ok "tagged $TAG"

step "git push origin $TAG"
git push -q origin "$TAG"
ok "pushed $TAG"

if [ "$NO_GITHUB" = 1 ]; then
    say ""
    say "${BOLD}$TAG${RESET} tagged and pushed. No GitHub release (--no-github)."
    exit 0
fi

notes_file="$(mktemp)"
trap 'rm -f "$notes_file"' EXIT
printf '%s\n' "$NOTES" > "$notes_file"

step "gh release create $TAG"
args=(release create "$TAG" --title "sup $VERSION" --notes-file "$notes_file" --verify-tag)
if [ "$DRAFT" = 1 ]; then
    args+=(--draft)
fi
gh "${args[@]}" ./sup

say ""
ok "released $TAG"
say "    $(gh release view "$TAG" --json url --jq .url 2>/dev/null || echo 'gh release view '"$TAG")"
say ""
say "${DIM}Next version: bump VERSION in sup, add a CHANGELOG.md section,"
say "commit, push, run this again.${RESET}"
