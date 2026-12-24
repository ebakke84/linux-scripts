#!/usr/bin/env bash
# ==============================================================================
#  SERVER AUDIT SCRIPT v3.4
#  Description: Read-only inventory of a Linux server (Debian/Ubuntu and the
#               RHEL family: RHEL, Rocky, Alma, CentOS Stream).
#               Access, SSH, network, firewall, Fail2Ban, scheduled jobs,
#               services, packages, SUID files, Java runtimes and Log4j,
#               containers, security features.
#
#  Notes:
#   - Changes nothing on the system. It only writes the files below
#     (and creates /run/sshd if missing, which 'sshd -T' needs).
#   - Report, baseline and change list are root-only (0600): they may contain
#     secrets from crontabs and process command lines.
#   - A sorted baseline of stable facts is saved next to the report and
#     compared with the previous baseline for the same host (drift detection).
#   - Output: /var/log/server-audit/   (change with -o DIR)
# ==============================================================================

SCRIPT_VERSION="3.4"
OUT_DIR="/var/log/server-audit"
DO_DIFF=1
DO_VERIFY=1
DO_JARSCAN=1

usage() {
    cat <<EOF
Usage: sudo $0 [-o DIR] [-n] [-f] [-j] [-h]
  -o DIR   Output directory (default: $OUT_DIR)
  -n       Do not compare with the previous baseline
  -f       Fast: skip package file verification (rpm -Va can take minutes)
  -j       Skip the Log4j scan of Java archives (.jar/.war/.ear)
  -h       Show this help
EOF
}

while getopts ":o:nfjh" opt; do
    case $opt in
        o) OUT_DIR="$OPTARG" ;;
        n) DO_DIFF=0 ;;
        f) DO_VERIFY=0 ;;
        j) DO_JARSCAN=0 ;;
        h) usage; exit 0 ;;
        *) usage; exit 1 ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)."
    exit 1
fi

umask 077
set -o pipefail
shopt -s nullglob
# Non-interactive: with nullglob an empty glob leaves e.g. 'grep pattern' without
# file arguments, and it would then wait for input from the terminal
exec </dev/null
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"   # missing after 'su' without '-' on Debian
export LC_ALL=C          # stable sorting and parseable command output

HOST=$(hostname -s 2>/dev/null || hostname)
TS=$(date +%Y%m%d_%H%M%S)
if ! mkdir -p "$OUT_DIR" || ! chmod 700 "$OUT_DIR"; then
    echo "Cannot create output directory $OUT_DIR"
    exit 1
fi
REPORT="$OUT_DIR/audit_${HOST}_${TS}.txt"
BASELINE="$OUT_DIR/baseline_${HOST}_${TS}.txt"
CHANGES="$OUT_DIR/changes_${HOST}_${TS}.txt"
PREV_BASELINE=$(printf '%s\n' "$OUT_DIR"/baseline_"${HOST}"_*.txt | sort | tail -n 1)

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
BL_TMP="$WORK/baseline"
: > "$BL_TMP"

exec > >(tee -a "$REPORT") 2>&1
# Wait for tee at exit, so the report is complete before the prompt returns
TEE_PID=$!
trap 'rm -rf "$WORK"; exec >&- 2>&-; wait "$TEE_PID" 2>/dev/null' EXIT

# ------------------------------------------------------------------------------
#  HELPERS
# ------------------------------------------------------------------------------
FINDINGS=()
info()    { echo "[*] $*"; }
ok()      { echo "[+] $*"; }
finding() { echo "[!] $*"; FINDINGS+=("$*"); }
header() {
    echo ""
    echo "======================================================="
    echo " $*"
    echo "======================================================="
}
sub()    { echo ""; echo "--- $* ---"; }
have()   { command -v "$1" &>/dev/null; }
indent() { sed 's/^/    /'; }

# bl SECTION  - read lines from stdin into the baseline, prefixed with SECTION
bl() { sed -e '/^[[:space:]]*$/d' -e "s|^|$1\t|" >> "$BL_TMP"; }

# Directories never scanned by full file system searches
FIND_PRUNE=( \( -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /snap
    -o -path /var/lib/docker -o -path /var/lib/containers
    -o -fstype nfs -o -fstype nfs4 -o -fstype cifs -o -fstype smb3
    -o -fstype fuse.sshfs -o -fstype squashfs -o -fstype proc -o -fstype sysfs \) -prune -o )

# /usr/bin/x and /bin/x are the same file on merged-/usr systems
norm_path() { sed -E 's#^/usr/(s?bin|lib|lib32|lib64|libx32)/#/\1/#'; }

# unowned_paths  - stdin: paths, stdout: paths no installed package owns
unowned_paths() {
    local paths
    paths=$(sed '/^$/d')
    [[ -n $paths ]] || return 0
    case $FAMILY in
        debian)
            if [[ ! -s $WORK/owned ]]; then
                cat /var/lib/dpkg/info/*.list 2>/dev/null | norm_path | sort -u > "$WORK/owned"
            fi
            paste <(norm_path <<<"$paths") <(echo "$paths") | sort -t$'\t' -k1,1 \
                | join -t$'\t' -v1 - "$WORK/owned" | cut -f2
            ;;
        rhel)
            xargs -d '\n' rpm -qf 2>&1 <<<"$paths" \
                | sed -n 's/^file \(.*\) is not owned by any package$/\1/p'
            ;;
    esac
}

# ------------------------------------------------------------------------------
#  ENVIRONMENT DETECTION
# ------------------------------------------------------------------------------
OS_NAME=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}")
if have dpkg-query && [[ -d /var/lib/dpkg ]]; then
    FAMILY="debian"
elif have rpm; then
    FAMILY="rhel"
else
    FAMILY="unknown"
fi

echo "======================================================="
echo "       SERVER AUDIT SCRIPT v${SCRIPT_VERSION}"
echo "       Host     : $(hostname -f 2>/dev/null || hostname)"
echo "       Date     : $(date '+%F %T %Z')"
echo "       Report   : $REPORT"
echo "======================================================="

# ==============================================================================
#  1. SYSTEM
# ==============================================================================
header "1. SYSTEM"
echo "    OS             : $OS_NAME"
echo "    Kernel         : $(uname -r)"
echo "    Uptime         : $(uptime -p 2>/dev/null || uptime)"
echo "    Last boot      : $(uptime -s 2>/dev/null || echo unknown)"
echo "    Virtualization : $(systemd-detect-virt 2>/dev/null || echo none)"
echo "$OS_NAME" | bl os
uname -r | bl kernel

if [[ -f /var/run/reboot-required ]]; then
    finding "Reboot required (pending kernel/library updates)."
elif have needs-restarting && ! needs-restarting -r &>/dev/null; then
    finding "Reboot required (needs-restarting -r)."
fi

# ==============================================================================
#  2. ACCOUNTS AND PRIVILEGES
# ==============================================================================
header "2. ACCOUNTS AND PRIVILEGES"

sub "Accounts with UID 0"
awk -F: '$3 == 0 {print $1}' /etc/passwd | indent
extra_uid0=$(awk -F: '$3 == 0 && $1 != "root" {print $1}' /etc/passwd | xargs)
[[ -n $extra_uid0 ]] && finding "Accounts other than root with UID 0: $extra_uid0"

sub "Accounts with a login shell"
NOLOGIN_RE='(nologin|false|sync|shutdown|halt)$'
awk -F: -v re="$NOLOGIN_RE" '$7 !~ re {printf "%-20s uid=%-6s home=%-28s shell=%s\n", $1, $3, $6, $7}' /etc/passwd | indent
awk -F: -v re="$NOLOGIN_RE" '$7 !~ re {print $1 " uid=" $3 " shell=" $7}' /etc/passwd | bl login_account

sub "Password status"
pw_users=$(awk -F: '$2 !~ /^[!*]/ && $2 != "" {print $1}' /etc/shadow | xargs)
empty_pw=$(awk -F: '$2 == "" {print $1}' /etc/shadow | xargs)
echo "    Can log in with a password : ${pw_users:-none}"
echo "    Empty password             : ${empty_pw:-none}"
[[ -n $empty_pw ]] && finding "Accounts with an EMPTY password: $empty_pw"
printf '%s\n' $pw_users | bl password_login

sub "Members of sudo / wheel / admin (supplementary and primary group)"
for g in sudo wheel admin; do
    getent group "$g" >/dev/null || continue
    gid=$(getent group "$g" | cut -d: -f3)
    members=$( { getent group "$g" | cut -d: -f4 | tr ',' '\n'
                 awk -F: -v gid="$gid" '$4 == gid {print $1}' /etc/passwd; } | sed '/^$/d' | sort -u | xargs)
    printf '    %-6s: %s\n' "$g" "${members:-none}"
    for m in $members; do echo "$g:$m"; done | bl admin_group
done

sub "Active sudoers rules (/etc/sudoers, /etc/sudoers-rs, /etc/sudoers.d/)"
# sudo skips files in sudoers.d whose name contains '.' or ends in '~' (e.g. .dpkg-old)
# sudo-rs (default on Ubuntu 26.04+) reads /etc/sudoers-rs before /etc/sudoers if present
sudo_files=()
[[ -f /etc/sudoers-rs ]] && sudo_files+=(/etc/sudoers-rs)
[[ -f /etc/sudoers ]] && sudo_files+=(/etc/sudoers)
for f in /etc/sudoers.d/*; do
    [[ -f $f ]] || continue
    b=${f##*/}
    [[ $b == *.* || $b == *~ ]] && continue
    sudo_files+=("$f")
done
sudo_rules=""
(( ${#sudo_files[@]} )) && sudo_rules=$(grep -HvE '^[[:space:]]*(#|$|Defaults|@include)' "${sudo_files[@]}" 2>/dev/null)
if [[ -n $sudo_rules ]]; then
    echo "$sudo_rules" | indent
    echo "$sudo_rules" | bl sudoers
    grep -q 'NOPASSWD' <<<"$sudo_rules" && finding "sudo rules with NOPASSWD exist - review section 2."
else
    echo "    none"
fi

sub "Custom Polkit rules (/etc/polkit-1/rules.d/, localauthority)"
polkit_files=(/etc/polkit-1/rules.d/*.rules /etc/polkit-1/localauthority/*/*.pkla)
if (( ${#polkit_files[@]} )); then
    for f in "${polkit_files[@]}"; do
        [[ -f $f ]] || continue
        echo "    $f"
        echo "$f" | bl polkit_rule
    done
    if grep -qE 'Result\.YES|ResultAny[[:space:]]*=[[:space:]]*yes' "${polkit_files[@]}" 2>/dev/null; then
        finding "Custom Polkit rule grants passwordless access (Result.YES) - review /etc/polkit-1/."
    fi
else
    echo "    none"
fi

# ==============================================================================
#  3. SSH
# ==============================================================================
header "3. SSH"
SSHD_T=""
if have sshd; then
    [[ -d /run/sshd ]] || mkdir -p /run/sshd 2>/dev/null   # needed by 'sshd -T' (socket activation)
    SSHD_T=$(sshd -T 2>/dev/null)
fi
sshv() { awk -v k="$1" '$1 == k {$1 = ""; sub(/^ /, ""); print; exit}' <<<"$SSHD_T"; }

PW_AUTH=""
if [[ -z $SSHD_T ]]; then
    info "Could not read the effective sshd configuration ('sshd -T')."
else
    sub "Effective sshd settings (sshd -T - what sshd actually uses)"
    keys='port|listenaddress|permitrootlogin|passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|pubkeyauthentication|permitemptypasswords|maxauthtries|logingracetime|maxstartups|persourcepenalties|persourcepenaltyexemptlist|x11forwarding|allowtcpforwarding|allowusers|allowgroups|denyusers|denygroups|authorizedkeysfile|authorizedkeyscommand|clientaliveinterval|clientalivecountmax|usepam'
    grep -E "^($keys) " <<<"$SSHD_T" | sort | indent
    grep -E "^($keys) " <<<"$SSHD_T" | sort | bl sshd
    [[ $(sshv permitrootlogin) == "yes" ]] && finding "SSH: PermitRootLogin is 'yes'."
    [[ $(sshv permitemptypasswords) == "yes" ]] && finding "SSH: PermitEmptyPasswords is 'yes'."
    PW_AUTH=$(sshv passwordauthentication)
fi

sub "Authorized SSH keys (all accounts, AuthorizedKeysFile from sshd)"
AKF=$(sshv authorizedkeysfile)
AKF=${AKF:-.ssh/authorized_keys .ssh/authorized_keys2}
akc=$(sshv authorizedkeyscommand)
if [[ -n $akc && $akc != "none" ]]; then
    finding "SSH: AuthorizedKeysCommand is set ($akc) - keys may also come from outside the files below."
fi

key_count=0
seen_files=" "
while IFS=: read -r user _ _ _ _ home _; do
    [[ -n $home && -d $home ]] || continue
    for pat in $AKF; do
        [[ $pat == "none" ]] && continue
        p=${pat//%%/$'\x01'}; p=${p//%h/$home}; p=${p//%u/$user}; p=${p//$'\x01'/%}
        [[ $p == /* ]] || p="$home/$p"
        # OpenSSH 10.0+ supports glob patterns in AuthorizedKeysFile
        if [[ $p == *[*?\[]* ]]; then
            mapfile -t ak_matches < <(compgen -G "$p")
        else
            ak_matches=("$p")
        fi
        for f in "${ak_matches[@]}"; do
            [[ -f $f && $seen_files != *" $f "* ]] || continue
            seen_files+="$f "
            perm=$(stat -c '%a' "$f")
            owner=$(stat -c '%U' "$f")
            echo "    $user: $f  (owner $owner, mode $perm, modified $(date -r "$f" '+%F %T'))"
            (( 8#$perm & 8#022 )) && finding "SSH: $f is writable by group/others (mode $perm)."
            [[ $owner != "$user" && $owner != "root" ]] && finding "SSH: $f is owned by '$owner', not '$user'."
            while read -r bits fp rest; do
                echo "      - $fp  $bits bit  $rest"
                echo "$user $fp $rest" | bl ssh_key
                key_count=$((key_count + 1))
            done < <(ssh-keygen -lf "$f" 2>/dev/null)
            opts=$(grep -vE '^[[:space:]]*(#|$)' "$f" | grep -vE '^[[:space:]]*(ssh-|ecdsa-|sk-)' \
                   | sed -E 's/[[:space:]]+(ssh-|ecdsa-|sk-).*//')
            [[ -n $opts ]] && echo "$opts" | sed 's/^/        options: /'
        done
    done
done < <(getent passwd)
(( key_count == 0 )) && echo "    No authorized keys found."

# ==============================================================================
#  4. NETWORK, FIREWALL AND FAIL2BAN
# ==============================================================================
header "4. NETWORK, FIREWALL AND FAIL2BAN"

sub "Interfaces and routes"
ip -br addr 2>/dev/null | indent
ip route 2>/dev/null | indent

sub "Listening ports"
if have ss; then
    ss -tulpn | indent
    ss -Htulpn | awk '{p = "-"; if (match($0, /users:\(\("[^"]+"/)) p = substr($0, RSTART + 9, RLENGTH - 10); print $1 " " $5 " " p}' \
        | sort -u | bl listen
elif have netstat; then
    netstat -tulpn | indent
fi

sub "Firewall"
FW_ACTIVE=0
# Not a firewall by itself: ban lists (Fail2Ban, sshguard), and the empty chains that a
# disabled UFW leaves behind until the next reboot
NOT_FW_RE='-j (ufw6?-|f2b-|sshguard)'
if have ufw; then
    ufw_st=$(ufw status verbose 2>/dev/null)
    echo "$ufw_st" | indent
    if grep -q '^Status: active' <<<"$ufw_st"; then
        FW_ACTIVE=1
        ufw status 2>/dev/null | sed -n '/^--/,$p' | sed 1d | bl ufw_rule
    fi
fi
if systemctl is-active --quiet firewalld 2>/dev/null; then
    FW_ACTIVE=1
    echo "    firewalld is running:"
    firewall-cmd --list-all 2>/dev/null | sed 's/^/      /'
    firewall-cmd --list-all 2>/dev/null | sed 's/^[[:space:]]*//' | bl firewalld
fi
if (( ! FW_ACTIVE )) && have iptables; then
    in_rules=$(iptables -S INPUT 2>/dev/null | grep -vE -e "$NOT_FW_RE" | grep -cE '^-A INPUT|^-P INPUT (DROP|REJECT)')
    if (( in_rules > 0 )); then
        FW_ACTIVE=1
        echo "    Custom iptables/nftables INPUT rules ($in_rules):"
        iptables -S INPUT 2>/dev/null | sed 's/^/      /'
        iptables -S INPUT 2>/dev/null | bl iptables_input
    fi
fi
if (( ! FW_ACTIVE )) && have nft; then
    # Native nftables (Debian 12, RHEL 9, Ubuntu 24.04 without ufw): rules or a drop
    # policy in any chain that hooks into input
    # -s (stateless): no packet/byte counters, so the baseline does not change on every run
    # Without the ban lists' own tables: their addresses would also change the baseline all the time
    nft_rules=$(nft -s list ruleset 2>/dev/null | awk '
        /^table /  { skip = ($3 ~ /^(f2b-|sshguard)/) }
        !skip      { print }
        /^}/       { skip = 0 }')
    nft_in=$(awk '/^[[:space:]]*chain /            { inchain = 1; hook = 0; next }
                  inchain && /hook input/          { hook = 1; if (/policy drop/) n++; next }
                  inchain && /^[[:space:]]*}/      { inchain = 0; hook = 0; next }
                  hook && /jump (ufw6?-|f2b-|sshguard)/ { next }
                  hook && NF                       { n++ }
                  END                              { print n + 0 }' <<<"$nft_rules")
    if (( nft_in > 0 )); then
        FW_ACTIVE=1
        echo "    nftables ruleset with input filtering ($nft_in rule(s)/drop policies):"
        sed 's/^/      /' <<<"$nft_rules"
        sed -e 's/^[[:space:]]*//' -e '/^#/d' -e 's/ # handle [0-9]*$//' <<<"$nft_rules" | bl nftables
    fi
fi
(( FW_ACTIVE )) || finding "No active host firewall found (ufw, firewalld, iptables or nftables input rules)."

sub "Fail2Ban"
F2B_SSH=0
if have fail2ban-client && systemctl is-active --quiet fail2ban 2>/dev/null; then
    jails=$(fail2ban-client status 2>/dev/null | awk -F: '/Jail list/ {gsub(/[ \t]/, "", $2); print $2}' | tr ',' ' ')
    echo "    Jails: ${jails:-none}"
    for j in $jails; do
        banned=$(fail2ban-client status "$j" 2>/dev/null | awk -F: '/Currently banned/ {gsub(/[ \t]/, "", $2); print $2}')
        echo "      $j: currently banned ${banned:-?}"
        [[ $j == "sshd" || $j == "ssh" ]] && F2B_SSH=1
    done
    printf '%s\n' $jails | bl fail2ban_jail
else
    echo "    Fail2Ban is not running."
fi

if [[ $PW_AUTH == "yes" ]] && (( ! F2B_SSH )); then
    finding "SSH password authentication is on, but no Fail2Ban SSH jail is running."
fi

# ==============================================================================
#  5. SCHEDULED JOBS
# ==============================================================================
header "5. SCHEDULED JOBS"
SUSP_RE='curl|wget|base64|/dev/tcp|/dev/udp|\bnc\b|ncat|socat|python[0-9.]* -c|perl -e|bash -i|sh -i|/tmp/|/var/tmp/|/dev/shm/|chmod \+x'

sub "System crontabs (/etc/crontab, /etc/cron.d/)"
cron_sys=(/etc/crontab /etc/cron.d/* /etc/anacrontab)
cron_lines=$(grep -HvE '^[[:space:]]*(#|$)' "${cron_sys[@]}" 2>/dev/null)
if [[ -n $cron_lines ]]; then
    echo "$cron_lines" | indent
    echo "$cron_lines" | bl cron
else
    echo "    none"
fi

sub "Periodic scripts (/etc/cron.hourly, daily, weekly, monthly)"
for d in /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly; do
    [[ -d $d ]] || continue
    files=""
    for x in "$d"/*; do files+="${x##*/} "; done      # globs skip dotfiles such as .placeholder
    files=${files% }
    printf '    %-8s: %s\n' "${d##*/cron.}" "${files:-none}"
    for x in $files; do echo "$d/$x"; done | bl cron_script
done

sub "User crontabs"
user_cron_files=()
for f in /var/spool/cron/crontabs/* /var/spool/cron/*; do
    [[ -f $f ]] || continue
    content=$(grep -vE '^[[:space:]]*(#|$)' "$f")
    [[ -n $content ]] || continue
    u=${f##*/}
    user_cron_files+=("$f")
    echo "    $u ($f):"
    echo "$content" | sed 's/^/      /'
    echo "$content" | sed "s|^|$u: |" | bl user_cron
done
(( ${#user_cron_files[@]} )) || echo "    none"

if have atq; then
    sub "at jobs"
    at_jobs=$(atq 2>/dev/null)
    echo "${at_jobs:-none}" | indent
fi

susp=$(grep -HnE "$SUSP_RE" "${cron_sys[@]}" "${user_cron_files[@]}" 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#')
if [[ -n $susp ]]; then
    finding "Cron entries with download/shell/temp-dir patterns - review:"
    echo "$susp" | indent
fi

sub "systemd timers"
systemctl list-timers --all --no-pager 2>/dev/null | indent
systemctl list-unit-files --type=timer --state=enabled --no-legend 2>/dev/null | awk '{print $1}' | bl timer

# ==============================================================================
#  6. SERVICES
# ==============================================================================
header "6. SERVICES"
sub "Running services"
systemctl list-units --type=service --state=running --no-legend --plain --no-pager 2>/dev/null | awk '{print $1}' | indent
systemctl list-unit-files --type=service --state=enabled --no-legend 2>/dev/null | awk '{print $1}' | bl enabled_service

failed=$(systemctl --failed --no-legend --plain --no-pager 2>/dev/null | awk '{print $1}' | xargs)
if [[ -n $failed ]]; then
    sub "Failed units"
    echo "    $failed"
fi

# ==============================================================================
#  7. PACKAGES AND SOFTWARE
# ==============================================================================
header "7. PACKAGES AND SOFTWARE"
AUTO_UPD="unknown"

sub "Pending updates"
case $FAMILY in
    debian)
        stamp=/var/lib/apt/periodic/update-success-stamp
        if [[ -f $stamp ]]; then
            lists_date=$(date -r "$stamp" '+%F %R')
        else
            lists_date=$(date -r /var/lib/apt/lists '+%F %R' 2>/dev/null)
        fi
        sim=$(apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null | grep '^Inst')
        n_up=$(grep -c . <<<"$sim")
        n_sec=$(grep -ci 'security' <<<"$sim")
        echo "    Pending: $n_up (security: $n_sec) - based on package lists from ${lists_date:-unknown}"
        echo "    (This script does not refresh the lists - run 'apt update' first for current numbers.)"
        [[ -n $sim ]] && awk '{print "      " $2 " " $3 " " $4}' <<<"$sim" | head -n 25
        (( n_sec > 0 )) && finding "$n_sec pending security update(s)."
        dpkg-query -W -f='${Package}\n' 2>/dev/null | bl package
        # No 'apt-config dump | grep -q' here: with pipefail that fails when grep stops reading early
        uu_every=""
        eval "$(apt-config shell uu_every APT::Periodic::Unattended-Upgrade 2>/dev/null)"
        # Interval in days, or e.g. "12h"/"always"; 0 or unset = off
        if [[ -n $uu_every && $uu_every != 0 ]] && have unattended-upgrade; then
            AUTO_UPD="on (unattended-upgrades)"
        else
            AUTO_UPD="off"
        fi
        ;;
    rhel)
        PM=dnf; have dnf || PM=yum
        # -C: cached metadata only, so the audit never contacts the network (like apt above)
        upd=$(timeout 180 "$PM" -q -C check-update 2>/dev/null | awk 'NF == 3 && $1 ~ /\./')
        n_up=$(grep -c . <<<"$upd")
        n_sec=$(timeout 180 "$PM" -q -C updateinfo list security 2>/dev/null | grep -c .)
        echo "    Pending: $n_up (security advisories: $n_sec) - based on cached metadata"
        echo "    (This script does not refresh it - run '$PM makecache' first for current numbers.)"
        [[ -n $upd ]] && head -n 25 <<<"$upd" | sed 's/^/      /'
        (( n_sec > 0 )) && finding "$n_sec pending security advisory/advisories."
        rpm -qa --qf '%{NAME}\n' 2>/dev/null | sort -u | bl package
        if systemctl is-enabled --quiet dnf-automatic.timer 2>/dev/null \
           || systemctl is-enabled --quiet dnf-automatic-install.timer 2>/dev/null; then
            AUTO_UPD="on (dnf-automatic)"
        else
            AUTO_UPD="off"
        fi
        ;;
    *)
        echo "    Unknown package manager."
        ;;
esac

if (( DO_VERIFY )) && [[ $FAMILY != "unknown" ]]; then
    sub "Files changed since package installation (checksum)"
    info "Verifying installed packages - this can take a few minutes..."
    if [[ $FAMILY == "debian" ]]; then
        verify=$(timeout 1200 dpkg --verify 2>/dev/null)
    else
        verify=$(timeout 1800 rpm -Va 2>/dev/null)
    fi
    # Path = rest of the line after the flags and the optional attribute letter (paths may contain spaces)
    changed=$(awk 'substr($1, 3, 1) == "5" { p = $0; sub(/^[^[:space:]]+[[:space:]]+/, "", p); a = ""
                   if (p ~ /^[a-z][[:space:]]+\//) { a = substr(p, 1, 1); sub(/^[a-z][[:space:]]+/, "", p) }
                   print (a == "c" ? "config " : "file   ") p }' <<<"$verify" | sort)
    cfg=$(grep '^config' <<<"$changed" | cut -c8-)
    bin=$(grep '^file' <<<"$changed" | cut -c8-)
    echo "    Changed config files: $(grep -c . <<<"$cfg") (normal - your own changes)"
    [[ -n $cfg ]] && head -n 40 <<<"$cfg" | sed 's/^/      /'
    echo "$cfg" | bl changed_config
    if [[ -n $bin ]]; then
        finding "$(grep -c . <<<"$bin") package file(s) (not config) differ from the package - possible tampering:"
        sed 's/^/      /' <<<"$bin"
        echo "$bin" | bl changed_package_file
    else
        ok "No non-config package files have changed."
    fi
elif [[ -n $PREV_BASELINE && -f $PREV_BASELINE ]]; then
    # Skipped (-f): keep the previous results so they do not show up as "removed"
    grep -E $'^(changed_config|changed_package_file)\t' "$PREV_BASELINE" >> "$BL_TMP"
fi

sub "Manually installed software"
echo "    /opt:"
opt_list=$(ls -1A /opt 2>/dev/null)
echo "${opt_list:-none}" | sed 's/^/      /'
[[ -n $opt_list ]] && echo "$opt_list" | sed 's|^|/opt/|' | bl opt
echo "    /usr/local/bin, /usr/local/sbin:"
local_bins=$(find /usr/local/bin /usr/local/sbin -maxdepth 1 \( -type f -o -type l \) 2>/dev/null | sort)
echo "${local_bins:-none}" | sed 's/^/      /'
echo "$local_bins" | bl usr_local
if have snap; then
    echo "    Snaps:"
    snap list 2>/dev/null | sed 's/^/      /'
fi

sub "SUID/SGID files"
info "Searching local file systems..."
suid=$(timeout 900 find / "${FIND_PRUNE[@]}" -type f \( -perm -4000 -o -perm -2000 \) -print 2>/dev/null | sort)
echo "    Found: $(grep -c . <<<"$suid")"
[[ -n $suid ]] && xargs -d '\n' stat -c '      %A %U:%G %n' <<<"$suid" 2>/dev/null
echo "$suid" | bl suid_sgid
unowned_suid=$(unowned_paths <<<"$suid")
if [[ -n $unowned_suid ]]; then
    finding "SUID/SGID files not owned by any package:"
    sed 's/^/      /' <<<"$unowned_suid"
fi

# ==============================================================================
#  8. PROCESSES
# ==============================================================================
header "8. PROCESSES"
sub "Top 20 processes by memory"
ps -eo user,pid,ppid,%cpu,%mem,etime,args --sort=-%mem | head -n 21 | cut -c1-200 | indent

sub "Application processes"
ps -eo user,pid,etime,comm,args | awk 'NR == 1 || tolower($4) ~ /apache|nginx|httpd|mysql|mariadb|postgres|oracle|redis|mongo|dockerd|containerd|podman|java|python|node|php|ruby|haproxy|tomcat|elastic/' \
    | cut -c1-200 | indent

# ==============================================================================
#  9. JAVA
# ==============================================================================
header "9. JAVA"
# LTS releases, and the newest feature release (update when a new one ships, every March/September).
# Non-LTS releases older than JAVA_LATEST get no more updates.
JAVA_LTS=" 8 11 17 21 25 "
JAVA_LATEST=27
java_major() { local v=$1; [[ $v == 1.* ]] && v=${v#1.}; echo "${v%%[!0-9]*}"; }
relval() { sed -n "s/^$1=\"\(.*\)\"/\1/p" "$2" 2>/dev/null | head -n 1; }

# Main jar / class / module from a java command line (stdin: one argument per line)
JAVA_APP_AWK='
NR == 1 { next }
skip    { skip = 0; next }
$0 == "-jar"                { if ((getline a) > 0) print a; exit }
$0 == "-m" || $0 == "--module" { if ((getline a) > 0) print "module " a; exit }
$0 ~ /^(-cp|-classpath|--class-path|-p|--module-path|--add-modules|--add-opens|--add-exports|--add-reads)$/ { skip = 1; next }
/^-/ { next }
{ print; exit }'

sub "Java runtimes on disk"
info "Searching local file systems for Java runtimes..."
java_bins=$(timeout 600 find / "${FIND_PRUNE[@]}" -type f -path '*/bin/java' -print 2>/dev/null \
    | xargs -r -d '\n' readlink -f | sort -u)
declare -A seen_home=()
n_jvm=0
if [[ -n $java_bins ]]; then
    printf '    %-50s %-14s %-11s %-15s %s\n' "HOME" "VERSION" "BUILD DATE" "SOURCE" "VENDOR"
fi
while IFS= read -r jb; do
    [[ -n $jb ]] || continue
    home=${jb%/bin/java}
    [[ $home == */jre && -f ${home%/jre}/release ]] && home=${home%/jre}   # JDK 8 layout
    [[ -n ${seen_home[$home]:-} ]] && continue
    seen_home[$home]=1
    n_jvm=$((n_jvm + 1))
    jv=$(relval JAVA_VERSION "$home/release")
    jd=$(relval JAVA_VERSION_DATE "$home/release")
    impl=$(relval IMPLEMENTOR "$home/release")
    major=$(java_major "$jv")
    if [[ -n $(unowned_paths <<<"$jb") ]]; then src="manual/bundled"; else src="package"; fi
    printf '    %-50s %-14s %-11s %-15s %s\n' "$home" "${jv:-unknown}" "${jd:--}" "$src" "${impl:--}"
    echo "$home ${jv:-unknown} $src" | bl java_runtime

    if [[ -z $major ]]; then
        [[ $src == manual/bundled ]] && finding "Java runtime with unknown version (no 'release' file) outside the package manager: $home"
    elif (( major < 8 )); then
        finding "Java $jv is end of life (no security updates): $home"
    elif [[ $JAVA_LTS != *" $major "* ]] && (( major < JAVA_LATEST )); then
        finding "Java $jv is a non-LTS release that no longer gets security updates: $home"
    fi
    if [[ $src == manual/bundled && -n $jd ]] && jd_s=$(date -d "$jd" +%s 2>/dev/null); then
        age=$(( ( $(date +%s) - jd_s ) / 86400 ))
        (( age > 180 )) && finding "Java $jv outside the package manager is $age days old - likely missing quarterly security fixes (not updated by apt/dnf): $home"
    fi
done <<<"$java_bins"
(( n_jvm )) || echo "    none"

sub "Running Java processes"
n_jproc=0
for p in /proc/[0-9]*; do
    exe=$(readlink "$p/exe" 2>/dev/null) || continue
    [[ ${exe##*/} == java || ${exe##*/} == "java (deleted)" ]] || continue
    n_jproc=$((n_jproc + 1))
    pid=${p##*/}
    juser=$(stat -c %U "$p" 2>/dev/null)
    unit=$(grep -m1 -oE '[^/]+\.service' "$p/cgroup" 2>/dev/null)
    app=$(tr '\0' '\n' < "$p/cmdline" 2>/dev/null | awk "$JAVA_APP_AWK")
    printf '    pid %-7s %-12s %-30s %s\n' "$pid" "$juser" "${unit:--}" "${app:-?}"
    printf '      jvm: %s\n' "$exe"
    echo "$juser ${unit:--} ${app:-?}" | bl java_process
    [[ $juser == root ]] && finding "Java application runs as root: ${unit:-pid $pid} (${app:-?})"
    # The JVM binary itself, or its class library (lib/modules), replaced by an update
    if [[ $exe == *" (deleted)" ]] || grep -q '/lib/modules (deleted)$' "$p/maps" 2>/dev/null; then
        finding "Java process runs a JVM that has been replaced on disk - restart it to get the security fixes: ${unit:-pid $pid}"
    fi
done
(( n_jproc )) || echo "    none"

if (( DO_JARSCAN )); then
    sub "Log4j in Java archives (.jar/.war/.ear, also nested)"
    JAR_DIRS=()
    for d in /opt /srv /usr/local /usr/share /var/lib /var/www /var/opt /home /root; do [[ -d $d ]] && JAR_DIRS+=("$d"); done
    (( n_jvm )) && JAR_DIRS+=("${!seen_home[@]}")
    timeout 900 find "${JAR_DIRS[@]}" "${FIND_PRUNE[@]}" -type f \( -iname '*.jar' -o -iname '*.war' -o -iname '*.ear' \) -print 2>/dev/null \
        | sort -u > "$WORK/jars"
    n_jars=$(grep -c . "$WORK/jars")
    if (( n_jars == 0 )); then
        echo "    No Java archives found."
    elif have python3; then
        info "Scanning $n_jars archive(s)..."
        cat > "$WORK/log4j_scan.py" <<'PY'
# Reads archive paths on stdin. Prints: SEVERITY<TAB>path[!/nested]<TAB>detail
import io, re, sys, zipfile
MAX_DEPTH, MAX_NESTED = 3, 256 * 1024 * 1024
POM2 = "META-INF/maven/org.apache.logging.log4j/log4j-core/pom.properties"
POM1 = "META-INF/maven/log4j/log4j/pom.properties"
JNDI = "org/apache/logging/log4j/core/lookup/JndiLookup.class"
CORE = "org/apache/logging/log4j/core/Logger.class"
L1 = "org/apache/log4j/net/SocketNode.class"   # real log4j 1.x only (not the slf4j bridge)
RELOAD4J = "META-INF/maven/ch.qos.reload4j/reload4j/pom.properties"

def vt(v):
    m = re.match(r"(\d+)\.(\d+)(?:\.(\d+))?", v or "")
    return tuple(int(x or 0) for x in m.groups()) if m else None

def pomver(z, name):
    try:
        for line in z.read(name).decode("utf-8", "replace").splitlines():
            if line.startswith("version="):
                return line.split("=", 1)[1].strip()
    except Exception:
        pass
    return None

def log4j2(v, jndi):
    t = vt(v)
    if t is None:
        return ("HIGH" if jndi else "LOW",
                "log4j-core, unknown version (shaded?), JndiLookup %s" % ("PRESENT" if jndi else "removed"))
    if t >= (2, 17, 1) or t in ((2, 12, 4), (2, 3, 2)):
        return ("OK", "log4j-core %s" % v)
    if not jndi:
        return ("LOW", "log4j-core %s with JndiLookup removed (Log4Shell mitigated) - still upgrade to >= 2.17.1" % v)
    if (2, 12, 2) <= t < (2, 12, 4) or t == (2, 3, 1):
        return ("MEDIUM", "log4j-core %s (backport) - CVE-2021-45105/CVE-2021-44832, upgrade to 2.12.4 / 2.3.2 or >= 2.17.1" % v)
    if t == (2, 17, 0):
        return ("MEDIUM", "log4j-core %s - CVE-2021-44832, upgrade to >= 2.17.1" % v)
    if t >= (2, 15, 0):
        return ("HIGH", "log4j-core %s - CVE-2021-45046/CVE-2021-45105, upgrade to >= 2.17.1" % v)
    return ("HIGH", "log4j-core %s - Log4Shell CVE-2021-44228 (critical), upgrade to >= 2.17.1" % v)

def scan(z, label, depth, out):
    names = z.namelist()
    ends = lambda suffix: next((n for n in names if n.endswith(suffix)), None)
    jndi = ends(JNDI) is not None
    pom2 = ends(POM2)
    if pom2 or jndi or ends(CORE):
        out.append((label,) + log4j2(pomver(z, pom2) if pom2 else None, jndi))
    pom1 = ends(POM1)
    if (pom1 or ends(L1)) and not ends(RELOAD4J):
        v = (pomver(z, pom1) if pom1 else None) or "unknown version"
        out.append((label, "MEDIUM", "log4j 1.x (%s) - end of life since 2015 (CVE-2019-17571, CVE-2021-4104, CVE-2022-23302/23305/23307); migrate to log4j 2 or reload4j" % v))
    if depth >= MAX_DEPTH:
        return
    for info in z.infolist():
        if info.filename.lower().endswith((".jar", ".war", ".ear")) and info.file_size <= MAX_NESTED:
            try:
                with zipfile.ZipFile(io.BytesIO(z.read(info))) as nz:
                    scan(nz, label + "!/" + info.filename, depth + 1, out)
            except Exception:
                pass

scanned = 0
for line in sys.stdin:
    path = line.rstrip("\n")
    if not path:
        continue
    try:
        with zipfile.ZipFile(path) as z:
            scanned += 1
            out = []
            scan(z, path, 0, out)
            for row in out:
                print("%s\t%s\t%s" % (row[1], row[0], row[2]), flush=True)
    except Exception:
        continue
print("SCANNED\t%d\t-" % scanned)
PY
        timeout 1200 python3 -I "$WORK/log4j_scan.py" < "$WORK/jars" > "$WORK/log4j" 2>/dev/null
        n_scanned=$(awk -F'\t' '$1 == "SCANNED" {print $2}' "$WORK/log4j")
        echo "    Archives scanned: ${n_scanned:-0} of $n_jars"
        [[ -z $n_scanned ]] && info "Scan did not finish (timeout?) - results below may be incomplete."
        n_l4j=0
        while IFS=$'\t' read -r sev path detail; do
            [[ $sev == SCANNED || -z $sev ]] && continue
            n_l4j=$((n_l4j + 1))
            echo "$path $detail" | bl log4j
            case $sev in
                HIGH|MEDIUM) finding "Log4j ($sev): $path - $detail" ;;
                LOW)         echo "    [i] $path - $detail" ;;
                *)           echo "    ok  $path - $detail" ;;
            esac
        done < "$WORK/log4j"
        (( n_l4j )) || echo "    No Log4j found."
    else
        info "python3 not found - only file names checked (nested archives and shaded copies are missed)."
        names=$(grep -iE '/log4j-(core-2|1\.)[^/]*\.jar$' "$WORK/jars")
        if [[ -n $names ]]; then
            finding "Log4j archives found by name - check the versions (core >= 2.17.1; 1.x is end of life):"
            indent <<<"$names"
            echo "$names" | bl log4j
        else
            echo "    No log4j-core / log4j 1.x jars found by name."
        fi
    fi
elif [[ -n $PREV_BASELINE && -f $PREV_BASELINE ]]; then
    # Skipped (-j): keep the previous results so they do not show up as "removed"
    grep -E $'^log4j\t' "$PREV_BASELINE" >> "$BL_TMP"
fi

# ==============================================================================
#  10. CONTAINERS
# ==============================================================================
header "10. CONTAINERS"
containers_found=0
if have docker && docker info &>/dev/null; then
    containers_found=1
    echo "    Docker (all containers, incl. stopped):"
    docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null | sed 's/^/      /'
    docker ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null | bl docker
    if grep -qE '0\.0\.0\.0:|\[::\]:|:::' <<<"$(docker ps --format '{{.Ports}}' 2>/dev/null)"; then
        finding "Docker publishes container ports on all interfaces - these bypass UFW/firewalld."
    fi
fi
if have podman; then
    containers_found=1
    echo "    Podman (all containers, incl. stopped):"
    podman ps -a 2>/dev/null | sed 's/^/      /'
    podman ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null | bl podman
fi
(( containers_found )) || echo "    No container runtime found."

# ==============================================================================
#  11. SECURITY FEATURES
# ==============================================================================
header "11. SECURITY FEATURES"
MAC="none"
if have aa-status && aa-status --enabled 2>/dev/null; then
    MAC="AppArmor enabled ($(aa-status 2>/dev/null | awk '/profiles are in enforce mode/ {print $1}') profiles enforcing)"
elif have getenforce; then
    se=$(getenforce 2>/dev/null)
    MAC="SELinux $se"
    [[ $se == "Enforcing" ]] || MAC+=" (not enforcing)"
fi
echo "    AppArmor/SELinux  : $MAC"
[[ $MAC == "none" || $MAC == *"not enforcing"* ]] && finding "Neither AppArmor nor SELinux is enforcing."
echo "$MAC" | sed 's/([0-9]* profiles enforcing)//' | bl mac

echo "    Automatic updates : $AUTO_UPD"
[[ $AUTO_UPD == "off" ]] && finding "Automatic security updates are off."

ntp=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
echo "    Time synchronized : ${ntp:-unknown}"
[[ $ntp == "no" ]] && finding "System clock is not synchronized (log timestamps may be wrong)."

if systemctl is-active --quiet auditd 2>/dev/null; then
    auditd_st="running"
elif have auditctl; then
    auditd_st="installed, not running"
else
    auditd_st="not installed"
fi
echo "    auditd            : $auditd_st"
echo "$auditd_st" | bl auditd

if have pro; then
    # Reads only the local apt cache and Pro state (no network calls)
    pro_sec=$(timeout 30 pro security-status 2>/dev/null \
        | grep -E 'This machine (is|is NOT)|packages from|receiving security|esm-(infra|apps).*enabled')
    if [[ -n $pro_sec ]]; then
        echo "    Ubuntu Pro / ESM  :"
        sed 's/^/      /' <<<"$pro_sec"
        grep -q 'NOT receiving security patches' <<<"$pro_sec" \
            && finding "OS is no longer receiving standard security patches (LTS ended, ESM not enabled)."
    fi
fi

# ==============================================================================
#  SUMMARY AND CHANGES SINCE LAST RUN
# ==============================================================================
sort -u "$BL_TMP" > "$BASELINE"

change_info="Not compared (-n)"
if (( DO_DIFF )); then
    if [[ -n $PREV_BASELINE && -f $PREV_BASELINE ]]; then
        diff "$PREV_BASELINE" "$BASELINE" | grep -E '^[<>]' \
            | sed -e 's/^< /- REMOVED  /' -e 's/^> /+ ADDED    /' > "$CHANGES"
        n_changes=$(grep -c . "$CHANGES")
        if (( n_changes > 0 )); then
            change_info="$n_changes change(s) since $(basename "$PREV_BASELINE")"
        else
            echo "No changes." > "$CHANGES"
            change_info="No changes since $(basename "$PREV_BASELINE")"
        fi
    else
        change_info="First run for this host - nothing to compare with"
    fi
fi

header "CHANGES SINCE LAST RUN"
echo " $change_info"
if [[ -s $CHANGES ]] && ! grep -q '^No changes' "$CHANGES"; then
    head -n 80 "$CHANGES" | sed 's/^/   /'
    (( $(wc -l < "$CHANGES") > 80 )) && echo "   ... (full list in $CHANGES)"
fi

echo ""
echo "======================================================="
echo "       SUMMARY - SERVER AUDIT v${SCRIPT_VERSION}"
echo "======================================================="
echo " Host       : $HOST ($OS_NAME)"
echo " Findings   : ${#FINDINGS[@]}"
for i in "${!FINDINGS[@]}"; do
    printf '   %2d. %s\n' $((i + 1)) "${FINDINGS[$i]}"
done
echo "-------------------------------------------------------"
echo " Report     : $REPORT"
echo " Baseline   : $BASELINE"
[[ -f $CHANGES ]] && echo " Changes    : $CHANGES"
echo " (Files are root-only - they may contain secrets from crontabs/processes.)"
echo "======================================================="
