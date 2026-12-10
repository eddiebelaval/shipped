#!/usr/bin/env python3
"""Shipped. — restore paper versions overwritten by cloud routines.

WHY THIS EXISTS:
The cloud routines (nightly, weekly, monthly) are EXTERNAL - they run on claude.ai
and push directly to daily-pages. They cannot be guarded from within this repo.

Sometimes a routine re-publishes AFTER the Edition Desk, overwriting the paper
version with the old layout. This script detects those overwrites and restores
the paper version:
1. For each edition page without the paper marker
2. Find the most recent commit where it HAD the paper marker
3. Restore that version (and its images)

This runs in the 23:00 branch sweep (ensure-subscribe.sh) as a backup to
paper-gate.sh, which handles restoration at deploy time. Both protections exist
because:
- paper-gate.sh runs in GitHub Actions, which may be unavailable (billing, etc.)
- This script modifies the branch itself, so the restoration persists

Usage:
  python3 restore-paper.py ROOT           restore overwritten paper versions in ROOT
  python3 restore-paper.py ROOT --dry-run report only, don't modify files
"""
import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

MARKER = '<meta name="shipped-layout" content="paper">'
SECTIONS = ("anthropic-daily", "anthropic-weekly", "anthropic-monthly")


def git(*args, cwd=None, check=False):
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    if check and r.returncode:
        raise RuntimeError(f"git {' '.join(args)}: {r.stderr.strip()}")
    return r


def find_paper_sha(root, page):
    """Find the most recent commit where this page had the paper marker."""
    r = git("log", "--format=%H", "--", page, cwd=root)
    if r.returncode:
        return None
    for sha in r.stdout.strip().split("\n"):
        if not sha:
            continue
        content = git("show", f"{sha}:{page}", cwd=root)
        if content.returncode == 0 and MARKER in content.stdout:
            return sha
    return None


def restore_page(root, page, sha, dry_run=False):
    """Restore a page (and its images) from the given commit."""
    root = Path(root)
    if dry_run:
        print(f"  [dry-run] would restore {page} from {sha[:7]}")
        return True

    # Restore the HTML file
    content = git("show", f"{sha}:{page}", cwd=root)
    if content.returncode:
        print(f"  ERROR: could not read {page} from {sha[:7]}")
        return False
    (root / page).write_text(content.stdout)
    print(f"  restored {page} from {sha[:7]}")

    # Restore associated images if they exist
    section, filename = page.split("/", 1)
    stem = filename.replace(".html", "")
    img_path = f"{section}/img/{stem}"
    r = git("ls-tree", "-d", sha, img_path, cwd=root)
    if r.returncode == 0 and r.stdout.strip():
        # Remove existing images and restore from the paper commit
        img_dir = root / img_path
        if img_dir.exists():
            import shutil
            shutil.rmtree(img_dir)
        img_dir.mkdir(parents=True, exist_ok=True)
        # Extract images from that commit
        r = subprocess.run(
            f"git archive {sha} {img_path} | tar -xf - -C .",
            shell=True, cwd=root, capture_output=True
        )
        if r.returncode == 0:
            print(f"  restored {img_path}/ images from {sha[:7]}")

    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("root", help="checkout root holding anthropic-*/ dirs")
    ap.add_argument("--dry-run", action="store_true", help="report only")
    args = ap.parse_args()

    root = Path(args.root)
    if not root.is_dir():
        sys.exit(f"not a directory: {root}")

    restored = 0
    skipped = 0
    already_paper = 0

    for section in SECTIONS:
        section_dir = root / section
        if not section_dir.is_dir():
            continue
        for f in sorted(section_dir.glob("*.html")):
            page = f"{section}/{f.name}"
            content = f.read_text()
            if MARKER in content:
                already_paper += 1
                continue

            # This page is not paper; find its last paper version
            sha = find_paper_sha(root, page)
            if sha:
                # LOUD WARNING: we're about to restore an overwritten paper version
                print(f"  WARNING: {page} was overwritten by routine, restoring paper from {sha[:7]}")
                if restore_page(root, page, sha, args.dry_run):
                    restored += 1
                else:
                    skipped += 1
            else:
                # Page was never paper; leave it as-is (but log it)
                skipped += 1
                print(f"  {page}: never had a paper version; skipped (not an overwrite)")

    action = "would restore" if args.dry_run else "restored"
    summary = f"restore-paper: {restored} {action}, {skipped} skipped, {already_paper} already paper"
    print(summary)
    if restored > 0:
        print(f"  *** {restored} PAGE(S) WERE OVERWRITTEN BY ROUTINES AND RESTORED ***")
    return 0


if __name__ == "__main__":
    sys.exit(main())
