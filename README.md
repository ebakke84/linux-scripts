# Linux scripts

Skript som forenkler oppsett, sikkerhet og vedlikehold av Linux-servere, hovedsakelig Ubuntu (og Debian / RHEL-familien der det er nevnt).

Alle skriptene kjøres som root (`sudo`), logger det de gjør og tar backup før de endrer noe. Audit-, triage- og upgrade-skriptene er skrivebeskyttede og endrer ingenting på serveren.

## Skript

| Skript | Hva det gjør | Endrer systemet | Systemer | Dokumentasjon |
|---|---|---|---|---|
| [`netsetup_2.0.sh`](netsetup_2.0.sh) | Hostname og nettverk (netplan) på nyinstallert server, med automatisk tilbakerulling | Ja | Ubuntu 20.04+ | [README](README_netsetup.md) |
| [`ubuntu_hardening_3.4.sh`](ubuntu_hardening_3.4.sh) | Grunnleggende herding: oppdateringer, Fail2Ban, SSH, UFW, sysctl, passordpolicy | Ja | Ubuntu 20.04+ | [README](README_ubuntu_hardening.md) |
| [`audit_server_3.1.sh`](audit_server_3.1.sh) | Kartlegging av tilgang, tjenester, pakker, Java/Log4j m.m., med endringer siden forrige kjøring | Nei | Ubuntu/Debian, RHEL-familien | [README](README_audit_server.md) |
| [`upgrade_check_2.1.sh`](upgrade_check_2.1.sh) | Før/etter-sjekk av `apt upgrade` og release-oppgradering | Nei | Ubuntu/Debian | [README](README_upgrade_check.md) |
| [`incident_triage_1.0.sh`](incident_triage_1.0.sh) | Bevissikring og triage ved mistanke om innbrudd | Nei | Ubuntu/Debian, RHEL-familien | [README](README_incident_triage.md) |
| [`haproxy_configurator_2.1.html`](haproxy_configurator_2.1.html) | Nettside som genererer og validerer `haproxy.cfg` (RD Gateway, web/SSL, MySQL/PostgreSQL), med profil for produksjon og test. Virker uten nett | Nei (lager en fil) | HAProxy 2.4+ (Ubuntu/Debian) | [README](README_haproxy_configurator.md) |
| [`haproxy_cfg_lint.py`](haproxy_cfg_lint.py) | Uavhengig lint av en ferdig `haproxy.cfg` | Nei | Python 3 | [README](README_haproxy_configurator.md#lint-av-ferdig-config) |

## Anbefalt rekkefølge for en ny server

```
netsetup_2.0.sh  →  audit_server_3.1.sh  →  ubuntu_hardening_3.4.sh  →  audit_server_3.1.sh
```

Ved oppgraderinger: `upgrade_check_2.1.sh pre` → `apt upgrade` → `upgrade_check_2.1.sh post` (før og etter reboot).

## Hent et skript på en server

```bash
curl -fsSLO https://raw.githubusercontent.com/ebakke84/linux-scripts/main/ubuntu_hardening_3.4.sh
chmod +x ubuntu_hardening_3.4.sh
sudo ./ubuntu_hardening_3.4.sh
```

Les gjennom skriptet før du kjører det, og test på en testserver først.

## Ansvarsfraskrivelse

Skriptene leveres som de er, uten garanti. Du er selv ansvarlig for å teste dem før bruk i produksjon.
