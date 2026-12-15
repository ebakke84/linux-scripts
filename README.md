# Linux scripts

Skript som forenkler oppsett, sikkerhet og vedlikehold av Linux-servere, hovedsakelig Ubuntu (og Debian / RHEL-familien der det er nevnt).

Alle skriptene kjøres som root (`sudo`), logger det de gjør og tar backup før de endrer noe. Audit-, triage- og upgrade-skriptene er skrivebeskyttede og endrer ingenting på serveren.

## Skript

| Skript | Hva det gjør | Endrer systemet | Systemer | Dokumentasjon |
|---|---|---|---|---|
| [`netsetup_2.1.sh`](netsetup_2.1.sh) | Hostname og nettverk (netplan) på nyinstallert server, med automatisk tilbakerulling | Ja | Ubuntu 20.04+ | [README](README_netsetup.md) |
| [`ubuntu_hardening_3.6.sh`](ubuntu_hardening_3.6.sh) | Grunnleggende herding: oppdateringer, automatiske oppdateringer med valgfri reboot, Fail2Ban, SSH, UFW, sysctl, passordpolicy | Ja | Ubuntu 20.04+ | [README](README_ubuntu_hardening.md) |
| [`audit_server_3.2.sh`](audit_server_3.2.sh) | Kartlegging av tilgang, tjenester, pakker, Java/Log4j m.m., med endringer siden forrige kjøring | Nei | Ubuntu/Debian, RHEL-familien | [README](README_audit_server.md) |
| [`upgrade_check_2.2.sh`](upgrade_check_2.2.sh) | Før/etter-sjekk av `apt upgrade` og release-oppgradering | Nei | Ubuntu/Debian | [README](README_upgrade_check.md) |
| [`incident_triage_1.1.sh`](incident_triage_1.1.sh) | Bevissikring og triage ved mistanke om innbrudd | Nei | Ubuntu/Debian, RHEL-familien | [README](README_incident_triage.md) |

HAProxy-konfiguratoren ligger i eget repo: [HA-Proxy-generator](https://github.com/ebakke84/HA-Proxy-generator).

## Anbefalt rekkefølge for en ny server

```
netsetup_2.1.sh  →  audit_server_3.2.sh  →  ubuntu_hardening_3.6.sh  →  audit_server_3.2.sh
```

Ved oppgraderinger: `upgrade_check_2.2.sh pre` → `apt upgrade` → `upgrade_check_2.2.sh post` (før og etter reboot).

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
curl -fsSLO https://raw.githubusercontent.com/ebakke84/linux-scripts/main/ubuntu_hardening_3.6.sh
chmod +x ubuntu_hardening_3.6.sh
sudo ./ubuntu_hardening_3.6.sh
```

Les gjennom skriptet før du kjører det, og test på en testserver først.

Alle skriptene sjekkes automatisk med `bash -n` og [ShellCheck](https://www.shellcheck.net/) ved hver push (GitHub Actions).

## Ansvarsfraskrivelse

Skriptene leveres som de er, uten garanti. Du er selv ansvarlig for å teste dem før bruk i produksjon.
