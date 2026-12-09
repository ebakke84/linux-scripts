#!/usr/bin/env bash
# ==============================================================================
#  UBUNTU HARDENING SCRIPT v3.4
#  Description: Interactive, modular hardening for Ubuntu 20.04, 22.04, 24.04+ LTS
#
#  Notes:
#   - SSH password authentication is intentionally KEPT. Brute-force protection
#     is handled by Fail2Ban, UFW rate limiting, sshd limits and password policy.
#   - Every step is optional. Backups: /root/hardening-backup-<timestamp>/
#   - Full log: /var/log/ubuntu-hardening.log
#   - Keep your current SSH session open until you have verified a new login.
# ==============================================================================

SCRIPT_VERSION="3.5"
MANAGED_TAG="# Managed by Ubuntu Hardening Script v${SCRIPT_VERSION}"
F2B_JAIL="/etc/fail2ban/jail.d/hardening-sshd.conf"

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)."
    exit 1
fi

# No 'set -e': errors are handled per step so a single failure never leaves
# the system half-configured (e.g. firewall reset but not re-enabled).
set -o pipefail

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_FILE="/var/log/ubuntu-hardening.log"
BACKUP_DIR="/root/hardening-backup-${TIMESTAMP}"
mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR"

# The log lists accounts, trusted IPs and firewall rules: root-only
touch "$LOG_FILE" && chmod 600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1
# Wait for tee at exit, so the end of the log is complete before the prompt returns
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

# ask_yes "Question" [y|n]  -> accepts y/yes/j/ja (any case); default when blank
ask_yes() {
    local question="$1" default="${2:-n}" hint answer
    [[ $default == "y" ]] && hint="[Y/n]" || hint="[y/N]"
    read -r -p "$question $hint: " answer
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

ensure_sshd_rundir() {
    # Needed for 'sshd -t' / 'sshd -T' on socket-activated systems (22.10+)
    mkdir -p /run/sshd && chmod 0755 /run/sshd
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
    command -v docker &>/dev/null || systemctl list-unit-files docker.service 2>/dev/null | grep -q '^docker\.service'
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
UBUNTU_VER=$(. /etc/os-release 2>/dev/null && echo "${VERSION_ID:-unknown}")
UBUNTU_MAJOR="${UBUNTU_VER%%.*}"
[[ $UBUNTU_MAJOR =~ ^[0-9]+$ ]] || UBUNTU_MAJOR=0

IN_SSH=0
if [[ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]] || who -m 2>/dev/null | grep -q '('; then
    IN_SSH=1
fi
ADMIN_USER="${SUDO_USER:-root}"

declare -A STATUS
for i in 1 2 3 4 5 6 7; do STATUS[$i]="Skipped"; done

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

echo "======================================================="
echo "       UBUNTU HARDENING SCRIPT v${SCRIPT_VERSION}"
echo "       Detected OS : ${OS_ID^} $UBUNTU_VER"
echo "       Log file    : $LOG_FILE"
echo "       Backups     : $BACKUP_DIR"
echo "======================================================="

if [[ $OS_ID != "ubuntu" ]]; then
    warn "This system does not identify as Ubuntu."
    ask_yes "Continue anyway?" n || exit 1
elif (( UBUNTU_MAJOR > 0 && UBUNTU_MAJOR < 20 )); then
    warn "Ubuntu $UBUNTU_VER is not supported by this script."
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
        if ! systemctl list-unit-files systemd-timesyncd.service 2>/dev/null | grep -q timesyncd; then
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
#  STEP 2: SECURITY TOOLS
# ==============================================================================
header "STEP 2: Security tools (Fail2Ban, Unattended-Upgrades, UFW)"
echo "Installs the tools, enables automatic security updates and a strict Fail2Ban SSH jail."
if ask_yes "Execute step 2?" y; then
    if apt_install fail2ban unattended-upgrades ufw; then
        s2="Installed"

        # --- Unattended upgrades ---
        if apt-config dump 2>/dev/null | grep -q 'APT::Periodic::Unattended-Upgrade "1"'; then
            ok "Unattended-upgrades already enabled."
        else
            backup_file /etc/apt/apt.conf.d/20auto-upgrades
            cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
            ok "Unattended-upgrades enabled."
        fi
        systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
        s2+=", auto security updates on"

        # --- Fail2Ban SSH jail ---
        F2B_PORTS=$(get_ssh_ports | tr ' ' ',')
        echo "  Trusted admin IPs/networks are never banned (e.g. office/VPN: '203.0.113.0/24')."
        read -r -p "  -> Trusted IPs/networks, space separated (blank = none): " f2b_input
        f2b_ignore=""
        read -ra f2b_items <<<"${f2b_input//,/ }"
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
            apt_install python3-systemd >/dev/null 2>&1 || true
            f2b_backend=$'backend            = systemd\njournalmatch       = _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session'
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
                s2+=", Fail2Ban sshd jail active"
            else
                warn "Fail2Ban started but the sshd jail is not running - check 'fail2ban-client status'."
                s2+=", Fail2Ban jail NOT running"
            fi
        else
            warn "Fail2Ban configuration test failed - reverting jail file."
            fail2ban-client -t 2>&1 | tail -n 5
            restore_file "$F2B_JAIL" || rm -f "$F2B_JAIL"
            systemctl enable --now fail2ban >/dev/null 2>&1 || true
            s2+=", Fail2Ban jail FAILED (reverted)"
        fi
        STATUS[2]="$s2"
    else
        warn "Package installation failed."
        STATUS[2]="FAILED (package installation)"
    fi
fi

# ==============================================================================
#  STEP 3: SSH CONFIGURATION (password authentication kept)
# ==============================================================================
header "STEP 3: SSH configuration (password authentication is kept)"
echo "Disables root login, limits login attempts/time and drops dead sessions."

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
        ask_yes "Execute step 3 anyway?" n && do_ssh=1
    else
        ok "Admin users with password: $pw_users"
        ask_yes "Execute step 3?" y && do_ssh=1
    fi
fi

if (( do_ssh )); then
    # --- Optional AllowGroups ---
    echo ""
    echo "  Optional: allow SSH only for members of specific group(s), e.g. 'sudo' or 'sshusers'."
    echo "  (Create a custom group first: groupadd sshusers && usermod -aG sshusers <user>)"
    read -r -p "  -> Allowed group(s), space separated (blank = no restriction): " allow_groups
    if [[ -n $allow_groups ]]; then
        valid=1
        for g in $allow_groups; do
            getent group "$g" >/dev/null || { warn "Group '$g' does not exist."; valid=0; }
        done
        if (( valid )) && [[ $ADMIN_USER != "root" ]]; then
            in_group=0
            for g in $allow_groups; do
                id -nG "$ADMIN_USER" | tr ' ' '\n' | grep -qx "$g" && in_group=1
            done
            if (( ! in_group )); then
                warn "Your user '$ADMIN_USER' is not in any of these groups - that would lock you out."
                valid=0
            fi
        fi
        (( valid )) || { warn "AllowGroups skipped."; allow_groups=""; }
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
    prev_pwauth=$(sshd -T 2>/dev/null | awk '$1=="passwordauthentication" {print $2}')
    if [[ $prev_pwauth == "no" ]]; then
        info "SSH password authentication is currently OFF (key-only, e.g. cloud-init)."
        info "This step turns it ON by design - Fail2Ban, rate limiting and the password policy protect it."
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
                STATUS[3]="Applied with WARNINGS (some settings overridden)"
            else
                ok "All SSH settings verified with 'sshd -T'."
                STATUS[3]="Completed (root login off, limits set, password auth kept)"
            fi
            (( IN_SSH )) && warn "Test a NEW SSH login in another terminal before closing this one!"
        else
            STATUS[3]="Config written, but SSH reload FAILED"
        fi
    else
        warn "SSH configuration test failed - rolling back."
        if [[ $SSH_MODE == "dropin" ]]; then
            restore_file "$SSHD_DROPIN" || rm -f "$SSHD_DROPIN"
            for f in "${removed_dropins[@]}"; do restore_file "$f"; done
        else
            restore_file "$SSHD_MAIN"
        fi
        STATUS[3]="FAILED (syntax error, rolled back)"
    fi
fi

# ==============================================================================
#  STEP 4: FIREWALL (UFW)
# ==============================================================================
header "STEP 4: Firewall (UFW)"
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
        if ufw status | grep -q '^Status: active'; then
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
                read -r -p "  -> Allowed SSH source IPs/networks, space separated (blank = everyone, rate limited): " src_input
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
                read -r -p "     Type YES to continue without SSH, anything else opens SSH: " confirm
                [[ $confirm == "YES" ]] || open_ssh=1
            fi

            open_web=0
            ask_yes "  -> Open HTTP/HTTPS (80/443)?" n && open_web=1

            extra_ports=()
            read -r -p "  -> Additional ports (e.g. '8080 3000/tcp 60000:61000/udp', blank = none): " extra_input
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
                    STATUS[4]="Completed (open: $(IFS=', '; echo "${opened[*]}"))"
                else
                    STATUS[4]="Completed (no incoming ports open)"
                fi
            else
                warn "UFW could not be enabled - restore from $BACKUP_DIR/etc-ufw if needed."
                STATUS[4]="FAILED (UFW not enabled)"
            fi
        else
            STATUS[4]="Kept existing firewall rules"
        fi
    else
        STATUS[4]="FAILED (UFW not available)"
    fi
fi

# ==============================================================================
#  STEP 5: SYSCTL (Kernel/network hardening) + CORE DUMPS
# ==============================================================================
header "STEP 5: Kernel & network hardening (sysctl) + core dumps"
echo "Hardens the network stack, restricts kernel info for normal users and disables core dumps."
if ask_yes "Execute step 5?" y; then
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

# --- Reverse path filtering (1 = strict, 2 = loose/Ubuntu default) ---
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
    sysctl_rc=$?
    if (( sysctl_rc == 0 )) && [[ -z $sysctl_err ]]; then
        ok "Sysctl settings applied."
        s5="Completed (network/kernel hardened, rp_filter=$RP)"
    else
        warn "Some sysctl settings could not be applied:"
        [[ -n $sysctl_err ]] && echo "$sysctl_err"
        s5="Applied with WARNINGS"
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
    STATUS[5]="$s5, core dumps off"
fi

# ==============================================================================
#  STEP 6: PASSWORD POLICY
# ==============================================================================
header "STEP 6: Password policy (important when SSH uses passwords)"
echo "Min. 14 characters, 3 character classes, dictionary & username checks."
echo "Applies to NEW passwords; existing passwords are not checked."
if ask_yes "Execute step 6?" y; then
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
            s6="Completed (min 14 chars, 3 classes)"
        else
            warn "pam_pwquality is not in /etc/pam.d/common-password - run 'pam-auth-update'."
            s6="Policy written, PAM NOT active"
        fi

        # Accounts with empty passwords
        empty_pw=$(awk -F: '($2 == "") {print $1}' /etc/shadow | xargs)
        if [[ -n $empty_pw ]]; then
            warn "Accounts with EMPTY passwords: $empty_pw"
            if ask_yes "  -> Lock these accounts?" y; then
                for u in $empty_pw; do passwd -l "$u" >/dev/null && ok "Locked $u"; done
                s6+=", empty-password accounts locked"
            fi
        else
            ok "No accounts with empty passwords."
        fi

        info "Accounts that can log in with a password (review this list):"
        awk -F: '$2 !~ /^[!*]/ && $2 != "" {print "      - " $1}' /etc/shadow
        if [[ $(passwd -S root 2>/dev/null | awk '{print $2}') == "P" ]]; then
            info "root has a password (console only - SSH root login is blocked if step 3 was run)."
        fi
        STATUS[6]="$s6"
    else
        warn "Could not install libpam-pwquality."
        STATUS[6]="FAILED (package installation)"
    fi
fi

# ==============================================================================
#  STEP 7: CLEANUP
# ==============================================================================
header "STEP 7: Cleanup (apt autoremove)"
to_remove=$(apt-get -s autoremove 2>/dev/null | awk '/^Remv/ {print $2}' | xargs)
if [[ -z $to_remove ]]; then
    ok "No unused packages to remove."
    STATUS[7]="Nothing to remove"
else
    echo "The following packages would be removed:"
    for p in $to_remove; do echo "      - $p"; done
    if ask_yes "Remove these packages?" n; then
        if apt-get "${APT_OPTS[@]}" autoremove; then
            STATUS[7]="Completed ($(wc -w <<<"$to_remove") packages removed)"
        else
            warn "autoremove failed."
            STATUS[7]="FAILED"
        fi
    fi
fi

# ==============================================================================
#  SUMMARY
# ==============================================================================
LABELS=("" "System Updates  " "Security Tools  " "SSH Config      " "UFW Firewall    "
        "Sysctl/Coredump " "Password Policy " "Cleanup         ")

if command -v aa-status &>/dev/null && aa-status --enabled 2>/dev/null; then
    APPARMOR="Enabled"
else
    APPARMOR="NOT enabled - investigate"
fi

echo ""
echo "======================================================="
echo "       EXECUTION SUMMARY - UBUNTU HARDENING v${SCRIPT_VERSION}"
echo "======================================================="
echo " Target OS          : ${OS_ID^} $UBUNTU_VER"
echo "-------------------------------------------------------"
for i in 1 2 3 4 5 6 7; do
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
