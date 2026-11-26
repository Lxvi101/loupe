#!/usr/bin/env bash
# Install the loupe agent skill (skills/loupe) for the coding agents on this machine.
#
# Usage:
#   scripts/install-skills.sh [--agents LIST] [--project DIR] [--copy | --link]
#                             [--uninstall] [--list] [--dry-run] [--source DIR]
#
#   --agents LIST   comma-separated: claude, codex, cursor, agy (or antigravity), gemini, agents-md,
#                   or "all" / "auto". Default: auto (agents detected on this machine; with --project: all).
#   --project DIR   install into a repository instead of the user's home (copies, so teammates get files).
#   --copy/--link   force copies or symlinks. Default: symlinks for user installs, copies for --project.
#   --uninstall     remove what this script installed (symlinks to loupe, copies carrying its marker,
#                   the AGENTS.md block). Other files are left alone.
#   --list          show detected agents, target paths and their state; change nothing.
#   --dry-run       print what would change; change nothing.
#   --source DIR    skill folder to install (default: ../skills/loupe next to this script).
#
# Environment: LOUPE_HOME (default ~/.loupe; backups go to $LOUPE_HOME/backups),
#              CLAUDE_CONFIG_DIR (default ~/.claude).
#
# Contract with the CLI: `loupe skill install [--all|--claude|--codex|--cursor|--agy] [--project DIR]`
# runs `bash "$LOUPE_HOME/src/scripts/install-skills.sh"` with --agents all|claude|codex|cursor|agy
# (several flags join into one comma list; no flag means auto) and passes --project through.
#
# Where each agent reads skills (checked 2026-11-26):
#   Claude Code  user:    ~/.claude/skills/<name>/SKILL.md      project: .claude/skills/<name>/SKILL.md
#                Symlinked skill folders are supported. Does not read ~/.agents/skills.
#                https://code.claude.com/docs/en/skills
#   Codex CLI    user:    ~/.agents/skills/<name>/SKILL.md      project: .agents/skills (CWD up to repo root)
#                admin: /etc/codex/skills. Follows symlinked skill folders.
#                https://learn.chatgpt.com/docs/build-skills (formerly developers.openai.com/codex/skills)
#   Cursor       user:    ~/.agents/skills, ~/.cursor/skills    project: .agents/skills, .cursor/skills
#                Also reads ~/.claude/skills, ~/.codex/skills and the project equivalents.
#                https://cursor.com/docs/context/skills
#   Antigravity  global:  ~/.gemini/config/skills/<name>/       workspace: .agents/skills (legacy .agent/skills)
#   (agy)        Shared by the app, IDE and `agy` CLI. Legacy IDE path ~/.gemini/antigravity/skills.
#                https://antigravity.google/docs/skills
#   Gemini CLI   user:    ~/.gemini/skills or alias ~/.agents/skills (the alias wins)
#                project: .gemini/skills or alias .agents/skills
#                https://github.com/google-gemini/gemini-cli/blob/main/docs/cli/skills.md
#   Format:      Agent Skills open standard, https://agentskills.io/specification
#
# So ~/.agents/skills/loupe serves Codex, Cursor and Gemini CLI at once; Claude Code and Antigravity get their
# own entries. Cursor may list loupe twice (it also scans ~/.claude/skills); both entries point at the same files.
# Agents that read only AGENTS.md get a short pointer block with --agents agents-md.

set -euo pipefail

die() { printf 'install-skills: error: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
warn() { printf 'install-skills: warning: %s\n' "$*" >&2; }

SKILL_NAME="loupe"
MARKER=".loupe-installed"
BLOCK_BEGIN="<!-- loupe:begin (managed by loupe install-skills.sh) -->"
BLOCK_END="<!-- loupe:end -->"

AGENTS_ARG="auto"
PROJECT=""
MODE=""            # link | copy; empty = default for scope
ACTION="install"   # install | uninstall | list
DRY_RUN=0
SOURCE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --agents) [ $# -ge 2 ] || die "--agents needs a value"; AGENTS_ARG="$2"; shift 2 ;;
    --agents=*) AGENTS_ARG="${1#*=}"; shift ;;
    --all) AGENTS_ARG="all"; shift ;;
    --project) [ $# -ge 2 ] || die "--project needs a directory"; PROJECT="$2"; shift 2 ;;
    --project=*) PROJECT="${1#*=}"; shift ;;
    --copy) MODE="copy"; shift ;;
    --link) MODE="link"; shift ;;
    --uninstall) ACTION="uninstall"; shift ;;
    --list) ACTION="list"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --source) [ $# -ge 2 ] || die "--source needs a directory"; SOURCE="$2"; shift 2 ;;
    --source=*) SOURCE="${1#*=}"; shift ;;
    -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

: "${HOME:?HOME is not set}"
LOUPE_HOME="${LOUPE_HOME:-$HOME/.loupe}"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_ROOT="$LOUPE_HOME/backups/$STAMP"

# Physical path of an existing directory (macOS has no `readlink -f` before 12.3).
phys() { (cd -P "$1" 2>/dev/null && pwd -P); }

script_dir="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
if [ -z "$SOURCE" ]; then SOURCE="$script_dir/../skills/$SKILL_NAME"; fi
[ -f "$SOURCE/SKILL.md" ] || die "no SKILL.md in $SOURCE"
SOURCE_PHYS="$(phys "$SOURCE")"

# Prefer the stable path under $LOUPE_HOME as symlink target when it is the same folder, so a later
# re-clone or re-pointed ~/.loupe/src keeps every agent's link valid.
LINK_TARGET="$SOURCE_PHYS"
if [ -d "$LOUPE_HOME/src/skills/$SKILL_NAME" ] &&
   [ "$(phys "$LOUPE_HOME/src/skills/$SKILL_NAME")" = "$SOURCE_PHYS" ]; then
  LINK_TARGET="$LOUPE_HOME/src/skills/$SKILL_NAME"
fi

SCOPE="user"
if [ -n "$PROJECT" ]; then
  [ -d "$PROJECT" ] || die "--project: not a directory: $PROJECT"
  PROJECT="$(phys "$PROJECT")"
  SCOPE="project"
fi
if [ -z "$MODE" ]; then
  if [ "$SCOPE" = "project" ]; then MODE="copy"; else MODE="link"; fi
fi

run() {
  if [ "$DRY_RUN" = 1 ]; then printf '  [dry-run] %s\n' "$*"; else "$@"; fi
}

# ---------------------------------------------------------------- agent detection

has_cmd() { command -v "$1" >/dev/null 2>&1; }

detect() {
  case "$1" in
    claude) has_cmd claude || [ -d "$CLAUDE_DIR" ] ;;
    codex) has_cmd codex || [ -d "$HOME/.codex" ] ;;
    cursor) has_cmd cursor || has_cmd cursor-agent || [ -d "$HOME/.cursor" ] || [ -d "/Applications/Cursor.app" ] ;;
    agy) has_cmd agy || [ -d "$HOME/.gemini/antigravity" ] || [ -d "$HOME/.gemini/config" ] ||
         [ -d "/Applications/Antigravity.app" ] ;;
    gemini) has_cmd gemini || [ -f "$HOME/.gemini/settings.json" ] || [ -d "$HOME/.gemini/skills" ] ;;
    agents-md) return 1 ;;  # never auto-detected; ask for it explicitly
    *) return 1 ;;
  esac
}

ALL_AGENTS="claude codex cursor agy gemini"

normalize_agent() {
  case "$1" in
    claude|claude-code) echo claude ;;
    codex|openai) echo codex ;;
    cursor) echo cursor ;;
    agy|antigravity) echo agy ;;
    gemini|gemini-cli) echo gemini ;;
    agents-md|agentsmd|agents.md) echo agents-md ;;
    *) return 1 ;;
  esac
}

AGENTS=""
case "$AGENTS_ARG" in
  all) AGENTS="$ALL_AGENTS" ;;
  auto)
    if [ "$SCOPE" = "project" ]; then
      AGENTS="$ALL_AGENTS"
    else
      for a in $ALL_AGENTS; do if detect "$a"; then AGENTS="$AGENTS $a"; fi; done
    fi ;;
  *)
    for raw in $(printf '%s' "$AGENTS_ARG" | tr ',' ' '); do
      a="$(normalize_agent "$raw")" || die "unknown agent '$raw' (claude, codex, cursor, agy, gemini, agents-md)"
      AGENTS="$AGENTS $a"
    done ;;
esac

# Target directory for an agent in the current scope.
target_for() {
  if [ "$SCOPE" = "project" ]; then
    case "$1" in
      claude) echo "$PROJECT/.claude/skills/$SKILL_NAME" ;;
      codex|cursor|agy|gemini) echo "$PROJECT/.agents/skills/$SKILL_NAME" ;;
    esac
  else
    case "$1" in
      claude) echo "$CLAUDE_DIR/skills/$SKILL_NAME" ;;
      codex|cursor|gemini) echo "$HOME/.agents/skills/$SKILL_NAME" ;;
      agy) echo "$HOME/.gemini/config/skills/$SKILL_NAME" ;;
    esac
  fi
}

# ---------------------------------------------------------------- state of a target

# Prints one of: missing | ours-link | ours-copy | same-content | foreign
state_of() {
  local t="$1"
  if [ -L "$t" ]; then
    if [ -d "$t" ] && [ "$(phys "$t")" = "$SOURCE_PHYS" ]; then echo ours-link; return; fi
    # An outdated or dangling link from an earlier loupe install (another clone or old LOUPE_HOME).
    if [ -f "$t/SKILL.md" ] && grep -q 'loupe reload' "$t/SKILL.md"; then echo ours-link-stale; return; fi
    case "$(readlink "$t")" in
      */.loupe/*/skills/"$SKILL_NAME") [ -e "$t" ] || { echo ours-link-stale; return; } ;;
    esac
    echo foreign
    return
  fi
  if [ ! -e "$t" ]; then echo missing; return; fi
  if [ -d "$t" ] && [ -f "$t/$MARKER" ]; then echo ours-copy; return; fi
  if [ -d "$t" ] && diff -rq -x "$MARKER" "$t" "$SOURCE_PHYS" >/dev/null 2>&1; then echo same-content; return; fi
  echo foreign
}

backup() {
  local t="$1" dest
  dest="$BACKUP_ROOT$t"
  run mkdir -p "$(dirname "$dest")"
  run mv "$t" "$dest"
  say "  backed up existing $t -> $dest"
}

remove_ours() {
  local t="$1"
  if [ -L "$t" ]; then run rm -f "$t"; else run rm -rf "$t"; fi
}

place() {
  local t="$1"
  run mkdir -p "$(dirname "$t")"
  if [ "$MODE" = "link" ]; then
    run ln -s "$LINK_TARGET" "$t"
  else
    run cp -R "$SOURCE_PHYS" "$t"
    rev=""
    if git -C "$SOURCE_PHYS" rev-parse --short HEAD >/dev/null 2>&1; then
      rev="$(git -C "$SOURCE_PHYS" rev-parse --short HEAD)"
    fi
    if [ "$DRY_RUN" = 1 ]; then
      printf '  [dry-run] write %s/%s\n' "$t" "$MARKER"
    else
      printf 'Copied by loupe scripts/install-skills.sh from %s (rev %s) on %s.\nRe-run the installer to update; files in this folder are overwritten.\n' \
        "$SOURCE_PHYS" "${rev:-unknown}" "$STAMP" > "$t/$MARKER"
    fi
  fi
}

install_target() {
  local t="$1" st
  st="$(state_of "$t")"
  case "$st" in
    missing) place "$t"; say "  installed $t ($MODE)" ;;
    ours-link)
      if [ "$MODE" = "link" ]; then say "  up to date: $t"
      else remove_ours "$t"; place "$t"; say "  replaced link with copy: $t"; fi ;;
    ours-link-stale) remove_ours "$t"; place "$t"; say "  updated $t ($MODE)" ;;
    ours-copy|same-content) remove_ours "$t"; place "$t"; say "  updated $t ($MODE)" ;;
    foreign) backup "$t"; place "$t"; say "  installed $t ($MODE)" ;;
  esac
}

uninstall_target() {
  local t="$1" st
  st="$(state_of "$t")"
  case "$st" in
    missing) say "  not installed: $t" ;;
    ours-link|ours-link-stale|ours-copy|same-content) remove_ours "$t"; say "  removed $t" ;;
    foreign) warn "left $t alone: it was not installed by loupe" ;;
  esac
}

# ---------------------------------------------------------------- AGENTS.md block

agents_md_block() {
  local skill_path
  if [ "$SCOPE" = "project" ]; then skill_path=".agents/skills/$SKILL_NAME/SKILL.md"
  else skill_path="$LINK_TARGET/SKILL.md"; fi
  cat <<EOF
$BLOCK_BEGIN
## iOS/iPadOS UI checks: loupe

For any change to iPhone or iPad screens (SwiftUI or UIKit), follow \`$skill_path\`:
write or update a fixture in \`Loupe/Fixtures.swift\`, run \`loupe reload --render <Fixture>\`, read the
accessibility tree, fix, repeat; check \`--device iphone-small\`, \`--device ipad\` and \`--dark\`; run
\`loupe up\` before calling the work done; finish with one Simulator pass. Don't boot a Simulator for each edit.
$BLOCK_END
EOF
}

upsert_agents_md() {
  local f="$PROJECT/AGENTS.md" tmp
  if [ "$DRY_RUN" = 1 ]; then say "  [dry-run] add or update the loupe block in $f"; return; fi
  tmp="$(mktemp "${TMPDIR:-/tmp}/loupe-agents.XXXXXX")"
  if [ -f "$f" ] && grep -qF "$BLOCK_BEGIN" "$f"; then
    LOUPE_BLOCK="$(agents_md_block)" awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
      $0 == b { print ENVIRON["LOUPE_BLOCK"]; skip = 1; next }
      skip && $0 == e { skip = 0; next }
      !skip { print }' "$f" > "$tmp"
    say "  updated the loupe block in $f"
  else
    if [ -f "$f" ]; then cat "$f" > "$tmp"; printf '\n' >> "$tmp"; fi
    agents_md_block >> "$tmp"
    say "  added the loupe block to $f"
  fi
  mv "$tmp" "$f"
}

remove_agents_md() {
  local f="$PROJECT/AGENTS.md" tmp
  if [ ! -f "$f" ] || ! grep -qF "$BLOCK_BEGIN" "$f"; then say "  no loupe block in $f"; return; fi
  if [ "$DRY_RUN" = 1 ]; then say "  [dry-run] remove the loupe block from $f"; return; fi
  tmp="$(mktemp "${TMPDIR:-/tmp}/loupe-agents.XXXXXX")"
  # Drop the block and the one blank line the installer put in front of it.
  awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
    $0 == b { pending = 0; skip = 1; next }
    skip { if ($0 == e) skip = 0; next }
    { if (pending) print ""; pending = 0 }
    $0 == "" { pending = 1; next }
    { print }
    END { if (pending) print "" }' "$f" > "$tmp"
  mv "$tmp" "$f"
  say "  removed the loupe block from $f"
}

# ---------------------------------------------------------------- main

if [ "$ACTION" = "list" ]; then
  say "skill source: $SOURCE_PHYS"
  say "scope: $SCOPE${PROJECT:+ ($PROJECT)}"
  for a in $ALL_AGENTS; do
    if detect "$a"; then d="detected"; else d="not found"; fi
    if [ "$SCOPE" = "project" ]; then d="project"; fi
    t="$(target_for "$a")"
    printf '  %-7s %-10s %s [%s]\n' "$a" "$d" "$t" "$(state_of "$t")"
  done
  exit 0
fi

# Strip leading space; bail out cleanly when nothing was detected.
AGENTS="$(printf '%s' "$AGENTS" | sed 's/^ *//')"
if [ -z "$AGENTS" ]; then
  say "No supported agents detected (claude, codex, cursor, agy, gemini)."
  say "Pass --agents explicitly, e.g. --agents claude,codex, or --agents agents-md --project <repo>."
  exit 0
fi

say "loupe skill: $ACTION ($SCOPE, $MODE) for: $AGENTS"
if [ "$DRY_RUN" = 1 ]; then say "(dry run: nothing is changed)"; fi

done_targets=" "
for a in $AGENTS; do
  if [ "$a" = "agents-md" ]; then
    if [ "$SCOPE" = "project" ]; then
      if [ "$ACTION" = "install" ]; then upsert_agents_md; else remove_agents_md; fi
    elif [ "$ACTION" = "install" ]; then
      say "  agents-md: no global AGENTS.md is edited. Paste this into your agent's instructions file:"
      agents_md_block | sed 's/^/    /'
    fi
    continue
  fi
  t="$(target_for "$a")"
  case "$done_targets" in *" $t "*) say "  $a: shares $t"; continue ;; esac
  done_targets="$done_targets$t "
  if [ "$ACTION" = "install" ]; then install_target "$t"; else uninstall_target "$t"; fi
done

if [ "$ACTION" = "install" ] && [ "$DRY_RUN" = 0 ]; then
  say "Done. Restart running agent sessions (or use their reload command) so they see the skill."
fi
