#!/usr/bin/env bash
set -euo pipefail

# CopyGitHubLabels.sh
# Copy labels from one repo to another using gh CLI (Unix / macOS).
#
# Behavior:
#  - Top-of-file DEFAULT_* values can be edited to provide non-interactive defaults.
#  - If a parameter is not supplied on the command line and its DEFAULT_* is empty,
#    the script will prompt interactively for that value (unless stdin is not a TTY).
#  - Tries PATCH first (update); if PATCH returns 404, falls back to POST (create).
#  - Supports --dry-run and --verbose.
#
# Usage:
#   ./CopyGitHubLabels.sh --src-owner OWNER --src-repo SRC --dst-owner OWNER --dst-repo DST [--dry-run] [--verbose]
#   ./CopyGitHubLabels.sh                # will prompt for missing values if defaults are empty
#
# Requirements: gh, jq, python3 (python3 optional if jq is used for urlencode)

# -------------------------
# Centralized defaults (edit these)
# If you leave any of these as an empty string "", the script will prompt for that value
# if it is not supplied on the command line. If you set a non-empty value here, it will
# be used as the default and can still be overridden on the command line.
# -------------------------
DEFAULT_SRC_OWNER=""
DEFAULT_SRC_REPO=""
DEFAULT_DST_OWNER=""
DEFAULT_DST_REPO=""
# -------------------------

DRY_RUN=0
VERBOSE=0
SRC_OWNER=""
SRC_REPO=""
DST_OWNER=""
DST_REPO=""

usage() {
  cat <<EOF
Usage: $0 --src-owner OWNER --src-repo SRC --dst-owner OWNER --dst-repo DST [options]

Required (unless set as DEFAULT_* near top of script):
  --src-owner NAME     Source repository owner
  --src-repo NAME      Source repository name
  --dst-owner NAME     Destination repository owner
  --dst-repo NAME      Destination repository name

Options:
  --dry-run            Show actions without making changes
  --verbose            Print gh output for debugging
  -h, --help           Show this help and exit

Examples:
  $0 --src-owner myorg --src-repo src --dst-owner myorg --dst-repo dst --dry-run
  $0                    # prompts for missing values if defaults are empty
EOF
  exit 2
}

# parse args
while [[ $# -gt 0 ]]; do
  case "$1" in
    --src-owner) SRC_OWNER="$2"; shift 2 ;;
    --src-repo)  SRC_REPO="$2";  shift 2 ;;
    --dst-owner) DST_OWNER="$2"; shift 2 ;;
    --dst-repo)  DST_REPO="$2";  shift 2 ;;
    --dry-run)   DRY_RUN=1; shift ;;
    --verbose)   VERBOSE=1; shift ;;
    -h|--help)   usage ;;
    *) echo "Unknown argument: $1" >&2; usage ;;
  esac
done

# Apply defaults if provided in the script constants
: "${SRC_OWNER:=$DEFAULT_SRC_OWNER}"
: "${SRC_REPO:=$DEFAULT_SRC_REPO}"
: "${DST_OWNER:=$DEFAULT_DST_OWNER}"
: "${DST_REPO:=$DEFAULT_DST_REPO}"

# Interactive prompt helper
prompt_non_empty() {
  local prompt="$1"
  local var
  # If stdin is not a TTY, do not attempt to prompt
  if [[ ! -t 0 ]]; then
    echo "Non-interactive shell and required value missing: $prompt" >&2
    exit 3
  fi
  while true; do
    read -r -p "$prompt" var || { echo ""; echo "Input aborted." >&2; exit 3; }
    var="${var#"${var%%[![:space:]]*}"}"   # ltrim
    var="${var%"${var##*[![:space:]]}"}"   # rtrim
    if [[ -n "$var" ]]; then
      printf '%s' "$var"
      return 0
    fi
    echo "Value cannot be empty. Please try again."
  done
}

# Prompt for missing values if needed
if [[ -z "$SRC_OWNER" ]]; then
  SRC_OWNER=$(prompt_non_empty "Enter SrcOwner (owner of source repo): ")
fi
if [[ -z "$SRC_REPO" ]]; then
  SRC_REPO=$(prompt_non_empty "Enter SrcRepo (name of source repo): ")
fi
if [[ -z "$DST_OWNER" ]]; then
  DST_OWNER=$(prompt_non_empty "Enter DstOwner (owner of destination repo): ")
fi
if [[ -z "$DST_REPO" ]]; then
  DST_REPO=$(prompt_non_empty "Enter DstRepo (name of destination repo): ")
fi

# helpers
command_exists() { command -v "$1" >/dev/null 2>&1; }

# urlencode using python3 preferred, fallback to jq -sRr @uri, else best-effort
urlencode() {
  local s="$1"
  if command_exists python3; then
    python3 - <<PY
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1], safe=''))
PY
"$s"
  elif command_exists jq; then
    printf '%s' "$s" | jq -sRr @uri
  else
    # best-effort: replace space with %20 and some common chars
    printf '%s' "$s" | sed -e 's/ /%20/g' -e 's/"/%22/g' -e "s/'/%27/g"
  fi
}

# invoke gh and capture combined stdout+stderr; sets GH_OUT and GH_RC globals
invoke_gh() {
  local -a args=("$@")
  local out
  if out=$(gh "${args[@]}" 2>&1); then
    GH_OUT="$out"
    GH_RC=0
  else
    GH_OUT="$out"
    GH_RC=$?
  fi
}

# prerequisites
if ! command_exists gh; then
  echo "gh (GitHub CLI) is required. Install from https://cli.github.com/" >&2
  exit 1
fi
if ! command_exists jq; then
  echo "jq is required. Install it (e.g. apt, brew)." >&2
  exit 1
fi

# ensure gh authenticated
invoke_gh auth status
if [[ $GH_RC -ne 0 ]]; then
  echo "gh is not authenticated. Run: gh auth login --web" >&2
  echo "$GH_OUT" >&2
  exit 1
fi

# ensure destination repo accessible
invoke_gh repo view "${DST_OWNER}/${DST_REPO}"
if [[ $GH_RC -ne 0 ]]; then
  echo "Cannot access destination repo ${DST_OWNER}/${DST_REPO}. Check name and permissions." >&2
  echo "$GH_OUT" >&2
  exit 1
fi

echo "Fetching labels from ${SRC_OWNER}/${SRC_REPO} ..."
invoke_gh api -H "Accept: application/vnd.github+json" --paginate "/repos/${SRC_OWNER}/${SRC_REPO}/labels"
if [[ $GH_RC -ne 0 ]]; then
  echo "Failed to fetch labels from source repo. gh output:" >&2
  echo "$GH_OUT" >&2
  exit 1
fi
labels_json="$GH_OUT"

# iterate labels
printf '%s\n' "$labels_json" | jq -c '.[]' | while IFS= read -r label; do
  name=$(printf '%s' "$label" | jq -r '.name')
  color=$(printf '%s' "$label" | jq -r '.color')
  description=$(printf '%s' "$label" | jq -r '.description // ""')

  # normalize color: remove leading # and validate 6 hex digits
  color="${color#\#}"
  if ! printf '%s' "$color" | grep -Eiqq '^[0-9a-f]{6}$'; then
    echo "Skipping label '$name' due to invalid color: '$color'." >&2
    continue
  fi
  color=$(printf '%s' "$color" | tr '[:upper:]' '[:lower:]')

  name_enc=$(urlencode "$name")

  echo "Processing label: $name"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "  [DryRun] Would PATCH /repos/${DST_OWNER}/${DST_REPO}/labels/${name_enc} with name='${name}', color='${color}', description='${description}'"
    echo "  [DryRun] If PATCH 404, would POST /repos/${DST_OWNER}/${DST_REPO}/labels with same payload"
    continue
  fi

  # Try PATCH first (update)
  invoke_gh api -H "Accept: application/vnd.github+json" -X PATCH "/repos/${DST_OWNER}/${DST_REPO}/labels/${name_enc}" -f "name=${name}" -f "color=${color}" -f "description=${description}"
  patch_out="$GH_OUT"
  patch_rc="$GH_RC"

  if [[ "$VERBOSE" -eq 1 ]]; then
    echo "  PATCH exit: $patch_rc"
    printf '  PATCH output:\n%s\n' "$patch_out"
  fi

  if [[ "$patch_rc" -eq 0 ]]; then
    echo "  Updated label: $name"
    continue
  fi

  # If PATCH returned 404, create the label instead
  if printf '%s' "$patch_out" | grep -qiE 'not found|HTTP 404'; then
    echo "  Label not found in destination; attempting to create..."
    invoke_gh api -H "Accept: application/vnd.github+json" -X POST "/repos/${DST_OWNER}/${DST_REPO}/labels" -f "name=${name}" -f "color=${color}" -f "description=${description}"
    post_out="$GH_OUT"
    post_rc="$GH_RC"

    if [[ "$VERBOSE" -eq 1 ]]; then
      echo "  POST exit: $post_rc"
      printf '  POST output:\n%s\n' "$post_out"
    fi

    if [[ "$post_rc" -eq 0 ]]; then
      echo "  Created label: $name"
    else
      echo "  Failed to create label: $name (exit ${post_rc}). Output:" >&2
      printf '%s\n' "$post_out" >&2
    fi
  else
    echo "  PATCH failed for '$name' (exit ${patch_rc}). Output:" >&2
    printf '%s\n' "$patch_out" >&2
  fi
done

echo "Done copying labels."
