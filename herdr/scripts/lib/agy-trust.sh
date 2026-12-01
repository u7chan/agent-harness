#!/usr/bin/env bash
# Antigravity CLI (`agy`) workspace-trust helpers: read-only state classification,
# canonical path resolution, trust-boundary checks, safe `--settings` JSON
# construction, and passthrough argument inspection.
#
# Sourced by `herdr/scripts/start-agy.sh`. Unlike `lib/claude-trust.sh`, this
# repository never writes `~/.gemini/antigravity-cli/settings.json`: session
# trust is passed per launch through `agy --settings '{"trustedWorkspaces":[...]}'`,
# which `agy` applies for that session only and never saves.
#
# Read-only state vocabulary (`agy_trust_state`):
#
#   missing-file      settings file does not exist
#   unreadable        settings file exists but cannot be read as a regular file
#   invalid-json      settings file is not strict JSON
#   unexpected-shape  valid JSON, but not an object with string[] trustedWorkspaces
#   untrusted         valid settings object, target path is not listed
#   trusted           valid settings object, target path is listed verbatim

# agy_trust_normalize_existing_dir <path>
#
# Resolve symlinks with `realpath -e`, require an existing directory with an
# absolute single-line path (no control characters), and print it. Returns 1
# otherwise.
agy_trust_normalize_existing_dir() {
  [ "$#" -eq 1 ] || return 2
  local input="$1" resolved=''
  [ -n "$input" ] || return 1
  case "$input" in
    *[[:cntrl:]]*) return 1 ;;
  esac
  resolved="$(realpath -e -- "$input" 2>/dev/null)" || return 1
  case "$resolved" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$resolved" in
    *[[:cntrl:]]*) return 1 ;;
  esac
  [ -d "$resolved" ] || return 1
  printf '%s\n' "$resolved"
}

# agy_trust_settings_file
#
# Print the read-only Antigravity CLI settings file path:
# `${ANTIGRAVITY_SETTINGS_FILE:-${HOME}/.gemini/antigravity-cli/settings.json}`.
# Returns 1 when no usable absolute single-line path can be resolved.
agy_trust_settings_file() {
  local path="${ANTIGRAVITY_SETTINGS_FILE:-}"
  if [ -z "$path" ]; then
    local home="${HOME:-}"
    case "$home" in
      /*) ;;
      *) return 1 ;;
    esac
    case "$home" in
      *[[:cntrl:]]*) return 1 ;;
    esac
    path="${home%/}/.gemini/antigravity-cli/settings.json"
  else
    case "$path" in
      /*) ;;
      *) return 1 ;;
    esac
    case "$path" in
      *[[:cntrl:]]*) return 1 ;;
    esac
  fi
  printf '%s\n' "$path"
}

# agy_trust_state <settings-file> <normalized-directory>
#
# Classify whether `<settings-file>` already lists `<normalized-directory>`
# verbatim in `trustedWorkspaces`. Opens the file once and parses it with
# Node's strict `JSON.parse` (rejecting NaN, Infinity, and trailing tokens).
# Never writes the file. Always exits 0 for a classification; returns 2 on
# usage error.
agy_trust_state() {
  if [ "$#" -ne 2 ]; then
    printf 'Usage: agy_trust_state <settings-file> <normalized-directory>\n' >&2
    return 2
  fi
  local file="$1" dir="$2" verdict='' rc=0
  if [ -d "$file" ]; then
    printf 'unreadable\n'
    return 0
  fi
  if [ ! -e "$file" ]; then
    printf 'missing-file\n'
    return 0
  fi
  if [ ! -r "$file" ]; then
    printf 'unreadable\n'
    return 0
  fi
  verdict="$(node --input-type=module -e '
import { readFileSync } from "node:fs";

const [file, dir] = process.argv.slice(1);
const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key);
const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);

let document;
try {
  document = JSON.parse(readFileSync(file, "utf8"));
} catch {
  console.log("invalid-json");
  process.exit(0);
}
if (!isObject(document)) {
  console.log("unexpected-shape");
  process.exit(0);
}
if (!has(document, "trustedWorkspaces")) {
  console.log("untrusted");
  process.exit(0);
}
const list = document.trustedWorkspaces;
if (!Array.isArray(list) || !list.every((item) => typeof item === "string")) {
  console.log("unexpected-shape");
  process.exit(0);
}
console.log(list.includes(dir) ? "trusted" : "untrusted");
' "$file" "$dir" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'invalid-json\n'
    return 0
  fi
  verdict="${verdict%%$'\n'*}"
  case "$verdict" in
    invalid-json | unexpected-shape | untrusted | trusted) ;;
    *) verdict='unexpected-shape' ;;
  esac
  printf '%s\n' "$verdict"
}

# agy_trust_validate_allowed_root <root-path>
#
# Normalize `<root-path>` as an existing directory and refuse `/` so an
# allowed-root policy can never degrade into unconditional trust of the whole
# filesystem. Prints the canonical root path or returns 1.
agy_trust_validate_allowed_root() {
  [ "$#" -eq 1 ] || return 2
  local root=''
  root="$(agy_trust_normalize_existing_dir "$1")" || return 1
  [ "$root" != "/" ] || return 1
  printf '%s\n' "$root"
}

# agy_trust_path_within_root <normalized-directory> <normalized-allowed-root>
#
# Return 0 iff `<normalized-directory>` is equal to or strictly inside
# `<normalized-allowed-root>` at a path-segment boundary (so `/work` never
# matches `/work-other`). Refuses `/` even if passed directly.
agy_trust_path_within_root() {
  [ "$#" -eq 2 ] || return 2
  local dir="$1" root="$2"
  case "$dir" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$root" in
    /*) ;;
    *) return 1 ;;
  esac
  [ "$root" != "/" ] || return 1
  root="${root%/}"
  if [ "$dir" = "$root" ] || [ "${dir#"$root"/}" != "$dir" ]; then
    return 0
  fi
  return 1
}

# agy_trust_linked_worktree_parent <normalized-directory>
#
# If `<normalized-directory>` is the exact root of a linked git worktree whose
# main repository is a non-bare working tree, print the normalized realpath of
# that main repository root and return 0. Returns 1 for subdirectories, main
# checkouts, bare repositories, directories outside git, or unreadable state.
agy_trust_linked_worktree_parent() {
  [ "$#" -eq 1 ] || return 2
  local dir='' toplevel='' git_dir='' common_dir='' parent_root=''
  command -v git >/dev/null 2>&1 || return 1
  dir="$(agy_trust_normalize_existing_dir "$1")" || return 1

  # Drop GIT_* locating variables so caller environment overrides cannot spoof
  # repository membership or root identity for an unrelated directory.
  toplevel="$(env \
    -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE \
    -u GIT_CEILING_DIRECTORIES -u GIT_DISCOVERY_ACROSS_FILESYSTEM \
    -u GIT_CONFIG -u GIT_CONFIG_GLOBAL -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_COUNT \
    git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || return 1
  toplevel="$(agy_trust_normalize_existing_dir "$toplevel")" || return 1
  [ "$toplevel" = "$dir" ] || return 1

  git_dir="$(env \
    -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE \
    -u GIT_CEILING_DIRECTORIES -u GIT_DISCOVERY_ACROSS_FILESYSTEM \
    -u GIT_CONFIG -u GIT_CONFIG_GLOBAL -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_COUNT \
    git -C "$dir" rev-parse --git-dir 2>/dev/null)" || return 1
  common_dir="$(env \
    -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE \
    -u GIT_CEILING_DIRECTORIES -u GIT_DISCOVERY_ACROSS_FILESYSTEM \
    -u GIT_CONFIG -u GIT_CONFIG_GLOBAL -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_COUNT \
    git -C "$dir" rev-parse --git-common-dir 2>/dev/null)" || return 1
  [ -n "$git_dir" ] && [ -n "$common_dir" ] || return 1

  case "$git_dir" in
    /*) ;;
    *) git_dir="${dir%/}/${git_dir}" ;;
  esac
  case "$common_dir" in
    /*) ;;
    *) common_dir="${dir%/}/${common_dir}" ;;
  esac
  git_dir="$(agy_trust_normalize_existing_dir "$git_dir")" || return 1
  common_dir="$(agy_trust_normalize_existing_dir "$common_dir")" || return 1
  # A main checkout has git_dir == common_dir; only linked worktrees differ.
  [ "$git_dir" != "$common_dir" ] || return 1
  # A non-bare main repository keeps its common git dir at `<repo-root>/.git`.
  [ "$(basename -- "$common_dir")" = '.git' ] || return 1
  parent_root="$(agy_trust_normalize_existing_dir "$(dirname -- "$common_dir")")" || return 1
  [ "$parent_root" != "$dir" ] || return 1
  printf '%s\n' "$parent_root"
}

# agy_trust_build_settings_json <normalized-directory>
#
# Safely serialize `{"trustedWorkspaces":["<normalized-directory>"]}` as one
# compact JSON line using Node's `JSON.stringify`. Rejects non-absolute paths
# and control characters so the output is always a single-line argument safe
# for `herdr agent start`.
agy_trust_build_settings_json() {
  [ "$#" -eq 1 ] || return 2
  local dir="$1" json=''
  case "$dir" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$dir" in
    *[[:cntrl:]]*) return 1 ;;
  esac
  json="$(node -e '
const [dir] = process.argv.slice(1);
process.stdout.write(JSON.stringify({ trustedWorkspaces: [dir] }) + "\n");
' "$dir" 2>/dev/null)" || return 1
  [ -n "$json" ] || return 1
  case "$json" in
    *$'\n'*|*$'\r'*) return 1 ;;
  esac
  printf '%s\n' "$json"
}

# agy_trust_inspect_args [<agy-args>...]
#
# Inspect passthrough `agy` arguments before launching. Prints one token:
#
#   multiline-arg       any argument contains CR or LF (`herdr agent start` rejects it)
#   forbidden-flag      `--dangerously-skip-permissions` or its single-dash Go flag form
#   invalid-settings    dangling `--settings`/`-settings` or empty `--settings=`
#   duplicate-settings  more than one `--settings`/`-settings` flag before `--`
#   has-settings        one valid-shaped `--settings`/`-settings` flag before `--`
#   ok                  no forbidden flag and no `--settings` flag
#
# Go's `flag` package accepts both `--flag` and `-flag` forms and stops option
# parsing at `--`.
agy_trust_inspect_args() {
  local arg=''
  for arg in "$@"; do
    case "$arg" in
      *$'\n'*|*$'\r'*)
        printf 'multiline-arg\n'
        return 0
        ;;
    esac
  done

  local settings_count=0 invalid_settings=0 skip_next=0
  while [ "$#" -gt 0 ]; do
    arg="$1"
    shift
    if [ "$skip_next" -eq 1 ]; then
      skip_next=0
      continue
    fi
    case "$arg" in
      --)
        break
        ;;
      --dangerously-skip-permissions | -dangerously-skip-permissions | \
      --dangerously-skip-permissions=* | -dangerously-skip-permissions=*)
        printf 'forbidden-flag\n'
        return 0
        ;;
      --settings | -settings)
        if [ "$#" -lt 1 ] || [ -z "$1" ]; then
          invalid_settings=1
        else
          settings_count=$((settings_count + 1))
          skip_next=1
        fi
        ;;
      --settings=* | -settings=*)
        if [ -z "${arg#*=}" ]; then
          invalid_settings=1
        else
          settings_count=$((settings_count + 1))
        fi
        ;;
    esac
  done

  if [ "$invalid_settings" -eq 1 ]; then
    printf 'invalid-settings\n'
  elif [ "$settings_count" -gt 1 ]; then
    printf 'duplicate-settings\n'
  elif [ "$settings_count" -eq 1 ]; then
    printf 'has-settings\n'
  else
    printf 'ok\n'
  fi
}
