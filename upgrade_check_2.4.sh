#!/usr/bin/env bash
# upgrade_check 2.4 – fanger opp hva en apt-/release-oppgradering har påvirket
#
# Bruk:  sudo ./upgrade_check_2.4.sh pre  [URL ...]              # før apt upgrade (skrivebeskyttet)
#        sudo ./upgrade_check_2.4.sh post [URL ...]              # etter upgrade og etter reboot (skrivebeskyttet)
#        sudo ./upgrade_check_2.4.sh upgrade      [-y] [URL ...] # pre → apt upgrade → post
#        sudo ./upgrade_check_2.4.sh full-upgrade [-y] [URL ...] # pre → apt full-upgrade → post
#
# URL-er (valgfritt) helsesjekkes med curl. Faste URL-er kan legges én per linje i
# $STATE_DIR/urls (linjer som starter med # ignoreres).
#
# Exit-kode: 0 = alt ok, 1 = advarsler, 2 = feil, 64 = feil bruk
set -uo pipefail
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"   # mangler etter 'su' uten '-' på Debian
export LC_ALL=C   # stabil sortering for comm/join og forutsigbar (engelsk) verktøy-output

SCRIPT_VERSION=2.4
STATE_DIR=${UPGRADE_STATE_DIR:-/var/lib/upgrade-check}

usage() {
  cat >&2 <<EOF
Bruk:
  sudo $0 pre  [URL ...]              # øyeblikksbilde før oppgradering (endrer ingenting)
  sudo $0 post [URL ...]              # sammenlign med pre etter oppgradering/reboot (endrer ingenting)
  sudo $0 upgrade      [-y] [URL ...] # kjør pre → apt-get update && upgrade → post
  sudo $0 full-upgrade [-y] [URL ...] # kjør pre → apt-get update && full-upgrade → post

Valg for upgrade/full-upgrade:
  -y, --yes   Ingen bekreftelsesspørsmål (stoppes fortsatt hvis pre finner FEIL)
EOF
}

MODE=${1:-}
case $MODE in
  -h|--help) usage; exit 0 ;;
  pre|post|upgrade|full-upgrade) shift ;;
  *) usage; exit 64 ;;
esac
[ "$(id -u)" -eq 0 ] || { echo "Må kjøres som root (sudo)." >&2; exit 64; }

mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"

# ---------- Automatisert modus: pre → apt upgrade/full-upgrade → post ----------
if [ "$MODE" = upgrade ] || [ "$MODE" = full-upgrade ]; then
  ASSUME_YES=0
  URLS=()
  while (( $# )); do
    case $1 in
      -y|--yes) ASSUME_YES=1 ;;
      -h|--help) usage; exit 0 ;;
      --) shift; URLS+=("$@"); break ;;
      -*) echo "Ukjent valg: $1" >&2; usage; exit 64 ;;
      *) URLS+=("$1") ;;
    esac
    shift
  done

  # Skriptet kaller seg selv for pre og post. Full sti, så det også virker startet som 'bash skript.sh'
  SELF=$(readlink -f "$0" 2>/dev/null)
  if [ ! -f "$SELF" ] || ! grep -q '^SCRIPT_VERSION=' "$SELF" 2>/dev/null; then
    echo "Finner ikke skriptfilen – lagre skriptet som en fil og kjør det derfra. Ingenting er endret." >&2
    exit 64
  fi

  if [ -t 1 ]; then R=$'\e[31m' Y=$'\e[33m' B=$'\e[1m' N=$'\e[0m'; export UPGRADE_CHECK_COLOR=1; else R='' Y='' B='' N=''; fi
  # Som tee, men venter aldri på en terminal som er borte. Med sudo-rs (Ubuntu 26.04) blir
  # terminalen stående åpen uten å bli lest etter brutt SSH, og tee og apt ville hengt.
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
  exec > >(log_writer /dev/null) 2>&1
  TEE_PID=$!
  trap 'exec >&- 2>&-; wait "$TEE_PID" 2>/dev/null' EXIT
  UPG_LOG=$STATE_DIR/$MODE-$(date +%Y%m%d-%H%M%S).log

  printf '\n%s== 1/3: Oppdaterer pakkelister (apt-get update) ==%s\n' "$B" "$N"
  if ! apt-get update; then
    printf '  %sFEIL%s  apt-get update feilet – avbryter før oppgradering.\n' "$R" "$N" >&2
    exit 2
  fi

  printf '\n%s== 2/3: Kjører pre-sjekk ==%s\n' "$B" "$N"
  bash "$SELF" pre "${URLS[@]}"
  pre_rc=$?
  if (( pre_rc > 2 )) || [ ! -s "$STATE_DIR/pre/packages" ]; then
    printf '\n  %sFEIL%s  Pre-sjekken ble ikke fullført (exit %d) – avbryter før oppgradering.\n' "$R" "$N" "$pre_rc" >&2
    exit 2
  fi
  if (( pre_rc == 2 )); then
    printf '\n  %sFEIL%s  Pre-sjekken fant feil – avbryter oppgraderingen. Rett feilene først.\n' "$R" "$N" >&2
    exit 2
  fi

  if ! sim=$(apt-get -s "$MODE" 2>&1); then
    printf '\n  %sFEIL%s  Simulering (apt-get -s %s) feilet – avbryter:\n%s\n' "$R" "$N" "$MODE" "$sim" >&2
    exit 2
  fi
  n_inst=$(grep -c '^Inst ' <<<"$sim")
  n_remv=$(grep -c '^Remv ' <<<"$sim")
  if (( n_inst == 0 && n_remv == 0 )); then
    printf '\n  Ingen pakker å oppgradere (%s) – avslutter uten endringer.\n' "$MODE"
    exit "$pre_rc"
  fi

  printf '\n%s== Planlagt oppgradering (apt-get %s) ==%s\n' "$B" "$MODE" "$N"
  printf '  Pakker som oppgraderes/installeres : %d\n' "$n_inst"
  printf '  Pakker som fjernes                 : %d\n' "$n_remv"
  if (( n_remv > 0 )); then
    printf '  %sWARN%s  Følgende pakker vil bli fjernet:\n' "$Y" "$N"
    awk '/^Remv /{print "        - "$2}' <<<"$sim"
  fi
  if (( pre_rc == 1 )); then
    printf '  %sWARN%s  Pre-sjekken ga advarsler (se over) – vurder å rydde opp før oppgradering.\n' "$Y" "$N"
  fi

  if (( ! ASSUME_YES )); then
    if [ ! -t 0 ]; then
      echo "Ingen interaktiv terminal – bruk -y/--yes for uovervåket kjøring." >&2
      exit 64
    fi
    if (( pre_rc != 0 || n_remv > 0 )); then
      def=n; hint="[y/N]"
    else
      def=y; hint="[Y/n]"
    fi
    # Lukket inndata (Ctrl+D, brutt forbindelse) er aldri et ja
    if read -r -p "  Fortsett med 'apt-get $MODE'? $hint: " ans; then ans=${ans:-$def}; else ans=n; echo; fi
    if [[ ! ${ans,,} =~ ^(y|yes|j|ja)$ ]]; then
      echo "  Avbrutt – ingen pakker ble endret."
      exit 0
    fi
  fi

  # Herfra skal brutt SSH-forbindelse ikke stoppe oppgraderingen eller post-sjekken
  trap '' HUP
  printf '\n%s== 3/3: Kjører apt-get %s (logg: %s) ==%s\n' "$B" "$MODE" "$UPG_LOG" "$N"
  DEBIAN_FRONTEND=noninteractive apt-get -y \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold \
    "$MODE" 2>&1 | tee "$UPG_LOG"
  apt_rc=${PIPESTATUS[0]}
  if (( apt_rc != 0 )); then
    printf '\n  %sFEIL%s  apt-get %s feilet (exit %d) – kjører post-sjekk for å kartlegge tilstanden.\n' "$R" "$N" "$MODE" "$apt_rc" >&2
  fi

  bash "$SELF" post "${URLS[@]}"
  post_rc=$?
  if (( post_rc > 2 )); then
    printf '\n  %sFEIL%s  Post-sjekken ble ikke fullført (exit %d) – kjør den på nytt.\n' "$R" "$N" "$post_rc" >&2
  fi

  running=$(uname -r)
  newest=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|.*/vmlinuz-||' | sort -V | tail -n1)
  if [ -f /var/run/reboot-required ] || { [ -n "$newest" ] && [ "$newest" != "$running" ]; }; then
    printf '\n  %sTIPS%s  Reboot kreves. Etter omstart, kjør:\n        sudo bash %q post%s\n' \
      "$Y" "$N" "$SELF" "${URLS[*]:+ ${URLS[*]}}"
  fi

  (( apt_rc != 0 || post_rc >= 2 )) && exit 2
  (( post_rc == 1 )) && exit 1
  exit 0
fi

PRE=$STATE_DIR/pre
S=$STATE_DIR/$MODE

# En eksisterende baseline overskrives aldri – den roteres (beskytter mot "pre" kjørt ved et uhell etter oppgradering)
if [ "$MODE" = pre ] && [ -d "$PRE" ]; then
  mv "$PRE" "$PRE.$(date -r "$PRE" +%Y%m%d-%H%M%S)"
fi
rm -rf "$S"; mkdir -p "$S"
[ "$MODE" = pre ] && touch "$S/.stamp"

# Journalsjekker i post: fra boot, eller fra pre hvis pre ble kjørt etter siste boot
# (post før reboot skal ikke vise gamle feil fra lenge før oppgraderingen)
JSINCE=() JSINCE_TXT="boot"
if [ "$MODE" = post ] && [ -f "$PRE/.stamp" ]; then
  boot_s=$(date -d "$(uptime -s 2>/dev/null)" +%s 2>/dev/null)
  pre_s=$(date -r "$PRE/.stamp" +%s 2>/dev/null)
  if [ -n "$boot_s" ] && [ -n "$pre_s" ] && [ "$pre_s" -gt "$boot_s" ]; then
    JSINCE=(--since "@$pre_s") JSINCE_TXT="pre ($(date -d "@$pre_s" '+%F %R'))"
  fi
fi

# ---------- Utdata og logging ----------
if [ -t 1 ] || [ -n "${UPGRADE_CHECK_COLOR:-}" ]; then R=$'\e[31m' Y=$'\e[33m' G=$'\e[32m' B=$'\e[1m' N=$'\e[0m'; else R='' Y='' G='' B='' N=''; fi
LOG=$STATE_DIR/$MODE-$(date +%Y%m%d-%H%M%S).log
# Én loggprosess (skjerm + logg uten fargekoder) som det ventes på ved exit, så
# slutten av utdataene alltid kommer med før skriptet avslutter
exec > >(awk -v logf="$LOG" '{ print; fflush(); l = $0; gsub(/\033\[[0-9;]*m/, "", l); print l >> logf; fflush(logf) }') 2>&1
LOG_PID=$!
trap 'exec >&- 2>&-; wait "$LOG_PID" 2>/dev/null' EXIT

WARN=0 FAIL=0
hdr()    { printf '\n%s== %s ==%s\n' "$B" "$*" "$N"; }
ok()     { printf '  %sOK%s    %s\n' "$G" "$N" "$*"; }
info()   { printf '  INFO  %s\n' "$*"; }
warn()   { printf '  %sWARN%s  %s\n' "$Y" "$N" "$*"; WARN=$((WARN+1)); }
fail()   { printf '  %sFEIL%s  %s\n' "$R" "$N" "$*"; FAIL=$((FAIL+1)); }
indent() { sed 's/^/        /'; }
have()   { command -v "$1" >/dev/null 2>&1; }
is_post(){ [ "$MODE" = post ]; }
snap()   { sort -u > "$S/$1"; }          # lagre stdin som sortert øyeblikksbilde

# check "navn" kommando [arg...] – viser siste linjer av output hvis kommandoen feiler
check() {
  local name=$1 out; shift
  if out=$("$@" 2>&1); then ok "$name"; else fail "$name"; printf '%s\n' "$out" | tail -n 15 | indent; fi
}

# compare <øyeblikksbilde> <beskrivelse> <warn|fail> – hva forsvant / kom til siden pre
compare() {
  is_post || return 0
  local f=$1 desc=$2 sev=$3 gone new
  [ -f "$PRE/$f" ] && [ -f "$S/$f" ] || return 0
  gone=$(comm -23 "$PRE/$f" "$S/$f"); new=$(comm -13 "$PRE/$f" "$S/$f")
  if [ -n "$gone" ]; then "$sev" "$desc – borte siden pre:"; indent <<<"$gone"; fi
  if [ -n "$new" ];  then info "$desc – nye siden pre:";     indent <<<"$new"; fi
  if [ -z "$gone$new" ]; then ok "$desc: uendret"; fi
}

# ---------- System ----------
hdr "System ($MODE – upgrade_check $SCRIPT_VERSION)"
os=$( . /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-ukjent}" )
echo "$os" > "$S/os-release"
info "$(hostname -f 2>/dev/null || hostname) – $os – kjerne $(uname -r) – $(uptime -p 2>/dev/null)"
if is_post; then
  if [ ! -d "$PRE" ]; then
    warn "Fant ingen baseline i $PRE – kjører bare tilstandssjekker, ingen sammenligning"
  elif ! cmp -s "$PRE/os-release" "$S/os-release"; then
    info "Release endret: $(cat "$PRE/os-release") → $os"
  fi
fi

# ---------- Pakker ----------
hdr "Pakkestatus"
out=$(dpkg --audit 2>&1)
if [ -z "$out" ]; then ok "dpkg --audit"; else fail "dpkg --audit rapporterer problemer:"; indent <<<"$out"; fi
check "apt-get check" apt-get check -qq

# Status-Abbrev: tegn 2 = faktisk tilstand (i/c/n er ok), tegn 3 = feilflagg (skal være blankt). 'hi' (holdt) er ok.
bad=$(dpkg-query -W -f='${db:Status-Abbrev}|${binary:Package}\n' 2>/dev/null \
  | awk -F'|' 'substr($1,2,1) !~ /[icn]/ || substr($1,3,1) != " " {print $1" "$2}')
if [ -z "$bad" ]; then ok "Alle pakker er fullt installert/konfigurert"
else fail "Pakker i halvferdig tilstand (prøv 'dpkg --configure -a'):"; indent <<<"$bad"; fi

held=$(apt-mark showhold)
if [ -n "$held" ]; then info "Holdte pakker:"; indent <<<"$held"; fi

dpkg-query -W -f='${db:Status-Abbrev}\t${binary:Package}\t${Version}\n' \
  | awk -F'\t' '$1 ~ /^[ih]i/ {print $2" "$3}' | snap packages

if ! is_post; then
  if [ -n "$(find /var/lib/apt/lists -maxdepth 1 -name '*Packages*' -mmin -1440 -print -quit 2>/dev/null)" ]; then
    info "$(apt list --upgradable 2>/dev/null | grep -c /) pakker kan oppgraderes"
  else
    warn "apt-listene er eldre enn 24 t – kjør 'apt update' før oppgradering"
  fi
else
  kept=$(apt-get -s upgrade 2>/dev/null | awk '/kept back:|deferred due to phasing:/{f=1;next} /^[^ ]/{f=0} f' | xargs)
  if [ -n "$kept" ]; then warn "Holdt tilbake / faset (ikke oppgradert): $kept"; fi
  ar=$(apt-get -s autoremove 2>/dev/null | grep -c '^Remv')
  if [ "$ar" -gt 0 ]; then info "$ar pakker kan autoremoves (sjekk listen før du kjører det)"; fi

  if [ -f "$PRE/packages" ]; then
    join -a1 -a2 -e - -o 0,1.2,2.2 "$PRE/packages" "$S/packages" | awk '$2!=$3' > "$S/package-changes.txt"
    removed=$(awk '$3=="-"{print $1" ("$2")"}' "$S/package-changes.txt")
    added=$(awk '$2=="-"{print $1" ("$3")"}' "$S/package-changes.txt")
    nchg=$(awk '$2!="-" && $3!="-"' "$S/package-changes.txt" | wc -l)
    info "$nchg pakker endret versjon (full liste: $S/package-changes.txt)"
    if [ -n "$removed" ]; then warn "Pakker FJERNET siden pre:"; indent <<<"$removed"; fi
    if [ -n "$added" ];   then info "Nye pakker siden pre:"; head -n 30 <<<"$added" | indent; fi
  fi
fi

# ---------- Disk ----------
hdr "Diskplass og inoder"
while read -r mnt pct ipct avail; do
  p=${pct%\%}; i=${ipct%\%}; [ "$p" = - ] && p=0; [ "$i" = - ] && i=0; a=${avail%M}
  msg="$mnt: $pct brukt, inoder $ipct, ${a} MB ledig"
  if   (( p >= 90 || i >= 90 )); then fail "$msg"
  elif (( p >= 80 || i >= 80 )); then warn "$msg"
  elif [ "$mnt" = /boot ] && (( a < 350 )); then warn "$msg – lite plass til ny kjerne/initramfs"
  else ok "$msg"; fi
done < <(df --output=target,pcent,ipcent,avail -BM / /boot /var /tmp 2>/dev/null | tail -n +2 | sort -u)

# ---------- Kjerne / reboot ----------
hdr "Kjerne og reboot"
running=$(uname -r)
kernels=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|.*/vmlinuz-||' | sort -V)
newest=$(tail -n1 <<<"$kernels")
info "Kjører $running – $(grep -c . <<<"$kernels") kjerner installert"
if [ -n "$newest" ] && [ "$newest" != "$running" ]; then
  warn "Nyere kjerne installert ($newest) – reboot kreves for å ta den i bruk"
fi
if [ -f /var/run/reboot-required ]; then
  warn "reboot-required er satt av: $(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null)"
  is_post || info "Tips: reboot før oppgraderingen, så du skiller gamle og nye problemer"
fi

# ---------- Tjenester ----------
hdr "Tjenester"
# ssh.socket (Ubuntu 22.10+) lytter også når ssh.service er stoppet, f.eks. rett etter en
# oppgradering av openssh-server. Det skal ikke vises som at SSH er borte.
ssh_socket=0 ssh_socket_ports=''
if systemctl is-active --quiet ssh.socket 2>/dev/null; then
  ssh_socket=1
  ssh_socket_ports=$(systemctl show ssh.socket -p Listen 2>/dev/null | grep -oE ':[0-9]+ ' | tr -d ': ' | sort -u | xargs)
fi
# Utelatt: tjenester som startes ved behov og stopper seg selv etter kort tid
{ systemctl list-units --type=service --state=running --no-legend --plain | awk '{print $1}' \
    | grep -vE '^(systemd-(timedated|hostnamed|localed)|packagekit)\.service$'
  (( ssh_socket )) && echo ssh.service
} | snap services-running
systemctl list-unit-files --type=service --state=enabled --no-legend | awk '{print $1}' | snap services-enabled
systemctl list-units --state=failed --no-legend --plain | awk '{print $1}' | snap units-failed
info "$(wc -l < "$S/services-running") tjenester kjører"

if [ ! -s "$S/units-failed" ]; then
  ok "Ingen feilende units"
elif is_post && [ -f "$PRE/units-failed" ]; then
  newf=$(comm -13 "$PRE/units-failed" "$S/units-failed"); oldf=$(comm -12 "$PRE/units-failed" "$S/units-failed")
  if [ -n "$newf" ]; then fail "NYE feilende units (se 'journalctl -u <unit> -b'):"; indent <<<"$newf"; fi
  if [ -n "$oldf" ]; then warn "Feilet også før oppgraderingen:"; indent <<<"$oldf"; fi
else
  warn "Feilende units:"; indent < "$S/units-failed"
fi
compare services-running "Kjørende tjenester" fail
compare services-enabled "Aktiverte (enabled) tjenester" warn

# ---------- Porter ----------
hdr "Lyttende TCP-porter"
if have ss; then
  # Prosessnavnet hentes fra users:(("navn",...)) – også når navnet inneholder mellomrom
  ss -Htlnp | awk -v sshports=" $ssh_socket_ports " '{p="-"; if (match($0, /users:\(\("[^"]+"/)) p=substr($0, RSTART+9, RLENGTH-10)
      n=$4; sub(/.*:/, "", n); if (p=="systemd" && index(sshports, " " n " ")) p="sshd"; print $4" "p}' | snap ports
  info "$(wc -l < "$S/ports") lyttende adresser/porter"
  compare ports "Lyttende porter" fail
else
  info "ss ikke tilgjengelig – hopper over"
fi

# ---------- Konfigtester ----------
hdr "Konfigtester"
if have sshd; then
  [ -d /run/sshd ] || { mkdir -p /run/sshd && chmod 0755 /run/sshd; }   # sshd -t krever denne (mangler ved socket-aktivering)
  check "sshd -t" sshd -t
fi
have nginx      && check "nginx -t" nginx -t
have apache2ctl && check "apache2ctl configtest" apache2ctl configtest
for f in /usr/sbin/php-fpm[0-9]*; do [ -x "$f" ] && check "${f##*/} -t" "$f" -t; done
have haproxy    && [ -f /etc/haproxy/haproxy.cfg ] && check "haproxy -c" haproxy -c -q -f /etc/haproxy/haproxy.cfg
have postfix    && check "postfix check" postfix check
have named-checkconf && check "named-checkconf" named-checkconf
have fail2ban-client && check "fail2ban-client -t" fail2ban-client -t
have varnishd   && [ -f /etc/varnish/default.vcl ] && check "varnishd -C" varnishd -C -f /etc/varnish/default.vcl
if have mysqld && ! grep -qi mariadb <<<"$(mysqld --version 2>/dev/null)"; then
  check "mysqld --validate-config" mysqld --validate-config --user=mysql
fi

# ---------- Moduler, sites, containere, databaser ----------
hdr "Moduler, sites og komponenter"
[ -d /etc/php ]  && ls /etc/php | snap php-versions
have php         && php -m 2>/dev/null | grep -v '^\[' | grep . | snap php-cli-modules
for f in /usr/sbin/php-fpm[0-9]*; do
  [ -x "$f" ] && "$f" -m 2>/dev/null | grep -v '^\[' | grep . | snap "${f##*/}-modules"
done
have apache2ctl  && apache2ctl -M 2>/dev/null | awk 'NR>1{print $1}' | snap apache-modules
[ -d /etc/apache2/sites-enabled ] && ls /etc/apache2/sites-enabled | snap apache-sites
[ -d /etc/nginx/sites-enabled ]   && ls /etc/nginx/sites-enabled   | snap nginx-sites
have pg_lsclusters && pg_lsclusters -h 2>/dev/null | awk '{print $1"/"$2" port "$3" "$4}' | snap pg-clusters
if have docker; then
  if docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' | snap docker-running
  else
    fail "Docker er installert, men daemonen svarer ikke"
  fi
fi
have ufw && ufw status verbose 2>/dev/null | snap ufw-status
have update-alternatives && update-alternatives --query iptables 2>/dev/null | awk '/^Value:/{print $2}' | snap iptables-backend

compare php-versions      "PHP-versjoner"            warn
compare php-cli-modules   "PHP CLI-moduler"          warn
for f in "$S"/php-fpm*-modules; do [ -f "$f" ] && compare "${f##*/}" "${f##*/}" fail; done
compare apache-modules    "Apache-moduler"           fail
compare apache-sites      "Apache sites-enabled"     fail
compare nginx-sites       "nginx sites-enabled"      fail
compare pg-clusters       "PostgreSQL-clustere"      fail
compare docker-running    "Kjørende containere"      fail
compare ufw-status        "UFW-regler"               fail
compare iptables-backend  "iptables-backend"         warn
if ! is_post; then
  for f in "$S"/*-modules "$S"/*-sites "$S"/pg-clusters "$S"/docker-running; do
    [ -f "$f" ] && info "${f##*/}: $(wc -l < "$f") oppføringer lagret"
  done
fi

# ---------- Java ----------
java_running() { local p; for p in /proc/[0-9]*/exe; do case $(readlink "$p" 2>/dev/null) in */java|*"/java (deleted)") return 0 ;; esac; done; return 1; }
if have java || [ -d /usr/lib/jvm ] || [ -f "$PRE/java-procs" ] || java_running; then
  hdr "Java"
  jdef=''
  if have java; then
    jdef=$(readlink -f "$(command -v java)")
    echo "$jdef" | snap java-default
    if out=$(java -version 2>&1); then info "Standard-Java: $jdef ($(grep -v '^Picked up' <<<"$out" | head -n1))"
    else fail "java -version feiler ($jdef):"; tail -n 5 <<<"$out" | indent; fi
    compare java-default "Standard-Java (update-alternatives)" warn
  fi
  if [ -d /usr/lib/jvm ]; then
    find /usr/lib/jvm -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | snap jvms
    compare jvms "Installerte JVM-er i /usr/lib/jvm" warn
  fi

  # Faste JVM-stier i systemd-units og miljøfiler som ikke finnes lenger
  mapfile -t jdirs < <(for d in /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system /etc/default /etc/profile.d /etc/environment; do
                         [ -e "$d" ] && readlink -f "$d"; done | sort -u)
  # Utkommenterte linjer (# eller ;) teller ikke – f.eks. '#JAVA_HOME=...' i /etc/default/tomcat9
  refs=$( (( ${#jdirs[@]} )) && grep -rIHE '/usr/lib/jvm/[A-Za-z0-9._+-]+' "${jdirs[@]}" 2>/dev/null \
    | grep -vE '^[^:]+:[[:space:]]*[#;]' \
    | while IFS=: read -r file line; do
        for m in $(grep -oE '/usr/lib/jvm/[A-Za-z0-9._+-]+' <<<"$line"); do echo "$file:$m"; done
      done | sort -u)
  broken=$(while IFS=: read -r file path; do [ -n "$path" ] && [ ! -e "$path" ] && echo "$file → $path"; done <<<"$refs")
  if [ -n "$broken" ]; then fail "Oppstartsfiler peker på en JVM som ikke finnes (tjenesten starter ikke):"; indent <<<"$broken"
  elif [ -n "$refs" ]; then ok "$(grep -c . <<<"$refs") faste JVM-stier i oppstartsfiler finnes"; fi

  # Kjørende Java-applikasjoner (unit + jar/hovedklasse) og om JVM-en er byttet ut på disk
  JAVA_APP_AWK='NR==1{next} skip{skip=0;next}
    $0=="-jar"{if((getline a)>0)print a;exit}
    $0=="-m"||$0=="--module"{if((getline a)>0)print "module " a;exit}
    $0~/^(-cp|-classpath|--class-path|-p|--module-path|--add-modules|--add-opens|--add-exports|--add-reads)$/{skip=1;next}
    /^-/{next} {print;exit}'
  jprocs='' jstale=''
  for p in /proc/[0-9]*; do
    exe=$(readlink "$p/exe" 2>/dev/null) || continue
    case ${exe##*/} in java|"java (deleted)") ;; *) continue ;; esac
    unit=$(grep -m1 -oE '[^/]+\.service' "$p/cgroup" 2>/dev/null)
    app=$(tr '\0' '\n' < "$p/cmdline" 2>/dev/null | awk "$JAVA_APP_AWK")
    jprocs+="${unit:-$(stat -c %U "$p" 2>/dev/null)} ${app:-?}"$'\n'
    if [[ $exe == *" (deleted)" ]] || grep -q '/lib/modules (deleted)$' "$p/maps" 2>/dev/null; then
      jstale+="${unit:-pid ${p##*/}} – ${exe% (deleted)}"$'\n'
    fi
  done
  printf '%s' "$jprocs" | grep . | snap java-procs
  info "$(wc -l < "$S/java-procs") Java-applikasjoner kjører"
  compare java-procs "Kjørende Java-applikasjoner" fail
  if [ -n "$jstale" ]; then warn "Java-prosesser kjører en JVM som er byttet ut på disk – restart for å få sikkerhetsfiksene:"; printf '%s' "$jstale" | indent; fi

  # Java-truststore (ca-certificates-java bygger den på nytt – egne CA-er lagt inn med keytool kan forsvinne)
  JCA=/etc/ssl/certs/java/cacerts
  if [ -f "$JCA" ] && have keytool; then
    keytool -list -keystore "$JCA" -storepass changeit 2>/dev/null | awk -F, '/trustedCertEntry/{print $1}' | snap java-cacerts
    n=$(wc -l < "$S/java-cacerts")
    if [ "$n" -eq 0 ]; then fail "Java-truststoren $JCA kan ikke leses eller er tom – TLS fra Java vil feile"
    else info "Java-truststore: $n sertifikater"; fi
    if is_post && [ -f "$PRE/java-cacerts" ]; then
      gone=$(comm -23 "$PRE/java-cacerts" "$S/java-cacerts")
      if [ -n "$gone" ]; then
        warn "Sertifikater borte fra Java-truststoren (egne CA-er bør ligge i /usr/local/share/ca-certificates):"; indent <<<"$gone"
      else ok "Ingen sertifikater forsvunnet fra Java-truststoren"; fi
    fi
  fi

  # Deaktiverte algoritmer i standard-JVM-ens java.security (nye = eldre servere kan bli utilgjengelige)
  if [ -n "$jdef" ]; then
    jhome=${jdef%/bin/java}
    jsec=$(readlink -f "$jhome/conf/security/java.security" 2>/dev/null)
    [ -f "$jsec" ] || jsec=$(readlink -f "$jhome/lib/security/java.security" 2>/dev/null)   # Java 8
    if [ -f "$jsec" ]; then
      awk '/^[[:space:]]*#/{next} {line=line $0} /\\$/{sub(/\\$/,"",line); next} {print line; line=""}' "$jsec" \
        | awk '/^(jdk\.tls\.disabledAlgorithms|jdk\.certpath\.disabledAlgorithms)[ \t]*=/ {
                 k=$0; sub(/[ \t]*=.*/,"",k); v=$0; sub(/^[^=]*=/,"",v); n=split(v,a,",")
                 for(i=1;i<=n;i++){gsub(/^[ \t]+|[ \t]+$/,"",a[i]); if(a[i]!="") print k": "a[i]} }' | snap java-disabled-algs
      if is_post && [ -f "$PRE/java-disabled-algs" ]; then
        newalg=$(comm -13 "$PRE/java-disabled-algs" "$S/java-disabled-algs")
        if [ -n "$newalg" ]; then
          warn "Nye deaktiverte algoritmer i Java – tilkoblinger til eldre servere (LDAP, DB, API) kan feile:"; indent <<<"$newalg"
        else ok "Ingen nye deaktiverte TLS-/sertifikatalgoritmer i Java"; fi
      fi
    fi
  fi

  # Tomcat: webapper og overgangen 9 → 10 (javax → jakarta)
  if compgen -G '/var/lib/tomcat*/webapps' >/dev/null; then
    for d in /var/lib/tomcat*/webapps; do
      for a in "$d"/*; do [ -e "$a" ] && echo "$(basename "$(dirname "$d")")/${a##*/}"; done
    done | snap tomcat-webapps
    compare tomcat-webapps "Tomcat-webapper" fail
    if is_post && grep -q '^tomcat9/' "$PRE/tomcat-webapps" 2>/dev/null && [ -d /var/lib/tomcat10 ]; then
      warn "Tomcat 9 → 10: apper som bruker javax.* må migreres til jakarta.* (Tomcat Migration Tool) eller legges i webapps-javaee"
    fi
  fi

  # Typiske Java-feil etter oppgradering i journalen for Java-tjenestene (fra pre og post)
  if is_post; then
    units=$(cat "$PRE/java-procs" "$S/java-procs" 2>/dev/null | awk '$1 ~ /\.service$/ {print $1}' | sort -u)
    for u in $units; do
      jerr=$(journalctl -u "$u" -b "${JSINCE[@]}" -q --no-pager 2>/dev/null \
        | grep -E 'UnsupportedClassVersionError|NoClassDefFoundError|ClassNotFoundException|SEVERE|SSLHandshakeException|certificate_unknown|PKIX path')
      if [ -n "$jerr" ]; then
        warn "$u: $(grep -c . <<<"$jerr") Java-feil siden $JSINCE_TXT (klassefeil, TLS eller SEVERE) – de siste:"; tail -n 3 <<<"$jerr" | cut -c1-200 | indent
      fi
    done
  fi
fi

# ---------- Monteringer ----------
hdr "Monteringer fra /etc/fstab"
missing=$(awk '$1 !~ /^#/ && $2 ~ /^\// && $3 != "swap" && $4 !~ /(^|,)noauto(,|$)/ {print $2}' /etc/fstab 2>/dev/null \
  | while read -r m; do mountpoint -q "$m" || echo "$m"; done)
if [ -z "$missing" ]; then ok "Alle fstab-monteringer er montert"; else fail "Ikke montert:"; indent <<<"$missing"; fi

# ---------- Konfigfiler ----------
hdr "Konfigfiler"
find /etc -type f \( -name '*.dpkg-dist' -o -name '*.dpkg-new' -o -name '*.dpkg-old' \
  -o -name '*.ucf-dist' -o -name '*.ucf-new' -o -name '*.ucf-old' \) 2>/dev/null | snap conffile-leftovers
# Lokalt endrede conffiles (md5 avviker fra pakkens) – forsvinner en herfra i post, er lokal endring trolig overskrevet
dpkg-query -W -f='${Conffiles}\n' 2>/dev/null | awk 'NF==2 {print $2"  "$1}' \
  | md5sum -c --quiet 2>/dev/null | awk -F': ' '/FAILED$/{print $1}' | snap conffiles-modified

if is_post && [ -f "$PRE/conffile-leftovers" ]; then
  new=$(comm -13 "$PRE/conffile-leftovers" "$S/conffile-leftovers")
  if [ -n "$new" ]; then
    warn "Nye .dpkg-/.ucf-filer – pakkens nye config er IKKE tatt i bruk (sjekk med diff -u):"; indent <<<"$new"
  else ok "Ingen nye .dpkg-/.ucf-filer"; fi
  lost=$(comm -23 "$PRE/conffiles-modified" "$S/conffiles-modified" 2>/dev/null)
  if [ -n "$lost" ]; then
    warn "Lokalt endrede konfigfiler som nå er lik pakkens versjon – lokal endring kan være overskrevet:"; indent <<<"$lost"
  fi
else
  info "$(wc -l < "$S/conffiles-modified") lokalt endrede conffiles, $(wc -l < "$S/conffile-leftovers") gamle .dpkg-/.ucf-filer"
fi
if [ -f /etc/sysctl.conf ] && grep -qEv '^[[:space:]]*(#|;|$)' /etc/sysctl.conf 2>/dev/null; then
  warn "/etc/sysctl.conf har aktive innstillinger – nyere procps (Debian 13+) ignorerer filen; flytt dem til /etc/sysctl.d/"
fi
if [ -f /etc/sysctl.conf.dpkg-bak ]; then
  warn "/etc/sysctl.conf.dpkg-bak finnes – flytt eventuelle egne innstillinger derfra til /etc/sysctl.d/"
fi

# ---------- HTTP-helsesjekk ----------
URLS=("$@")
# Linjeskift fra Windows (\r) og mellomrom rundt URL-en fjernes
[ -f "$STATE_DIR/urls" ] && mapfile -t -O "${#URLS[@]}" URLS < <(tr -d '\r' < "$STATE_DIR/urls" \
  | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -Ev '^(#|$)')
if (( ${#URLS[@]} )); then
  hdr "HTTP-helsesjekk"
  if have curl; then
    for u in "${URLS[@]}"; do
      code=$(curl -sk -o /dev/null -m 10 -w '%{http_code}' "$u")
      echo "$u $code" >> "$S/http"
      prev=''; is_post && prev=$(awk -v u="$u" '$1==u{print $2}' "$PRE/http" 2>/dev/null)
      msg="$u → $code${prev:+ (før: $prev)}"
      case $code in
        2??|3??) ok "$msg" ;;
        4??) case $prev in 2??|3??) fail "$msg – svarte OK før oppgraderingen" ;; *) warn "$msg" ;; esac ;;
        *) fail "$msg" ;;
      esac
    done
  else
    warn "curl mangler – kan ikke helsesjekke URL-er"
  fi
fi

# ---------- Etter oppgradering ----------
if is_post; then
  hdr "Prosesser med gamle biblioteker"
  if have needrestart; then
    svc=$(needrestart -r l -b 2>/dev/null | awk -F': ' '/^NEEDRESTART-SVC/{print $2}')
    if [ -n "$svc" ]; then warn "Tjenester kjører med gamle biblioteker – restart dem:"; indent <<<"$svc"
    else ok "Ingen tjenester med gamle biblioteker (needrestart)"; fi
  else
    stale=$(for m in /proc/[0-9]*/maps; do
              grep -qE '\.so[.0-9]* \(deleted\)$' "$m" 2>/dev/null && cat "${m%/maps}/comm" 2>/dev/null
            done | sort -u)
    if [ -n "$stale" ]; then warn "Prosesser som bruker slettede biblioteker (restart eller reboot):"; indent <<<"$stale"
    else ok "Ingen prosesser med slettede biblioteker"; fi
  fi

  hdr "Journal siden $JSINCE_TXT"
  errs=$(journalctl -b "${JSINCE[@]}" -p err -q --no-pager 2>/dev/null)
  nerr=$(grep -c . <<<"$errs")
  if (( nerr > 0 )); then info "$nerr meldinger med prioritet err+ siden $JSINCE_TXT – de siste:"; tail -n 8 <<<"$errs" | indent
  else ok "Ingen feilmeldinger i journalen siden $JSINCE_TXT"; fi
  aa=$(journalctl -k -b "${JSINCE[@]}" -q --no-pager 2>/dev/null | grep -c 'apparmor="DENIED"')
  if (( aa > 0 )); then warn "$aa AppArmor-avvisninger siden $JSINCE_TXT (journalctl -k -b | grep DENIED)"; fi

  hdr "Komponenter fra pre"
  # Komponenter som fantes i pre, men ikke lenger (f.eks. php-fpm8.1 etter release-oppgradering)
  for f in "$PRE"/*; do
    b=${f##*/}; [ "$b" = http ] && continue
    [ -f "$f" ] && [ ! -e "$S/$b" ] && warn "Øyeblikksbilde '$b' fra pre finnes ikke i post – komponenten er borte/byttet versjon"
  done
fi

# ---------- Oppsummering ----------
hdr "Oppsummering"
printf '  %d feil, %d advarsler\n  Øyeblikksbilder: %s\n  Logg: %s\n' "$FAIL" "$WARN" "$S" "$LOG"
(( FAIL )) && exit 2
(( WARN )) && exit 1
exit 0
