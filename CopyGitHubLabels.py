#!/usr/bin/env python3
"""
CopyGitHubLabels.py

Copy all issue labels from one GitHub repo to another using the gh CLI.

USAGE (examples)
  # Interactive prompts for missing values (defaults left empty)
  python3 CopyGitHubLabels.py

  # Provide parameters on the command line (overrides defaults)
  python3 CopyGitHubLabels.py --src-owner myorg --src-repo src --dst-owner myorg --dst-repo dst

  # Dry run (no changes)
  python3 CopyGitHubLabels.py --dry-run

  # Verbose debugging output
  python3 CopyGitHubLabels.py --verbose

DESCRIPTION
  - Copies label name, color and description from source repo to destination repo.
  - Tries PATCH first (update); if PATCH returns 404, falls back to POST (create).
  - If a parameter is not provided and no default is set, the script prompts interactively.
  - Requires: gh (GitHub CLI) installed and authenticated (gh auth login).
  - Cross-platform: works on Unix and Windows with Python 3.7+.
"""

from __future__ import annotations
import argparse
import json
import re
import subprocess
import sys
from typing import List, Tuple
from urllib.parse import quote as urlquote

# -------------------------
# Centralized configuration (edit these defaults)
# If you leave any of these as an empty string "", the script will prompt for that value
# if it is not supplied on the command line. If you set a non-empty value here, it will
# be used as the default and can still be overridden on the command line.
# -------------------------
DEFAULT_SRC_OWNER = ""          # e.g. "zoomicon"
DEFAULT_SRC_REPO  = ""          # e.g. "READCOM_App"
DEFAULT_DST_OWNER = ""          # e.g. "zoomicon"
DEFAULT_DST_REPO  = ""          # e.g. "READCOM.Core.Delphi"
# -------------------------

HEX6_RE = re.compile(r'^[0-9a-fA-F]{6}$')


def run_gh(args: List[str]) -> Tuple[int, str]:
    """Run gh with args (no shell), return (exitcode, combined stdout+stderr)."""
    try:
        proc = subprocess.run(["gh"] + args, capture_output=True, text=True, encoding="utf-8")
    except FileNotFoundError:
        return 127, "gh: not found"
    out = (proc.stdout or "") + (proc.stderr or "")
    return proc.returncode, out.strip()


def check_gh_authenticated() -> None:
    rc, out = run_gh(["auth", "status"])
    if rc != 0:
        raise SystemExit(f"gh is not authenticated (exit {rc}). Output:\n{out}")


def ensure_repo_accessible(owner: str, repo: str) -> None:
    rc, out = run_gh(["repo", "view", f"{owner}/{repo}"])
    if rc != 0:
        raise SystemExit(f"Cannot access repo {owner}/{repo} (exit {rc}). Output:\n{out}")


def fetch_labels(owner: str, repo: str) -> List[dict]:
    rc, out = run_gh(["api", "--paginate", f"/repos/{owner}/{repo}/labels", "-H", "Accept: application/vnd.github+json"])
    if rc != 0:
        raise SystemExit(f"Failed to fetch labels (exit {rc}). Output:\n{out}")

    try:
        labels = json.loads(out)
        if isinstance(labels, dict):
            return [labels]
        return labels
    except json.JSONDecodeError:
        lines = [line for line in out.splitlines() if line.strip()]
        parsed = []
        for i, line in enumerate(lines, start=1):
            try:
                parsed.append(json.loads(line))
            except json.JSONDecodeError:
                try:
                    joined = "[" + ",".join(lines) + "]"
                    parsed = json.loads(joined)
                    break
                except Exception:
                    raise SystemExit(f"Failed to parse labels JSON (line {i}). Raw output:\n{out}")
        return parsed


def normalize_color(color: str) -> str:
    if color is None:
        raise ValueError("color is None")
    c = color.strip()
    if c.startswith("#"):
        c = c[1:]
    if not HEX6_RE.match(c):
        raise ValueError(f"Invalid label color '{color}'. Expect 6 hex digits (e.g. 'f29513').")
    return c.lower()


def urlencode_name(name: str) -> str:
    return urlquote(name, safe='')


def patch_label(dst_owner: str, dst_repo: str, name_enc: str, name: str, color: str, description: str) -> Tuple[int, str]:
    args = [
        "api",
        "-H", "Accept: application/vnd.github+json",
        "-X", "PATCH",
        f"/repos/{dst_owner}/{dst_repo}/labels/{name_enc}",
        "-f", f"name={name}",
        "-f", f"color={color}",
        "-f", f"description={description}",
    ]
    return run_gh(args)


def post_label(dst_owner: str, dst_repo: str, name: str, color: str, description: str) -> Tuple[int, str]:
    args = [
        "api",
        "-H", "Accept: application/vnd.github+json",
        "-X", "POST",
        f"/repos/{dst_owner}/{dst_repo}/labels",
        "-f", f"name={name}",
        "-f", f"color={color}",
        "-f", f"description={description}",
    ]
    return run_gh(args)


def prompt_non_empty(prompt_text: str) -> str:
    """Prompt until a non-empty value is provided (Ctrl-C to abort)."""
    while True:
        try:
            val = input(prompt_text).strip()
        except EOFError:
            # In non-interactive environments, EOF may occur; treat as empty
            val = ""
        if val:
            return val
        print("Value cannot be empty. Please try again.")


def main(argv: List[str]) -> int:
    p = argparse.ArgumentParser(
        description="Copy GitHub labels from one repo to another using gh CLI.",
        epilog="Example: python3 CopyGitHubLabels.py --src-owner myorg --src-repo src --dst-owner myorg --dst-repo dst --dry-run"
    )
    # Use the top defaults as argparse defaults (may be empty strings)
    p.add_argument("--src-owner", default=DEFAULT_SRC_OWNER, help="Source repository owner (or set DEFAULT_SRC_OWNER in the script)")
    p.add_argument("--src-repo",  default=DEFAULT_SRC_REPO,  help="Source repository name (or set DEFAULT_SRC_REPO in the script)")
    p.add_argument("--dst-owner", default=DEFAULT_DST_OWNER, help="Destination repository owner (or set DEFAULT_DST_OWNER in the script)")
    p.add_argument("--dst-repo",  default=DEFAULT_DST_REPO,  help="Destination repository name (or set DEFAULT_DST_REPO in the script)")
    p.add_argument("--dry-run", action="store_true", help="Show actions without making changes")
    p.add_argument("--verbose", action="store_true", help="Print gh output for debugging")
    args = p.parse_args(argv)

    # If any required value is still empty, prompt interactively
    if not args.src_owner:
        args.src_owner = prompt_non_empty("Enter SrcOwner (owner of source repo): ")
    if not args.src_repo:
        args.src_repo = prompt_non_empty("Enter SrcRepo (name of source repo): ")
    if not args.dst_owner:
        args.dst_owner = prompt_non_empty("Enter DstOwner (owner of destination repo): ")
    if not args.dst_repo:
        args.dst_repo = prompt_non_empty("Enter DstRepo (name of destination repo): ")

    # Preconditions: ensure gh exists
    rc, out = run_gh(["--version"])
    if rc == 127:
        print("gh (GitHub CLI) not found. Install from https://cli.github.com/", file=sys.stderr)
        return 1

    try:
        check_gh_authenticated()
    except SystemExit as e:
        print(e, file=sys.stderr)
        return 1

    try:
        ensure_repo_accessible(args.src_owner, args.src_repo)
    except SystemExit as e:
        print(e, file=sys.stderr)
        return 1

    try:
        ensure_repo_accessible(args.dst_owner, args.dst_repo)
    except SystemExit as e:
        print(e, file=sys.stderr)
        return 1

    try:
        labels = fetch_labels(args.src_owner, args.src_repo)
    except SystemExit as e:
        print(e, file=sys.stderr)
        return 1

    if not labels:
        print("No labels to process.")
        return 0

    created = 0
    updated = 0
    failed = 0

    for label in labels:
        name = label.get("name")
        color_raw = label.get("color", "")
        description = label.get("description") or ""
        if name is None:
            print("Skipping label with no name (malformed JSON).", file=sys.stderr)
            failed += 1
            continue

        try:
            color = normalize_color(color_raw)
        except ValueError as e:
            print(f"Skipping label '{name}': {e}", file=sys.stderr)
            failed += 1
            continue

        name_enc = urlencode_name(name)
        print(f"Processing label: {name}")

        if args.dry_run:
            print(f"  [DryRun] PATCH /repos/{args.dst_owner}/{args.dst_repo}/labels/{name_enc} payload: name='{name}', color='{color}', description='{description}'")
            print(f"  [DryRun] If PATCH 404, POST /repos/{args.dst_owner}/{args.dst_repo}/labels with same payload")
            continue

        patch_rc, patch_out = patch_label(args.dst_owner, args.dst_repo, name_enc, name, color, description)
        if args.verbose:
            print(f"  PATCH exit: {patch_rc}")
            print(f"  PATCH output:\n{patch_out}")

        if patch_rc == 0:
            print(f"  Updated: {name}")
            updated += 1
            continue

        # Detect 404 / Not Found and fallback to create
        if "Not Found" in patch_out or "HTTP 404" in patch_out or patch_rc == 404:
            print("  Label not found in destination; attempting to create...")
            post_rc, post_out = post_label(args.dst_owner, args.dst_repo, name, color, description)
            if args.verbose:
                print(f"  POST exit: {post_rc}")
                print(f"  POST output:\n{post_out}")
            if post_rc == 0:
                print(f"  Created: {name}")
                created += 1
            else:
                print(f"  Failed to create label '{name}' (exit {post_rc}). Output:\n{post_out}", file=sys.stderr)
                failed += 1
        else:
            print(f"  PATCH failed for '{name}' (exit {patch_rc}). Output:\n{patch_out}", file=sys.stderr)
            failed += 1

    print(f"Done. Updated: {updated}, Created: {created}, Failed: {failed}")
    return 0 if failed == 0 else 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
