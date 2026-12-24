#!/usr/bin/env bash
# ==============================================================================
#  INCIDENT TRIAGE SCRIPT v1.3
#  Description: Read-only evidence collection and triage for a Linux server
#               suspected of being compromised (Debian/Ubuntu, RHEL family).
#
#  Notes:
#   - Order: tool integrity -> volatile data (processes, network, sessions)
#     -> accounts/SSH -> persistence -> file system -> logs -> containers.
#   - Stops nothing, changes no configuration and contacts no network.
#     (Only creates /run/sshd if missing, which 'sshd -T' needs.)
#   - Everything goes into one case folder plus a .tar.gz with SHA-256.
#     Prefer an external disk/USB (-o): writing to the suspect disk can
#     overwrite deleted evidence.
#   - If an attacker has root, system tools can lie. A clean result means
#     "nothing found", not "nothing there".
# ==============================================================================

SCRIPT_VERSION="1.3"
OUT_BASE="/root"
DAYS=7

usage() {
    cat <<EOF
Usage: sudo $0 [-o DIR] [-d DAYS] [-h]
  -o DIR    Where the case folder is written (default: $OUT_BASE)
            Use external media if possible, e.g. -o /mnt/usb
  -d DAYS   Look-back window for "recently changed" checks (default: $DAYS)
  -h        Show this help
EOF
}

while getopts ":o:d:h" opt; do
    case $opt in
        o) OUT_BASE="$OPTARG" ;;
        d) DAYS="$OPTARG" ;;
        h) usage; exit 0 ;;
        *) usage; exit 1 ;;
    esac
done
[[ $DAYS =~ ^[0-9]+$ && $DAYS -ge 1 ]] || { echo "-d must be a positive number."; exit 1; }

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
export LC_ALL=C

HOST=$(hostname -s 2>/dev/null || hostname)
TS=$(date +%Y%m%d_%H%M%S)
CASE_ID="ir_${HOST}_${TS}"
# Absolute path without '//' or '.', so the case folder can be excluded from find
if ! mkdir -p "$OUT_BASE" || ! OUT_BASE=$(readlink -f "$OUT_BASE"); then
    echo "Cannot create $OUT_BASE"
    exit 1
fi
CASE_DIR="$OUT_BASE/$CASE_ID"
if ! mkdir -p "$CASE_DIR"/{logs,histories}; then
    echo "Cannot create $CASE_DIR"
    exit 1
fi
PERM_NOTE=""
if ! chmod 700 "$CASE_DIR" 2>/dev/null; then
    # FAT32/exFAT (typical USB sticks) has no Unix permissions - continue anyway
    PERM_NOTE="Could not restrict permissions on $CASE_DIR (FAT/exFAT?). Keep the media under your control."
fi
NOW=$(date +%s)
SINCE=$(( NOW - DAYS * 86400 ))

# Temp files go next to the case folder (on the external media when -o is used),
# not to /tmp on the suspect disk. Removed at exit, never archived.
WORK="$OUT_BASE/.${CASE_ID}.work"
if ! mkdir -p "$WORK"; then
    echo "Cannot create $WORK"
    exit 1
fi
chmod 700 "$WORK" 2>/dev/null

# Keep the terminal on fd 3/4: logging is stopped before the archive is made,
# so tar never reads a log that is still being written
exec 3>&1 4>&2
exec > >(tee -a "$CASE_DIR/00_collection_log.txt") 2>&1
TEE_PID=$!
trap 'rm -rf "$WORK"; exec >&- 2>&-; wait "$TEE_PID" 2>/dev/null' EXIT

# ------------------------------------------------------------------------------
#  HELPERS
# ------------------------------------------------------------------------------
FINDINGS=()
info() { echo "[*] $*"; }
ok()   { echo "[+] $*"; }
# finding HIGH|MEDIUM|LOW "text"
finding() {
    echo "[!] [$1] $2"
    FINDINGS+=("$1|$2")
}
header() {
    echo ""
    echo "-------------------------------------------------------"
    echo "$*"
    echo "-------------------------------------------------------"
}
have() { command -v "$1" &>/dev/null; }

# collect FILE "command"  - output (and the command itself) appended to FILE
collect() {
    local file="$CASE_DIR/$1" cmd="$2"
    {
        echo "### $(date -u '+%F %T UTC')  \$ $cmd"
        timeout 600 bash -c "$cmd" 2>&1
        echo ""
    } >> "$file"
}

# dump_files FILE path...  - metadata and content (text <= 1 MB) of each file
dump_files() {
    local out="$CASE_DIR/$1" f
    shift
    for f in "$@"; do
        [[ -f $f || -L $f ]] || continue
        {
            echo "===== $f"
            stat -c '      owner=%U:%G mode=%a size=%s mtime=%y ctime=%z' "$f" 2>/dev/null
            [[ -L $f ]] && echo "      symlink -> $(readlink "$f")"
            if [[ ! -f $f ]]; then
                # Symlink to a FIFO, device or directory: never read it (could hang)
                echo "      (not a regular file)"
            elif [[ ! -s $f ]]; then
                echo "      (empty)"
            elif (( $(stat -Lc %s "$f") <= 1048576 )) && grep -Iq . "$f" 2>/dev/null; then
                cat "$f"
            else
                echo "      (binary or > 1 MB - sha256 $(sha256sum "$f" 2>/dev/null | cut -d' ' -f1))"
            fi
            echo ""
        } >> "$out"
    done
}

# is_recent FILE  - true if mtime OR ctime is inside the look-back window
# (ctime is checked too: it is much harder to fake than mtime)
is_recent() {
    local m c
    read -r m c < <(stat -c '%Y %Z' "$1" 2>/dev/null) || return 1
    (( m >= SINCE || c >= SINCE ))
}

# note_recent SEVERITY "Label" FILE  - remember a recently changed file. Judged by
# report_recent after the package verification: normal updates change these files too.
RECENT=()
note_recent() {
    is_recent "$3" && RECENT+=("$1|$2|$3")
}

# Programs that distribution packages install with SUID/SGID. dpkg cannot verify the
# file MODE, so an unmodified package file with a new SUID bit (e.g. bash) must still
# be reported: only the names below are treated as normal when they are unmodified.
SUID_EXPECTED_RE='^(su|su-rs|sudo|sudo\.ws|sudo-rs|sudoedit|passwd|chsh|chfn|gpasswd|newgrp|newuidmap|newgidmap|chage|expiry|mount|umount|crontab|at|ssh-agent|ssh-keysign|unix_chkpwd|unix2_chkpwd|pam_extrausers_chkpwd|pam_timestamp_check|dbus-daemon-launch-helper|pkexec|polkit-agent-helper-1|fusermount|fusermount3|ntfs-3g|mount\.nfs|mount\.cifs|snap-confine|wall|write|bsd-write|write\.ul|locate|plocate|mlocate|dotlockfile|postdrop|postqueue|exim4|utempter|screen|staprun|userhelper|usernetctl|grub2-set-bootflag|sg)$'

# report_recent  - findings for RECENT, except unmodified files from packages (one LOW line)
report_recent() {
    local entry sev label path n_ok=0
    local -A clean=()
    (( ${#RECENT[@]} )) || return 0
    if (( VERIFY_OK )); then
        while IFS= read -r path; do clean[$path]=1; done \
            < <(for entry in "${RECENT[@]}"; do echo "${entry#*|*|}"; done | unmodified_paths)
    fi
    : > "$CASE_DIR/07_recent_package_files.txt"
    for entry in "${RECENT[@]}"; do
        IFS='|' read -r sev label path <<<"$entry"
        if [[ -n ${clean[$path]:-} ]] \
           && { [[ $label != SUID* ]] || [[ ${path##*/} =~ $SUID_EXPECTED_RE ]]; }; then
            n_ok=$((n_ok + 1))
            echo "$label: $path" >> "$CASE_DIR/07_recent_package_files.txt"
        else
            finding "$sev" "$label changed in the last $DAYS days: $path"
        fi
    done
    (( n_ok )) && finding LOW "$n_ok recently changed file(s) match their package (normal after installation and updates) - see 07_recent_package_files.txt."
}

# Suspicious content in scripts, cron, units, shell startup files
SUSP_RE='curl|wget|base64 -d|base64 --decode|/dev/tcp|/dev/udp|\bnc\b|ncat|socat|python[0-9.]* -c|perl -e|bash -i|sh -i|/tmp/|/var/tmp/|/dev/shm/|chmod \+x|HISTFILE=/dev/null|unset HIST|HISTSIZE=0|history -c|LD_PRELOAD'

# scan_susp LABEL SEVERITY path...  - report lines matching SUSP_RE
scan_susp() {
    local label="$1" sev="$2" hits
    shift 2
    (( $# )) || return 0
    hits=$(grep -HnE "$SUSP_RE" "$@" 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#')
    if [[ -n $hits ]]; then
        finding "$sev" "$label: suspicious patterns (see 06_suspicious_patterns.txt)"
        { echo "== $label"; echo "$hits"; echo ""; } >> "$CASE_DIR/06_suspicious_patterns.txt"
    fi
}

FIND_PRUNE=( \( -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /snap
    -o -path /var/lib/docker -o -path /var/lib/containers -o -path "$CASE_DIR" -o -path "$WORK"
    -o -fstype nfs -o -fstype nfs4 -o -fstype cifs -o -fstype smb3
    -o -fstype fuse.sshfs -o -fstype squashfs -o -fstype proc -o -fstype sysfs \) -prune -o )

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

# unmodified_paths  - stdin: paths, stdout: the paths that belong to a package, have a known
# checksum, and are not mentioned in the package verification (07_package_verify.txt)
unmodified_paths() {
    local paths
    paths=$(sed '/^$/d' | sort -u)
    [[ -n $paths ]] || return 0
    # Every path mentioned: changed checksum, changed config file, missing (rpm: also mode/owner)
    sed -nE 's#^[^/]*(/.*)$#\1#p' "$CASE_DIR/07_package_verify.txt" | norm_path | sort -u > "$WORK/mismatch"
    case $FAMILY in
        debian)
            { cat /var/lib/dpkg/info/*.md5sums 2>/dev/null | sed -nE 's#^[0-9a-f]{32}  ?#/#p'
              dpkg-query -W -f='${Conffiles}\n' 2>/dev/null | sed -nE 's#^ (/.*) [0-9a-f]{32}$#\1#p'
            } | norm_path | sort -u > "$WORK/known" ;;
        rhel)
            comm -23 <(echo "$paths") <(unowned_paths <<<"$paths" | sort -u) | norm_path | sort -u > "$WORK/known" ;;
        *)  return 0 ;;
    esac
    comm -23 "$WORK/known" "$WORK/mismatch" > "$WORK/unmodified"
    paste <(norm_path <<<"$paths") <(echo "$paths") | sort -t$'\t' -k1,1 \
        | join -t$'\t' - "$WORK/unmodified" | cut -f2
}

# check_unowned SEVERITY LABEL path...  - finding for files no package owns
check_unowned() {
    local sev="$1" label="$2" list
    shift 2
    (( $# )) || return 0
    list=$(printf '%s\n' "$@" | unowned_paths)
    [[ -n $list ]] || return 0
    finding "$sev" "$label not owned by any package: $(echo "$list" | xargs)"
    { echo "== $label"; echo "$list"; echo ""; } >> "$CASE_DIR/06_unowned_files.txt"
}

# ------------------------------------------------------------------------------
#  ENVIRONMENT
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
echo "       INCIDENT TRIAGE SCRIPT v${SCRIPT_VERSION}"
echo "       Host        : $(hostname -f 2>/dev/null || hostname)"
echo "       OS          : $OS_NAME"
echo "       Started     : $(date '+%F %T %Z')  ($(date -u '+%F %T UTC'))"
echo "       Look-back   : $DAYS days (since $(date -d "@$SINCE" '+%F %T'))"
echo "       Case folder : $CASE_DIR"
echo "       Collected by: ${SUDO_USER:-root}"
echo "======================================================="

root_dev=$(df --output=source / 2>/dev/null | tail -n 1)
case_dev=$(df --output=source "$CASE_DIR" 2>/dev/null | tail -n 1)
if [[ -n $root_dev && $root_dev == "$case_dev" ]]; then
    info "Output is on the SAME disk as the system ($root_dev). External media (-o) is preferred."
fi

# ==============================================================================
#  0. TOOL HASHES (integrity is verified against packages in step 6)
# ==============================================================================
header "0. Hashing the system tools used by this script"
TOOLS=(ps ss netstat ip ls find stat lsof who w last lastb login loginctl wtmpdb lastlog2 lslogins
       sshd sudo su passwd crontab systemctl journalctl bpftool bash sh awk grep sed cat top kill)
TOOL_PATHS=()
for t in "${TOOLS[@]}"; do
    p=$(command -v "$t" 2>/dev/null) || continue
    [[ $p == /* ]] || continue
    TOOL_PATHS+=("$(readlink -f "$p")")
done
# OpenSSH 9.8+/10.0+ helper binaries live outside $PATH
for p in /usr/lib/openssh/sshd-session /usr/lib/openssh/sshd-auth \
         /usr/libexec/openssh/sshd-session /usr/libexec/openssh/sshd-auth; do
    [[ -f $p ]] && TOOL_PATHS+=("$(readlink -f "$p")")
done
printf '%s\n' "${TOOL_PATHS[@]}" | sort -u | xargs -d '\n' sha256sum > "$CASE_DIR/00_tool_hashes.txt" 2>&1
ok "Tool hashes written."

# ==============================================================================
#  1. SYSTEM
# ==============================================================================
header "1. System information"
for c in "date; date -u" "hostname -f" "uptime; uptime -s" "uname -a" "cat /etc/os-release" \
         "timedatectl 2>/dev/null" "cat /proc/cmdline" "df -hT" "findmnt -D 2>/dev/null || mount" \
         "journalctl --list-boots --no-pager 2>/dev/null | tail -n 20"; do
    collect 01_system.txt "$c"
done
ok "Done."

# ==============================================================================
#  2. PROCESSES (volatile)
# ==============================================================================
header "2. Processes"
collect 02_processes.txt "ps auxwwf"
collect 02_processes.txt "ps -eo pid,ppid,uid,user,lstart,etime,stat,args --sort=pid"
have lsof && collect 02_open_deleted_files.txt "lsof -nP +L1"
have lsof && collect 02_open_files.txt "lsof -nP"

PROC_FILE="$CASE_DIR/02_process_exe.txt"
printf '%-8s %-14s %-60s %s\n' PID USER EXE CWD > "$PROC_FILE"
for d in /proc/[0-9]*; do
    pid=${d##*/}
    exe=$(readlink "$d/exe" 2>/dev/null) || continue      # kernel threads have no exe
    cwd=$(readlink "$d/cwd" 2>/dev/null)
    user=$(stat -c %U "$d" 2>/dev/null)
    printf '%-8s %-14s %-60s %s\n' "$pid" "$user" "$exe" "$cwd" >> "$PROC_FILE"

    case $exe in
        /memfd:*)
            finding HIGH "Process $pid ($user) runs from memory only (memfd, fileless): $exe" ;;
        /tmp/*|/var/tmp/*|/dev/shm/*|/run/user/*|/dev/*)
            finding HIGH "Process $pid ($user) runs from a temp/unusual location: $exe" ;;
        /usr/*|/bin/*|/sbin/*|/lib*/*|/opt/*|/snap/*)
            [[ $exe == *" (deleted)" ]] && finding LOW "Process $pid ($user) runs a deleted binary: $exe (normal after updates until the service is restarted)" ;;
        *" (deleted)")
            finding HIGH "Process $pid ($user) runs a DELETED binary outside system dirs: $exe" ;;
    esac

    if tr '\0' '\n' < "$d/environ" 2>/dev/null | grep -q '^LD_PRELOAD='; then
        val=$(tr '\0' '\n' < "$d/environ" 2>/dev/null | grep '^LD_PRELOAD=' | head -n 1)
        finding HIGH "Process $pid ($user, $exe) has $val"
    fi
done

# Processes visible in /proc but hidden from ps (rootkit indicator)
ps_pids=$(ps -eo pid= | tr -d ' ' | sort -u)
proc_pids=$(for p in /proc/[0-9]*; do echo "${p##*/}"; done | sort -u)
for pid in $(comm -13 <(echo "$ps_pids") <(echo "$proc_pids")); do
    [[ -d /proc/$pid ]] || continue                      # ended meanwhile
    ps -p "$pid" &>/dev/null && continue                 # started meanwhile
    [[ -d /proc/$pid ]] || continue                      # ended while ps ran
    finding HIGH "PID $pid exists in /proc but is hidden from ps ($(tr '\0' ' ' < /proc/$pid/cmdline 2>/dev/null | cut -c1-120))"
done
ok "Done."

# ==============================================================================
#  3. NETWORK (volatile)
# ==============================================================================
header "3. Network"
for c in "ss -tanpe" "ss -uanpe" "ss -tulpn" "ss -w -anp" "ss -0 -anp" "ip -d addr" "ip route; ip -6 route" \
         "ip neigh" "cat /etc/resolv.conf" "cat /etc/hosts" "resolvectl status 2>/dev/null"; do
    collect 03_network.txt "$c"
done
collect 03_established.txt "ss -tnp state established"
have iptables-save  && collect 03_firewall.txt "iptables-save"
have ip6tables-save && collect 03_firewall.txt "ip6tables-save"
have nft            && collect 03_firewall.txt "nft list ruleset"
have ufw            && collect 03_firewall.txt "ufw status verbose"
have firewall-cmd   && collect 03_firewall.txt "firewall-cmd --list-all-zones"
have fail2ban-client && collect 03_firewall.txt "fail2ban-client status; for j in \$(fail2ban-client status | awk -F: '/Jail list/ {gsub(/[ \\t]/,\"\",\$2); gsub(/,/,\" \",\$2); print \$2}'); do fail2ban-client status \$j; done"

promisc=$(ip -o link 2>/dev/null | awk -F': ' '/PROMISC/ {print $2}' | xargs)
[[ -n $promisc ]] && finding MEDIUM "Interface(s) in promiscuous mode (packet capture?): $promisc"
ok "Done."

# ==============================================================================
#  4. SESSIONS AND ACCOUNTS
# ==============================================================================
header "4. Sessions and accounts"
for c in "who -a" "w"; do
    collect 04_sessions.txt "$c"
done
# Ubuntu 26.04+ and Debian 13+ removed utmp/last/lastb/lastlog in favour of logind, wtmpdb and lastlog2
have loginctl && collect 04_sessions.txt "loginctl list-sessions --no-pager"
have last     && collect 04_sessions.txt "last -Fwix 2>/dev/null | head -n 500"
have wtmpdb   && collect 04_sessions.txt "wtmpdb last 2>/dev/null | head -n 500"
have lastb    && collect 04_sessions.txt "lastb -Fwi 2>/dev/null | head -n 500"
have lastlog  && collect 04_sessions.txt "lastlog 2>/dev/null | grep -v 'Never logged in'"
have lastlog2 && collect 04_sessions.txt "lastlog2 2>/dev/null"
have lslogins && collect 04_sessions.txt "lslogins -L 2>/dev/null; echo ''; lslogins --failed 2>/dev/null"
collect 04_accounts.txt "cat /etc/passwd"
collect 04_accounts.txt "cat /etc/group"
collect 04_accounts.txt "stat -c '%y  (ctime %z)  %n' /etc/passwd /etc/shadow /etc/group /etc/gshadow /etc/sudoers /etc/sudoers-rs /etc/sudoers.d/* 2>/dev/null"
dump_files 04_sudoers.txt /etc/sudoers /etc/sudoers-rs /etc/sudoers.d/*

extra_uid0=$(awk -F: '$3 == 0 && $1 != "root" {print $1}' /etc/passwd | xargs)
[[ -n $extra_uid0 ]] && finding HIGH "Accounts other than root with UID 0: $extra_uid0"

# Password metadata only (no hashes are copied)
today=$(( NOW / 86400 ))
recent_pw=()
SHADOW_OUT="$CASE_DIR/04_password_status.txt"
printf '%-20s %-12s %s\n' USER STATUS LAST_CHANGED > "$SHADOW_OUT"
while IFS=: read -r u h last _; do
    if [[ -z $h ]]; then st="EMPTY"
    elif [[ $h == [\!\*]* ]]; then st="locked/none"
    else st="password"; fi
    if [[ $last =~ ^[0-9]+$ && $last -gt 0 ]]; then
        lc=$(date -u -d "@$(( last * 86400 ))" +%F)
        (( last >= today - DAYS )) && recent_pw+=("$u")
    else
        lc="-"
    fi
    printf '%-20s %-12s %s\n' "$u" "$st" "$lc" >> "$SHADOW_OUT"
    [[ $st == "EMPTY" ]] && finding HIGH "Account '$u' has an EMPTY password."
done < /etc/shadow
(( ${#recent_pw[@]} )) && finding MEDIUM "Accounts created or password changed in the last $DAYS days: ${recent_pw[*]}"

# System accounts (UID 1-999) with both a shell and a password
while IFS=: read -r u _ uid _ _ _ sh; do
    (( uid >= 1 && uid < 1000 )) || continue
    [[ $sh =~ (nologin|false|sync|shutdown|halt)$ ]] && continue
    h=$(awk -F: -v u="$u" '$1 == u {print $2}' /etc/shadow)
    [[ -n $h && $h != [\!\*]* ]] && finding MEDIUM "System account '$u' (uid $uid) has a login shell AND a password."
done < /etc/passwd

for f in /etc/passwd /etc/shadow /etc/group /etc/sudoers /etc/sudoers-rs /etc/sudoers.d/*; do
    [[ -e $f ]] || continue
    if [[ $f == /etc/sudoers* ]]; then
        note_recent MEDIUM "sudo configuration" "$f"
    else
        is_recent "$f" && finding MEDIUM "$f changed in the last $DAYS days."
    fi
done
ok "Done."

# ==============================================================================
#  5. SSH
# ==============================================================================
header "5. SSH"
if have sshd; then
    [[ -d /run/sshd ]] || mkdir -p /run/sshd 2>/dev/null
    collect 05_ssh.txt "sshd -T"
fi
collect 05_ssh.txt "ls -la --time-style=full-iso /etc/ssh /etc/ssh/sshd_config.d 2>/dev/null"
dump_files 05_ssh.txt /etc/ssh/sshd_config /etc/ssh/sshd_config.d/* /etc/ssh/sshrc

AKF=$(sshd -T 2>/dev/null | awk '$1 == "authorizedkeysfile" {$1 = ""; print}')
AKF=${AKF:-.ssh/authorized_keys .ssh/authorized_keys2}
akc=$(sshd -T 2>/dev/null | awk '$1 == "authorizedkeyscommand" {print $2}')
[[ -n $akc && $akc != "none" ]] && finding MEDIUM "sshd uses AuthorizedKeysCommand ($akc) - keys can come from outside authorized_keys."
[[ -e /etc/ssh/sshrc ]] && finding MEDIUM "/etc/ssh/sshrc exists (runs on every SSH login) - review it."

KEY_OUT="$CASE_DIR/05_authorized_keys.txt"
: > "$KEY_OUT"
seen=" "
while IFS=: read -r user _ _ _ _ home _; do
    [[ -n $home && -d $home ]] || continue
    [[ -e $home/.ssh/rc ]] && finding MEDIUM "$home/.ssh/rc exists (runs on every SSH login for $user)."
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
            [[ -f $f && $seen != *" $f "* ]] || continue
            seen+="$f "
            {
                echo "===== $user: $f"
                stat -c '      owner=%U mode=%a mtime=%y ctime=%z' "$f"
                echo "      Fingerprints:"
                ssh-keygen -lf "$f" 2>/dev/null | sed 's/^/        /'
                echo "      Content:"
                sed 's/^/        /' "$f"
                echo ""
            } >> "$KEY_OUT"
            is_recent "$f" && finding MEDIUM "authorized_keys for '$user' changed in the last $DAYS days ($f)."
        done
    done
done < <(getent passwd)
ok "Done."

# ==============================================================================
#  6. PERSISTENCE
# ==============================================================================
header "6. Persistence mechanisms"

# --- Cron and at ---
CRON_FILES=(/etc/crontab /etc/anacrontab /etc/cron.d/* /etc/cron.hourly/* /etc/cron.daily/*
            /etc/cron.weekly/* /etc/cron.monthly/*)
USER_CRON=()
for f in /var/spool/cron/crontabs/* /var/spool/cron/*; do [[ -f $f ]] && USER_CRON+=("$f"); done
dump_files 06_cron.txt "${CRON_FILES[@]}" "${USER_CRON[@]}"
have atq && collect 06_cron.txt "atq"
dump_files 06_cron.txt /var/spool/cron/atjobs/* /var/spool/at/*
PERIODIC_CRON=(/etc/cron.hourly/* /etc/cron.daily/* /etc/cron.weekly/* /etc/cron.monthly/*)
scan_susp "Cron" MEDIUM /etc/crontab /etc/anacrontab /etc/cron.d/* "${USER_CRON[@]}" "${PERIODIC_CRON[@]}"
for f in /etc/crontab /etc/anacrontab /etc/cron.d/* "${USER_CRON[@]}" "${PERIODIC_CRON[@]}"; do
    note_recent MEDIUM "Cron file" "$f"
done
check_unowned MEDIUM "Cron files" /etc/cron.d/* "${PERIODIC_CRON[@]}"

# --- systemd ---
collect 06_systemd.txt "systemctl list-unit-files --no-pager"
collect 06_systemd.txt "systemctl list-units --all --no-pager --plain"
collect 06_systemd.txt "systemctl list-timers --all --no-pager"
collect 06_systemd_execstart.txt "systemctl list-units --type=service --all --no-legend --plain | awk '{print \$1}' | xargs -r systemctl show -p Id -p FragmentPath -p ExecStart --no-pager"
collect 06_systemd.txt "ls -la /var/lib/systemd/linger 2>/dev/null"

declare -A seen_dir=()
ADMIN_UNITS=() VENDOR_UNITS=()
for dir in /etc/systemd/system /run/systemd/system /usr/local/lib/systemd/system /etc/systemd/user \
           /lib/systemd/system /usr/lib/systemd/system /usr/lib/systemd/user; do
    [[ -d $dir ]] || continue
    real=$(readlink -f "$dir")
    [[ -n ${seen_dir[$real]:-} ]] && continue
    seen_dir[$real]=1
    while IFS= read -r f; do
        case $real in
            /usr/lib/*|/lib/*) VENDOR_UNITS+=("$f") ;;
            *)                 ADMIN_UNITS+=("$f") ;;
        esac
    # Drop-ins (<unit>.d/*.conf) too: 'ExecStartPost=' in an override is a common backdoor
    done < <(find "$real" -maxdepth 2 -type f \( -name '*.service' -o -name '*.timer' -o -name '*.socket' -o -name '*.path' \
                  -o -path '*.d/*.conf' \) 2>/dev/null)
done
while IFS=: read -r _ _ uid _ _ home _; do
    (( uid == 0 || uid >= 1000 )) || continue
    for f in "$home"/.config/systemd/user/*.{service,timer,socket,path} "$home"/.config/systemd/user/*.d/*.conf; do
        ADMIN_UNITS+=("$f")
    done
done < /etc/passwd

dump_files 06_systemd_admin_units.txt "${ADMIN_UNITS[@]}"
scan_susp "systemd units (admin/user)" HIGH "${ADMIN_UNITS[@]}"
check_unowned MEDIUM "systemd units in vendor directories" "${VENDOR_UNITS[@]}"
for f in "${ADMIN_UNITS[@]}" "${VENDOR_UNITS[@]}"; do
    note_recent MEDIUM "systemd unit" "$f"
done
gens=$(find /etc/systemd/system-generators /usr/local/lib/systemd/system-generators /etc/systemd/user-generators -type f -printf '%p ' 2>/dev/null)
gens=${gens% }
[[ -n $gens ]] && finding MEDIUM "Custom systemd generators exist (run at every boot): $gens"

# --- SysV init and rc.local ---
dump_files 06_init.txt /etc/rc.local /etc/rc.d/rc.local
if grep -qvE '^[[:space:]]*(#|$|exit 0)' /etc/rc.local /etc/rc.d/rc.local 2>/dev/null; then
    finding LOW "rc.local contains commands - review 06_init.txt."
fi
check_unowned MEDIUM "Init scripts in /etc/init.d" /etc/init.d/*

# --- Shell startup files ---
SHELL_FILES=(/etc/profile /etc/profile.d/* /etc/bash.bashrc /etc/bashrc /etc/environment /etc/zsh/* /etc/zshrc)
USER_SHELL_FILES=()
while IFS=: read -r _ _ uid _ _ home _; do
    (( uid == 0 || uid >= 1000 )) || continue
    for n in .bashrc .bash_profile .bash_login .profile .bash_logout .zshrc .zprofile .zshenv; do
        [[ -f $home/$n ]] && USER_SHELL_FILES+=("$home/$n")
    done
done < /etc/passwd
dump_files 06_shell_startup.txt "${SHELL_FILES[@]}" "${USER_SHELL_FILES[@]}"
scan_susp "Shell startup files" MEDIUM "${SHELL_FILES[@]}" "${USER_SHELL_FILES[@]}"
for f in "${SHELL_FILES[@]}"; do
    note_recent MEDIUM "System shell startup file" "$f"
done
for f in "${USER_SHELL_FILES[@]}"; do
    is_recent "$f" && finding LOW "User shell startup file changed in the last $DAYS days: $f"
done

# --- Dynamic linker preload ---
dump_files 06_ld_preload.txt /etc/ld.so.preload /etc/ld.so.conf /etc/ld.so.conf.d/*
if [[ -s /etc/ld.so.preload ]]; then
    finding HIGH "/etc/ld.so.preload is in use (classic userland rootkit technique): $(xargs < /etc/ld.so.preload)"
fi

# --- PAM ---
dump_files 06_pam.txt /etc/pam.d/*
PAM_MODS=()
while IFS= read -r f; do PAM_MODS+=("$f"); done < <(find /lib/security /lib64/security /usr/lib/security /usr/lib64/security \
    /lib/*/security /usr/lib/*/security -maxdepth 1 -type f -name '*.so' -exec readlink -f {} + 2>/dev/null \
    | sort -u)     # /lib and /usr/lib are the same on merged-/usr
check_unowned HIGH "PAM modules" "${PAM_MODS[@]}"
for f in /etc/pam.d/*; do
    note_recent MEDIUM "PAM config" "$f"
done

# --- Kernel modules and eBPF ---
collect 06_kernel_modules.txt "lsmod"
collect 06_kernel_modules.txt "cat /proc/sys/kernel/tainted"
if have bpftool; then
    collect 06_kernel_modules.txt "bpftool prog show"
    collect 06_kernel_modules.txt "bpftool map show"
fi
MOD_FILES=()
if have modinfo; then
    for m in $(lsmod | awk 'NR > 1 {print $1}'); do
        fn=$(modinfo -F filename "$m" 2>/dev/null)
        echo "$m  $fn" >> "$CASE_DIR/06_kernel_modules.txt"
        [[ $fn == /* && -f $fn ]] && MOD_FILES+=("$fn")
    done
fi
check_unowned MEDIUM "Loaded kernel modules (DKMS/vendor drivers are also unowned)" "${MOD_FILES[@]}"
dump_files 06_kernel_modules.txt /etc/modules /etc/modules-load.d/* /etc/modprobe.d/*
mod_install=$(grep -hE '^[[:space:]]*install[[:space:]]' /etc/modprobe.d/* /dev/null 2>/dev/null | grep -vE '/bin/(true|false)|/usr/bin/(true|false)')
[[ -n $mod_install ]] && finding MEDIUM "modprobe 'install' rules that run commands: $(echo "$mod_install" | head -n 3 | xargs)"

# --- Polkit (privilege rules, e.g. for run0/systemd) ---
POLKIT_FILES=(/etc/polkit-1/rules.d/* /etc/polkit-1/localauthority/*/*)
dump_files 06_other_hooks.txt "${POLKIT_FILES[@]}"
check_unowned MEDIUM "Polkit rules" "${POLKIT_FILES[@]}"
for f in "${POLKIT_FILES[@]}"; do
    [[ -f $f ]] && note_recent MEDIUM "Polkit rule" "$f"
done

# --- Other hooks: udev, motd, package manager, sudo-free autostart ---
dump_files 06_other_hooks.txt /etc/udev/rules.d/* /etc/update-motd.d/* /etc/xdg/autostart/*
collect 06_other_hooks.txt "grep -Hn 'Invoke' /etc/apt/apt.conf.d/* 2>/dev/null"
dump_files 06_other_hooks.txt /etc/dnf/plugins/post-transaction-actions.d/* /etc/yum/post-actions/*
scan_susp "udev/motd/package hooks" MEDIUM /etc/udev/rules.d/* /etc/update-motd.d/* /etc/apt/apt.conf.d/*
check_unowned MEDIUM "motd scripts" /etc/update-motd.d/*
check_unowned LOW "Autostart entries" /etc/xdg/autostart/*
ok "Done."

# ==============================================================================
#  7. FILE SYSTEM
# ==============================================================================
header "7. File system"

# --- Package integrity (also checks the tools hashed in step 0) ---
info "Verifying installed packages - this can take several minutes..."
VERIFY_OK=0
case $FAMILY in
    debian) timeout 1800 dpkg --verify > "$CASE_DIR/07_package_verify.txt" 2>&1; verify_rc=$? ;;
    rhel)   timeout 3600 rpm -Va      > "$CASE_DIR/07_package_verify.txt" 2>&1; verify_rc=$? ;;
    *)      verify_rc=127 ;;
esac
# Both exit with 1 or more when files differ; these codes mean timeout, killed or not found
case $verify_rc in 124|125|126|127|137|143) ;; *) VERIFY_OK=1 ;; esac
(( VERIFY_OK )) || info "Package verification did not finish - recently changed files are not compared with packages."
if [[ -s $CASE_DIR/07_package_verify.txt ]]; then
    # Path = rest of the line after the flags and the optional attribute letter (paths may contain spaces)
    changed_bins=$(awk 'substr($1, 3, 1) == "5" { p = $0; sub(/^[^[:space:]]+[[:space:]]+/, "", p); a = ""
                        if (p ~ /^[a-z][[:space:]]+\//) { a = substr(p, 1, 1); sub(/^[a-z][[:space:]]+/, "", p) }
                        if (a != "c") print p }' "$CASE_DIR/07_package_verify.txt" | sort -u)
    if [[ -n $changed_bins ]]; then
        sys_changed=$(grep -E '^/(usr/)?(s?bin|lib[0-9x]*)/' <<<"$changed_bins")
        other_changed=$(grep -vE '^/(usr/)?(s?bin|lib[0-9x]*)/' <<<"$changed_bins")
        [[ -n $sys_changed ]]   && finding HIGH   "Package binaries/libraries differ from the package: $(echo "$sys_changed" | head -n 15 | xargs)"
        [[ -n $other_changed ]] && finding MEDIUM "Other package files differ from the package: $(echo "$other_changed" | head -n 15 | xargs)"
        for t in "${TOOL_PATHS[@]}"; do
            n=$(norm_path <<<"$t")
            if norm_path <<<"$changed_bins" | grep -qxF "$n"; then
                finding HIGH "System tool $t is MODIFIED - output from it in this collection may be unreliable."
            fi
        done
    fi
fi

# --- Unowned regular files in binary directories ---
BIN_FILES=()
while IFS= read -r f; do BIN_FILES+=("$f"); done < <(find /usr/bin /usr/sbin /bin /sbin -maxdepth 1 -type f 2>/dev/null | sort -u)
check_unowned MEDIUM "Files in /usr/bin, /usr/sbin" "${BIN_FILES[@]}"

# --- SUID/SGID and capabilities ---
info "Searching for SUID/SGID files and file capabilities..."
timeout 1200 find / "${FIND_PRUNE[@]}" -type f \( -perm -4000 -o -perm -2000 \) -printf '%TY-%Tm-%Td %TH:%TM  %u:%g %m  %p\n' 2>/dev/null \
    | sort -k5 > "$CASE_DIR/07_suid_sgid.txt"
# Strip the 4 leading fields (date time owner mode) - the path may contain spaces
mapfile -t SUID_FILES < <(sed -E 's/^([^ ]+ +){4}//' "$CASE_DIR/07_suid_sgid.txt")
check_unowned HIGH "SUID/SGID files" "${SUID_FILES[@]}"
for f in "${SUID_FILES[@]}"; do
    note_recent HIGH "SUID/SGID file" "$f"
done
report_recent
if have getcap; then
    timeout 1200 find / "${FIND_PRUNE[@]}" -type f -perm /111 -print0 2>/dev/null \
        | xargs -0 -r getcap 2>/dev/null > "$CASE_DIR/07_capabilities.txt"
    # "path cap_a=ep cap_b+p" (new getcap, one or more clauses) or "path = cap+ep" (old);
    # the path may contain spaces
    mapfile -t CAP_FILES < <(sed -E 's/( =)?( [a-z0-9_,]+[-+=][a-z]*)+$//' "$CASE_DIR/07_capabilities.txt")
    check_unowned HIGH "Files with capabilities" "${CAP_FILES[@]}"
fi

# --- Temp directories and /dev ---
collect 07_temp_dirs.txt "ls -laR --time-style=full-iso /tmp /var/tmp /dev/shm 2>/dev/null | head -n 3000"
while IFS= read -r f; do
    if [[ $(head -c 4 "$f" 2>/dev/null | tr -d '\0') == $'\x7fELF' ]]; then
        finding HIGH "ELF executable in a temp directory: $f"
    else
        finding LOW "Executable script in a temp directory: $f"
    fi
done < <(find /tmp /var/tmp /dev/shm -xdev -type f -perm /111 2>/dev/null)
hidden=$(find /tmp /var/tmp /dev/shm -xdev -name '.*' ! -name '.X11-unix' ! -name '.ICE-unix' ! -name '.font-unix' \
         ! -name '.XIM-unix' ! -name '.Test-unix' ! -name '.X*-lock' 2>/dev/null | head -n 20 | xargs)
[[ -n $hidden ]] && finding MEDIUM "Hidden files/directories in temp directories: $hidden"
odd_names=$(find / "${FIND_PRUNE[@]}" \( -name '...' -o -name '.. ' -o -name ' ' \) -print 2>/dev/null | head -n 20 | xargs)
[[ -n $odd_names ]] && finding HIGH "Deceptively named files/directories ('...', '.. ', ' '): $odd_names"
dev_files=$(find /dev -path /dev/shm -prune -o -path /dev/mqueue -prune -o -type f -print 2>/dev/null | head -n 20 | xargs)
[[ -n $dev_files ]] && finding HIGH "Regular files in /dev (rootkits hide data there): $dev_files"

# --- Recently changed files in system locations ---
info "Listing files changed in the last $DAYS days in system locations..."
# /bin, /sbin, /lib are symlinks on merged-/usr systems and skipped below; real dirs elsewhere
RECENT_DIRS=(/etc /bin /sbin /lib /lib64 /usr/bin /usr/sbin /usr/lib /usr/local /boot /root /opt /var/spool/cron /var/www /srv)
existing=()
for d in "${RECENT_DIRS[@]}"; do [[ -d $d && ! -L $d ]] && existing+=("$d"); done
timeout 1200 find "${existing[@]}" "${FIND_PRUNE[@]}" -type f \( -newermt "@$SINCE" -o -newerct "@$SINCE" \) \
    -printf '%TY-%Tm-%Td %TH:%TM  ctime %CY-%Cm-%Cd %CH:%CM  %u:%g %m %10s  %p\n' 2>/dev/null \
    | sort > "$CASE_DIR/07_recently_changed.txt"
info "$(wc -l < "$CASE_DIR/07_recently_changed.txt") recently changed files listed (07_recently_changed.txt)."
# Strip the 8 leading fields (mtime, 'ctime', ctime, owner, mode, size) - the path may contain spaces
mapfile -t RECENT_BINS < <(sed -E 's/^([^ ]+ +){8}//' "$CASE_DIR/07_recently_changed.txt" \
    | grep -E '^/(usr/)?(s?bin|local/s?bin)/')
check_unowned HIGH "Recently changed binaries" "${RECENT_BINS[@]}"

# --- Web shells ---
WEB_DIRS=()
for d in /var/www /srv /usr/share/nginx/html; do [[ -d $d ]] && WEB_DIRS+=("$d"); done
if (( ${#WEB_DIRS[@]} )); then
    info "Scanning web roots for web shells..."
    webshells=$(timeout 900 grep -rlIE --include='*.php*' --include='*.phtml' --include='*.jsp' --include='*.asp*' \
        'eval[[:space:]]*\([[:space:]]*(base64_decode|gzinflate|gzuncompress|str_rot13)|(system|passthru|shell_exec|exec|popen|proc_open)[[:space:]]*\([[:space:]]*\$_(GET|POST|REQUEST|COOKIE)|assert[[:space:]]*\([[:space:]]*\$_' \
        "${WEB_DIRS[@]}" 2>/dev/null | head -n 50)
    if [[ -n $webshells ]]; then
        finding HIGH "Possible web shells: $(echo "$webshells" | xargs)"
        echo "$webshells" > "$CASE_DIR/07_webshells.txt"
    fi
    find "${WEB_DIRS[@]}" -type f \( -newermt "@$SINCE" -o -newerct "@$SINCE" \) \
        \( -name '*.php*' -o -name '*.phtml' -o -name '*.jsp' -o -name '*.asp*' \) 2>/dev/null \
        > "$CASE_DIR/07_web_recent_scripts.txt"
    n_web=$(grep -c . "$CASE_DIR/07_web_recent_scripts.txt")
    (( n_web > 0 )) && finding MEDIUM "$n_web web script(s) changed in the last $DAYS days (07_web_recent_scripts.txt)."
fi
ok "Done."

# ==============================================================================
#  8. LOGS AND HISTORY
# ==============================================================================
header "8. Logs and shell history"

for f in /var/log/auth.log* /var/log/secure* /var/log/syslog* /var/log/messages* /var/log/wtmp* \
         /var/log/btmp* /var/log/audit/audit.log* /var/log/fail2ban.log* \
         /var/lib/wtmpdb/wtmp.db* /var/lib/lastlog/lastlog2.db*; do
    [[ -f $f ]] || continue
    (( $(stat -c %s "$f") <= 209715200 )) || { info "Skipping $f (> 200 MB)."; continue; }
    mkdir -p "$CASE_DIR/logs$(dirname "$f")"
    cp -a "$f" "$CASE_DIR/logs$f"
done
if have journalctl; then
    journalctl --since "@$SINCE" -o short-iso-precise --no-pager 2>/dev/null | gzip > "$CASE_DIR/logs/journal_last_${DAYS}d.txt.gz"
fi

# Login summaries - use auth.log/secure if present, otherwise the journal
auth_files=(/var/log/auth.log* /var/log/secure*)
if (( ${#auth_files[@]} )); then
    AUTH_SRC="files: ${auth_files[*]}"
    zcat -f "${auth_files[@]}" 2>/dev/null > "$WORK/auth"
else
    AUTH_SRC="journal (last $DAYS days)"
    journalctl --since "@$SINCE" --no-pager -o short-iso 2>/dev/null \
        | grep -E 'sshd|sudo|su\[|su:|login' > "$WORK/auth"
fi
{
    echo "Source: $AUTH_SRC"
    echo ""
    echo "== Successful SSH logins (count user ip method)"
    sed -nE 's/.*Accepted ([^ ]+) for ([^ ]+) from ([^ ]+).*/\2 \3 \1/p' "$WORK/auth" | sort | uniq -c | sort -rn
    echo ""
    echo "== Top 30 IPs with failed SSH logins"
    sed -nE 's/.*Failed [^ ]+ for (invalid user )?[^ ]+ from ([^ ]+).*/\2/p' "$WORK/auth" | sort | uniq -c | sort -rn | head -n 30
    echo ""
    echo "== sudo commands"
    grep -E 'sudo(\[[0-9]+\])?:.*COMMAND=' "$WORK/auth" | tail -n 500
} > "$CASE_DIR/08_login_summary.txt"

# Successful login from an IP that also had many failures
fail_ips=$(sed -nE 's/.*Failed [^ ]+ for (invalid user )?[^ ]+ from ([^ ]+).*/\2/p' "$WORK/auth" | sort | uniq -c | awk '$1 >= 5 {print $2}' | sort -u)
ok_ips=$(sed -nE 's/.*Accepted [^ ]+ for [^ ]+ from ([^ ]+).*/\1/p' "$WORK/auth" | sort -u)
both=$(comm -12 <(echo "$fail_ips") <(echo "$ok_ips") | xargs)
[[ -n $both ]] && finding HIGH "Successful SSH login from IP(s) that also had 5+ failed attempts (brute force success?): $both"

# Signs of log tampering
for f in /var/log/auth.log /var/log/secure /var/log/wtmp; do
    [[ -e $f && ! -s $f ]] && finding MEDIUM "$f exists but is EMPTY (cleared log?)."
done
# On Ubuntu 26.04+ / Debian 13+, 'last' may come from wtmpdb which does not read legacy /var/log/wtmp
if [[ -e /var/log/wtmp ]] && have last && ! have wtmpdb && ! last -n 1 &>/dev/null; then
    finding LOW "/var/log/wtmp could not be read by 'last'."
fi

# Shell and tool history files
while IFS=: read -r user _ uid _ _ home _; do
    (( uid == 0 || uid >= 1000 )) || continue
    [[ -d $home ]] || continue
    for n in .bash_history .zsh_history .sh_history .ash_history .python_history .mysql_history .psql_history .lesshst .viminfo; do
        f="$home/$n"
        [[ -e $f || -L $f ]] || continue
        if [[ -L $f ]]; then
            tgt=$(readlink "$f")
            [[ $tgt == "/dev/null" ]] && finding HIGH "$f is a symlink to /dev/null (history deliberately disabled)."
            echo "$f -> $tgt" >> "$CASE_DIR/histories/_symlinks.txt"
            continue
        fi
        [[ -f $f ]] || continue                          # skip directories, FIFOs, devices
        cp -a "$f" "$CASE_DIR/histories/${user}${n}"
        [[ $uid == 0 && $n == ".bash_history" && ! -s $f ]] && finding LOW "root's .bash_history is empty."
    done
done < /etc/passwd
ok "Done."

# ==============================================================================
#  9. CONTAINERS
# ==============================================================================
header "9. Containers"
if have docker && docker info &>/dev/null; then
    collect 09_containers.txt "docker ps -a --no-trunc"
    collect 09_containers.txt "docker images --digests"
    collect 09_containers.txt "docker ps -aq | xargs -r docker inspect --format '{{.Name}} image={{.Config.Image}} privileged={{.HostConfig.Privileged}} net={{.HostConfig.NetworkMode}} pid={{.HostConfig.PidMode}} mounts={{range .Mounts}}{{.Source}}:{{.Destination}} {{end}}'"
    priv=$(docker ps -q | xargs -r docker inspect --format '{{.Name}} {{.HostConfig.Privileged}}' 2>/dev/null | awk '$2 == "true" {print $1}' | xargs)
    [[ -n $priv ]] && finding LOW "Privileged containers running (full host access if compromised): $priv"
fi
have podman && collect 09_containers.txt "podman ps -a --no-trunc"
ok "Done."

# ==============================================================================
#  FINDINGS, HASHES AND ARCHIVE
# ==============================================================================
FIND_FILE="$CASE_DIR/00_FINDINGS.txt"
n_high=0 n_med=0 n_low=0
{
    echo "INCIDENT TRIAGE v${SCRIPT_VERSION} - $HOST - $(date '+%F %T %Z')"
    echo "Look-back window: $DAYS days.  Findings are leads to investigate, not proof."
    echo ""
    for sev in HIGH MEDIUM LOW; do
        for f in "${FINDINGS[@]}"; do
            [[ ${f%%|*} == "$sev" ]] && echo "[$sev] ${f#*|}"
        done
    done
} > "$FIND_FILE"
for f in "${FINDINGS[@]}"; do
    case ${f%%|*} in HIGH) ((n_high++)) ;; MEDIUM) ((n_med++)) ;; LOW) ((n_low++)) ;; esac
done

info "Hashing collected files..."
( cd "$CASE_DIR" && find . -type f ! -name SHA256SUMS ! -name 00_collection_log.txt -print0 \
    | sort -z | xargs -0 sha256sum > SHA256SUMS )

echo ""
echo "======================================================="
echo "       SUMMARY - INCIDENT TRIAGE v${SCRIPT_VERSION}"
echo "======================================================="
echo " Host           : $HOST ($OS_NAME)"
echo " Findings       : HIGH $n_high   MEDIUM $n_med   LOW $n_low"
echo "-------------------------------------------------------"
grep '^\[' "$FIND_FILE" | head -n 60 | cut -c1-220 | sed 's/^/ /'
(( ${#FINDINGS[@]} > 60 )) && echo " ... (all findings in $FIND_FILE)"
(( ${#FINDINGS[@]} == 0 )) && echo " No findings. (If root was compromised, tools may hide things.)"
[[ -n $PERM_NOTE ]] && echo " Note           : $PERM_NOTE"
echo "======================================================="
echo " NEXT STEPS"
echo "  1. Copy the archive OFF this server and verify the SHA-256."
echo "  2. Do NOT reboot or shut down unless needed to stop damage:"
echo "     memory evidence is lost. Isolate the network at the switch,"
echo "     hypervisor or cloud security group instead."
echo "  3. With HIGH findings: capture memory (e.g. AVML/LiME) and a disk"
echo "     image before cleaning, and involve your security team."
echo "  4. Change passwords and keys from a CLEAN machine, not this one."
echo "  5. A confirmed compromise is safest handled by rebuilding the server."
echo "======================================================="

# Stop logging: the collection log is now complete and does not change while tar reads it
exec 1>&3 2>&4
wait "$TEE_PID" 2>/dev/null

ARCHIVE="$OUT_BASE/$CASE_ID.tar.gz"
if tar -czf "$ARCHIVE" -C "$OUT_BASE" "$CASE_ID"; then
    # File name only (no path), so 'sha256sum -c' works after the archive is copied elsewhere
    ( cd "$OUT_BASE" && sha256sum "$CASE_ID.tar.gz" > "$CASE_ID.tar.gz.sha256" )
    echo " Case folder    : $CASE_DIR"
    echo " Archive        : $ARCHIVE"
    echo " SHA-256        : $(cut -d' ' -f1 "$ARCHIVE.sha256")"
    echo " Verify copy    : sha256sum -c $CASE_ID.tar.gz.sha256   (in the folder holding both files)"
else
    echo " Case folder    : $CASE_DIR  (archive could not be created - see the tar error above)"
fi
echo "======================================================="
