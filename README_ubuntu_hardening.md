# Ubuntu Hardening Script v3.8

Interaktivt, modulært skript for grunnleggende sikkerhetsherding av Ubuntu- og Debian-servere. Hvert steg er valgfritt, alle endrede filer tas backup av, og alt logges.

**Støttede versjoner:** Ubuntu 20.04, 22.04, 24.04 og 26.04 LTS, og Debian 12 og 13
(20.04 er ute av standard support og får kun sikkerhetsoppdateringer via ESM/Ubuntu Pro.)

> **Viktig:** SSH-innlogging med passord beholdes bevisst. Beskyttelse mot brute force håndteres i stedet av Fail2Ban, rate limiting i UFW, begrensninger i sshd og en streng passordpolicy.

---

## Innhold

- [Rask start](#rask-start)
- [Før du kjører](#før-du-kjører)
- [Hva skriptet gjør](#hva-skriptet-gjør)
- [Oppsummering etter kjøring](#oppsummering-etter-kjøring)
- [Filer som endres](#filer-som-endres)
- [Backup og tilbakerulling](#backup-og-tilbakerulling)
- [Viktige merknader](#viktige-merknader)
- [Feilsøking](#feilsøking)
- [Endringslogg](#endringslogg)

---

## Rask start

```bash
chmod +x ubuntu_hardening_3.8.sh
sudo ./ubuntu_hardening_3.8.sh
```

Skriptet spør før hvert steg. Svar `y`, `yes`, `j` eller `ja` (store og små bokstaver godtas). Trykker du bare Enter, brukes standardvalget som vises i klammer, f.eks. `[Y/n]`. Ctrl+D regnes aldri som et svar, men stopper skriptet.

**Kjøre på nytt:** Skriptet kan trygt kjøres flere ganger. Hvitelisten i Fail2Ban, `AllowGroups` og valgene for automatiske oppdateringer fra forrige kjøring er standardvalg. Skriv `none` for å fjerne hvitelisten eller `AllowGroups`.

**Brutt SSH-forbindelse:** Steget som pågår fullføres, og skriptet stopper ved neste spørsmål. Kjør det på nytt for resten.

---

## Før du kjører

- [ ] **Test på en testserver først.** Spesielt steg 5 (brannmur).
- [ ] **Ha minst én sudo-bruker med passord.** Root-innlogging over SSH blir slått av.
- [ ] **Hold SSH-sesjonen åpen** til du har testet en ny innlogging fra et annet vindu.
- [ ] **Kjenn til konsoll-tilgang** (KVM, iLO/iDRAC, hypervisor-konsoll eller cloud-konsoll) i tilfelle du låser deg ute.
- [ ] **Vit hvilke porter serveren trenger** utover SSH (web, applikasjoner, overvåking osv.).
- [ ] **Noter IP-adressene/nettene** dere administrerer fra (kontor, VPN, overvåking, backup). De kan hviteliste i Fail2Ban og brukes til å begrense SSH i UFW.
- [ ] **Bestem om serveren tåler automatisk reboot**, og i så fall når (steg 2).

---

## Hva skriptet gjør

| Steg | Navn | Standard | Kort beskrivelse |
|---|---|---|---|
| 1 | Oppdateringer og tidssynk | Ja | `apt full-upgrade` og sikrer at tidssynkronisering kjører |
| 2 | Automatiske oppdateringer | Ja | unattended-upgrades med valgfri automatisk reboot |
| 3 | Sikkerhetsverktøy | Ja | Fail2Ban og UFW |
| 4 | SSH | Ja | Root-innlogging av, begrensede forsøk og tidsavbrudd |
| 5 | Brannmur (UFW) | Ja | Deny incoming, rate-limitet SSH, valgfrie porter |
| 6 | Sysctl og core dumps | Ja | Nettverks- og kjerneherding, core dumps av |
| 7 | Passordpolicy | Ja | Minimum 14 tegn, 3 tegnklasser, sjekk av kontoer |
| 8 | Opprydding | Nei | Viser pakker som kan fjernes før `autoremove` |

### Steg 1 – Oppdateringer og tidssynk

- Kjører `apt-get full-upgrade` uten interaktive spørsmål og beholder eksisterende konfigurasjonsfiler (`--force-confold`).
- Hvis tidssynk allerede kjører (chrony, systemd-timesyncd, ntpsec eller ntp), endres ingenting. Ellers aktiveres chrony hvis det er installert, eventuelt systemd-timesyncd.
- Oppsummeringen viser om reboot kreves.

### Steg 2 – Automatiske oppdateringer

Installerer `unattended-upgrades` og `update-notifier-common`. Den siste lager `/var/run/reboot-required` etter kjerneoppdateringer (på Debian gjør `unattended-upgrades` det selv). Skriptet stiller to spørsmål:

| Spørsmål | Standard | Effekt |
|---|---|---|
| Også vanlige feilrettinger (`-updates`)? | Nei | Nei = kun sikkerhetsoppdateringer (på Debian også punktutgivelser, som er Debians standard). Ja = også `-updates`, som gir flere endringer uten tilsyn |
| Automatisk reboot når det kreves? | Nei | Ja = reboot på valgt tidspunkt (standard `03:30`, serverens lokale tid) |

**Hva som settes:**

| Innstilling | Verdi | Hvorfor |
|---|---|---|
| Oppdatere pakkelister, laste ned og installere | Daglig | Selve automatikken (`20auto-upgrades`) |
| `AutocleanInterval` | 7 dager | Rydder nedlastede pakker |
| `Remove-Unused-Kernel-Packages` | true | Gamle kjerner fyller ikke opp `/boot` |
| `Remove-New-Unused-Dependencies` | true | Fjerner avhengigheter som ble overflødige ved oppdateringen |
| `Remove-Unused-Dependencies` | **false** | Eldre ubrukte pakker fjernes bare manuelt (steg 8) |
| `Automatic-Reboot` | ditt valg | Reboot når `/var/run/reboot-required` finnes |
| `Automatic-Reboot-WithUsers` | true | Hindrer at en glemt SSH-sesjon blokkerer rebooten |
| `Automatic-Reboot-Time` | ditt valg | Tidspunkt for reboot |

**Tidspunkt:** Ubuntu og Debian installerer normalt oppdateringer mellom 06:00 og 07:00. Velger du automatisk reboot, flytter skriptet installasjonen til **ca. 2 timer før reboot** (+0–60 min tilfeldig forsinkelse). Da skjer både oppdatering og reboot samme natt, og ikke i arbeidstiden. Eksempel: reboot 03:30 gir installasjon 01:30–02:30.

**Verifisering:**
- Skriptet sjekker med `apt-config dump` at verdiene faktisk gjelder og ikke overstyres av andre filer.
- Det sjekker at `apt-daily.timer` og `apt-daily-upgrade.timer` kjører.
- Til slutt kjøres `unattended-upgrade --dry-run`, som viser hvilke kilder som er tillatt.

### Steg 3 – Sikkerhetsverktøy

- Installerer `fail2ban` og `ufw`. Er steg 1 hoppet over, kjøres `apt-get update` én gang før første installasjon.
- Oppretter en egen Fail2Ban-jail for SSH i `/etc/fail2ban/jail.d/hardening-sshd.conf`:

| Innstilling | Verdi | Betydning |
|---|---|---|
| `maxretry` | 3 | Feilede forsøk før utestengelse |
| `findtime` | 10m | Tidsvinduet forsøkene telles innenfor |
| `bantime` | 1h | Første utestengelse |
| `bantime.increment` | true | Gjengangere får doblet tid … |
| `bantime.maxtime` | 1w | … opp til maks én uke |
| `ignoreip` | valgfritt | IP-er/nett som aldri utestenges. Mellomrom eller komma mellom verdiene; ugyldige verdier (f.eks. `n`) hoppes over med en advarsel |

SSH-porten hentes automatisk fra sshd. `journalmatch` inkluderer også `_COMM=sshd-auth` (OpenSSH 10+ på Ubuntu 26.04 LTS og Debian 13), slik at feilede innloggingsforsøk fortsatt fanges opp. Konfigurasjonen testes med `fail2ban-client -t` og rulles tilbake hvis den feiler.

> **Tips:** Legg IP-adressene til overvåking, backup og andre systemer som logger inn via SSH i `ignoreip`. Ellers kan en feilkonfigurert tjeneste stenge seg selv ute.

### Steg 4 – SSH

Følgende settes (passordinnlogging beholdes):

| Innstilling | Verdi | Hvorfor |
|---|---|---|
| `PermitRootLogin` | no | Root kan ikke logge inn direkte |
| `PasswordAuthentication` | yes | Beholdes bevisst |
| `PermitEmptyPasswords` | no | Kontoer uten passord slipper aldri inn |
| `MaxAuthTries` | 3 | Færre passordforsøk per tilkobling |
| `LoginGraceTime` | 30 | 30 sekunder på å fullføre innlogging |
| `MaxStartups` | 10:30:60 | Begrenser parallelle uautentiserte forsøk |
| `ClientAliveInterval` | 300 | Sjekker om klienten lever hvert 5. minutt |
| `ClientAliveCountMax` | 2 | Døde sesjoner kobles fra etter ca. 10 min |
| `X11Forwarding` | no | Unødvendig på servere |
| `AllowGroups` | valgfritt | Bare medlemmer av angitte grupper får logge inn |
| `PerSourcePenaltyExemptList` | fra `ignoreip` | Kun OpenSSH 9.8+ (Ubuntu 26.04+, Debian 13): unntar hvitelistede IP-er fra OpenSSH sine innebygde straffetiltak |

- Mangler `sudo` (vanlig på Debian når root fikk passord i installasjonen), tilbyr skriptet å installere det. Uten `sudo` trenger administratorene root-passordet når root-innlogging er av. Husk at brukeren må være medlem av `sudo`-gruppen.
- Bruker drop-in-filen `00-hardening.conf` når `sshd_config` har `Include`. Ellers legges en merket blokk øverst i `sshd_config`. sshd bruker *første* verdi den finner, så innstillingene må komme først.
- `ClientAlive*` kobler bare fra døde forbindelser, ikke aktive sesjoner som står i ro.
- Konfigurasjonen testes med `sshd -t` før reload, og effektive verdier verifiseres med `sshd -T` etterpå. Ved syntaksfeil rulles alt tilbake.
- `AllowGroups` blir ikke satt hvis gruppen ikke finnes eller brukeren som kjører skriptet ikke er medlem, for å unngå utestengelse.
- Var passordinnlogging **av** fra før (f.eks. cloud-images med `50-cloud-init.conf`), opplyser skriptet om at den nå slås på (som info, ikke advarsel). Dette er bevisst – se *Passord-SSH* under.

### Steg 5 – Brannmur (UFW)

- Alle valg samles inn **før** brannmuren endres. Ugyldig input avbryter derfor aldri midt i konfigurasjonen.
- Standard: deny incoming, allow outgoing.
- SSH åpnes på faktisk port(er) fra sshd:
  - **Uten kildebegrensning:** `ufw limit` (maks 6 tilkoblinger per 30 sekunder per IP).
  - **Med kildebegrensning:** kun angitte IP-er/nett slipper til. Dette er det mest effektive tiltaket når passord brukes.
- Valgfritt: HTTP/HTTPS og ekstra porter (`8080`, `3000/tcp`, `60000:61000/udp`). Portområder krever protokoll.
- Hvis du er koblet til via SSH og velger å ikke åpne SSH, må du skrive `YES` for å bekrefte.
- Eksisterende regler vises, og du må bekrefte før de nullstilles.

### Steg 6 – Sysctl og core dumps

Skrives til `/etc/sysctl.d/99-hardening.conf`:

| Område | Innstillinger |
|---|---|
| Reverse path filter | `rp_filter = 2` (loose) som standard, `1` (strict) som valg. Strict settes også på eksisterende kort med en gang, siden kjernen bruker den høyeste av `all` og kortets egen verdi |
| Source routing | Av for IPv4 og IPv6 |
| ICMP redirects | Tas ikke imot (IPv4/IPv6) og sendes ikke |
| ICMP/TCP | Ignorer broadcast-ping og falske feilmeldinger, SYN cookies, RFC 1337 |
| TCP timestamps | `1` (standard) – settes eksplisitt for å oppheve v3.3 |
| Kjerneinfo | `kptr_restrict = 2`, `dmesg_restrict = 1`, `unprivileged_bpf_disabled = 1` |
| Core dumps | `fs.suid_dumpable = 0`, hard limit 0 og systemd-coredump av |

### Steg 7 – Passordpolicy

- Installerer `libpam-pwquality` med:
  - minimum 14 tegn
  - minst 3 tegnklasser
  - maks 3 like tegn på rad
  - sjekk mot ordbok og brukernavn
  - gjelder også root
- Gjelder kun **nye** passord. Eksisterende passord kontrolleres ikke.
- Viser kontoer med tomme passord og tilbyr å låse dem.
- Lister alle kontoer som kan logge inn med passord, til gjennomgang.

### Steg 8 – Opprydding

Viser hvilke pakker `apt autoremove` vil fjerne og spør før noe slettes. Standardsvaret er nei.

---

## Oppsummering etter kjøring

Til slutt viser skriptet:

- status for hvert steg
- AppArmor-status
- Docker-advarsel (hvis Docker er installert)
- om reboot kreves
- antall advarsler
- hvor backup og logg ligger

Hvis automatiske oppdateringer er satt opp, vises en egen seksjon:

```
-------------------------------------------------------
 AUTOMATIC UPDATES
-------------------------------------------------------
 Settings           : /etc/apt/apt.conf.d/52-hardening-unattended-upgrades
 Schedule           : /etc/apt/apt.conf.d/20auto-upgrades
 Install time       : /etc/systemd/system/apt-daily-upgrade.timer.d/hardening.conf
 Auto reboot        : Yes, at 03:30 when required
 Next install run   : Wed 2026-12-16 01:47:12 CET
 Log                : /var/log/unattended-upgrades/unattended-upgrades.log
 Test               : sudo unattended-upgrade --dry-run --debug
```

Hvis Fail2Ban-jailen er satt opp, vises også en egen Fail2Ban-seksjon med det du trenger hvis utestengelser rammer legitime brukere eller tjenester:

```
-------------------------------------------------------
 FAIL2BAN - if bans block legitimate users or services
-------------------------------------------------------
 Jail config        : /etc/fail2ban/jail.d/hardening-sshd.conf
 Whitelist (now)    : 127.0.0.1/8 ::1 10.0.0.0/8
 Add to whitelist   : edit 'ignoreip' in the file above, then run
                      sudo fail2ban-client reload
 Show banned IPs    : sudo fail2ban-client status sshd
 Unban one IP       : sudo fail2ban-client set sshd unbanip <IP>
 Unban all          : sudo fail2ban-client unban --all
 Ban history        : /var/log/fail2ban.log
```

---

## Filer som endres

| Fil | Steg |
|---|---|
| `/etc/apt/apt.conf.d/20auto-upgrades` | 2 |
| `/etc/apt/apt.conf.d/52-hardening-unattended-upgrades` | 2 |
| `/etc/systemd/system/apt-daily-upgrade.timer.d/hardening.conf` | 2 (kun ved automatisk reboot) |
| `/etc/fail2ban/jail.d/hardening-sshd.conf` | 3 |
| `/etc/ssh/sshd_config.d/00-hardening.conf` *eller* blokk i `/etc/ssh/sshd_config` | 4 |
| `/etc/ufw/*` | 5 |
| `/etc/sysctl.d/99-hardening.conf` | 6 |
| `/etc/security/limits.d/99-hardening.conf` | 6 |
| `/etc/systemd/coredump.conf.d/99-hardening.conf` | 6 (kun hvis systemd-coredump er installert) |
| `/etc/security/pwquality.conf.d/99-hardening.conf` | 7 |
| `/var/log/ubuntu-hardening.log` | Logg for alle kjøringer (kun root, `600`) |
| `/root/hardening-backup-<tidsstempel>/` | Backup av alt som endres |

Alle filer skriptet oppretter er merket med `Managed by Ubuntu Hardening Script v3.8`. Skriptet endrer **ikke** `/etc/fstab` eller distribusjonens `50unattended-upgrades`.

---

## Backup og tilbakerulling

Hver kjøring lager en egen backupmappe, `/root/hardening-backup-ÅÅÅÅMMDD_TTMMSS/`, der filene ligger med full sti. Eksempler på manuell tilbakerulling:

```bash
B=/root/hardening-backup-20261111_060000   # bytt til riktig mappe

# Automatiske oppdateringer
sudo rm -f /etc/apt/apt.conf.d/52-hardening-unattended-upgrades
sudo rm -f /etc/systemd/system/apt-daily-upgrade.timer.d/hardening.conf
sudo cp -a $B/etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/ 2>/dev/null
sudo systemctl daemon-reload && sudo systemctl restart apt-daily-upgrade.timer

# Avbryte en planlagt reboot (f.eks. i natt)
sudo shutdown -c

# SSH (drop-in)
sudo rm /etc/ssh/sshd_config.d/00-hardening.conf
sudo cp -a $B/etc/ssh/sshd_config.d/. /etc/ssh/sshd_config.d/ 2>/dev/null
sudo sshd -t && sudo systemctl reload ssh

# Fail2Ban
sudo rm /etc/fail2ban/jail.d/hardening-sshd.conf && sudo fail2ban-client reload

# UFW (tidligere regler)
sudo cp -a $B/etc-ufw/. /etc/ufw/ && sudo ufw reload
cat $B/ufw_status_before.txt               # slik så det ut før

# Sysctl
sudo rm /etc/sysctl.d/99-hardening.conf && sudo sysctl --system
```

Merk at noen sysctl-verdier beholder sin nåværende verdi til neste reboot, selv om filen fjernes.

---

## Viktige merknader

**Automatisk reboot.** Gir kort nedetid om natten når en oppdatering krever det, typisk etter kjerneoppdateringer noen ganger i måneden. Slå det kun på for servere som tåler det og starter tjenestene sine selv. For klynger eller servere med lastbalanserer: gi nodene **ulike** reboot-tidspunkt, slik at ikke alle går ned samtidig. Uten automatisk reboot må dere selv følge med på `/var/run/reboot-required`.

**Tjenester restartes automatisk.** På Ubuntu 22.04+ restarter `needrestart` berørte tjenester (f.eks. nginx, apache, php-fpm) etter oppdateringer, også uten reboot. Det gir et lite avbrudd i oppdateringsvinduet.

**`-updates`.** Gir flere og større endringer uten tilsyn enn bare sikkerhetsoppdateringer. Vanligvis trygt på Ubuntu LTS, men vurder kun sikkerhetsoppdateringer på kritiske servere.

**Kjerneoppdateringer på Debian.** Det er bare kjerneoppdateringer som setter `/var/run/reboot-required` på Debian. Automatisk reboot utløses derfor ikke av f.eks. nye `libc6` alene.

**Docker omgår UFW.** Porter publisert med `-p` åpnes via Dockers egne iptables-regler, uavhengig av UFW. Bind containere til `127.0.0.1` eller bruk `DOCKER-USER`-kjeden. Skriptet advarer hvis Docker er installert.

**Strict `rp_filter` (1).** Kan bryte asymmetrisk ruting, maskiner med flere nettverkskort, VPN og container-nettverk. Bruk kun på enkle servere med ett nettverkskort. Skriptet advarer hvis IP forwarding er på.

**`unprivileged_bpf_disabled = 1`** kan ikke settes tilbake til 0 uten reboot.

**Servere som har kjørt v3.3** kan ha en `tmpfs /run/shm …`-linje i `/etc/fstab`. v3.4 og nyere rører ikke fstab. Ønsker du å fjerne linjen, kommenter den ut manuelt og kontroller med `sudo findmnt --verify`.

**Passord-SSH.** Den sterkeste kombinasjonen er:
1. SSH begrenset til kjente IP-er i UFW
2. Fail2Ban
3. Sterke passord
4. `AllowGroups`

Vurder også TOTP-2FA (`libpam-google-authenticator`) i tillegg til passord.

**Videre herding.** Skriptet dekker et grunnleggende nivå. For CIS-samsvar, se *Ubuntu Security Guide* (`usg`, via Ubuntu Pro). For revisjon av resultatet kan Lynis brukes.

---

## Feilsøking

| Problem | Sjekk |
|---|---|
| Låst ute av SSH | Logg inn via konsoll, sjekk `ufw status` og `fail2ban-client status sshd`, og rull tilbake SSH-config fra backup |
| Bruker eller tjeneste er utestengt | `sudo fail2ban-client set sshd unbanip <IP>`, og legg IP-en i `ignoreip` i `/etc/fail2ban/jail.d/hardening-sshd.conf` |
| Mange utestengelser samtidig | `sudo fail2ban-client unban --all` og sjekk `/var/log/fail2ban.log` for årsak |
| Oppdateringer installeres ikke | `systemctl list-timers 'apt-daily*'`, `apt-config dump \| grep -i unattended` og `/var/log/unattended-upgrades/unattended-upgrades.log` |
| Serveren rebooter ikke etter kjerneoppdatering | Sjekk `apt-config dump \| grep Automatic-Reboot`, at `/var/run/reboot-required` finnes, og loggen over |
| Uventet reboot | `last -x reboot` (eller `wtmpdb last` på 26.04) og `/var/log/unattended-upgrades/unattended-upgrades.log` |
| SSH-innstilling har ikke effekt | `sudo sshd -T \| grep -i <innstilling>` – en annen fil i `sshd_config.d/` kan overstyre |
| Fail2Ban-jail kjører ikke | `sudo fail2ban-client -t` og `sudo journalctl -u fail2ban` |
| Nettverksproblemer etter steg 6 | Sett `rp_filter = 2` i `/etc/sysctl.d/99-hardening.conf` og kjør `sudo sysctl --system` |
| Se hva som skjedde | `/var/log/ubuntu-hardening.log` – søk etter `[!]` for advarsler |

---

## Endringslogg

### v3.8

**Nytt**
- Støtte for Debian 12 og 13.
- Tidligere valg er standard når skriptet kjøres på nytt: hviteliste, `AllowGroups`, `-updates`, automatisk reboot og tidspunkt.
- Tilbyr å installere `sudo` hvis det mangler.

**Rettet**
- Lukket input (Ctrl+D, brutt forbindelse) ble tolket som standardsvar, så nesten alle stegene ble kjørt.
- Hvitelisten i Fail2Ban og `AllowGroups` ble nullstilt når skriptet ble kjørt på nytt med bare Enter.
- SSH-sesjonen ble ikke oppdaget gjennom `sudo` på Ubuntu 26.04, så sperren mot å stenge SSH ute uteble.
- Brutt SSH-forbindelse kunne stoppe skriptet midt i et steg.
- Steg 6 ga «WARNINGS» på Ubuntu 20.04 og 22.04 på grunn av distribusjonens egne sysctl-filer. Nå kontrolleres det at skriptets egne verdier faktisk gjelder, og overstyrte verdier meldes.
- Kommandoen for å gjenopprette SSH-filer fra backup i denne README-en virket ikke for vanlige brukere.

### v3.7

**Nytt**
- Støtte for Ubuntu 26.04 LTS og OpenSSH 10+: Fail2Ban `journalmatch` inkluderer `_COMM=sshd-auth`, og hvitelistede IP-er fra Fail2Ban legges automatisk til `PerSourcePenaltyExemptList` når `sshd` støtter det (OpenSSH 9.8+).

**Rettet**
- Trimmer innledende/etterfølgende mellomrom i valgt reboot-tidspunkt og `AllowGroups`.
- Kjører `systemctl unmask` på `apt-daily.timer` og `apt-daily-upgrade.timer` før aktivering, i tilfelle de var maskert.
- Viser siste feillinjer fra `unattended-upgrade --dry-run` hvis testen feiler.
- Case-insensitiv sjekk av `Automatic-Reboot` (`True`/`true`) i oppsummeringen.
- Fjernet ubrukt `install_time`-variabel og rydder opp tom `apt-daily-upgrade.timer.d`-mappe når automatisk reboot slås av.

### v3.6

**Rettede feil**
- Automatiske oppdateringer ble bare delvis satt opp: `20auto-upgrades` ble kun skrevet hvis den manglet, uten automatisk reboot, fjerning av gamle kjerner eller kontroll av timerne.

**Nytt**
- Eget steg 2 for automatiske oppdateringer, med valgfri automatisk reboot og valgfri `-updates`.
- Oppdateringer installeres ca. 2 timer før reboot-tidspunktet, slik at begge skjer samme natt.
- Gamle kjerner fjernes automatisk.
- Verifisering med `apt-config dump`, timer-sjekk og `unattended-upgrade --dry-run`.
- Egen seksjon for automatiske oppdateringer i oppsummeringen.

**Endret**
- Stegene er nummerert på nytt (8 steg). Fail2Ban og UFW installeres nå i steg 3.

### v3.5

**Rettede feil**
- Steg 5 endte alltid med «Applied with WARNINGS»: nøkkelnavnet `icmp_ignore_bogus_error_responses` inneholder ordet «error». Nå teller bare feilmeldinger fra sysctl (stderr).
- Ugyldige verdier i Fail2Ban-whitelisten (f.eks. `n`) havnet rett i `ignoreip`. Nå valideres hver verdi.
- `apt-get install` kunne feile når steg 1 ble hoppet over (utdaterte pakkelister).
- Strict `rp_filter` virket ikke på eksisterende nettverkskort før reboot.
- `limits.d`- og `coredump.conf.d`-filene ble ikke tatt backup av før de ble overskrevet.
- Slutten av loggen kunne komme etter at prompten var tilbake.

**Endret**
- Melding når passordinnlogging var av fra før og nå slås på.
- Loggfilen er nå kun lesbar for root.

### v3.4

**Rettede feil**
- UFW-statussjekken traff også «inactive».
- Svar med stor `Y` ble ignorert for SSH i UFW, noe som kunne låse deg ute.
- Ugyldig input for ekstra porter kunne avbryte skriptet med brannmuren av.
- SSH drop-in het `99-…` og kunne overstyres av andre filer (sshd bruker første verdi).
- `sshd -t` kunne feile feilaktig på 24.04 med socket-aktivering.
- Installasjon av systemd-timesyncd kunne fjerne chrony.
- `MaxAuthTries` ble ikke satt på eldre systemer.

**Endret**
- Steget for delt minne (`/run/shm` i fstab) er fjernet. Det ga lite gevinst i forhold til risikoen for at applikasjoner slutter å virke.
- `tcp_timestamps = 0` er fjernet (utdatert råd som gir dårligere ytelse).
- `rp_filter` er loose som standard.
- `apt upgrade` er erstattet med `full-upgrade`.
- Versjon leses fra `/etc/os-release`.
- Alle steg er valgfrie og har standardsvar.
- Nøytral navngivning, uten firmanavn.

**Nytt**
- Logging til fil og samlet backupmappe.
- Strengere Fail2Ban-jail med økende utestengelse.
- Utvidede SSH-begrensninger og valgfri `AllowGroups`.
- Rate-limitet SSH og valgfri kildebegrensning i UFW.
- Flere sysctl-innstillinger (IPv6, send_redirects, kjerneinfo).
- Core dumps er slått av.
- Passordpolicy.
- Opprydding viser pakkene før sletting.
- Oppsummeringen viser AppArmor-status, Docker-advarsel, behov for reboot og antall advarsler.
- Oppsummeringen viser hvor Fail2Ban-filen ligger, gjeldende whitelist og kommandoer for å oppheve utestengelser.
- Automatisk opprydding av SSH- og sysctl-filer fra v3.3.

### v3.3
Første versjon med oppsummeringsrapport.
