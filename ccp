#!/usr/bin/env bash
# ccp — thin client for an employee's CCP workspace.
set -euo pipefail

CCP_CLIENT_VERSION="0.2.0"

usage() {
  cat <<'USAGE'
usage: ccp <command>

commands:
  version            print the client version
  help               print this text
  signin             find and save your workspace through company sign-in
  update             install the published client update
  ws                 print the desktop URL and open the work session
  work               open the work session and reattach after a transport failure
  new <name>         open or create a named work session
  shell              open a login shell without tmux
  browser [--print]  open or print the workspace browser URL
  shot [file]        upload a file or clipboard PNG and copy its remote path
  sessions [filters]     list recent Claude and Codex sessions
  find <term> [filters]  search session titles, projects, and IDs
  resume <id>            resume one saved session by its exact ID

Session filters: --runtime claude|codex, --project <substring>,
--since YYYY-MM-DD, --until YYYY-MM-DD.

While ws, work, new, shell or resume holds a terminal session, each new
clipboard image is uploaded and the clipboard becomes its remote path, so
Ctrl+V in Claude pastes it. Turn it off with --no-auto-shot or
CCP_AUTO_SHOT=0; CCP_AUTO_SHOT=1 forces it on without a terminal.
CCP_AUTO_SHOT_INTERVAL is the clipboard check interval (default 1 second).

CCP_HOST and CCP_OWNER override host= and owner= in the config file.
The config path is CCP_CONFIG, or $XDG_CONFIG_HOME/ccp/config
(default $HOME/.config/ccp/config). Set CCP_TRANSPORT to pangolin or ssh.
Pangolin is preferred when installed. CCP_SSH or CCP_SCP selects SSH by default.
CCP_RETRY_MAX and CCP_RETRY_SLEEP default to 5 attempts and 2 seconds.
USAGE
}

load_config() {
  local config=$config_path line
  host='' owner=''
  if [[ -f $config && -r $config ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      case "$line" in
        host=*) host="${line#host=}" ;;
        owner=*) owner="${line#owner=}" ;;
      esac
    done < "$config"
  fi
  host="${CCP_HOST:-$host}"
  owner="${CCP_OWNER:-$owner}"
}

require_host() {
  ensure_workspace || return
  if [[ -z $host ]]; then
    printf 'ccp: missing SSH host, set CCP_HOST or host= in the config\n' >&2
    return 78
  fi
  if ! valid_host "$host"; then
    printf 'ccp: invalid SSH host alias\n' >&2
    return 78
  fi
}

valid_host() {
  case "$1" in
    ''|-*|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-]*) return 1 ;;
  esac
}

valid_owner() {
  case "$1" in
    ''|*[!abcdefghijklmnopqrstuvwxyz0123456789-]*) return 1 ;;
  esac
}

platform() {
  if [[ $(uname -s) == Darwin ]]; then
    printf 'mac\n'
  else
    case "$(uname -r)" in
      *[Mm]icrosoft*|*[Ww][Ss][Ll]*) printf 'wsl\n' ;;
      *) printf 'linux\n' ;;
    esac
  fi
}

has_tool() { command -v "$1" >/dev/null 2>&1; }

pangolin_logged_in() {
  local status
  status=$("$pangolin" auth status) &&
    grep -Fq 'Status: logged in' <<< "$status"
}

pangolin_signin() {
  pangolin_logged_in && return 0
  printf 'ccp: opening a browser sign-in to Pangolin\n' >&2
  "$pangolin" login "${CCP_PANGOLIN_SERVER:-pangolin.fiszu.com}" --org-id "${CCP_PANGOLIN_ORG:-esc}" >&2 || :
  pangolin_logged_in && return 0
  printf 'ccp: Pangolin sign-in is required before connecting\n' >&2
  return 77
}

prepare_transport() {
  [[ -z $transport ]] || return 0
  local selected=${CCP_TRANSPORT:-}
  if [[ -z $selected ]]; then
    selected=ssh
    if [[ ! ${CCP_SSH+x} && ! ${CCP_SCP+x} ]] && has_tool "$pangolin"; then
      selected=pangolin
    fi
  fi
  case "$selected" in
    pangolin)
      if ! has_tool "$pangolin"; then
        printf 'ccp: Pangolin is required; install the Pangolin CLI and try again\n' >&2
        return 69
      fi
      pangolin_signin || return ;;
    ssh) ;;
    *) printf 'ccp: CCP_TRANSPORT must be pangolin or ssh\n' >&2; return 78 ;;
  esac
  transport=$selected
}

run_ssh() {
  prepare_transport || return
  if [[ $transport == ssh ]]; then
    "${CCP_SSH:-ssh}" "$@"
  elif [[ $1 == -t ]]; then
    "$pangolin" ssh "$2" -t "${@:3}"
  else
    "$pangolin" ssh "$@"
  fi
}

run_scp() {
  prepare_transport || return
  if [[ $transport == pangolin ]]; then
    "$pangolin" scp "$@"
  else
    "${CCP_SCP:-scp}" "$@"
  fi
}

cmd_update() (
  [[ $# == 0 ]] || usage_error
  require_curl
  local installer base="${CCP_INSTALL_BASE_URL:-https://raw.githubusercontent.com/eMobility-Innovations/ccp-bootstrap/main}"
  installer=$(mktemp "${TMPDIR:-/tmp}/ccp-install.XXXXXXXX")
  trap 'rm -f -- "$installer"' EXIT
  curl -q -fsSLo "$installer" "${base%/}/install-ccp.sh"
  CCP_INSTALL_SKIP_SIGNIN=1 bash "$installer"
)

require_curl() {
  if ! has_tool curl; then
    printf 'ccp: curl is required; install curl and try again\n' >&2
    return 69
  fi
}

# Keep SSH in the foreground with its original stdin for the interactive tty.
# Drain tee before examining the log so even the last stderr line is available.
ssh_with_log() {
  local directory=$1 command=$2 tee_pid status=0
  tee "$directory/stderr" < "$directory/stream" >&2 &
  tee_pid=$!
  LC_ALL=C run_ssh -t "$host" "$command" 2> "$directory/stream" || status=$?
  wait "$tee_pid"
  if [[ $status == 255 ]] &&
      grep -Eq 'Permission denied|Too many authentication failures' "$directory/stderr"; then
    printf 'ccp: SSH authentication denied\n' >&2
    return 77
  fi
  return "$status"
}

cmd_work() (
  require_host
  local max="${CCP_RETRY_MAX:-5}" delay="${CCP_RETRY_SLEEP:-2}"
  local attempt=1 status directory command='tmux new-session -A -s work'
  if ! [[ $max =~ ^[1-9][0-9]*$ && $max -gt 0 ]] ||
      ! [[ $delay =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    printf 'ccp: invalid retry settings\n' >&2
    return 78
  fi
  directory=$(mktemp -d "${TMPDIR:-/tmp}/ccp-work.XXXXXXXX")
  trap 'stop_auto_shot; rm -rf -- "$directory"' EXIT
  start_auto_shot
  mkfifo "$directory/stream"
  while :; do
    status=0
    ssh_with_log "$directory" "$command" || status=$?
    [[ $status == 255 ]] || return "$status"
    [[ $attempt -lt $max ]] || break
    sleep "$delay"
    attempt=$((attempt + 1))
    command='tmux attach-session -t =work'
  done
  printf 'ccp: SSH transport failed after %s attempts\n' "$attempt" >&2
  return 75
)

cmd_ws() {
  [[ $# == 0 ]] || usage_error
  require_host
  if ! valid_owner "$owner"; then
    printf 'ccp: invalid or missing workspace owner\n' >&2
    return 65
  fi
  printf 'Desktop: https://ws-%s.fiszu.com\n' "$owner"
  cmd_work
}

usage_error() {
  usage >&2
  return 64
}

cmd_new() {
  [[ $# == 1 ]] || usage_error
  case "$1" in
    ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-]*) usage_error ;;
  esac
  require_host
  with_auto_shot run_ssh -t "$host" "tmux new-session -A -s $1"
}

cmd_shell() {
  require_host
  with_auto_shot run_ssh -t "$host" 'WORKSPACE_NO_TMUX=1 exec "${SHELL:-bash}" -l'
}

session_text() {
  local LC_ALL=C allowed='^[a-zA-Z0-9 _./~@:+-]+$'
  [[ $1 =~ $allowed ]]
}

session_filter() {
  local LC_ALL=C date_format='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  case "$1" in
    --runtime) [[ $2 == claude || $2 == codex ]] ;;
    --project) session_text "$2" ;;
    --since|--until) [[ $2 =~ $date_format ]] ;;
    *) return 1 ;;
  esac
}

session_query() {
  local remote=$1
  shift
  while [[ $# -gt 0 ]]; do
    [[ $# -ge 2 ]] && session_filter "$1" "$2" || usage_error
    remote="$remote '$1' '$2'"
    shift 2
  done
  require_host
  run_ssh "$host" "$remote"
}

cmd_sessions() { session_query 'ccp-sessions list' "$@"; }

cmd_find() {
  [[ $# -ge 1 ]] && session_text "$1" || usage_error
  local term=$1
  shift
  session_query "ccp-sessions find '$term'" "$@"
}

cmd_resume() {
  local LC_ALL=C id_format='^[A-Za-z0-9][A-Za-z0-9-]{0,127}$' status=0
  [[ $# == 1 && $1 =~ $id_format ]] || usage_error
  require_host
  with_auto_shot run_ssh -t "$host" "ccp-sessions resume '$1'" || status=$?
  if [[ $status == 255 ]]; then
    printf 'ccp: SSH transport failed; not retried\n' >&2
    return 75
  fi
  return "$status"
}

open_browser() {
  local url=$1
  case "$(platform)" in
    mac) if has_tool open; then open "$url"; return; fi ;;
    wsl)
      if has_tool wslview; then wslview "$url"; return; fi
      if has_tool cmd.exe; then cmd.exe /c start "" "$url"; return; fi ;;
  esac
  if has_tool xdg-open; then xdg-open "$url"; return; fi
  printf '%s\n' "$url"
  return 69
}

trim_space() {
  local value=$1
  value=${value#"${value%%[![:space:]]*}"}
  printf '%s' "${value%"${value##*[![:space:]]}"}"
}

# Walk JSON tokens so keys inside strings and nested objects cannot supply fields.
# Required values are unescaped strings and must appear exactly once at the top level.
json_field() {
  local LC_ALL=C rest=$1 key='"'"$2"'"' stack='' previous='{'
  local token value='' found=0
  local lex='^[[:space:]]*("([^"\\[:cntrl:]]|\\.)*"|[][{}:,]|-?[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?|true|false|null)'
  local field='^[[:space:]]*:[[:space:]]*("[^"\\[:cntrl:]]*")[[:space:]]*[,}]'
  rest=$(trim_space "$rest")
  [[ $rest == \{* ]] || return 1
  while [[ -n $rest && $rest =~ $lex ]]; do
    token=${BASH_REMATCH[1]}
    rest=${rest#"${BASH_REMATCH[0]}"}
    if [[ $stack == '{' && $token == "$key" && $previous == [\{,] ]]; then
      [[ $found == 0 && $rest =~ $field ]] || return 1
      value=${BASH_REMATCH[1]} found=1
    fi
    case "$token" in
      '{'|'[') stack="$token$stack" ;;
      '}') [[ $stack == '{'* ]] || return 1; stack=${stack#?} ;;
      ']') [[ $stack == '['* ]] || return 1; stack=${stack#?} ;;
    esac
    [[ -n $stack || -z $rest ]] || return 1
    previous=$token
  done
  [[ -z $rest ]] || return 1
  [[ -z $stack ]] || return 2
  [[ -n $2 ]] || return 0
  [[ $found == 1 ]] || return 1
  printf '%s\n' "$value" | sed 's/^"//; s/"$//'
}

lookup_workspace() {
  local token=$1 response status curl_status=0
  if ! [[ $token =~ ^[abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._~+/-]+=*$ ]]; then
    printf 'ccp: invalid CLI session token\n' >&2
    return 77
  fi
  response=$(printf 'Authorization: Bearer %s\n' "$token" |
    curl -q -fsS --max-time 20 -H @- -w $'\n%{http_code}' "$monitor_url/api/v1/workspaces/me" 2>/dev/null) ||
    curl_status=$?
  status=${response##*$'\n'}
  case "$status" in
    200) if [[ $curl_status == 0 ]]; then mapping=${response%$'\n'*}; return; fi ;;
    401|403) return 77 ;;
    404) printf 'ccp: no workspace is registered for you; ask IT\n' >&2; return 69 ;;
  esac
  printf 'ccp: could not look up your workspace; check your connection and try again\n' >&2
  return 69
}

read_paste() {
  local paste line status
  IFS= read -rs paste || return 77
  paste=$(trim_space "$paste")
  if [[ $paste != \{* ]]; then
    printf '%s' "$paste"
    return
  fi
  while :; do
    status=0
    json_field "$paste" '' || status=$?
    [[ $status != 0 ]] || break
    [[ $status == 2 ]] || return 77
    IFS= read -rs line || return 77
    paste="$paste"$'\n'"$(trim_space "$line")"
  done
  json_field "$paste" token || return 77
}

read_browser_token() {
  if [[ ! -t 0 ]]; then
    printf 'ccp: a terminal is required for company sign-in\n' >&2
    return 77
  fi
  open_browser "$monitor_url/api/auth/cli-session" >&2 || :
  printf 'Sign in with company SSO and paste the page or token here.\n' >&2
  if ! read_paste; then
    printf 'ccp: no usable CLI session token was pasted\n' >&2
    return 77
  fi
}

save_mapping() (
  local alias=$1 short_owner=$2 temporary
  [[ ! -d $config_path ]] || return 1
  mkdir -p -- "$(dirname -- "$config_path")" || return
  temporary=$(mktemp "$config_path.XXXXXXXX") || return
  trap 'rm -f -- "$temporary"' EXIT
  chmod 600 "$temporary" || return
  if [[ -e $config_path ]]; then
    LC_ALL=C awk '!/^(host|owner)=/' "$config_path" > "$temporary" || return
  fi
  printf 'host=%s\nowner=%s\n' "$alias" "$short_owner" >> "$temporary" || return
  mv -f -- "$temporary" "$config_path"
)

resolve_workspace() {
  local token='' status=77
  if [[ -r $session_file && -f $session_file ]]; then
    token=$(trim_space "$(<"$session_file")")
    if [[ -n $token ]]; then
      status=0
      lookup_workspace "$token" || status=$?
    fi
  fi
  [[ $status == 77 ]] || return "$status"
  token=$(read_browser_token) || return
  status=0
  lookup_workspace "$token" || status=$?
  if [[ $status == 77 ]]; then
    printf 'ccp: company sign-in rejected the CLI session token\n' >&2
  fi
  return "$status"
}

# The workspace short name. `owner` comes from the registry row and ALWAYS wins; only an
# answer without it falls back to `username` (the raw directory login) lowercased, with '.'
# and '_' turned into '-'.
mapping_owner() {
  local username
  if [[ $1 == *'"owner"'* ]]; then
    json_field "$1" owner
    return
  fi
  username=$(json_field "$1" username) || return 1
  case "$username" in
    ''|[-._]*|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) return 1 ;;
  esac
  printf '%s\n' "$username" | LC_ALL=C tr 'A-Z._' 'a-z--'
}

# The desktop URL is the server's (ws-<owner> or a provisioned new name), never derived here
# when given; it must be exactly https://ws-<label>.fiszu.com. Absent, it is ws-<owner>.
mapping_desktop() {
  local desktop label
  if desktop=$(json_field "$1" desktop_url); then
    [[ $desktop == https://ws-*.fiszu.com ]] || return 1
    label=${desktop#https://ws-}; label=${label%.fiszu.com}
    valid_owner "$label" || return 1
  elif [[ $1 == *'"desktop_url"'* ]]; then
    return 1
  else
    desktop="https://ws-$2.fiszu.com"
  fi
  printf '%s\n' "$desktop"
}

cmd_signin() {
  [[ $# == 0 ]] || usage_error
  # Keep credentials out of shell traces, including when bash was started with -x.
  set +x
  require_curl || return
  local mapping alias short_owner desktop
  resolve_workspace || return
  if ! { alias=$(json_field "$mapping" alias) && valid_host "$alias" &&
      short_owner=$(mapping_owner "$mapping") && valid_owner "$short_owner" &&
      desktop=$(mapping_desktop "$mapping" "$short_owner"); }; then
    printf 'ccp: invalid workspace mapping; ask IT\n' >&2
    return 69
  fi
  if ! save_mapping "$alias" "$short_owner"; then
    printf 'ccp: could not save workspace configuration\n' >&2
    return 74
  fi
  printf 'Workspace: %s\nDesktop: %s\n' "$alias" "$desktop"
}

ensure_workspace() {
  [[ -z $host || -z $owner ]] || return 0
  [[ ! ${CCP_HOST+x} && ! ${CCP_OWNER+x} ]] || return 0
  # Legacy SSH overrides can still use their command-specific configuration.
  if [[ ( ${CCP_SSH+x} || ${CCP_SCP+x} ) && ! -t 0 && ! -f $session_file ]]; then
    return 0
  fi
  cmd_signin >/dev/null || return
  load_config
}

cmd_browser() {
  [[ $# == 0 || ( $# == 1 && $1 == --print ) ]] || usage_error
  ensure_workspace || return
  if ! valid_owner "$owner"; then
    printf 'ccp: invalid or missing owner, set CCP_OWNER or owner= in the config\n' >&2
    return 65
  fi
  local url="https://ws-$owner.fiszu.com"
  case $#:"${1:-}" in
    0:) open_browser "$url" ;;
    1:--print) printf '%s\n' "$url" ;;
    *) usage_error ;;
  esac
}

mac_clipboard_png() {
  if has_tool pngpaste; then pngpaste "$1"; return; fi
  osascript - "$1" <<'APPLESCRIPT'
on run argv
  set pngData to the clipboard as «class PNGf»
  set pngFile to open for access (POSIX file (item 1 of argv)) with write permission
  try
    set eof pngFile to 0
    write pngData to pngFile
  on error messageText number errorNumber
    close access pngFile
    error messageText number errorNumber
  end try
  close access pngFile
end run
APPLESCRIPT
}

windows_tool() {
  command -v "$1" && return
  local windows_dir
  windows_dir=$(wslpath -u 'C:\Windows') || return 1
  [[ -n $windows_dir && -x $windows_dir/$2 ]] || return 1
  printf '%s\n' "$windows_dir/$2"
}

wsl_clipboard_png() {
  local powershell windows_path
  if ! powershell=$(windows_tool powershell.exe System32/WindowsPowerShell/v1.0/powershell.exe); then
    printf 'ccp: powershell.exe is unavailable for WSL clipboard capture\n' >&2
    return 1
  fi
  windows_path=$(wslpath -w "$1") || return
  windows_path=${windows_path//\'/\'\'}
  "$powershell" -NoProfile -NonInteractive -STA -Command "
    Add-Type -AssemblyName System.Windows.Forms
    \$image = [System.Windows.Forms.Clipboard]::GetImage()
    if (\$null -ne \$image) {
      try { \$image.Save('$windows_path', [System.Drawing.Imaging.ImageFormat]::Png) }
      finally { \$image.Dispose() }
    }
  "
}

clipboard_png() {
  case "$(platform)" in
    mac) mac_clipboard_png "$1" 2>/dev/null ;;
    wsl) wsl_clipboard_png "$1" ;;
    linux)
      if has_tool wl-paste; then
        wl-paste --type image/png > "$1"
      else
        xclip -selection clipboard -t image/png -o > "$1"
      fi 2>/dev/null ;;
  esac
}

copy_path() {
  local current_platform clip
  current_platform=$(platform)
  if [[ $current_platform == wsl ]] &&
    clip=$(windows_tool clip.exe System32/clip.exe); then
    printf '%s' "$1" | "$clip"
  elif has_tool pbcopy; then printf '%s' "$1" | pbcopy
  elif has_tool wl-copy; then printf '%s' "$1" | wl-copy
  elif has_tool xclip; then printf '%s' "$1" | xclip -selection clipboard
  elif [[ $current_platform != wsl ]] && has_tool clip.exe; then printf '%s' "$1" | clip.exe
  else printf '%s\n' "$1"
  fi
}

# Upload one file under ~/uploads on the workspace and print its resolved remote path.
# With $2, the already resolved absolute uploads directory, it is one SCP and nothing more.
upload_file() {
  local file=$1 directory=${2:-} stamp destination remote_path
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  if [[ -n $directory ]]; then
    run_scp "$file" "$host:$directory/$stamp.png" || return
    printf '%s\n' "$directory/$stamp.png"
    return
  fi
  # The tilde belongs to the remote workspace, not the laptop.
  # shellcheck disable=SC2088
  destination="~/uploads/$stamp.png"
  # Explicit checks: the watcher calls this where errexit is off.
  run_ssh "$host" 'mkdir -p ~/uploads' || return
  run_scp "$file" "$host:$destination" || return
  remote_path=$(run_ssh "$host" "readlink -f $destination") || return
  if [[ -z $remote_path ]]; then
    printf 'ccp: could not resolve the uploaded path\n' >&2
    return 74
  fi
  printf '%s\n' "$remote_path"
}

# Create and resolve ~/uploads once, so each automatic upload is a single SCP.
uploads_directory() {
  local LC_ALL=C directory
  directory=$(run_ssh "$host" 'mkdir -p ~/uploads && readlink -f ~/uploads' 2> /dev/null) || return
  [[ $directory =~ ^/[A-Za-z0-9._/-]+$ ]] || return 1
  printf '%s\n' "$directory"
}

upload_shot() {
  local file=$1 remote_path bytes
  bytes=$(wc -c < "$file")
  remote_path=$(upload_file "$file") || return
  printf 'ccp: uploaded %d bytes to %s\n' "$bytes" "$remote_path" >&2
  copy_path "$remote_path"
}

# --- Automatic screenshot upload ------------------------------------------------------
# While an interactive session holds the terminal, one background watcher per local user
# uploads each NEW clipboard image and replaces the clipboard with its remote path.
# Cadence: the clipboard is checked every CCP_AUTO_SHOT_INTERVAL seconds (default 1). A paste
# follows a screenshot by the time it takes to focus the terminal, so one second keeps the
# path ready by then. A tick reads a change counter that a long-lived helper keeps current
# (macOS NSPasteboard.changeCount, Windows GetClipboardSequenceNumber) and starts no process;
# Linux asks wl-paste or xclip for the offered types. The image itself is read only after
# a change, and a content checksum stops the same image from being uploaded twice.

auto_shot_wanted() {
  case "${CCP_AUTO_SHOT:-}" in
    0) return 1 ;;
    1) return 0 ;;
  esac
  [[ -t 0 ]]
}

valid_interval() {
  [[ $1 =~ ^[0-9]+([.][0-9]+)?$ && ! $1 =~ ^0+([.]0+)?$ ]]
}

start_auto_shot() {
  auto_shot_pid=''
  auto_shot_wanted || return 0
  local interval="${CCP_AUTO_SHOT_INTERVAL:-1}"
  if ! valid_interval "$interval"; then
    printf 'ccp: invalid CCP_AUTO_SHOT_INTERVAL; automatic screenshots are off\n' >&2
    return 0
  fi
  # Sign in before forking so the watcher never opens a login of its own.
  prepare_transport || return
  shot_watch "$$" "${TMPDIR:-/tmp}/ccp-auto-shot-$(id -u).lock" "$interval" < /dev/null > /dev/null &
  auto_shot_pid=$!
}

stop_auto_shot() {
  [[ -n ${auto_shot_pid:-} ]] || return 0
  kill "$auto_shot_pid" 2> /dev/null || :
  wait "$auto_shot_pid" 2> /dev/null || :
  auto_shot_pid=''
}

with_auto_shot() (
  start_auto_shot
  trap stop_auto_shot EXIT
  "$@"
)

# One watcher per local user works at a time. The lock is a symlink naming the owning ccp
# process, created atomically; a later session's watcher waits and takes over once that
# process is gone. The owner is re-read every tick, so a lost takeover race stops at once.
shot_lock() {
  local lock=$1 parent=$2 owner_pid
  ln -s "$parent" "$lock" 2> /dev/null && return 0
  owner_pid=$(readlink "$lock" 2> /dev/null) || owner_pid=''
  [[ $owner_pid == "$parent" ]] && return 0
  if [[ $owner_pid =~ ^[0-9]+$ ]] && kill -0 "$owner_pid" 2> /dev/null; then
    return 1
  fi
  rm -f -- "$lock"
  ln -s "$parent" "$lock" 2> /dev/null
}

shot_unlock() {
  [[ $(readlink "$1" 2> /dev/null) == "$2" ]] || return 0
  rm -f -- "$1"
}

# Stop the change-count helper and remove the work directory. A helper also stops by itself
# once the directory is gone (a Windows process may outlive the kill), and its last write can
# land during the first removal, so that is retried once. Never wait on the helper here.
shot_cleanup() {
  # shellcheck disable=SC2046 # one PID per word
  kill $(jobs -p) 2> /dev/null || :
  rm -rf -- "$1" 2> /dev/null || :
  [[ ! -e $1 ]] || { sleep 0.2; rm -rf -- "$1" 2> /dev/null || :; }
}

mac_token_source() {
  osascript -l JavaScript - "$1" "$2" <<'JXA'
ObjC.import('AppKit');
function run(argv) {
  var dir = argv[0], file = argv[0] + '/token', pause = parseFloat(argv[1]);
  var files = $.NSFileManager.defaultManager, last = -1;
  while (files.fileExistsAtPath(dir)) {
    var count = $.NSPasteboard.generalPasteboard.changeCount;
    if (count !== last) {
      last = count;
      $(String(count)).writeToFileAtomicallyEncodingError(file, true, $.NSUTF8StringEncoding, null);
    }
    delay(pause);
  }
}
JXA
}

wsl_token_source() {
  local powershell windows_dir
  powershell=$(windows_tool powershell.exe System32/WindowsPowerShell/v1.0/powershell.exe) || return 1
  windows_dir=$(wslpath -w "$1") || return
  windows_dir=${windows_dir//\'/\'\'}
  "$powershell" -NoProfile -NonInteractive -Command "
    \$quote = [char]34
    Add-Type -Namespace Ccp -Name Clipboard -MemberDefinition ('[DllImport(' + \$quote + 'user32.dll' + \$quote + ')] public static extern uint GetClipboardSequenceNumber();')
    \$last = -1
    while (Test-Path -LiteralPath '$windows_dir') {
      \$count = [Ccp.Clipboard]::GetClipboardSequenceNumber()
      if (\$count -ne \$last) {
        \$last = \$count
        [IO.File]::WriteAllText('$windows_dir\\token', [string]\$count)
      }
      Start-Sleep -Milliseconds ([int]($2 * 1000))
    }
  "
}

linux_clipboard_types() {
  if has_tool wl-paste; then
    wl-paste --list-types
  else
    xclip -selection clipboard -t TARGETS -o
  fi 2> /dev/null
}

# Print the clipboard's change token. An empty token means "read the image now".
shot_token() {
  local types
  case "$1" in
    mac|wsl) cat "$2/token" 2> /dev/null || : ;;
    *)
      types=$(linux_clipboard_types) || types=''
      case "$types" in
        *image/png*) ;;
        *) printf 'types:%s\n' "$types" ;;
      esac ;;
  esac
}

shot_watch() {
  local parent=$1 lock=$2 interval=$3 os dir helper='' first=1 uploads=''
  local token last='' seen=' ' sum
  os=$(platform)
  dir=$(mktemp -d "${TMPDIR:-/tmp}/ccp-auto-shot.XXXXXXXX") || return
  trap 'shot_cleanup "$dir"; shot_unlock "$lock" "$parent"; exit 0' TERM HUP INT
  while kill -0 "$parent" 2> /dev/null; do
    if shot_lock "$lock" "$parent"; then
      if [[ $os != linux ]] && { [[ -z $helper ]] || ! kill -0 "$helper" 2> /dev/null; }; then
        "${os}_token_source" "$dir" "$interval" > /dev/null 2>&1 &
        helper=$!
      fi
      # Resolved after the baseline read, so a slow connection cannot delay the baseline.
      [[ -n $uploads || $first == 1 ]] || uploads=$(uploads_directory) || uploads=''
      token=$(shot_token "$os" "$dir")
      if [[ -z $token || $token != "$last" ]]; then
        last=$token
        sum=$(shot_checksum "$dir/clip.png") || sum=''
        case "$seen" in
          *" $sum "*) ;;
          *)
            if [[ -n $sum ]]; then
              if [[ $first == 1 ]]; then
                seen="$seen$sum "
              elif shot_send "$os" "$dir" "$uploads"; then
                seen="$seen$sum "
              fi
            fi ;;
        esac
      fi
      first=0
    else
      # Another session's watcher works; take a fresh baseline if this one takes over.
      first=1 last=''
    fi
    sleep "$interval" &
    wait $! || :
  done
  shot_cleanup "$dir"
  shot_unlock "$lock" "$parent"
}

# Capture the clipboard image to $1 and print its checksum; fail when there is none.
shot_checksum() {
  local sum
  rm -f -- "$1"
  clipboard_png "$1" > /dev/null 2>&1 || :
  [[ -s $1 ]] || return 1
  sum=$(cksum < "$1") || return
  printf '%s\n' "${sum// /-}"
}

shot_send() {
  local os=$1 dir=$2 uploads=$3 before after remote_path
  before=$(shot_token "$os" "$dir")
  if ! remote_path=$(upload_file "$dir/clip.png" "$uploads" 2> /dev/null); then
    printf '\r\nccp: screenshot upload failed; run ccp shot to retry\r\n' >&2
    return 1
  fi
  after=$(shot_token "$os" "$dir")
  # Something new was copied during the upload: leave it, and only name the path.
  if [[ $os == linux || $before == "$after" ]]; then
    copy_path "$remote_path" > /dev/null
    printf '\r\nccp: screenshot uploaded, Ctrl+V pastes %s\r\n' "$remote_path" >&2
  else
    printf '\r\nccp: screenshot uploaded to %s\r\n' "$remote_path" >&2
  fi
}

cmd_shot() (
  local file
  case $# in
    0)
      file=$(mktemp "${TMPDIR:-/tmp}/ccp-shot.XXXXXXXX")
      trap 'rm -f -- "$file"' EXIT
      if ! clipboard_png "$file" >/dev/null || [[ ! -s $file ]]; then
        printf 'ccp: no image on the clipboard\n' >&2
        return 66
      fi ;;
    1)
      file=$1
      if [[ ! -f $file || ! -r $file || ! -s $file ]]; then
        printf 'ccp: missing, unreadable or empty file: %s\n' "$file" >&2
        return 66
      fi
      # SCP treats a leading dash as an option and a colon before a slash as a host.
      case "$file" in /*|./*|../*) ;; -*|*:*) file="./$file" ;; esac ;;
    *) usage_error ;;
  esac
  require_host
  upload_shot "$file"
)

main() {
  local config_path="${CCP_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/ccp/config}"
  local session_file="${CCP_CLI_SESSION_FILE:-$HOME/.config/claude-policy/cli-session}"
  local monitor_url="${CCP_MONITOR_URL:-https://claude.fiszu.com}"
  local transport='' pangolin="${CCP_PANGOLIN:-pangolin}" auto_shot_pid=''
  monitor_url=${monitor_url%/}
  if [[ ${0##*/} == ws ]]; then
    set -- ws "$@"
  fi
  case "${1:-help}" in
    version|--version|-V) printf 'ccp-client %s\n' "$CCP_CLIENT_VERSION" ;;
    help|--help|-h) usage ;;
    update) cmd_update "${@:2}" ;;
    signin) cmd_signin "${@:2}" ;;
    ws|work|new|shell|resume)
      local command=$1 argument
      local -a arguments=()
      shift
      for argument in "$@"; do
        if [[ $argument == --no-auto-shot ]]; then
          CCP_AUTO_SHOT=0
        else
          arguments+=("$argument")
        fi
      done
      load_config
      "cmd_$command" ${arguments[@]+"${arguments[@]}"} ;;
    browser|shot|sessions|find)
      local command=$1
      shift
      load_config
      "cmd_$command" "$@" ;;
    *) printf 'ccp: unknown command: %s\n' "$1" >&2; usage >&2; return 64 ;;
  esac
}

main "$@"
