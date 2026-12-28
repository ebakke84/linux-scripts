# linux-scripts

Samlingen består av versjonerte Bash-skript. Finn det aktuelle skriptet via `README.md` og les den tilhørende `README_*.md` før endringer.

## Arbeidsflyt

- Sjekk `git status` først og les relevante deler av `README.md`. Bevar andres lokale endringer.
- Hold hemmeligheter og reelle kundedata utenfor Git. Bruk lokale testdata som standard.
- Oppdater README når bruksmåten endres. Oppgi hvilke kontroller du kjørte og hva som gjenstår.

## Kontekst og sikkerhet

- Les kun filer og dokumentasjon relevante for oppgaven; unngå full repoanalyse med mindre det er nødvendig.
- Gjør små, målrettede endringer. Kjør relevante tester og utvid testdekningen ved behov.
- Unngå unødvendig kommandoutskrift og hold svar korte.
- Ikke rull ut eller endre produksjonssystemer eller nettverksutstyr uten eksplisitt godkjenning.
- Bevar backup og rollback, og hold skrivebeskyttede audit-/triage- og pre-/post-moduser skrivebeskyttet.

## Kontroll

Kjør `bash -n` på hvert endret skript. Sjekk at versjon, bruksanvisning og filnavn stemmer. Test systemendringer i en disponibel VM.
