# TV Fotos

[English](README.md) · **Dansk** · [Polski](README.pl.md)

Et lille, indbygget macOS-program, der viser et endeløst billedshow fra dine billedmapper på et tv, uden ffmpeg, uden en server, du selv skal sætte op, og uden sky. Peg på en mappe på din Mac eller NAS, vælg et tv, og klik på Start.

**Nyt i 1.1:** Vælg, hvilke billeder der skal vises, efter dato, tag, bedømmelse eller etiket. Se [Filtre](#filtre).

![TV Fotos-vinduet](docs/screenshot.png)

## Det kan programmet

- **Endeløst show:** Det fortsætter gennem dine mapper, indtil du stopper det.
- **Grupperet efter mappe:** Hver mappe, og eventuelt hver undermappe, er en gruppe. Billederne glider over i hinanden inden for en gruppe og toner gennem sort mellem grupperne.
- **Din egen rækkefølge:** Mapper og billeder kan hver især vises tilfældigt eller i rækkefølge, med alle billeder fra en mappe eller kun et valgt antal.
- **Ingen hurtige gentagelser:** Billeder, der allerede er vist, springes over, indtil alle i mappen er vist. Du kan til enhver tid nulstille listen.
- **Justerbart tempo:** 3–15 sekunder pr. billede og 0,5–3 sekunder pr. overgang.
- **Kvalitet:** 4K (HEVC) eller Full HD (H.264) til ældre tv.
- **Billedformater:** JPEG, HEIC, PNG og TIFF, og kameraets orientering bliver bevaret.
- **Filtre:** Vis kun billeder fra en valgt periode, bestemte år eller årstider eller med valgte tags, en mindste bedømmelse eller en etiket.
- **Sprog:** Dansk, engelsk og polsk, efter sproget på din Mac.

Showet har ingen lyd. Start din musik separat, hvis du vil have musik til.

## Filtre

![Sektionen Filtre](docs/filters.png)

Filtrene bruger det, der allerede er gemt i dine billeder: optagelsesdato (EXIF eller XMP), tags (IPTC eller XMP) samt bedømmelse og etiket (XMP), f.eks. fra Lightroom. Forskellige slags filtre skal passe på samme tid. Inden for én slags er ét valg nok, og ved tags kan du i stedet kræve alle de valgte. En tæller viser, hvor mange billeder der passer, og billederne er stadig grupperet efter mappe.

Programmet læser disse data én gang og husker dem i filen `photo-index.json` ved siden af indstillingerne:

- **Første gang:** Læsningen kører i baggrunden, ét billede ad gangen. På en NAS i et hjem tog 7.578 billeder omkring 11 minutter. Indtil da gælder filtrene kun de billeder, der er læst.
- **Bagefter:** Kun nye og ændrede billeder læses, og slettede billeder glemmes. Det tog omkring 30 sekunder at tjekke de 7.578 billeder.
- **Hvornår der tjekkes:** Når programmet åbnes, og når du klikker på Start, hvis filtrene er slået til, eller når du klikker på **Søg efter nye billeder**. Når filtrene er slået fra, læses der ingenting.
- **Nye billeder:** Billeder, der findes, når du klikker på Start, kommer med, næste gang showet startes.

Det er endnu ikke muligt at filtrere efter steder og personer.

## Levende billeder

Billeder kan blive levende et øjeblik, som de levende billeder i en troldmandsavis: et billede kommer ind som sædvanligt, og før skiftet til det næste bevæger det sig, der kan bevæge sig (en varan kravler videre, blade svajer, vand krusner). Kun det, der bevæger sig, kommer fra klippet gennem en blød maske; resten forbliver det skarpe billede. Intet gentages i løkke.

TV Fotos laver ikke klippene, men viser klip lavet på forhånd, så selve visningen forbliver let. Slå **Levende billeder** til, og vælg mappen med klippene. Den skal indeholde `index.json`:

```json
{"photos": {"/Users/me/Pictures/2019/varan.jpg": {
  "clip": "varan.mov", "mask": "varan-maske.png", "fps": 24, "frames": 121,
  "crop": [0.0, 0.0, 1.0, 1.0], "mtime": 1553500000}}}
```

- `clip`: en kort video (HEVC eller H.264), hvor billedet bliver levende, med stillestående kamera. Første billede skal svare til fotoet.
- `mask`: et gråtonebillede, hvidt hvor noget bevæger sig, i klippets størrelse.
- `crop`: den del af det oprettede foto, klippet viser, 0–1 fra øverste venstre hjørne (x, y, bredde, højde).
- `mtime`: fotoets ændringstidspunkt; et foto, der er ændret siden, vises stille.

Indekset læses igen under visningen, så klip tilføjet imens kommer med. Klippene kan laves med enhver billede-til-video-model; forfatteren laver dem på Mac'en med Wan 2.2 TI2V-5B, hvilket tager over en time pr. billede. Det virker med linse-overgangene overalt og med overtoning på et tv, AirPlay og Chromecast.

## Hvor billederne kan vises

| Enhed | Sådan | Status |
|---|---|---|
| DLNA/UPnP-tv | Én sammenhængende videostream | Testet på et Panasonic TX-55HZ1000E. Andre tv kan opføre sig anderledes. |
| AirPlay (Apple TV) | Live-HLS via AirPlay-knappen i et lille vindue | Eksperimentelt. Det spillede på et Apple TV 4K, men i den eneste lange test kom det bagud og gik i stå efter omkring 15 minutter. |
| Google Cast | Live-HLS | Skrevet, men aldrig prøvet på en rigtig enhed. |
| En skærm på din Mac | Fuld skærm. Esc eller et klik afslutter showet. | Med i programmet, men ikke en del af de dokumenterede test. |

Vi hører meget gerne om andre tv: [opret et issue](../../issues) med tv-model og resultat.

## Krav

macOS 14 Sonoma eller nyere, på Apple silicon eller Intel. Et tv skal være på samme netværk som din Mac.

## Installation

1. Hent `TV-Fotos.zip` under [Releases](../../releases/latest), og pak filen ud.
2. Flyt **TV Fotos** til Programmer, og prøv at åbne det.
3. macOS blokerer programmet, fordi det ikke er signeret med et betalt Apple Developer ID. Gå til **Systemindstillinger → Anonymitet & sikkerhed**, og klik på **Åbn alligevel**.
4. Giv adgang til det lokale netværk, når du bliver spurgt. Ellers kan programmet ikke finde dit tv.

Hvis macOS skriver, at programmet er beskadiget, kan du fjerne download-mærket i Terminal:

```bash
xattr -dr com.apple.quarantine "/Applications/TV Fotos.app"
```

Gør det kun, hvis du stoler på den hentede fil. Alternativet er selv at bygge programmet.

## Byg fra kildekoden

Du skal bruge Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/tomasznonspam-sketch/tv-fotos.git
```

```bash
cd tv-fotos && ./build.sh
```

Programmet havner i `~/Applications/TV Fotos.app` og erstatter en eventuel kopi, der allerede ligger der.

## Sådan virker det

1. **Scanning:** Programmet samler billederne fra dine mapper og grupperer dem efter mappe.
2. **Indlæsning:** ImageIO afkoder de næste billeder i den størrelse, de skal vises i, så selv store filer bruger lidt hukommelse.
3. **Tegning:** Core Image tegner billederne i videoen: stillestående billeder, overgange og toning gennem sort.
4. **Kodning:** Hardwarekoderen (VideoToolbox) laver billederne om til HEVC eller H.264 i en MPEG-TS-stream.
5. **Levering:** En lille HTTP-server i programmet sender streamen til tv'et. DLNA får én sammenhængende stream, og AirPlay og Google Cast får live-HLS. En skærm på din Mac springer streamen over og tegner direkte.
6. **Styring:** Tv'et findes på netværket (SSDP eller Bonjour) og får besked på at afspille streamen. Stop på tv'ets fjernbetjening, eller at tv'et slukkes, afslutter showet; pause og afspil på fjernbetjeningen virker som normalt.

Dine billeder bliver på dit eget netværk. Programmet har ingen konti, ingen analyse og ingen onlinetjenester, og mens et show kører, kan streamen læses af enheder på dit lokale netværk.

## Godt at vide

- **Hold programmet åbent:** Videoen laves løbende på din Mac, så showet slutter, hvis programmet lukkes.
- **Din Mac holdes vågen:** Så længe showet bliver set, forhindrer programmet, at din Mac går i dvale (og også skærmen, når showet vises på Mac'ens egen skærm). Når tv'et i nogle minutter ikke læser streamen, kan din Mac gå i dvale igen.
- **Netværksmapper:** En mappe på en NAS skal være tilgængelig, når showet starter. Programmet kan forbinde til en gemt mappe igen efter en genstart.
- **Hukommelse:** Regn med omkring 0,8 GB RAM til et 4K-show.
- **Forstærkere:** Med HDMI Control (CEC) kan et tv og en AV-forstærker skifte indgang for hinanden og afbryde showet. Det kan hjælpe at slå HDMI Control fra på forstærkeren.
- **Filer på din Mac:** Indstillinger og gemte billeddata ligger i `~/Library/Application Support/TVFotos`, og loggen er `~/Library/Logs/TVFotos.log`.

## Test uden tv

`test/main.swift` kører motoren uden vinduet. Denne kommando skriver f.eks. 12 sekunders Full HD-video til en fil:

```bash
swiftc -O $(ls Sources/*.swift | grep -v App.swift) test/main.swift -o /tmp/tvfotos-cli && /tmp/tvfotos-cli file /tmp/out.ts 12 fhd
```

Testen bruger de mapper, der er gemt i dine indstillinger, og tilføjer de brugte billeder til listen over viste billeder.

## Licens

[MIT](LICENSE). Du må frit bruge, ændre og dele programmet. Der er ingen garanti.

---

Lavet af [Foto Tomasz](https://fo-to.dk), eventfotograf i København.
