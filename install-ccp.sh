#!/usr/bin/env bash
set -euo pipefail

base_url=${CCP_INSTALL_BASE_URL:-https://raw.githubusercontent.com/eMobility-Innovations/ccp-bootstrap/main}
base_url=${base_url%/}
tmp_file=
trap 'if [[ -n $tmp_file ]]; then rm -f -- "$tmp_file"; fi' EXIT
trap 'exit 1' HUP INT TERM

fail() {
  printf 'Could not finish: %s\nNext: %s\n' "$1" "$2" >&2
  exit 1
}

pin_platform() {
  local os arch
  case "$1" in Darwin) os=darwin ;; Linux) os=linux ;; *) return 1 ;; esac
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) return 1 ;;
  esac
  printf '%s_%s\n' "$os" "$arch"
}

load_pin() {
  local platform=$1 pin extra
  pin=$(curl -fsSL "$base_url/pangolin.pin" | awk -v target="$platform" '
    $1 == target { print; count++ }
    END { exit count != 1 }
  ') || fail "the Pangolin pin for $platform is unavailable." "$retry"
  read -r _ pin_version pin_url pin_sha extra <<< "$pin"
  pin_version=${pin_version#v}
  local version_pattern='^[0-9]+([.][0-9]+)+$' digest_pattern='^[0-9a-f]{64}$'
  [[ $pin_version =~ $version_pattern && $pin_url == https://?* &&
     $pin_sha =~ $digest_pattern && -z $extra ]] ||
    fail "the Pangolin pin for $platform is invalid." 'Ask IT to check pangolin.pin.'
}

pangolin_version() {
  local out
  out=$("$1" version 2>/dev/null) || return
  printf '%s\n' "$out" | awk '
    /^[[:space:]]*v?[0-9]+([.][0-9]+)+[[:space:]]*$/ {
      gsub(/[[:space:]v]/, ""); print; found = 1; exit
    }
    match($0, /^([Pp]angolin[[:space:]]+)?[Vv]ersion:?[[:space:]]+v?[0-9]+([.][0-9]+)+[[:space:]]*$/) {
      sub(/^([Pp]angolin[[:space:]]+)?[Vv]ersion:?[[:space:]]+v?/, "")
      sub(/[[:space:]]+$/, "")
      labelled = $0
    }
    match($0, /current:[[:space:]]*v?[0-9]+([.][0-9]+)+/) {
      current = substr($0, RSTART, RLENGTH)
      sub(/^current:[[:space:]]*v?/, "", current)
    }
    END {
      if (!found && current != "") print current
      else if (!found && labelled != "") print labelled
      else if (!found) exit 1
    }
  '
}

version_older() {
  # Compare the numeric components, treating absent components as zero.
  awk -v have="$1" -v want="$2" 'BEGIN {
    have_count = split(have, h, /[.]/)
    want_count = split(want, w, /[.]/)
    for (i = 1; i <= have_count || i <= want_count; i++) {
      if ((h[i] + 0) != (w[i] + 0)) exit !((h[i] + 0) < (w[i] + 0))
    }
    exit 1
  }'
}

download() {
  tmp_file=$(mktemp "$bin_dir/.$2.XXXXXX") ||
    fail 'a download file could not be created.' "Check that you can write to $bin_dir, then rerun the installer."
  curl -fsSL "$1" -o "$tmp_file" && [[ -s $tmp_file ]] ||
    fail "$2 could not be downloaded." "$retry"
}

save_download() {
  [[ ! -d $bin_dir/$1 ]] && chmod 755 "$tmp_file" && mv -f -- "$tmp_file" "$bin_dir/$1" ||
    fail "$1 could not be installed." "Check that you can write to $bin_dir, then rerun the installer."
  tmp_file=
}

pangolin_digest() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1"
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 < "$1"
  else return 1
  fi
}

install_pangolin() {
  local active digest
  active=$(command -v pangolin || true)
  if pangolin_meets_pin "$active" ||
     { [[ $active != "$bin_dir/pangolin" ]] && pangolin_meets_pin "$bin_dir/pangolin"; }; then return; fi
  download "$pin_url" pangolin
  digest=$(pangolin_digest "$tmp_file") ||
    fail 'the Pangolin SHA-256 could not be checked.' 'Install sha256sum or shasum, then rerun the installer.'
  [[ ${digest%% *} == "$pin_sha" ]] ||
    fail 'VENDOR BYTES CHANGED — refusing Pangolin.' 'Ask IT to verify the Pangolin release against pangolin.pin.'
  save_download pangolin
}

pangolin_meets_pin() {
  local installed
  [[ -f $1 && -x $1 ]] || return 1
  installed=$(pangolin_version "$1") ||
    fail 'the installed Pangolin version could not be read.' 'Run pangolin version and ask IT for help.'
  if version_older "$installed" "$pin_version"; then return 1; fi
  printf 'Pangolin %s is already installed.\n' "$installed"
}

login_shell() {
  local shell_path=${CCP_LOGIN_SHELL:-} user
  user=$(id -un 2>/dev/null || true)
  if [[ -z $shell_path ]] && command -v getent >/dev/null 2>&1; then
    shell_path=$(getent passwd "$user" 2>/dev/null | cut -d: -f7 || true)
  fi
  if [[ -z $shell_path ]] && command -v dscl >/dev/null 2>&1; then
    shell_path=$(dscl . -read "/Users/$user" UserShell 2>/dev/null | awk '{print $2}' || true)
  fi
  printf '%s' "${shell_path:-${SHELL:-}}"
}

shell_sees_bin() {
  local path_without_bin out
  path_without_bin=$(printf '%s\n' "$PATH" | tr ':' '\n' | grep -Fxv "$bin_dir" | paste -sd ':' -)
  # The PATH expression is evaluated by the other shell.
  # shellcheck disable=SC2016
  case "$shell_name" in
    fish) out=$(PATH="$path_without_bin" "$shell_path" -l -c 'printf "%s\n" $PATH' </dev/null 2>/dev/null) || return 1 ;;
    *) out=$(PATH="$path_without_bin" "$shell_path" "$@" -c 'printf "%s\n" "$PATH"' </dev/null 2>/dev/null) || return 1
       out=$(tr ':' '\n' <<< "$out") ;;
  esac
  grep -Fxq "$bin_dir" <<< "$out"
}

append_path() {
  local file=$1
  if [[ -f $file ]] && grep -Fq '# added by install-ccp' "$file"; then return; fi
  # shellcheck disable=SC2016
  printf '\n%s\n' 'export PATH="$HOME/.local/bin:$PATH"  # added by install-ccp' >> "$file" ||
    fail 'your terminal settings could not be updated.' "Check that you can write to $file, then rerun the installer."
}

configure_bash_path() {
  local file
  shell_sees_bin -i || append_path "$HOME/.bashrc"
  shell_sees_bin -il && return
  for file in "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile"; do
    if [[ -f $file ]]; then append_path "$file"; return; fi
  done
  append_path "$HOME/.bash_profile"
}

configure_fish_path() {
  local file="${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d/ccp.fish"
  # shellcheck disable=SC2016
  local contents='# added by install-ccp
if not contains -- "$HOME/.local/bin" $PATH
    set -gx PATH "$HOME/.local/bin" $PATH
end'
  if [[ -f $file && $(cat "$file") == "$contents" ]]; then return; fi
  { mkdir -p "${file%/*}" && printf '%s\n' "$contents" > "$file"; } ||
    fail 'your terminal settings could not be updated.' "Check that you can write to $file, then rerun the installer."
}

configure_path() {
  local shell_path shell_name
  shell_path=$(login_shell)
  shell_name=${shell_path##*/}
  case "$shell_name" in
    bash) configure_bash_path ;;
    zsh) shell_sees_bin -il || append_path "${ZDOTDIR:-$HOME}/.zshrc" ;;
    fish) shell_sees_bin -l || configure_fish_path ;;
    *) append_path "$HOME/.profile"; return ;;
  esac
  if ! shell_sees_bin -il || { [[ $shell_name == bash ]] && ! shell_sees_bin -i; }; then
    fail "your login shell ($shell_name) does not see $bin_dir on PATH." "Add $bin_dir to PATH in the file $shell_name reads, then rerun the installer."
  fi
}

signin_if_interactive() {
  [[ ${CCP_INSTALL_SKIP_SIGNIN:-0} != 1 ]] || return 0
  if (exec </dev/tty >/dev/tty) 2>/dev/null && "$bin_dir/ccp" signin </dev/tty; then
    return 0
  fi
  printf '%s\n' 'Next: run ccp signin in a terminal.'
}

main() {
  local os platform curl_hint bin_dir pin_version pin_url pin_sha
  local retry='Check your internet connection, then rerun the installer.'
  printf '%s\n' '==> Step 1/5: checking curl ...'
  os=$(uname -s)
  case "$os" in Darwin) curl_hint='brew install curl' ;; *) curl_hint='sudo apt-get install curl' ;; esac
  command -v curl >/dev/null 2>&1 || fail 'curl is missing.' "Run $curl_hint, then rerun the installer."
  [[ -n ${HOME:-} ]] || fail 'your home folder is not set.' 'Set HOME to your home folder and rerun the installer.'
  platform=$(pin_platform "$os") || fail 'this system is unsupported.' 'Use macOS or WSL/Linux on amd64 or arm64.'
  bin_dir="$HOME/.local/bin"
  mkdir -p "$bin_dir" || fail 'your bin folder could not be created.' "Check that you can write to $HOME, then rerun the installer."

  printf '%s\n' '==> Step 2/5: checking the pinned Pangolin CLI ...'
  load_pin "$platform"
  install_pangolin

  printf '%s\n' '==> Step 3/5: installing ccp and ws ...'
  download "$base_url/ccp" ccp
  save_download ccp
  [[ ! -d $bin_dir/ws || -L $bin_dir/ws ]] && ln -sfn ccp "$bin_dir/ws" ||
    fail 'the ws link could not be created.' "Check that you can write to $bin_dir, then rerun the installer."

  printf '%s\n' '==> Step 4/5: making ccp and ws available in your terminal ...'
  configure_path
  export PATH="$bin_dir:$PATH"
  printf 'Installed ccp and ws in %s. Open a new terminal to use them.\n' "$bin_dir"

  printf '%s\n' '==> Step 5/5: signing in to your workspace ...'
  signin_if_interactive
}

main
