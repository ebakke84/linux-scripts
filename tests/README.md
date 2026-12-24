# Systemtester

Kjører skriptene på ordentlig i en container med systemd og kontrollerer resultatet: at SSH, Fail2Ban, brannmur, automatiske oppdateringer og passordpolicy faktisk virker, at `audit_server`, `upgrade_check` og `incident_triage` finner det de skal, og at tidligere feil ikke kommer tilbake.

```bash
tests/run_in_docker.sh debian:13        # eller ubuntu:24.04 osv. Krever Docker
```

| Fil | Innhold |
|---|---|
| `run_in_docker.sh` | Starter containeren og testen |
| `system_test.sh` | Selve kontrollene. **Endrer systemet**, og skal bare kjøres på en maskin som kan kastes |
| `drive.py` | Kjører et interaktivt skript og svarer på spørsmålene |

GitHub Actions kjører testen ved hver push på Ubuntu 20.04, 22.04, 24.04 og 26.04 og Debian 12 og 13. `netsetup` er ikke med, fordi det endrer nettverket.
