# Network Setup Script v2.1

Interaktivt skript for å sette hostname og nettverk (netplan) på en nyinstallert Ubuntu-server. Bare kortet du velger endres, alt tas backup av, og ny nettverkskonfigurasjon rulles automatisk tilbake hvis du ikke bekrefter den.

**Støttede versjoner:** Ubuntu 20.04, 22.04, 24.04 og 26.04 LTS
(20.04 er ute av standard support og får kun sikkerhetsoppdateringer via ESM/Ubuntu Pro; 22.04 går ut av standard support i april 2027.)

> **Viktig:** Skriptet er laget for servere med kablet nettverk. På Ubuntu Desktop (NetworkManager) er `nmcli` eller innstillingene i GUI vanligvis et bedre valg. Trådløse kort håndteres ikke.

---

## Innhold

- [Rask start](#rask-start)
- [Før du kjører](#før-du-kjører)
- [Hva skriptet gjør](#hva-skriptet-gjør)
- [Bekreftelse og tilbakerulling](#bekreftelse-og-tilbakerulling)
- [Oppsummering etter kjøring](#oppsummering-etter-kjøring)
- [Filer som endres](#filer-som-endres)
- [Backup og manuell tilbakerulling](#backup-og-manuell-tilbakerulling)
- [Viktige merknader](#viktige-merknader)
- [Feilsøking](#feilsøking)
- [Endringslogg](#endringslogg)

---

## Rask start

```bash
chmod +x netsetup_2.1.sh
sudo ./netsetup_2.1.sh
```

Skriptet spør før hvert valg. Svar `y`, `yes`, `j` eller `ja` (store og små bokstaver godtas). Trykker du bare Enter, brukes standardvalget som vises i klammer, f.eks. `[Y/n]` eller `[192.168.1.1]`.

---

## Før du kjører

- [ ] **Test på en testserver eller VM først.** Gjerne én runde der du lar tidsfristen gå ut, så du ser at tilbakerullingen virker.
- [ ] **Kjør fra konsoll** (KVM, iLO/iDRAC, hypervisor- eller cloud-konsoll) hvis du skal bytte IP på kortet du er koblet til via SSH. Alternativt: kjør skriptet inne i `tmux` eller `screen`.
- [ ] **Ha verdiene klare:** IP-adresse og prefiks (f.eks. `/24`), gateway, DNS-servere og eventuelt søkedomene.
- [ ] **Vit hvilket kort** som skal konfigureres. Skriptet viser navn, status, MAC og nåværende IP for hvert kort.

---

## Hva skriptet gjør

| Steg | Navn | Kort beskrivelse |
|---|---|---|
| 1 | Hostname | Valgfritt bytte av hostname, `/etc/hosts` oppdateres |
| 2 | Nettverkskort | Velg blant fysiske, kablede kort |
| 3 | Konfigurasjon | DHCP eller statisk, DNS, søkedomener, IPv6 |
| 4 | Ta i bruk | Validering, aktivering, kontroll og bekreftelse |

### Steg 1 – Hostname

- Standardsvaret er nei.
- Hostname valideres: små bokstaver `a-z`, tall og `-`, maks 63 tegn, ikke `-` først eller sist.
- `127.0.1.1`-linjen i `/etc/hosts` oppdateres (eller legges til). Ellers gir `sudo` advarselen «unable to resolve host».
- Hvis cloud-init er installert, settes `preserve_hostname: true` slik at navnet ikke tilbakestilles ved reboot.

### Steg 2 – Nettverkskort

- Viser bare **fysiske, kablede** kort. Virtuelle kort (`docker0`, `veth*`, `br-*`, `virbr*` osv.) og trådløse kort vises ikke.
- For hvert kort vises status, MAC-adresse og nåværende IPv4.
- Kortet SSH-sesjonen din går gjennom er merket `<- your SSH session`. Velger du det, får du en ekstra advarsel og må bekrefte.

### Steg 3 – Konfigurasjon

**Statisk IP**

| Felt | Validering | Standardverdi |
|---|---|---|
| IP-adresse | Gyldig IPv4, ikke nett- eller broadcastadresse. `192.168.1.50/24` kan skrives direkte | Nåværende adresse |
| Prefiks | 1–32 | Nåværende prefiks, ellers 24 |
| Gateway | Først spørsmål om kortet skal ha default gateway (svar nei for sekundære kort). Deretter gyldig IPv4, ikke lik egen IP. Utenfor subnettet kan den legges inn som `on-link` (f.eks. `/32`-adresser hos skyleverandører) | Nåværende gateway (hvis den passer i det nye subnettet) |
| DNS-servere | IPv4 eller IPv6, mellomrom- eller kommaseparert. Tomme lister (f.eks. bare `,`) avvises | Nåværende DNS |

Ugyldig input avviser ikke skriptet, du blir bare spurt på nytt.

**DHCP**

- Standard er å bruke DNS fra DHCP-serveren.
- Svarer du nei, kan du angi egne DNS-servere (`dhcp4-overrides: use-dns: false`).

**For begge**

- Valgfrie DNS-søkedomener (f.eks. `internal.lan`).
- Valgfritt: slå av IPv6-autokonfigurasjon (`accept-ra: false`). Standard er å la IPv6 være som det er.

**Andre netplan-filer**

Netplan *slår sammen* alle filer. Definerer to filer samme kort, blir f.eks. adressene kombinert. Derfor gjør skriptet dette:

- Filer som konfigurerer **det valgte kortet** vises med innhold, og du blir spurt om de skal deaktiveres (standard ja). De flyttes til backupmappen, ikke slettes. Kortet gjenkjennes på navn, `set-name` eller MAC-adresse (`match: macaddress`, som cloud-init ofte bruker).
- Filer for **andre kort** beholdes urørt.

Til slutt vises den nye konfigurasjonen, og du må bekrefte før noe endres.

### Steg 4 – Ta i bruk

1. Backup av alle filer i `/etc/netplan/`.
2. Ny fil skrives: `/etc/netplan/90-netsetup-<kort>.yaml` (rettigheter `600`).
3. Valgte konfliktfiler flyttes til backupmappen.
4. Hvis `50-cloud-init.yaml` ble deaktivert, slås cloud-init sin nettverkskonfig av, ellers lages filen på nytt ved reboot. Utkommenterte eksempler (`# network: {config: disabled}`) regnes ikke som at den allerede er av.
5. `netplan generate` validerer. Ved feil gjenopprettes alt, uten at noe er tatt i bruk.
6. `netplan apply` aktiverer. Ved feil gjenopprettes og aktiveres den gamle konfigurasjonen.
7. Kontroll: venter på IP (opptil 15 sekunder ved DHCP), pinger gateway og tester DNS-oppslag.
8. Bekreftelse (se under).

---

## Bekreftelse og tilbakerulling

Etter at ny konfigurasjon er aktivert, har du **120 sekunder** på å bekrefte:

| Handling | Resultat |
|---|---|
| Skriv `y` / `j` + Enter i terminalen | Konfigurasjonen beholdes |
| Kjør `sudo touch /run/netsetup-confirm` fra en **ny** sesjon | Konfigurasjonen beholdes |
| Skriv `n` / `nei` + Enter | Rulles tilbake med en gang |
| Ingen bekreftelse innen 120 sekunder | Rulles tilbake automatisk |

**Typisk scenario over SSH:** Du bytter IP på kortet du er koblet til via. Sesjonen faller ut. Koble til på den *nye* IP-en og kjør `sudo touch /run/netsetup-confirm`. Kommer du ikke inn, venter du 120 sekunder og kobler til på den gamle IP-en igjen.

Skriptet ignorerer at SSH-sesjonen faller ut i denne fasen, slik at tilbakerullingen fortsatt skjer. Hvor robust dette er avhenger av sudo-oppsettet, så `tmux`/`screen` eller konsoll er tryggest.

---

## Oppsummering etter kjøring

Til slutt viser skriptet:

- status for hostname og nettverk
- valgt kort og konfigurasjonsfil
- hvilke netplan-filer som ble deaktivert
- om cloud-init sin nettverkskonfig ble slått av
- antall advarsler
- hvor backup og logg ligger
- kommandoer for å angre nettverksendringene

```
=======================================================
       SUMMARY - NETWORK SETUP v2.1
=======================================================
 Hostname        : Changed (ubuntu -> web-01)
 Interface       : ens18
 Network         : Completed (static 192.168.1.50/24, gw 192.168.1.1, dns 1.1.1.1 9.9.9.9)
 Config file     : /etc/netplan/90-netsetup-ens18.yaml
 Disabled files  : /etc/netplan/50-cloud-init.yaml
                   (moved to /root/netsetup-backup-20261111_070000/disabled/)
 cloud-init      : network config disabled (/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg)
 Warnings        : 0 (search the log for '[!]')
 Backups         : /root/netsetup-backup-20261111_070000
 Log file        : /var/log/netsetup.log
-------------------------------------------------------
 UNDO NETWORK CHANGES
-------------------------------------------------------
 sudo rm /etc/netplan/*.yaml
 sudo cp -a /root/netsetup-backup-20261111_070000/etc-netplan/*.yaml /etc/netplan/
 sudo rm /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
 sudo netplan try
=======================================================
```

---

## Filer som endres

| Fil | Når |
|---|---|
| `/etc/hostname` | Ved bytte av hostname |
| `/etc/hosts` (linjen `127.0.1.1`) | Ved bytte av hostname |
| `/etc/cloud/cloud.cfg.d/99-netsetup-hostname.cfg` | Ved bytte av hostname, hvis cloud-init finnes |
| `/etc/netplan/90-netsetup-<kort>.yaml` | Alltid ved nettverksendring |
| Andre filer i `/etc/netplan/` | Kun de du velger å deaktivere (flyttes til backup) |
| `/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg` | Kun hvis `50-cloud-init.yaml` deaktiveres og cloud-init-nettverk ikke allerede er av |
| `/var/log/netsetup.log` | Logg for alle kjøringer |
| `/root/netsetup-backup-<tidsstempel>/` | Backup av alt som endres |

Alle filer skriptet oppretter er merket med `# Managed by Network Setup Script v2.1`.

---

## Backup og manuell tilbakerulling

Hver kjøring lager en egen backupmappe, `/root/netsetup-backup-ÅÅÅÅMMDD_TTMMSS/`:

| Undermappe | Innhold |
|---|---|
| `etc-netplan/` | Alle netplan-filer slik de var før kjøringen |
| `disabled/` | Netplan-filer som ble deaktivert |
| `etc/` | `/etc/hostname` og `/etc/hosts` med full sti (ved bytte av hostname) |

```bash
B=/root/netsetup-backup-20261111_070000   # bytt til riktig mappe

# Nettverk
sudo rm /etc/netplan/*.yaml
sudo cp -a $B/etc-netplan/*.yaml /etc/netplan/
sudo rm -f /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg   # hvis skriptet laget den
sudo netplan try

# Hostname
sudo cp -a $B/etc/hosts /etc/hosts
sudo hostnamectl set-hostname "$(cat $B/etc/hostname)"
sudo rm -f /etc/cloud/cloud.cfg.d/99-netsetup-hostname.cfg
```

> **Tips:** Bruk `netplan try` i stedet for `netplan apply` når du ruller tilbake manuelt over SSH. Den ruller selv tilbake hvis du ikke bekrefter.

---

## Viktige merknader

**IP-bytte over SSH.** Sesjonen faller ut når IP-en endres. Bruk konsoll eller `tmux`/`screen`, og bekreft fra en ny sesjon med `sudo touch /run/netsetup-confirm`.

**Cloud-images.** På cloud-images styrer cloud-init nettverket via `50-cloud-init.yaml`. Deaktiveres den filen, slår skriptet av cloud-init sin nettverkskonfig. Vil du senere la cloud-init styre igjen, fjern `/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg`.

**Statisk IP uten DNS.** Mulig, men da virker vanligvis ikke navneoppslag. Skriptet advarer.

**Sekundære nettverkskort** (backup, lagring, privat LAN) skal normalt ikke ha default gateway. Svar nei på «Configure a default gateway», så lages ingen default-rute på kortet.

**Gateway-ping feiler.** Noen rutere og brannmurer svarer ikke på ping. Det gir en advarsel, men er ikke nødvendigvis en feil. Sjekk DNS-testen og om du når andre maskiner.

**Rekkefølge med hardening-scriptet.** Kjør nettverksoppsettet først, deretter `ubuntu_hardening_3.7.sh`. Da får UFW og Fail2Ban riktig nettverk og SSH-port fra start.

**v1.** Servere som har kjørt v1 kan ha `/etc/netplan/99-custom-net.yaml` og mappen `/etc/netplan/backup/`. v2 oppdager `99-custom-net.yaml` hvis den konfigurerer samme kort og tilbyr å deaktivere den. Mappen `backup/` røres ikke og kan slettes manuelt når du ikke trenger den.

---

## Feilsøking

| Problem | Sjekk |
|---|---|
| Låst ute etter IP-bytte | Vent 120 sekunder (automatisk tilbakerulling) og koble til gammel IP, eller bruk konsoll |
| Ingen IP ved DHCP | `sudo networkctl status <kort>` og `journalctl -u systemd-networkd` |
| Navneoppslag virker ikke | `resolvectl status <kort>` – er DNS-servere satt på kortet? |
| Konfigurasjonen er ikke slik du forventet | `sudo netplan get` viser sammenslått konfigurasjon fra alle filer |
| Gammel config kommer tilbake etter reboot | Sjekk om cloud-init har laget `50-cloud-init.yaml` på nytt, og at nettverkskonfig er slått av |
| Hostname tilbakestilles ved reboot | Sjekk `/etc/cloud/cloud.cfg.d/99-netsetup-hostname.cfg` (`preserve_hostname: true`) |
| `sudo: unable to resolve host` | Sjekk `127.0.1.1`-linjen i `/etc/hosts` |
| Kortet vises ikke i listen | Trådløse og virtuelle kort filtreres bort med vilje |
| Se hva som skjedde | `/var/log/netsetup.log` – søk etter `[!]` for advarsler |

---

## Endringslogg

### v2.1

**Rettede feil**
- DNS- og domenelister som `,` eller `*.lan` ble godtatt som gyldige og ga tom liste i netplan-filen (globbing med `nullglob`).
- Midlertidig konfigfil ble liggende i `/tmp` ved Ctrl+C.
- Et utkommentert `config: disabled` i cloud-init-filene fikk skriptet til å tro at cloud-init-nettverk allerede var av.
- Netplan-filer som bare matcher kortet på MAC-adresse ble ikke oppdaget som konflikt.
- Slutten av loggen kunne komme etter at prompten var tilbake.

**Nytt**
- Statisk IP uten default gateway (sekundære kort).
- Gateway utenfor subnettet som `on-link`-rute.

### v2.0

**Rettede feil**
- Filteret for nettverkskort fjernet alle kort med «lo» i navnet (f.eks. `wlo1`) og tok med virtuelle kort.
- Alle andre netplan-filer ble flyttet bort, også for andre kort og NetworkManager.
- Backupmappen i `/etc/netplan/backup/` ble overskrevet ved neste kjøring.
- `/etc/hosts` ble ikke oppdatert ved bytte av hostname.
- DNS-blokken ble bygget med `echo -e` og var skjør.

**Endret**
- Ny konfigurasjonsfil per kort: `90-netsetup-<kort>.yaml` (tidligere `99-custom-net.yaml`).
- Bare filer som konfigurerer valgt kort deaktiveres, og du ser innholdet og bekrefter først.
- `renderer` settes per kort, ikke globalt. NetworkManager brukes automatisk hvis den er aktiv.
- Standardrute skrives som `to: 0.0.0.0/0`.
- Samme stil som hardening-scriptet: `ask_yes` med j/ja og standardsvar, logg og backup med tidsstempel.

**Nytt**
- Validering av all input (IP, prefiks, gateway i subnettet, DNS, søkedomener, hostname).
- Nåværende verdier foreslås som standard.
- `netplan generate` før aktivering, og gjenoppretting ved feil.
- Automatisk tilbakerulling etter 120 sekunder uten bekreftelse.
- Bekreftelse fra ny sesjon via `/run/netsetup-confirm`.
- Oppdager hvilket kort SSH-sesjonen går gjennom og advarer.
- Kontroll etter aktivering: IP, gateway-ping og DNS-oppslag.
- Egen DNS også ved DHCP.
- Valgfri avslåing av IPv6-autokonfigurasjon.
- Håndtering av cloud-init (nettverk og hostname).
- Oppsummering med kommandoer for å angre.

### v1
Første versjon: hostname, DHCP eller statisk IP med netplan.
