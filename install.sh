#!/usr/bin/env bash
# loupe installer: builds the `loupe` CLI and installs the agent skill.
#
#   curl -fsSL https://raw.githubusercontent.com/Lxvi101/loupe/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/Lxvi101/loupe/main/install.sh | bash -s -- --skills-only
#   ./install.sh [options]                     # from a clone; ~/.loupe/src then links to the clone
#
# Options:
#   --skills-only       install or update only the agent skill (no Xcode needed, nothing is built)
#   --agents LIST       agents for the skill: claude,codex,cursor,agy,gemini,agents-md | all | auto (default)
#   --uninstall         remove the binary, the skill links/copies and ~/.loupe/src
#   --ref REF           branch or tag to install when cloning (default: main)
#   --dry-run           print what would happen; change nothing
#   -h, --help          this help
#
# Environment:
#   LOUPE_REPO     git URL to clone              (default: https://github.com/Lxvi101/loupe.git)
#   LOUPE_HOME     loupe's home                  (default: ~/.loupe; the source lives in $LOUPE_HOME/src)
#   LOUPE_BIN_DIR  where the `loupe` binary goes (default: ~/.local/bin)
#
# Needs: macOS on Apple Silicon, Xcode 26+ selected with xcode-select, git. No sudo. Safe to re-run.
# The build runs `swift build -c release -j 4` under the machine-wide lock /tmp/loupe-build.lock.

set -euo pipefail

# Everything runs from main() at the bottom, so a truncated download executes nothing.

LOUPE_REPO="${LOUPE_REPO:-https://github.com/Lxvi101/loupe.git}"
LOUPE_REF="${LOUPE_REF:-main}"
LOUPE_HOME="${LOUPE_HOME:-$HOME/.loupe}"
LOUPE_BIN_DIR="${LOUPE_BIN_DIR:-$HOME/.local/bin}"
BUILD_LOCK="/tmp/loupe-build.lock"
MIN_XCODE=26

SKILLS_ONLY=0
UNINSTALL=0
DRY_RUN=0
AGENTS=""

SRC="$LOUPE_HOME/src"
MANIFEST="$LOUPE_HOME/installed-files"

say() { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf 'loupe install: warning: %s\n' "$*" >&2; }
die() { printf 'loupe install: error: %s\n' "$*" >&2; exit 1; }

run() {
  if [ "$DRY_RUN" = 1 ]; then printf '    [dry-run] %s\n' "$*"; else "$@"; fi
}

phys() { (cd -P "$1" 2>/dev/null && pwd -P); }

usage() {
  local self="${BASH_SOURCE[0]:-}"
  if [ -n "$self" ] && [ -f "$self" ]; then sed -n '2,23p' "$self" | sed 's/^# \{0,1\}//'
  else echo "usage: install.sh [--skills-only] [--agents LIST] [--uninstall] [--ref REF] [--dry-run]"; fi
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --skills-only) SKILLS_ONLY=1; shift ;;
      --agents) [ $# -ge 2 ] || die "--agents needs a value"; AGENTS="$2"; shift 2 ;;
      --agents=*) AGENTS="${1#*=}"; shift ;;
      --uninstall) UNINSTALL=1; shift ;;
      --ref) [ $# -ge 2 ] || die "--ref needs a value"; LOUPE_REF="$2"; shift 2 ;;
      --ref=*) LOUPE_REF="${1#*=}"; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown option: $1 (see --help)" ;;
    esac
  done
}

# Set CLONE_DIR when this script runs from a loupe checkout (not piped from curl).
CLONE_DIR=""
find_clone() {
  local self="${BASH_SOURCE[0]:-}" dir
  [ -n "$self" ] && [ -f "$self" ] || return 0
  dir="$(cd -P "$(dirname "$self")" && pwd -P)"
  if [ -f "$dir/skills/loupe/SKILL.md" ] && [ -f "$dir/scripts/install-skills.sh" ] && [ -e "$dir/.git" ]; then
    CLONE_DIR="$dir"
  fi
}

# ------------------------------------------------------------------ checks

check_platform() {
  [ "$(uname -s)" = "Darwin" ] || die "loupe runs on macOS only."
  if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != "1" ]; then
    die "loupe needs an Apple Silicon Mac."
  fi
  if [ "$(uname -m)" != "arm64" ]; then
    die "this shell runs under Rosetta (x86_64). Open a native arm64 terminal and run the installer again."
  fi
}

check_xcode() {
  local out ver major
  if ! out="$(xcodebuild -version 2>/dev/null)"; then
    die "Xcode not found or not selected. Install Xcode $MIN_XCODE+ and run:
    sudo xcode-select -s /Applications/Xcode.app"
  fi
  ver="$(printf '%s\n' "$out" | awk '/^Xcode /{print $2; exit}')"
  major="${ver%%.*}"
  case "$major" in ''|*[!0-9]*) die "can't read the Xcode version from: $out" ;; esac
  if [ "$major" -lt "$MIN_XCODE" ]; then
    die "Xcode $ver is selected; loupe needs Xcode $MIN_XCODE or later (xcode-select -s <path>)."
  fi
  command -v swift >/dev/null 2>&1 || die "swift not found (it ships with Xcode)."
  note "Xcode $ver at $(xcode-select -p), macOS $(sw_vers -productVersion)"
}

check_git() { command -v git >/dev/null 2>&1 || die "git not found (install Xcode or the Command Line Tools)."; }

# ------------------------------------------------------------------ source checkout

backup_path() {
  local p="$1" dest
  dest="$LOUPE_HOME/backups/$(date +%Y%m%d-%H%M%S)/$(basename "$p")"
  run mkdir -p "$(dirname "$dest")"
  run mv "$p" "$dest"
  note "moved $p to $dest"
}

link_src_to_clone() {
  if [ -e "$SRC" ] && [ "$(phys "$SRC")" = "$CLONE_DIR" ]; then
    note "using this clone: $CLONE_DIR"
    return
  fi
  run mkdir -p "$LOUPE_HOME"
  if [ -L "$SRC" ]; then
    run rm -f "$SRC"
  elif [ -e "$SRC" ]; then
    backup_path "$SRC"
  fi
  run ln -s "$CLONE_DIR" "$SRC"
  note "linked $SRC -> $CLONE_DIR"
}

clone_or_update() {
  check_git
  if [ -L "$SRC" ] && [ -e "$SRC/.git" ]; then
    note "using your clone at $(phys "$SRC") (update it with git pull)"
    return
  fi
  if [ -d "$SRC/.git" ]; then
    if [ -n "$(git -C "$SRC" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
      warn "$SRC has local changes; not updating it."
      return
    fi
    note "updating $SRC to $LOUPE_REF"
    run git -C "$SRC" fetch --quiet --depth 1 origin "$LOUPE_REF"
    run git -C "$SRC" checkout --quiet --detach FETCH_HEAD
    return
  fi
  if [ -e "$SRC" ]; then backup_path "$SRC"; fi
  case "$LOUPE_REPO" in
    *github.com/OWNER/*) die "set LOUPE_REPO to loupe's git URL (this copy of install.sh has no default repository)." ;;
  esac
  run mkdir -p "$LOUPE_HOME"
  note "cloning $LOUPE_REPO ($LOUPE_REF) into $SRC"
  run git clone --quiet --depth 1 --branch "$LOUPE_REF" "$LOUPE_REPO" "$SRC"
}

prepare_source() {
  say "Source"
  if [ -n "$CLONE_DIR" ]; then link_src_to_clone; else clone_or_update; fi
}

# Initialize only the vendor/ submodules that Package.swift references and that aren't checked out yet.
init_needed_submodules() {
  local pkg="$SRC/Package.swift" needed="" p
  [ -f "$pkg" ] || return 0
  while IFS= read -r p; do
    if [ -n "$p" ] && [ -z "$(ls -A "$SRC/$p" 2>/dev/null)" ]; then needed="$needed $p"; fi
  done <<EOF_PATHS
$(grep -oE 'vendor/[A-Za-z0-9._-]+' "$pkg" | sort -u)
EOF_PATHS
  [ -n "$needed" ] || return 0
  say "Submodules:$needed"
  # shellcheck disable=SC2086  # word splitting of $needed is intended
  run git -C "$SRC" submodule update --init --depth 1 -- $needed
}

# ------------------------------------------------------------------ build and install

with_build_lock() {
  if command -v flock >/dev/null 2>&1; then
    flock "$BUILD_LOCK" "$@"
  elif [ -x /usr/bin/lockf ]; then
    /usr/bin/lockf -k "$BUILD_LOCK" "$@"   # BSD lockf(1) also takes flock(2) locks
  else
    "$@"
  fi
}

build_cli() {
  say "Building loupe (release, -j 4; waits if another loupe build holds $BUILD_LOCK)"
  if [ "$DRY_RUN" = 1 ]; then
    if [ ! -f "$SRC/Package.swift" ]; then note "[dry-run] note: $SRC has no Package.swift yet"; fi
    note "[dry-run] (cd $SRC && swift build -c release -j 4 --product loupe)"
    return
  fi
  [ -f "$SRC/Package.swift" ] || die "no Package.swift in $SRC; is this a complete loupe checkout?"
  (cd "$SRC" && with_build_lock swift build -c release -j 4 --product loupe)
}

install_binary() {
  local bin_path f name tmp
  say "Installing to $LOUPE_BIN_DIR"
  if [ "$DRY_RUN" = 1 ]; then
    note "[dry-run] copy .build/release/loupe (and its resource bundles) to $LOUPE_BIN_DIR"
    return
  fi
  bin_path="$(cd "$SRC" && swift build -c release --show-bin-path)"
  [ -x "$bin_path/loupe" ] || die "build finished but $bin_path/loupe is missing."
  mkdir -p "$LOUPE_BIN_DIR" "$LOUPE_HOME"
  : > "$MANIFEST.tmp"
  tmp="$LOUPE_BIN_DIR/.loupe.tmp.$$"
  cp "$bin_path/loupe" "$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$LOUPE_BIN_DIR/loupe"
  echo "$LOUPE_BIN_DIR/loupe" >> "$MANIFEST.tmp"
  # SwiftPM resource bundles must sit next to the executable.
  for f in "$bin_path"/[Ll]oupe_*.bundle; do
    [ -e "$f" ] || continue
    name="$(basename "$f")"
    rm -rf "${LOUPE_BIN_DIR:?}/$name"
    cp -R "$f" "$LOUPE_BIN_DIR/$name"
    echo "$LOUPE_BIN_DIR/$name" >> "$MANIFEST.tmp"
  done
  mv -f "$MANIFEST.tmp" "$MANIFEST"
  note "installed $LOUPE_BIN_DIR/loupe"
  "$LOUPE_BIN_DIR/loupe" --help >/dev/null 2>&1 || warn "$LOUPE_BIN_DIR/loupe --help failed; run it to see why."
  case ":$PATH:" in
    *":$LOUPE_BIN_DIR:"*) ;;
    *) warn "$LOUPE_BIN_DIR is not on your PATH. Add this to ~/.zshrc (or your shell's rc file):
    export PATH=\"$LOUPE_BIN_DIR:\$PATH\"" ;;
  esac
}

skills_script() {
  if [ -f "$SRC/scripts/install-skills.sh" ]; then echo "$SRC/scripts/install-skills.sh"
  elif [ -n "$CLONE_DIR" ]; then echo "$CLONE_DIR/scripts/install-skills.sh"
  fi
}

install_skill() {
  local script args=()
  say "Agent skill"
  script="$(skills_script)"
  if [ -z "$script" ]; then
    note "[dry-run] scripts/install-skills.sh ${AGENTS:+--agents $AGENTS} (after cloning)"
    return
  fi
  if [ -n "$AGENTS" ]; then args+=(--agents "$AGENTS"); fi
  if [ "$DRY_RUN" = 1 ]; then args+=(--dry-run); fi
  bash "$script" ${args[@]+"${args[@]}"}
}

# ------------------------------------------------------------------ uninstall

uninstall() {
  local script f args=(--uninstall --agents "${AGENTS:-all}")
  say "Uninstalling loupe"
  if [ "$DRY_RUN" = 1 ]; then args+=(--dry-run); fi
  script="$(skills_script)"
  if [ -n "$script" ]; then
    bash "$script" "${args[@]}"
  else
    warn "no install-skills.sh found; skill links (if any) were left in place."
  fi
  if [ -f "$MANIFEST" ]; then
    while IFS= read -r f; do
      if [ -n "$f" ] && [ -e "$f" ]; then run rm -rf "$f"; note "removed $f"; fi
    done < "$MANIFEST"
    run rm -f "$MANIFEST"
  elif [ -f "$LOUPE_BIN_DIR/loupe" ]; then
    run rm -f "$LOUPE_BIN_DIR/loupe"; note "removed $LOUPE_BIN_DIR/loupe"
  fi
  if [ -L "$SRC" ]; then
    run rm -f "$SRC"; note "removed the link $SRC (your clone is untouched)"
  elif [ -d "$SRC" ]; then
    if [ -n "$(git -C "$SRC" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
      warn "kept $SRC: it has local changes."
    else
      run rm -rf "$SRC"; note "removed $SRC"
    fi
  fi
  if [ -d "$LOUPE_HOME/backups" ]; then note "backups from earlier installs are kept in $LOUPE_HOME/backups"; fi
  if [ -d "$LOUPE_HOME" ] && [ -z "$(ls -A "$LOUPE_HOME")" ]; then run rmdir "$LOUPE_HOME"; fi
  note "Running render hosts exit on their own when idle; 'loupe down' in a project stops one now."
  if [ -d "$HOME/Library/Caches/loupe" ]; then
    note "Build caches and slots are in ~/Library/Caches/loupe; delete that folder to free the space."
  fi
  say "Done"
}

# ------------------------------------------------------------------ main

main() {
  parse_args "$@"
  find_clone
  if [ "$DRY_RUN" = 1 ]; then say "Dry run: nothing is changed"; fi

  if [ "$UNINSTALL" = 1 ]; then uninstall; return; fi

  if [ "$SKILLS_ONLY" = 1 ]; then
    prepare_source
    install_skill
    say "Done"
    return
  fi

  say "Checking this Mac"
  check_platform
  check_xcode
  check_git
  prepare_source
  init_needed_submodules
  build_cli
  install_binary
  install_skill
  say "Done. Next, in your app's repository:"
  note "loupe doctor && loupe init && loupe up"
  note "Docs: $SRC/docs/getting-started.md"
}

main "$@"
