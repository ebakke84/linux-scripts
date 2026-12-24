#!/usr/bin/env bash
# ==============================================================================
#  NETWORK SETUP SCRIPT v2.2
#  Description: Interactive hostname + netplan network setup for freshly
#               installed Ubuntu servers (20.04, 22.04, 24.04, 26.04 LTS)
#
#  Notes:
#   - Only the selected interface is changed. If another netplan file also
#     configures it, only that definition is removed (you are asked first);
#     the rest of the file, e.g. other interfaces, is kept.
#   - The new network config is rolled back automatically unless you confirm
#     it within 120 seconds (from this terminal or from a new session).
#     Ctrl+C and SIGTERM also roll back.
#   - Backups: /root/netsetup-backup-<timestamp>/   Log: /var/log/netsetup.log
#   - Changing the IP of the interface you are connected through via SSH:
#     use the console, or run the script inside tmux/screen.
# ==============================================================================

SCRIPT_VERSION="2.2"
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
# python3-yaml is a dependency of netplan.io, so this is normally always there
python3 -c 'import yaml' 2>/dev/null || { echo "Python module 'yaml' not found (apt install python3-yaml)."; exit 1; }

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_FILE="/var/log/netsetup.log"
BACKUP_DIR="/root/netsetup-backup-${TIMESTAMP}"
if ! { mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR"; }; then
    echo "Could not create the backup folder $BACKUP_DIR."
    exit 1
fi

# The log can contain complete netplan files (and any secrets in them): root only
touch "$LOG_FILE" && chmod 600 "$LOG_FILE"

# tee ignores these signals so logging continues through Ctrl+C and dropped SSH sessions
exec > >(trap '' HUP PIPE INT TERM; exec tee --output-error=warn -a "$LOG_FILE") 2>&1
TEE_PID=$!
TMP_CFG=""
ROLLBACK=""   # "" = nothing to undo, "generate" = files changed, "apply" = config activated

# At exit: undo an unconfirmed change (also on Ctrl+C / SIGTERM), remove the temp
# config and wait for tee to finish the log
on_exit() {
    local rc=$?
    trap '' INT TERM HUP PIPE
    if [[ -n $ROLLBACK ]]; then
        echo ""
        warn "Interrupted before the configuration was confirmed - rolling back."
        restore_netplan "$ROLLBACK"
        STATUS_NET="Rolled back (interrupted)"
        print_summary
    fi
    [[ -n $TMP_CFG ]] && rm -f "$TMP_CFG"
    exec >&- 2>&-
    wait "$TEE_PID" 2>/dev/null
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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

# Ctrl+D or closed input is never an answer: stop instead of using a default or looping
input_closed() {
    echo ""
    warn "Input closed - stopping."
    exit 1
}

# ask_yes "Question" [y|n]  -> accepts y/yes/j/ja (any case); default when blank
ask_yes() {
    local question="$1" default="${2:-n}" hint answer
    [[ $default == "y" ]] && hint="[Y/n]" || hint="[y/N]"
    read -r -p "$question $hint: " answer || input_closed
    answer="${answer:-$default}"
    [[ "${answer,,}" =~ ^(y|yes|j|ja)$ ]]
}

# ask_value VARNAME "Prompt" "default" validator
# Repeats until the validator accepts the (trimmed) input.
ask_value() {
    local __name="$1" __prompt="$2" __default="$3" __check="$4" __input
    while true; do
        if [[ -n $__default ]]; then
            read -r -p "$__prompt [$__default]: " __input || input_closed
            __input="${__input:-$__default}"
        else
            read -r -p "$__prompt: " __input || input_closed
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

# Host address must not be loopback, multicast, reserved or 0.x.x.x, and not the
# network or broadcast address (unless /31 or /32)
valid_host() {  # $1 = ip, $2 = prefix
    python3 - "$1/$2" 2>/dev/null <<'PY'
import ipaddress, sys
i = ipaddress.IPv4Interface(sys.argv[1])
n = i.network
if i.ip.is_loopback or i.ip.is_multicast or i.ip.is_reserved or int(i.ip) >> 24 == 0:
    sys.exit(1)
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
    else
        valid_host "$ip" 32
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
    valid_ipv4 "$1" && valid_host "$1" 32 && [[ $1 != "$IP_ADDR" ]]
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

# Duplicate address detection: ARP probe, prints the MAC that answers for the address.
# Exit codes: 0 = in use, 1 = no answer, 2 = could not check
ip_in_use() {  # $1 = interface, $2 = ip
    python3 - "$1" "$2" 2>/dev/null <<'PY'
import socket, struct, sys, time
try:
    iface, target = sys.argv[1], socket.inet_aton(sys.argv[2])
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
    s.bind((iface, 0x0806))
    mac = s.getsockname()[4]
    probe = (b"\xff" * 6 + mac + b"\x08\x06" + struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1)
             + mac + b"\0" * 4 + b"\0" * 6 + target)
    for _ in range(3):
        s.send(probe)
        end = time.monotonic() + 1
        while (left := end - time.monotonic()) > 0:
            s.settimeout(left)
            try:
                arp = s.recv(2048)[14:]
            except socket.timeout:
                break
            if len(arp) >= 28 and arp[14:18] == target and arp[8:14] != mac:
                print(":".join("%02x" % b for b in arp[8:14]))
                sys.exit(0)
except Exception:
    sys.exit(2)
sys.exit(1)
PY
}

# ------------------------------------------------------------------------------
#  NETPLAN FILE ANALYSIS
# ------------------------------------------------------------------------------
# Prints one line per definition that applies to the interface:
#   file|id|set-name|match-macaddress|used-by|other-interfaces
# Matches like netplan does: by id, set-name, or 'match:' (macaddress, name and driver,
# with wildcards such as "en*"). Exit code 1 if a file cannot be parsed.
netplan_definitions() {  # $1 = interface, rest = files
    python3 - "$@" <<'PY'
import glob, os, sys, yaml
from fnmatch import fnmatchcase

def info(iface):
    base = "/sys/class/net/" + iface
    try:
        mac = open(base + "/address").read().strip().lower()
    except OSError:
        mac = ""
    drv = os.path.basename(os.path.realpath(base + "/device/driver"))
    return iface, mac, drv

def as_dict(x):
    return x if isinstance(x, dict) else {}

def match_hits(m, nic):
    iface, mac, drv = nic
    if "macaddress" in m and m["macaddress"].lower() != mac:
        return False
    if "name" in m and not fnmatchcase(iface, m["name"]):
        return False
    if "driver" in m:
        d = m["driver"] if isinstance(m["driver"], list) else [m["driver"]]
        if not any(fnmatchcase(drv, x) for x in d):
            return False
    return True

me = info(sys.argv[1])
others = [info(os.path.basename(os.path.dirname(p))) for p in glob.glob("/sys/class/net/*/device")]
others = [o for o in others if o[0] != me[0]]
nets = {}
for f in sys.argv[2:]:
    try:
        with open(f) as fh:
            nets[f] = as_dict(as_dict(yaml.load(fh, Loader=yaml.BaseLoader)).get("network"))
    except Exception as e:
        print("[!] Cannot parse %s: %s" % (f, " ".join(str(e).split())), file=sys.stderr)
        sys.exit(1)

def users(dev):
    out = []
    for net in nets.values():
        for kind, key in (("bonds", "interfaces"), ("bridges", "interfaces"), ("vlans", "link")):
            for name, d in as_dict(net.get(kind)).items():
                v = as_dict(d).get(key) or []
                if dev in (v if isinstance(v, list) else [v]):
                    out.append("%s:%s" % (kind[:-1], name))
    return out

for f, net in nets.items():
    for dev, d in as_dict(net.get("ethernets")).items():
        d = as_dict(d)
        has_match = "match" in d
        m = as_dict(d.get("match"))
        setname = d.get("set-name", "")
        if not (dev == me[0] or setname == me[0] or (has_match and match_hits(m, me))):
            continue
        hit = [o[0] for o in others if has_match and match_hits(m, o)]
        print("|".join([f, dev, setname, m.get("macaddress", ""),
                        " ".join(users(dev)), " ".join(sorted(hit))]))
PY
}

# Removes one definition under 'ethernets:' and leaves every other line untouched.
# The result is parsed again and must equal the original minus that definition.
# Exit codes: 0 = removed, 3 = removed and nothing but 'version' is left, 1 = not changed
netplan_remove_definition() {  # $1 = file, $2 = id
    python3 - "$1" "$2" <<'PY'
import sys, yaml
path, dev = sys.argv[1:]

def key_lines(lines, *keys):
    """Line range [start, end) of the mapping entry at the given key path."""
    node = yaml.compose("".join(lines), Loader=yaml.BaseLoader)
    for i, key in enumerate(keys):
        if node.flow_style:
            raise ValueError("flow style mapping")
        k, v = next((k, v) for k, v in node.value if k.value == key)
        node = v
    start, end = k.start_mark.line, v.end_mark.line
    if v.end_mark.column > 0 and (not isinstance(v, yaml.CollectionNode) or v.flow_style):
        end += 1          # value ends in the middle of its last line
    # Comments and blank lines before the next entry belong to that entry
    while end - 1 > start:
        text = lines[end - 1]
        indent = len(text) - len(text.lstrip())
        if text.strip() and not (text.lstrip().startswith("#") and indent <= k.start_mark.column):
            break
        end -= 1
    return start, end

try:
    with open(path) as fh:
        lines = fh.read().splitlines(keepends=True)
    want = yaml.load("".join(lines), Loader=yaml.BaseLoader)
    del want["network"]["ethernets"][dev]
    keys = ("network", "ethernets", dev)
    if not want["network"]["ethernets"]:
        del want["network"]["ethernets"]
        keys = keys[:2]
    if not set(want["network"]) - {"version"}:
        sys.exit(3)       # nothing useful left: the caller moves the whole file
    start, end = key_lines(lines, *keys)
    new = "".join(lines[:start] + lines[end:])
    if yaml.load(new, Loader=yaml.BaseLoader) != want:
        raise ValueError("unexpected result")
    with open(path, "w") as fh:
        fh.write(new)
except Exception as e:
    print("[!] Cannot edit %s: %s" % (path, " ".join(str(e).split())), file=sys.stderr)
    sys.exit(1)
PY
}

# ------------------------------------------------------------------------------
#  NETPLAN BACKUP / RESTORE
# ------------------------------------------------------------------------------
NETPLAN_SNAPSHOT="$BACKUP_DIR/etc-netplan"
CLOUD_NET_CFG_CREATED=0

snapshot_netplan() {
    local f
    mkdir -p "$NETPLAN_SNAPSHOT" || return 1
    for f in /etc/netplan/*.yaml; do cp -a "$f" "$NETPLAN_SNAPSHOT/" || return 1; done
}

# restore_netplan apply|generate
restore_netplan() {
    local f
    trap '' INT TERM   # a second Ctrl+C must not leave the restore half done
    ROLLBACK=""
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

# Returns 0 if the user confirms (terminal or confirm file), 1 otherwise.
# The confirm file is cleared before 'netplan apply', not here: a new session may
# already have confirmed while the checks were running.
confirm_change() {
    local answer rc tty_ok=1 i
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
        if [[ $MODE == "Static" ]]; then
            [[ " $addr " == *" $IP_ADDR/$CIDR "* ]] && break
        else
            [[ -n $addr ]] && break
        fi
        sleep 1
    done
    info "Interface status:"
    ip -br addr show dev "$IFACE"
    if [[ -z $addr ]]; then
        warn "No IPv4 address on $IFACE."
        return
    fi
    if [[ $MODE == "Static" && " $addr " != *" $IP_ADDR/$CIDR "* ]]; then
        warn "$IFACE does not have $IP_ADDR/$CIDR (has: $addr). Do not confirm unless you know why."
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
EDITED_FILES=()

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
        (( ${#EDITED_FILES[@]} )) && echo " Edited files    : ${EDITED_FILES[*]} ($IFACE removed)"
        (( CLOUD_NET_CFG_CREATED )) && echo " cloud-init      : network config disabled ($CLOUD_NET_CFG)"
    fi
    echo " Warnings        : $WARN_COUNT (search the log for '[!]')"
    echo " Backups         : $BACKUP_DIR"
    echo " Log file        : $LOG_FILE"
    if [[ $STATUS_NET == Completed* ]]; then
        echo "-------------------------------------------------------"
        echo " UNDO NETWORK CHANGES"
        echo "-------------------------------------------------------"
        # In 'sh -c' because a normal user's shell cannot expand wildcards under /root
        echo " sudo sh -c 'rm /etc/netplan/*.yaml; cp -a $NETPLAN_SNAPSHOT/*.yaml /etc/netplan/'"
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

# sudo removes SSH_CONNECTION, and 'who' knows no sessions on Ubuntu 26.04 (no utmp).
# The login shell further up the process tree still has the variable.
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

IN_SSH=0
client_ip=$(ssh_client_ip) && IN_SSH=1

# Which interface carries the SSH session? (route back to the client)
SSH_IFACE=""
if (( IN_SSH )) && valid_ip_any "$client_ip"; then
    SSH_IFACE=$(ip route get "$client_ip" 2>/dev/null \
        | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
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
[[ -n $IFACE ]] || input_closed
info "Selected interface: $IFACE"

if [[ -e /sys/class/net/$IFACE/master ]]; then
    warn "$IFACE is a member of $(basename "$(readlink -f "/sys/class/net/$IFACE/master")") (bond/bridge). This script does not handle that."
    print_summary
    exit 1
fi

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
[[ -n $MODE ]] || input_closed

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

    # Address conflict check (skipped when this server already has the address)
    if ! ip -4 -o addr show | awk '{sub("/.*", "", $4); print $4}' | grep -qxF "$IP_ADDR"; then
        info "Checking whether $IP_ADDR is already in use..."
        dup_mac=$(ip_in_use "$IFACE" "$IP_ADDR")
        case $? in
            0)  warn "$IP_ADDR is already in use by another device ($dup_mac)."
                if ! ask_yes "  -> Use it anyway?" n; then
                    info "Exiting without network changes."
                    print_summary
                    exit 0
                fi ;;
            1)  ok "No answer from $IP_ADDR - it looks free." ;;
            *)  info "Could not check (is the cable connected?)." ;;
        esac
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

# --- Existing definitions of this interface ---
# netplan MERGES definitions with the same id, and when two different ids match the
# same interface networkd uses the first one alphabetically. Either way the old
# definition has to go, but only that one: files often hold several interfaces.
CONFIG_FILE="/etc/netplan/90-netsetup-${IFACE}.yaml"
stop_unchanged() {
    warn "$*"
    warn "No network changes made. Edit the file manually and run the script again."
    print_summary
    exit 1
}

NETPLAN_FILES=(/etc/netplan/*.yaml)
DEFINITIONS=""
if (( ${#NETPLAN_FILES[@]} )); then
    DEFINITIONS=$(netplan_definitions "$IFACE" "${NETPLAN_FILES[@]}") \
        || stop_unchanged "Could not read the existing netplan files."
fi

TO_REMOVE=()       # "file|id"
KEEP_NAME_MAC=""   # set when a removed definition gave the interface its name (set-name)
last_file=""
while IFS='|' read -r -u 3 f def_id def_setname def_mac def_users def_others; do
    [[ -n $f ]] || continue
    if [[ $def_setname == "$IFACE" ]]; then
        KEEP_NAME_MAC="${def_mac:-$(cat "/sys/class/net/$IFACE/address")}"
    fi
    [[ $f == "$CONFIG_FILE" ]] && continue   # our own file is replaced
    if [[ $f != "$last_file" ]]; then
        echo ""
        warn "$f also configures $IFACE:"
        sed 's/^/      /' "$f"
        last_file="$f"
    fi
    if [[ $def_users == *bond:* || $def_users == *bridge:* ]] \
       || [[ -n $def_users && $def_id != "$IFACE" ]]; then
        stop_unchanged "'$def_id' in $f is used by: $def_users."
    fi
    default=y
    if [[ -n $def_others ]]; then
        warn "'$def_id' also applies to: $def_others. Removing it takes their configuration away too."
        default=n
    fi
    if ask_yes "  -> Remove '$def_id' from this file? (the rest of the file is kept)" "$default"; then
        TO_REMOVE+=("$f|$def_id")
    elif [[ $def_id == "$IFACE" ]]; then
        warn "Keeping it - netplan will merge it with the new config."
    else
        stop_unchanged "'$def_id' would compete with the new config for $IFACE."
    fi
done 3<<<"$DEFINITIONS"

# --- Build the new config in a temp file ---
TMP_CFG=$(mktemp)
chmod 600 "$TMP_CFG"
{
    echo "$MANAGED_TAG"
    echo "network:"
    echo "  version: 2"
    echo "  ethernets:"
    echo "    ${IFACE}:"
    echo "      renderer: ${RENDERER}"
    # Without this the interface would get another name at the next boot
    if [[ -n $KEEP_NAME_MAC ]]; then
        echo "      match:"
        echo "        macaddress: \"${KEEP_NAME_MAC}\""
        echo "      set-name: ${IFACE}"
    fi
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

echo ""
if ! ask_yes "Apply this configuration?" y; then
    info "Exiting without network changes."
    STATUS_NET="Cancelled before apply"
    print_summary
    exit 0
fi

# ==============================================================================
#  STEP 4: APPLY (with automatic rollback)
# ==============================================================================
header "STEP 4: Apply"

if ! snapshot_netplan; then
    stop_unchanged "Could not back up /etc/netplan to $NETPLAN_SNAPSHOT."
fi
info "Netplan files backed up to $NETPLAN_SNAPSHOT"

# A dropped SSH session must not stop the script before it is confirmed or rolled back.
# From here on Ctrl+C and SIGTERM roll back too (see on_exit).
trap '' HUP PIPE
ROLLBACK="generate"

install -m 600 "$TMP_CFG" "$CONFIG_FILE"

for entry in "${TO_REMOVE[@]}"; do
    f="${entry%%|*}"
    netplan_remove_definition "$f" "${entry#*|}"
    case $? in
        0)  [[ " ${EDITED_FILES[*]} " == *" $f "* ]] || EDITED_FILES+=("$f")
            info "Removed '${entry#*|}' from $f." ;;
        3)  mkdir -p "$BACKUP_DIR/disabled"
            mv "$f" "$BACKUP_DIR/disabled/" && DISABLED_FILES+=("$f")
            info "Moved $f to the backup folder (nothing else in it)." ;;
        *)  restore_netplan generate
            STATUS_NET="FAILED (could not edit $f, rolled back)"
            print_summary
            exit 1 ;;
    esac
done

# cloud-init regenerates 50-cloud-init.yaml on reboot unless its network config is disabled
if [[ " ${DISABLED_FILES[*]} ${EDITED_FILES[*]} " == *cloud-init* && -d /etc/cloud/cloud.cfg.d ]]; then
    # Only uncommented lines count (examples such as '# network: {config: disabled}' are common)
    if [[ -z $(grep -rhsE '^[^#]*config:[[:space:]]*disabled' /etc/cloud/cloud.cfg.d/ /etc/cloud/cloud.cfg) ]]; then
        printf '%s\nnetwork: {config: disabled}\n' "$MANAGED_TAG" > "$CLOUD_NET_CFG"
        CLOUD_NET_CFG_CREATED=1
        info "cloud-init network config disabled ($CLOUD_NET_CFG)."
    fi
fi

info "Validating with 'netplan generate'..."
if ! netplan generate; then
    warn "netplan rejected the configuration."
    restore_netplan generate
    STATUS_NET="FAILED (invalid config, rolled back)"
    print_summary
    exit 1
fi

rm -f "$CONFIRM_FILE"
ROLLBACK="apply"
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
    ROLLBACK=""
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
fi

print_summary
[[ $STATUS_NET == Completed* ]]
