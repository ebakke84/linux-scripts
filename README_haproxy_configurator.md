# HAProxy Configurator v2.1

Nettside som **genererer og validerer `haproxy.cfg`** for vanlige oppsett: RD Gateway (TCP-passthrough med IP-styring), webproxy med SSL-avlasting, MySQL/PostgreSQL-lastbalansering og enkel HTTP round-robin. Alt ligger i én HTML-fil uten eksterne avhengigheter, så den virker uten nett og sender ingenting fra nettleseren.

**Målplattform:** HAProxy 2.4+ (pakkene i Ubuntu 22.04/24.04 og Debian 12/13)

---

## Innhold

- [Rask start](#rask-start)
- [Produksjon og test](#produksjon-og-test)
- [Maler](#maler)
- [Validering](#validering)
- [Lint av ferdig config](#lint-av-ferdig-config)
- [Ta i bruk på serveren](#ta-i-bruk-på-serveren)
- [Begrensninger](#begrensninger)
- [Utvikling og bygging](#utvikling-og-bygging)
- [Endringer fra v2.0](#endringer-fra-v20)
- [Endringer fra v1](#endringer-fra-v1)

---

## Rask start

1. Last ned [`haproxy_configurator_2.1.html`](haproxy_configurator_2.1.html) og åpne den i en nettleser (dobbeltklikk holder, ingen webserver trengs).
2. Velg **Production** eller **Test** øverst, og last inn en mal.
3. Tilpass frontender, backender og servere. Rett alt som står under **Errors**.
4. Trykk **Generate strong password** under *Stats & Admin*.
5. Last ned `haproxy.cfg` og test den på serveren (se [Ta i bruk på serveren](#ta-i-bruk-på-serveren)).

Med **Export JSON** og **Import** lagrer og henter du oppsettet, slik at du kan generere på nytt senere.

## Produksjon og test

Rutingen er lik i begge profilene: samme frontender, backender, moduser og type helsesjekk. Da tester testmiljøet det faktiske oppsettet.

| | Production | Test |
|---|---|---|
| TLS | Faste Mozilla «intermediate»-ciphers, TLS-tickets av | OpenSSL-standard, bare minimumsversjon |
| HSTS på HTTPS-frontender | Ja | Nei |
| Stats-side | `hide-version`, admin bare fra valgt IP/CIDR | Innloggede brukere er admin |
| Helsesjekker | `inter 5s fall 3 rise 2` | `inter 2s fall 2 rise 1` + `log-health-checks` |
| Sikkerhetsfunn (plassholder-passord, `verify none`, stats på alle grensesnitt) | Feil | Advarsel |

## Maler

| Mal | Oppsett |
|---|---|
| Microsoft RD Gateway | `*:443` i TCP-passthrough, `balance source` + stick-table, TLS-helsesjekk (`check-ssl`), IP-styring til bestemte servere |
| Web Reverse Proxy | SSL-avlasting med `alpn h2,http/1.1`, HTTP→HTTPS-omdirigering på port 80, `X-Forwarded-For`/`-Proto`, HTTP-helsesjekk |
| MySQL / PostgreSQL | Én primær og én `backup`-server per database, `mysql-check`/`pgsql-check`, `on-marked-down shutdown-sessions` |
| Simple HTTP | Round-robin over to lokale servere på port 80 |

For DB-malen må sjekkbrukeren finnes på databasen uten passord, med tilgang fra HAProxy-serveren:

```sql
-- MySQL / MariaDB
CREATE USER 'haproxy_check'@'<haproxy-ip>';
```

For PostgreSQL holder det at brukeren finnes. Sjekken går gjennom så snart serveren svarer med en autentiseringsforespørsel.

## Validering

Validatoren kjører hver gang du endrer noe. Status vises ved forhåndsvisningen (`valid`, `valid · N warnings` eller `N errors`). Har configen feil, får den nedlastede filen en `DO NOT DEPLOY`-blokk øverst.

Den fanger blant annet:

- frontend og backend i ulik `mode` (HAProxy nekter da å starte)
- TLS i to lag: passthrough-frontend med serverne satt til re-kryptering
- TLS-avslutning mot server som bare har TLS-helsesjekk
- flere frontender, eller stats-siden, på samme `ip:port`, og overlapp mellom `*` og en bestemt IP
- frontend uten backend, backend som mangler, backend uten servere
- ugyldige navn, IP-adresser, CIDR-er, porter, tider og stick-table-syntaks
- IP-regler som peker på en server som ikke finnes, og like regler
- HTTPS-omdirigering uten sertifikat (evig løkke)
- `mysql-check`/`pgsql-check` på HTTP-backend, HTTP-sjekk uten `/`-sti
- navn som kolliderer med `listen stats`
- logging til `127.0.0.1` (krever at rsyslog lytter på UDP, som er av som standard)
- lang `timeout client` på HTTP-frontender (gjør slowloris-angrep billige)

## Lint av ferdig config

[`haproxy_cfg_lint.py`](haproxy_cfg_lint.py) er en egen, uavhengig kontroll som du kan kjøre på en hvilken som helst `haproxy.cfg`, også en du har endret for hånd. Den sjekker hvilke nøkkelord som er lov i hvilken seksjon, referanser mellom frontender, backender og servere, like `bind`-adresser, ulik modus og TLS i to lag. Den bruker bare Python 3 sitt standardbibliotek.

```bash
python3 haproxy_cfg_lint.py haproxy.cfg
```

## Ta i bruk på serveren

```bash
sudo apt install haproxy
sudo cp /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.bak.$(date +%F)
sudo cp haproxy.cfg /etc/haproxy/haproxy.cfg
sudo haproxy -c -f /etc/haproxy/haproxy.cfg      # må si "Configuration file is valid"
sudo systemctl reload haproxy
```

Sertifikater for SSL-avlasting skal være én PEM-fil med sertifikat, kjede og privat nøkkel (f.eks. `/etc/haproxy/certs/site.pem`, `chmod 600`).

Stats-siden binder til `127.0.0.1` som standard. Den åpner du via SSH-tunnel:

```bash
ssh -L 8404:127.0.0.1:8404 bruker@haproxy-server   # så http://localhost:8404/stats
```

## Begrensninger

- Validatoren erstatter ikke `haproxy -c` på målserveren. Den ser ikke om sertifikatfiler og socket-mapper finnes, eller om DNS-navn kan slås opp.
- HAProxy (community) lastbalanserer ikke UDP. RD Gateways UDP-transport (3391) går derfor ikke gjennom HAProxy, og klientene faller tilbake til TCP.
- Én backend-pool per frontend (`default_backend`). ACL-basert `use_backend` er ikke med.

## Utvikling og bygging

Kildekoden ligger i [`tools/haproxy_configurator/`](tools/haproxy_configurator/). Den ferdige HTML-filen bygges fra `src.html`: Tailwind-klassene kompileres til statisk CSS, og ikonene legges inn som SVG fra Font Awesome Free (CC BY 4.0).

```bash
cd tools/haproxy_configurator
npm install tailwindcss@4 @fortawesome/fontawesome-free@7 playwright
node build.mjs 2.1                                   # skriver ../../haproxy_configurator_2.1.html
npx playwright install chromium
node test.mjs ../../haproxy_configurator_2.1.html    # 88 nettlesertester
```

Byggeverktøyene trengs bare for å endre siden, ikke for å bruke den.

## Endringer fra v2.0

- **Helt selvstendig fil.** Tailwind Play CDN, Font Awesome og Google Fonts er fjernet. CSS er forhåndskompilert, ikonene er inline SVG, og fontene er systemfonter. Siden virker på isolerte admin-nett, og ingen tredjepartskode kjører ved siden av konfigurasjonen og stats-passordet.
- Toppmenyen bryter pent på smalere skjermer, og kopier-ikonet byttes riktig.

## Endringer fra v1

- `use-server` (IP-styring) står nå i backenden. I v1 havnet det i frontenden, og da feilet `haproxy -c`.
- RD Gateway-malen krypterte TLS i to lag (`ssl` på serverne bak passthrough). Nå bruker den `check check-ssl verify none`, og TLS mot serverne er et valg per server.
- MySQL/PostgreSQL-malen var listet, men fantes ikke. Nå er den med.
- Maler og JSON-import ble overskrevet av skjemaet. Nå går data én vei (tilstand → skjema).
- Ny validator med feil og advarsler, og profilene Production/Test.
- Bedre standardverdier: korte `client`/`server`-timeouts med `tunnel` for lange sesjoner, `log /dev/log`, socket i `/run/haproxy/`, TLS-minimum 1.2, stats-siden på `127.0.0.1`, loggformat per frontend.
- Import av v1-JSON flytter IP-reglene til riktig backend automatisk.
