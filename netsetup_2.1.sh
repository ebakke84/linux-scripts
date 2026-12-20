#!/usr/bin/env bash
# ==============================================================================
#  NETWORK SETUP SCRIPT v2.1
#  Description: Interactive hostname + netplan network setup for freshly
#               installed Ubuntu servers (20.04, 22.04, 24.04, 26.04 LTS)
#
#  Notes:
#   - Only the selected interface is changed. Other netplan files are kept,
#     unless they also configure that interface (you are asked first).
#   - The new network config is rolled back automatically unless you confirm
#     it within 120 seconds (from this terminal or from a new session).
#   - Backups: /root/netsetup-backup-<timestamp>/   Log: /var/log/netsetup.log
#   - Changing the IP of the interface you are connected through via SSH:
#     use the console, or run the script inside tmux/screen.
# ==============================================================================

SCRIPT_VERSION="2.1"
MANAGED_TAG="# Managed by Network Setup Script v${SCRIPT_VERSION}"
CONFIRM_TIMEOUT=120
CONFIRM_FILE="/run/netsetup-confirm"
CLOUD_NET_CFG="/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg"
CLOUD_HOST_CFG="/etc/cloud/cloud.cfg.d/99-netsetup-hostname.cfg"

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)."
    exit 1
fi

# No 'set -e': errors are handled explicitly so a failure always ends in a rollback.
set -o pipefail
shopt -s nullglob

for cmd in netplan ip python3; do
    command -v "$cmd" &>/dev/null || { echo "Required command '$cmd' not found."; exit 1; }
done

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_FILE="/var/log/netsetup.log"
BACKUP_DIR="/root/netsetup-backup-${TIMESTAMP}"
mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR"

# tee ignores HUP/PIPE so logging continues even if the SSH session drops
exec > >(trap '' HUP PIPE; exec tee --output-error=warn -a "$LOG_FILE") 2>&1
# At exit: remove the temp config (also on Ctrl+C) and wait for tee to finish the log
TEE_PID=$!
TMP_CFG=""
trap '[[ -n $TMP_CFG ]] && rm -f "$TMP_CFG"; exec >&- 2>&-; wait "$TEE_PID" 2>/dev/null' EXIT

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

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ask_yes "Question" [y|n]  -> accepts y/yes/j/ja (any case); default when blank
ask_yes() {
    local question="$1" default="${2:-n}" hint answer
    [[ $default == "y" ]] && hint="[Y/n]" || hint="[y/N]"
    read -r -p "$question $hint: " answer
    answer="${answer:-$default}"
    [[ "${answer,,}" =~ ^(y|yes|j|ja)$ ]]
}

# ask_value VARNAME "Prompt" "default" validator
# Repeats until the validator accepts the (trimmed) input.
ask_value() {
    local __name="$1" __prompt="$2" __default="$3" __check="$4" __input
    while true; do
        if [[ -n $__default ]]; then
            read -r -p "$__prompt [$__default]: " __input
            __input="${__input:-$__default}"
        else
            read -r -p "$__prompt: " __input
        fi
        __input=$(trim "$__input")
        if [[ -z $__check ]] || "$__check" "$__input"; then
            printf -v "$__name" '%s' "$__input"
            return 0
        fi
        echo "    Invalid value - try again."
    done
}

backup_file() {
    local src="$1"
    [[ -e "$src" ]] || return 0
    mkdir -p "$BACKUP_DIR$(dirname "$src")"
    cp -a "$src" "$BACKUP_DIR$src"
}

# "1.1.1.1, 9.9.9.9" / "a b" -> array items. read -a never expands globs
# (an unquoted 'for x in $list' with nullglob would turn '*.lan' into nothing).
split_list() {  # split_list "input" ARRAYNAME
    local -n __out=$2
    read -ra __out <<<"${1//,/ }"
}

# "1.1.1.1, 9.9.9.9" / "a b" -> "1.1.1.1", "9.9.9.9"   (quoted YAML flow list items)
yaml_list() {
    local item items out=()
    split_list "$1" items
    for item in "${items[@]}"; do out+=("\"$item\""); done
    local IFS=","
    echo "${out[*]}" | sed 's/,/, /g'
}

# ------------------------------------------------------------------------------
#  VALIDATORS (python3 ipaddress is always available on Ubuntu)
# ------------------------------------------------------------------------------
valid_ipv4() {
    [[ -n $1 ]] && python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$1" 2>/dev/null
}

valid_ip_any() {
    [[ -n $1 ]] && python3 -c 'import ipaddress,sys; ipaddress.ip_address(sys.argv[1])' "$1" 2>/dev/null
}

valid_prefix() {
    [[ $1 =~ ^[0-9]{1,2}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 32 ))
}

# Host address must not be the network or broadcast address (unless /31 or /32)
valid_host() {  # $1 = ip, $2 = prefix
    python3 - "$1/$2" 2>/dev/null <<'PY'
import ipaddress, sys
i = ipaddress.IPv4Interface(sys.argv[1])
n = i.network
if n.prefixlen < 31 and i.ip in (n.network_address, n.broadcast_address):
    sys.exit(1)
PY
}

# Accepts "192.168.1.50" or "192.168.1.50/24"
valid_ip_input() {
    local ip="${1%/*}" prefix
    valid_ipv4 "$ip" || return 1
    if [[ $1 == */* ]]; then
        prefix="${1#*/}"
        valid_prefix "$prefix" && valid_host "$ip" "$prefix"
    fi
}

valid_prefix_for_ip() {
    valid_prefix "$1" && valid_host "$IP_ADDR" "$1"
}

# Gateway: valid IPv4, inside the subnet and not the host's own address
valid_gateway() {
    valid_ipv4 "$1" || return 1
    [[ $1 != "$IP_ADDR" ]] || return 1
    python3 - "$IP_ADDR/$CIDR" "$1" 2>/dev/null <<'PY'
import ipaddress, sys
sys.exit(ipaddress.IPv4Address(sys.argv[2]) not in ipaddress.IPv4Interface(sys.argv[1]).network)
PY
}

# A valid IPv4 that is not the host's own address (subnet checked separately)
valid_gateway_ip() {
    valid_ipv4 "$1" && [[ $1 != "$IP_ADDR" ]]
}

valid_dns_list() {
    local d items
    split_list "$1" items
    (( ${#items[@]} > 0 )) || return 1
    for d in "${items[@]}"; do valid_ip_any "$d" || return 1; done
}

valid_domain_list() {
    local d items
    split_list "$1" items
    (( ${#items[@]} > 0 )) || return 1
    for d in "${items[@]}"; do
        [[ $d =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
    done
}

valid_hostname() {
    [[ $1 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

# ------------------------------------------------------------------------------
#  NETPLAN BACKUP / RESTORE
# ------------------------------------------------------------------------------
NETPLAN_SNAPSHOT="$BACKUP_DIR/etc-netplan"
CLOUD_NET_CFG_CREATED=0

snapshot_netplan() {
    local f
    mkdir -p "$NETPLAN_SNAPSHOT"
    for f in /etc/netplan/*.yaml; do cp -a "$f" "$NETPLAN_SNAPSHOT/"; done
}

# restore_netplan apply|generate
restore_netplan() {
    local f
    info "Restoring previous netplan configuration from $NETPLAN_SNAPSHOT"
    rm -f /etc/netplan/*.yaml
    for f in "$NETPLAN_SNAPSHOT"/*.yaml; do cp -a "$f" /etc/netplan/; done
    (( CLOUD_NET_CFG_CREATED )) && rm -f "$CLOUD_NET_CFG"
    if [[ $1 == "apply" ]]; then
        netplan apply && ok "Previous configuration restored." \
            || warn "Restore apply failed - check 'netplan get' and the console."
    else
        netplan generate >/dev/null 2>&1
        ok "Previous configuration files restored (nothing was applied)."
    fi
}

# Returns 0 if the user confirms (terminal or confirm file), 1 otherwise
confirm_change() {
    local answer rc tty_ok=1 i
    rm -f "$CONFIRM_FILE"
    echo ""
    echo "  Keep the new network configuration?"
    echo "  Type 'y' + Enter to keep it, or 'n' to roll back now."
    echo "  From a NEW session you can confirm with: sudo touch $CONFIRM_FILE"
    echo "  Without confirmation it is rolled back in ${CONFIRM_TIMEOUT} seconds."
    for (( i = CONFIRM_TIMEOUT; i > 0; i-- )); do
        if [[ -e $CONFIRM_FILE ]]; then
            rm -f "$CONFIRM_FILE"
            info "Confirmed via $CONFIRM_FILE."
            return 0
        fi
        (( i % 30 == 0 && i != CONFIRM_TIMEOUT )) && echo "  ... ${i}s left"
        if (( tty_ok )); then
            if read -r -t 1 answer; then
                answer=$(trim "$answer")
                [[ ${answer,,} =~ ^(y|yes|j|ja)$ ]] && return 0
                [[ ${answer,,} =~ ^(n|no|nei)$ ]] && return 1
                echo "  Type y or n."
            else
                rc=$?
                # rc > 128 = timeout (keep waiting); anything else = terminal gone
                (( rc > 128 )) || tty_ok=0
            fi
        else
            sleep 1
        fi
    done
    warn "No confirmation within ${CONFIRM_TIMEOUT} seconds."
    return 1
}

post_checks() {
    local i addr gw
    for (( i = 0; i < 15; i++ )); do
        addr=$(ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4}' | xargs)
        [[ -n $addr ]] && break
        sleep 1
    done
    info "Interface status:"
    ip -br addr show dev "$IFACE"
    if [[ -z $addr ]]; then
        warn "No IPv4 address on $IFACE."
        return
    fi
    gw=$(ip -4 route show default dev "$IFACE" 2>/dev/null | awk '{print $3; exit}')
    if [[ -n $gw ]]; then
        if ping -c 2 -W 2 "$gw" &>/dev/null; then
            ok "Gateway $gw answers ping."
        else
            warn "Gateway $gw does not answer ping (ICMP may be blocked)."
        fi
    else
        if [[ $MODE == "Static" && -z $GATEWAY ]]; then
            info "No default route via $IFACE (none configured)."
        else
            warn "No default route via $IFACE."
        fi
    fi
    if timeout 5 getent hosts archive.ubuntu.com &>/dev/null; then
        ok "DNS lookup works."
    else
        warn "DNS lookup failed."
    fi
}

# ------------------------------------------------------------------------------
#  SUMMARY
# ------------------------------------------------------------------------------
STATUS_HOST="Skipped"
STATUS_NET="Skipped"
IFACE=""
CONFIG_FILE=""
DISABLED_FILES=()

print_summary() {
    echo ""
    echo "======================================================="
    echo "       SUMMARY - NETWORK SETUP v${SCRIPT_VERSION}"
    echo "======================================================="
    echo " Hostname        : $STATUS_HOST"
    echo " Interface       : ${IFACE:-none}"
    echo " Network         : $STATUS_NET"
    if [[ $STATUS_NET == Completed* ]]; then
        echo " Config file     : $CONFIG_FILE"
        if (( ${#DISABLED_FILES[@]} )); then
            echo " Disabled files  : ${DISABLED_FILES[*]}"
            echo "                   (moved to $BACKUP_DIR/disabled/)"
        fi
        (( CLOUD_NET_CFG_CREATED )) && echo " cloud-init      : network config disabled ($CLOUD_NET_CFG)"
    fi
    echo " Warnings        : $WARN_COUNT (search the log for '[!]')"
    echo " Backups         : $BACKUP_DIR"
    echo " Log file        : $LOG_FILE"
    if [[ $STATUS_NET == Completed* ]]; then
        echo "-------------------------------------------------------"
        echo " UNDO NETWORK CHANGES"
        echo "-------------------------------------------------------"
        echo " sudo rm /etc/netplan/*.yaml"
        echo " sudo cp -a $NETPLAN_SNAPSHOT/*.yaml /etc/netplan/"
        (( CLOUD_NET_CFG_CREATED )) && echo " sudo rm $CLOUD_NET_CFG"
        echo " sudo netplan try"
    fi
    echo "======================================================="
}

# ------------------------------------------------------------------------------
#  ENVIRONMENT DETECTION
# ------------------------------------------------------------------------------
OS_ID=$(. /etc/os-release 2>/dev/null && echo "${ID:-unknown}")
UBUNTU_VER=$(. /etc/os-release 2>/dev/null && echo "${VERSION_ID:-unknown}")

IN_SSH=0
if [[ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]] || who -m 2>/dev/null | grep -q '('; then
    IN_SSH=1
fi

# Which interface carries the SSH session? (route back to the client)
SSH_IFACE=""
if (( IN_SSH )); then
    client_ip="${SSH_CONNECTION:-}"
    client_ip="${client_ip%% *}"
    [[ -z $client_ip ]] && client_ip=$(who -m 2>/dev/null | sed -n 's/.*(\([^)]*\)).*/\1/p')
    if valid_ip_any "$client_ip"; then
        SSH_IFACE=$(ip route get "$client_ip" 2>/dev/null \
            | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    fi
fi

RENDERER="networkd"

echo "======================================================="
echo "       NETWORK SETUP SCRIPT v${SCRIPT_VERSION}"
echo "       Detected OS : ${OS_ID^} $UBUNTU_VER"
echo "       Log file    : $LOG_FILE"
echo "       Backups     : $BACKUP_DIR"
echo "======================================================="

if [[ $OS_ID != "ubuntu" ]]; then
    warn "This system does not identify as Ubuntu."
    ask_yes "Continue anyway?" n || exit 1
fi

if systemctl is-active --quiet NetworkManager 2>/dev/null; then
    warn "NetworkManager is active (desktop install?). This script is meant for servers;"
    warn "on desktops, nmcli or the settings GUI is usually the better choice."
    ask_yes "Continue and let NetworkManager manage the interface?" n || exit 0
    RENDERER="NetworkManager"
fi

if (( IN_SSH )); then
    warn "You are connected via SSH${SSH_IFACE:+ (through $SSH_IFACE)}. Keep this session open."
fi

# ==============================================================================
#  STEP 1: HOSTNAME
# ==============================================================================
header "STEP 1: Hostname"
CURRENT_HOSTNAME=$(hostname)
echo "Current hostname: $CURRENT_HOSTNAME"
STATUS_HOST="Unchanged ($CURRENT_HOSTNAME)"

if ask_yes "Change the hostname?" n; then
    ask_value NEW_HOSTNAME "  -> New hostname (lowercase a-z, 0-9 and '-')" "" valid_hostname
    if [[ $NEW_HOSTNAME == "$CURRENT_HOSTNAME" ]]; then
        info "Hostname is already '$NEW_HOSTNAME'."
    else
        backup_file /etc/hostname
        backup_file /etc/hosts
        if hostnamectl set-hostname "$NEW_HOSTNAME"; then
            # Keep /etc/hosts in sync, otherwise sudo warns "unable to resolve host"
            if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
                sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1\t${NEW_HOSTNAME}/" /etc/hosts
            else
                printf '127.0.1.1\t%s\n' "$NEW_HOSTNAME" >> /etc/hosts
            fi
            # Stop cloud-init from resetting the hostname on reboot
            if [[ -d /etc/cloud/cloud.cfg.d ]]; then
                printf '%s\npreserve_hostname: true\n' "$MANAGED_TAG" > "$CLOUD_HOST_CFG"
                info "cloud-init set to keep the hostname ($CLOUD_HOST_CFG)."
            fi
            ok "Hostname changed to '$NEW_HOSTNAME' (/etc/hosts updated)."
            STATUS_HOST="Changed ($CURRENT_HOSTNAME -> $NEW_HOSTNAME)"
        else
            warn "Could not change the hostname."
            STATUS_HOST="FAILED"
        fi
    fi
fi

# ==============================================================================
#  STEP 2: SELECT INTERFACE
# ==============================================================================
header "STEP 2: Network interface"

# Physical, wired interfaces only (has a device, not wireless)
mapfile -t INTERFACES < <(
    for d in /sys/class/net/*; do
        [[ -e $d/device && ! -e $d/wireless ]] && echo "${d##*/}"
    done
)
# Fallback for unusual virtual platforms: everything except well-known virtual devices
if (( ${#INTERFACES[@]} == 0 )); then
    mapfile -t INTERFACES < <(
        for d in /sys/class/net/*; do echo "${d##*/}"; done \
            | grep -Ev '^(lo|docker[0-9]*|veth.*|br-.*|virbr.*|vnet.*|tun.*|tap.*|wg.*|tailscale.*|zt.*)$'
    )
fi
if (( ${#INTERFACES[@]} == 0 )); then
    warn "No suitable network interfaces found."
    print_summary
    exit 1
fi

printf '  %-14s %-8s %-19s %s\n' "INTERFACE" "STATE" "MAC" "IPv4"
for i in "${INTERFACES[@]}"; do
    state=$(cat "/sys/class/net/$i/operstate" 2>/dev/null)
    mac=$(cat "/sys/class/net/$i/address" 2>/dev/null)
    addrs=$(ip -4 -o addr show dev "$i" 2>/dev/null | awk '{print $4}' | xargs)
    note=""
    [[ $i == "$SSH_IFACE" ]] && note="   <- your SSH session"
    printf '  %-14s %-8s %-19s %s%s\n' "$i" "$state" "$mac" "${addrs:--}" "$note"
done
echo "  (Wireless interfaces are not handled by this script.)"
echo ""

PS3="Select interface: "
select choice in "${INTERFACES[@]}" "Cancel"; do
    if [[ $choice == "Cancel" ]]; then
        info "Exiting without network changes."
        print_summary
        exit 0
    fi
    [[ -n $choice ]] && { IFACE="$choice"; break; }
    echo "Invalid selection."
done
info "Selected interface: $IFACE"

if [[ -n $SSH_IFACE && $IFACE == "$SSH_IFACE" ]]; then
    warn "Your SSH session runs through $IFACE. If the IP changes, this session will drop."
    warn "Confirm the new config from a NEW session with: sudo touch $CONFIRM_FILE"
    warn "Otherwise it is rolled back after ${CONFIRM_TIMEOUT} seconds."
    warn "Safest: run this from the console, or inside tmux/screen."
    if ! ask_yes "Continue?" n; then
        print_summary
        exit 0
    fi
fi

# Current values, offered as defaults
CUR_CIDR=$(ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4; exit}')
CUR_PREFIX=""
[[ -n $CUR_CIDR ]] && CUR_PREFIX="${CUR_CIDR#*/}"
CUR_GW=$(ip -4 route show default dev "$IFACE" 2>/dev/null | awk '{print $3; exit}')
CUR_DNS=""
if command -v resolvectl &>/dev/null; then
    CUR_DNS=$(resolvectl dns "$IFACE" 2>/dev/null | awk -F': ' '{print $2}' | xargs)
fi

# ==============================================================================
#  STEP 3: CONFIGURATION
# ==============================================================================
header "STEP 3: Configuration for $IFACE"

MODE=""
PS3="Configuration type: "
select choice in "DHCP" "Static" "Cancel"; do
    case $choice in
        DHCP|Static) MODE="$choice"; break ;;
        Cancel)
            info "Exiting without network changes."
            print_summary
            exit 0
            ;;
        *) echo "Invalid selection." ;;
    esac
done

IP_ADDR="" CIDR="" GATEWAY="" GW_ONLINK=0 DNS_INPUT="" SEARCH_INPUT=""
DHCP_OWN_DNS=0

if [[ $MODE == "Static" ]]; then
    ask_value IP_INPUT "  -> IP address (e.g. 192.168.1.50 or 192.168.1.50/24)" "$CUR_CIDR" valid_ip_input
    IP_ADDR="${IP_INPUT%/*}"
    if [[ $IP_INPUT == */* ]]; then
        CIDR="$((10#${IP_INPUT#*/}))"
    else
        ask_value CIDR "  -> Prefix length (CIDR, e.g. 24)" "${CUR_PREFIX:-24}" valid_prefix_for_ip
        CIDR="$((10#$CIDR))"
    fi

    # Current gateway is only offered when it fits the new subnet
    GW_DEFAULT=""
    valid_gateway "$CUR_GW" && GW_DEFAULT="$CUR_GW"
    GATEWAY="" GW_ONLINK=0
    echo "     A secondary NIC (backup/storage/private LAN) should normally NOT get a default route."
    if ask_yes "  -> Configure a default gateway on $IFACE?" y; then
        while true; do
            ask_value GATEWAY "  -> Default gateway" "$GW_DEFAULT" valid_gateway_ip
            valid_gateway "$GATEWAY" && break
            if ask_yes "  -> $GATEWAY is outside $IP_ADDR/$CIDR. Add it as an on-link route (common with /32 cloud addresses)?" n; then
                GW_ONLINK=1
                break
            fi
            GW_DEFAULT=""
        done
    else
        info "No default route will be configured on $IFACE."
    fi

    if ask_yes "  -> Configure DNS servers? (strongly recommended for static IP)" y; then
        DNS_DEFAULT=""
        valid_dns_list "$CUR_DNS" && DNS_DEFAULT="$CUR_DNS"
        ask_value DNS_INPUT "  -> DNS servers, space or comma separated (e.g. 1.1.1.1 9.9.9.9)" "$DNS_DEFAULT" valid_dns_list
    else
        warn "No DNS servers configured - name resolution will probably not work."
    fi
else
    if ! ask_yes "  -> Use DNS servers from DHCP?" y; then
        DHCP_OWN_DNS=1
        ask_value DNS_INPUT "  -> DNS servers, space or comma separated (e.g. 1.1.1.1 9.9.9.9)" "" valid_dns_list
    fi
fi

if [[ -n $DNS_INPUT ]] && ask_yes "  -> Add DNS search domain(s)?" n; then
    ask_value SEARCH_INPUT "  -> Search domain(s), space separated (e.g. internal.lan)" "" valid_domain_list
fi

IPV6_RA_OFF=0
ask_yes "  -> Disable IPv6 autoconfiguration (router advertisements) on $IFACE?" n && IPV6_RA_OFF=1

# --- Build the new config in a temp file ---
CONFIG_FILE="/etc/netplan/90-netsetup-${IFACE}.yaml"
TMP_CFG=$(mktemp)
chmod 600 "$TMP_CFG"
{
    echo "$MANAGED_TAG"
    echo "network:"
    echo "  version: 2"
    echo "  ethernets:"
    echo "    ${IFACE}:"
    echo "      renderer: ${RENDERER}"
    if [[ $MODE == "DHCP" ]]; then
        echo "      dhcp4: true"
        if (( DHCP_OWN_DNS )); then
            echo "      dhcp4-overrides:"
            echo "        use-dns: false"
        fi
    else
        echo "      dhcp4: false"
        echo "      addresses:"
        echo "        - ${IP_ADDR}/${CIDR}"
        if [[ -n $GATEWAY ]]; then
            echo "      routes:"
            echo "        - to: 0.0.0.0/0"
            echo "          via: ${GATEWAY}"
            (( GW_ONLINK )) && echo "          on-link: true"
        fi
    fi
    (( IPV6_RA_OFF )) && echo "      accept-ra: false"
    if [[ -n $DNS_INPUT ]]; then
        echo "      nameservers:"
        echo "        addresses: [$(yaml_list "$DNS_INPUT")]"
        [[ -n $SEARCH_INPUT ]] && echo "        search: [$(yaml_list "$SEARCH_INPUT")]"
    fi
} > "$TMP_CFG"

echo ""
info "New configuration ($CONFIG_FILE):"
sed 's/^/      /' "$TMP_CFG"

# --- Other netplan files that also configure this interface ---
# (netplan MERGES files: two files for the same interface give e.g. combined addresses)
iface_re=$(sed 's/[][\.*^$+?(){}|/]/\\&/g' <<<"$IFACE")
IFACE_MAC=$(cat "/sys/class/net/$IFACE/address" 2>/dev/null)
TO_DISABLE=()
for f in /etc/netplan/*.yaml; do
    [[ $f == "$CONFIG_FILE" ]] && continue
    # By name, by set-name, or by 'match: macaddress' (cloud-init often matches on MAC only)
    if grep -qE "^[[:space:]]+[\"']?${iface_re}[\"']?:([[:space:]]|$)|name:[[:space:]]*[\"']?${iface_re}[\"']?[[:space:]]*$" "$f" \
       || { [[ -n $IFACE_MAC ]] && grep -qiE "^[^#]*macaddress:[[:space:]]*[\"']?${IFACE_MAC}[\"']?" "$f"; }; then
        echo ""
        warn "$f also configures $IFACE:"
        sed 's/^/      /' "$f"
        if ask_yes "  -> Disable this file (moved to the backup folder)?" y; then
            TO_DISABLE+=("$f")
        else
            warn "Keeping $f - netplan will merge it with the new config."
        fi
    fi
done

KEPT=()
for f in /etc/netplan/*.yaml; do
    [[ $f == "$CONFIG_FILE" ]] && continue
    [[ " ${TO_DISABLE[*]} " == *" $f "* ]] || KEPT+=("$f")
done
(( ${#KEPT[@]} )) && info "Other netplan files are kept: ${KEPT[*]}"

echo ""
if ! ask_yes "Apply this configuration?" y; then
    rm -f "$TMP_CFG"
    info "Exiting without network changes."
    STATUS_NET="Cancelled before apply"
    print_summary
    exit 0
fi

# ==============================================================================
#  STEP 4: APPLY (with automatic rollback)
# ==============================================================================
header "STEP 4: Apply"

snapshot_netplan
info "Netplan files backed up to $NETPLAN_SNAPSHOT"

install -m 600 "$TMP_CFG" "$CONFIG_FILE"
rm -f "$TMP_CFG"

if (( ${#TO_DISABLE[@]} )); then
    mkdir -p "$BACKUP_DIR/disabled"
    for f in "${TO_DISABLE[@]}"; do
        mv "$f" "$BACKUP_DIR/disabled/" && DISABLED_FILES+=("$f")
    done
fi

# cloud-init regenerates 50-cloud-init.yaml on reboot unless its network config is disabled
if [[ " ${DISABLED_FILES[*]} " == *cloud-init* && -d /etc/cloud/cloud.cfg.d ]]; then
    # Only uncommented lines count (examples such as '# network: {config: disabled}' are common)
    if [[ -z $(grep -rhsE '^[^#]*config:[[:space:]]*disabled' /etc/cloud/cloud.cfg.d/ /etc/cloud/cloud.cfg) ]]; then
        printf '%s\nnetwork: {config: disabled}\n' "$MANAGED_TAG" > "$CLOUD_NET_CFG"
        CLOUD_NET_CFG_CREATED=1
        info "cloud-init network config disabled ($CLOUD_NET_CFG)."
    fi
fi

# From here on, a dropped SSH session must not kill the script before rollback
trap '' HUP PIPE

info "Validating with 'netplan generate'..."
if ! netplan generate; then
    warn "netplan rejected the configuration."
    restore_netplan generate
    STATUS_NET="FAILED (invalid config, rolled back)"
    print_summary
    exit 1
fi

info "Applying with 'netplan apply'..."
if ! netplan apply; then
    warn "netplan apply failed."
    restore_netplan apply
    STATUS_NET="FAILED (apply error, rolled back)"
    print_summary
    exit 1
fi

post_checks

if confirm_change; then
    ok "New network configuration kept."
    if [[ $MODE == "Static" ]]; then
        gw_txt="${GATEWAY:-none}"
        (( GW_ONLINK )) && gw_txt+=" on-link"
        STATUS_NET="Completed (static ${IP_ADDR}/${CIDR}, gw ${gw_txt}${DNS_INPUT:+, dns $DNS_INPUT})"
    else
        STATUS_NET="Completed (DHCP${DNS_INPUT:+, own dns $DNS_INPUT})"
    fi
else
    warn "Rolling back to the previous configuration."
    restore_netplan apply
    STATUS_NET="Rolled back (not confirmed)"
    DISABLED_FILES=()
fi

trap - HUP PIPE
print_summary
