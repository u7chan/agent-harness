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
#   unreadable        settings file exists but is not a readable regular file
#   invalid-json      settings file is not strict JSON
#   unexpected-shape  valid JSON, but not an object with string[] trustedWorkspaces
#   untrusted         valid settings object, target path is not listed
#   trusted           valid settings object, target path is listed verbatim

# _agy_trust_capture_line <command> [<args>...]
#
# Run a command expected to print one newline-terminated line and emit that
# line without losing any trailing LF that belongs to the value itself. A
# trailing sentinel (`x`) prevents Bash command substitution from stripping
# value-internal trailing newlines; exactly one `\nx` terminator is removed,
# and any remaining control character fails closed.
_agy_trust_capture_line() {
  local raw='' value=''
  raw="$("$@" 2>/dev/null && printf 'x')" || return 1
  case "$raw" in
    *$'\nx') value="${raw%$'\nx'}" ;;
    *) return 1 ;;
  esac
  [ -n "$value" ] || return 1
  case "$value" in
    *[[:cntrl:]]*) return 1 ;;
  esac
  printf '%s\n' "$value"
}

# agy_trust_normalize_existing_dir <path>
#
# Resolve symlinks with `realpath -e`, require an existing directory with an
# absolute single-line path (no control characters, including trailing LF on a
# symlink target), and print it. Returns 1 otherwise.
agy_trust_normalize_existing_dir() {
  [ "$#" -eq 1 ] || return 2
  local input="$1" resolved=''
  [ -n "$input" ] || return 1
  case "$input" in
    *[[:cntrl:]]*) return 1 ;;
  esac
  resolved="$(_agy_trust_capture_line realpath -e -- "$input")" || return 1
  case "$resolved" in
    /*) ;;
    *) return 1 ;;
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
# verbatim in `trustedWorkspaces`. Rejects non-regular files (directories,
# FIFOs, sockets, devices) before opening and uses `O_NONBLOCK` + `fstat`
# inside Node so a FIFO can never block the reader indefinitely. Parses with
# Node's strict `JSON.parse` (rejecting NaN, Infinity, and trailing tokens).
# Never writes the file. Always exits 0 for a classification; returns 2 on
# usage error.
agy_trust_state() {
  if [ "$#" -ne 2 ]; then
    printf 'Usage: agy_trust_state <settings-file> <normalized-directory>\n' >&2
    return 2
  fi
  local file="$1" dir="$2" verdict='' rc=0
  if [ ! -e "$file" ]; then
    printf 'missing-file\n'
    return 0
  fi
  # Only regular files (following symlinks) may be read; directories, FIFOs,
  # sockets, and device nodes are classified as unreadable without opening.
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    printf 'unreadable\n'
    return 0
  fi
  verdict="$(node --input-type=module -e '
import { closeSync, constants, fstatSync, openSync, readFileSync } from "node:fs";

const [file, dir] = process.argv.slice(1);
const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key);
const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);

let text;
let fd = -1;
try {
  // O_NONBLOCK guarantees opening a FIFO swapped in after `[ -f ]` cannot block.
  fd = openSync(file, constants.O_RDONLY | (constants.O_NONBLOCK || 0));
  if (!fstatSync(fd).isFile()) {
    console.log("unreadable");
    process.exit(0);
  }
  text = readFileSync(fd, "utf8");
} catch {
  console.log("unreadable");
  process.exit(0);
} finally {
  if (fd >= 0) {
    try { closeSync(fd); } catch {}
  }
}

let document;
try {
  document = JSON.parse(text);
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
    unreadable | invalid-json | unexpected-shape | untrusted | trusted) ;;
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

# _agy_trust_clean_git <args...>
#
# Run `git` with locating and config environment overrides removed so a caller
# cannot spoof repository membership or worktree identity.
_agy_trust_clean_git() {
  env \
    -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE \
    -u GIT_CEILING_DIRECTORIES -u GIT_DISCOVERY_ACROSS_FILESYSTEM \
    -u GIT_CONFIG -u GIT_CONFIG_GLOBAL -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_COUNT \
    git "$@"
}

# agy_trust_linked_worktree_parent <normalized-directory>
#
# If `<normalized-directory>` is the exact root of a live linked git worktree
# registered under a non-bare main repository checkout, print the normalized
# realpath of that main repository root and return 0. Returns 1 for
# subdirectories, main checkouts, bare repositories (including `<dir>/.git`),
# moved/unregistered/prunable worktrees, directories outside git, or unreadable
# state.
agy_trust_linked_worktree_parent() {
  [ "$#" -eq 1 ] || return 2
  local dir='' toplevel='' git_dir='' common_dir='' parent_root=''
  local parent_bare='' parent_in_tree='' parent_top='' parent_git_dir=''
  command -v git >/dev/null 2>&1 || return 1
  dir="$(agy_trust_normalize_existing_dir "$1")" || return 1

  toplevel="$(_agy_trust_capture_line _agy_trust_clean_git -C "$dir" rev-parse --show-toplevel)" || return 1
  toplevel="$(agy_trust_normalize_existing_dir "$toplevel")" || return 1
  [ "$toplevel" = "$dir" ] || return 1

  git_dir="$(_agy_trust_capture_line _agy_trust_clean_git -C "$dir" rev-parse --git-dir)" || return 1
  common_dir="$(_agy_trust_capture_line _agy_trust_clean_git -C "$dir" rev-parse --git-common-dir)" || return 1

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

  # Verify from the parent repository's own worktree registry (`porcelain -z`)
  # that: (1) entry 0 is a non-bare, non-prunable main worktree, and (2) `$dir`
  # is registered as a live (non-prunable, non-bare) linked worktree matching
  # its normalized path verbatim. Parsing NUL-delimited output in Node keeps
  # paths with spaces or trailing newlines intact.
  parent_root="$(_agy_trust_clean_git -C "$common_dir" worktree list --porcelain -z 2>/dev/null | \
    node --input-type=module -e '
import { readFileSync, realpathSync, statSync } from "node:fs";

const [targetDir] = process.argv.slice(1);
const raw = readFileSync(0, "utf8");
const hasCtrl = (value) => /[\x00-\x1f\x7f]/.test(value);

const stanzas = [];
let current = [];
for (const token of raw.split("\0")) {
  if (token === "") {
    if (current.length > 0) {
      stanzas.push(current);
      current = [];
    }
  } else {
    current.push(token);
  }
}
if (current.length > 0) stanzas.push(current);
if (stanzas.length < 2) process.exit(1);

const parseStanza = (lines) => {
  if (!lines[0] || !lines[0].startsWith("worktree ")) return null;
  const path = lines[0].slice("worktree ".length);
  if (!path || hasCtrl(path)) return null;
  let bare = false;
  let prunable = false;
  for (const line of lines.slice(1)) {
    if (line === "bare") bare = true;
    if (line === "prunable" || line.startsWith("prunable ")) prunable = true;
  }
  let real;
  try {
    real = realpathSync(path);
    if (!statSync(real).isDirectory()) return null;
  } catch {
    return null;
  }
  if (!real.startsWith("/") || hasCtrl(real)) return null;
  return { real, bare, prunable };
};

const main = parseStanza(stanzas[0]);
if (!main || main.bare || main.prunable || main.real === targetDir) {
  process.exit(1);
}

let matched = false;
for (const stanza of stanzas.slice(1)) {
  const entry = parseStanza(stanza);
  if (entry && !entry.bare && !entry.prunable && entry.real === targetDir) {
    matched = true;
    break;
  }
}
if (!matched) process.exit(1);
process.stdout.write(main.real + "\n");
' "$dir" 2>/dev/null)" || return 1
  parent_root="$(agy_trust_normalize_existing_dir "$parent_root")" || return 1
  [ "$parent_root" != "$dir" ] || return 1

  # Confirm by the parent checkout's own Git state (not just `.git` naming)
  # that the parent is a non-bare working tree backed by the same common dir.
  parent_bare="$(_agy_trust_capture_line _agy_trust_clean_git -C "$parent_root" rev-parse --is-bare-repository)" || return 1
  [ "$parent_bare" = false ] || return 1
  parent_in_tree="$(_agy_trust_capture_line _agy_trust_clean_git -C "$parent_root" rev-parse --is-inside-work-tree)" || return 1
  [ "$parent_in_tree" = true ] || return 1
  parent_top="$(_agy_trust_capture_line _agy_trust_clean_git -C "$parent_root" rev-parse --show-toplevel)" || return 1
  parent_top="$(agy_trust_normalize_existing_dir "$parent_top")" || return 1
  [ "$parent_top" = "$parent_root" ] || return 1
  parent_git_dir="$(_agy_trust_capture_line _agy_trust_clean_git -C "$parent_root" rev-parse --git-dir)" || return 1
  case "$parent_git_dir" in
    /*) ;;
    *) parent_git_dir="${parent_root%/}/${parent_git_dir}" ;;
  esac
  parent_git_dir="$(agy_trust_normalize_existing_dir "$parent_git_dir")" || return 1
  [ "$parent_git_dir" = "$common_dir" ] || return 1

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
# Inspect passthrough `agy` arguments following `agy`'s Go `flag` parsing rules.
# Prints one token:
#
#   multiline-arg       any argument contains CR or LF (`herdr agent start` rejects it)
#   forbidden-flag      `--dangerously-skip-permissions` or its single-dash Go flag form
#   invalid-settings    dangling `--settings`/`-settings` or empty `--settings=`
#   duplicate-settings  more than one `--settings`/`-settings` flag before termination
#   unparseable-args    unknown flag, missing flag value, subcommand, or positional arg (fail closed)
#   has-settings        one valid-shaped `--settings`/`-settings` flag
#   ok                  parsed cleanly with no forbidden flag and no `--settings`
#
# Value-taking flags consume the following token even when that token is `--`,
# so `--model -- --settings='{}'` still parses `--settings='{}'` as a flag.
# Interactive `agy` accepts no positional arguments: any non-flag token or
# argument after `--` either dispatches to a subcommand with its own flag
# parser (such as `acp`) or is rejected by `agy`, so it fails closed here.
# Unknown flags also fail closed because their value-consumption arity is unknown.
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

  local settings_count=0 invalid_settings=0 unparseable=0
  local stripped='' name='' has_eq=0 eq_val=''
  while [ "$#" -gt 0 ]; do
    arg="$1"
    shift

    case "$arg" in
      --)
        if [ "$#" -gt 0 ]; then
          unparseable=1
        fi
        break
        ;;
      -)
        unparseable=1
        break
        ;;
      ---*)
        unparseable=1
        break
        ;;
      --*)
        stripped="${arg#--}"
        ;;
      -*)
        stripped="${arg#-}"
        ;;
      *)
        # A non-flag token selects a subcommand (with a separate flag parser,
        # e.g. `acp`) or is an unexpected argument; reject before launch.
        unparseable=1
        break
        ;;
    esac

    case "$stripped" in
      *=*)
        has_eq=1
        name="${stripped%%=*}"
        eq_val="${stripped#*=}"
        ;;
      *)
        has_eq=0
        name="$stripped"
        eq_val=''
        ;;
    esac

    [ -n "$name" ] || {
      unparseable=1
      break
    }

    case "$name" in
      dangerously-skip-permissions)
        printf 'forbidden-flag\n'
        return 0
        ;;
      settings)
        if [ "$has_eq" -eq 1 ]; then
          if [ -z "$eq_val" ]; then
            invalid_settings=1
          else
            settings_count=$((settings_count + 1))
          fi
        else
          if [ "$#" -lt 1 ] || [ -z "$1" ]; then
            invalid_settings=1
            [ "$#" -lt 1 ] || shift
          else
            settings_count=$((settings_count + 1))
            shift
          fi
        fi
        ;;
      # Known value-taking flags of `agy --help` (verified against `agy`).
      add-dir | agent | conversation | effort | i | input-format | json-schema | \
      log-file | mode | model | output-format | p | print | print-timeout | \
      project | prompt | prompt-interactive | r | resume)
        if [ "$has_eq" -eq 0 ]; then
          if [ "$#" -lt 1 ]; then
            unparseable=1
            break
          fi
          shift
        fi
        ;;
      # Known boolean flags of `agy --help` (verified against `agy`).
      c | continue | disable-slash-commands | h | help | new-project | \
      remote-agent | remote-control | sandbox)
        ;;
      *)
        unparseable=1
        break
        ;;
    esac
  done

  if [ "$invalid_settings" -eq 1 ]; then
    printf 'invalid-settings\n'
  elif [ "$unparseable" -eq 1 ]; then
    printf 'unparseable-args\n'
  elif [ "$settings_count" -gt 1 ]; then
    printf 'duplicate-settings\n'
  elif [ "$settings_count" -eq 1 ]; then
    printf 'has-settings\n'
  else
    printf 'ok\n'
  fi
}
