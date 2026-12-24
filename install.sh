#!/usr/bin/env bash
#
# Zuli installer for Raspberry Pi and other systemd Linux machines.
#
#   curl -fsSL https://raw.githubusercontent.com/lsanwick/zuli-go/main/install.sh | bash
#
# Asks everything first, then installs zuliserver (web app + API), zulictl and,
# if you want it, the Matter bridge. Run it again to upgrade or change your
# choices. Options: ... | bash -s -- --help
#
# Layout:
#   /opt/zuli                                binaries, Matter bridge, private Node.js
#   /etc/systemd/system/zuliserver.service   flags and Environment= lines survive upgrades
#   /etc/systemd/system/zuli-matter.service
#   ~/.config/zuli-go, ~/.zuli-matter        plugs, schedules, pairings (never deleted)

# Everything lives in functions and main runs on the last line, so a download
# that is cut short executes nothing.

set -uo pipefail

REPO_URL="${ZULI_REPO_URL:-https://github.com/lsanwick/zuli-go}"
API_URL="${ZULI_API_URL:-https://api.github.com/repos/lsanwick/zuli-go}"
PREFIX=/opt/zuli
UNIT_DIR=/etc/systemd/system
SERVER_UNIT=$UNIT_DIR/zuliserver.service
MATTER_UNIT=$UNIT_DIR/zuli-matter.service
MARK="Managed by the zuli-go installer"
NODE_SERIES=22
NODE_MIN_RUN=20.19.0   # matter/package.json engines
NODE_MIN_BUILD=22.12.0 # Vite
GO_MIN=1.24.2          # go.mod
PNPM_MAJOR=10

# Options (empty = ask or detect)
OPT_YES=0 OPT_HOMEKIT="" OPT_MATTER="" OPT_AUTOSTART="" OPT_PORT="" OPT_VERSION=""
OPT_SOURCE=0 OPT_REF=main OPT_REINSTALL=0 OPT_UNINSTALL=0

# Runtime state
WORK="" LOG="" CHILD="" KEEPALIVE="" INTERACTIVE=0 FANCY=0 PROMPTING=0 CHANGED=0

# ── Look and feel ────────────────────────────────────────────────────────────

setup_ui() {
  [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && FANCY=1
  if [ "$OPT_YES" = 0 ] && [ -t 1 ] && { exec 3</dev/tty; } 2>/dev/null; then
    INTERACTIVE=1
  fi

  R="" B="" D="" GRN="" RED="" YLW="" ACC=""
  G=("" "" "" "" "" "")
  if [ "$FANCY" = 1 ] && [ -z "${NO_COLOR:-}" ]; then
    R=$'\033[0m' B=$'\033[1m' D=$'\033[2m'
    GRN=$'\033[32m' RED=$'\033[31m' YLW=$'\033[33m' ACC=$'\033[33m'
    case "${TERM:-}${COLORTERM:-}" in
      *256color*|*truecolor*|*24bit*|*kitty*|*ghostty*|*alacritty*)
        ACC=$'\033[38;5;214m' GRN=$'\033[38;5;78m' RED=$'\033[38;5;203m'
        local i=0 c
        for c in 227 221 215 209 203 204; do G[i]=$'\033[38;5;'"${c}m"; i=$((i + 1)); done ;;
    esac
  fi

  # The Linux text console (a Pi on HDMI) has no glyphs for the nice symbols.
  if [ "${TERM:-dumb}" = linux ] || [ "$FANCY" = 0 ]; then
    UNICODE=0
    S_ASK="?" S_SEC="*" S_OK="+" S_BAD="x" S_WARN="!" S_BAR="|" S_ON="(*)" S_OFF="( )" S_CK="[x]" S_UN="[ ]"
    S_PTR=">" S_FULL="#" S_EMPTY="." S_DOT="-" S_TL="+" S_BL="+" S_TR="+" S_BR="+" S_H="-" S_V="|"
    SPIN=("|" "/" "-" "\\")
  else
    UNICODE=1
    S_ASK="◆" S_SEC="◆" S_OK="✓" S_BAD="✗" S_WARN="▲" S_BAR="│" S_ON="●" S_OFF="○" S_CK="◼" S_UN="◻"
    S_PTR="❯" S_FULL="━" S_EMPTY="─" S_DOT="·" S_TL="╭" S_BL="╰" S_TR="╮" S_BR="╯" S_H="─" S_V="│"
    SPIN=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
  fi
}

columns() {
  local c=""
  [ "$FANCY" = 1 ] && c=$( (stty size </dev/tty | cut -d' ' -f2) 2>/dev/null)
  case "$c" in ''|0|*[!0-9]*) c=80 ;; esac
  echo "$c"
}

banner() {
  echo
  if [ "$UNICODE" = 1 ]; then
    local art=(
      "███████╗██╗   ██╗██╗     ██╗"
      "╚══███╔╝██║   ██║██║     ██║"
      "  ███╔╝ ██║   ██║██║     ██║"
      " ███╔╝  ██║   ██║██║     ██║"
      "███████╗╚██████╔╝███████╗██║"
      "╚══════╝ ╚═════╝ ╚══════╝╚═╝") i
    for i in 0 1 2 3 4 5; do
      printf '  %s%s%s\n' "${G[$i]}" "${art[$i]}" "$R"
      [ "$FANCY" = 1 ] && sleep 0.04
    done
  else
    printf '  %sZ U L I%s\n' "$B$ACC" "$R"
  fi
  printf '\n  %sYour smart plugs, back under your control.%s\n' "$B" "$R"
  printf '  %s%s%s\n' "$D" "$REPO_URL" "$R"
}

section() { printf '\n%s%s%s %s%s%s\n%s%s%s\n' "$ACC" "$S_SEC" "$R" "$B" "$1" "$R" "$D" "$S_BAR" "$R"; }
line()    { printf '%s%s%s  %s\n' "$D" "$S_BAR" "$R" "${1:-}"; }
note()    { line "$D$1$R"; }
ok()      { printf '%s%s%s  %s%s%s\n' "$GRN" "$S_OK" "$R" "$1" "${2:+  $D$2$R}" ""; }
warn()    { printf '%s%s%s  %s\n' "$YLW" "$S_WARN" "$R" "$1"; }

die() {
  printf '\n%s%s  %s%s\n' "$RED" "$S_BAD" "$1" "$R" >&2
  shift
  local l
  for l in "$@"; do printf '   %s\n' "$l" >&2; done
  echo >&2
  exit 1
}

# ── Prompts ──────────────────────────────────────────────────────────────────

# Autowrap is off while a prompt or spinner redraws, so a narrow terminal
# clips long lines instead of smearing them.
prompt_on()  { PROMPTING=1; printf '\033[?25l\033[?7l'; }
prompt_off() { PROMPTING=0; printf '\033[?25h\033[?7h'; }

read_key() {
  local k="" rest=""
  IFS= read -rsn1 k <&3 || { KEY=quit; return; }
  if [ "$k" = $'\033' ]; then
    IFS= read -rsn2 -t 0.1 rest <&3 || true
    case "$rest" in
      '[A'|OA) KEY=up ;; '[B'|OB) KEY=down ;; '[C'|OC) KEY=right ;; '[D'|OD) KEY=left ;; *) KEY=other ;;
    esac
    return
  fi
  case "$k" in
    '') KEY=enter ;; ' ') KEY=space ;; $'\t') KEY=right ;;
    k) KEY=up ;; j) KEY=down ;; h) KEY=left ;; l) KEY=right ;;
    y|Y) KEY=yes ;; n|N) KEY=no ;; *) KEY=other ;;
  esac
}

# confirm QUESTION DEFAULT(1|0) [HINT...]; succeeds for yes.
confirm() {
  local q=$1 v=$2 h; shift 2
  printf '\n%s%s%s %s%s%s\n' "$ACC" "$S_ASK" "$R" "$B" "$q" "$R"
  for h in "$@"; do note "$h"; done
  if [ "$INTERACTIVE" = 0 ]; then
    if [ "$v" = 1 ]; then line "Yes"; else line "No"; fi
    [ "$v" = 1 ]; return
  fi
  prompt_on
  while :; do
    if [ "$v" = 1 ]; then
      printf '\r\033[K%s%s%s  %s%s Yes%s   %s%s No%s' "$ACC" "$S_BAR" "$R" "$GRN" "$S_ON" "$R" "$D" "$S_OFF" "$R"
    else
      printf '\r\033[K%s%s%s  %s%s Yes%s   %s%s No%s' "$ACC" "$S_BAR" "$R" "$D" "$S_OFF" "$R" "$YLW" "$S_ON" "$R"
    fi
    printf '   %sarrows or y/n, then enter%s' "$D" "$R"
    read_key
    case "$KEY" in
      left|right|up|down|space) v=$((1 - v)) ;;
      yes) v=1; break ;; no) v=0; break ;;
      enter) break ;;
      quit) prompt_off; die "Input closed." ;;
    esac
  done
  printf '\r\033[K'
  prompt_off
  if [ "$v" = 1 ]; then line "${GRN}Yes$R"; else line "${YLW}No$R"; fi
  [ "$v" = 1 ]
}

# checklist QUESTION; uses ITEMS, HINTS and PICKED (1|0), and updates PICKED.
checklist() {
  local n=${#ITEMS[@]} cur=0 i first=1 mark ptr col
  printf '\n%s%s%s %s%s%s\n' "$ACC" "$S_ASK" "$R" "$B" "$1" "$R"
  if [ "$INTERACTIVE" = 1 ]; then
    prompt_on
    note "up/down to move, space to select, enter to continue"
    while :; do
      [ "$first" = 1 ] || printf '\033[%dA' "$n"
      first=0
      for ((i = 0; i < n; i++)); do
        if [ "${PICKED[$i]}" = 1 ]; then mark="$GRN$S_CK$R"; else mark="$D$S_UN$R"; fi
        if [ "$i" = "$cur" ]; then ptr="$ACC$S_PTR$R" col=$B; else ptr=" " col=""; fi
        printf '\r\033[K%s%s%s %s %s %s%-13s%s %s%s%s\n' "$ACC" "$S_BAR" "$R" "$ptr" "$mark" \
          "$col" "${ITEMS[$i]}" "$R" "$D" "${HINTS[$i]}" "$R"
      done
      read_key
      case "$KEY" in
        up) cur=$(((cur + n - 1) % n)) ;;
        down) cur=$(((cur + 1) % n)) ;;
        space|left|right) PICKED[cur]=$((1 - PICKED[cur])) ;;
        enter) break ;;
        quit) prompt_off; die "Input closed." ;;
      esac
    done
    printf '\033[%dA\033[J' "$((n + 1))"
    prompt_off
  fi
  local any=0
  for ((i = 0; i < n; i++)); do
    [ "${PICKED[$i]}" = 1 ] && { any=1; line "$GRN${ITEMS[$i]}$R"; }
  done
  [ "$any" = 1 ] || line "${D}None, just the web app$R"
}

# ── Running things ───────────────────────────────────────────────────────────

kill_tree() {
  local p
  for p in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$p"; done
  kill "$1" 2>/dev/null
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM HUP
  [ -n "$CHILD" ] && kill_tree "$CHILD"
  [ -n "$KEEPALIVE" ] && kill_tree "$KEEPALIVE"
  if [ "$PROMPTING" = 1 ]; then printf '\r\033[K'; prompt_off; fi
  case "$WORK" in /var/tmp/zuli-install.*) rm -rf "$WORK" ;; esac
  if [ "$rc" = 0 ] || [ ! -s "$LOG" ]; then [ -n "$LOG" ] && rm -f "$LOG"; fi
  if [ "$rc" = 130 ]; then
    if [ "$CHANGED" = 1 ]; then
      printf '\n%s  Stopped partway. Run the installer again to finish.\n\n' "$S_WARN"
    else
      printf '\n%s  Cancelled. Zuli was not changed.\n\n' "$S_WARN"
    fi
  fi
  exit "$rc"
}

fmt_time() { if [ "$1" -ge 60 ]; then printf '%dm %02ds' $(($1 / 60)) $(($1 % 60)); else printf '%ds' "$1"; fi; }

# The latest log line, made safe to show next to a spinner.
last_log() {
  tail -c 600 "$1" 2>/dev/null | tr '\r' '\n' | sed $'s/\033\\[[0-9;?]*[A-Za-z]//g' |
    LC_ALL=C tr -cd '[:print:]\n' | grep -v '^ *$' | tail -n 1
}

# step LABEL COMMAND...  Runs in the background (with errexit) behind a spinner.
step() {
  local label=$1 start=$SECONDS i=0 detail="" rc=0 out width
  shift
  out="$WORK/step.log"
  : >"$out"
  printf '\n==> %s\n' "$label" >>"$LOG"
  (set -e; "$@") >"$out" 2>&1 </dev/null &
  CHILD=$!
  if [ "$FANCY" = 1 ]; then
    width=$(($(columns) - ${#label} - 16))
    prompt_on
    while kill -0 "$CHILD" 2>/dev/null; do
      if [ $((i % 10)) = 0 ] && [ "$width" -gt 10 ]; then
        detail=$(last_log "$out"); detail=${detail:0:$width}
      fi
      printf '\r\033[K%s%s%s  %s %s%s  %s%s' "$ACC" "${SPIN[$((i % ${#SPIN[@]}))]}" "$R" "$label" \
        "$D" "$(fmt_time $((SECONDS - start)))" "$detail" "$R"
      i=$((i + 1))
      sleep 0.1
    done
    printf '\r\033[K'
    prompt_off
  fi
  wait "$CHILD" || rc=$?
  CHILD=""
  cat "$out" >>"$LOG"
  if [ "$rc" != 0 ]; then
    printf '%s%s  %s failed%s\n' "$RED" "$S_BAD" "$label" "$R"
    tail -n 15 "$out" | while IFS= read -r l; do note "$l"; done
    die "The installer could not finish." "Full log: $LOG" "It is safe to run the installer again."
  fi
  ok "$label" "$(fmt_time $((SECONDS - start)))"
}

mb() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1048576 }'; }

# fetch LABEL URL DEST [SHA256]  Download with a progress bar and verify.
fetch() {
  local label=$1 url=$2 dest=$3 sha=${4:-} total have pct fill bar i w=24 rc=0 start=$SECONDS
  printf '\n==> download %s\n' "$url" >>"$LOG"
  total=$(curl -fsIL --max-time 20 "$url" 2>/dev/null | tr -d '\r' |
    awk 'tolower($1) == "content-length:" { n = $2 } END { print n + 0 }')
  curl -fsSL --retry 3 --connect-timeout 20 -o "$dest" "$url" 2>>"$LOG" </dev/null &
  CHILD=$!
  if [ "$FANCY" = 1 ]; then
    prompt_on
    while kill -0 "$CHILD" 2>/dev/null; do
      have=$(stat -c %s "$dest" 2>/dev/null || echo 0)
      if [ "${total:-0}" -gt 0 ]; then
        pct=$((have * 100 / total)); [ "$pct" -gt 100 ] && pct=100
        fill=$((pct * w / 100)) bar=$ACC
        for ((i = 0; i < w; i++)); do
          [ "$i" = "$fill" ] && bar="$bar$R$D"
          if [ "$i" -lt "$fill" ]; then bar="$bar$S_FULL"; else bar="$bar$S_EMPTY"; fi
        done
        printf '\r\033[K%s%s%s  %s  %s%s %3d%%  %s%s / %s MB%s' "$D" "$S_BAR" "$R" "$label" "$bar" "$R" \
          "$pct" "$D" "$(mb "$have")" "$(mb "$total")" "$R"
      else
        printf '\r\033[K%s%s%s  %s  %s%s MB%s' "$D" "$S_BAR" "$R" "$label" "$D" "$(mb "$have")" "$R"
      fi
      sleep 0.15
    done
    printf '\r\033[K'
    prompt_off
  fi
  wait "$CHILD" || rc=$?
  CHILD=""
  [ "$rc" = 0 ] || die "Could not download $label." "$url" "Check the internet connection and run the installer again. Log: $LOG"
  if [ -n "$sha" ] && ! echo "$sha  $dest" | sha256sum -c --status 2>/dev/null; then
    die "The checksum of $label does not match, so it was not used." "$url"
  fi
  ok "$label" "$(mb "$(stat -c %s "$dest")") MB${sha:+, checksum verified}, $(fmt_time $((SECONDS - start)))"
}

as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo -n "$@"; fi; }

get_sudo() {
  [ "$(id -u)" = 0 ] && return
  command -v sudo >/dev/null || die "This needs root, and sudo is not installed." "Run the installer as root."
  if ! sudo -n true 2>/dev/null; then
    [ "$INTERACTIVE" = 1 ] || die "sudo needs a password, and there is nobody to ask." "Run it in a terminal, or as root."
    printf '\n%s%s%s %sAdministrator access%s\n' "$ACC" "$S_ASK" "$R" "$B" "$R"
    note "Needed to write $PREFIX and set up the services."
    sudo -v -p "$S_BAR  Password for %u: " <&3 || die "Could not get administrator access. Zuli was not changed."
  fi
  (while sleep 50; do sudo -n true 2>/dev/null || exit; done) >/dev/null 2>&1 &
  KEEPALIVE=$!
}

# ── Looking at the machine ───────────────────────────────────────────────────

ver_ge() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$2" ]; }
have_sbin() { PATH="$PATH:/usr/sbin:/sbin" command -v "$1" >/dev/null; }

detect_system() {
  local os pretty model bits deb
  os=$(uname -s)
  [ "$os" = Linux ] || die "This installer is for a Raspberry Pi or another Linux machine, not $os." \
    "Log in to the Pi (ssh pi@raspberrypi.local) and run it there." \
    "To build on this machine instead, see $REPO_URL#build"
  command -v systemctl >/dev/null && [ -d /run/systemd/system ] ||
    die "This installer needs systemd to run Zuli in the background." "Manual setup: $REPO_URL#build"
  local c
  for c in curl tar gzip sha256sum awk sed; do
    command -v "$c" >/dev/null || die "The command '$c' is missing. Install it and run the installer again."
  done

  # Go by the installed system, not the kernel: 32-bit Raspberry Pi OS often
  # runs on a 64-bit kernel.
  deb=$(dpkg --print-architecture 2>/dev/null || true)
  bits=$(getconf LONG_BIT 2>/dev/null || echo 64)
  case "${deb:-$(uname -m)}" in
    arm64|aarch64) if [ "$bits" = 64 ]; then ARCH=arm64; else ARCH=arm; fi ;;
    armhf|armv7l|armv6l) ARCH=arm ;;
    amd64|x86_64) ARCH=amd64 ;;
    *) die "Unsupported processor: $(uname -m)." ;;
  esac
  case "$ARCH" in
    arm64) NODE_ARCH=linux-arm64 GO_ARCH=linux-arm64 ;;
    amd64) NODE_ARCH=linux-x64 GO_ARCH=linux-amd64 ;;
    arm) NODE_ARCH=linux-armv7l GO_ARCH=linux-armv6l
      [ "$(uname -m)" = armv6l ] && NODE_ARCH="" ;; # no official Node.js
  esac

  pretty=$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Linux}")
  model=$(cat /proc/device-tree/model 2>/dev/null | tr -d '\0' || true)
  IS_PI=0
  case "$model" in *"Raspberry Pi"*) IS_PI=1 ;; esac
  ok "${model:-$(uname -n)}" "$pretty, $ARCH"

  if [ -n "$(ls /sys/class/bluetooth 2>/dev/null)" ]; then
    ok "Bluetooth radio found"
  else
    warn "No Bluetooth radio found. Zuli will install, but can't reach plugs until there is one."
  fi
}

# unit_get UNIT KEY: last value of KEY in the unit file and its drop-ins, with
# continuation lines joined.
unit_get() {
  { awk 1 "$1" "$1".d/*.conf 2>/dev/null || true; } | sed -e ':a' -e '/\\$/N' -e 's/\\\n/ /' -e 'ta' | sed -n "s/^$2=//p" | tail -n 1
}
is_ours() { grep -q "$MARK" "$1" 2>/dev/null; }

# Read the current install, whether ours or set up by hand, so an upgrade
# keeps its user (and with it the state directory), flags and environment.
detect_existing() {
  RUN_USER=${SUDO_USER:-$(id -un)}
  SERVER_ARGS="" SERVER_ENV="" MATTER_ENV="" MATTER_USER="" INSTALLED="" HAVE_SERVER=0 HAVE_MATTER=0
  WAS_ENABLED=1
  local cmd
  if [ -f "$SERVER_UNIT" ]; then
    HAVE_SERVER=1
    RUN_USER=$(unit_get "$SERVER_UNIT" User); RUN_USER=${RUN_USER:-root}
    cmd=$(unit_get "$SERVER_UNIT" ExecStart | sed 's/^[-@:+!]*//')
    case "${cmd%% *}" in
      */zuliserver) case "$cmd" in *" "*) SERVER_ARGS=${cmd#* } ;; esac ;;
      *) die "The existing zuliserver service starts it in a way this installer can't carry over:" \
          "$cmd" "Move $SERVER_UNIT (and $SERVER_UNIT.d) away and run the installer again." ;;
    esac
    SERVER_ENV=$(grep '^Environment=' "$SERVER_UNIT" || true)
    systemctl is-enabled --quiet zuliserver 2>/dev/null || WAS_ENABLED=0
    INSTALLED=$(cat "$PREFIX/VERSION" 2>/dev/null || true)
    if is_ours "$SERVER_UNIT"; then
      ok "Zuli is already installed" "${INSTALLED:-unknown version}; this will update it"
    else
      ok "Found your own zuliserver service" "it will be replaced, with its settings kept"
    fi
  fi
  if [ -f "$MATTER_UNIT" ]; then
    HAVE_MATTER=1
    MATTER_USER=$(unit_get "$MATTER_UNIT" User); MATTER_USER=${MATTER_USER:-root}
    MATTER_ENV=$(grep '^Environment=' "$MATTER_UNIT" || true)
  fi
  MATTER_USER=${MATTER_USER:-$RUN_USER}
  id "$RUN_USER" >/dev/null 2>&1 || die "The user $RUN_USER does not exist."

  # -addr, wherever it is among the flags.
  ADDR=:8737
  local w prev="" had_f=0
  case $- in *f*) had_f=1 ;; esac
  set -f
  for w in $SERVER_ARGS; do
    case "$prev" in -addr|--addr) ADDR=$w ;; esac
    case "$w" in -addr=*|--addr=*) ADDR=${w#*=} ;; esac
    prev=$w
  done
  [ "$had_f" = 1 ] || set +f
  [ -n "$OPT_PORT" ] && ADDR="${ADDR%:*}:$OPT_PORT"
  PORT=${ADDR##*:}
}

# Sets SOURCE (release|source) and VERSION.
detect_version() {
  local url sha
  VERSION="" SOURCE=source SUMS=""
  if [ "$OPT_SOURCE" = 0 ]; then
    if [ -n "$OPT_VERSION" ]; then
      VERSION=$OPT_VERSION
    else
      url=$(curl -fsSLI --max-time 20 -o /dev/null -w '%{url_effective}' "$REPO_URL/releases/latest" 2>/dev/null || true)
      case "$url" in */releases/tag/*) VERSION=${url##*/tag/} ;; esac
    fi
    if [ -n "$VERSION" ]; then
      SUMS=$(curl -fsSL --max-time 30 "$REPO_URL/releases/download/$VERSION/SHA256SUMS" 2>/dev/null || true)
      BUNDLE="zuli-linux-$ARCH.tar.gz"
      BUNDLE_SHA=$(printf '%s\n' "$SUMS" | awk -v f="$BUNDLE" '$2 == f { print $1 }')
      [ -n "$BUNDLE_SHA" ] && SOURCE=release
    fi
    [ -n "$OPT_VERSION" ] && [ "$SOURCE" = source ] &&
      die "There is no release $OPT_VERSION for $ARCH." "$REPO_URL/releases"
  fi
  if [ "$SOURCE" = release ]; then
    ok "Latest release is $VERSION"
    return
  fi
  sha=$(curl -fsSL --max-time 20 -H 'Accept: application/vnd.github.sha' "$API_URL/commits/$OPT_REF" 2>/dev/null || true)
  case "$sha" in
    ''|*[!0-9a-f]*) die "Could not reach GitHub to find the latest version." "Check the internet connection and try again." ;;
  esac
  SOURCE_SHA=$sha
  VERSION="$OPT_REF@${sha:0:7}"
  ok "Latest version is $VERSION" "no prebuilt download, so it is built here"
}

# ── Questions ────────────────────────────────────────────────────────────────

port_owner_is_zuli() { systemctl is-active --quiet zuliserver 2>/dev/null || pgrep -x zuliserver >/dev/null 2>&1; }
port_busy() { command -v ss >/dev/null && [ -n "$(ss -Hltn "sport = :$1" 2>/dev/null)" ]; }

valid_port() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 5 ] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

ask_everything() {
  # Smart home integrations
  ITEMS=("Apple Home" "Google Home")
  HINTS=("Siri and the Home app, also Home Assistant" "through Matter, also Alexa and SmartThings")
  PICKED=(0 0)
  case " $SERVER_ARGS " in *" -homekit "*|*" --homekit "*|*" -homekit=true "*) PICKED[0]=1 ;; esac
  PICKED[1]=$HAVE_MATTER
  [ -n "$OPT_HOMEKIT" ] && PICKED[0]=$OPT_HOMEKIT
  [ -n "$OPT_MATTER" ] && PICKED[1]=$OPT_MATTER
  checklist "Connect Zuli to a smart home?"
  HOMEKIT=${PICKED[0]} MATTER=${PICKED[1]}
  if [ "$MATTER" = 1 ] && [ -z "$NODE_ARCH" ]; then
    warn "The Matter bridge needs Node.js, which does not support this older Pi. Leaving it out."
    MATTER=0
  fi

  # Start at boot
  local machine="this machine"
  [ "$IS_PI" = 1 ] && machine="this Pi"
  if [ -n "$OPT_AUTOSTART" ]; then
    AUTOSTART=$OPT_AUTOSTART
  elif confirm "Start Zuli whenever $machine boots?" "$WAS_ENABLED" \
    "It also restarts by itself if it ever crashes."; then
    AUTOSTART=1
  else
    AUTOSTART=0
  fi

  # Bluetooth
  FREE_BT=0
  if systemctl is-active --quiet bluetooth 2>/dev/null || systemctl is-enabled --quiet bluetooth 2>/dev/null; then
    if confirm "Give Zuli the Bluetooth radio?" 1 \
      "Zuli needs it to itself, so this turns off the system Bluetooth service." \
      "Bluetooth keyboards, speakers and the like stop working on $machine."; then
      FREE_BT=1
    else
      warn "Zuli can't reach your plugs while the system Bluetooth service is running."
    fi
  fi

  # A copy started by hand would hold the radio and the port.
  local main pid
  STRAY=""
  main=$(systemctl show zuliserver -p MainPID --value 2>/dev/null || echo 0)
  for pid in $(pgrep -x zuliserver 2>/dev/null); do [ "$pid" = "$main" ] || STRAY="$STRAY $pid"; done
  if [ -n "$STRAY" ]; then
    confirm "Stop the zuliserver that is already running?" 1 \
      "It was started by hand (process$STRAY). Only one can use the radio." ||
      die "Stop the other zuliserver first, then run the installer again. Zuli was not changed."
  fi

  # Port
  valid_port "$PORT" || die "Port $PORT is not valid."
  if port_busy "$PORT" && ! port_owner_is_zuli; then
    [ "$INTERACTIVE" = 1 ] || die "Port $PORT is in use by another program." "Choose another one with --port."
    printf '\n%s%s%s %sPort %s is taken. Which port should the web app use?%s\n' "$ACC" "$S_ASK" "$R" "$B" "$PORT" "$R"
    local p
    while :; do
      printf '%s%s%s  Port: ' "$ACC" "$S_BAR" "$R"
      IFS= read -r p <&3 || die "Input closed."
      if valid_port "$p" && ! port_busy "$p"; then break; fi
      note "Not available. Try something like 8080."
    done
    PORT=$p ADDR="${ADDR%:*}:$p"
  fi
}

node_ok() { # NODE_BIN MIN
  local v
  [ -x "$1" ] && v=$("$1" --version 2>/dev/null) && ver_ge "${v#v}" "$2" && [ -x "$(dirname "$1")/npm" ]
}

# Works out what has to be downloaded, shows it and asks.
plan_downloads() {
  local n v need=$NODE_MIN_RUN free want
  GO_BIN="" NODE_BIN="" GET_GO=0 GET_NODE=0 APT="" BUILD=1 GO_VERSION=""
  if [ "$OPT_REINSTALL" = 0 ] && [ "$INSTALLED" = "$VERSION" ] && [ -x "$PREFIX/bin/zuliserver" ] &&
    { [ "$MATTER" = 0 ] || [ -f "$PREFIX/matter/dist/main.js" ]; }; then
    BUILD=0
  fi

  # Matter runs on Node.js; a source build also needs it for the web app.
  if [ "$SOURCE" = source ] && [ "$BUILD" = 1 ]; then need=$NODE_MIN_BUILD; fi
  if [ "$MATTER" = 1 ] || { [ "$SOURCE" = source ] && [ "$BUILD" = 1 ]; }; then
    for n in "$PREFIX/node/bin/node" /usr/local/bin/node /usr/bin/node; do
      if node_ok "$n" "$need"; then NODE_BIN=$n; break; fi
    done
    [ -n "$NODE_BIN" ] || GET_NODE=1
  fi
  if [ "$SOURCE" = source ] && [ "$BUILD" = 1 ]; then
    [ -n "$NODE_ARCH" ] || die "This older Pi can't build Zuli itself, and there is no prebuilt release for it yet." \
      "Build on another machine instead: $REPO_URL#build"
    for n in "$(command -v go || true)" /usr/local/go/bin/go; do
      [ -n "$n" ] && [ -x "$n" ] || continue
      v=$(cd / && "$n" env GOVERSION 2>/dev/null); v=${v#go}
      if ver_ge "${v:-0}" "$GO_MIN"; then GO_BIN=$n; break; fi
    done
    [ -n "$GO_BIN" ] || GET_GO=1
  fi
  if command -v apt-get >/dev/null; then
    have_sbin setcap || APT="$APT libcap2-bin"
    # The 32-bit Node.js build links to it, and Raspberry Pi OS may lack it.
    if [ "$GET_NODE" = 1 ] && [ "$ARCH" = arm ] && ! ls /lib/arm-linux-gnueabihf/libatomic.so.1 >/dev/null 2>&1; then
      APT="$APT libatomic1"
    fi
    [ -e /dev/rfkill ] && ! have_sbin rfkill && APT="$APT rfkill"
  fi

  if [ "$BUILD" = 0 ]; then
    printf '\n'; ok "$VERSION is already here" "only the settings will change"
    [ "$GET_NODE$APT" = 0 ] && return
  fi

  # Disk and memory
  want=400; [ "$SOURCE" = source ] && want=2000
  [ "$BUILD" = 0 ] && want=300
  free=$(df -Pm /var/tmp | awk 'NR == 2 { print $4 }')
  [ "${free:-99999}" -ge "$want" ] || die "Not enough disk space: $want MB needed in /var/tmp, $free MB free. Zuli was not changed."

  if [ "$GET_GO" = 1 ]; then
    GO_VERSION=$(curl -fsSL --max-time 20 'https://go.dev/VERSION?m=text' 2>/dev/null | head -n 1)
    case "$GO_VERSION" in go[0-9]*) ;; *) die "Could not look up the current Go version." "Check the internet connection and try again." ;; esac
  fi
  if [ "$GET_NODE" = 1 ]; then
    n=$(curl -fsSL --max-time 20 "https://nodejs.org/dist/latest-v$NODE_SERIES.x/SHASUMS256.txt" 2>/dev/null |
      grep -- "-$NODE_ARCH.tar.gz\$")
    NODE_SHA=${n%% *} NODE_FILE=${n##* }
    [ -n "$NODE_FILE" ] || die "Could not look up the current Node.js version." "Check the internet connection and try again."
    NODE_VERSION=${NODE_FILE#node-v}; NODE_VERSION=${NODE_VERSION%%-*}
  fi

  section "What Zuli needs"
  local row="$S_DOT %-20s $D%s$R"
  if [ "$BUILD" = 1 ]; then
    if [ "$SOURCE" = release ]; then
      line "$(printf -- "$row" "Zuli $VERSION" "ready to run")"
    else
      line "$(printf -- "$row" "Zuli source code" "$VERSION")"
      if [ "$GET_GO" = 1 ]; then
        line "$(printf -- "$row" "Go ${GO_VERSION#go}" "to build the server, removed afterwards")"
      else
        line "$(printf "$GRN$S_OK$R %-20s $D%s$R" "Go" "already installed")"
      fi
      line "$(printf -- "$row" "Go and npm packages" "to build Zuli, removed afterwards")"
    fi
    [ "$SOURCE" = release ] && [ "$MATTER" = 1 ] && line "$(printf -- "$row" "npm packages" "for the Matter bridge")"
  fi
  if [ "$GET_NODE" = 1 ]; then
    if [ "$MATTER" = 1 ]; then v="runs the Matter bridge, kept in $PREFIX"; else v="to build the web app, removed afterwards"; fi
    line "$(printf -- "$row" "Node.js $NODE_VERSION" "$v")"
  elif [ -n "$NODE_BIN" ]; then
    line "$(printf "$GRN$S_OK$R %-20s $D%s$R" "Node.js" "already installed")"
  fi
  for n in $APT; do line "$(printf -- "$row" "$n" "system package, from apt")"; done
  if [ "$SOURCE" = source ] && [ "$BUILD" = 1 ]; then
    line; note "Building here is slow on small Pis; give it a while."
    free=$(awk '/^MemTotal/ { m = $2 } /^SwapTotal/ { s = $2 } END { print int((m + s) / 1024) }' /proc/meminfo)
    [ "$free" -ge 900 ] || warn "Only $free MB of memory and swap: the build may run out."
  fi
  confirm "Download and install these?" 1 || die "Okay, stopping here. Zuli was not changed."
}

# ── Getting the files ────────────────────────────────────────────────────────

# Keep every cache in $WORK so nothing is left behind in the home directory.
build_env() {
  PATH="$(dirname "$NODE_BIN"):$PATH"
  export PATH
  export npm_config_cache="$WORK/npm" npm_config_update_notifier=false npm_config_fund=false npm_config_audit=false
  export XDG_CACHE_HOME="$WORK/cache" XDG_DATA_HOME="$WORK/data" XDG_STATE_HOME="$WORK/state" TMPDIR="$WORK" CI=1 NO_COLOR=1
}

do_apt() {
  export DEBIAN_FRONTEND=noninteractive
  as_root apt-get -o DPkg::Lock::Timeout=120 update
  # shellcheck disable=SC2086
  as_root env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends $APT
}

unpack() { mkdir -p "$2"; tar -xzf "$1" -C "$2" --strip-components=1 --no-same-owner; rm -f "$1"; }

build_web() {
  build_env
  npm install --global --prefix "$WORK/pnpm" "pnpm@$PNPM_MAJOR"
  export PATH="$WORK/pnpm/bin:$PATH"
  cd "$WORK/src/web"
  pnpm install --frozen-lockfile --store-dir "$WORK/pnpm-store"
  pnpm build:go
}

build_go() {
  export XDG_CONFIG_HOME="$WORK/config" # Go keeps telemetry counters there
  export CGO_ENABLED=0 GOPATH="$WORK/go" GOCACHE="$WORK/gocache" GOFLAGS="-trimpath -modcacherw" GOTMPDIR="$WORK"
  cd "$WORK/src"
  mkdir -p "$WORK/out/bin"
  local c
  for c in zuliserver zulictl; do
    echo "compiling $c"
    "$GO_BIN" build -ldflags '-s -w' -o "$WORK/out/bin/$c" "./cmd/$c"
  done
}

build_matter() {
  build_env
  cd "$WORK/src/matter"
  npm ci
  npm run build
  mkdir -p "$WORK/out/matter"
  cp -R dist package.json package-lock.json "$WORK/out/matter/"
}

matter_deps() { build_env; cd "$WORK/out/matter"; npm ci --omit=dev; }

get_files() {
  section "Downloading"
  [ -n "$APT" ] && step "System packages" do_apt
  if [ "$GET_NODE" = 1 ]; then
    fetch "Node.js $NODE_VERSION" "https://nodejs.org/dist/v$NODE_VERSION/$NODE_FILE" "$WORK/node.tgz" "$NODE_SHA"
    step "Unpacking Node.js" unpack "$WORK/node.tgz" "$WORK/node"
    NODE_BIN="$WORK/node/bin/node"
  fi
  [ "$BUILD" = 1 ] || return 0
  if [ "$SOURCE" = release ]; then
    fetch "Zuli $VERSION" "$REPO_URL/releases/download/$VERSION/$BUNDLE" "$WORK/zuli.tgz" "$BUNDLE_SHA"
    step "Unpacking Zuli" unpack "$WORK/zuli.tgz" "$WORK/out"
  else
    if [ "$GET_GO" = 1 ]; then
      local f="$GO_VERSION.$GO_ARCH.tar.gz" sha
      sha=$(curl -fsSL --max-time 20 "https://dl.google.com/go/$f.sha256" 2>/dev/null || true)
      [ "${#sha}" = 64 ] || die "Could not get the checksum for Go."
      fetch "Go ${GO_VERSION#go}" "https://dl.google.com/go/$f" "$WORK/go.tgz" "$sha"
      step "Unpacking Go" unpack "$WORK/go.tgz" "$WORK/goroot"
      GO_BIN="$WORK/goroot/bin/go"
    fi
    fetch "Zuli source" "$REPO_URL/archive/$SOURCE_SHA.tar.gz" "$WORK/src.tgz"
    section "Building"
    step "Unpacking Zuli" unpack "$WORK/src.tgz" "$WORK/src"
    step "Building the web app" build_web
    step "Building the server" build_go
    [ "$MATTER" = 1 ] && step "Building the Matter bridge" build_matter
  fi
  [ "$MATTER" = 1 ] && step "Preparing the Matter bridge" matter_deps
  "$WORK/out/bin/zuliserver" -h >>"$LOG" 2>&1 ||
    die "The new zuliserver does not run on this machine. Zuli was not changed." "Log: $LOG"
}

# ── Installing ───────────────────────────────────────────────────────────────

# The kept flags with -addr and -homekit set to the current choices.
server_args() {
  local w skip=0 out="-addr $ADDR"
  set -f
  for w in $SERVER_ARGS; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case "$w" in
      -addr|--addr) skip=1 ;;
      -addr=*|--addr=*|-homekit|--homekit|-homekit=*|--homekit=*) ;;
      *) out="$out $w" ;;
    esac
  done
  set +f
  [ "$HOMEKIT" = 1 ] && out="$out -homekit"
  echo "$out"
}

write_units() {
  local caps="CAP_NET_RAW CAP_NET_ADMIN" node="$NODE_BIN"
  [ "$PORT" -lt 1024 ] && caps="$caps CAP_NET_BIND_SERVICE"
  cat >"$WORK/zuliserver.service" <<EOF
# $MARK. Upgrades keep the User, the
# zuliserver flags and the Environment= lines; put other changes in a drop-in
# (sudo systemctl edit zuliserver).
[Unit]
Description=Zuli smart plug server (web app and API)
Documentation=$REPO_URL
After=network-online.target
Wants=network-online.target

[Service]
User=$RUN_USER
${SERVER_ENV:+$SERVER_ENV
}ExecStartPre=-+/usr/sbin/rfkill unblock bluetooth
ExecStart=$PREFIX/bin/zuliserver $(server_args)
AmbientCapabilities=$caps
CapabilityBoundingSet=$caps
NoNewPrivileges=yes
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  [ "$MATTER" = 1 ] || return 0
  case "$node" in "$WORK"/*) node="$PREFIX/node/bin/node" ;; esac
  local host="${ADDR%:*}"
  case "$host" in ''|0.0.0.0|'[::]') host=127.0.0.1 ;; esac
  # The URL follows the server's address unless it points at another machine.
  case "$MATTER_ENV" in
    *ZULI_URL=http://127.0.0.1*|*ZULI_URL=http://localhost*|*ZULI_URL=http://"$host"*) MATTER_ENV=$(printf '%s\n' "$MATTER_ENV" | grep -v ZULI_URL= || true) ;;
  esac
  case "$MATTER_ENV" in
    *ZULI_URL=*) ;;
    *) MATTER_ENV="Environment=ZULI_URL=http://$host:$PORT${MATTER_ENV:+
$MATTER_ENV}" ;;
  esac
  cat >"$WORK/zuli-matter.service" <<EOF
# $MARK. Upgrades keep the User and the
# Environment= lines; put other changes in a drop-in
# (sudo systemctl edit zuli-matter).
[Unit]
Description=Matter bridge for Zuli (Google Home and other Matter controllers)
Documentation=$REPO_URL/blob/main/docs/google-home.md
After=network-online.target zuliserver.service
Wants=network-online.target

[Service]
User=$MATTER_USER
WorkingDirectory=$PREFIX/matter
$MATTER_ENV
ExecStart=$node dist/main.js
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

# put_dir SRC DEST: replace a directory, with the old one in place until the end.
put_dir() {
  as_root rm -rf "$2.new"
  as_root cp -R "$1" "$2.new"
  as_root chown -R root:root "$2.new"
  as_root chmod -R u+rwX,go+rX,go-w "$2.new"
  as_root rm -rf "$2"
  as_root mv "$2.new" "$2"
}

put_unit() { # NAME
  local dest="$UNIT_DIR/$1"
  if [ -f "$dest" ] && ! is_ours "$dest"; then
    as_root cp -p "$dest" "$dest.before-zuli-installer"
    echo "kept a copy of $dest"
  fi
  as_root install -m 0644 -o root -g root "$WORK/$1" "$dest"
}

# take_over_dropins NAME KEY...: remove the KEY= lines from the unit's drop-ins,
# which would override the new unit. Their values are already in it. Changed
# files keep a copy; the other settings stay.
take_over_dropins() {
  local dir="$UNIT_DIR/$1.d" f keys
  shift
  keys=$(IFS='|'; echo "$*")
  for f in "$dir"/*.conf; do
    grep -qE "^($keys)=" "$f" 2>/dev/null || continue
    as_root cp -p "$f" "$f.before-zuli-installer"
    awk -v re="^($keys)=" '
      skip { skip = /\\$/; next }
      $0 ~ re { skip = /\\$/; next }
      { print }' "$f" >"$WORK/dropin"
    if grep -qvE '^[[:space:]]*([#;[].*)?$' "$WORK/dropin"; then
      as_root install -m 0644 -o root -g root "$WORK/dropin" "$f"
    else
      as_root rm -f "$f"
    fi
    echo "took over the start command in $f; kept a copy"
  done
}

do_install() {
  write_units # first, so that a problem here leaves the running services alone
  as_root systemctl stop zuli-matter.service 2>/dev/null || true
  if [ "$HAVE_SERVER" = 1 ]; then as_root systemctl stop zuliserver.service; fi
  # shellcheck disable=SC2086
  if [ -n "$STRAY" ]; then as_root kill $STRAY || true; sleep 2; fi

  as_root install -d -m 0755 "$PREFIX" "$PREFIX/bin"
  local b
  if [ "$BUILD" = 1 ]; then
    for b in zuliserver zulictl; do
      as_root install -m 0755 -o root -g root "$WORK/out/bin/$b" "$PREFIX/bin/$b.new"
      as_root mv -f "$PREFIX/bin/$b.new" "$PREFIX/bin/$b"
    done
    if [ "$MATTER" = 1 ]; then put_dir "$WORK/out/matter" "$PREFIX/matter"; fi
  fi
  # zulictl is run by hand, so it carries its Bluetooth rights itself;
  # zuliserver gets them from its unit.
  if have_sbin setcap; then
    as_root env PATH="$PATH:/usr/sbin:/sbin" setcap cap_net_raw,cap_net_admin+ep "$PREFIX/bin/zulictl" ||
      echo "setcap failed; run zulictl with sudo"
  fi
  as_root install -d -m 0755 /usr/local/bin
  for b in zuliserver zulictl; do
    if [ -e "/usr/local/bin/$b" ] && [ ! -L "/usr/local/bin/$b" ]; then
      echo "left your own /usr/local/bin/$b alone"
    else
      as_root ln -sfn "$PREFIX/bin/$b" "/usr/local/bin/$b"
    fi
  done
  if [ "$MATTER" = 1 ] && [ "$GET_NODE" = 1 ]; then put_dir "$WORK/node" "$PREFIX/node"; fi

  put_unit zuliserver.service
  take_over_dropins zuliserver.service ExecStart User
  if [ "$MATTER" = 1 ]; then
    put_unit zuli-matter.service
    take_over_dropins zuli-matter.service ExecStart WorkingDirectory User
  elif [ "$HAVE_MATTER" = 1 ]; then
    as_root systemctl disable zuli-matter.service || true
    is_ours "$MATTER_UNIT" || as_root cp -p "$MATTER_UNIT" "$MATTER_UNIT.before-zuli-installer"
    as_root rm -f "$MATTER_UNIT"
  fi
  as_root systemctl daemon-reload
  # Written last: a run that was cut short is not mistaken for a finished one.
  if [ "$BUILD" = 1 ]; then echo "$VERSION" | as_root tee "$PREFIX/VERSION" >/dev/null; fi
}

free_bluetooth() {
  as_root systemctl disable --now bluetooth.service
  as_root touch "$PREFIX/.bluetooth-disabled" # so that uninstalling turns it back on
}

start_services() {
  local units="zuliserver.service" u
  [ "$MATTER" = 1 ] && units="$units zuli-matter.service"
  for u in $units; do
    if [ "$AUTOSTART" = 1 ]; then as_root systemctl enable "$u"; else as_root systemctl disable "$u"; fi
    as_root systemctl restart "$u"
  done
}

api() { curl -fsS --max-time 4 "http://$API_HOST:$PORT$1" 2>/dev/null; }

wait_for_server() {
  local i
  for ((i = 0; i < 40; i++)); do
    if api /api/state >/dev/null; then return 0; fi
    sleep 0.5
  done
  echo "zuliserver did not answer on port $PORT. Its log:"
  as_root journalctl -u zuliserver -n 10 --no-pager -o cat
  return 1
}

# Writes the plug names (one per line) to $WORK/plugs, or the reason that
# there can't be any to $WORK/problem.
find_plugs() {
  local i st plugs last=-1 n=0 stable=0
  : >"$WORK/plugs"; : >"$WORK/problem"
  for ((i = 0; i < 30; i++)); do
    st=$(api /api/state || true)
    case "$st" in
      *'"auto_note":"Bluetooth unavailable'*)
        printf '%s' "$st" | sed 's/.*"auto_note":"\([^"]*\).*/\1/' >"$WORK/problem"; return 0 ;;
    esac
    plugs=$(printf '%s' "$st" | sed -n 's/.*"plugs":\[\(.*\)\],"snapshot".*/\1/p')
    printf '%s' "$plugs" | grep -o '"name":"[^"]*"' | sed 's/^"name":"//; s/"$//' >"$WORK/plugs" || true
    n=$(wc -l <"$WORK/plugs")
    if [ "$n" = "$last" ]; then stable=$((stable + 1)); else stable=0; fi
    last=$n
    if [ "$n" -gt 0 ]; then
      echo "$n so far"
      if [ "$stable" -ge 8 ]; then return 0; fi
    fi
    sleep 1
  done
}

install_all() {
  API_HOST="${ADDR%:*}"
  case "$API_HOST" in ''|0.0.0.0|'[::]') API_HOST=127.0.0.1 ;; esac
  section "Installing"
  CHANGED=1
  step "Installing Zuli to $PREFIX" do_install
  [ "$FREE_BT" = 1 ] && step "Freeing the Bluetooth radio" free_bluetooth
  if [ "$AUTOSTART" = 1 ]; then step "Starting Zuli, now and at every boot" start_services
  else step "Starting Zuli" start_services; fi
  step "Checking that it answers" wait_for_server
  case "$(systemctl show zuliserver -p ExecStart --value)" in
    *"$PREFIX/bin/zuliserver"*) ;;
    *) warn "Something still overrides zuliserver's start command, so the new version is not in use."
      note "To see what: systemctl cat zuliserver" ;;
  esac
  step "Looking for plugs nearby" find_plugs
}

# ── The end ──────────────────────────────────────────────────────────────────

rule() { local i s=""; for ((i = 0; i < $1; i++)); do s="$s$S_H"; done; printf '%s' "$s"; }

# card LINE...  A box around plain-ASCII "label|value" lines.
card() {
  local w=0 l t
  for l in "$@"; do t=$(printf '%-11s%s' "${l%%|*}" "${l#*|}"); [ "${#t}" -gt "$w" ] && w=${#t}; done
  printf '\n%s%s%s%s%s\n' "$ACC" "$S_TL" "$(rule $((w + 4)))" "$S_TR" "$R"
  for l in "$@"; do
    printf '%s%s%s  %s%-11s%s%s%-*s%s  %s%s%s\n' "$ACC" "$S_V" "$R" "$D" "${l%%|*}" "$R" \
      "$B" "$((w - 11))" "${l#*|}" "$R" "$ACC" "$S_V" "$R"
  done
  printf '%s%s%s%s%s\n' "$ACC" "$S_BL" "$(rule $((w + 4)))" "$S_BR" "$R"
}

# Shows the QR code that a service printed to its journal: the last run of lines
# made of block glyphs. White on black with a white margin, whatever the
# terminal's colors, so that phones can read it. Fails if there is none.
journal_qr() { # UNIT
  [ "$FANCY" = 1 ] && [ "$UNICODE" = 1 ] || return 1
  local qr l edge
  qr=$(as_root journalctl -u "$1" -n 200 --no-pager -o cat 2>/dev/null | LC_ALL=C awk '
    { gsub(/\302\240|\342\240\200/, " "); t = $0; gsub(/\342\226\210|\342\226\200|\342\226\204| /, "", t) }
    $0 ~ /[^ ]/ && t == "" { if (!run) { out = ""; n = 0 } run = 1; n++; sub(/^  +/, ""); out = out $0 "\n"; next }
    { run = 0 }
    END { if (n >= 10) printf "%s", out }' | sed -E '/^(▄)+$/s/▄/█/g; /^(▀)+$/s/▀/█/g')
  [ -n "$qr" ] || return 1
  edge=$(printf '%s\n' "$qr" | head -n 1)
  echo
  { [ "$1" = zuliserver ] || printf '%s\n' "$edge"; printf '%s\n' "$qr"; } |
    while IFS= read -r l; do printf '   \033[97;40m██%s██\033[0m\n' "$l"; done
}

show_homekit() {
  local st code i
  for ((i = 0; i < 10; i++)); do
    st=$(api /api/homekit || true)
    code=$(printf '%s' "$st" | sed -n 's/.*"setup_code":"\([^"]*\)".*/\1/p')
    [ -n "$code" ] && break
    sleep 1
  done
  section "Apple Home"
  case "$st" in *'"paired":true'*) ok "Already paired"; return ;; esac
  [ -n "$code" ] || { note "The pairing code is in the web app, under HomeKit."; return; }
  line "In the Home app, choose ${B}Add Accessory$R and use this code: ${B}$ACC$code$R"
  journal_qr zuliserver || true
}

show_matter() {
  local i log="" code=""
  for ((i = 0; i < 45; i++)); do
    log=$(as_root journalctl -u zuli-matter _SYSTEMD_INVOCATION_ID="$(systemctl show zuli-matter -p InvocationID --value)" \
      --no-pager -o cat 2>/dev/null || true)
    code=$(printf '%s\n' "$log" | sed -n 's/.*manual pairing code \([0-9-]*\).*/\1/p' | tail -n 1)
    [ -n "$code" ] && break
    sleep 1
  done
  section "Google Home (Matter)"
  if [ -z "$code" ]; then
    warn "The Matter bridge is still starting. Its pairing code will be in: journalctl -u zuli-matter"
    return
  fi
  code=$(printf '%s' "$code" | sed -E 's/^([0-9]{4})([0-9]{3})([0-9]{4})$/\1-\2-\3/')
  case "$log" in *"commissioned to "*) ok "Already paired"; return ;; esac
  line "${B}First$R, register the bridge in the Google Home Developer Console (free, once):"
  note "$REPO_URL/blob/main/docs/google-home.md"
  line "Then add a ${B}Matter-enabled device$R and use this code: ${B}$ACC$code$R"
  journal_qr zuli-matter || true
}

finish() {
  local ip host url n names problem
  ip=$(hostname -I 2>/dev/null | awk '{ print $1 }')
  host=$(uname -n)
  n=$(wc -l <"$WORK/plugs"); n=$((n))
  problem=$(cat "$WORK/problem")

  if [ -n "$problem" ]; then
    warn "$problem"
    if systemctl is-active --quiet bluetooth 2>/dev/null; then
      note "The system Bluetooth service has the radio. Run the installer again to free it."
    elif [ -z "$(ls /sys/class/bluetooth 2>/dev/null)" ]; then
      note "This machine has no Bluetooth radio, or it is turned off in /boot/firmware/config.txt."
    fi
  elif [ "$n" -gt 0 ]; then
    names=$(head -n 6 "$WORK/plugs" | awk 'NR > 1 { printf ", " } { printf "%s", $0 }')
    [ "$n" -gt 6 ] && names="$names and $((n - 6)) more"
    ok "Found $n plug$([ "$n" = 1 ] || echo s)" "$names"
  else
    note "No plugs yet. Zuli keeps looking; they show up in the web app when in range."
  fi

  [ "$HOMEKIT" = 1 ] && show_homekit
  [ "$MATTER" = 1 ] && show_matter

  local rows=()
  case "${ADDR%:*}" in
    ''|0.0.0.0|'[::]')
      if systemctl is-active --quiet avahi-daemon 2>/dev/null; then
        url="http://$host.local:$PORT"
        rows+=("Open|$url")
        [ -n "$ip" ] && rows+=("or|http://$ip:$PORT")
      else
        rows+=("Open|http://${ip:-localhost}:$PORT")
      fi ;;
    *) rows+=("Open|http://$ADDR") ;;
  esac
  rows+=("Logs|journalctl -fu zuliserver")
  rows+=("Restart|sudo systemctl restart zuliserver")
  if [ "$AUTOSTART" = 1 ]; then rows+=("At boot|starts by itself"); else rows+=("At boot|sudo systemctl start zuliserver"); fi
  rows+=("Update|run the installer again")

  printf '\n%s%s%s  %sZuli is up and running.%s  %s%s%s\n' "$GRN" "$S_OK" "$R" "$B" "$R" "$D" "$VERSION" "$R"
  card "${rows[@]}"
  printf '\n%s  Anyone on your network can use the web app. Do not expose it to the internet.%s\n\n' "$D" "$R"
}

# ── Uninstall ────────────────────────────────────────────────────────────────

do_uninstall() {
  local u b
  for u in zuli-matter zuliserver; do
    if is_ours "$UNIT_DIR/$u.service"; then
      as_root systemctl disable --now "$u.service"
      as_root rm -f "$UNIT_DIR/$u.service"
    fi
  done
  as_root systemctl daemon-reload
  for b in zuliserver zulictl; do
    if [ "$(readlink "/usr/local/bin/$b" 2>/dev/null)" = "$PREFIX/bin/$b" ]; then as_root rm -f "/usr/local/bin/$b"; fi
  done
  if [ -e "$PREFIX/.bluetooth-disabled" ]; then as_root systemctl enable --now bluetooth.service || true; fi
  as_root rm -rf "$PREFIX"
}

uninstall() {
  is_ours "$SERVER_UNIT" || [ -d "$PREFIX" ] || die "Zuli was not installed by this installer, so there is nothing to remove."
  local user home bt="" b f
  user=$(unit_get "$SERVER_UNIT" User)
  home=$(getent passwd "${user:-$(id -un)}" | cut -d: -f6)
  [ -e "$PREFIX/.bluetooth-disabled" ] && bt="The system Bluetooth service is turned back on."
  confirm "Remove Zuli from this machine?" "$OPT_YES" "Your plugs, schedules and pairings are kept." ${bt:+"$bt"} ||
    die "Okay, nothing was removed."
  get_sudo
  echo
  CHANGED=1
  step "Removing Zuli" do_uninstall
  echo
  note "To erase your plugs, schedules and pairings too, delete:"
  note "  $home/.config/zuli-go"
  note "  $home/.zuli-matter"
  for b in zuliserver zuli-matter; do
    for f in "$UNIT_DIR/$b.service.before-zuli-installer" "$UNIT_DIR/$b.service.d"/*.before-zuli-installer; do
      [ -f "$f" ] && note "Your original service file is still at $f"
    done
  done
  echo
}

# ── Main ─────────────────────────────────────────────────────────────────────

usage() {
  cat <<EOF
Zuli installer

  curl -fsSL https://raw.githubusercontent.com/lsanwick/zuli-go/main/install.sh | bash
  curl -fsSL https://raw.githubusercontent.com/lsanwick/zuli-go/main/install.sh | bash -s -- [options]

  -y, --yes            don't ask; take the defaults (or the current settings)
      --homekit        connect to Apple Home       (--no-homekit)
      --matter         connect to Google Home      (--no-matter)
      --autostart      start at boot, the default  (--no-autostart)
      --port PORT      port of the web app (default 8737)
      --version TAG    install this release instead of the latest
      --from-source    build here even if there is a release
      --ref REF        branch or commit to build (implies --from-source)
      --reinstall      install again even if the version is the same
      --uninstall      remove Zuli; plugs, schedules and pairings are kept
  -h, --help           show this
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --port|--version|--ref) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; } ;;
    esac
    case "$1" in
      -y|--yes) OPT_YES=1 ;;
      --homekit) OPT_HOMEKIT=1 ;; --no-homekit) OPT_HOMEKIT=0 ;;
      --matter) OPT_MATTER=1 ;; --no-matter) OPT_MATTER=0 ;;
      --autostart) OPT_AUTOSTART=1 ;; --no-autostart) OPT_AUTOSTART=0 ;;
      --port) OPT_PORT=$2; shift ;;
      --version) OPT_VERSION=$2; shift ;;
      --ref) OPT_REF=$2 OPT_SOURCE=1; shift ;;
      --from-source) OPT_SOURCE=1 ;;
      --reinstall) OPT_REINSTALL=1 ;;
      --uninstall) OPT_UNINSTALL=1 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
  done
}

main() {
  parse_args "$@"
  setup_ui
  trap cleanup EXIT
  trap 'exit 130' INT TERM HUP
  banner

  section "Checking this machine"
  detect_system
  [ "$INTERACTIVE" = 1 ] || [ "$OPT_YES" = 1 ] ||
    die "There is no terminal to ask questions on." "To accept the defaults, add: | bash -s -- --yes"
  LOG=$(mktemp /tmp/zuli-install.XXXXXX) && WORK=$(mktemp -d /var/tmp/zuli-install.XXXXXX) ||
    die "Could not create temporary files."
  if [ "$OPT_UNINSTALL" = 1 ]; then uninstall; return; fi
  detect_existing
  detect_version

  ask_everything
  plan_downloads
  get_sudo
  if [ "$BUILD" = 1 ] || [ "$GET_NODE" = 1 ] || [ -n "$APT" ]; then get_files; fi
  install_all
  finish
}

main "$@"
exit $?
