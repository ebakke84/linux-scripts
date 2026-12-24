# Linux scripts

Skript som forenkler oppsett, sikkerhet og vedlikehold av Linux-servere, hovedsakelig Ubuntu (og Debian / RHEL-familien der det er nevnt).

Alle skriptene kjøres som root (`sudo`), logger det de gjør og tar backup før de endrer noe. Audit- og triage-skriptene (samt `upgrade_check` i `pre`/`post`-modus) er skrivebeskyttede og endrer ingenting på serveren.

## Skript

| Skript | Hva det gjør | Endrer systemet | Systemer | Dokumentasjon |
|---|---|---|---|---|
| [`netsetup_2.2.sh`](netsetup_2.2.sh) | Hostname og nettverk (netplan) på nyinstallert server, med automatisk tilbakerulling | Ja | Ubuntu 20.04–26.04 LTS | [README](README_netsetup.md) |
| [`ubuntu_hardening_3.8.sh`](ubuntu_hardening_3.8.sh) | Grunnleggende herding: oppdateringer, automatiske oppdateringer med valgfri reboot, Fail2Ban, SSH, UFW, sysctl, passordpolicy | Ja | Ubuntu 20.04–26.04 LTS, Debian 12–13 | [README](README_ubuntu_hardening.md) |
| [`audit_server_3.4.sh`](audit_server_3.4.sh) | Kartlegging av tilgang, tjenester, pakker, Java/Log4j m.m., med endringer siden forrige kjøring | Nei | Ubuntu/Debian, RHEL-familien | [README](README_audit_server.md) |
| [`upgrade_check_2.4.sh`](upgrade_check_2.4.sh) | Før/etter-sjekk (og valgfri automatisert `pre` → `apt upgrade` → `post`) ved oppgraderinger | Kun ved `upgrade`/`full-upgrade` | Ubuntu/Debian | [README](README_upgrade_check.md) |
| [`incident_triage_1.3.sh`](incident_triage_1.3.sh) | Bevissikring og triage ved mistanke om innbrudd | Nei | Ubuntu/Debian, RHEL-familien | [README](README_incident_triage.md) |

HAProxy-konfiguratoren ligger i eget repo: [HA-Proxy-generator](https://github.com/ebakke84/HA-Proxy-generator).

## Anbefalt rekkefølge for en ny server

```
netsetup_2.2.sh  →  audit_server_3.4.sh  →  ubuntu_hardening_3.8.sh  →  audit_server_3.4.sh
```

Ved oppgraderinger: `upgrade_check_2.4.sh upgrade` (kjører `pre` → `apt upgrade` → `post` automatisk), eller manuelt `upgrade_check_2.4.sh pre` → `apt upgrade` → `upgrade_check_2.4.sh post` (og igjen etter reboot).

## Hent alle skriptene

Med git (enklest å holde oppdatert):

```bash
sudo apt install -y git          # hvis git mangler
git clone https://github.com/ebakke84/linux-scripts.git
cd linux-scripts
chmod +x *.sh
```

Hent nyeste versjon senere med `git pull` inne i mappen. Skriptene har versjonsnummer i filnavnet, så etter en oppdatering kan det ligge nye filnavn der (se tabellen over).

Uten git (bare `curl` og `tar`):

```bash
curl -fsSL https://github.com/ebakke84/linux-scripts/archive/refs/heads/main.tar.gz | tar -xz
cd linux-scripts-main
chmod +x *.sh
```

## Hent ett skript på en server

```bash
curl -fsSLO https://raw.githubusercontent.com/ebakke84/linux-scripts/main/ubuntu_hardening_3.8.sh
chmod +x ubuntu_hardening_3.8.sh
sudo ./ubuntu_hardening_3.8.sh
```

Les gjennom skriptet før du kjører det, og test på en testserver først.

Alle skriptene sjekkes automatisk med `bash -n`, [ShellCheck](https://www.shellcheck.net/) og røyketest på Ubuntu 24.04 og 26.04 ved hver push (GitHub Actions). Alle unntatt `netsetup` kjøres i tillegg på ordentlig i containere med systemd på Ubuntu 20.04, 22.04, 24.04 og 26.04 og Debian 12 og 13, se [`tests/`](tests/).

`netsetup` er bare for Ubuntu. En vanlig Debian-installasjon bruker `ifupdown` (`/etc/network/interfaces`), ikke netplan. Skriptet stopper da uten å endre noe.

## Ansvarsfraskrivelse

Skriptene leveres som de er, uten garanti. Du er selv ansvarlig for å teste dem før bruk i produksjon.
