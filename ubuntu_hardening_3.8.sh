#!/usr/bin/env bash
# ==============================================================================
#  UBUNTU HARDENING SCRIPT v3.8
#  Description: Interactive, modular hardening for Ubuntu 20.04, 22.04, 24.04, 26.04 LTS
#               and Debian 12, 13
#
#  Notes:
#   - SSH password authentication is intentionally KEPT. Brute-force protection
#     is handled by Fail2Ban, UFW rate limiting, sshd limits and password policy.
#   - Safe to run again: trusted IPs, allowed SSH groups and the settings for
#     automatic updates from the previous run are the defaults.
#   - Every step is optional. Backups: /root/hardening-backup-<timestamp>/
#   - Full log: /var/log/ubuntu-hardening.log
#   - Keep your current SSH session open until you have verified a new login.
# ==============================================================================

SCRIPT_VERSION="3.8"
MANAGED_TAG="# Managed by Ubuntu Hardening Script v${SCRIPT_VERSION}"
MANAGED_TAG_APT="// Managed by Ubuntu Hardening Script v${SCRIPT_VERSION}"
F2B_JAIL="/etc/fail2ban/jail.d/hardening-sshd.conf"
UU_PERIODIC="/etc/apt/apt.conf.d/20auto-upgrades"
UU_CONF="/etc/apt/apt.conf.d/52-hardening-unattended-upgrades"
UU_TIMER_DROPIN="/etc/systemd/system/apt-daily-upgrade.timer.d/hardening.conf"

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)."
    exit 1
fi

# 'su' without '-' on Debian keeps the user's PATH, without the sbin directories
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

# No 'set -e': errors are handled per step so a single failure never leaves
# the system half-configured (e.g. firewall reset but not re-enabled).
set -o pipefail

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_FILE="/var/log/ubuntu-hardening.log"
BACKUP_DIR="/root/hardening-backup-${TIMESTAMP}"
mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR"

# The log lists accounts, trusted IPs and firewall rules: root-only
touch "$LOG_FILE" && chmod 600 "$LOG_FILE"
# Copies stdin to the log and the terminal, like tee, but never waits for a terminal that
# is gone. With sudo-rs (Ubuntu 26.04) the terminal stays open but unread after a dropped
# SSH session, so tee, and then apt, would hang as soon as its buffer is full.
log_writer() {  # log_writer FILE
    if ! command -v python3 &>/dev/null; then
        trap '' HUP PIPE INT TERM
        exec tee --output-error=warn -a "$1"
    fi
    exec python3 -I -c '
import os, select, signal, sys, time
for s in (signal.SIGHUP, signal.SIGPIPE, signal.SIGINT, signal.SIGTERM):
    signal.signal(s, signal.SIG_IGN)
log = os.open(sys.argv[1], os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
out, stalled = 1, False
if os.isatty(1):
    try:    # own file description: O_NONBLOCK must not affect other users of the terminal
        out = os.open("/proc/self/fd/1", os.O_WRONLY | os.O_NONBLOCK | os.O_NOCTTY)
    except OSError:
        pass
while True:
    data = os.read(0, 65536)
    if not data:
        break
    rest = data
    try:
        while rest:
            rest = rest[os.write(log, rest):]
    except OSError:                 # e.g. disk full: go on without the log
        pass
    end = time.monotonic() + (0 if stalled else 15)
    while data and out is not None:
        try:
            data = data[os.write(out, data):]
            stalled = False
        except BlockingIOError:
            if time.monotonic() >= end:
                stalled = True      # skip this output, but try again with the next
                break
            select.select([], [out], [], 0.5)
        except OSError:
            out = None              # terminal is gone
' "$1"
}

# If the SSH session drops, the current step is finished and the script then stops at the
# next question (see ask_line).
trap '' HUP
exec > >(log_writer "$LOG_FILE") 2>&1
# Wait for the log writer at exit, so the end of the log is complete before the prompt returns
TEE_PID=$!
trap 'exec >&- 2>&-; wait "$TEE_PID" 2>/dev/null' EXIT

# ------------------------------------------------------------------------------
#  HELPERS
# ------------------------------------------------------------------------------
WARN_COUNT=0
info()   { echo "[*] $*"; }
ok()     { echo "[+] $*"; }
warn()   { echo "[!] $*"; WARN_COUNT=$((WARN_COUNT + 1)); }
header() {
    echo ""
    echo "-------------------------------------------------------"
    echo "$*"
    echo "-------------------------------------------------------"
}

# Ctrl+D or closed input is never an answer: stop instead of using the defaults
input_closed() {
    echo ""
    warn "Input closed - stopping. Steps already completed are kept (see $LOG_FILE)."
    exit 1
}

# The shell (or sshd) that started this script, past sudo/su. It is gone after a dropped session.
LAUNCHER=$PPID
while [[ $(cat "/proc/$LAUNCHER/comm" 2>/dev/null) =~ ^(sudo|su)(-rs)?$ ]]; do
    LAUNCHER=$(awk '$1 == "PPid:" {print $2}' "/proc/$LAUNCHER/status" 2>/dev/null)
done
[[ $LAUNCHER =~ ^[0-9]+$ ]] || LAUNCHER=0      # 0 = unknown (e.g. 'docker exec'): not checked

# ask_line VARNAME "Prompt"  - read one line; stops the script if the input or session is gone
ask_line() {
    local __rc
    printf '%s' "$2"
    if [[ ! -t 0 ]]; then
        read -r "$1" || input_closed
        return 0
    fi
    while true; do
        (( LAUNCHER <= 1 )) || [[ -d /proc/$LAUNCHER ]] || input_closed
        read -r -t 5 "$1" && return 0
        __rc=$?
        (( __rc > 128 )) || input_closed      # > 128 = timeout: check the session and wait on
    done
}

# ask_yes "Question" [y|n]  -> accepts y/yes/j/ja (any case); default when blank
ask_yes() {
    local question="$1" default="${2:-n}" hint answer
    [[ $default == "y" ]] && hint="[Y/n]" || hint="[y/N]"
    ask_line answer "$question $hint: "
    answer="${answer:-$default}"
    [[ "${answer,,}" =~ ^(y|yes|j|ja)$ ]]
}

# Copy a file into BACKUP_DIR, preserving its full path
backup_file() {
    local src="$1"
    [[ -e "$src" ]] || return 0
    mkdir -p "$BACKUP_DIR$(dirname "$src")"
    cp -a "$src" "$BACKUP_DIR$src"
}

# Restore a file from BACKUP_DIR (returns 1 if no backup existed)
restore_file() {
    local dst="$1"
    [[ -e "$BACKUP_DIR$dst" ]] || return 1
    cp -a "$BACKUP_DIR$dst" "$dst"
}

# apt-get install, refreshing the package lists once first if step 1 was skipped
APT_UPDATED=0
apt_install() {
    if (( ! APT_UPDATED )); then
        apt-get update >/dev/null 2>&1 && APT_UPDATED=1
    fi
    apt-get "${APT_OPTS[@]}" install "$@"
}

# IPv4/IPv6 address or network (CIDR)
valid_net() {
    if command -v python3 &>/dev/null; then
        python3 -c 'import ipaddress,sys; ipaddress.ip_network(sys.argv[1], strict=False)' "$1" 2>/dev/null
    else
        [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ || $1 =~ ^[0-9A-Fa-f:]+(/[0-9]{1,3})?$ ]]
    fi
}

# Normalise H:MM / HH:MM to HH:MM; returns 1 if invalid
normalize_time() {
    [[ $1 =~ ^([0-9]{1,2}):([0-9]{2})$ ]] || return 1
    local h=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]}))
    (( h <= 23 && m <= 59 )) || return 1
    printf '%02d:%02d' "$h" "$m"
}

# Value of a scalar apt config option, e.g. apt_value Unattended-Upgrade::Automatic-Reboot
apt_value() {
    apt-config dump 2>/dev/null | awk -v k="$1" '$1==k { gsub(/[";]/, "", $2); v=$2 } END { print v }'
}

ensure_sshd_rundir() {
    # Needed for 'sshd -t' / 'sshd -T' on socket-activated systems (22.10+)
    mkdir -p /run/sshd && chmod 0755 /run/sshd
}

# Trusted IPs in the Fail2Ban jail from an earlier run (may span several lines)
jail_trusted_ips() {
    [[ -f $F2B_JAIL ]] || return 0
    awk '/^ignoreip[[:space:]]*=/ { on = 1; sub(/^[^=]*=/, ""); print; next }
         on && /^[[:space:]]+[^[:space:]#;]/ { print; next }
         { on = 0 }' "$F2B_JAIL" | tr ', ' '\n\n' | grep -vxE '127\.0\.0\.1(/8)?|::1|[[:space:]]*' | xargs
}

# Client IP of the SSH session this script runs in; returns 1 if there is none.
# sudo removes SSH_CONNECTION, and 'who' knows no sessions on Ubuntu 26.04 (no utmp),
# but the login shell further up the process tree still has the variable.
ssh_client_ip() {
    local pid=$$ conn
    while [[ $pid =~ ^[0-9]+$ ]] && (( pid > 1 )); do
        conn=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^SSH_CONNECTION=//p')
        if [[ -n $conn ]]; then
            echo "${conn%% *}"
            return 0
        fi
        pid=$(awk '$1 == "PPid:" {print $2}' "/proc/$pid/status" 2>/dev/null)
    done
    who -m 2>/dev/null | sed -n 's/.*(\([^)]*\)).*/\1/p' | grep .
}

get_ssh_ports() {
    local ports=""
    if command -v sshd &>/dev/null; then
        ensure_sshd_rundir
        ports=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -un | xargs)
    fi
    echo "${ports:-22}"
}

timesync_service() {
    local s
    for s in chrony chronyd systemd-timesyncd ntpsec ntp; do
        if systemctl is-active --quiet "$s" 2>/dev/null; then
            echo "$s"
            return 0
        fi
    done
    return 1
}

docker_present() {
    command -v docker &>/dev/null || grep -q '^docker\.service' <<<"$(systemctl list-unit-files docker.service 2>/dev/null)"
}

reload_ssh() {
    if systemctl is-active --quiet ssh.service 2>/dev/null; then
        systemctl reload ssh.service
    elif systemctl is-active --quiet sshd.service 2>/dev/null; then
        systemctl reload sshd.service
    elif systemctl is-active --quiet ssh.socket 2>/dev/null; then
        info "SSH is socket-activated; new settings apply to new connections."
    else
        warn "No active SSH service found - start it manually."
        return 1
    fi
}

# Non-root members of sudo/admin (supplementary AND primary group)
get_admin_users() {
    local g gid members users=()
    for g in sudo admin; do
        getent group "$g" >/dev/null || continue
        members=$(getent group "$g" | cut -d: -f4 | tr ',' ' ')
        gid=$(getent group "$g" | cut -d: -f3)
        # shellcheck disable=SC2206,SC2207
        users+=($members $(awk -F: -v gid="$gid" '$4==gid {print $1}' /etc/passwd))
    done
    printf '%s\n' "${users[@]}" | grep -v -e '^root$' -e '^$' | sort -u | xargs
}

# Port spec: 8080 | 8080/tcp | 60000:61000/udp (ranges require protocol)
valid_port_spec() {
    local spec="$1" p1 p2 proto
    [[ $spec =~ ^([0-9]{1,5})(:([0-9]{1,5}))?(/(tcp|udp))?$ ]] || return 1
    p1=$((10#${BASH_REMATCH[1]}))
    p2=${BASH_REMATCH[3]}
    proto=${BASH_REMATCH[5]}
    (( p1 >= 1 && p1 <= 65535 )) || return 1
    if [[ -n $p2 ]]; then
        p2=$((10#$p2))
        (( p2 > p1 && p2 <= 65535 )) || return 1
        [[ -n $proto ]] || return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
#  ENVIRONMENT DETECTION
# ------------------------------------------------------------------------------
OS_ID=$(. /etc/os-release 2>/dev/null && echo "${ID:-unknown}")
OS_VER=$(. /etc/os-release 2>/dev/null && echo "${VERSION_ID:-unknown}")
OS_MAJOR="${OS_VER%%.*}"
[[ $OS_MAJOR =~ ^[0-9]+$ ]] || OS_MAJOR=0       # e.g. Debian testing has no VERSION_ID

IN_SSH=0
ssh_client_ip >/dev/null && IN_SSH=1
ADMIN_USER="${SUDO_USER:-root}"

declare -A STATUS
for i in 1 2 3 4 5 6 7 8; do STATUS[$i]="Skipped"; done

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

echo "======================================================="
echo "       UBUNTU/DEBIAN HARDENING SCRIPT v${SCRIPT_VERSION}"
echo "       Detected OS : ${OS_ID^} $OS_VER"
echo "       Log file    : $LOG_FILE"
echo "       Backups     : $BACKUP_DIR"
echo "======================================================="

if [[ $OS_ID != "ubuntu" && $OS_ID != "debian" ]]; then
    warn "This system does not identify as Ubuntu or Debian."
    ask_yes "Continue anyway?" n || exit 1
elif [[ ($OS_ID == "ubuntu" && $OS_MAJOR -gt 0 && $OS_MAJOR -lt 20) || ($OS_ID == "debian" && $OS_MAJOR -gt 0 && $OS_MAJOR -lt 12) ]]; then
    warn "${OS_ID^} $OS_VER is not supported by this script."
    ask_yes "Continue anyway?" n || exit 1
fi

if (( IN_SSH )); then
    warn "You are connected via SSH. Keep this session open and verify a NEW login"
    warn "from another terminal before logging out."
fi

# ==============================================================================
#  STEP 1: UPDATES & TIME SYNC
# ==============================================================================
header "STEP 1: System updates & time synchronization"
echo "Runs apt full-upgrade (keeps existing config files) and ensures time sync is active."
if ask_yes "Execute step 1?" y; then
    s1=""
    info "Updating package lists and upgrading packages..."
    if apt-get update && APT_UPDATED=1 && apt-get "${APT_OPTS[@]}" full-upgrade; then
        ok "Packages upgraded."
        s1="Packages upgraded"
    else
        warn "Package upgrade failed - see the log."
        s1="Upgrade FAILED"
    fi

    if svc=$(timesync_service); then
        ok "Time sync already handled by '$svc' - leaving it untouched."
        s1+=", time sync: $svc (existing)"
    elif dpkg -s chrony &>/dev/null; then
        if systemctl enable --now chrony; then
            ok "chrony enabled."
            s1+=", time sync: chrony enabled"
        else
            warn "Could not start chrony."
            s1+=", time sync FAILED"
        fi
    else
        if ! grep -q timesyncd <<<"$(systemctl list-unit-files systemd-timesyncd.service 2>/dev/null)"; then
            apt_install systemd-timesyncd
        fi
        if timedatectl set-ntp true; then
            ok "systemd-timesyncd enabled."
            s1+=", time sync: systemd-timesyncd"
        else
            warn "Could not enable time synchronization."
            s1+=", time sync FAILED"
        fi
    fi
    STATUS[1]="$s1"
fi

# ==============================================================================
#  STEP 2: AUTOMATIC UPDATES (unattended-upgrades)
# ==============================================================================
header "STEP 2: Automatic updates (unattended-upgrades)"
echo "Daily automatic updates, removal of old kernels, and optional automatic"
echo "reboot when an update (e.g. a new kernel) requires it."
if ask_yes "Execute step 2?" y; then
    if apt_install unattended-upgrades; then
        # Answers from an earlier run are the defaults, so running again does not change them
        prev_updates=n prev_reboot=n reboot_time="03:30"
        if [[ -f $UU_CONF ]]; then
            grep -qE '^[^/#]*\$\{distro_codename\}-updates' "$UU_CONF" && prev_updates=y
            grep -qE '^Unattended-Upgrade::Automatic-Reboot "true"' "$UU_CONF" && prev_reboot=y
            rt=$(sed -n 's/^Unattended-Upgrade::Automatic-Reboot-Time "\(.*\)";.*/\1/p' "$UU_CONF" | tail -n 1)
            rt=$(normalize_time "$rt") && reboot_time=$rt
        fi

        if [[ $OS_ID == "debian" ]]; then
            # The kernel hook in unattended-upgrades creates /var/run/reboot-required
            s2="security + point releases"
            echo "  By default SECURITY updates and stable point releases are installed automatically."
        else
            # update-notifier-common creates /var/run/reboot-required after kernel updates
            apt_install update-notifier-common >/dev/null 2>&1 || warn "Could not install update-notifier-common."
            s2="security"
            echo "  By default only SECURITY updates are installed automatically."
        fi
        include_updates=0
        ask_yes "  -> Also install regular bug-fix updates (-updates) automatically?" "$prev_updates" && include_updates=1

        echo "  Kernel, libc and systemd updates only take effect after a reboot."
        auto_reboot=0
        if ask_yes "  -> Reboot automatically when an update requires it?" "$prev_reboot"; then
            auto_reboot=1
            ask_line rt_input "  -> Reboot time, HH:MM in server time ($(date +%Z)) [$reboot_time]: "
            rt_input=${rt_input#"${rt_input%%[![:space:]]*}"}
            rt_input=${rt_input%"${rt_input##*[![:space:]]}"}
            if [[ -n $rt_input ]]; then
                if rt=$(normalize_time "$rt_input"); then
                    reboot_time=$rt
                else
                    warn "Invalid time '$rt_input' - using $reboot_time."
                fi
            fi
        fi

        backup_file "$UU_PERIODIC"
        backup_file "$UU_CONF"
        backup_file "$UU_TIMER_DROPIN"

        # --- Schedule (what runs daily) ---
        cat > "$UU_PERIODIC" <<EOF
$MANAGED_TAG_APT
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOF

        # --- Behaviour (sorts after 50unattended-upgrades, so these values win) ---
        reboot_bool=false; (( auto_reboot )) && reboot_bool=true
        cat > "$UU_CONF" <<EOF
$MANAGED_TAG_APT
// Security updates are allowed by 50unattended-upgrades (distro default).
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
// Older unused packages are only removed manually (step 8 shows them first)
Unattended-Upgrade::Remove-Unused-Dependencies "false";
Unattended-Upgrade::Automatic-Reboot "${reboot_bool}";
// Reboot even if a (possibly forgotten) SSH session is open
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "${reboot_time}";
Unattended-Upgrade::SyslogEnable "true";
EOF
        if (( include_updates )) && [[ $OS_ID == "debian" ]]; then
            # Debian: the archive name is 'stable-updates', only the codename is 'trixie-updates'
            cat >> "$UU_CONF" <<'EOF'
// Also allow regular bug-fix updates
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=${distro_codename}-updates";
};
EOF
        elif (( include_updates )); then
            cat >> "$UU_CONF" <<'EOF'
// Also allow regular bug-fix updates
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-updates";
};
EOF
        fi

        # --- Timing: install ~2h before the reboot, so both happen the same night ---
        if (( auto_reboot )); then
            h=$((10#${reboot_time%%:*}))
            install_time=$(printf '%02d:%s' $(( (h + 22) % 24 )) "${reboot_time##*:}")
            mkdir -p "$(dirname "$UU_TIMER_DROPIN")"
            cat > "$UU_TIMER_DROPIN" <<EOF
$MANAGED_TAG
# Install updates about 2 hours before the automatic reboot (${reboot_time})
[Timer]
OnCalendar=
OnCalendar=*-*-* ${install_time}
RandomizedDelaySec=60m
EOF
            info "Updates install daily at ${install_time} (+0-60 min), reboot (if needed) at ${reboot_time}."
        else
            rm -f "$UU_TIMER_DROPIN"
            rmdir "$(dirname "$UU_TIMER_DROPIN")" 2>/dev/null || true
        fi
        systemctl daemon-reload

        # --- Enable timers (unmask first in case a VPS template masked them) ---
        systemctl unmask apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
        systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1
        systemctl restart apt-daily-upgrade.timer >/dev/null 2>&1
        systemctl enable --now unattended-upgrades.service >/dev/null 2>&1 || true

        # --- Verify ---
        uu_ok=1
        if [[ $(apt_value APT::Periodic::Unattended-Upgrade) != "1" ]]; then
            warn "APT::Periodic::Unattended-Upgrade is not 1 - overridden by another file in /etc/apt/apt.conf.d/."
            uu_ok=0
        fi
        if [[ $(apt_value Unattended-Upgrade::Automatic-Reboot) != "$reboot_bool" ]]; then
            warn "Automatic-Reboot is not '$reboot_bool' - overridden by another file in /etc/apt/apt.conf.d/."
            uu_ok=0
        fi
        for t in apt-daily.timer apt-daily-upgrade.timer; do
            if ! systemctl is-active --quiet "$t"; then
                warn "$t is not active."
                uu_ok=0
            fi
        done

        info "Testing configuration (unattended-upgrade --dry-run, can take up to a minute)..."
        if dry=$(timeout 300 unattended-upgrade --dry-run --debug 2>&1); then
            origins=$(grep -m1 'Allowed origins' <<<"$dry" | sed 's/^.*Allowed origins are: //')
            ok "Dry run OK. Allowed origins: ${origins:-see log}"
        else
            warn "Dry run failed - run 'sudo unattended-upgrade --dry-run --debug' for details."
            tail -n 5 <<<"$dry"
            uu_ok=0
        fi

        (( include_updates )) && s2+=" + updates"
        if (( auto_reboot )); then s2+=", auto reboot ${reboot_time}"; else s2+=", no auto reboot"; fi
        if (( uu_ok )); then
            ok "Automatic updates configured and verified."
            STATUS[2]="Completed ($s2)"
        else
            STATUS[2]="Configured with WARNINGS ($s2)"
        fi
    else
        warn "Could not install unattended-upgrades."
        STATUS[2]="FAILED (package installation)"
    fi
fi

# ==============================================================================
#  STEP 3: SECURITY TOOLS (Fail2Ban & UFW)
# ==============================================================================
header "STEP 3: Security tools (Fail2Ban & UFW)"
echo "Installs Fail2Ban and UFW and sets up a strict Fail2Ban SSH jail."
if ask_yes "Execute step 3?" y; then
    if apt_install fail2ban ufw; then
        s3="Installed"

        # --- Fail2Ban SSH jail ---
        F2B_PORTS=$(get_ssh_ports | tr ' ' ',')
        echo "  Trusted admin IPs/networks are never banned (e.g. office/VPN: '203.0.113.0/24')."
        f2b_prev=$(jail_trusted_ips)
        if [[ -n $f2b_prev ]]; then
            echo "  From the previous run: $f2b_prev"
            ask_line f2b_input "  -> Trusted IPs/networks, space separated (blank = keep these, 'none' = remove all): "
        else
            ask_line f2b_input "  -> Trusted IPs/networks, space separated (blank = none): "
        fi
        f2b_ignore=""
        f2b_input=$(xargs <<<"${f2b_input//,/ }" 2>/dev/null)
        [[ -z $f2b_input ]] && f2b_ignore=" $f2b_prev"
        read -ra f2b_items <<<"$f2b_input"
        for item in "${f2b_items[@]}"; do
            [[ ${item,,} =~ ^(n|no|nei|none)$ ]] && continue
            if valid_net "$item"; then
                f2b_ignore+=" $item"
            else
                warn "Invalid IP/network '$item' - not added to the whitelist."
            fi
        done
        f2b_ignore=${f2b_ignore# }

        f2b_backend=""
        if [[ ! -f /var/log/auth.log ]]; then
            # No rsyslog auth.log: read from the systemd journal instead
            # OpenSSH 9.8+ uses sshd-session, 10.0+ splits pre-auth into sshd-auth
            apt_install python3-systemd >/dev/null 2>&1 || true
            f2b_backend=$'backend            = systemd\njournalmatch       = _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session + _COMM=sshd-auth'
        fi

        backup_file "$F2B_JAIL"
        cat > "$F2B_JAIL" <<EOF
$MANAGED_TAG
[sshd]
enabled            = true
port               = $F2B_PORTS
maxretry           = 3
findtime           = 10m
bantime            = 1h
bantime.increment  = true
bantime.factor     = 2
bantime.maxtime    = 1w
ignoreip           = 127.0.0.1/8 ::1 $f2b_ignore
$f2b_backend
EOF

        if fail2ban-client -t >/dev/null 2>&1; then
            systemctl enable fail2ban >/dev/null 2>&1
            systemctl restart fail2ban
            sleep 2
            if fail2ban-client status sshd >/dev/null 2>&1; then
                ok "Fail2Ban sshd jail active (3 attempts / 10 min, ban 1h, escalating to 1 week)."
                s3+=", Fail2Ban sshd jail active"
            else
                warn "Fail2Ban started but the sshd jail is not running - check 'fail2ban-client status'."
                s3+=", Fail2Ban jail NOT running"
            fi
        else
            warn "Fail2Ban configuration test failed - reverting jail file."
            fail2ban-client -t 2>&1 | tail -n 5
            restore_file "$F2B_JAIL" || rm -f "$F2B_JAIL"
            systemctl enable --now fail2ban >/dev/null 2>&1 || true
            s3+=", Fail2Ban jail FAILED (reverted)"
        fi
        STATUS[3]="$s3"
    else
        warn "Package installation failed."
        STATUS[3]="FAILED (package installation)"
    fi
fi

# ==============================================================================
#  STEP 4: SSH CONFIGURATION (password authentication kept)
# ==============================================================================
header "STEP 4: SSH configuration (password authentication is kept)"
echo "Disables root login, limits login attempts/time and drops dead sessions."

# Debian installs without sudo when root got a password in the installer
if ! command -v sudo &>/dev/null; then
    warn "sudo is not installed. Without it, admin users need the root password (su) after root login over SSH is disabled."
    ask_yes "Install sudo?" y && { apt_install sudo || warn "Could not install sudo."; }
fi

do_ssh=0
ADMIN_USERS=$(get_admin_users)
if [[ -z $ADMIN_USERS ]]; then
    warn "No non-root users found in the sudo/admin group!"
    warn "Create a sudo user before disabling root login."
    ask_yes "Proceed with SSH changes anyway? (NOT RECOMMENDED)" n && do_ssh=1
else
    ok "Admin users: $ADMIN_USERS"
    pw_users=""
    for u in $ADMIN_USERS; do
        [[ $(passwd -S "$u" 2>/dev/null | awk '{print $2}') == "P" ]] && pw_users+="$u "
    done
    if [[ -z $pw_users ]]; then
        warn "None of the admin users has a usable password - you may lock yourself out."
        ask_yes "Execute step 4 anyway?" n && do_ssh=1
    else
        ok "Admin users with password: $pw_users"
        ask_yes "Execute step 4?" y && do_ssh=1
    fi
fi

if (( do_ssh )); then
    # --- Optional AllowGroups ---
    echo ""
    echo "  Optional: allow SSH only for members of specific group(s), e.g. 'sudo' or 'sshusers'."
    echo "  (Create a custom group first: groupadd sshusers && usermod -aG sshusers <user>)"
    prev_groups=$(awk 'tolower($1) == "allowgroups" { $1 = ""; print }' /etc/ssh/sshd_config.d/00-hardening.conf 2>/dev/null | xargs)
    [[ -n $prev_groups ]] || prev_groups=$(sed -n '/^# BEGIN HARDENING BLOCK/,/^# END HARDENING BLOCK/p' /etc/ssh/sshd_config 2>/dev/null \
        | awk 'tolower($1) == "allowgroups" { $1 = ""; print }' | xargs)
    if [[ -n $prev_groups ]]; then
        echo "  From the previous run: $prev_groups"
        ask_line allow_groups "  -> Allowed group(s), space separated (blank = keep, 'none' = no restriction): "
        allow_groups=$(xargs <<<"$allow_groups" 2>/dev/null)
        [[ -n $allow_groups ]] || allow_groups=$prev_groups
        [[ ${allow_groups,,} == "none" ]] && allow_groups=""
    else
        ask_line allow_groups "  -> Allowed group(s), space separated (blank = no restriction): "
    fi
    if [[ -n $allow_groups ]]; then
        valid=1
        for g in $allow_groups; do
            getent group "$g" >/dev/null || { warn "Group '$g' does not exist."; valid=0; }
        done
        if (( valid )) && [[ $ADMIN_USER != "root" ]]; then
            in_group=0
            for g in $allow_groups; do
                grep -qx "$g" <<<"$(id -nG "$ADMIN_USER" | tr ' ' '\n')" && in_group=1
            done
            if (( ! in_group )); then
                warn "Your user '$ADMIN_USER' is not in any of these groups - that would lock you out."
                valid=0
            fi
        fi
        (( valid )) && allow_groups=$(xargs <<<"$allow_groups") || { warn "AllowGroups skipped."; allow_groups=""; }
    fi

    SSH_SETTINGS=(
        "PermitRootLogin no"
        "PasswordAuthentication yes"
        "PermitEmptyPasswords no"
        "MaxAuthTries 3"
        "LoginGraceTime 30"
        "MaxStartups 10:30:60"
        "ClientAliveInterval 300"
        "ClientAliveCountMax 2"
        "X11Forwarding no"
    )
    [[ -n $allow_groups ]] && SSH_SETTINGS+=("AllowGroups $allow_groups")

    # Password authentication is kept by design. Say so clearly if it was off before.
    ensure_sshd_rundir
    SSHD_BEFORE=$(sshd -T 2>/dev/null)
    prev_pwauth=$(awk '$1=="passwordauthentication" {print $2}' <<<"$SSHD_BEFORE")
    if [[ $prev_pwauth == "no" ]]; then
        info "SSH password authentication is currently OFF (key-only, e.g. cloud-init)."
        info "This step turns it ON by design - Fail2Ban, rate limiting and the password policy protect it."
    fi

    # OpenSSH 9.8+ (Ubuntu 26.04+): exempt trusted admin/NAT IPs from PerSourcePenalties too
    # (read from the jail, so they are kept when only this step is run; no host names here)
    exempt_csv=""
    for item in $(jail_trusted_ips); do valid_net "$item" && exempt_csv+="${exempt_csv:+,}$item"; done
    if [[ -n $exempt_csv ]] && grep -q '^persourcepenaltyexemptlist ' <<<"$SSHD_BEFORE"; then
        SSH_SETTINGS+=("PerSourcePenaltyExemptList $exempt_csv")
        info "OpenSSH PerSourcePenalties detected: exempting trusted IPs ($exempt_csv)."
    fi

    SSHD_MAIN=/etc/ssh/sshd_config
    SSHD_DROPIN=/etc/ssh/sshd_config.d/00-hardening.conf
    removed_dropins=()

    if grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_MAIN"; then
        SSH_MODE="dropin"
        info "Using drop-in file $SSHD_DROPIN (first value wins in sshd, so '00-' takes priority)."
        mkdir -p /etc/ssh/sshd_config.d
        backup_file "$SSHD_DROPIN"
        # Remove drop-ins from older hardening runs (backed up first)
        for f in /etc/ssh/sshd_config.d/*hardening*.conf; do
            [[ -e $f && $f != "$SSHD_DROPIN" ]] || continue
            backup_file "$f"
            rm -f "$f"
            removed_dropins+=("$f")
            info "Removed older hardening drop-in: $f"
        done
        { echo "$MANAGED_TAG"; printf '%s\n' "${SSH_SETTINGS[@]}"; } > "$SSHD_DROPIN"
        chmod 644 "$SSHD_DROPIN"
    else
        SSH_MODE="main"
        info "No Include directive found - adding a managed block at the top of $SSHD_MAIN."
        backup_file "$SSHD_MAIN"
        sed -i '/^# BEGIN HARDENING BLOCK/,/^# END HARDENING BLOCK/d' "$SSHD_MAIN"
        tmp=$(mktemp)
        {
            echo "# BEGIN HARDENING BLOCK"
            echo "$MANAGED_TAG"
            printf '%s\n' "${SSH_SETTINGS[@]}"
            echo "# END HARDENING BLOCK"
            echo ""
            cat "$SSHD_MAIN"
        } > "$tmp"
        cat "$tmp" > "$SSHD_MAIN"
        rm -f "$tmp"
    fi

    ensure_sshd_rundir
    if sshd -t; then
        if reload_ssh; then
            # Verify the settings are actually effective
            SSHD_EFFECTIVE=$(sshd -T 2>/dev/null)
            mismatch=0
            for line in "${SSH_SETTINGS[@]}"; do
                key=${line%% *}
                val=${line#* }
                actual=$(awk -v k="${key,,}" '$1==k { $1=""; sub(/^ /,""); out = out (out ? " " : "") $0 } END { print out }' <<<"$SSHD_EFFECTIVE")
                if [[ "${actual,,}" != "${val,,}" ]]; then
                    warn "Effective '$key' is '$actual' (expected '$val') - overridden by another config file."
                    mismatch=1
                fi
            done
            if (( mismatch )); then
                STATUS[4]="Applied with WARNINGS (some settings overridden)"
            else
                ok "All SSH settings verified with 'sshd -T'."
                STATUS[4]="Completed (root login off, limits set, password auth kept)"
            fi
            (( IN_SSH )) && warn "Test a NEW SSH login in another terminal before closing this one!"
        else
            STATUS[4]="Config written, but SSH reload FAILED"
        fi
    else
        warn "SSH configuration test failed - rolling back."
        if [[ $SSH_MODE == "dropin" ]]; then
            restore_file "$SSHD_DROPIN" || rm -f "$SSHD_DROPIN"
            for f in "${removed_dropins[@]}"; do restore_file "$f"; done
        else
            restore_file "$SSHD_MAIN"
        fi
        STATUS[4]="FAILED (syntax error, rolled back)"
    fi
fi

# ==============================================================================
#  STEP 5: FIREWALL (UFW)
# ==============================================================================
header "STEP 5: Firewall (UFW)"
if ask_yes "Configure UFW firewall?" y; then
    if ! command -v ufw &>/dev/null; then
        info "UFW is not installed - installing..."
        apt_install ufw || warn "Could not install UFW."
    fi

    if command -v ufw &>/dev/null; then
        if docker_present; then
            warn "Docker detected: Docker publishes container ports via its own iptables rules,"
            warn "which BYPASS UFW. Bind containers to 127.0.0.1 or use the DOCKER-USER chain."
        fi

        do_reset=1
        if grep -q '^Status: active' <<<"$(ufw status)"; then
            info "Current firewall rules:"
            ufw status numbered
            ask_yes "Reset rules and create a new configuration?" n || do_reset=0
        fi

        if (( do_reset )); then
            # Collect ALL choices before touching the firewall
            SSH_PORTS=$(get_ssh_ports)
            info "Detected SSH port(s): $SSH_PORTS"

            open_ssh=0
            ask_yes "  -> Open SSH (port(s) $SSH_PORTS)?" y && open_ssh=1

            ssh_sources=()
            if (( open_ssh )); then
                echo "     Restricting SSH to known source IPs is the strongest protection when passwords are used."
                ask_line src_input "  -> Allowed SSH source IPs/networks, space separated (blank = everyone, rate limited): "
                for src in $src_input; do
                    if ufw --dry-run allow from "$src" to any port 22 proto tcp >/dev/null 2>&1; then
                        ssh_sources+=("$src")
                    else
                        warn "Invalid source '$src' - ignored."
                    fi
                done
                if [[ -n $src_input && ${#ssh_sources[@]} -eq 0 ]]; then
                    warn "No valid sources given - SSH will be open to everyone (rate limited)."
                fi
            elif (( IN_SSH )); then
                warn "You are connected via SSH. Not opening SSH WILL lock you out!"
                confirm=""
                ask_line confirm "     Type YES to continue without SSH, anything else opens SSH: "
                [[ $confirm == "YES" ]] || open_ssh=1
            fi

            open_web=0
            ask_yes "  -> Open HTTP/HTTPS (80/443)?" n && open_web=1

            extra_ports=() extra_input=""
            ask_line extra_input "  -> Additional ports (e.g. '8080 3000/tcp 60000:61000/udp', blank = none): "
            for p in $extra_input; do
                [[ "${p,,}" =~ ^(n|no|nei)$ ]] && continue
                if valid_port_spec "$p" && ufw --dry-run allow "$p" >/dev/null 2>&1; then
                    extra_ports+=("$p")
                else
                    warn "Invalid port spec '$p' - ignored. (Ranges need a protocol, e.g. 6000:6100/tcp)"
                fi
            done

            # Apply
            info "Backing up current UFW state to $BACKUP_DIR"
            ufw status verbose > "$BACKUP_DIR/ufw_status_before.txt" 2>&1 || true
            cp -a /etc/ufw "$BACKUP_DIR/etc-ufw" 2>/dev/null || true

            ufw --force reset >/dev/null
            ufw default deny incoming >/dev/null
            ufw default allow outgoing >/dev/null

            opened=()
            if (( open_ssh )); then
                for port in $SSH_PORTS; do
                    if (( ${#ssh_sources[@]} == 0 )); then
                        ufw limit "$port/tcp" comment 'SSH (rate limited)' >/dev/null && opened+=("SSH $port (limited)")
                    else
                        for src in "${ssh_sources[@]}"; do
                            ufw allow from "$src" to any port "$port" proto tcp comment 'SSH' >/dev/null
                        done
                        opened+=("SSH $port (from ${ssh_sources[*]})")
                    fi
                done
            fi
            if (( open_web )); then
                ufw allow 80/tcp comment 'HTTP' >/dev/null
                ufw allow 443/tcp comment 'HTTPS' >/dev/null
                opened+=("HTTP/HTTPS")
            fi
            for p in "${extra_ports[@]}"; do
                ufw allow "$p" >/dev/null && opened+=("$p")
            done

            ufw logging low >/dev/null
            if ufw --force enable; then
                ok "UFW enabled."
                ufw status verbose
                if (( ${#opened[@]} )); then
                    STATUS[5]="Completed (open: $(IFS=', '; echo "${opened[*]}"))"
                else
                    STATUS[5]="Completed (no incoming ports open)"
                fi
            else
                warn "UFW could not be enabled - restore from $BACKUP_DIR/etc-ufw if needed."
                STATUS[5]="FAILED (UFW not enabled)"
            fi
        else
            STATUS[5]="Kept existing firewall rules"
        fi
    else
        STATUS[5]="FAILED (UFW not available)"
    fi
fi

# ==============================================================================
#  STEP 6: SYSCTL (Kernel/network hardening) + CORE DUMPS
# ==============================================================================
header "STEP 6: Kernel & network hardening (sysctl) + core dumps"
echo "Hardens the network stack, restricts kernel info for normal users and disables core dumps."
if ask_yes "Execute step 6?" y; then
    if [[ $(sysctl -n net.ipv4.ip_forward 2>/dev/null) == "1" ]]; then
        warn "IP forwarding is enabled (router/VPN/containers?). Strict rp_filter is NOT recommended."
    fi
    RP=2
    ask_yes "  -> Use STRICT reverse path filtering (rp_filter=1)? Only for single-homed servers without VPN/containers" n && RP=1

    # Retire sysctl file from older script versions (contained tcp_timestamps=0)
    OLD_SYSCTL=/etc/sysctl.d/99-hardened.conf
    if [[ -f $OLD_SYSCTL ]] && grep -q "Managed by" "$OLD_SYSCTL"; then
        backup_file "$OLD_SYSCTL"
        rm -f "$OLD_SYSCTL"
        info "Removed older sysctl file $OLD_SYSCTL (backed up)."
    fi

    SYSCTL_FILE=/etc/sysctl.d/99-hardening.conf
    backup_file "$SYSCTL_FILE"
    cat > "$SYSCTL_FILE" <<EOF
$MANAGED_TAG

# --- Reverse path filtering (1 = strict, 2 = loose) ---
net.ipv4.conf.all.rp_filter = $RP
net.ipv4.conf.default.rp_filter = $RP

# --- Source routing ---
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0

# --- ICMP redirects ---
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0

# --- ICMP / TCP ---
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1
# Kept at default (1) explicitly to undo older hardening that disabled it
net.ipv4.tcp_timestamps = 1

# --- Kernel information & attack surface ---
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.unprivileged_bpf_disabled = 1

# --- Core dumps from setuid programs ---
fs.suid_dumpable = 0
EOF

    # Only stderr counts: stdout lists every key set, and some key names contain "error"
    sysctl_err=$(sysctl -e --system 2>&1 >/dev/null)
    # Judge by the values in effect, not by the messages: on Ubuntu 20.04/22.04 sysctl
    # complains about the distribution's own files ("Invalid argument")
    sysctl_bad=""
    while IFS='=' read -r key val; do
        key=${key//[[:space:]]/}; val=${val//[[:space:]]/}
        cur=$(sysctl -n "$key" 2>/dev/null) || continue      # not in this kernel (e.g. IPv6 off)
        [[ $cur == "$val" ]] || sysctl_bad+="    $key is '$cur' (expected '$val')"$'\n'
    done < <(grep -E '^[a-z]' "$SYSCTL_FILE")
    if [[ -z $sysctl_bad ]]; then
        ok "Sysctl settings applied and verified."
        [[ -n $sysctl_err ]] && info "Messages about settings in other files (not from this script):" && echo "$sysctl_err"
        s6="Completed (network/kernel hardened, rp_filter=$RP)"
    else
        warn "Some sysctl settings are not in effect (overridden by another file, or refused by the kernel):"
        printf '%s' "$sysctl_bad"
        [[ -n $sysctl_err ]] && echo "$sysctl_err"
        s6="Applied with WARNINGS"
    fi

    # The kernel uses max(all, <interface>) for rp_filter. Existing interfaces
    # already have 2, so strict mode would only take effect after a reboot.
    if (( RP == 1 )); then
        for f in /proc/sys/net/ipv4/conf/*/rp_filter; do
            iface=${f%/rp_filter}; iface=${iface##*/}
            [[ $iface == all || $iface == default || $iface == lo ]] && continue
            echo 1 > "$f" 2>/dev/null || warn "Could not set rp_filter=1 on $iface."
        done
        info "Strict rp_filter also applied to existing interfaces."
    fi

    # Disable core dumps
    mkdir -p /etc/security/limits.d
    backup_file /etc/security/limits.d/99-hardening.conf
    printf '%s\n* hard core 0\n' "$MANAGED_TAG" > /etc/security/limits.d/99-hardening.conf
    if dpkg -s systemd-coredump &>/dev/null; then
        mkdir -p /etc/systemd/coredump.conf.d
        backup_file /etc/systemd/coredump.conf.d/99-hardening.conf
        printf '%s\n[Coredump]\nStorage=none\nProcessSizeMax=0\n' "$MANAGED_TAG" > /etc/systemd/coredump.conf.d/99-hardening.conf
    fi
    ok "Core dumps disabled."
    STATUS[6]="$s6, core dumps off"
fi

# ==============================================================================
#  STEP 7: PASSWORD POLICY
# ==============================================================================
header "STEP 7: Password policy (important when SSH uses passwords)"
echo "Min. 14 characters, 3 character classes, dictionary & username checks."
echo "Applies to NEW passwords; existing passwords are not checked."
if ask_yes "Execute step 7?" y; then
    if apt_install libpam-pwquality; then
        mkdir -p /etc/security/pwquality.conf.d
        PWQ_FILE=/etc/security/pwquality.conf.d/99-hardening.conf
        backup_file "$PWQ_FILE"
        cat > "$PWQ_FILE" <<EOF
$MANAGED_TAG
minlen = 14
minclass = 3
maxrepeat = 3
dictcheck = 1
usercheck = 1
enforce_for_root
EOF
        if grep -q pam_pwquality /etc/pam.d/common-password; then
            ok "Password policy active."
            s7="Completed (min 14 chars, 3 classes)"
        else
            warn "pam_pwquality is not in /etc/pam.d/common-password - run 'pam-auth-update'."
            s7="Policy written, PAM NOT active"
        fi

        # Accounts with empty passwords
        empty_pw=$(awk -F: '($2 == "") {print $1}' /etc/shadow | xargs)
        if [[ -n $empty_pw ]]; then
            warn "Accounts with EMPTY passwords: $empty_pw"
            if ask_yes "  -> Lock these accounts?" y; then
                for u in $empty_pw; do passwd -l "$u" >/dev/null && ok "Locked $u"; done
                s7+=", empty-password accounts locked"
            fi
        else
            ok "No accounts with empty passwords."
        fi

        info "Accounts that can log in with a password (review this list):"
        awk -F: '$2 !~ /^[!*]/ && $2 != "" {print "      - " $1}' /etc/shadow
        if [[ $(passwd -S root 2>/dev/null | awk '{print $2}') == "P" ]]; then
            info "root has a password (console only - SSH root login is blocked if step 4 was run)."
        fi
        STATUS[7]="$s7"
    else
        warn "Could not install libpam-pwquality."
        STATUS[7]="FAILED (package installation)"
    fi
fi

# ==============================================================================
#  STEP 8: CLEANUP
# ==============================================================================
header "STEP 8: Cleanup (apt autoremove)"
to_remove=$(apt-get -s autoremove 2>/dev/null | awk '/^Remv/ {print $2}' | xargs)
if [[ -z $to_remove ]]; then
    ok "No unused packages to remove."
    STATUS[8]="Nothing to remove"
else
    echo "The following packages would be removed:"
    for p in $to_remove; do echo "      - $p"; done
    if ask_yes "Remove these packages?" n; then
        if apt-get "${APT_OPTS[@]}" autoremove; then
            STATUS[8]="Completed ($(wc -w <<<"$to_remove") packages removed)"
        else
            warn "autoremove failed."
            STATUS[8]="FAILED"
        fi
    fi
fi

# ==============================================================================
#  SUMMARY
# ==============================================================================
LABELS=("" "System Updates  " "Auto Updates    " "Security Tools  " "SSH Config      "
        "UFW Firewall    " "Sysctl/Coredump " "Password Policy " "Cleanup         ")

if command -v aa-status &>/dev/null && aa-status --enabled 2>/dev/null; then
    APPARMOR="Enabled"
else
    APPARMOR="NOT enabled - investigate"
fi

echo ""
echo "======================================================="
echo "       EXECUTION SUMMARY - UBUNTU/DEBIAN HARDENING v${SCRIPT_VERSION}"
echo "======================================================="
echo " Target OS          : ${OS_ID^} $OS_VER"
echo "-------------------------------------------------------"
for i in 1 2 3 4 5 6 7 8; do
    echo " [$i] ${LABELS[$i]}: ${STATUS[$i]}"
done
echo "-------------------------------------------------------"
echo " AppArmor           : $APPARMOR"
docker_present && echo " Docker             : Present - published ports bypass UFW!"
if [[ -f /var/run/reboot-required ]]; then
    echo " Reboot             : REQUIRED (kernel/core updates installed)"
else
    echo " Reboot             : Not required"
fi
echo " Warnings           : $WARN_COUNT (search the log for '[!]')"
echo " Backups            : $BACKUP_DIR"
echo " Log file           : $LOG_FILE"
if [[ -f $UU_CONF ]]; then
    uu_reboot=$(apt_value Unattended-Upgrade::Automatic-Reboot)
    uu_time=$(apt_value Unattended-Upgrade::Automatic-Reboot-Time)
    uu_next=$(systemctl show apt-daily-upgrade.timer -p NextElapseUSecRealtime --value 2>/dev/null)
    echo "-------------------------------------------------------"
    echo " AUTOMATIC UPDATES"
    echo "-------------------------------------------------------"
    echo " Settings           : $UU_CONF"
    echo " Schedule           : $UU_PERIODIC"
    [[ -f $UU_TIMER_DROPIN ]] && echo " Install time       : $UU_TIMER_DROPIN"
    if [[ ${uu_reboot,,} == "true" ]]; then
        echo " Auto reboot        : Yes, at ${uu_time:-?} when required"
    else
        echo " Auto reboot        : No - reboot manually when 'Reboot: REQUIRED' shows"
    fi
    echo " Next install run   : ${uu_next:-unknown}"
    echo " Log                : /var/log/unattended-upgrades/unattended-upgrades.log"
    echo " Test               : sudo unattended-upgrade --dry-run --debug"
fi
if [[ -f $F2B_JAIL ]]; then
    F2B_IGNORE=$(awk -F= '/^ignoreip/ {gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2}' "$F2B_JAIL")
    echo "-------------------------------------------------------"
    echo " FAIL2BAN - if bans block legitimate users or services"
    echo "-------------------------------------------------------"
    echo " Jail config        : $F2B_JAIL"
    echo " Whitelist (now)    : ${F2B_IGNORE:-none}"
    echo " Add to whitelist   : edit 'ignoreip' in the file above, then run"
    echo "                      sudo fail2ban-client reload"
    echo " Show banned IPs    : sudo fail2ban-client status sshd"
    echo " Unban one IP       : sudo fail2ban-client set sshd unbanip <IP>"
    echo " Unban all          : sudo fail2ban-client unban --all"
    echo " Ban history        : /var/log/fail2ban.log"
fi
echo "======================================================="
if (( WARN_COUNT > 0 )); then
    echo " Finished with warnings - review the [!] lines above."
else
    echo " Hardening run finished without warnings."
fi
(( IN_SSH )) && echo " Remember: verify a NEW SSH login before closing this session."
echo "======================================================="
