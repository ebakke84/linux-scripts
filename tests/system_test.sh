#!/usr/bin/env bash
# System test: runs the scripts for real and checks the result.
#
# WARNING: changes the system (users, SSH, firewall, packages). Only for a throwaway
# container or VM that runs systemd. Started by tests/run_in_docker.sh.
set -uo pipefail
[[ ${I_KNOW_THIS_IS_A_TEST_SYSTEM:-} == yes ]] || { echo "Refusing to run: read the comment at the top."; exit 1; }
cd "$(dirname "$0")/.." || exit 1
export LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive
. /etc/os-release
T=$(mktemp -d); FAILED=0
pass() { echo "  ok    $*"; }
fail() { echo "  FAIL  $*"; FAILED=$((FAILED + 1)); }
t()    { local name=$1; shift; if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi; }
tn()   { local name=$1; shift; if "$@" >/dev/null 2>&1; then fail "$name"; else pass "$name"; fi; }
show() { sed 's/^/        | /' "$1" | tail -n "${2:-40}"; }

HARD=(./ubuntu_hardening_*.sh) AUDIT=(./audit_server_*.sh) UPG=(./upgrade_check_*.sh) TRI=(./incident_triage_*.sh)
JAIL=/etc/fail2ban/jail.d/hardening-sshd.conf
UU=/etc/apt/apt.conf.d/52-hardening-unattended-upgrades
TIMER=/etc/systemd/system/apt-daily-upgrade.timer.d/hardening.conf
SSHD=/etc/ssh/sshd_config.d/00-hardening.conf

echo "== Preparing ($PRETTY_NAME)"
apt-get update -qq && apt-get install -y -qq sshpass openssh-client nftables >/dev/null 2>&1
id testadm &>/dev/null || useradd -m -s /bin/bash -G sudo testadm
PW='Lang-Test8setning'
echo "testadm:$PW" | chpasswd
# The SSH client gets its own network namespace: Fail2Ban ignores the server's own addresses
ip netns add client && ip link add tst0 type veth peer name tst1 netns client
ip addr add 198.51.100.1/24 dev tst0; ip link set tst0 up
ip -n client addr add 198.51.100.7/24 dev tst1; ip -n client link set tst1 up
login() { ip netns exec client sshpass -p "$1" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
          -o NumberOfPasswordPrompts=1 -o ConnectTimeout=5 "$2@198.51.100.1" true; }

echo "== Hardening: closed input must stop before anything is changed"
"${HARD[0]}" </dev/null >"$T/eof" 2>&1; rc=$?
t  "exit code is not 0" test "$rc" -ne 0
tn "step 2 is not reached" grep -q 'STEP 2' "$T/eof"
t  "no configuration written" test ! -e "$UU" -a ! -e "$JAIL" -a ! -e "$SSHD"

echo "== Hardening: first run"
python3 tests/drive.py -e 'Trusted IPs=192.0.2.0/24, 203.0.113.5' -e 'Also install regular=y' -e 'Reboot automatically=y' \
    -e 'Reboot time=4:15' -e 'Allowed group=sudo' -- "${HARD[0]}" >"$T/run1" 2>&1; rc=$?
sed -n '/EXECUTION SUMMARY/,/AppArmor/p' "$T/run1"
t  "exit code 0" test "$rc" -eq 0
for i in 1 2 3 4 5 6 7 8; do t "step $i reported" grep -qE "^ \[$i\].*: [A-Z]" "$T/run1"; done
tn "no step failed or was skipped" grep -qE '^ \[[1-8]\].*(FAILED|WARNINGS|Skipped|NOT )' "$T/run1"
tn "OS is recognised" grep -q 'does not identify\|is not supported' "$T/run1"
if (( FAILED )); then grep -E -A5 '^\[!\]|TIMEOUT|^E:' "$T/run1"; fi

echo "== Hardening: does it work?"
sshd -T >"$T/sshd" 2>/dev/null
t  "root login off"            grep -qx 'permitrootlogin no' "$T/sshd"
t  "password login kept"       grep -qx 'passwordauthentication yes' "$T/sshd"
t  "AllowGroups sudo"          grep -qx 'allowgroups sudo' "$T/sshd"
t  "ufw active"                grep -q '^Status: active' <(ufw status)
t  "automatic updates on"      grep -q 'Unattended-Upgrade "1"' <(apt-config dump)
timeout 300 unattended-upgrade --dry-run --debug >"$T/uu" 2>&1
upd=$(apt-cache policy | grep -oE "a=[^,]*updates[^,]*,n=[^,]*" | grep "n=${VERSION_CODENAME}-updates\|a=${VERSION_CODENAME}-updates" | head -n 1)
echo "        updates archive in apt: ${upd:-none}"
t  "-updates is an allowed origin" grep -qE "^.*Allowed origins.*${VERSION_CODENAME}-updates" "$T/uu"
t  "security is an allowed origin" grep -qiE "^.*Allowed origins.*security" "$T/uu"
# Does the pattern match the real archive, and not only look right?
python3 -B - >"$T/match" 2>&1 <<'PY'
import apt, apt_pkg, importlib.machinery, importlib.util, os
codename = [l.split("=")[1].strip() for l in open("/etc/os-release") if l.startswith("VERSION_CODENAME=")][0]
loader = importlib.machinery.SourceFileLoader("uu", "/usr/bin/unattended-upgrade")
uu = importlib.util.module_from_spec(importlib.util.spec_from_loader("uu", loader)); loader.exec_module(uu)
origins = uu.get_allowed_origins()
files = [f for f in apt.Cache()._cache.file_list if (codename + "-updates") in (f.archive, f.codename)]
class O:
    def __init__(s, f): s.origin, s.label, s.archive, s.codename, s.component, s.site = f.origin, f.label, f.archive, f.codename, f.component, f.site
print("files", len(files))
print("MATCH" if files and all(uu.is_allowed_origin(O(f), origins) for f in files) else "NO MATCH")
PY
t  "-updates pattern matches the real archive" grep -qx MATCH "$T/match"
grep -qx MATCH "$T/match" || show "$T/match" 8
t  "source routing off"        test "$(sysctl -n net.ipv4.conf.all.accept_source_route)" = 0
t  "rp_filter loose"           test "$(sysctl -n net.ipv4.conf.all.rp_filter)" = 2
t  "correct password accepted" login "$PW" testadm
tn "root rejected"             login x root
for i in 1 2 3; do login "wrong$i" testadm >/dev/null 2>&1; sleep 1; done; sleep 4
t  "3 wrong passwords = banned" grep -q '198.51.100.7' <(fail2ban-client status sshd)
fail2ban-client unban --all >/dev/null
weak() { printf '%s\n%s\n' "$1" "$1" | passwd testadm; }
tn "weak password rejected"    weak kort1A
t  "strong password accepted"  weak "$PW-ny7"
PW="$PW-ny7"

echo "== Hardening: running again with only Enter keeps the choices"
echo 'net.ipv4.conf.all.accept_redirects = 1' >/etc/sysctl.d/99-zz-test.conf
for f in "$JAIL" "$UU" "$TIMER" "$SSHD"; do cp "$f" "$T/$(basename "$(dirname "$f")")-$(basename "$f")"; done
python3 tests/drive.py -- "${HARD[0]}" >"$T/run2" 2>&1
t  "overridden sysctl setting is reported" grep -q "accept_redirects is '1' (expected '0')" "$T/run2"
rm /etc/sysctl.d/99-zz-test.conf
for f in "$JAIL" "$UU" "$TIMER" "$SSHD"; do t "unchanged: $f" cmp "$f" "$T/$(basename "$(dirname "$f")")-$(basename "$f")"; done
python3 tests/drive.py -e 'Trusted IPs=none' -e 'Allowed group=none' -e 'Configure UFW=n' -- "${HARD[0]}" >"$T/run3" 2>&1
t  "'none' clears trusted IPs" grep -qE '^ignoreip += 127\.0\.0\.1/8 ::1 *$' "$JAIL"
tn "'none' clears AllowGroups" grep -qi allowgroups "$SSHD"

echo "== Audit"
audit() { "${AUDIT[0]}" -f -j -n -o "$T/audit" >"$T/audit.out" 2>&1; }
nofw() { audit; grep -q 'No active host firewall' "$T/audit.out"; }
audit
t  "automatic updates reported as on" grep -qE 'Automatic updates : on' "$T/audit.out"
tn "ufw counts as a firewall"  grep -q 'No active host firewall' "$T/audit.out"
ufw --force disable >/dev/null
fail2ban-client set sshd banip 192.0.2.99 >/dev/null; sleep 1
t  "disabled ufw + Fail2Ban is not a firewall" nofw
nft add table inet tst; nft 'add chain inet tst input { type filter hook input priority 0; policy accept; }'
nft add rule inet tst input tcp dport 25 drop
tn "own nftables rule is a firewall" nofw
nft delete table inet tst
iptables -A INPUT -p tcp --dport 25 -j DROP
tn "own iptables rule is a firewall" nofw
iptables -D INPUT -p tcp --dport 25 -j DROP
t  "and none again when it is removed" nofw
sed -i 's/Unattended-Upgrade "1"/Unattended-Upgrade "0"/' /etc/apt/apt.conf.d/20auto-upgrades; audit
t  "automatic updates reported as off" grep -qE 'Automatic updates : off' "$T/audit.out"
sed -i 's/Unattended-Upgrade "0"/Unattended-Upgrade "1"/' /etc/apt/apt.conf.d/20auto-upgrades
ufw --force enable >/dev/null

echo "== upgrade_check"
export UPGRADE_STATE_DIR=$T/uc
mkdir -p "$T/repo" "$T/pkg/DEBIAN"; chmod 755 "$T" "$T/repo"
mkpkg() {
    printf 'Package: testpakke\nVersion: %s\nArchitecture: all\nMaintainer: t <t@example.com>\nDescription: t\n' "$1" >"$T/pkg/DEBIAN/control"
    dpkg-deb -b "$T/pkg" "$T/repo/testpakke.deb" >/dev/null
    { cat "$T/pkg/DEBIAN/control"; echo "Filename: ./testpakke.deb"; echo "Size: $(stat -c %s "$T/repo/testpakke.deb")"
      echo "SHA256: $(sha256sum "$T/repo/testpakke.deb" | cut -d' ' -f1)"; } >"$T/repo/Packages"
}
ver() { dpkg-query -W -f='${Version}' testpakke; }
echo "deb [trusted=yes] file:$T/repo ./" >/etc/apt/sources.list.d/test.list
mkpkg 1; dpkg -i "$T/repo/testpakke.deb" >/dev/null; mkpkg 2
bash -s -- upgrade -y <"${UPG[0]}" >"$T/u0" 2>&1; rc=$?
t  "from a pipe: refuses"      test "$rc" -eq 64
t  "from a pipe: nothing upgraded" test "$(ver)" = 1
python3 tests/drive.py -e 'Fortsett=n' -- "${UPG[0]}" upgrade >"$T/u1" 2>&1
t  "answer no: nothing upgraded" test "$(ver)" = 1
( cd "$(dirname "${UPG[0]}")" && bash "$(basename "${UPG[0]}")" upgrade -y ) >"$T/u2" 2>&1; rc=$?
t  "bash <script>: exit code 0 or 1" test "$rc" -le 1
t  "bash <script>: package upgraded" test "$(ver)" = 2
t  "bash <script>: pre and post ran" test -s "$UPGRADE_STATE_DIR/pre/packages" -a -s "$UPGRADE_STATE_DIR/post/packages"
t  "post lists the changed package" grep -q '^testpakke 1 2' "$UPGRADE_STATE_DIR/post/package-changes.txt"
tn "no script errors"          grep -E 'command not found|syntax error|unbound variable' "$T/u2"
[[ $rc -le 1 ]] || show "$T/u2" 60
rm /etc/apt/sources.list.d/test.list; apt-get update -qq
login "$PW" testadm >/dev/null 2>&1; timedatectl >/dev/null 2>&1
"${UPG[0]}" pre >"$T/u3" 2>&1
systemctl stop systemd-timedated.service 2>/dev/null
if systemctl is-active --quiet ssh.socket; then systemctl stop ssh.service; fi
"${UPG[0]}" post >"$T/u3" 2>&1
tn "idle ssh.service (socket) and timedated are not errors" grep -q 'FEIL' "$T/u3"
grep -A3 FEIL "$T/u3"
systemctl stop cron.service; "${UPG[0]}" post >"$T/u3" 2>&1; rc=$?
t  "stopped service is an error" test "$rc" -eq 2
t  "stopped service is named"    grep -q '^ *cron.service$' "$T/u3"
systemctl start cron.service

echo "== incident_triage"
triage() { rm -rf "$T/ir"; "${TRI[0]}" -o "$T/ir" >"$T/tri.out" 2>&1; cat "$T"/ir/ir_*/00_FINDINGS.txt >"$T/find"; }
triage
tn "clean system: no HIGH findings" grep '^\[HIGH\]' "$T/find"
grep '^\[HIGH\]' "$T/find" | head -n 20 | cut -c1-300
echo "        findings: $(grep -c '^\[MEDIUM\]' "$T/find") MEDIUM, $(grep -c '^\[LOW\]' "$T/find") LOW"
tn "no vendor units reported"  grep 'systemd unit changed.*/usr/lib/systemd' "$T/find"
t  "unmodified files summarised" grep -q 'match their package' "$T/find"
tn "no script errors"          grep -E 'command not found|syntax error|line [0-9]+:' "$T/tri.out"
unit=$(find /usr/lib/systemd/system /lib/systemd/system -name cron.service | head -n 1)
cp /usr/bin/find /usr/local/bin/skjult; chmod u+s /usr/local/bin/skjult     # unowned SUID
chmod u+s /usr/bin/find                                                       # SUID on a package file
cp -a /usr/bin/chsh "$T/chsh"; printf 'x' >>/usr/bin/chsh                    # modified SUID program
echo '# endret' >>"$unit"; echo '# endret' >>/etc/pam.d/login
triage
t  "finds SUID on a normal program"  grep -q '^\[HIGH\] SUID/SGID file changed.*: /usr/bin/find$' "$T/find"
t  "finds modified SUID program"     grep -q '^\[HIGH\] SUID/SGID file changed.*: /usr/bin/chsh$' "$T/find"
t  "finds unowned SUID file"         grep -q '^\[HIGH\] SUID/SGID files not owned.*/usr/local/bin/skjult' "$T/find"
t  "finds modified vendor unit"      grep -q '^\[MEDIUM\] systemd unit changed.*cron.service$' "$T/find"
t  "finds modified PAM config"       grep -q '^\[MEDIUM\] PAM config changed.*: /etc/pam.d/login$' "$T/find"

echo ""
if (( FAILED )); then echo "RESULT: $FAILED check(s) FAILED on $PRETTY_NAME"; exit 1; fi
echo "RESULT: all checks passed on $PRETTY_NAME"
