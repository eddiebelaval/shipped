#!/usr/bin/env bash
# paper-gate.sh - enforce paper layout on edition pages; never publish old layout.
#
# Why (2026-10-19 original): two publishers write daily-pages. The cloud routine pushes
# its page in the OLD layout (~21:17 ET), then the local Edition Desk re-publishes it as
# the paper front minutes later. This gate ensures only paper-layout pages go live.
#
# IMPORTANT: The cloud routines are EXTERNAL (they run on claude.ai, not in this repo)
# and cannot be guarded from within the repo. This gate is the enforcement point.
#
# Behavior (2026-12-10 rewrite):
#   1. Edition pages WITH the paper marker: deploy normally
#   2. Edition pages WITHOUT the paper marker:
#      a. If a paper version exists in history (overwritten): SUBSTITUTE it, loud warning
#      b. If no paper version ever existed: WITHHOLD (delete from artifact), warning
#   3. Old-layout edition pages NEVER go live
#   4. Fail only when: a page is stale (withheld/substituted >6h) or nothing deploys
#   5. Fresh not-yet-paper pages (normal nightly window) are warnings, not failures
#
# Outputs to $GITHUB_OUTPUT and $GITHUB_STEP_SUMMARY:
#   hold=true|false         whether any page was not paper
#   substituted=N           count of pages substituted from history
#   withheld=N              count of pages withheld (never paper)
#   stale=N                 count of pages stale (>6h)
#
# Usage: paper-gate.sh [site-root]   (default: current directory)
set -euo pipefail

root="${1:-.}"
marker='<meta name="shipped-layout" content="paper">'
substituted=0
withheld=0
stale_count=0
stale_threshold=$((6 * 60 * 60))  # 6 hours in seconds
now=$(date +%s)
problems=()
warnings=()
report=""

add_report() {
  report="${report}$1"$'\n'
}

echo "::group::Paper gate: checking edition pages"
add_report "Paper gate report - $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
add_report "============================================"
add_report ""

for section in anthropic-daily anthropic-weekly anthropic-monthly; do
  [ -d "$root/$section" ] || continue
  for f in "$root/$section"/*.html; do
    [ -e "$f" ] || continue
    page="${f#"$root"/}"
    
    if grep -qF "$marker" "$f"; then
      continue  # Already paper, deploy normally
    fi
    
    echo "::warning file=$page::not paper yet: $page"
    
    # Find the most recent paper version in git history
    paper_sha=""
    paper_commit_time=0
    while IFS= read -r sha; do
      content=$(git show "$sha:$page" 2>/dev/null) || continue
      if [ "$(printf '%s' "$content" | grep -cF "$marker")" -gt 0 ]; then
        paper_sha="$sha"
        paper_commit_time=$(git show -s --format=%ct "$sha" 2>/dev/null || echo 0)
        break
      fi
    done < <(git log --format='%H' -- "$page" 2>/dev/null || true)
    
    # Get current commit time for staleness check
    current_sha=$(git log -1 --format='%H' -- "$page" 2>/dev/null || echo "")
    current_commit_time=$(git show -s --format=%ct "$current_sha" 2>/dev/null || echo "$now")
    age=$((now - current_commit_time))
    is_stale=false
    if [ "$age" -gt "$stale_threshold" ]; then
      is_stale=true
      stale_count=$((stale_count + 1))
    fi
    
    if [ -n "$paper_sha" ]; then
      # Paper version exists - this is an overwrite. SUBSTITUTE.
      echo "  SUBSTITUTING from paper version $paper_sha"
      content=$(git show "$paper_sha:$page" 2>/dev/null)
      printf '%s' "$content" > "$f"
      
      # Also restore associated images if they exist
      img_path="$section/img/${page##*/}"
      img_path="${img_path%.html}"
      if git ls-tree -d "$paper_sha" "$img_path" &>/dev/null 2>&1; then
        rm -rf "$root/$img_path"
        mkdir -p "$root/$img_path"
        git archive "$paper_sha" "$img_path" 2>/dev/null | tar -xf - -C "$root" 2>/dev/null || true
      fi
      
      substituted=$((substituted + 1))
      msg="SUBSTITUTED: $page restored from ${paper_sha:0:7} (routine overwrote paper version)"
      if [ "$is_stale" = true ]; then
        problems+=("$msg - STALE (>${stale_threshold}s since overwrite)")
        add_report "[STALE] $msg"
        echo "::error file=$page::$msg - page has been in wrong state for >6 hours"
      else
        warnings+=("$msg")
        add_report "[SUBST] $msg"
        echo "::warning file=$page::$msg"
      fi
    else
      # No paper version ever existed - WITHHOLD (do not publish old layout)
      echo "  WITHHOLDING - no paper version exists, not publishing old layout"
      rm -f "$f"
      
      # Also remove any associated images
      img_path="$section/img/${page##*/}"
      img_path="${img_path%.html}"
      rm -rf "$root/$img_path" 2>/dev/null || true
      
      withheld=$((withheld + 1))
      msg="WITHHELD: $page has no paper version; not publishing old layout"
      if [ "$is_stale" = true ]; then
        problems+=("$msg - STALE (not converted after >6 hours)")
        add_report "[STALE] $msg"
        echo "::error file=$page::$msg - Edition Desk has not converted this page after >6 hours"
      else
        warnings+=("$msg")
        add_report "[WITHHOLD] $msg"
        echo "::warning file=$page::$msg (normal if Edition Desk hasn't run yet)"
      fi
    fi
  done
done

echo "::endgroup::"

# Summary
hold=false
if [ $substituted -gt 0 ] || [ $withheld -gt 0 ]; then
  hold=true
fi

add_report ""
add_report "Summary:"
add_report "  Substituted (paper restored): $substituted"
add_report "  Withheld (no paper, not published): $withheld"
add_report "  Stale (>6h in wrong state): $stale_count"
add_report ""

if [ ${#problems[@]} -gt 0 ]; then
  add_report "PROBLEMS (causing failure):"
  for p in "${problems[@]}"; do
    add_report "  - $p"
  done
  add_report ""
fi

if [ ${#warnings[@]} -gt 0 ]; then
  add_report "Warnings (normal nightly window, not causing failure):"
  for w in "${warnings[@]}"; do
    add_report "  - $w"
  done
  add_report ""
fi

# Write report for night desk visibility
echo "$report"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Paper Gate Report"
    echo ""
    echo "| Metric | Count |"
    echo "|--------|-------|"
    echo "| Substituted (paper restored) | $substituted |"
    echo "| Withheld (no paper, not published) | $withheld |"
    echo "| Stale (>6h, causing failure) | $stale_count |"
    echo ""
    if [ ${#problems[@]} -gt 0 ]; then
      echo "### Problems (causing failure)"
      for p in "${problems[@]}"; do
        echo "- \`$p\`"
      done
      echo ""
    fi
    if [ ${#warnings[@]} -gt 0 ]; then
      echo "### Warnings (normal nightly window)"
      for w in "${warnings[@]}"; do
        echo "- \`$w\`"
      done
      echo ""
    fi
    if [ $hold = false ]; then
      echo "All edition pages have the paper layout."
    fi
  } >> "$GITHUB_STEP_SUMMARY"
fi

# Output for workflow
echo ""
echo "hold=$hold"
echo "substituted=$substituted"
echo "withheld=$withheld"
echo "stale=$stale_count"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "hold=$hold"
    echo "substituted=$substituted"
    echo "withheld=$withheld"
    echo "stale=$stale_count"
  } >> "$GITHUB_OUTPUT"
fi

# Exit status:
# - Success (0): all paper, OR some withheld/substituted but none stale
# - Failure (1): any stale page
if [ "$stale_count" -gt 0 ]; then
  echo ""
  echo "::error::$stale_count page(s) have been in the wrong state for >6 hours. Investigate Edition Desk."
  exit 1
fi

exit 0
