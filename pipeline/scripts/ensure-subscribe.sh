#!/bin/bash
#
# Shipped. — daily-pages branch sweep.
#
# Five jobs, one worktree, one commit, one push (two pushes to the same branch
# from two launchd jobs would race):
#   1. restore paper versions overwritten by cloud routines (restore-paper.py)
#   2. every published page carries the subscribe block
#   3. index.html is regenerated from the branch, so every page is reachable
#   4. every daily/weekly/monthly page names a share image (backfill-og.py);
#      the routines declared summary_large_image with no image (2026-09-29)
#   5. every live-text "Shipped." wordmark is the locked wordmark (inline SVG,
#      backfill-wordmark.py); the routines improvised ~35 markups (2026-09-30)
#
# Three separate cloud routines publish to the daily-pages branch (nightly,
# weekly Sun 7AM, monthly 1st), each rendering HTML from its own prompt. These
# routines are EXTERNAL (they run on claude.ai, not in this repo) and cannot be
# guarded from within the repo. Relying on all three to paste the subscribe block
# correctly, forever, is the same bet the repo already lost once: see
# pipeline/DAILY-ROUTINE-PROMPT.md, "the generator is the prompt" — instructions
# that live only in repo files do not reach the routines, and instructions that
# live only in prompts drift apart.
#
# So the block is enforced at the branch instead of at each generator. Every
# published page gets checked; anything missing the form gets it. Deterministic,
# covers all three routines and any future one, and self-heals if a prompt drifts.
#
# The nightly prompt also pastes the block directly (belt), which means the
# common case is this sweep finding nothing to do. This is the braces.
#
# Runs daily at 23:00 via com.id8labs.shipped-ensure-subscribe, after the 21:00
# nightly publish and before the 23:15 manifest refresh.
#
# Usage:
#   ensure-subscribe.sh            patch and push anything missing the block
#   ensure-subscribe.sh --dry-run  report only

set -euo pipefail

SHIPPED="${SHIPPED_ROOT:-/Users/eddiebelaval/Development/id8/shipped}"
LOG_DIR="$HOME/Library/Logs/shipped"
LOG="$LOG_DIR/ensure-subscribe.log"
WT="$(mktemp -d "${TMPDIR:-/tmp}/shipped-dp.XXXXXX")"

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

mkdir -p "$LOG_DIR"

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG"; }

# Always drop the worktree, including on failure — a stale one blocks the next run.
cleanup() {
  cd "$SHIPPED" 2>/dev/null || true
  git worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"
  git worktree prune >/dev/null 2>&1 || true
}
trap cleanup EXIT

die() { log "ABORT: $1"; echo "ensure-subscribe: $1" >&2; exit 1; }

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v python3 >/dev/null 2>&1 || die "python3 not found on PATH"
git -C "$SHIPPED" rev-parse --git-dir >/dev/null 2>&1 || die "shipped repo not found at $SHIPPED"

cd "$SHIPPED"

git fetch --quiet origin daily-pages 2>>"$LOG" || die "could not fetch origin/daily-pages"

# Detached worktree: we never need a local branch, and detaching avoids
# colliding with a branch another session may already have checked out.
rm -rf "$WT"
git worktree add -q --detach "$WT" origin/daily-pages 2>>"$LOG" || die "worktree add failed"

if [ "$DRY_RUN" -eq 1 ]; then
  python3 "$SHIPPED/pipeline/scripts/restore-paper.py" "$WT" --dry-run | tee -a "$LOG"
  python3 "$SHIPPED/pipeline/scripts/backfill-subscribe.py" "$WT" --dry-run | tee -a "$LOG"
  python3 "$SHIPPED/pipeline/scripts/build-archive-index.py" "$WT" --dry-run | tee -a "$LOG"
  python3 "$SHIPPED/pipeline/scripts/backfill-og.py" "$WT" --dry-run | tee -a "$LOG"
  python3 "$SHIPPED/pipeline/scripts/backfill-wordmark.py" "$WT" --dry-run | tee -a "$LOG"
  exit 0
fi

# Restore paper versions first: if a cloud routine overwrote the Edition Desk's
# paper version with an old-layout page, restore the paper version before any
# other processing. This prevents the nine-day outage of 2026-12-01 to 12-10.
RESTORE="$(python3 "$SHIPPED/pipeline/scripts/restore-paper.py" "$WT")" || die "restore-paper failed: $RESTORE"
log "$RESTORE"

OUT="$(python3 "$SHIPPED/pipeline/scripts/backfill-subscribe.py" "$WT")" || die "backfill failed: $OUT"
log "$OUT"

# Rebuild index.html from the branch. Same doctrine as the block above: the
# index is DERIVED, never hand-edited, so it cannot fall behind what is
# published. It had: nine dailies, all from May, untouched since 2026-05-14
# while ~95 pages accumulated behind it with no path in. Its colophon is
# stamped with the newest edition rather than the build time, so a night that
# published nothing produces no diff and no commit.
IDX="$(python3 "$SHIPPED/pipeline/scripts/build-archive-index.py" "$WT")" || die "index build failed: $IDX"
log "$IDX"

# Share images run AFTER the index rebuild so the fresh index.html gets one too.
OG="$(python3 "$SHIPPED/pipeline/scripts/backfill-og.py" "$WT")" || die "og backfill failed: $OG"
log "$OG"

# The wordmark runs last, after the index rebuild, so the fresh index gets it too.
WM="$(python3 "$SHIPPED/pipeline/scripts/backfill-wordmark.py" "$WT")" || die "wordmark backfill failed: $WM"
log "$WM"

cd "$WT"
if git diff --quiet && [ -z "$(git status --porcelain)" ]; then
  log "no change (every page carries the block and the index is current)"
  exit 0
fi

COUNT="$(git status --porcelain | wc -l | tr -d ' ')"
git add -A
git -c user.name="Shipped. bot" -c user.email="eb@id8labs.tech" \
  commit -q -m "chore(pages): branch sweep, $COUNT file(s) updated" \
  -m "ensure-subscribe.sh: paper versions restored if overwritten by routines, subscribe block enforced on every published page, index.html regenerated from the branch so every page stays reachable, every edition names its share image, and every page draws the locked wordmark." \
  2>>"$LOG" || die "commit failed"

# HEAD is detached at the fetched tip, so this pushes exactly what we patched.
if git push --quiet origin HEAD:daily-pages 2>>"$LOG"; then
  log "pushed: $COUNT page(s) repaired"
else
  die "push failed (branch moved? next run retries)"
fi
