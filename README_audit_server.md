# Server Audit Script v3.4

Skript for å kartlegge en Linux-server: hvem som har tilgang, hva som kjører, hva som skjer automatisk og hva som er endret utenom pakkesystemet. Skriptet **endrer ingenting** på serveren. Hver kjøring lagrer en baseline, og neste kjøring viser hva som har endret seg siden sist.

**Støttede systemer:** Ubuntu/Debian og RHEL-familien (RHEL, Rocky, Alma, CentOS Stream)

> **Bruk:** Overta en ukjent server, dokumentere før og etter herding, oppdage avdrift over tid, planlegge migrering, og som dokumentasjon ved revisjon. Ved mistanke om innbrudd: bruk `incident_triage_1.3.sh` i stedet.

---

## Innhold

- [Rask start](#rask-start)
- [Valg](#valg)
- [Hva skriptet sjekker](#hva-skriptet-sjekker)
- [Java og Log4j](#java-og-log4j)
- [Funn](#funn)
- [Endringer siden forrige kjøring](#endringer-siden-forrige-kjøring)
- [Filer som skrives](#filer-som-skrives)
- [Viktige merknader](#viktige-merknader)
- [Endringslogg](#endringslogg)

---

## Rask start

```bash
chmod +x audit_server_3.4.sh
sudo ./audit_server_3.4.sh
```

Typisk kjøretid er under ett minutt. Pakkekontrollen på RHEL (`rpm -Va`) kan ta flere minutter. Bruk `-f` for å hoppe over den. Log4j-skanningen tar lengre tid på servere med mange Java-applikasjoner. Bruk `-j` for å hoppe over den.

**Anbefalt rekkefølge med de andre skriptene:**

```
netsetup_2.2.sh  →  audit_server_3.4.sh  →  ubuntu_hardening_3.8.sh  →  audit_server_3.4.sh
```

Den første rapporten viser hva som må tas hensyn til før herding (porter i bruk, nøkler, tjenester). Den andre bekrefter resultatet, og endringslisten viser nøyaktig hva herdingen endret.

---

## Valg

| Valg | Betydning |
|---|---|
| `-o DIR` | Utdatamappe (standard `/var/log/server-audit`) |
| `-n` | Ikke sammenlign med forrige baseline |
| `-f` | Hopp over pakkekontroll (raskere). Forrige resultat tas med i baseline, så det ikke vises som endring |
| `-j` | Hopp over Log4j-skanning av `.jar`/`.war`/`.ear`. Forrige resultat tas med i baseline, så det ikke vises som endring |
| `-h` | Hjelp |

---

## Hva skriptet sjekker

| # | Seksjon | Innhold |
|---|---|---|
| 1 | System | OS, kjerne, oppetid, virtualisering, om reboot kreves |
| 2 | Kontoer og rettigheter | UID 0-kontoer, kontoer med skall, hvem som kan logge inn med passord, tomme passord, medlemmer av `sudo`/`wheel`/`admin` (også primærgruppe), aktive sudoers-regler (`/etc/sudoers`, `/etc/sudoers-rs`, `/etc/sudoers.d`), egne Polkit-regler |
| 3 | SSH | **Effektive** innstillinger fra `sshd -T` (inkl. `PerSourcePenalties` på OpenSSH 9.8+), alle `authorized_keys` (fra `AuthorizedKeysFile`, inkl. globs på OpenSSH 10+) med fingeravtrykk, opsjoner, eier og rettigheter |
| 4 | Nettverk, brannmur, Fail2Ban | Kort og ruter, lyttende porter, UFW / firewalld / iptables / nftables, Fail2Ban-jails og antall utestengte |
| 5 | Planlagte jobber | System-cron, cron-mapper, bruker-crontabs, `at`-jobber, systemd-timere |
| 6 | Tjenester | Kjørende, aktiverte og feilede tjenester |
| 7 | Pakker og programvare | Ventende oppdateringer (og sikkerhetsoppdateringer), filer endret siden installasjon, `/opt`, `/usr/local`, snaps, SUID/SGID-filer |
| 8 | Prosesser | Topp 20 etter minne, applikasjonsprosesser |
| 9 | Java | Alle Java-runtimes på disk med versjon og kilde, kjørende Java-applikasjoner, Log4j i Java-arkiver |
| 10 | Containere | Docker og Podman, også stoppede |
| 11 | Sikkerhetsfunksjoner | AppArmor/SELinux, `auditd`, automatiske oppdateringer, Ubuntu Pro/ESM-status (offline), tidssynk |

---

## Java og Log4j

Apt og dnf oppdaterer bare Java fra pakkene. JVM-er som følger med applikasjoner (Elasticsearch, Jenkins, UniFi, leverandørprogramvare i `/opt`) og biblioteker *inni* jar-filene oppdateres ikke. Det var der Log4Shell lå. Seksjon 9 finner disse.

**Java-runtimes på disk.** Skriptet finner alle `bin/java` på lokale filsystemer og leser versjon, byggedato og leverandør fra `release`-filen. Kilden er `package` hvis en pakke eier filen, ellers `manual/bundled`.

| Funn | Betydning |
|---|---|
| Java eldre enn 8 | Ingen sikkerhetsoppdateringer |
| Ikke-LTS-versjon som er erstattet (f.eks. 19, 22, 24) | Får ikke flere oppdateringer |
| `manual/bundled` JVM eldre enn 180 dager | Har trolig gått glipp av minst to kvartalsvise sikkerhetsoppdateringer (Oracle CPU) |
| `manual/bundled` JVM uten `release`-fil | Ukjent versjon – sjekk manuelt |

LTS-versjoner (8, 11, 17, 21, 25) og nyeste versjon står øverst i Java-seksjonen i skriptet (`JAVA_LTS`, `JAVA_LATEST`). Oppdater `JAVA_LATEST` når en ny versjon kommer (mars og september).

**Kjørende Java-prosesser.** Viser bruker, systemd-tjeneste, jar eller hovedklasse og hvilken JVM som brukes. Funn: Java-applikasjon som kjører som root, og prosess som kjører en JVM som er byttet ut på disk (oppdatert, men ikke restartet). Både selve `java`-filen og klassebiblioteket (`lib/modules`) sjekkes, likt med `upgrade_check`.

**Log4j.** Alle `.jar`, `.war` og `.ear` under `/opt`, `/srv`, `/usr/local`, `/usr/share`, `/var/lib`, `/var/www`, `/var/opt`, `/home`, `/root` og i JVM-mappene blir åpnet. Skriptet leser versjonen fra Maven-metadata, sjekker om `JndiLookup.class` finnes, og går inn i arkiver inni arkiver (fat jars, `WEB-INF/lib`) opptil tre nivåer ned.

| Funn | Alvor |
|---|---|
| log4j-core 2.0–2.14.x | HIGH – Log4Shell CVE-2021-44228 |
| log4j-core 2.15.0 / 2.16.0 | HIGH – CVE-2021-45046 / CVE-2021-45105 |
| log4j-core 2.17.0, eller 2.12.2–2.12.3 / 2.3.1 | MEDIUM – CVE-2021-44832 m.fl. |
| log4j 1.x | MEDIUM – utgått siden 2015, flere CVE-er |
| log4j-core med `JndiLookup.class` fjernet | Info – Log4Shell er avbøtet, men bør oppgraderes |
| Skjult (shaded) log4j-core med `JndiLookup` men uten versjon | HIGH – sjekk manuelt |
| log4j-core ≥ 2.17.1, 2.12.4 eller 2.3.2 | OK |

`log4j-over-slf4j` og reload4j regnes ikke som log4j 1.x. Skanningen krever `python3` (standard på Ubuntu). Uten python3 sjekkes bare filnavn.

---

## Funn

Skriptet markerer funn med `[!]` underveis og lister dem samlet til slutt:

| Funn | Hvorfor |
|---|---|
| Andre kontoer enn root med UID 0 | Skjult root-tilgang |
| Kontoer med tomt passord | Innlogging uten passord |
| sudo-regler med `NOPASSWD` | Bør være bevisste valg |
| Egne Polkit-regler som gir rettigheter uten autentisering (`Result.YES` / `ResultAny=yes`) | Skjult privilegieeskalering utenom sudo |
| `PermitRootLogin yes` / `PermitEmptyPasswords yes` | Direkte root- eller passordløs innlogging |
| Passordinnlogging uten Fail2Ban SSH-jail | Ingen brute force-beskyttelse |
| `authorized_keys` skrivbar for andre, eller feil eier | Andre kan legge inn nøkler |
| `AuthorizedKeysCommand` er satt | Nøkler kan komme fra andre steder enn filene |
| Ingen aktiv brannmur | |
| Cron-linjer med `curl`, `wget`, `base64`, `/tmp/` o.l. | Vanlig mønster for skadevare |
| Ventende sikkerhetsoppdateringer | |
| Pakkefiler (ikke config) som avviker fra pakken | Mulig manipulering |
| SUID/SGID-filer uten pakke | Klassisk bakdør |
| Utgått, ikke-LTS eller gammel medfølgende Java | Mangler sikkerhetsoppdateringer |
| Java-applikasjon som root, eller med utskiftet JVM | Større skade ved innbrudd / mangler sikkerhetsfikser til restart |
| Sårbar Log4j eller log4j 1.x | Kjente, aktivt utnyttede sårbarheter |
| Docker publiserer porter på alle grensesnitt | Går forbi UFW/firewalld |
| AppArmor/SELinux ikke aktiv, automatiske oppdateringer av, klokke ikke synkronisert | |
| Pakker uten sikkerhetsoppdateringer (`pro security-status`, offline) | Krever oppgradering eller Ubuntu Pro/ESM |

Passordinnlogging over SSH regnes **ikke** som et funn i seg selv, bare hvis Fail2Ban-beskyttelsen mangler.

---

## Endringer siden forrige kjøring

Ved siden av rapporten lagres en **baseline**: en sortert liste over stabile fakta (kontoer, sudo-regler, Polkit-regler, SSH-nøkler, lyttende porter, brannmurregler, cron, timere, tjenester, pakker, SUID-filer, Java-runtimes, Java-prosesser, Log4j-funn, containere, `auditd` osv.). Ustabile verdier som oppetid og prosess-ID-er er utelatt, så sammenligningen ikke drukner i støy.

Neste kjøring sammenligner automatisk med forrige baseline for samme vertsnavn:

```
 CHANGES SINCE LAST RUN
 2 change(s) since baseline_web-01_20261111_071639.txt
   + ADDED    cron              /etc/cron.d/backup:0 2 * * * root /opt/backup/run.sh
   + ADDED    login_account     deploy uid=1001 shell=/bin/bash
```

Planlagt kjøring, f.eks. ukentlig fra `/etc/cron.d/server-audit`:

```
30 6 * * 1 root /usr/local/sbin/audit_server_3.4.sh -f >/dev/null 2>&1
```

---

## Filer som skrives

| Fil | Innhold |
|---|---|
| `/var/log/server-audit/audit_<host>_<tid>.txt` | Full rapport |
| `/var/log/server-audit/baseline_<host>_<tid>.txt` | Baseline for sammenligning |
| `/var/log/server-audit/changes_<host>_<tid>.txt` | Endringer siden forrige kjøring |

Mappen har rettigheter `700` og filene `600`. Rapporten kan inneholde hemmeligheter fra crontabs og prosesslinjer, og skal ikke ligge i `/tmp`.

Det eneste skriptet ellers oppretter er `/run/sshd` hvis den mangler (kreves av `sshd -T` på systemer med socket-aktivering, ligger i minnet og forsvinner ved reboot).

---

## Viktige merknader

**Brannmur.** Fail2Ban og sshguard er utestengelseslister, ikke en brannmur, og teller ikke. Det samme gjelder restene etter en UFW som er slått av. Finnes det ingen andre regler for innkommende trafikk, meldes det som funn.

**Oppdateringslisten er ikke ferskere enn pakkelistene.** Skriptet kontakter ikke nettet: på Ubuntu/Debian oppdateres ikke apt-listene, og på RHEL brukes bare dnf/yum sin hurtigbuffer (`-C`). Kjør `sudo apt update` eller `sudo dnf makecache` først for ferske tall.

**Endrede pakkefiler er ikke alltid manipulering.** Noen pakker endrer egne filer etter installasjon (f.eks. CA-bundles). Sjekk funnet, men ikke konkluder ut fra det alene.

**Ikke en full sårbarhetsskanner.** Utenom Java-versjoner og Log4j finner skriptet ikke CVE-er. Andre Java-biblioteker (Spring, Jackson, Struts o.l.) sjekkes ikke. Til det: Lynis, OpenSCAP, `usg` (Ubuntu Pro), eller Trivy/Grype for Java-applikasjoner og containere.

**Java i containere** (`/var/lib/docker`) og på nettverksdisker skannes ikke. Skann container-images separat.

**Ved mistanke om innbrudd** er denne rapporten ikke nok. Bruk `incident_triage_1.3.sh`, som sikrer bevis i riktig rekkefølge.

---

## Endringslogg

### v3.4

**Rettet**
- Automatiske oppdateringer ble meldt som avslått selv om de var på.
- Fail2Ban alene, eller rester etter en avslått UFW, ble regnet som aktiv brannmur, slik at funnet «No active host firewall found» uteble.
- Fail2Ban sin nftables-tabell er ute av baseline, så nye utestengelser vises ikke lenger som endringer.
- Programmer i `sbin` ble ikke funnet etter `su` uten `-` på Debian.

> Første kjøring etter oppgradering fra v3.3 kan vise noen endrede `nftables`-linjer.

### v3.3

**Nytt**
- Støtte for Ubuntu 26.04 LTS og OpenSSH 10+: leser `/etc/sudoers-rs` (`sudo-rs`), utvider glob-mønstre i `AuthorizedKeysFile`, og inkluderer `PerSourcePenalties` / `PerSourcePenaltyExemptList` fra `sshd -T`.
- Sjekker egne Polkit-regler (`/etc/polkit-1/rules.d/*.rules` og `/etc/polkit-1/localauthority/*/*.pkla`), lagrer dem i baseline og varsler om passordløse `Result.YES`/`ResultAny=yes`-regler.
- Seksjon 11 viser nå også `auditd`-status (inkludert i baseline) og offline `pro security-status`-oppsummering på Ubuntu (med funn hvis installerte pakker mangler sikkerhetsoppdateringer).

### v3.2

**Rettet**
- Tom `/opt` ga linjen `/opt/` i baseline, og senere en falsk `REMOVED /opt/`.
- Med `-j` forsvant Log4j-funnene fra baseline og ble vist som `REMOVED`. Nå tas forrige resultat med, som for `-f`.
- Ren nftables (uten ufw/firewalld/iptables-regler) ga falskt «No active host firewall found». Regelsettet leses uten tellere (`nft -s`), så baseline ikke endres ved hver kjøring.
- Stier med mellomrom ble kuttet i pakkekontrollen (`dpkg --verify` / `rpm -Va`) og i SUID-listen.
- Filer i `/etc/sudoers.d/` som sudo selv ignorerer (navn med `.` eller som slutter på `~`, f.eks. `.dpkg-old`) ble rapportert som aktive regler.
- Nøkkellinjer med innledende mellomrom i `authorized_keys` ble vist som opsjoner.
- Slutten av rapporten kunne komme etter at prompten var tilbake.
- Stdin er koblet fra, så en tom glob aldri kan få et verktøy til å vente på tastaturet.

**Endret**
- På RHEL brukes `dnf -C` (bare hurtigbuffer), så skriptet aldri kontakter nettet.
- Utskiftet JVM oppdages også når bare `lib/modules` er byttet ut.

### v3.1

**Nytt**
- Seksjon 9 Java: alle Java-runtimes på disk med versjon, byggedato, leverandør og kilde (pakke eller medfølgende), funn for utgåtte, ikke-LTS og gamle medfølgende JVM-er.
- Kjørende Java-prosesser med tjeneste, jar/hovedklasse og JVM, og funn for Java som root og utskiftet JVM.
- Log4j-skanning av `.jar`/`.war`/`.ear`, også arkiver inni arkiver og skjulte kopier, med klassifisering etter CVE.
- Valg `-j` for å hoppe over Log4j-skanningen.
- Java-runtimes, Java-prosesser og Log4j-funn er med i baseline.
- Containere og sikkerhetsfunksjoner er flyttet til seksjon 10 og 11.

### v3.0

**Rettet**
- Rapporten lå i `/tmp` og kunne være lesbar for alle. Nå `/var/log/server-audit/` med `600`.
- SSH-innstillinger ble lest med grep. Nå effektive verdier fra `sshd -T`.
- SSH-nøkler med opsjoner (`from=`, `command=`) ga feil type og kommentar. Nå fingeravtrykk via `ssh-keygen -lf`, og opsjoner vises separat.
- Nøkler ble bare funnet under `/root` og `/home`. Nå alle kontoer og `AuthorizedKeysFile` fra sshd.
- Sudo-listen manglet brukere med `sudo` som primærgruppe.
- `apt list --upgradable` viste ikke hvor gamle listene var.
- Docker viste bare kjørende containere.
- Ubrukt `PKG_MGR`-variabel og firmanavn i toppen er fjernet.

**Nytt**
- Baseline og automatisk sammenligning med forrige kjøring.
- Samlet liste over funn.
- Brannmur (UFW, firewalld, iptables) og Fail2Ban.
- Kontoer med UID 0, tomme passord og passordinnlogging.
- `at`-jobber og mistenkelige cron-mønstre.
- Aktiverte og feilede tjenester.
- Pakkekontroll med `dpkg --verify` (krever ikke `debsums`).
- SUID/SGID-filer, med sjekk av om de tilhører en pakke.
- AppArmor/SELinux, automatiske oppdateringer og tidssynk.
- Valg: `-o`, `-n`, `-f`.

### v2
Kartlegging av prosesser, nettverk, cron, SSH, sudo og pakker. Rapport i `/tmp`.
