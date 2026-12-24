# Incident Triage Script v1.3

Skript for **mistanke om innbrudd** på en Linux-server. Det sikrer bevis i riktig rekkefølge, leter etter kjente tegn på kompromittering og pakker alt i ett arkiv med SHA-256-sjekksum. Skriptet stopper ingenting, endrer ingen konfigurasjon og kontakter ikke nettet.

**Støttede systemer:** Ubuntu/Debian og RHEL-familien (RHEL, Rocky, Alma, CentOS Stream)

> **Viktig:** Hvis angriperen har root, kan systemverktøyene lyve. Et rent resultat betyr «ingenting funnet», ikke «ingenting der». Skriptet er triage og bevissikring, ikke full etterforskning.

---

## Innhold

- [Før du kjører](#før-du-kjører)
- [Rask start](#rask-start)
- [Hva skriptet gjør](#hva-skriptet-gjør)
- [Funn og alvorlighetsgrad](#funn-og-alvorlighetsgrad)
- [Resultatet](#resultatet)
- [Etter kjøring](#etter-kjøring)
- [Begrensninger](#begrensninger)
- [Endringslogg](#endringslogg)

---

## Før du kjører

- [ ] **Ikke start på nytt eller slå av serveren.** Prosesser, nettverksforbindelser og minne går tapt.
- [ ] **Ikke rydd først.** Ikke slett filer, drep prosesser eller endre passord før bevis er sikret.
- [ ] **Isoler nettverket utenfra** om nødvendig: switch, hypervisor eller security group i skyen. Ikke via brannmuren på serveren, den kan være manipulert.
- [ ] **Bruk ekstern disk eller USB** hvis mulig (`-o /mnt/usb`). Å skrive til den mistenkte disken kan overskrive slettede spor. Også midlertidige filer skrives dit, ikke til `/tmp`. FAT32/exFAT fungerer, men har ikke Unix-rettigheter (skriptet sier fra).
- [ ] **Overfør skriptet fra en ren maskin**, og sjekk at det er uendret (`sha256sum`).

---

## Rask start

```bash
sudo ./incident_triage_1.3.sh -o /mnt/usb -d 14
```

| Valg | Betydning |
|---|---|
| `-o DIR` | Hvor saksmappen skrives (standard `/root`) |
| `-d DAGER` | Hvor langt tilbake «nylig endret» gjelder (standard 7) |
| `-h` | Hjelp |

Velg `-d` så det dekker perioden før mistanken oppsto. Kjøretid er typisk 1–5 minutter (lengre på RHEL på grunn av `rpm -Va`).

---

## Hva skriptet gjør

Rekkefølgen følger vanlig praksis: det som forsvinner raskest, samles først.

| # | Steg | Innhold |
|---|---|---|
| 0 | Verktøy | SHA-256 av `ps`, `ss`, `ls`, `find`, `sshd` (inkl. `sshd-session`/`sshd-auth`), `sudo`, `bpftool`, `wtmpdb`/`lastlog2` m.fl. Sjekkes mot pakkene i steg 7 |
| 1 | System | Tid (lokal og UTC), oppetid, kjerne, oppstarter, monteringer |
| 2 | Prosesser | Full prosessliste og tre, åpne filer (`lsof`), kjørbar fil og arbeidsmappe per prosess |
| 3 | Nettverk | Alle forbindelser med prosess, lyttende porter, ARP, ruter, DNS, brannmurregler |
| 4 | Sesjoner og kontoer | Innloggede (`who`/`loginctl`), `last`/`wtmpdb`, `lastb`/`lslogins`, `lastlog`/`lastlog2`, kontoer, sudoers (inkl. `/etc/sudoers-rs`), passordstatus (**ingen hasher kopieres**) |
| 5 | SSH | `sshd -T`, alle `authorized_keys` (inkl. `AuthorizedKeysFile`-globs på OpenSSH 10+) med innhold, fingeravtrykk og tidsstempler |
| 6 | Persistens | Cron, at, systemd-enheter, drop-ins (`*.service.d/*.conf`) og -generatorer, Polkit-regler, rc.local, init.d, skall-oppstartsfiler, `ld.so.preload`, PAM, kjernemoduler, lastede eBPF-programmer/-maps (`bpftool`), modprobe, udev, motd, pakkebehandler-hooks |
| 7 | Filsystem | Pakkekontroll, filer uten pakke, SUID/SGID, capabilities, `/tmp`, `/var/tmp`, `/dev/shm`, `/dev`, nylig endrede filer, web shells |
| 8 | Logger | Kopi av auth/secure, syslog/messages, wtmp/btmp samt `wtmpdb`/`lastlog2` SQLite-databaser, audit og fail2ban-logger, journal for perioden, innloggingsoppsummering, skallhistorikk |
| 9 | Containere | Docker/Podman med privilegier, nettverk og monteringer |

---

## Funn og alvorlighetsgrad

**HIGH: undersøk med en gang**
- Prosess som kjører fra `/tmp`, `/dev/shm` o.l., fra minnet (memfd) eller fra en slettet fil utenfor systemmapper
- Prosess som finnes i `/proc` men er skjult for `ps` (rootkit)
- Prosess med `LD_PRELOAD`, eller `/etc/ld.so.preload` i bruk
- Andre kontoer enn root med UID 0, kontoer med tomt passord
- Systemverktøy eller binærfiler/biblioteker som avviker fra pakken
- SUID/SGID-filer eller filer med capabilities uten pakke
- SUID/SGID-filer som er nylig endret, unntatt kjente programmer (`sudo`, `passwd`, `mount` osv.) som er identiske med pakken
- PAM-moduler uten pakke
- ELF-filer i temp-mapper, vanlige filer i `/dev`, mapper med navn som `...`
- Mistenkelige mønstre i egne systemd-enheter og drop-ins (f.eks. `ExecStartPost=` i `override.conf`)
- Vellykket SSH-innlogging fra IP med 5+ feilede forsøk
- Mulige web shells
- Historikkfil koblet til `/dev/null`

**MEDIUM: gå gjennom**
- Kontoer, `passwd`/`shadow`/`sudoers` (inkl. `/etc/sudoers-rs`), Polkit-regler, `authorized_keys`, cron, systemd-enheter, PAM eller skall-oppstartsfiler endret i perioden
- Cron-, motd-, init-, Polkit- eller systemd-filer uten pakke
- Mistenkelige mønstre (`curl`, `wget`, `/dev/tcp`, `bash -i`, `base64 -d`, `unset HISTFILE` …) i cron og oppstartsfiler
- `/etc/ssh/sshrc` eller `~/.ssh/rc`, `AuthorizedKeysCommand`
- Kjernemoduler uten pakke (DKMS-drivere er også uten pakke)
- Systemkontoer med både skall og passord
- Grensesnitt i promiskuøs modus
- Tomme loggfiler (slettet logg?)

**LOW: til informasjon**
- Prosesser som kjører slettet binærfil i systemmapper (normalt etter oppdatering til tjenesten startes på nytt)
- Nylig endrede filer som er identiske med pakken, samlet i ett funn (normalt etter installasjon og oppdateringer). Listen ligger i `07_recent_package_files.txt`
- rc.local med innhold, privilegerte containere, endrede bruker-oppstartsfiler

Funn er **spor å følge opp, ikke bevis**. Endringer i perioden kan være helt legitime (oppdateringer, admin-arbeid). Sammenlign med det dere vet ble gjort.

**Nylig endret, men uendret innhold.** Cron-filer, systemd-enheter, PAM, sudoers, skall-oppstartsfiler, Polkit-regler og SUID-filer som er endret i perioden, sammenlignes med pakkens sjekksummer. Bare de som avviker, eller ikke kan kontrolleres, vises enkeltvis. `dpkg` kontrollerer ikke rettigheter, så en ny SUID-bit på et vanlig program (f.eks. `bash` eller `find`) meldes alltid som HIGH. En angriper med root kan også endre sjekksummene i `/var/lib/dpkg`, så se gjennom listen ved reell mistanke.

Tidsstempler sjekkes både på *mtime* og *ctime*. Angripere endrer ofte mtime for å skjule seg, mens ctime er vanskeligere å forfalske.

---

## Resultatet

```
ir_<host>_<tid>/
├── 00_FINDINGS.txt          ← start her
├── 00_collection_log.txt    ← alt som skjedde under kjøringen
├── 00_tool_hashes.txt
├── 01_system.txt … 09_containers.txt
├── logs/                    ← kopierte logger og journal
├── histories/               ← skallhistorikk per bruker
└── SHA256SUMS
ir_<host>_<tid>.tar.gz
ir_<host>_<tid>.tar.gz.sha256
```

Mappe og filer har rettigheter `700`/`600` (ikke på FAT32/exFAT). `.sha256`-filen inneholder bare filnavnet, så den kan kontrolleres hvor som helst arkivet og sjekksumfilen ligger sammen:

```bash
sha256sum -c ir_<host>_<tid>.tar.gz.sha256
cd ir_<host>_<tid> && sha256sum -c SHA256SUMS
```

Loggingen stoppes før arkivet lages, så `00_collection_log.txt` i arkivet er komplett. Linjene om arkivet og sjekksummen vises bare på skjermen.

---

## Etter kjøring

1. **Kopier arkivet bort fra serveren** og kontroller SHA-256.
2. **Les `00_FINDINGS.txt`**, HIGH først.
3. **Ved HIGH-funn:** ta minnedump (f.eks. AVML eller LiME) og diskimage før noe ryddes, og involver sikkerhetsteamet.
4. **Bytt passord og nøkler fra en ren maskin**, ikke fra serveren.
5. **Bekreftet innbrudd:** bygg serveren på nytt. En renset server kan fortsatt ha skjulte bakdører.

---

## Begrensninger

- **Rootkit på kjernenivå** kan skjule prosesser, filer og forbindelser for alle verktøy på serveren. Til det trengs minneanalyse (Volatility) eller undersøkelse av disken fra et annet system.
- **Logger kan være manipulert.** Skriptet varsler om tomme logger, men ikke om enkeltlinjer som er fjernet. Sentral logging (syslog-server, SIEM) er det eneste som virkelig beskytter mot dette.
- **Kun det som finnes nå.** Slettede filer gjenopprettes ikke.
- **Noen funn har naturlige forklaringer**: DKMS-moduler, egne verktøy i `/usr/bin`, pakker som endrer egne filer, oppdateringer i perioden.
- Skriptet oppretter `/run/sshd` hvis den mangler (kreves av `sshd -T`). Den ligger i minnet og påvirker ikke disken.

---

## Endringslogg

### v1.3

**Rettet**
- Vanlige pakkeoppdateringer ga mange falske HIGH- og MEDIUM-funn. En nyinstallert server fikk 16–17 HIGH for `sudo`, `passwd` o.l. Umodifiserte pakkefiler samles nå i ett LOW-funn.
- Programmer i `sbin` ble ikke funnet etter `su` uten `-` på Debian.

### v1.2

**Nytt**
- Støtte for Ubuntu 26.04 LTS og Debian 13 (utmp/Y2038-overgangen): samler inn `loginctl list-sessions`, `wtmpdb last`, `lastlog2`, `lslogins -L`/`--failed`, samt SQLite-databasene `/var/lib/wtmpdb/wtmp.db*` og `/var/lib/lastlog/lastlog2.db*`.
- Støtte for `sudo-rs` (`/etc/sudoers-rs`) i sudoers-innsamling og sjekk av nylige endringer.
- Støtte for OpenSSH 10+: glob-utvidelse i `AuthorizedKeysFile` og SHA-256-hashing av `sshd-session` og `sshd-auth`.
- Samler inn lastede eBPF-programmer og -maps via `bpftool prog show` / `bpftool map show` i `06_kernel_modules.txt` (når `bpftool` er installert).
- Samler inn og sjekker Polkit-regler (`/etc/polkit-1/rules.d/*` og `/etc/polkit-1/localauthority/*/*`) for filer uten pakke og nylige endringer.

### v1.1

**Rettet**
- `.sha256`-filen inneholdt full sti, så `sha256sum -c` feilet etter at arkivet var kopiert til en annen maskin.
- `tar` kunne lese loggen mens den ble skrevet («file changed as we read it»). Da ble arkivet meldt som mislykket og sjekksummen manglet.
- `-o /root/` (skråstrek til slutt) eller en relativ sti gjorde at saksmappen selv ble listet som «nylig endret».
- Skriptet stoppet på FAT32/exFAT-minnepinner fordi `chmod` feiler der.
- Midlertidige filer (bl.a. kopi av auth-loggene) ble skrevet til `/tmp` på den mistenkte disken.
- En kortlivet prosess kunne gi falsk HIGH «hidden from ps».
- Kopiering av innhold og historikk kunne henge eller kopiere mapper ved symlenker til FIFO-er, enheter eller mapper.
- Stier med mellomrom ble kuttet i pakkekontrollen, SUID-, capabilities- og «nylig endret»-listene.
- PAM-moduler ble sjekket to ganger på merged-`/usr`-systemer.
- Skriptet kunne henge og vente på tastaturet når `/etc/modprobe.d` manglet eller var tom (tom glob ga `grep` uten filer). Stdin er nå koblet fra.

**Nytt**
- systemd drop-ins (`*.service.d/*.conf`), også per bruker, samles inn og skannes.
- `/etc/cron.d` sjekkes for filer uten pakke, og cron.hourly/daily/weekly/monthly for mistenkelige mønstre og nylige endringer.
- «Nylig endret» dekker også `/bin`, `/sbin`, `/lib` og `/lib64` på systemer der de ikke er symlenker.
