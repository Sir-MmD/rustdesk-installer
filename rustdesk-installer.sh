#!/usr/bin/env bash
#
#   RustDesk Installer (rustdesk-installer)
#   Installs the latest self-hosted RustDesk Server (hbbs + hbbr) on any Linux
#   distribution and runs it as startup services. It never installs packages:
#   it only uses tools the system already has.
#
#   Run it straight from the web:
#       curl -fsSL https://<host>/rustdesk-installer.sh | bash
#       wget -qO- https://<host>/rustdesk-installer.sh | bash
#   Uninstall:
#       curl -fsSL https://<host>/rustdesk-installer.sh | bash -s -- --uninstall
#   or from a file:
#       bash rustdesk-installer.sh [--uninstall]
#
#   --uninstall is the only option. Everything else is asked interactively.
#   Run it as a normal user: it asks for root through sudo, doas or su.
#
#   Everything lives in functions and "main" runs on the last line, so a
#   download cut short by the network never runs half a script.

# This guard stays POSIX so "curl ... | sh" fails with a clear message.
if [ -z "${BASH_VERSION:-}" ]; then
    if [ -f "$0" ] && command -v bash >/dev/null 2>&1; then exec bash "$0" "$@"; fi
    printf 'error: rustdesk-installer needs bash, run it as: curl -fsSL <url> | bash\n' >&2
    exit 1
fi

rdi_globals() {
    APP_ID="rustdesk-installer"
    APP_VERSION="1.0.0"
    UA="$APP_ID/$APP_VERSION"

    PKG="rustdesk-server"
    GH_REPO="rustdesk/rustdesk-server"
    GH_URL="https://github.com/$GH_REPO"
    GH_API="https://api.github.com/repos/$GH_REPO/releases/latest"

    INSTALL_DIR="/opt/rustdesk-server"
    BIN_DIR="$INSTALL_DIR/bin"
    LIB_DIR="$INSTALL_DIR/lib"
    LIB_SCRIPT="$LIB_DIR/rustdesk-installer.sh"
    LIBEXEC="$INSTALL_DIR/libexec"
    BACKUP_DIR="$INSTALL_DIR/backup"
    STATE_FILE="$INSTALL_DIR/installer.state"
    DATA_DIR="/var/lib/rustdesk-server"
    LOG_DIR="/var/log/rustdesk-server"
    LOG_FILE="/var/log/rustdesk-installer.log"
    SVC_USER="rustdesk"
    SVC_HBBS="rustdesk-hbbs"
    SVC_HBBR="rustdesk-hbbr"
    SVC_UPD="rustdesk-updater"
    SVC_FW="rustdesk-firewall"
    SVC_SUP="rustdesk-server"
    TCP_PORTS="21115-21119"
    UDP_PORTS="21116"
    UPDATE_EVERY=1800
    MARKER="Managed by rustdesk-installer"
    RUN_DIR=/run
    [[ -d /run ]] || RUN_DIR=/var/run
    SUP_PID="$RUN_DIR/rustdesk-server.pid"

    MODE="install"
    INTERACTIVE=0
    QUIET=0
    LOCK_FILE=""
    LOCK_HELD=0
    WORK_DIR=""
    BG_PID=""
    ELEVATE_TMP=""
    COLS=80
    TW=52
    BAR_QUIET=0
    CANDY_LAST=-1
    CANDY_MOUTH=0
    DL=""
    INIT=""
    INIT_NOTE=""
    SV_DIR=""
    RUNSV_DIR=""
    OPENRC_RUN=""

    # State of an existing install (read from STATE_FILE)
    INSTALLED=0
    S_VERSION=""
    S_HOST=""
    S_FIREWALL="none"
    S_RUN_AS=""
    S_INIT=""
    S_DATE=""
    S_AUTO_UPDATE=0
    S_BOOT_HOOK=""

    # Latest release (filled by rdi_sync)
    LATEST=""
    ASSET=""
    ASSET_URL=""
    ASSET_SIZE=0
    ASSET_SHA=""

    # Choices of this run
    HOST=""
    FIREWALL="none"
    RUN_AS=""
    RUN_GROUP=""
    AUTO_UPDATE=0
    BOOT_HOOK=""
    ACTION="install"

    # Download helpers for systems without curl or wget
    PY_FETCH='import sys, shutil, urllib.request
url, out, agent, tmo = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
res = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": agent}), timeout=tmo)
dst = sys.stdout.buffer if out == "-" else open(out, "wb")
shutil.copyfileobj(res, dst)
dst.flush()'
    PY_LOCATION='import sys, urllib.request, urllib.error
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None
try:
    urllib.request.build_opener(NoRedirect).open(urllib.request.Request(sys.argv[1], headers={"User-Agent": sys.argv[2]}), timeout=30)
except urllib.error.HTTPError as e:
    print(e.headers.get("Location", ""))'
    PL_FETCH='use strict; use HTTP::Tiny;
my ($url, $out, $agent, $tmo) = @ARGV;
my $fh;
if ($out eq "-") { $fh = \*STDOUT } else { open($fh, ">", $out) or die "$out: $!\n" }
binmode $fh;
my $r = HTTP::Tiny->new(agent => $agent, timeout => $tmo)->get($url, { data_callback => sub { print {$fh} $_[0] } });
close $fh unless $out eq "-";
die "$r->{status} $r->{reason}\n" unless $r->{success};'
    PL_LOCATION='use HTTP::Tiny; my $r = HTTP::Tiny->new(agent => $ARGV[1], max_redirect => 0)->request("HEAD", $ARGV[0]); print $r->{headers}{location} || "";'
}

# ----------------------------------------------------------------------------
#  Output, pacman style
# ----------------------------------------------------------------------------

rdi_colors() {
    USE_COLOR=0
    if [[ -n ${RDI_COLOR:-} ]]; then
        USE_COLOR=$RDI_COLOR
    elif [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then
        USE_COLOR=1
    fi
    if ((USE_COLOR)); then
        BOLD=$'\e[0;1m' RESET=$'\e[0m' BLUE=$'\e[1;34m' GREEN=$'\e[1;32m'
        YELLOW=$'\e[1;33m' RED=$'\e[1;31m' GREY=$'\e[0;37m' CYAN=$'\e[1;36m'
    else
        BOLD="" RESET="" BLUE="" GREEN="" YELLOW="" RED="" GREY="" CYAN=""
    fi
}

msg()     { printf '%s::%s%s %s%s\n' "$BLUE" "$RESET" "$BOLD" "$*" "$RESET"; }
msg2()    { printf '%s==>%s%s %s%s\n' "$GREEN" "$RESET" "$BOLD" "$*" "$RESET"; }
plain()   { printf '%s\n' "$*"; }
warn()    { printf '%swarning:%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
err()     { printf '%serror:%s %s\n' "$RED" "$RESET" "$*" >&2; }
die()     { err "$*"; exit 1; }
have()    { command -v "$1" >/dev/null 2>&1; }
cur_hide(){ [[ -t 1 ]] && ((USE_COLOR)) && printf '\e[?25l'; return 0; }
cur_show(){ [[ -t 1 ]] && ((USE_COLOR)) && printf '\e[?25h'; return 0; }

logline() {
    [[ -w ${LOG_FILE%/*} ]] || return 0
    printf '[%s] [RDI] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" >>"$LOG_FILE" 2>/dev/null
    return 0
}

# "RustDesk" in blue, "Installer" in bold (each line splits at column 34),
# with the version at the end of the last line
rdi_banner() {
    local l n=0
    printf '\n'
    while IFS= read -r l; do
        n=$((n + 1))
        printf '%s%s%s%s%s' "$BLUE" "${l:0:34}" "$BOLD" "${l:34}" "$RESET"
        ((n == 4)) && printf '  %sv%s%s' "$GREEN" "$APP_VERSION" "$RESET"
        printf '\n'
    done <<'BANNER'
 ___         _   ___         _     ___         _        _ _
| _ \_  _ __| |_|   \ ___ __| |__ |_ _|_ _  __| |_ __ _| | |___ _ _
|   / || (_-<  _| |) / -_|_-< / /  | || ' \(_-<  _/ _` | | / -_) '_|
|_|_\\_,_/__/\__|___/\___/__/_\_\ |___|_||_/__/\__\__,_|_|_\___|_|
BANNER
    printf '\n Self-hosted RustDesk Server (hbbs + hbbr) for Linux\n\n'
}

rdi_cols() {
    local c=""
    c=$({ stty size </dev/tty; } 2>/dev/null) && c=${c##* }
    [[ $c =~ ^[0-9]+$ ]] || c=$(tput cols 2>/dev/null)
    [[ $c =~ ^[0-9]+$ ]] || c=${COLUMNS:-80}
    [[ $c =~ ^[0-9]+$ ]] || c=80
    ((c < 50)) && c=50
    ((c > 110)) && c=110
    COLS=$c
    TW=$((COLS * 65 / 100))
}

# human SIZE_IN_BYTES [DECIMALS] -> HUMAN ("5.74 MiB")
human() {
    local b=${1:-0} p=${2:-2} u=B d=1 t m
    if ((b >= 1073741824)); then u=GiB d=1073741824
    elif ((b >= 1048576)); then u=MiB d=1048576
    elif ((b >= 1024)); then u=KiB d=1024
    fi
    if [[ $u == B ]]; then printf -v HUMAN '%d B' "$b"; return; fi
    ((p == 1)) && m=10 || m=100
    t=$(((b * m + d / 2) / d))
    printf -v HUMAN "%d.%0${p}d %s" $((t / m)) $((t % m)) "$u"
}

now_ms() {
    if [[ -n ${EPOCHREALTIME:-} ]]; then
        local t=${EPOCHREALTIME//[!0-9]/}
        NOW_MS=$((10#$t / 1000))
    else
        NOW_MS=$(($(date +%s) * 1000))
    fi
}

nap() { sleep "$1" 2>/dev/null || sleep 1; }

# ILoveCandy progress bar (Pac-Man eats the dots): candy PCT WIDTH -> BAR
candy() {
    local pct=$1 w=$2 hash i out=""
    ((pct > 100)) && pct=100
    hash=$((pct * w / 100))
    if ((hash != CANDY_LAST)); then
        CANDY_LAST=$hash
        CANDY_MOUTH=$((1 - CANDY_MOUTH))
    fi
    for ((i = w; i > 0; i--)); do
        if ((i > w - hash)); then
            out+="-"
        elif ((i == w - hash)); then
            if ((CANDY_MOUTH)); then out+="${YELLOW}C${RESET}"; else out+="${YELLOW}c${RESET}"; fi
        elif ((i % 3 == 0)); then
            out+="${GREY}o${RESET}"
        else
            out+=" "
        fi
    done
    BAR=$out
}

# draw LEFT_TEXT PCT: one pacman progress line, redrawn in place
draw() {
    local left=$1 pct=$2 bw
    bw=$((COLS - TW - 9))
    candy "$pct" "$bw"
    printf '\r%-*.*s [%s] %3d%%' "$TW" "$TW" "$left" "$BAR" "$pct"
}

steplog_flush() { # RC: show the tail of the step log on failure, keep it in the log file
    if (($1 != 0 && !BAR_QUIET && !QUIET)) && [[ -s $WORK_DIR/step.log ]]; then
        tail -n 12 "$WORK_DIR/step.log" | sed 's/^/    /' >&2
    fi
    cat "$WORK_DIR/step.log" >>"$LOG_FILE" 2>/dev/null
    : >"$WORK_DIR/step.log"
}

# bar LABEL CMD...: run CMD in the background behind an animated bar.
# CMD runs in a subshell, so it cannot set variables: use files for results.
bar() {
    local label=$1 pct=0 pid rc
    shift
    CANDY_LAST=-1
    if ((QUIET)); then
        ("$@") </dev/null >>"$WORK_DIR/step.log" 2>&1 3<&-
        rc=$?
        steplog_flush "$rc"
        return "$rc"
    fi
    if [[ -t 1 ]]; then
        cur_hide
        ("$@") </dev/null >>"$WORK_DIR/step.log" 2>&1 3<&- &
        pid=$!
        BG_PID=$pid
        while kill -0 "$pid" 2>/dev/null; do
            draw "$label" "$pct"
            ((pct < 90)) && pct=$((pct + (90 - pct) / 5 + 1))
            nap 0.06
        done
        wait "$pid"
        rc=$?
        BG_PID=""
        if ((rc == 0)); then
            while ((pct < 100)); do
                pct=$((pct + 20))
                ((pct > 100)) && pct=100
                draw "$label" "$pct"
                nap 0.02
            done
        else
            draw "$label" "$pct"
        fi
        printf '\n'
        cur_show
    else
        ("$@") </dev/null >>"$WORK_DIR/step.log" 2>&1 3<&-
        rc=$?
        if ((rc == 0)); then draw "$label" 100; else draw "$label" 0; fi
        printf '\n'
    fi
    steplog_flush "$rc"
    return "$rc"
}

# hook "(i/n) Text..." CMD...: a post-transaction hook line, output kept in the log
hook() {
    local text=$1 rc
    shift
    ((QUIET)) || printf '%s\n' "$text"
    "$@" </dev/null >>"$WORK_DIR/step.log" 2>&1 3<&-
    rc=$?
    steplog_flush "$rc"
    return "$rc"
}

# ----------------------------------------------------------------------------
#  Prompts (read from the terminal even when the script itself comes from a pipe)
# ----------------------------------------------------------------------------

rdi_tty() {
    INTERACTIVE=0
    if (exec 3</dev/tty) 2>/dev/null; then
        exec 3</dev/tty
        INTERACTIVE=1
    fi
}

# ask_yn QUESTION DEFAULT(Y|N): returns 0 for yes
ask_yn() {
    local q=$1 def=$2 hint ans=""
    if [[ $def == Y ]]; then hint="[Y/n]"; else hint="[y/N]"; fi
    printf '%s::%s%s %s %s%s ' "$BLUE" "$RESET" "$BOLD" "$q" "$hint" "$RESET"
    if ((INTERACTIVE)); then
        IFS= read -r ans <&3 || ans=""
    else
        printf '\n'
    fi
    ans=${ans:-$def}
    case $ans in
        [Yy] | [Yy][Ee][Ss]) return 0 ;;
        *) return 1 ;;
    esac
}

# ask_input QUESTION DEFAULT -> ANSWER
ask_input() {
    local q=$1 def=$2 ans=""
    if [[ -n $def ]]; then
        printf '%s::%s%s %s [%s]:%s ' "$BLUE" "$RESET" "$BOLD" "$q" "$def" "$RESET"
    else
        printf '%s::%s%s %s:%s ' "$BLUE" "$RESET" "$BOLD" "$q" "$RESET"
    fi
    if ((INTERACTIVE)); then
        IFS= read -r ans <&3 || ans=""
    else
        printf '\n'
    fi
    ans=${ans#"${ans%%[![:space:]]*}"}
    ans=${ans%"${ans##*[![:space:]]}"}
    ANSWER=${ans:-$def}
}

# ask_number DEFAULT MAX -> ANSWER (pacman "Enter a number" style)
ask_number() {
    local def=$1 max=$2 ans=""
    while :; do
        printf '\n%sEnter a number (default=%s):%s ' "$BOLD" "$def" "$RESET"
        if ((INTERACTIVE)); then
            IFS= read -r ans <&3 || ans=""
        else
            printf '\n'
        fi
        ans=${ans:-$def}
        if [[ $ans =~ ^[0-9]+$ ]] && ((ans >= 1 && ans <= max)); then
            ANSWER=$ans
            return 0
        fi
        err "invalid value: $ans is not between 1 and $max"
        ((INTERACTIVE)) || { ANSWER=$def; return 0; }
    done
}

# ----------------------------------------------------------------------------
#  Root, locking, cleanup
# ----------------------------------------------------------------------------

shq() { local s=${1//\'/\'\\\'\'}; printf "'%s'" "$s"; }

shq_all() { local a out=""; for a in "$@"; do out+=" $(shq "$a")"; done; printf '%s' "${out# }"; }

# The whole installer rebuilt from its loaded functions (works for "curl | bash" too)
rdi_serialize() { # EXTRA_LINES...
    printf '#!/usr/bin/env bash\n'
    printf '# %s %s. %s.\n' "$APP_ID" "$APP_VERSION" "$MARKER"
    declare -f
    printf '%s\n' "$@"
    printf 'main "$@"\n'
}

rdi_elevate() {
    ((EUID == 0)) && return 0
    local tool="" rc=0
    if have sudo; then tool=sudo
    elif have doas; then tool=doas
    elif have su; then tool=su
    else die "you cannot perform this operation unless you are root (no sudo, doas or su found)"
    fi
    msg "Root privileges are required, requesting them with $tool..."

    ELEVATE_TMP=$(mktemp "${TMPDIR:-/tmp}/rustdesk-installer.XXXXXXXX") || die "could not create a temporary file"
    trap 'rm -f "$ELEVATE_TMP"' EXIT
    trap 'rm -f "$ELEVATE_TMP"; exit 130' INT TERM HUP
    rdi_serialize "RDI_ELEVATED=1" "RDI_COLOR=$USE_COLOR" >"$ELEVATE_TMP" || die "could not write $ELEVATE_TMP"
    chmod 0644 "$ELEVATE_TMP"

    case $tool in
        sudo) sudo -- "$BASH" "$ELEVATE_TMP" "$@" || rc=$? ;;
        doas) doas -- "$BASH" "$ELEVATE_TMP" "$@" || rc=$? ;;
        su) su root -c "$(shq_all "$BASH" "$ELEVATE_TMP" "$@")" || rc=$? ;;
    esac
    rm -f "$ELEVATE_TMP"
    exit "$rc"
}

lock_take() {
    local dir=$RUN_DIR pid
    [[ -d $dir && -w $dir ]] || dir=/tmp
    LOCK_FILE="$dir/rustdesk-installer.lck"
    if (set -o noclobber; printf '%s\n' "$$" >"$LOCK_FILE") 2>/dev/null; then
        LOCK_HELD=1
        return 0
    fi
    pid=$(cat "$LOCK_FILE" 2>/dev/null)
    if [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
        return 1
    fi
    rm -f "$LOCK_FILE"
    if (set -o noclobber; printf '%s\n' "$$" >"$LOCK_FILE") 2>/dev/null; then
        LOCK_HELD=1
        return 0
    fi
    return 1
}

rdi_lock() {
    lock_take && return 0
    err "failed to init transaction (unable to lock database)"
    err "could not lock database: File exists"
    plain "  if you're sure $APP_ID is not already running, you"
    plain "  can remove $LOCK_FILE"
    exit 1
}

rdi_cleanup() {
    [[ -n $BG_PID ]] && kill "$BG_PID" 2>/dev/null
    [[ -n $WORK_DIR && -d $WORK_DIR ]] && rm -rf "$WORK_DIR"
    rmdir "$INSTALL_DIR" 2>/dev/null
    ((LOCK_HELD)) && rm -f "$LOCK_FILE"
    cur_show
    return 0
}

rdi_interrupt() {
    trap - INT TERM HUP
    printf '\n'
    err "interrupt signal received"
    logline "interrupted"
    exit 130
}

# rdi_workdir [BASE]: a private work directory. Installs use one under /opt
# because /tmp is often mounted noexec and hbbs gets a test run.
rdi_workdir() {
    local base=${1:-${TMPDIR:-/tmp}}
    mkdir -p "$base" 2>/dev/null
    WORK_DIR=$(mktemp -d "$base/.rustdesk-installer.XXXXXXXX" 2>/dev/null) ||
        WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/rustdesk-installer.XXXXXXXX") || return 1
    : >"$WORK_DIR/step.log"
}

# ----------------------------------------------------------------------------
#  Platform
# ----------------------------------------------------------------------------

proc_running() { # NAME: is a process with this command name running?
    local f c
    for f in /proc/[0-9]*/comm; do
        { read -r c <"$f"; } 2>/dev/null || continue
        [[ $c == "$1" ]] && return 0
    done
    return 1
}

bin_pids() { # PATH: pids of the processes running this executable
    local d e
    for d in /proc/[0-9]*; do
        e=$(readlink "$d/exe" 2>/dev/null) || continue
        [[ $e == "$1" || $e == "$1 (deleted)" ]] && printf '%s\n' "${d#/proc/}"
    done
    return 0
}

rdi_detect_arch() {
    local m
    m=$(uname -m)
    case $m in
        x86_64 | amd64) ARCH=x86_64 ASSET_ARCH=amd64 ;;
        aarch64 | arm64 | armv8b | armv8l*) ARCH=aarch64 ASSET_ARCH=arm64v8 ;;
        armv7* | armhf) ARCH=armv7h ASSET_ARCH=armv7 ;;
        i386 | i486 | i586 | i686) ARCH=i686 ASSET_ARCH=i386 ;;
        *) die "unsupported architecture: $m (RustDesk Server is built for x86_64, i686, aarch64 and armv7)" ;;
    esac
    # A 64-bit ARM CPU running a 32-bit kernel reports armv8l: use armv7 there.
    [[ $m == armv8l* && $(getconf LONG_BIT 2>/dev/null) == 32 ]] && ARCH=armv7h ASSET_ARCH=armv7
    ASSET="rustdesk-server-linux-$ASSET_ARCH.zip"
}

detect_runit_dirs() {
    if [[ -d /etc/runit/runsvdir/default && -d /etc/runit/sv ]]; then
        SV_DIR=/etc/runit/sv RUNSV_DIR=/etc/runit/runsvdir/default
    elif [[ -d /var/service ]]; then
        SV_DIR=/etc/sv RUNSV_DIR=/var/service
    elif [[ -d /etc/service ]]; then
        SV_DIR=/etc/sv RUNSV_DIR=/etc/service
    elif [[ -d /service ]]; then
        SV_DIR=/etc/sv RUNSV_DIR=/service
    else
        return 1
    fi
}

# Picks the way startup services are created on this system
rdi_detect_init() {
    INIT_NOTE=""
    if [[ -d /run/systemd/system ]] && have systemctl; then
        INIT=systemd
        if [[ ! -w /etc/systemd/system ]]; then
            INIT=generic
            INIT_NOTE="/etc/systemd/system is read-only here (NixOS?), using the built-in supervisor"
        fi
    elif have rc-service && have rc-update && [[ -d /run/openrc || -d /var/run/openrc ]]; then
        INIT=openrc
    elif have sv && have runsvdir && proc_running runsvdir && detect_runit_dirs; then
        INIT=runit
    elif have dinitctl && [[ -d /etc/dinit.d ]] && proc_running dinit; then
        INIT=dinit
    elif [[ -d /etc/init.d ]] && { have update-rc.d || have chkconfig || have insserv ||
        [[ -d /etc/rc3.d || -d /etc/rc.d/rc3.d ]]; }; then
        INIT=sysv
    else
        INIT=generic
    fi
    OPENRC_RUN=$(command -v openrc-run 2>/dev/null)
    [[ -n $OPENRC_RUN ]] || OPENRC_RUN=/sbin/openrc-run
    return 0
}

init_label() {
    case $1 in
        systemd) printf 'systemd' ;;
        openrc) printf 'OpenRC' ;;
        runit) printf 'runit' ;;
        dinit) printf 'dinit' ;;
        sysv) printf 'SysV init' ;;
        *) printf 'built-in supervisor' ;;
    esac
}

# Picks a download tool among the ones already installed
rdi_pick_downloader() {
    DL=""
    if have curl; then DL=curl
    elif have wget; then
        if wget --version 2>/dev/null | grep -qi 'gnu wget'; then DL=wget; else DL=bbwget; fi
    elif have busybox && busybox --list 2>/dev/null | grep -qx wget; then DL=busybox
    elif have python3; then DL=python3
    elif have perl && perl -MHTTP::Tiny -e 'exit(HTTP::Tiny->can_ssl ? 0 : 1)' >/dev/null 2>&1; then DL=perl
    fi
    [[ -n $DL ]]
}

has_gzip() { have gzip || { have busybox && busybox --list 2>/dev/null | grep -qx gzip; }; }

gunzip_c() { if have gzip; then gzip -dc; else busybox gzip -dc; fi; }

rdi_resolve_deps() {
    local t missing=()
    plain "resolving dependencies..."
    for t in awk sed grep od head tail find mktemp chmod chown id cp mv; do
        have "$t" || missing+=("$t")
    done
    if ! has_gzip && ! have unzip && ! have bsdtar && ! have python3; then
        missing+=("gzip")
    fi
    if ((${#missing[@]})); then
        err "missing required tools: ${missing[*]}"
        plain "   $APP_ID does not install packages, these come with every base system"
        exit 1
    fi
}

# ----------------------------------------------------------------------------
#  Network
# ----------------------------------------------------------------------------

# fetch URL DEST [TIMEOUT]: download URL to DEST ("-" for stdout)
fetch() {
    local url=$1 out=$2 t=${3:-}
    case $DL in
        curl)
            if [[ -n $t ]]; then
                curl -fsSL --connect-timeout 20 --retry 2 --max-time "$t" -A "$UA" -o "$out" "$url"
            else
                curl -fsSL --connect-timeout 20 --retry 2 -A "$UA" -o "$out" "$url"
            fi
            ;;
        wget) wget -q -T "${t:-30}" -t 3 -U "$UA" -O "$out" "$url" ;;
        bbwget) wget -q -T "${t:-30}" -U "$UA" -O "$out" "$url" ;;
        busybox) busybox wget -q -T "${t:-30}" -U "$UA" -O "$out" "$url" ;;
        python3) python3 -I -c "$PY_FETCH" "$url" "$out" "$UA" "${t:-60}" ;;
        perl) perl -e "$PL_FETCH" "$url" "$out" "$UA" "${t:-60}" ;;
        *) return 1 ;;
    esac
}

# redirect_location URL: the Location header of URL, without following it
redirect_location() {
    local loc=""
    case $DL in
        curl) loc=$(curl -fsS -o /dev/null -A "$UA" --connect-timeout 15 --max-time 30 -w '%{redirect_url}' "$1" 2>/dev/null) ;;
        wget) loc=$(wget -S --spider --max-redirect=0 -T 30 -U "$UA" "$1" 2>&1 | awk 'tolower($1) == "location:" {print $2; exit}') ;;
        bbwget) loc=$(wget -S --spider -T 30 -U "$UA" "$1" 2>&1 | awk 'tolower($1) == "location:" {print $2; exit}') ;;
        busybox) loc=$(busybox wget -S --spider -T 30 -U "$UA" "$1" 2>&1 | awk 'tolower($1) == "location:" {print $2; exit}') ;;
        python3) loc=$(python3 -I -c "$PY_LOCATION" "$1" "$UA" 2>/dev/null) ;;
        perl) loc=$(perl -e "$PL_LOCATION" "$1" "$UA" 2>/dev/null) ;;
    esac
    printf '%s' "${loc%$'\r'}"
}

file_size() {
    local s
    s=$(stat -c %s "$1" 2>/dev/null) || s=$(wc -c <"$1" 2>/dev/null)
    s=${s//[!0-9]/}
    printf '%s' "${s:-0}"
}

sha256_of() {
    if have sha256sum; then sha256sum "$1" | awk '{print $1}'
    elif have shasum; then shasum -a 256 "$1" | awk '{print $1}'
    elif have openssl; then openssl dgst -sha256 -r "$1" | awk '{print $1}'
    elif have busybox && busybox --list 2>/dev/null | grep -qx sha256sum; then busybox sha256sum "$1" | awk '{print $1}'
    else return 1
    fi
}

# parse_release ASSET_NAME < release.json -> "tag|url|size|sha256"
parse_release() {
    awk -v want="$1" '
        function val(s) {
            sub(/^[^:]*:[ \t]*/, "", s)
            sub(/[ \t]*,?[ \t]*$/, "", s)
            gsub(/^"|"$/, "", s)
            return s
        }
        {
            gsub(/[{}]/, "\n")
            gsub(/,[ \t]*"/, ",\n\"")
            n = split($0, L, "\n")
            for (i = 1; i <= n; i++) {
                l = L[i]
                if (l ~ /^[[ \t]*"tag_name"[ \t]*:/ && tag == "") tag = val(l)
                else if (l ~ /^[[ \t]*"name"[ \t]*:/) cur = val(l)
                else if (cur == want && l ~ /^[[ \t]*"size"[ \t]*:/) size = val(l)
                else if (cur == want && l ~ /^[[ \t]*"digest"[ \t]*:/) { d = val(l); if (d ~ /^sha256:/) sha = substr(d, 8) }
                else if (cur == want && l ~ /^[[ \t]*"browser_download_url"[ \t]*:/) url = val(l)
            }
        }
        END { printf "%s|%s|%s|%s\n", tag, url, size, sha }'
}

detect_public_ip() {
    local ip="" u
    for u in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
        ip=$(fetch "$u" - 6 2>/dev/null)
        ip=${ip//[[:space:]]/}
        [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && { printf '%s' "$ip"; return 0; }
    done
    detect_local_ip
}

detect_local_ip() {
    local ip=""
    if have ip; then
        ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')
    fi
    [[ -z $ip ]] && have hostname && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    printf '%s' "$ip"
}

# ----------------------------------------------------------------------------
#  Zip extraction with nothing but gzip: each deflate entry of the zip gets a
#  gzip header and trailer (its CRC32 and size come from the central
#  directory), so gzip also verifies every file it unpacks.
# ----------------------------------------------------------------------------

# zip_entries ZIP -> "method crc csize usize offset name" for each entry
zip_entries() {
    local zip=$1 size tl eocd cnt cdoff cdsize
    size=$(file_size "$zip")
    ((size >= 22)) || return 1
    tl=$((size < 65558 ? size : 65558))
    eocd=$(tail -c "$tl" "$zip" | od -A n -t u1 -v | LC_ALL=C awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        END {
            for (p = n - 22; p >= 0; p--)
                if (b[p] == 80 && b[p + 1] == 75 && b[p + 2] == 5 && b[p + 3] == 6) break
            if (p < 0) exit 1
            print b[p + 10] + b[p + 11] * 256,
                b[p + 16] + b[p + 17] * 256 + b[p + 18] * 65536 + b[p + 19] * 16777216,
                b[p + 12] + b[p + 13] * 256 + b[p + 14] * 65536 + b[p + 15] * 16777216
        }') || return 1
    read -r cnt cdoff cdsize <<<"$eocd"
    [[ $cdsize =~ ^[0-9]+$ && $cnt =~ ^[0-9]+$ ]] && ((cdoff + cdsize <= size)) || return 1
    tail -c +$((cdoff + 1)) "$zip" 2>/dev/null | head -c "$cdsize" | od -A n -t u1 -v | LC_ALL=C awk '
        function u16(o) { return b[o] + b[o + 1] * 256 }
        function u32(o) { return b[o] + b[o + 1] * 256 + b[o + 2] * 65536 + b[o + 3] * 16777216 }
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        END {
            p = 0
            while (p + 46 <= n && b[p] == 80 && b[p + 1] == 75 && b[p + 2] == 1 && b[p + 3] == 2) {
                nl = u16(p + 28); xl = u16(p + 30); cl = u16(p + 32)
                name = ""
                for (i = 0; i < nl; i++) name = name sprintf("%c", b[p + 46 + i])
                print u16(p + 10), u32(p + 16), u32(p + 20), u32(p + 24), u32(p + 42), name
                p += 46 + nl + xl + cl
            }
        }'
}

le32() { # VALUE: 4 bytes, little endian
    local v=$1
    printf "\\$(printf %03o $((v & 255)))\\$(printf %03o $(((v >> 8) & 255)))\\$(printf %03o $(((v >> 16) & 255)))\\$(printf %03o $(((v >> 24) & 255)))"
}

# zip_extract_entry ZIP METHOD CRC CSIZE USIZE OFFSET OUT
zip_extract_entry() {
    local zip=$1 method=$2 crc=$3 cs=$4 us=$5 off=$6 out=$7 h data
    read -ra h <<<"$(tail -c +$((off + 1)) "$zip" 2>/dev/null | head -c 30 | od -A n -t u1 -v | tr '\n' ' ')"
    [[ ${h[0]:-} == 80 && ${h[1]:-} == 75 && ${h[2]:-} == 3 && ${h[3]:-} == 4 ]] || return 1
    data=$((off + 30 + h[26] + h[27] * 256 + h[28] + h[29] * 256))
    case $method in
        0) tail -c +$((data + 1)) "$zip" 2>/dev/null | head -c "$cs" >"$out" || return 1 ;;
        8)
            {
                printf '\037\213\010\000\000\000\000\000\000\003'
                tail -c +$((data + 1)) "$zip" 2>/dev/null | head -c "$cs"
                le32 "$crc"
                le32 $((us % 4294967296))
            } | gunzip_c >"$out" || return 1
            ;;
        *) return 1 ;;
    esac
    [[ $(file_size "$out") == "$us" ]]
}

# zip_extract ZIP DEST NAME...: unpack the entries whose file name is NAME into DEST
zip_extract() {
    local zip=$1 dest=$2 list method crc cs us off name base want ok=1 tmp
    shift 2
    mkdir -p "$dest" || return 1
    if has_gzip && list=$(zip_entries "$zip") && [[ -n $list ]]; then
        while read -r method crc cs us off name; do
            base=${name##*/}
            for want in "$@"; do
                [[ $base == "$want" ]] || continue
                zip_extract_entry "$zip" "$method" "$crc" "$cs" "$us" "$off" "$dest/$base" || ok=0
            done
        done <<<"$list"
        ((ok)) && [[ -f $dest/$1 ]] && return 0
    fi
    # Fallback to an unzip tool when one happens to be installed
    tmp="$dest/.unzip"
    rm -rf "$tmp" && mkdir -p "$tmp" || return 1
    if have unzip; then unzip -qo "$zip" -d "$tmp"
    elif have bsdtar; then bsdtar -xf "$zip" -C "$tmp"
    elif have busybox && busybox --list 2>/dev/null | grep -qx unzip; then busybox unzip -qo "$zip" -d "$tmp"
    elif have python3; then python3 -I -m zipfile -e "$zip" "$tmp"
    else return 1
    fi || return 1
    for want in "$@"; do
        name=$(find "$tmp" -type f -name "$want" | head -n1)
        [[ -n $name ]] && mv -f "$name" "$dest/$want"
    done
    rm -rf "$tmp"
    [[ -f $dest/$1 ]]
}

# ----------------------------------------------------------------------------
#  State of an existing install
# ----------------------------------------------------------------------------

rdi_load_state() {
    INSTALLED=0
    S_VERSION="" S_HOST="" S_FIREWALL=none S_RUN_AS="" S_INIT="" S_DATE="" S_AUTO_UPDATE=0 S_BOOT_HOOK=""
    if [[ -f $STATE_FILE ]]; then
        INSTALLED=1
        local k v
        while IFS='=' read -r k v; do
            case $k in
                VERSION) S_VERSION=$v ;;
                HOST) S_HOST=$v ;;
                FIREWALL) S_FIREWALL=$v ;;
                RUN_AS) S_RUN_AS=$v ;;
                INIT) S_INIT=$v ;;
                DATE) S_DATE=$v ;;
                AUTO_UPDATE) S_AUTO_UPDATE=$v ;;
                BOOT_HOOK) S_BOOT_HOOK=$v ;;
            esac
        done <"$STATE_FILE"
    elif [[ -x $BIN_DIR/hbbs ]] || grep -qs "$MARKER" "/etc/systemd/system/$SVC_HBBS.service" \
        "/etc/init.d/$SVC_HBBS" "/etc/init.d/$SVC_SUP" "/etc/dinit.d/$SVC_HBBS"; then
        INSTALLED=1 # leftovers from an interrupted install
    fi
    if ((INSTALLED)) && [[ -z $S_VERSION && -x $BIN_DIR/hbbs ]]; then
        S_VERSION=$("$BIN_DIR/hbbs" --version 2>/dev/null | awk '{print $2}')
    fi
    [[ -n $S_FIREWALL ]] || S_FIREWALL=none
    return 0
}

rdi_save_state() {
    [[ -d $INSTALL_DIR ]] || return 0
    {
        printf '# %s state file, do not edit\n' "$APP_ID"
        printf 'VERSION=%s\nHOST=%s\nFIREWALL=%s\nRUN_AS=%s\nINIT=%s\nDATE=%s\nARCH=%s\nAUTO_UPDATE=%s\nBOOT_HOOK=%s\n' \
            "$LATEST" "$HOST" "$FIREWALL" "$RUN_AS" "$INIT" "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$ARCH" "$AUTO_UPDATE" "$BOOT_HOOK"
    } >"$STATE_FILE.new" && chmod 0644 "$STATE_FILE.new" && mv -f "$STATE_FILE.new" "$STATE_FILE"
}

state_from_saved() { # current choices = what the state file says
    LATEST=$S_VERSION HOST=$S_HOST FIREWALL=$S_FIREWALL RUN_AS=$S_RUN_AS
    AUTO_UPDATE=$S_AUTO_UPDATE BOOT_HOOK=$S_BOOT_HOOK
    [[ -n $S_INIT ]] && INIT=$S_INIT
    RUN_GROUP=$RUN_AS
    [[ $INIT == runit ]] && detect_runit_dirs
    return 0
}

# ----------------------------------------------------------------------------
#  Startup services: one small set of operations for every init system
# ----------------------------------------------------------------------------

supervised() { [[ $INIT == sysv || $INIT == generic ]]; }

# The services this backend manages for hbbs and hbbr
core_services() {
    if supervised; then printf '%s\n' "$SVC_SUP"; else printf '%s\n' "$SVC_HBBS" "$SVC_HBBR"; fi
}

rm_ours() { # FILE...: delete files this installer wrote
    local f
    for f in "$@"; do
        [[ -e $f ]] && grep -qs "$MARKER" "$f" && rm -f "$f"
    done
    return 0
}

rc_links() { # add|del NAME: SysV runlevel links without a helper tool
    local base n d
    for base in /etc/rc.d /etc; do
        for n in 0 1 2 3 4 5 6; do
            d="$base/rc$n.d"
            [[ -d $d ]] || continue
            rm -f "$d/S90$2" "$d/K10$2"
            [[ $1 == add ]] || continue
            case $n in
                2 | 3 | 4 | 5) ln -sf "/etc/init.d/$2" "$d/S90$2" ;;
                *) ln -sf "/etc/init.d/$2" "$d/K10$2" ;;
            esac
        done
    done
}

runit_live_dirs() { # the directories runsvdir watches for this backend
    printf '%s\n' "$RUNSV_DIR"
    if [[ -d /run/runit/service ]] && [[ $(readlink -f /run/runit/service) != "$(readlink -f "$RUNSV_DIR")" ]]; then
        printf '%s\n' /run/runit/service
    fi
}

svc_enable() {
    local d i
    case $INIT in
        systemd) systemctl enable "$1" ;;
        openrc) rc-update show default 2>/dev/null | grep -qw "$1" || rc-update add "$1" default ;;
        runit)
            while read -r d; do ln -sfn "$SV_DIR/$1" "$d/$1"; done < <(runit_live_dirs)
            for ((i = 0; i < 40; i++)); do
                sv status "$RUNSV_DIR/$1" >/dev/null 2>&1 && return 0
                nap 0.25
            done
            return 1
            ;;
        dinit) dinitctl enable "$1" >/dev/null 2>&1 || dinitctl start "$1" ;;
        sysv)
            if have update-rc.d; then update-rc.d "$1" defaults
            elif have chkconfig; then chkconfig --add "$1" && chkconfig "$1" on
            elif have insserv; then insserv "$1"
            else rc_links add "$1"
            fi
            ;;
        generic) boot_hook_add ;;
    esac
}

svc_disable() {
    local d
    case $INIT in
        systemd) systemctl disable "$1" 2>/dev/null ;;
        openrc) rc-update del "$1" default 2>/dev/null ;;
        runit)
            sv down "$RUNSV_DIR/$1" 2>/dev/null
            while read -r d; do rm -f "$d/$1"; done < <(runit_live_dirs)
            ;;
        dinit) dinitctl disable "$1" 2>/dev/null ;;
        sysv)
            if have update-rc.d; then update-rc.d -f "$1" remove
            elif have chkconfig; then chkconfig --del "$1"
            elif have insserv; then insserv -r "$1"
            fi 2>/dev/null
            rc_links del "$1"
            ;;
        generic) boot_hook_remove ;;
    esac
    return 0
}

svc_ctl() { # start|stop|restart NAME
    case $INIT in
        systemd) systemctl "$1" "$2" ;;
        openrc)
            case $1 in
                restart) rc-service "$2" stop >/dev/null 2>&1; rc-service "$2" start ;;
                *) rc-service "$2" "$1" ;;
            esac
            ;;
        runit)
            case $1 in
                start) sv up "$RUNSV_DIR/$2" ;;
                stop) sv down "$RUNSV_DIR/$2" ;;
                restart) sv restart "$RUNSV_DIR/$2" ;;
            esac
            ;;
        dinit)
            case $1 in
                restart) dinitctl stop "$2" >/dev/null 2>&1; dinitctl start "$2" ;;
                *) dinitctl "$1" "$2" ;;
            esac
            ;;
        sysv) "/etc/init.d/$2" "$1" ;;
        generic) "$LIBEXEC/rustdesk-server-ctl" "$1" ;;
    esac
}

svc_state() { # NAME -> active | inactive | failed ...
    case $INIT in
        systemd) systemctl is-active "$1" 2>/dev/null || true ;;
        openrc) rc-service "$1" status >/dev/null 2>&1 && echo active || echo inactive ;;
        runit) sv status "$RUNSV_DIR/$1" 2>/dev/null | grep -q '^run:' && echo active || echo inactive ;;
        dinit) dinitctl list 2>/dev/null | grep -F "] $1" | grep -q '+' && echo active || echo inactive ;;
        sysv) "/etc/init.d/$1" status >/dev/null 2>&1 && echo active || echo inactive ;;
        generic) "$LIBEXEC/rustdesk-server-ctl" status >/dev/null 2>&1 && echo active || echo inactive ;;
        *) echo unknown ;;
    esac
}

svc_enabled() {
    case $INIT in
        systemd) systemctl is-enabled "$1" 2>/dev/null || echo disabled ;;
        openrc) rc-update show default 2>/dev/null | grep -qw "$1" && echo enabled || echo disabled ;;
        runit) [[ -L $RUNSV_DIR/$1 ]] && echo enabled || echo disabled ;;
        dinit) [[ -e /etc/dinit.d/boot.d/$1 ]] && echo enabled || echo "enabled (dinitctl enable)" ;;
        sysv)
            if compgen -G "/etc/rc[2-5].d/S*$1" >/dev/null || compgen -G "/etc/rc.d/rc[2-5].d/S*$1" >/dev/null; then
                echo enabled
            else
                echo disabled
            fi
            ;;
        generic) [[ -n $S_BOOT_HOOK || -n $BOOT_HOOK ]] && echo enabled || echo disabled ;;
    esac
}

svc_remove_files() { # NAME: delete the definition of a service
    case $INIT in
        systemd) rm_ours "/etc/systemd/system/$1.service" "/etc/systemd/system/$1.timer" ;;
        openrc | sysv) rm_ours "/etc/init.d/$1" ;;
        runit) [[ -n $SV_DIR ]] && grep -qs "$MARKER" "$SV_DIR/$1/run" && rm -rf "${SV_DIR:?}/$1" ;;
        dinit)
            if grep -qs "$MARKER" "/etc/dinit.d/$1"; then
                dinitctl unload "$1" >/dev/null 2>&1
                rm -f "/etc/dinit.d/$1"
            fi
            ;;
    esac
    return 0
}

core_state() { # hbbs|hbbr -> active | inactive
    if supervised; then
        [[ -n $(bin_pids "$BIN_DIR/$1") ]] && echo active || echo inactive
    else
        svc_state "rustdesk-$1"
    fi
}

wait_for_key() { # [check]: also give up early when hbbs is not running
    local i
    for ((i = 0; i < 60; i++)); do
        [[ -s $DATA_DIR/id_ed25519.pub ]] && return 0
        if [[ ${1:-} == check ]] && ((i >= 8 && i % 4 == 0)) && [[ $(core_state hbbs) != active ]]; then
            return 1
        fi
        nap 0.25
    done
    return 1
}

# Starts hbbs first: it creates the key pair that hbbr then reads
be_start_core() {
    if supervised; then
        svc_ctl restart "$SVC_SUP" || return 1
        wait_for_key
        return 0
    fi
    svc_ctl restart "$SVC_HBBS" || return 1
    wait_for_key check || return 1
    svc_ctl restart "$SVC_HBBR"
}

be_stop_core() {
    local s
    if supervised; then
        svc_ctl stop "$SVC_SUP" >/dev/null 2>&1
    else
        for s in "$SVC_HBBR" "$SVC_HBBS"; do svc_ctl stop "$s" >/dev/null 2>&1; done
    fi
    return 0
}

be_check_core() {
    local s i
    for ((i = 0; i < 8; i++)); do
        nap 0.5
        [[ $(core_state hbbs) == active && $(core_state hbbr) == active ]] && break
    done
    nap 2
    for s in hbbs hbbr; do
        if [[ $(core_state "$s") != active ]]; then
            echo "$s did not stay running"
            [[ $INIT == systemd ]] && journalctl -u "rustdesk-$s" -n 15 --no-pager 2>/dev/null
            [[ -f $LOG_DIR/$s.log ]] && tail -n 15 "$LOG_DIR/$s.log"
            return 1
        fi
    done
}

# Boot hook for systems whose init is not known: rc.local, then cron @reboot
boot_hook_add() {
    local line="$LIBEXEC/rustdesk-server-ctl start >/dev/null 2>&1 # $MARKER" rc tmp
    for rc in /etc/rc.d/rc.local /etc/rc.local; do
        [[ -f $rc ]] || continue
        if ! grep -qF "$MARKER" "$rc"; then
            tmp=$(mktemp) || return 1
            awk -v blk="$line" '
                { l[NR] = $0 }
                END {
                    last = 0
                    for (i = NR; i > 0; i--) if (l[i] ~ /^[ \t]*exit[ \t]+0[ \t]*$/) { last = i; break }
                    for (i = 1; i <= NR; i++) { if (i == last) print blk; print l[i] }
                    if (!last) print blk
                }' "$rc" >"$tmp" && cat "$tmp" >"$rc"
            rm -f "$tmp"
        fi
        chmod +x "$rc"
        BOOT_HOOK=$rc
        return 0
    done
    if [[ -d /etc/cron.d ]] && { proc_running cron || proc_running crond; } &&
        printf '# %s\n@reboot root %s\n' "$MARKER" "${line%% #*}" >/etc/cron.d/rustdesk-server; then
        chmod 0644 /etc/cron.d/rustdesk-server
        BOOT_HOOK=/etc/cron.d/rustdesk-server
        return 0
    fi
    # Last resort: an rc.local, which most init systems run when it exists
    printf '#!/bin/sh\n%s\nexit 0\n' "$line" >/etc/rc.local || return 1
    chmod 0755 /etc/rc.local
    BOOT_HOOK=/etc/rc.local
}

boot_hook_remove() {
    local rc tmp
    for rc in /etc/rc.d/rc.local /etc/rc.local; do
        [[ -f $rc ]] && grep -qF "$MARKER" "$rc" || continue
        tmp=$(mktemp) || continue
        grep -vF "$MARKER" "$rc" >"$tmp"
        cat "$tmp" >"$rc"
        rm -f "$tmp"
    done
    rm_ours /etc/cron.d/rustdesk-server
    return 0
}

# ----------------------------------------------------------------------------
#  Service files
# ----------------------------------------------------------------------------

write_libexec() {
    local n f m s
    mkdir -p "$LIBEXEC" || return 1
    for n in run-hbbs:run:hbbs run-hbbr:run:hbbr update:update: update-loop:update-loop: \
        firewall-open:fw-open: firewall-close:fw-close: supervise:supervise:; do
        IFS=: read -r f m s <<<"$n"
        {
            printf '#!/bin/sh\n# %s. Re-run the installer instead of editing this file.\n' "$MARKER"
            printf 'RDI_MODE=%s\nRDI_SVC=%s\nexport RDI_MODE RDI_SVC\n' "$m" "$s"
            printf 'exec %s %s\n' "$(shq "$BASH")" "$(shq "$LIB_SCRIPT")"
        } >"$LIBEXEC/$f"
        chmod 0755 "$LIBEXEC/$f"
    done
    write_ctl_script "$LIBEXEC/rustdesk-server-ctl"
}

# Control script for the built-in supervisor (also the SysV init script)
write_ctl_script() {
    cat >"$1" <<EOF
#!/bin/sh
### BEGIN INIT INFO
# Provides:          $SVC_SUP
# Required-Start:    \$network \$remote_fs \$syslog
# Required-Stop:     \$network \$remote_fs \$syslog
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: RustDesk Server (hbbs + hbbr)
### END INIT INFO
# chkconfig: 2345 90 10
# description: RustDesk Server (hbbs + hbbr)
# $MARKER. Re-run the installer instead of editing this file.

PIDFILE="$SUP_PID"
SUPERVISE="$LIBEXEC/supervise"

running() {
    [ -f "\$PIDFILE" ] && kill -0 "\$(cat "\$PIDFILE" 2>/dev/null)" 2>/dev/null
}

case "\$1" in
    start)
        running && exit 0
        if command -v setsid >/dev/null 2>&1; then
            setsid "\$SUPERVISE" </dev/null >/dev/null 2>&1 &
        else
            nohup "\$SUPERVISE" </dev/null >/dev/null 2>&1 &
        fi
        i=0
        while [ \$i -lt 10 ] && ! running; do sleep 1; i=\$((i + 1)); done
        running
        ;;
    stop)
        running || exit 0
        kill "\$(cat "\$PIDFILE")" 2>/dev/null
        i=0
        while [ \$i -lt 30 ] && running; do sleep 1; i=\$((i + 1)); done
        running && kill -9 "\$(cat "\$PIDFILE")" 2>/dev/null
        rm -f "\$PIDFILE"
        exit 0
        ;;
    restart | force-reload)
        "\$0" stop
        "\$0" start
        ;;
    status)
        if running; then echo "$SVC_SUP is running"; exit 0; fi
        echo "$SVC_SUP is stopped"
        exit 3
        ;;
    *)
        echo "usage: \$0 {start|stop|restart|status}"
        exit 2
        ;;
esac
EOF
    chmod 0755 "$1"
}

# The highest open files limit systemd may give a service here: containers
# and VPSes (OpenVZ, LXC) refuse anything above the limit of their PID 1.
nofile_limit() {
    local want=1000000 h n
    h=$(awk '/^Max open files/ {print $5}' /proc/1/limits 2>/dev/null)
    n=$(cat /proc/sys/fs/nr_open 2>/dev/null)
    [[ $h =~ ^[0-9]+$ ]] && ((h < want)) && want=$h
    [[ $n =~ ^[0-9]+$ ]] && ((n < want)) && want=$n
    printf '%s' "$want"
}

systemd_unit() { # NAME DESCRIPTION EXEC AFTER
    local extra=""
    # SD_COMPAT=1: a restricted system refused the limits or the sandboxing
    if [[ ${SD_COMPAT:-0} != 1 ]]; then
        extra="LimitNOFILE=$(nofile_limit)
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true"
    fi
    cat >"/etc/systemd/system/$1.service" <<EOF
# $MARKER. Re-run the installer instead of editing this file.
[Unit]
Description=$2
Documentation=https://rustdesk.com/docs/en/self-host/
After=network-online.target $4
Wants=network-online.target

[Service]
Type=simple
User=$RUN_AS
Group=$RUN_GROUP
WorkingDirectory=$DATA_DIR
ExecStart=$3
Restart=always
RestartSec=5
$extra

[Install]
WantedBy=multi-user.target
EOF
}

openrc_script() { # FILE NAME COMMAND [LOG] [AFTER]
    {
        printf '#!%s\n# %s. Re-run the installer instead of editing this file.\n\n' "$OPENRC_RUN" "$MARKER"
        printf 'name="%s"\n' "$2"
        if have supervise-daemon; then
            printf 'supervisor="supervise-daemon"\nrespawn_delay=5\nrespawn_max=0\n'
        else
            printf 'command_background=true\npidfile="/run/${RC_SVCNAME}.pid"\n'
        fi
        printf 'command="%s"\n' "$3"
        [[ -n ${4:-} ]] && printf 'output_log="%s"\nerror_log="%s"\n' "$4" "$4"
        printf '\ndepend() {\n    use net\n    after firewall%s\n}\n' "${5:+ $5}"
    } >"$1"
    chmod 0755 "$1"
}

write_services() {
    local s
    case $INIT in
        systemd)
            systemd_unit "$SVC_HBBS" "RustDesk ID/Rendezvous Server (hbbs)" "$BIN_DIR/hbbs -r $HOST -k _" "$SVC_FW.service"
            systemd_unit "$SVC_HBBR" "RustDesk Relay Server (hbbr)" "$BIN_DIR/hbbr -k _" "$SVC_HBBS.service"
            if [[ $FIREWALL == iptables || $FIREWALL == nftables ]]; then
                cat >"/etc/systemd/system/$SVC_FW.service" <<EOF
# $MARKER. Re-run the installer instead of editing this file.
[Unit]
Description=RustDesk Server firewall rules ($FIREWALL)
After=network-pre.target iptables.service ip6tables.service nftables.service netfilter-persistent.service
Before=$SVC_HBBS.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$LIBEXEC/firewall-open

[Install]
WantedBy=multi-user.target
EOF
            else
                rm_ours "/etc/systemd/system/$SVC_FW.service"
            fi
            ;;
        openrc)
            openrc_script "/etc/init.d/$SVC_HBBS" "RustDesk ID/Rendezvous Server (hbbs)" "$LIBEXEC/run-hbbs" "$LOG_DIR/hbbs.log"
            openrc_script "/etc/init.d/$SVC_HBBR" "RustDesk Relay Server (hbbr)" "$LIBEXEC/run-hbbr" "$LOG_DIR/hbbr.log" "$SVC_HBBS"
            ;;
        runit)
            for s in hbbs hbbr; do
                mkdir -p "$SV_DIR/rustdesk-$s"
                printf '#!/bin/sh\n# %s.\nexec 2>&1\nexec %s\n' "$MARKER" "$LIBEXEC/run-$s" >"$SV_DIR/rustdesk-$s/run"
                chmod 0755 "$SV_DIR/rustdesk-$s/run"
                if have svlogd; then
                    mkdir -p "$SV_DIR/rustdesk-$s/log"
                    printf '#!/bin/sh\nmkdir -p %s\nexec svlogd -tt %s\n' "$LOG_DIR/$s" "$LOG_DIR/$s" >"$SV_DIR/rustdesk-$s/log/run"
                    chmod 0755 "$SV_DIR/rustdesk-$s/log/run"
                fi
            done
            ;;
        dinit)
            for s in hbbs hbbr; do
                printf '# %s.\ntype = process\ncommand = %s\nrestart = true\nlogfile = %s\n' \
                    "$MARKER" "$LIBEXEC/run-$s" "$LOG_DIR/$s.log" >"/etc/dinit.d/rustdesk-$s"
            done
            ;;
        sysv) write_ctl_script "/etc/init.d/$SVC_SUP" ;;
        generic) return 0 ;;
    esac
}

# Automatic updates: a systemd timer, a small update service, or the supervisor
updater_enable() {
    case $INIT in
        systemd)
            cat >"/etc/systemd/system/$SVC_UPD.service" <<EOF
# $MARKER. Re-run the installer instead of editing this file.
[Unit]
Description=RustDesk Server automatic update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$LIBEXEC/update
EOF
            cat >"/etc/systemd/system/$SVC_UPD.timer" <<EOF
# $MARKER. Re-run the installer instead of editing this file.
[Unit]
Description=Check for a new RustDesk Server release every 30 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=30min
RandomizedDelaySec=60

[Install]
WantedBy=timers.target
EOF
            systemctl daemon-reload && systemctl enable "$SVC_UPD.timer" && systemctl restart "$SVC_UPD.timer"
            ;;
        openrc)
            openrc_script "/etc/init.d/$SVC_UPD" "RustDesk Server automatic update" "$LIBEXEC/update-loop"
            svc_enable "$SVC_UPD" && svc_ctl restart "$SVC_UPD"
            ;;
        runit)
            mkdir -p "$SV_DIR/$SVC_UPD"
            printf '#!/bin/sh\n# %s.\nexec 2>&1\nexec %s\n' "$MARKER" "$LIBEXEC/update-loop" >"$SV_DIR/$SVC_UPD/run"
            chmod 0755 "$SV_DIR/$SVC_UPD/run"
            svc_enable "$SVC_UPD"
            ;;
        dinit)
            printf '# %s.\ntype = process\ncommand = %s\nrestart = true\n' "$MARKER" "$LIBEXEC/update-loop" >"/etc/dinit.d/$SVC_UPD"
            svc_enable "$SVC_UPD"
            ;;
        sysv | generic) return 0 ;; # the supervisor checks for updates itself
    esac
}

updater_disable() {
    case $INIT in
        systemd)
            [[ -e /etc/systemd/system/$SVC_UPD.timer ]] || return 0
            systemctl stop "$SVC_UPD.timer" "$SVC_UPD.service" 2>/dev/null
            systemctl disable "$SVC_UPD.timer" 2>/dev/null
            rm_ours "/etc/systemd/system/$SVC_UPD.service" "/etc/systemd/system/$SVC_UPD.timer"
            systemctl daemon-reload 2>/dev/null
            ;;
        openrc | runit | dinit)
            [[ -e /etc/init.d/$SVC_UPD || -e $SV_DIR/$SVC_UPD || -e /etc/dinit.d/$SVC_UPD ]] || return 0
            svc_ctl stop "$SVC_UPD" >/dev/null 2>&1
            svc_disable "$SVC_UPD"
            svc_remove_files "$SVC_UPD"
            ;;
    esac
    return 0
}

updater_state() {
    ((S_AUTO_UPDATE == 1)) || { echo disabled; return; }
    case $INIT in
        systemd) [[ $(systemctl is-active "$SVC_UPD.timer" 2>/dev/null) == active ]] && echo enabled || echo "enabled (timer not active)" ;;
        openrc | runit | dinit) [[ $(svc_state "$SVC_UPD") == active ]] && echo enabled || echo "enabled (updater not running)" ;;
        *) echo enabled ;;
    esac
}

# ----------------------------------------------------------------------------
#  Firewall: ufw, firewalld, CSF, iptables and nftables
# ----------------------------------------------------------------------------

ipt_restrictive() { # CMD: does the INPUT chain drop or reject anything?
    "$1" -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)|-j (DROP|REJECT)'
}

nft_input_chains() { # "family table chain" for every base chain on the input hook
    nft list chains 2>/dev/null | awk '
        $1 == "table" { fam = $2; tbl = $3 }
        $1 == "chain" { ch = $2 }
        /hook input/ && (fam == "inet" || fam == "ip" || fam == "ip6") { print fam, tbl, ch }'
}

nft_restrictive() {
    local fam tbl ch
    while read -r fam tbl ch; do
        [[ -n $ch ]] || continue
        nft list chain "$fam" "$tbl" "$ch" 2>/dev/null | grep -qE 'policy drop|(^|[[:space:]])(drop|reject)([[:space:]]|$)' && return 0
    done < <(nft_input_chains)
    return 1
}

detect_firewall() {
    FW_FOUND=none
    if have ufw && ufw status 2>/dev/null | grep -qi '^status: active'; then FW_FOUND=ufw
    elif have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then FW_FOUND=firewalld
    elif have csf && [[ -f /etc/csf/csf.conf ]]; then FW_FOUND=csf
    elif have iptables && ipt_restrictive iptables; then FW_FOUND=iptables
    elif have nft && nft_restrictive; then FW_FOUND=nftables
    fi
}

fw_label() {
    case $1 in
        ufw) printf 'ufw' ;;
        firewalld) printf 'firewalld' ;;
        csf) printf 'CSF' ;;
        iptables) printf 'iptables' ;;
        nftables) printf 'nftables' ;;
        *) printf 'none' ;;
    esac
}

csf_edit() { # add|del: the RustDesk ports in the CSF port lists
    local conf=/etc/csf/csf.conf tmp
    tmp=$(mktemp) || return 1
    awk -v op="$1" -v tcp="${TCP_PORTS/-/:}" -v udp="$UDP_PORTS" '
        match($0, /^(TCP|TCP6|UDP|UDP6)_IN[ \t]*=[ \t]*"/) {
            key = substr($0, 1, RLENGTH); rest = substr($0, RLENGTH + 1)
            q = index(rest, "\""); list = substr(rest, 1, q - 1); tail = substr(rest, q)
            port = ($0 ~ /^TCP/) ? tcp : udp
            n = split(list, a, ","); out = ""; found = 0
            for (i = 1; i <= n; i++) {
                if (a[i] == "") continue
                if (a[i] == port) { found = 1; if (op == "del") continue }
                out = out (out == "" ? "" : ",") a[i]
            }
            if (op == "add" && !found) out = out (out == "" ? "" : ",") port
            print key out tail
            next
        }
        { print }' "$conf" >"$tmp" && cat "$tmp" >"$conf"
    rm -f "$tmp"
}

ipt_rules() { # open|close CMD
    local op=$1 cmd=$2 spec proto port
    for spec in "tcp:${TCP_PORTS/-/:}" "udp:$UDP_PORTS"; do
        proto=${spec%%:*}
        port=${spec#*:}
        while "$cmd" -D INPUT -p "$proto" --dport "$port" -m comment --comment "$PKG" -j ACCEPT 2>/dev/null; do :; done
        if [[ $op == open ]]; then
            "$cmd" -I INPUT -p "$proto" --dport "$port" -m comment --comment "$PKG" -j ACCEPT 2>/dev/null ||
                "$cmd" -I INPUT -p "$proto" --dport "$port" -j ACCEPT || return 1
        else
            while "$cmd" -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; do :; done
        fi
    done
    return 0
}

nft_rules() { # open|close
    local fam tbl ch h
    while read -r fam tbl ch; do
        [[ -n $ch ]] || continue
        for h in $(nft -a list chain "$fam" "$tbl" "$ch" 2>/dev/null | awk -v c="comment \"$PKG\"" 'index($0, c) {print $NF}'); do
            nft delete rule "$fam" "$tbl" "$ch" handle "$h"
        done
        [[ $1 == open ]] || continue
        nft insert rule "$fam" "$tbl" "$ch" udp dport "$UDP_PORTS" accept comment "\"$PKG\"" || return 1
        nft insert rule "$fam" "$tbl" "$ch" tcp dport "$TCP_PORTS" accept comment "\"$PKG\"" || return 1
    done < <(nft_input_chains)
    return 0
}

fw_open() {
    case $1 in
        ufw)
            ufw allow "${TCP_PORTS/-/:}/tcp" comment 'RustDesk Server' || ufw allow "${TCP_PORTS/-/:}/tcp" || return 1
            ufw allow "$UDP_PORTS/udp" comment 'RustDesk Server' || ufw allow "$UDP_PORTS/udp" || return 1
            ;;
        firewalld)
            firewall-cmd --permanent --add-port="$TCP_PORTS/tcp" --add-port="$UDP_PORTS/udp" || return 1
            firewall-cmd --reload || return 1
            ;;
        csf) csf_edit add && csf -r ;;
        iptables)
            ipt_rules open iptables || return 1
            if have ip6tables; then ipt_rules open ip6tables; fi
            ;;
        nftables) nft_rules open ;;
    esac
}

fw_close() {
    case $1 in
        ufw)
            have ufw || return 0
            ufw --force delete allow "${TCP_PORTS/-/:}/tcp"
            ufw --force delete allow "$UDP_PORTS/udp"
            ;;
        firewalld)
            have firewall-cmd || return 0
            firewall-cmd --permanent --remove-port="$TCP_PORTS/tcp" --remove-port="$UDP_PORTS/udp"
            firewall-cmd --reload
            ;;
        csf) [[ -f /etc/csf/csf.conf ]] && csf_edit del && have csf && csf -r ;;
        iptables)
            have iptables && ipt_rules close iptables
            have ip6tables && ipt_rules close ip6tables
            ;;
        nftables) have nft && nft_rules close ;;
    esac
    return 0
}

# ----------------------------------------------------------------------------
#  Conflicts
# ----------------------------------------------------------------------------

# Lists "port/proto  process (pid N)" for every RustDesk port held by a
# program that is not this installation.
port_conflicts() {
    local lines pid exe name port proto l
    if have ss; then
        lines=$(ss -Hlntup 2>/dev/null || ss -lntup 2>/dev/null | tail -n +2)
    elif have netstat; then
        lines=$(netstat -lntup 2>/dev/null | awk 'NR > 2')
    else
        return 0
    fi
    while IFS= read -r l; do
        [[ -n $l ]] || continue
        proto=${l%% *}
        proto=${proto:0:3}
        port=$(awk '{for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/) {n = split($i, a, ":"); print a[n]; exit}}' <<<"$l")
        [[ $port =~ ^[0-9]+$ ]] || continue
        if [[ $proto == tcp ]]; then
            ((port >= 21115 && port <= 21119)) || continue
        else
            ((port == 21116)) || continue
        fi
        pid=""
        [[ $l =~ pid=([0-9]+) ]] && pid=${BASH_REMATCH[1]}
        [[ -z $pid && $l =~ ([0-9]+)/[^[:space:]]+[[:space:]]*$ ]] && pid=${BASH_REMATCH[1]}
        exe=""
        [[ -n $pid ]] && exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
        [[ $exe == "$BIN_DIR"/* ]] && continue
        name=${exe##*/}
        [[ -z $name && -n $pid ]] && name=$(cat "/proc/$pid/comm" 2>/dev/null)
        printf '%s/%s  %s%s\n' "$port" "$proto" "${name:-unknown program}" "${pid:+ (pid $pid)}"
    done <<<"$lines" | sort -u
}

rdi_check_conflicts() {
    local c pkg=""
    plain "looking for conflicting packages..."
    if have dpkg-query; then
        for c in rustdesk-server-hbbs rustdesk-server-hbbr; do
            dpkg-query -W -f='${Status}' "$c" 2>/dev/null | grep -q 'install ok installed' && pkg+="$c "
        done
    fi
    if [[ -z $pkg ]] && { [[ -e /usr/bin/hbbs ]] || [[ -e /usr/bin/hbbr ]]; }; then
        pkg="/usr/bin/hbbs "
    fi
    if [[ -n $pkg ]]; then
        err "failed to prepare transaction (conflicting packages)"
        plain ":: $PKG and ${pkg% } are in conflict"
        plain "   remove the existing RustDesk Server installation first"
        exit 1
    fi
    c=$(port_conflicts)
    if [[ -n $c ]]; then
        warn "the RustDesk ports are already in use by other programs:"
        sed 's/^/    /' <<<"$c" >&2
        ask_yn "Continue anyway?" N || exit 1
    fi
}

# ----------------------------------------------------------------------------
#  Install steps
# ----------------------------------------------------------------------------

rdi_sync() {
    local f="$WORK_DIR/release.json" line tag="" url="" size="" sha=""
    ((QUIET)) || msg "Synchronizing package databases..."
    BAR_QUIET=1
    if bar " $PKG" fetch "$GH_API" "$f" 30; then
        line=$(parse_release "$ASSET" <"$f")
        IFS='|' read -r tag url size sha <<<"$line"
    fi
    BAR_QUIET=0
    if [[ -z $tag || -z $url ]]; then
        # API rate limit (60 requests/hour): fall back to the release page redirect
        tag=$(redirect_location "$GH_URL/releases/latest")
        tag=${tag##*/tag/}
        if [[ -n $tag && $tag != http* && $tag != */* ]]; then
            url="$GH_URL/releases/download/$tag/$ASSET"
            size=0
            sha=""
        else
            tag=""
        fi
    fi
    if [[ -z $tag || -z $url ]]; then
        ((QUIET)) || err "failed retrieving file '$PKG.db' from api.github.com"
        return 1
    fi
    LATEST=$tag
    ASSET_URL=$url
    ASSET_SIZE=${size:-0}
    [[ $ASSET_SIZE =~ ^[0-9]+$ ]] || ASSET_SIZE=0
    ASSET_SHA=$(tr 'A-F' 'a-f' <<<"$sha")
}

ver_newer() { # A B: true when version A is newer than version B
    local IFS=. i a b x y
    read -ra a <<<"${1//[!0-9.]/}"
    read -ra b <<<"${2//[!0-9.]/}"
    for ((i = 0; i < ${#a[@]} || i < ${#b[@]}; i++)); do
        x=${a[i]:-0} y=${b[i]:-0}
        ((10#$x > 10#$y)) && return 0
        ((10#$x < 10#$y)) && return 1
    done
    return 1
}

# dl_line NAME BYTES RATE ETA -> LINE (pacman download line, without the bar)
dl_line() {
    local info w
    human "$2" 1
    info=$HUMAN
    human "$3" 1
    printf -v info ' %9s %11s %5s' "$info" "$HUMAN/s" "$4"
    w=$((TW - ${#info}))
    ((w < 1)) && w=1
    printf -v LINE '%-*.*s%s' "$w" "$w" " $1" "$info"
}

download_to() { # URL DEST LABEL TOTAL
    local url=$1 dest=$2 name=$3 total=${4:-0} errf="$WORK_DIR/download.err"
    local t0 cur=0 el rate eta pct=0 rc
    : >"$dest"
    if ((QUIET)); then
        fetch "$url" "$dest" 2>"$errf"
        rc=$?
        ((rc == 0)) || logline "download failed: ${url##*/}: $(tail -n1 "$errf" 2>/dev/null)"
        return "$rc"
    fi
    fetch "$url" "$dest" 2>"$errf" &
    BG_PID=$!
    now_ms
    t0=$NOW_MS
    CANDY_LAST=-1
    cur_hide
    while kill -0 "$BG_PID" 2>/dev/null; do
        if [[ -t 1 ]]; then
            cur=$(file_size "$dest")
            now_ms
            el=$((NOW_MS - t0))
            ((el < 1)) && el=1
            rate=$((cur * 1000 / el))
            ((total > 0)) && pct=$((cur * 100 / total))
            ((pct > 100)) && pct=100
            eta="--:--"
            if ((rate > 0 && total > cur)); then
                eta=$(((total - cur) / rate))
                printf -v eta '%02d:%02d' $((eta / 60)) $((eta % 60))
            fi
            dl_line "$name" "$cur" "$rate" "$eta"
            draw "$LINE" "$pct"
        fi
        nap 0.1
    done
    wait "$BG_PID"
    rc=$?
    BG_PID=""
    cur=$(file_size "$dest")
    now_ms
    el=$((NOW_MS - t0))
    ((el < 1)) && el=1
    rate=$((cur * 1000 / el))
    el=$((el / 1000))
    printf -v eta '%02d:%02d' $((el / 60)) $((el % 60))
    dl_line "$name" "$cur" "$rate" "$eta"
    if ((rc == 0)); then draw "$LINE" 100; else draw "$LINE" "$pct"; fi
    printf '\n'
    cur_show
    if ((rc != 0)); then
        err "failed retrieving file '${url##*/}' from ${url#*://}: $(tail -n1 "$errf" 2>/dev/null)"
        return 1
    fi
}

step_verify() {
    local got
    if [[ -n $ASSET_SHA ]]; then
        if got=$(sha256_of "$WORK_DIR/$ASSET"); then
            [[ $got == "$ASSET_SHA" ]] || { echo "sha256 mismatch: expected $ASSET_SHA, got $got"; return 1; }
        else
            echo "no sha256 tool found, relying on the CRC32 check of every file"
        fi
    fi
    zip_entries "$WORK_DIR/$ASSET" >/dev/null || { echo "$ASSET is not a valid zip file"; return 1; }
}

step_extract() {
    local d="$WORK_DIR/pkg" f
    rm -rf "$d"
    zip_extract "$WORK_DIR/$ASSET" "$d" hbbs hbbr rustdesk-utils || { echo "could not unpack $ASSET"; return 1; }
    for f in hbbs hbbr; do
        [[ -s $d/$f ]] || { echo "$f is missing from the package"; return 1; }
    done
    chmod 0755 "$d"/*
    "$d/hbbs" --version >"$d/version" || { echo "hbbs does not run on this machine"; return 1; }
}

step_file_conflicts() {
    local f
    for f in "/etc/systemd/system/$SVC_HBBS.service" "/etc/systemd/system/$SVC_HBBR.service" \
        "/etc/init.d/$SVC_HBBS" "/etc/init.d/$SVC_HBBR" "/etc/init.d/$SVC_SUP" \
        "/etc/dinit.d/$SVC_HBBS" "/etc/dinit.d/$SVC_HBBR"; do
        if [[ -e $f ]] && ! grep -qs "$MARKER" "$f"; then
            echo "$f exists in filesystem (not created by $APP_ID)"
            return 1
        fi
    done
}

step_disk_space() {
    local need avail
    need=$(du -sk "$WORK_DIR/pkg" 2>/dev/null | awk '{print $1}')
    mkdir -p "$INSTALL_DIR"
    avail=$(df -Pk "$INSTALL_DIR" 2>/dev/null | awk 'NR == 2 {print $4}')
    [[ $need =~ ^[0-9]+$ && $avail =~ ^[0-9]+$ ]] || return 0
    ((avail > need + 10240)) || { echo "not enough free disk space in $INSTALL_DIR"; return 1; }
}

# Installs the binaries, a copy of this installer (for the services and the
# updater) and the small wrapper scripts the services run.
step_install_files() {
    local f
    mkdir -p "$BIN_DIR" "$LIB_DIR" "$DATA_DIR" "$LOG_DIR" || return 1
    for f in hbbs hbbr rustdesk-utils; do
        [[ -f $WORK_DIR/pkg/$f ]] || continue
        cp -f "$WORK_DIR/pkg/$f" "$BIN_DIR/.$f.new" && chmod 0755 "$BIN_DIR/.$f.new" &&
            mv -f "$BIN_DIR/.$f.new" "$BIN_DIR/$f" || return 1
    done
    rdi_serialize >"$LIB_SCRIPT.new" && chmod 0755 "$LIB_SCRIPT.new" && mv -f "$LIB_SCRIPT.new" "$LIB_SCRIPT" || return 1
    write_libexec || return 1
    chown -R root:root "$BIN_DIR" "$LIB_DIR" "$LIBEXEC" 2>/dev/null
    chmod 0755 "$INSTALL_DIR" "$BIN_DIR" "$LIB_DIR" "$LIBEXEC"
    chmod 0750 "$LOG_DIR"
    # SELinux: give the new files the labels the policy expects
    have restorecon && restorecon -R "$INSTALL_DIR" >/dev/null 2>&1
    return 0
}

hook_stop_services() {
    local s cur=$INIT
    be_stop_core
    if [[ -n $S_INIT && $S_INIT != "$INIT" ]]; then
        # The system changed its init since the last install: clean up the old services
        INIT=$S_INIT
        [[ $INIT == runit ]] && detect_runit_dirs
        be_stop_core
        updater_disable
        for s in $(core_services); do
            svc_disable "$s"
            svc_remove_files "$s"
        done
        INIT=$cur
        [[ $INIT == runit ]] && detect_runit_dirs
    fi
    return 0
}

hook_user() {
    local nologin=/bin/false s
    for s in /usr/sbin/nologin /sbin/nologin /usr/bin/nologin; do
        [[ -x $s ]] && { nologin=$s; break; }
    done
    if ! id -u "$SVC_USER" >/dev/null 2>&1; then
        if have useradd; then
            grep -q "^$SVC_USER:" /etc/group || groupadd -r "$SVC_USER" || return 1
            useradd -r -g "$SVC_USER" -d "$DATA_DIR" -M -s "$nologin" -c "RustDesk Server" "$SVC_USER" || return 1
        elif have adduser; then
            grep -q "^$SVC_USER:" /etc/group || addgroup -S "$SVC_USER" || return 1
            adduser -S -D -H -h "$DATA_DIR" -s "$nologin" -G "$SVC_USER" -g "RustDesk Server" "$SVC_USER" || return 1
        else
            echo "no useradd or adduser found"
            return 1
        fi
    fi
    chown -R "$SVC_USER:$SVC_USER" "$DATA_DIR" && chmod 0750 "$DATA_DIR"
}

hook_services() {
    write_services || return 1
    if [[ $INIT == systemd ]]; then systemctl daemon-reload || return 1; fi
    return 0
}

hook_start() {
    local s
    for s in $(core_services); do svc_enable "$s" || return 1; done
    if [[ $INIT == systemd && -f /etc/systemd/system/$SVC_FW.service ]]; then
        systemctl enable "$SVC_FW" && systemctl restart "$SVC_FW" || return 1
    elif [[ $INIT == systemd ]]; then
        systemctl disable "$SVC_FW" 2>/dev/null
    fi
    be_start_core && be_check_core && return 0
    # Some systems (containers, OpenVZ and LXC VPSes) do not let systemd apply
    # resource limits or sandboxing: try once more with plain units.
    if [[ $INIT == systemd && ${SD_COMPAT:-0} != 1 ]]; then
        echo "retrying with plain systemd units (no resource limits, no sandboxing)"
        SD_COMPAT=1
        be_stop_core
        write_services && systemctl daemon-reload || return 1
        systemctl reset-failed "$SVC_HBBS" "$SVC_HBBR" 2>/dev/null
        be_start_core && be_check_core && return 0
    fi
    return 1
}

# ----------------------------------------------------------------------------
#  Internal modes, run by the installed services (RDI_MODE)
# ----------------------------------------------------------------------------

# Drops root and runs the program as USER
drop_exec() { # USER CMD...
    local u=$1 uid gid
    shift
    if [[ -z $u || $u == root ]] || ! id -u "$u" >/dev/null 2>&1; then exec "$@"; fi
    uid=$(id -u "$u")
    gid=$(id -g "$u")
    if have setpriv; then exec setpriv --reuid="$uid" --regid="$gid" --clear-groups "$@"; fi
    if have chpst; then exec chpst -u "$u:$u" "$@"; fi
    if have s6-setuidgid; then exec s6-setuidgid "$u" "$@"; fi
    if chroot --help 2>&1 | grep -q -- --skip-chdir; then exec chroot --userspec="$uid:$gid" --skip-chdir / "$@"; fi
    exec su -s /bin/sh -c "cd $(shq "$PWD") && exec $(shq_all "$@")" "$u"
}

rdi_run_service() { # hbbs|hbbr: run one server program in the foreground
    rdi_load_state
    cd "$DATA_DIR" || exit 1
    export HOME=$DATA_DIR
    case $1 in
        hbbs)
            if [[ $S_FIREWALL == iptables || $S_FIREWALL == nftables ]]; then
                fw_open "$S_FIREWALL" >/dev/null 2>&1
            fi
            set -- "$BIN_DIR/hbbs" -r "$S_HOST" -k _
            ;;
        hbbr)
            wait_for_key
            set -- "$BIN_DIR/hbbr" -k _
            ;;
        *) exit 2 ;;
    esac
    ulimit -n 1000000 2>/dev/null || ulimit -n "$(ulimit -Hn)" 2>/dev/null
    drop_exec "$S_RUN_AS" "$@"
}

log_rotate() { # FILE: keep logs under 10 MiB
    [[ -f $1 ]] && (($(file_size "$1") > 10485760)) && mv -f "$1" "$1.1"
    return 0
}

sup_kill() { # PID...: stop the supervised programs
    local p i alive
    for p in "$@"; do [[ -n $p ]] && kill "$p" 2>/dev/null; done
    for ((i = 0; i < 20; i++)); do
        alive=0
        for p in "$@"; do [[ -n $p ]] && kill -0 "$p" 2>/dev/null && alive=1; done
        ((alive)) || return 0
        nap 0.5
    done
    for p in "$@"; do [[ -n $p ]] && kill -9 "$p" 2>/dev/null; done
    return 0
}

# Built-in supervisor (SysV init and unknown init systems): keeps hbbs and
# hbbr running and checks for updates every 30 minutes when enabled.
rdi_supervise() {
    local pid_s="" pid_r="" next now
    mkdir -p "$LOG_DIR"
    printf '%s\n' "$$" >"$SUP_PID"
    trap 'sup_kill "$pid_r" "$pid_s"; rm -f "$SUP_PID"; exit 0' TERM INT
    next=$(($(date +%s) + 120))
    while :; do
        rdi_load_state
        if [[ -z $pid_s ]] || ! kill -0 "$pid_s" 2>/dev/null; then
            log_rotate "$LOG_DIR/hbbs.log"
            RDI_MODE=run RDI_SVC=hbbs "$BASH" "$LIB_SCRIPT" </dev/null >>"$LOG_DIR/hbbs.log" 2>&1 &
            pid_s=$!
        fi
        if [[ -z $pid_r ]] || ! kill -0 "$pid_r" 2>/dev/null; then
            log_rotate "$LOG_DIR/hbbr.log"
            RDI_MODE=run RDI_SVC=hbbr "$BASH" "$LIB_SCRIPT" </dev/null >>"$LOG_DIR/hbbr.log" 2>&1 &
            pid_r=$!
        fi
        now=$(date +%s)
        if [[ $S_AUTO_UPDATE == 1 ]] && ((now >= next)); then
            next=$((now + UPDATE_EVERY))
            RDI_MODE=update "$BASH" "$LIB_SCRIPT" </dev/null >/dev/null 2>&1 &
        fi
        sleep 5 &
        wait $!
    done
}

# One update check: installs the latest release when it is newer, and goes
# back to the previous binaries when the new ones do not start.
rdi_auto_update() {
    local f
    QUIET=1
    [[ -w ${LOG_FILE%/*} ]] && exec >>"$LOG_FILE" 2>&1
    rdi_load_state
    ((INSTALLED)) && [[ $S_AUTO_UPDATE == 1 ]] || return 0
    rdi_detect_arch
    rdi_detect_init
    state_from_saved
    lock_take || return 0
    trap rdi_cleanup EXIT
    rdi_workdir "$INSTALL_DIR" || return 1
    rdi_pick_downloader || { logline "auto-update: no download tool found"; return 1; }
    rdi_sync || { logline "auto-update: could not check the latest release"; return 1; }
    ver_newer "$LATEST" "$S_VERSION" || return 0

    logline "auto-update: $PKG $S_VERSION -> $LATEST, upgrading"
    download_to "$ASSET_URL" "$WORK_DIR/$ASSET" "$PKG-$LATEST" "$ASSET_SIZE" || return 1
    bar "" step_verify || { logline "auto-update: $ASSET failed the integrity check"; return 1; }
    bar "" step_extract || { logline "auto-update: could not unpack $ASSET"; return 1; }

    rm -rf "$BACKUP_DIR" && mkdir -p "$BACKUP_DIR" || return 1
    for f in hbbs hbbr rustdesk-utils; do
        [[ -f $BIN_DIR/$f ]] && cp -p "$BIN_DIR/$f" "$BACKUP_DIR/$f"
    done
    supervised || be_stop_core
    if bar "" step_install_files && be_start_core && be_check_core; then
        rdi_save_state
        rm -rf "$BACKUP_DIR"
        logline "auto-update: upgraded $PKG $S_VERSION -> $LATEST"
        return 0
    fi
    logline "auto-update: $PKG $LATEST did not start, going back to $S_VERSION"
    supervised || be_stop_core
    for f in hbbs hbbr rustdesk-utils; do
        [[ -f $BACKUP_DIR/$f ]] && cp -p "$BACKUP_DIR/$f" "$BIN_DIR/.$f.new" && mv -f "$BIN_DIR/.$f.new" "$BIN_DIR/$f"
    done
    be_start_core
    rm -rf "$BACKUP_DIR"
    return 1
}

rdi_update_loop() {
    sleep 120
    while :; do
        RDI_MODE=update "$BASH" "$LIB_SCRIPT" </dev/null >/dev/null 2>&1
        sleep "$UPDATE_EVERY"
    done
}

rdi_internal() {
    local fd
    for fd in 3 4 5 6 7 8 9; do eval "exec $fd>&-"; done
    QUIET=1
    RDI_COLOR=0
    rdi_colors
    case $1 in
        run) rdi_run_service "${RDI_SVC:-}" ;;
        supervise) rdi_supervise ;;
        update) rdi_auto_update ;;
        update-loop) rdi_update_loop ;;
        fw-open) rdi_load_state; fw_open "$S_FIREWALL" ;;
        fw-close) rdi_load_state; fw_close "$S_FIREWALL" ;;
        *) return 2 ;;
    esac
}

# ----------------------------------------------------------------------------
#  Install
# ----------------------------------------------------------------------------

rdi_installed_menu() {
    local def
    if [[ -n $LATEST ]] && [[ -n $S_VERSION ]] && ver_newer "$LATEST" "$S_VERSION"; then
        msg "$PKG $S_VERSION is installed, $LATEST is available"
        plain ":: There are 4 actions available:"
        plain "   1) upgrade to $LATEST  2) show info  3) uninstall  4) quit"
        def=1
    else
        msg "$PKG ${S_VERSION:-(unknown version)} is already installed and up to date"
        plain ":: There are 4 actions available:"
        plain "   1) reinstall  2) show info  3) uninstall  4) quit"
        def=2
    fi
    [[ -n $LATEST ]] || plain "   (the latest release could not be checked, reinstall is unavailable)"
    ask_number "$def" 4
    case $ANSWER in
        1)
            [[ -n $LATEST ]] || die "cannot reinstall without the release information"
            return 0
            ;;
        2) printf '\n'; rdi_show_info; exit 0 ;;
        3) MODE=uninstall; rdi_uninstall; exit $? ;;
        4) exit 0 ;;
    esac
}

rdi_ask_config() {
    local def_host="" re='^[][A-Za-z0-9._:-]+$'
    printf '\n'
    if [[ -n $S_HOST ]]; then
        def_host=$S_HOST
    else
        def_host=$(detect_public_ip)
    fi
    while :; do
        ask_input "Server address (public IP or domain name clients will connect to)" "$def_host"
        HOST=$ANSWER
        if [[ -z $HOST ]]; then
            err "an address is required"
            ((INTERACTIVE)) || exit 1
        elif [[ ! $HOST =~ $re || $HOST == -* ]]; then
            err "invalid address: '$HOST' (use an IP address or a domain name)"
            ((INTERACTIVE)) || exit 1
        else
            break
        fi
    done

    detect_firewall
    FIREWALL=none
    if [[ $FW_FOUND != none ]]; then
        if ask_yn "Open ports $TCP_PORTS/tcp and $UDP_PORTS/udp in $(fw_label "$FW_FOUND")?" Y; then
            FIREWALL=$FW_FOUND
        fi
    fi
}

rdi_summary() {
    local verb="installation"
    human "$ASSET_SIZE"
    printf '\n%sPackages (1)%s %s-%s-%s\n\n' "$BOLD" "$RESET" "$PKG" "$LATEST" "$ARCH"
    ((ASSET_SIZE > 0)) && printf '%s%-24s%s%s\n' "$BOLD" "Total Download Size:" "$RESET" "$HUMAN"
    printf '%s%-24s%s%s\n' "$BOLD" "Install Path:" "$RESET" "$INSTALL_DIR"
    printf '%s%-24s%s%s\n' "$BOLD" "Data Path:" "$RESET" "$DATA_DIR"
    if supervised; then
        printf '%s%-24s%s%s (%s)\n' "$BOLD" "Services:" "$RESET" "$SVC_SUP" "$(init_label "$INIT")"
    else
        printf '%s%-24s%s%s, %s (%s)\n' "$BOLD" "Services:" "$RESET" "$SVC_HBBS" "$SVC_HBBR" "$(init_label "$INIT")"
    fi
    printf '%s%-24s%s%s\n' "$BOLD" "Server Address:" "$RESET" "$HOST"
    if [[ $FIREWALL != none ]]; then
        printf '%s%-24s%s%s (open %s/tcp, %s/udp)\n' "$BOLD" "Firewall:" "$RESET" "$(fw_label "$FIREWALL")" "$TCP_PORTS" "$UDP_PORTS"
    fi
    ACTION=install
    if ((INSTALLED)); then
        if [[ $S_VERSION == "$LATEST" ]]; then verb="reinstallation" ACTION=reinstall
        else verb="upgrade" ACTION=upgrade
        fi
    fi
    printf '\n'
    ask_yn "Proceed with $verb?" Y
}

rdi_install() {
    local hooks=() n i label def

    rdi_pick_downloader || die "no download tool found (curl, wget, busybox wget, python3 or perl)"
    if ! rdi_sync; then
        ((INSTALLED)) || die "failed to synchronize all databases"
        warn "failed to synchronize all databases"
    fi

    if ((INSTALLED)); then
        rdi_installed_menu
    fi

    [[ -n $INIT_NOTE ]] && warn "$INIT_NOTE"
    rdi_ask_config
    printf '\n'
    rdi_resolve_deps
    rdi_check_conflicts
    rdi_summary || exit 0

    msg "Retrieving packages..."
    download_to "$ASSET_URL" "$WORK_DIR/$ASSET" "$PKG-$LATEST" "$ASSET_SIZE" ||
        die "failed to commit transaction (failed to retrieve some files)"

    bar "(1/4) checking package integrity" step_verify ||
        die "failed to commit transaction (invalid or corrupted package)"
    bar "(2/4) loading package files" step_extract ||
        die "failed to commit transaction (could not load the package files)"
    bar "(3/4) checking for file conflicts" step_file_conflicts ||
        die "failed to commit transaction (conflicting files)"
    bar "(4/4) checking available disk space" step_disk_space ||
        die "failed to commit transaction (not enough free disk space)"

    if ((INSTALLED)); then
        msg "Running pre-transaction hooks..."
        hook "(1/1) Stopping RustDesk Server services..." hook_stop_services
    fi

    msg "Processing package changes..."
    case $ACTION in
        upgrade) label="(1/1) upgrading $PKG" ;;
        reinstall) label="(1/1) reinstalling $PKG" ;;
        *) label="(1/1) installing $PKG" ;;
    esac
    bar "$label" step_install_files || die "failed to commit transaction (could not install the files)"
    logline "${ACTION}ed $PKG ($LATEST)"

    RUN_AS=$SVC_USER
    RUN_GROUP=$SVC_USER
    BOOT_HOOK=$S_BOOT_HOOK
    AUTO_UPDATE=$S_AUTO_UPDATE
    msg "Running post-transaction hooks..."
    hooks=(user services)
    [[ $FIREWALL != none ]] && hooks+=(firewall)
    [[ $S_FIREWALL != none && $S_FIREWALL != "$FIREWALL" ]] && hooks+=(oldfirewall)
    hooks+=(start)
    n=${#hooks[@]}
    for ((i = 0; i < n; i++)); do
        label="($((i + 1))/$n)"
        case ${hooks[i]} in
            user)
                if ! hook "$label Creating system user accounts..." hook_user; then
                    warn "could not create the '$SVC_USER' user, the services will run as root"
                    RUN_AS=root
                    RUN_GROUP=root
                    chown -R root:root "$DATA_DIR"
                fi
                ;;
            services)
                rdi_save_state
                hook "$label Creating service files ($(init_label "$INIT"))..." hook_services || die "could not write the service files"
                ;;
            firewall)
                hook "$label Opening firewall ports ($(fw_label "$FIREWALL"))..." fw_open "$FIREWALL" ||
                    warn "could not open the ports in $(fw_label "$FIREWALL"), do it manually"
                ;;
            oldfirewall) hook "$label Removing old firewall rules ($(fw_label "$S_FIREWALL"))..." fw_close "$S_FIREWALL" ;;
            start)
                rdi_save_state
                hook "$label Enabling and starting services..." hook_start || die "the services failed to start (see: $LOG_FILE)"
                ((${SD_COMPAT:-0})) && warn "this system does not allow systemd resource limits or sandboxing, the services run without them"
                ;;
        esac
    done
    rdi_save_state
    logline "services started, address $HOST"

    # Automatic updates, asked at the end
    printf '\n'
    if [[ $S_AUTO_UPDATE == 1 ]] || ((!INSTALLED)); then def=Y; else def=N; fi
    if ask_yn "Keep RustDesk Server updated automatically (checks for a new release every 30 minutes)?" "$def"; then
        AUTO_UPDATE=1
        rdi_save_state
        hook "(1/1) Enabling automatic updates..." updater_enable || warn "could not enable automatic updates"
        logline "automatic updates enabled"
    else
        AUTO_UPDATE=0
        rdi_save_state
        hook "(1/1) Disabling automatic updates..." updater_disable
    fi

    rdi_save_state
    rdi_load_state
    printf '\n'
    msg2 "RustDesk Server $LATEST is up and running"
    printf '\n'
    rdi_show_info
}

# ----------------------------------------------------------------------------
#  Info
# ----------------------------------------------------------------------------

import_string() { # HOST KEY: the string RustDesk's "Import server config" reads
    printf '{"host":"%s","relay":"%s","api":"","key":"%s"}' "$1" "$1" "$2" | LC_ALL=C awk '
        BEGIN {
            t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
            for (i = 32; i < 127; i++) ord[sprintf("%c", i)] = i
        }
        { s = s $0 }
        END {
            n = length(s); out = ""
            for (i = 1; i <= n; i += 3) {
                a = ord[substr(s, i, 1)]
                b = (i + 1 <= n) ? ord[substr(s, i + 1, 1)] : 0
                c = (i + 2 <= n) ? ord[substr(s, i + 2, 1)] : 0
                v = a * 65536 + b * 256 + c
                out = out substr(t, int(v / 262144) % 64 + 1, 1) substr(t, int(v / 4096) % 64 + 1, 1)
                out = out ((i + 1 <= n) ? substr(t, int(v / 64) % 64 + 1, 1) : "=")
                out = out ((i + 2 <= n) ? substr(t, v % 64 + 1, 1) : "=")
            }
            r = ""
            for (i = length(out); i > 0; i--) r = r substr(out, i, 1)
            print r
        }'
}

field() { printf '%s%-16s%s: %s\n' "$BOLD" "$1" "$RESET" "$2"; }

rdi_show_info() {
    local key="" s st en services="" color logs imp pad
    printf -v pad '%-18s' ''
    INIT=${S_INIT:-$INIT}
    [[ $INIT == runit ]] && detect_runit_dirs
    key=$(tr -d '[:space:]' <"$DATA_DIR/id_ed25519.pub" 2>/dev/null)
    if supervised; then
        st=$(svc_state "$SVC_SUP")
        [[ $st == active ]] && color=$GREEN || color=$RED
        services="$SVC_SUP ${color}${st}${RESET} ($(svc_enabled "$SVC_SUP") at boot, $(init_label "$INIT"))"
        for s in hbbs hbbr; do
            st=$(core_state "$s")
            [[ $st == active ]] && color=$GREEN || color=$RED
            services+=$'\n'"$pad  $s ${color}${st}${RESET}"
        done
        logs="$LOG_DIR/hbbs.log, $LOG_DIR/hbbr.log"
    else
        for s in "$SVC_HBBS" "$SVC_HBBR"; do
            st=$(svc_state "$s")
            en=$(svc_enabled "$s")
            [[ $st == active ]] && color=$GREEN || color=$RED
            [[ -n $services ]] && services+=$'\n'"$pad"
            services+="$s ${color}${st:-unknown}${RESET} ($en at boot, $(init_label "$INIT"))"
        done
        case $INIT in
            systemd) logs="journalctl -u $SVC_HBBS -u $SVC_HBBR" ;;
            runit) logs="$LOG_DIR/hbbs/current, $LOG_DIR/hbbr/current" ;;
            *) logs="$LOG_DIR/hbbs.log, $LOG_DIR/hbbr.log" ;;
        esac
    fi

    field "Name" "$PKG"
    field "Version" "${S_VERSION:-unknown}"
    field "Architecture" "${ARCH:-unknown}"
    field "URL" "$GH_URL"
    field "Install Path" "$INSTALL_DIR"
    field "Data Path" "$DATA_DIR (keys and database)"
    field "Services" "$services"
    field "Run As" "${S_RUN_AS:-unknown}"
    field "Ports" "$TCP_PORTS/tcp  $UDP_PORTS/udp"
    if [[ $S_FIREWALL != none && -n $S_FIREWALL ]]; then
        case $S_FIREWALL in
            iptables | nftables) field "Firewall" "$(fw_label "$S_FIREWALL") (ports opened, re-applied at every start)" ;;
            *) field "Firewall" "$(fw_label "$S_FIREWALL") (ports opened)" ;;
        esac
    else
        field "Firewall" "not managed (make sure the ports above are reachable)"
    fi
    st=$(updater_state)
    if [[ $st == disabled ]]; then
        field "Auto Update" "disabled (re-run the installer to enable it)"
    else
        field "Auto Update" "$st, checks every 30 minutes (log: $LOG_FILE)"
    fi
    [[ -n $S_BOOT_HOOK ]] && field "Boot Hook" "$S_BOOT_HOOK"
    field "Install Date" "${S_DATE:-unknown}"
    field "Logs" "$logs"
    printf '\n'
    msg "Client settings (RustDesk > Settings > Network > ID/Relay server)"
    field "ID Server" "${S_HOST:-unknown}"
    field "Relay Server" "${S_HOST:-unknown}"
    field "API Server" "(leave empty)"
    field "Key" "${key:-not generated yet (start the services)}"
    imp=""
    [[ -n $key && -n $S_HOST ]] && imp=$(import_string "$S_HOST" "$key")
    if [[ -n $imp ]]; then
        printf '\n'
        msg "Import string (copy it, then use \"Import server config\" in the same settings page)"
        printf '%s%s%s\n' "$CYAN" "$imp" "$RESET"
    fi
    printf '\n'
}

# ----------------------------------------------------------------------------
#  Uninstall
# ----------------------------------------------------------------------------

rdi_uninstall() {
    local size=0 purge=0 hooks=() n i label
    if ((!INSTALLED)); then
        err "target not found: $PKG"
        exit 1
    fi
    # The work directory must not live inside what gets removed
    if [[ $WORK_DIR == "$INSTALL_DIR"/* ]]; then
        rm -rf "$WORK_DIR"
        rdi_workdir || die "could not create a work directory"
    fi
    INIT=${S_INIT:-$INIT}
    [[ $INIT == runit ]] && detect_runit_dirs
    plain "checking dependencies..."
    [[ -d $INSTALL_DIR ]] && size=$(du -sk "$INSTALL_DIR" 2>/dev/null | awk '{print $1 * 1024}')
    human "${size:-0}"
    printf '\n%sPackages (1)%s %s-%s\n\n' "$BOLD" "$RESET" "$PKG" "${S_VERSION:-unknown}"
    printf '%s%-24s%s%s\n\n' "$BOLD" "Total Removed Size:" "$RESET" "$HUMAN"
    ask_yn "Do you want to remove these packages?" Y || exit 0
    if [[ -d $DATA_DIR ]]; then
        warn "$DATA_DIR holds the server key; without it every client needs the new key"
        ask_yn "Also delete the keys and database in $DATA_DIR?" N && purge=1
    fi

    msg "Processing package changes..."
    bar "(1/1) removing $PKG" step_remove_files || die "failed to commit transaction (could not remove $PKG)"
    logline "removed $PKG (${S_VERSION:-unknown})"

    msg "Running post-transaction hooks..."
    hooks=()
    [[ $INIT == systemd ]] && hooks+=(reload)
    [[ $S_FIREWALL != none && -n $S_FIREWALL ]] && hooks+=(firewall)
    hooks+=(user)
    ((purge)) && hooks+=(purge)
    n=${#hooks[@]}
    for ((i = 0; i < n; i++)); do
        label="($((i + 1))/$n)"
        case ${hooks[i]} in
            reload) hook "$label Reloading system manager configuration..." systemctl daemon-reload ;;
            firewall) hook "$label Removing firewall rules ($(fw_label "$S_FIREWALL"))..." fw_close "$S_FIREWALL" ;;
            user) hook "$label Removing system user accounts..." hook_remove_user || warn "could not remove the '$SVC_USER' user" ;;
            purge) hook "$label Deleting keys and database..." rm -rf "$DATA_DIR" "$LOG_DIR" ;;
        esac
    done
    ((purge)) || warn "$DATA_DIR was kept (key and database), reinstalling will reuse it"
    printf '\n'
    msg2 "RustDesk Server has been removed"
    printf '\n'
}

step_remove_files() {
    local s p
    updater_disable
    be_stop_core
    for s in "$SVC_HBBR" "$SVC_HBBS" "$SVC_SUP"; do
        svc_disable "$s" >/dev/null 2>&1
        svc_remove_files "$s"
    done
    if [[ $INIT == systemd ]]; then
        systemctl stop "$SVC_FW" 2>/dev/null
        systemctl disable "$SVC_FW" 2>/dev/null
        rm_ours "/etc/systemd/system/$SVC_FW.service"
        for s in "$SVC_HBBS" "$SVC_HBBR" "$SVC_FW" "$SVC_UPD"; do systemctl reset-failed "$s" 2>/dev/null; done
    fi
    boot_hook_remove
    [[ -f $SUP_PID ]] && kill "$(cat "$SUP_PID")" 2>/dev/null
    for s in hbbs hbbr; do
        for p in $(bin_pids "$BIN_DIR/$s"); do kill "$p" 2>/dev/null; done
    done
    rm -rf "$INSTALL_DIR"
}

hook_remove_user() {
    id -u "$SVC_USER" >/dev/null 2>&1 || return 0
    if have userdel; then
        userdel "$SVC_USER" || return 1
        grep -q "^$SVC_USER:" /etc/group && { groupdel "$SVC_USER" 2>/dev/null || true; }
    elif have deluser; then
        deluser "$SVC_USER" || return 1
        grep -q "^$SVC_USER:" /etc/group && { delgroup "$SVC_USER" 2>/dev/null || true; }
    fi
    # Keep the kept data readable by root only once the owner is gone
    [[ -d $DATA_DIR ]] && chown -R root:root "$DATA_DIR" 2>/dev/null
    return 0
}

# ----------------------------------------------------------------------------
#  Main
# ----------------------------------------------------------------------------

main() {
    set +o posix 2>/dev/null
    set -o pipefail
    umask 022
    rdi_globals

    # The installed services run this same code with RDI_MODE set
    if [[ -n ${RDI_MODE:-} ]]; then
        rdi_internal "$RDI_MODE"
        exit $?
    fi

    rdi_colors
    while (($#)); do
        case $1 in
            --uninstall) MODE=uninstall ;;
            *)
                err "unrecognized option '$1'"
                plain "usage:  $APP_ID [--uninstall]"
                exit 1
                ;;
        esac
        shift
    done

    [[ ${RDI_ELEVATED:-0} == 1 ]] || rdi_banner
    [[ $(uname -s) == Linux ]] || die "this script is for Linux, use rustdesk-installer.ps1 on Windows"
    if [[ $MODE == uninstall ]]; then rdi_elevate --uninstall; else rdi_elevate; fi

    trap rdi_cleanup EXIT
    trap rdi_interrupt INT TERM HUP
    rdi_tty
    rdi_cols
    rdi_lock
    if [[ $MODE == uninstall ]]; then rdi_workdir; else rdi_workdir "$INSTALL_DIR"; fi ||
        die "could not create a work directory"
    touch "$LOG_FILE" 2>/dev/null && chmod 0640 "$LOG_FILE" 2>/dev/null
    ((INTERACTIVE)) || warn "no terminal available, using the default answers"

    rdi_detect_arch
    rdi_detect_init
    rdi_load_state
    logline "$APP_ID $APP_VERSION started ($MODE)"

    if [[ $MODE == uninstall ]]; then
        rdi_uninstall
    else
        rdi_install
    fi
}

main "$@"
