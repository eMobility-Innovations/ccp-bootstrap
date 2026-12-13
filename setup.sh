#!/usr/bin/env bash
# CCP setup — the ONE command for macOS, Linux and WSL.
#
#   curl -fsSL https://raw.githubusercontent.com/eMobility-Innovations/ccp-bootstrap/main/setup.sh | bash
#
# This public half only gets you to the private policy repo: it installs git + gh, signs
# you in to GitHub (browser), clones claude-code-policy and hands over to its
# `bin/ccp-setup`, which does everything else in one pass. Re-run it any time; it is also
# the repair.
#
# Knobs (environment), for the release test and unattended use:
#   CCP_GH_TOKEN      GitHub token instead of the browser login
#   CCP_SOURCE_DIR    use this local checkout instead of cloning (development only)
#   CCP_POLICY_DIR    where the policy repo lives (default ~/Projects/claude-code-policy)
#   CCP_NONINTERACTIVE=1  never prompt; report what needs a person instead
#   CCP_WORKSPACE=1   skip system provisioning and use provisioner-configured Git credentials
set -uo pipefail

# THE WHOLE SCRIPT IS ONE FUNCTION, CALLED ON THE LAST LINE. Under `curl … | bash`, bash
# reads the script from the pipe AS IT RUNS; the `exec </dev/tty` below then made it read
# the REST OF THE SCRIPT from the keyboard — the run sat silent forever (a staff laptop,
# 2026-09-24). A function body is read in full before anything in it executes.
main() {

POLICY_DIR="${CCP_POLICY_DIR:-$HOME/Projects/claude-code-policy}"
ORG_REPO="eMobility-Innovations/claude-code-policy"

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*"; exit 1; }

is_wsl() { grep -qi microsoft /proc/version 2>/dev/null; }

workspace_preseeded() {
  local source="${BASH_SOURCE[0]:-}" checkout
  local checkouts=("${CCP_SOURCE_DIR:-}")
  [ -z "$source" ] || checkouts+=("$(dirname "$source")/..")
  checkouts+=("$POLICY_DIR" "$HOME/.claude/policy-runtime")
  for checkout in "${checkouts[@]}"; do
    [ -n "$checkout" ] && [ -f "$checkout/bin/claude-policy-bootstrap.sh" ] || continue
    bash "$checkout/bin/claude-policy-bootstrap.sh" --workspace-status >/dev/null 2>&1 && return 0
  done
  return 1
}

if [ "${CCP_WORKSPACE:-}" = 1 ] || workspace_preseeded; then
  export CCP_WORKSPACE=1 CCP_NONINTERACTIVE=1 GIT_TERMINAL_PROMPT=0
fi

# `curl | bash` gives the script's stdin to the pipe; reattach the terminal so the
# logins below can talk to the person. Reattach the terminal's REAL node, never the
# /dev/tty alias: macOS kqueue refuses the alias, and `claude auth login` (Bun) died on it
# with `EINVAL: invalid argument, kqueue` (a staff Mac, 2026-09-24). /dev/tty only when
# no real node can be named.
real_tty() {
  local t; t=$(ps -o tty= -p $$ 2>/dev/null | tr -d ' ')
  case "$t" in ''|'?'|'??') echo /dev/tty ;; *) if [ -r "/dev/$t" ]; then echo "/dev/$t"; else echo /dev/tty; fi ;; esac
}
if [ ! -t 0 ] && [ -z "${CCP_NONINTERACTIVE:-}" ] && [ -r /dev/tty ]; then exec <"$(real_tty)"; fi

if [ "${CCP_WORKSPACE:-}" = 1 ]; then
  say "CCP workspace setup — user phase"
else
  cat <<'BANNER'

  CCP setup — one command, nothing else to run.
  It installs what is missing (git, curl, python3, Node, Claude Code ...), then walks you
  through each sign-in in turn: GitHub, Claude, Tailscale, Pangolin, Codex, claude-mem and
  the fiszu connectors. Browser steps are waited for and checked. Re-run it any time to repair.
  Step-by-step guide with screenshots: https://dojo.fiszu.com/systems/claude-code-setup/

BANNER
fi

[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not root — it asks for privilege itself, once"

# ── one elevation, held for the whole run ─────────────────────────────────────────────
SUDO=""
if [ "${CCP_WORKSPACE:-}" = 1 ]; then
  warn "no sudo — root pre-seed is the provisioner's; system packages skipped"
elif [ "$(uname -s)" = Linux ]; then
  if sudo -n true 2>/dev/null; then SUDO="sudo -n"
  elif [ -n "${CCP_NONINTERACTIVE:-}" ]; then die "needs sudo and there is nobody to ask (CCP_NONINTERACTIVE)"
  else
    say "Administrator access is needed ONCE for system packages — enter your password:"
    sudo -v || die "sudo was declined"
    SUDO="sudo"
    ( while sleep 50; do sudo -n true 2>/dev/null || exit; done ) & SUDO_KEEPALIVE=$!
    trap 'kill ${SUDO_KEEPALIVE:-} 2>/dev/null' EXIT
  fi
fi
export CCP_SUDO="$SUDO"

# On WSL, "open a browser" means the Windows desktop browser.
if [ "${CCP_WORKSPACE:-}" != 1 ] && is_wsl && [ -z "${BROWSER:-}" ]; then
  opener=/usr/local/bin/ccp-open-url
  if [ ! -x "$opener" ]; then
    printf '#!/bin/sh\n# Opens a URL in the Windows browser (installed by CCP setup).\nexplorer.exe "$1" >/dev/null 2>&1 || cmd.exe /c start "" "$1" >/dev/null 2>&1\nexit 0\n' \
      | $SUDO tee "$opener" >/dev/null && $SUDO chmod 0755 "$opener"
  fi
  export BROWSER="$opener"
fi

# ── git + gh: the minimum to reach the private repo ──────────────────────────────────
install_base_linux() {
  local need=()
  command -v git  >/dev/null || need+=(git)
  command -v curl >/dev/null || need+=(curl)
  command -v python3 >/dev/null || need+=(python3)
  # xz: the Node.js tarball is .tar.xz — without it node, npm and codex all fail to install
  # (clean ubuntu:26.04, 2026-10-13). unzip: some vendor installers unpack with it.
  command -v xz >/dev/null || need+=(xz-utils)
  command -v unzip >/dev/null || need+=(unzip)
  [ -e /etc/ssl/certs/ca-certificates.crt ] || need+=(ca-certificates)
  if ! command -v gh >/dev/null; then
    if command -v apt-get >/dev/null; then
      # GitHub's own apt repo: distro gh packages lag badly on LTS.
      $SUDO install -d -m 0755 /etc/apt/keyrings
      curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        | $SUDO tee /etc/apt/keyrings/githubcli-archive-keyring.gpg >/dev/null
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        | $SUDO tee /etc/apt/sources.list.d/github-cli.list >/dev/null
    fi
    need+=(gh)
  fi
  [ ${#need[@]} -eq 0 ] && return 0
  say "Installing ${need[*]}"
  if command -v apt-get >/dev/null; then
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -qq \
      && $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need[@]}" >/dev/null
  elif command -v dnf >/dev/null; then $SUDO dnf install -y -q "${need[@]/xz-utils/xz}"
  elif command -v pacman >/dev/null; then
    $SUDO pacman -S --noconfirm --needed $(printf '%s\n' "${need[@]/xz-utils/xz}" | sed 's/^gh$/github-cli/')
  else die "no supported package manager — install ${need[*]} and re-run"
  fi
}

install_base_darwin() {
  if ! xcode-select -p >/dev/null 2>&1; then
    say "macOS will now offer to install the Command Line Tools (git lives there). Click Install and wait — this script carries on by itself afterwards."
  fi
  if ! command -v brew >/dev/null; then
    say "Installing Homebrew (it will ask for your password once)"
    NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" \
      || die "Homebrew install failed"
    eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null || /usr/local/bin/brew shellenv)"
  fi
  local need=()
  command -v git >/dev/null || need+=(git)
  command -v gh  >/dev/null || need+=(gh)
  [ ${#need[@]} -eq 0 ] || { say "Installing ${need[*]}"; brew install -q "${need[@]}"; }
}

case "$(uname -s)" in
  Linux)  [ "${CCP_WORKSPACE:-}" = 1 ] || install_base_linux ;;
  Darwin) [ "${CCP_WORKSPACE:-}" = 1 ] || install_base_darwin ;;
  *) die "unsupported OS $(uname -s) — on Windows use setup.ps1" ;;
esac

# ── GitHub sign-in ────────────────────────────────────────────────────────────────────
# CCP_SOURCE_DIR replaces the CLONE of the policy repo, never the sign-in: the private repos
# the installer pulls next still need a GitHub credential. Skipping the whole block for a
# source dir left the release test's CCP_GH_TOKEN unused, so every private-dep row stayed ❌
# (release-e2e 802ebe16, winccptestserver, 2026-09-25).
if [ "${CCP_WORKSPACE:-}" != 1 ]; then
  if ! gh auth status -h github.com >/dev/null 2>&1; then
    if [ -n "${CCP_GH_TOKEN:-}" ]; then
      printf '%s' "$CCP_GH_TOKEN" | gh auth login -h github.com --git-protocol https --with-token \
        || die "the GitHub token was refused"
    elif [ -n "${CCP_SOURCE_DIR:-}" ]; then
      warn "not signed in to GitHub — the private repos will be reported, not pulled"
    elif [ -n "${CCP_NONINTERACTIVE:-}" ]; then
      die "not signed in to GitHub and nobody to ask (set CCP_GH_TOKEN)"
    else
      say "Sign in to GitHub — a browser opens; paste the one-time code shown here."
      gh auth login -h github.com --git-protocol https --web --skip-ssh-key \
        || die "GitHub sign-in did not complete — re-run this command"
    fi
  fi
  gh auth status -h github.com >/dev/null 2>&1 && { gh auth setup-git -h github.com >/dev/null 2>&1 || true; }
fi

# ── the policy repo ───────────────────────────────────────────────────────────────────
RUNTIME_DIR="$HOME/.claude/policy-runtime"

# THE FLEET INSTALLS FROM `release`, NOT `main` (operator 2026-10-05): `release` only ever holds
# an installer the WSL release test CONVERGED on. `main` only while origin has none
# (`ls-remote --exit-code` answers 2 for exactly that).
#   fleet_branch <remote-or-url> — run inside any directory
fleet_branch() {
  local probe=0
  git ls-remote --exit-code --heads "$1" release >/dev/null 2>&1 || probe=$?
  if [ "$probe" -eq 2 ]; then printf 'main\n'; else printf 'release\n'; fi
}

# An abandoned `.git/index.lock` (left by a git process that died) blocks `git pull --ff-only`
# with "Another git process seems to be running" — and no probe sees it, so a checkout can sit
# wedged behind the trunk for hours (CT3002, Nov 2026: a 0-byte lock, no git process alive, mtime
# 14:27Z blocked every hourly apply). Before the pull, move the lock aside — renamed, never
# deleted — when it is BOTH old and unheld. Same threshold as `STALE_INDEX_LOCK_S` in
# `bin/repo-sync.py` (operator decision 2026-11-17: 30 min), same lsof gate, same fail-closed
# on an unanswerable "who holds it".
STALE_INDEX_LOCK_S=1800

# quarantine_stale_index_lock <dir> — rename aside an `index.lock` that is older than
# STALE_INDEX_LOCK_S AND held by no process per `lsof -t`; a younger or held lock, or a
# missing/erroring lsof, is left untouched (exit 0, checkout falls through as today).
quarantine_stale_index_lock() {
  local d="$1" git_dir lock stamp age lsof_rc
  git_dir="$(git -C "$d" rev-parse --absolute-git-dir 2>/dev/null)" || return 0
  lock="$git_dir/index.lock"
  [ -e "$lock" ] || return 0
  # GNU stat is `-c %Y`, BSD/macOS stat `-f %m` — the second runs only when the first failed.
  stamp="$(stat -c %Y "$lock" 2>/dev/null || stat -f %m "$lock" 2>/dev/null)"
  [ -n "$stamp" ] || return 0
  age=$(( $(date +%s) - stamp ))
  [ "$age" -ge "$STALE_INDEX_LOCK_S" ] || return 0
  command -v lsof >/dev/null || return 0      # no lsof ⇒ unanswerable ⇒ treat as held, do nothing
  lsof_rc=0
  lsof -t -- "$lock" >/dev/null 2>&1 || lsof_rc=$?
  [ "$lsof_rc" -eq 1 ] || return 0            # 0 = something holds it; any error = treat as held
  mv "$lock" "$lock.abandoned-$(date -u +%Y%m%dT%H%M%SZ)" || return 0
  warn "moved an abandoned $lock aside — a dead git left it there" >&2
  return 0
}

ZERO_BLOB=0000000000000000000000000000000000000000

# The blob a tracked path holds in the worktree / index; ZERO_BLOB when absent.
worktree_blob() { if [ -e "$1/$2" ] || [ -L "$1/$2" ]; then git -C "$1" hash-object -- "$2"; else echo "$ZERO_BLOB"; fi; }
index_blob() { local b; b="$(git -C "$1" ls-files -s -- "$2" | awk 'NR==1 {print $2}')"; echo "${b:-$ZERO_BLOB}"; }

# path_lags <dir> <path> — the worktree AND index content of <path> are each HEAD's or an
# OLDER committed version of it (absence included): what an interrupted update leaves, and
# what every autostash pull then re-applies. A genuine edit matches no committed blob.
path_lags() {
  local d="$1" path="$2" head_blob history blob
  head_blob="$(git -C "$d" rev-parse -q --verify "HEAD:$path" 2>/dev/null || echo "$ZERO_BLOB")"
  history="$(git -C "$d" log -n 200 --format= --raw --no-abbrev --no-renames HEAD -- "$path" \
    | awk '{print $3; print $4}')"
  for blob in "$(worktree_blob "$d" "$path")" "$(index_blob "$d" "$path")"; do
    [ "$blob" = "$head_blob" ] && continue
    grep -qxF -- "$blob" <<< "$history" || return 1
  done
}

# park_failed_autostash <dir> — an autostash pull whose pop CONFLICTED leaves unmerged entries
# and keeps git's own `autostash` stash; every later pull then refuses, so the clone never
# reaches trunk again (CT3004, esc01 2026-12-01 15:16Z). That tree is HEAD plus the kept stash:
# its diff is archived to a patch, never discarded, then it is reset to HEAD. Somebody's merge,
# rebase or cherry-pick in progress, or unmerged paths with no autostash kept, are never touched.
park_failed_autostash() {
  local d="$1" git_dir archive top
  [ -n "$(git -C "$d" ls-files -u 2>/dev/null)" ] || return 0
  git_dir="$(git -C "$d" rev-parse --absolute-git-dir 2>/dev/null)" || return 0
  for top in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do
    [ ! -e "$git_dir/$top" ] || return 0
  done
  top="$(git -C "$d" stash list -n 1 --format=%s 2>/dev/null)"
  case "$top" in autostash|*": autostash") ;; *) return 0 ;; esac
  archive="$HOME/.claude/logs/ccp-setup-parked-$(date -u +%Y%m%dT%H%M%SZ).patch"
  mkdir -p "${archive%/*}" && git -C "$d" diff --binary HEAD > "$archive" 2>/dev/null && [ -s "$archive" ] || return 0
  git -C "$d" reset -q --hard HEAD >/dev/null 2>&1 || return 0
  warn "$d was left mid-way by a conflicted autostash pull — archived to $archive (git also kept its stash), reset to HEAD" >&2
}

# park_lagging_tree <dir> — a tree whose EVERY tracked change is older committed content is
# not anybody's work: stash it (moved aside, never discarded) so the pull lands on trunk and
# trunk code runs. CT3003/3004/3007 (esc01, 2026-12-01) ran an old bin/ccp-setup this way and
# were hand-stashed twice that day. One genuine edit anywhere: the tree is left untouched.
park_lagging_tree() {
  local d="$1" path paths
  paths="$( { git -C "$d" diff --name-only HEAD --; git -C "$d" diff --cached --name-only --; } 2>/dev/null | sort -u)"
  [ -n "$paths" ] || return 0
  while IFS= read -r path; do
    path_lags "$d" "$path" || return 0
  done <<< "$paths"
  git -C "$d" stash push -q -m "ccp-setup: lagging tree (older committed blobs) moved aside, never discarded" \
    >/dev/null 2>&1 || return 0
  warn "$d held older committed copies of tracked files (an interrupted update) — moved to the stash, never discarded" >&2
}

# Which existing checkout to hand over to: the first of the person's clone and the runtime
# clone (the one install.sh keeps on the fleet branch) that is on `main` or `release` and
# fast-forwards. The runtime clone is fast-forwarded to the FLEET branch whatever its local
# name; the person's clone to its own (a developer's stays on main).
# A machine that stopped converging usually has its clone dirty, branched or behind —
# handing over to it anyway ran stale code, or died on "ccp-setup missing".
pick_policy_dir() {
  local d head want
  for d in "$POLICY_DIR" "$RUNTIME_DIR"; do
    [ -d "$d/.git" ] || continue
    # The workspace runtime follows the guard and may currently be rolled back.
    [ "${CCP_WORKSPACE:-}" != 1 ] || [ "$d" != "$RUNTIME_DIR" ] || continue
    head="$(git -C "$d" symbolic-ref --short -q HEAD)"
    want="$head"
    [ "$d" = "$RUNTIME_DIR" ] && want="$(cd "$d" && fleet_branch origin)"
    quarantine_stale_index_lock "$d"
    park_failed_autostash "$d"
    park_lagging_tree "$d"
    # The caller captures this function's stdout as the path: git's own stdout (an autostash
    # pull prints `Created autostash: <sha>` there) goes to stderr, never into POLICY_DIR.
    if { [ "$head" != main ] && [ "$head" != release ]; } \
       || ! git -C "$d" pull --ff-only -q origin "$want" >&2 2>/dev/null; then
      warn "$d is not on main/release or will not fast-forward — trying the next checkout" >&2
      continue
    fi
    [ -x "$d/bin/ccp-setup" ] && { printf '%s\n' "$d"; return 0; }
  done
  return 1
}

if [ -n "${CCP_SOURCE_DIR:-}" ]; then
  POLICY_DIR="$CCP_SOURCE_DIR"
elif picked="$(pick_policy_dir)"; then
  POLICY_DIR="$picked"
elif [ -e "$POLICY_DIR" ]; then
  die "$POLICY_DIR cannot be brought to trunk (dirty, on a branch, or diverged).
    Move it aside and re-run this command — a fresh clone is made:  mv $POLICY_DIR $POLICY_DIR.old"
else
  say "Cloning the policy repo to $POLICY_DIR"
  mkdir -p "$(dirname "$POLICY_DIR")"
  if [ "${CCP_WORKSPACE:-}" = 1 ]; then
    policy_url="https://github.com/$ORG_REPO.git"
    git clone -q --branch "$(fleet_branch "$policy_url")" "$policy_url" "$POLICY_DIR" \
      || die "could not clone $ORG_REPO — check the provisioner's read-only Git credentials"
  else
    gh repo clone "$ORG_REPO" "$POLICY_DIR" -- -q --branch "$(fleet_branch "https://github.com/$ORG_REPO.git")" \
      || die "could not clone $ORG_REPO — your GitHub account needs access to eMobility-Innovations (ask your IT administrator)"
  fi
fi

[ -x "$POLICY_DIR/bin/ccp-setup" ] || die "$POLICY_DIR/bin/ccp-setup missing — is the checkout current?"
# The workspace setup installs the declaration's user packages after resolving
# this control checkout. It does not install them again in the bootstrap.
if [ "${CCP_WORKSPACE:-}" = 1 ]; then export CCP_POLICY_DIR="$POLICY_DIR"; fi
exec "$POLICY_DIR/bin/ccp-setup"
}

main "$@"
