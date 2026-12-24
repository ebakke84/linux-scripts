# Upgrade Check Script v2.4

Skript som tar et **øyeblikksbilde av serveren før og etter en oppgradering** (`apt upgrade`, `apt full-upgrade` eller `do-release-upgrade`) og viser hva som har endret seg eller sluttet å virke: tjenester, porter, konfigtester, moduler, pakker, konfigfiler og mer.

Skriptet støtter både **manuell, skrivebeskyttet bruk** (`pre` / `post`) og **automatisert oppgradering** (`upgrade` / `full-upgrade`) som kjører `apt-get update` → `pre` → `apt-get upgrade`/`full-upgrade` → `post` i én kommando. `pre` og `post` endrer fortsatt ingenting på systemet og kontakter ikke nettet (unntak: valgfrie HTTP-sjekker mot URL-er du selv oppgir).

**Støttede systemer:** Ubuntu og Debian (systemd)

---

## Innhold

- [Rask start](#rask-start)
- [Arbeidsflyt](#arbeidsflyt)
- [Hva skriptet sjekker](#hva-skriptet-sjekker)
- [Status og exit-koder](#status-og-exit-koder)
- [Resultatet](#resultatet)
- [Typiske funn og hva du gjør](#typiske-funn-og-hva-du-gjør)
- [Begrensninger](#begrensninger)
- [Endringer fra v2.3](#endringer-fra-v23)
- [Endringer fra v2.2](#endringer-fra-v22)
- [Endringer fra v2.1](#endringer-fra-v21)
- [Endringer fra v2.0](#endringer-fra-v20)
- [Endringer fra v1](#endringer-fra-v1)

---

## Rask start

**Automatisert (anbefalt for vanlig patching):**

```bash
sudo ./upgrade_check_2.4.sh upgrade      https://localhost/    # pre → apt upgrade → post
sudo ./upgrade_check_2.4.sh full-upgrade https://localhost/    # pre → apt full-upgrade → post
sudo ./upgrade_check_2.4.sh upgrade -y   https://localhost/    # uten bekreftelsesspørsmål
```

Krever oppgraderingen omstart, rebooter du og kjører `post` én gang til etterpå:

```bash
sudo reboot
sudo ./upgrade_check_2.4.sh post https://localhost/
```

**Manuell / skrivebeskyttet (f.eks. ved `do-release-upgrade` eller når du vil kjøre apt selv):**

```bash
sudo ./upgrade_check_2.4.sh pre  https://localhost/          # før oppgradering
sudo apt update && sudo apt upgrade
sudo ./upgrade_check_2.4.sh post https://localhost/          # rett etter
sudo reboot
sudo ./upgrade_check_2.4.sh post https://localhost/          # etter reboot
```

| Argument | Betydning |
|---|---|
| `pre` / `post` | Skrivebeskyttet modus. `post` kan kjøres så mange ganger du vil, `pre` er baseline |
| `upgrade` / `full-upgrade` | Automatisert flyt: `apt-get update` → `pre` → bekreftelse → `apt-get upgrade`/`full-upgrade` → `post` |
| `-y` / `--yes` | Kun for `upgrade`/`full-upgrade`: hopp over bekreftelsesspørsmål (stoppes fortsatt hvis `pre` finner `FEIL`) |
| `URL ...` | Valgfritt. Helsesjekkes med `curl` (selvsignerte sertifikater godtas) |
| `-h` / `--help` | Vis hjelp |

| Miljøvariabel / fil | Betydning |
|---|---|
| `UPGRADE_STATE_DIR` | Hvor tilstand og logger lagres (standard `/var/lib/upgrade-check`) |
| `$UPGRADE_STATE_DIR/urls` | Faste URL-er, én per linje (`#` = kommentar). Mellomrom og Windows-linjeskift fjernes |

Kjøretid for `pre`/`post` er normalt noen sekunder.

**Brutt SSH-forbindelse:** Når oppgraderingen har startet, fullføres både den og `post`, selv om forbindelsen faller ut. Resultatet ligger i loggene i `$UPGRADE_STATE_DIR`. Før det punktet stopper skriptet uten å endre noe.

---

## Arbeidsflyt

### Automatisert (`upgrade` / `full-upgrade`)

1. Kjører `apt-get update`. Feiler den, avbrytes alt før noen endringer gjøres.
2. Kjører `pre` (med eventuelle URL-er). **Finner `pre` noen `FEIL` (exit-kode 2), stoppes oppgraderingen automatisk** – også med `-y`.
3. Simulerer `apt-get -s upgrade`/`full-upgrade`. Er 0 pakker endret, avsluttes det uten å gjøre noe. Ellers vises antall pakker som oppgraderes og en liste over eventuelle pakker som vil bli fjernet.
4. Spør om bekreftelse (standard `N` hvis `pre` ga advarsler eller pakker skal fjernes, ellers `Y`). Uten interaktiv terminal kreves `-y`/`--yes`.
5. Kjører `DEBIAN_FRONTEND=noninteractive apt-get -y --force-confdef --force-confold <modus>`, slik at eksisterende konfigurasjonsfiler beholdes (nye standardfiler legges som `.dpkg-dist` og fanges opp i `post`). Full apt-output lagres til `upgrade-<tid>.log` / `full-upgrade-<tid>.log`.
6. Kjører `post` automatisk (også hvis `apt-get` feilet, for å kartlegge tilstanden) og minner deg på å kjøre `post` igjen etter reboot hvis omstart kreves.

### Manuell (`pre` / `post`)

1. **`pre`** – kjør før oppgraderingen. Rett opp eventuelle FEIL først, ellers blander du gamle og nye problemer. Står det allerede at reboot kreves, ta den før du oppgraderer.
2. **Oppgrader.**
3. **`post`** (før reboot) – fanger konfigfeil, fjernede pakker, nye `.dpkg-dist`-filer og tjenester som kjører med gamle biblioteker.
4. **Reboot**, og kjør **`post`** igjen – fanger tjenester som ikke starter, monteringer som feiler, porter som ikke lytter og feil i journalen siden boot.

Kjøres `pre` på nytt, blir forrige baseline flyttet til `pre.<tidspunkt>`, ikke overskrevet.

---

## Hva skriptet sjekker

| Område | Begge moduser | Kun `post` (sammenligning med `pre`) |
|---|---|---|
| Pakker | `dpkg --audit`, `apt-get check`, halvinstallerte pakker, holdte pakker, alder på apt-lister | Fjernede/nye pakker (holdte pakker regnes med), antall versjonsendringer, holdt tilbake / faset, autoremove |
| Disk | Plass og inoder på `/`, `/boot`, `/var`, `/tmp` (80 % WARN, 90 % FEIL, `/boot` < 350 MB WARN) | |
| Kjerne | Kjørende kjerne mot nyeste i `/boot`, `reboot-required` | |
| Tjenester | Feilende units | Tjenester som kjørte før men ikke nå, endrede enabled-tjenester, *nye* feilende units |
| Porter | Lyttende TCP-porter med prosess | Porter som har forsvunnet |
| Konfigtester | `sshd -t`, `nginx -t`, `apache2ctl configtest`, `php-fpm*-t`, HAProxy, Postfix, BIND, fail2ban, Varnish, MySQL 8 | |
| Komponenter | | PHP-versjoner, PHP CLI- og FPM-moduler per versjon, Apache-moduler, sites-enabled (nginx/Apache), PostgreSQL-clustere, Docker-containere, UFW-regler, iptables-backend |
| Java | Standard-Java (`java -version`), oppstartsfiler med JVM-stier som ikke finnes, Java-prosesser som kjører en utskiftet JVM | Endret standard-Java, fjernede JVM-er, Java-applikasjoner som har stoppet, sertifikater borte fra Java-truststoren, nye deaktiverte TLS-/sertifikatalgoritmer, Tomcat-webapper og overgangen 9 → 10, Java-feil i journalen |
| Monteringer | Alle fstab-monteringer (ikke `noauto`) er montert | |
| Konfigfiler | Antall lokalt endrede conffiles, gamle `.dpkg-*`/`.ucf-*`, aktive linjer i `/etc/sysctl.conf` eller `/etc/sysctl.conf.dpkg-bak` (avviklet på Debian 13/Ubuntu 25.04+) | Nye `.dpkg-dist`/`.ucf-dist`, lokale endringer som er overskrevet |
| HTTP | Statuskode per URL | Viser også statuskode fra `pre`. 4xx er FEIL hvis URL-en svarte 2xx/3xx i `pre`, ellers WARN |
| Biblioteker | | Prosesser med gamle biblioteker (`needrestart`, ellers `/proc/*/maps`) |
| Journal | | Feil (prio err+) og AppArmor-avvisninger siden boot – eller siden `pre` hvis `post` kjøres før reboot |

Konfigtester og komponenter hoppes over automatisk hvis programmet ikke er installert.

---

## Status og exit-koder

| Status | Betydning |
|---|---|
| `OK` | Alt i orden |
| `INFO` | Til informasjon, ingen handling nødvendig |
| `WARN` | Bør sjekkes |
| `FEIL` | Noe er ødelagt eller borte |

| Exit-kode | Betydning |
|---|---|
| 0 | Ingen advarsler eller feil (eller avbrutt av brukeren før `apt-get`) |
| 1 | Advarsler |
| 2 | Feil (i `pre`, `apt-get` eller `post`) |
| 64 | Feil bruk (feil argument, ikke root, eller ikke-interaktiv `upgrade` uten `-y`) |

Exit-koden gjør skriptet brukbart i automatisering, f.eks. `upgrade_check_2.4.sh post || mail ...` eller `upgrade_check_2.4.sh upgrade -y || mail ...`.

---

## Resultatet

```
/var/lib/upgrade-check/            (rettigheter 700)
├── pre/                           ← baseline: ett sortert øyeblikksbilde per område
├── pre.<tid>/                     ← tidligere baselines
├── post/                          ← siste post-kjøring
│   └── package-changes.txt        ← alle pakkeendringer: pakke gammel ny
├── urls                           ← valgfri liste med faste URL-er
├── pre-<tid>.log
├── upgrade-<tid>.log              ← apt-output ved automatisert oppgradering
└── post-<tid>.log                 ← loggfiler uten fargekoder
```

Øyeblikksbildene er vanlige tekstfiler, så du kan sammenligne manuelt med `diff pre/ports post/ports`.

---

## Typiske funn og hva du gjør

| Funn | Tiltak |
|---|---|
| `sshd -t` feiler | **Ikke reboot eller logg ut** før det er rettet. Hold en ekstra SSH-sesjon åpen |
| Nye `.dpkg-dist`/`.ucf-dist` | `diff -u /etc/x /etc/x.dpkg-dist` og flett inn nye standardverdier |
| Lokal endring overskrevet | Endringen ligger normalt i `/etc/x.dpkg-old` – flett tilbake |
| Tjeneste kjører ikke lenger | `systemctl status <tjeneste>` og `journalctl -u <tjeneste> -b` |
| PHP-FPM-versjon borte | Ny versjon må få moduler (`apt install php8.x-<modul>`), pool-konfig og webserverens socket-sti |
| PostgreSQL-cluster ny versjon / nede | `pg_lsclusters`, deretter `pg_upgradecluster` |
| Tjenester med gamle biblioteker | `systemctl restart <tjeneste>`, eller reboot |
| Pakker holdt tilbake / faset | Normalt for faset utrulling på Ubuntu; ellers `apt full-upgrade` eller sjekk `apt-mark showhold` |
| Oppstartsfil peker på JVM som ikke finnes | Rett `JAVA_HOME`/stien i unit-filen (`systemctl edit <tjeneste>`), eller installer riktig JDK. Bruk gjerne `/usr/lib/jvm/default-java` |
| Standard-Java endret | `update-alternatives --config java` hvis en applikasjon krever en bestemt versjon. Bedre: sett JVM-en eksplisitt i tjenestens unit |
| Java-applikasjon stoppet / `UnsupportedClassVersionError` | Applikasjonen er bygget for en nyere Java enn den som kjører, eller krever en eldre – sjekk hvilken versjon leverandøren støtter |
| Sertifikater borte fra Java-truststoren | Legg egne CA-er i `/usr/local/share/ca-certificates/` og kjør `update-ca-certificates` – da overlever de oppgraderinger |
| Nye deaktiverte algoritmer / `SSLHandshakeException` | Oppgrader motparten. Som midlertidig løsning kan algoritmen tillates i en egen fil via `-Djava.security.properties=` – ikke rediger `java.security` direkte |
| Tomcat 9 → 10 | Migrer appene til `jakarta.*` med Apache Tomcat Migration Tool, eller legg `.war` i `webapps-javaee` for automatisk konvertering |
| AppArmor-avvisninger | `journalctl -k -b \| grep DENIED` – juster profil eller sett i complain-modus |

---

## Begrensninger

- **Bare TCP-porter** sammenlignes. UDP er utelatt fordi tilfeldige porter gir mye støy.
- **`mysqld --validate-config`** finnes bare i MySQL 8. MariaDB hoppes over, og MySQL 5.7 kan gi feilaktig FEIL.
- **Fjernede pakker** er ofte tilsiktet ved release-oppgradering. Listen viser hva som skjedde, ikke at noe er galt.
- **Journalfeil** vises som INFO, siden mange servere har noen ufarlige feilmeldinger ved oppstart. Se gjennom dem uansett.
- **JVM-stier i oppstartsfiler:** utkommenterte linjer (`#` eller `;`) teller ikke, så eksempler som `#JAVA_HOME=...` i `/etc/default/tomcat9` gir ikke falsk FEIL.
- **Java:** truststore-sjekken leser `/etc/ssl/certs/java/cacerts` med standardpassordet `changeit` og krever `keytool`. Algoritmesjekken ser bare på standard-JVM-en; JVM-er som følger med applikasjoner (f.eks. i `/opt`) oppdateres ikke av apt og sjekkes av `audit_server_3.4.sh`.
- **Uten systemd** (containere, WSL uten systemd) blir tjenestesjekkene tomme.
- **SSH med `ssh.socket`** (Ubuntu 22.10+) regnes som kjørende så lenge socketen er aktiv. Tjenester som startes ved behov og stopper seg selv (`systemd-timedated`, `-hostnamed`, `-localed`, `packagekit`) sammenlignes ikke.
- Skriptet oppretter `/run/sshd` hvis den mangler (kreves av `sshd -t` ved socket-aktivering). Den ligger i minnet og påvirker ikke disken.

---

## Endringer fra v2.3

- **Viktig:** Startet som `bash upgrade_check_2.3.sh upgrade` kjørte verken `pre` eller `post`, men pakkene ble likevel oppgradert og exit-koden var 0. Nå kjøres begge, og oppgraderingen avbrytes hvis `pre` ikke ble fullført.
- Brutt SSH-forbindelse under oppgraderingen stoppet skriptet før `post`.
- Ctrl+D på «Fortsett?» ble tolket som standardsvaret, som kunne være ja.
- `ssh.service` og port 22 ble meldt som borte (FEIL) etter oppgradering av `openssh-server` på systemer med `ssh.socket`.
- «apt-listene er eldre enn 24 t» kunne vises selv om listene var ferske.
- Programmer i `sbin` ble ikke funnet etter `su` uten `-` på Debian.

## Endringer fra v2.2

- Nye automatiserte moduser: `upgrade` og `full-upgrade` (med valgfritt `-y`/`--yes`) som kjører `apt-get update` → `pre` → simulering og bekreftelse → `apt-get upgrade`/`full-upgrade` (beholder eksisterende konfigfiler) → `post`. Stopper automatisk før oppgradering hvis `pre` finner `FEIL`. `pre` og `post` er fortsatt helt skrivebeskyttet.
- Lagt til `-h` / `--help`.
- Varsel for `/boot` hevet fra 200 MB til 350 MB ledig plass (moderne initramfs/kjerner er større).
- Varsel når `/etc/sysctl.conf` inneholder aktive innstillinger eller `/etc/sysctl.conf.dpkg-bak` finnes (avviklet på Debian 13 og Ubuntu 25.04+, bør flyttes til `/etc/sysctl.d/*.conf`).

## Endringer fra v2.1

- Holdte pakker (`hi`) var utelatt fra pakkelisten. En pakke satt på hold mellom `pre` og `post` ble rapportert som fjernet.
- Utkommenterte `JAVA_HOME`-linjer (f.eks. i `/etc/default/tomcat9`) ga falsk FEIL og exit-kode 2.
- `post` før reboot viste journalfeil fra lenge før oppgraderingen. Journalen leses nå fra `pre` når `pre` er kjørt etter siste boot.
- Mulig aritmetikkfeil når `df` viser `-` som prosent.
- Prosessnavn med mellomrom ble kuttet i portlisten (lyttende porter uten prosess vises nå som `-`).
- URL-filen tåler mellomrom og Windows-linjeskift. 4xx etter 2xx/3xx i `pre` er nå FEIL.
- Slutten av utdataene og loggen kunne komme etter at prompten var tilbake.

> Kjør `pre` og `post` med samme versjon av skriptet. Portlisten har endret format siden v2.1, så `pre` fra v2.1 mot `post` fra v2.2 kan vise porter som endret.

## Endringer fra v2.0

- Ny Java-seksjon: standard-Java og installerte JVM-er, JVM-stier i oppstartsfiler, kjørende Java-applikasjoner og utskiftede JVM-er, Java-truststore, deaktiverte algoritmer i `java.security`, Tomcat-webapper (9 → 10) og Java-feil i journalen

## Endringer fra v1

- Pakkelisten sammenlignes nå (før ble den bare lagret)
- needrestart-sjekken viste «installer needrestart» når ingen tjenester trengte restart
- Reboot-sjekk virker på Debian (sammenligner kjerne i stedet for å stole på `reboot-required`)
- Feilende tjenester lagres, slik at nye feil skilles fra gamle
- Nye sjekker: `sshd -t`, porter, konfigfiler, PHP-FPM-moduler, sites, Docker, PostgreSQL, UFW, fstab, HTTP, journal og AppArmor
- Terskler for disk og inoder, root-sjekk, rotering av baseline, logg og exit-koder
