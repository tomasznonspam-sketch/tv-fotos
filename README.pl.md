# TV Fotos

[English](README.md) · [Dansk](README.da.md) · **Polski**

Mała, natywna aplikacja na macOS, która wyświetla na telewizorze niekończący się pokaz zdjęć z Twoich folderów, bez ffmpeg, bez stawiania serwera i bez chmury. Wskazujesz folder na Macu lub NAS-ie, wybierasz telewizor i klikasz Start.

**Nowość w wersji 1.1:** możesz wybrać, które zdjęcia mają być pokazywane, według daty, tagu, oceny lub etykiety. Zobacz [Filtry](#filtry).

![Okno TV Fotos](docs/screenshot.png)

## Co potrafi

- **Pokaz bez końca:** przechodzi przez kolejne foldery, dopóki go nie zatrzymasz.
- **Grupy według folderów:** każdy folder, a opcjonalnie każdy podfolder, to osobna grupa. W grupie zdjęcia płynnie się przenikają, a między grupami obraz przechodzi przez czerń.
- **Dowolna kolejność:** foldery i zdjęcia mogą iść losowo lub po kolei, wszystkie zdjęcia z folderu albo tylko wybrana ich liczba.
- **Bez szybkich powtórek:** pokazane zdjęcia są pomijane, dopóki nie skończą się w danym folderze. Tę listę można w każdej chwili wyzerować.
- **Regulowane tempo:** 3–15 sekund na zdjęcie i 0,5–3 sekundy na przejście.
- **Jakość:** 4K (HEVC) albo Full HD (H.264) dla starszych telewizorów.
- **Formaty zdjęć:** JPEG, HEIC, PNG i TIFF, z zachowaniem orientacji z aparatu.
- **Filtry:** tylko zdjęcia z wybranego okresu, lat lub pór roku, z wybranymi tagami, minimalną oceną lub etykietą.
- **Języki:** polski, angielski i duński, zgodnie z językiem Maca.

Pokaz nie ma dźwięku. Jeśli chcesz muzyki, włącz ją osobno.

## Filtry

![Sekcja Filtry](docs/filters.png)

Filtry korzystają z tego, co już jest zapisane w zdjęciach: daty zrobienia (EXIF lub XMP), tagów (IPTC lub XMP) oraz oceny i etykiety (XMP), np. zapisanych przez Lightrooma. Różne rodzaje filtrów muszą pasować jednocześnie. W ramach jednego rodzaju wystarczy dowolny wybór, a przy tagach można wymagać wszystkich wybranych. Licznik pokazuje, ile zdjęć pasuje, a zdjęcia dalej są grupowane według folderów.

Aplikacja odczytuje te dane raz i zapamiętuje je w pliku `photo-index.json`, obok ustawień:

- **Pierwszy raz:** odczyt działa w tle, po jednym zdjęciu. Na domowym NAS-ie 7578 zdjęć zajęło około 11 minut. Do tego czasu filtry obejmują tylko odczytane zdjęcia.
- **Później:** odczytywane są tylko nowe i zmienione zdjęcia, a usunięte są zapominane. Sprawdzenie tych 7578 zdjęć zajęło około 30 sekund.
- **Kiedy sprawdza:** przy otwarciu aplikacji i po kliknięciu Start, jeśli filtry są włączone, albo po kliknięciu **Sprawdź nowe zdjęcia**. Przy wyłączonych filtrach nic nie jest odczytywane.
- **Nowe zdjęcia:** zdjęcia znalezione po kliknięciu Start dołączą przy następnym uruchomieniu pokazu.

Filtrów według miejsc i osób jeszcze nie ma.

## Ruchome zdjęcia

Zdjęcia mogą na chwilę ożyć, jak ruchome zdjęcia w gazecie czarodziejów: zdjęcie wchodzi jak zwykle, a przed przejściem do następnego porusza się na nim to, co może się ruszać (waran odchodzi, liście się kołyszą, woda faluje). Z klipu bierze się tylko to, co się rusza, przez miękką maskę; reszta zostaje ostrym zdjęciem. Nic się nie zapętla.

TV Fotos nie robi klipów, tylko pokazuje klipy zrobione wcześniej, więc sam pokaz zostaje lekki. Włącz **Ruchome zdjęcia** i wybierz folder z klipami. Musi w nim być `index.json`:

```json
{"photos": {"/Users/me/Pictures/2019/waran.jpg": {
  "clip": "waran.mov", "mask": "waran-maska.png", "fps": 24, "frames": 121,
  "crop": [0.0, 0.0, 1.0, 1.0], "mtime": 1553500000}}}
```

- `clip`: krótki film (HEVC lub H.264), na którym zdjęcie ożywa, przy nieruchomej kamerze. Pierwsza klatka powinna być taka jak zdjęcie.
- `mask`: obraz w odcieniach szarości, biały tam, gdzie coś się rusza, w rozmiarze klipu.
- `crop`: część wyprostowanego zdjęcia, którą pokazuje klip, 0–1 od lewego górnego rogu (x, y, szerokość, wysokość).
- `mtime`: czas zmiany zdjęcia; zdjęcie zmienione później pokazuje się nieruchome.

Indeks jest czytany na nowo w trakcie pokazu, więc klipy dodane w międzyczasie też się pojawią. Klipy można zrobić dowolnym modelem zdjęcie→film; autor robi je na Macu modelem Wan 2.2 TI2V-5B, co trwa ponad godzinę na zdjęcie. Działa z przejściami „soczewka” wszędzie, a z przenikaniem na telewizorze, AirPlay i Chromecaście.

## Gdzie można wyświetlać zdjęcia

| Urządzenie | Sposób | Stan |
|---|---|---|
| Telewizor DLNA / UPnP | Jeden ciągły strumień wideo | Testowane na Panasonicu TX-55HZ1000E. Inne telewizory mogą zachowywać się inaczej. |
| AirPlay (Apple TV) | HLS na żywo, przez przycisk AirPlay w małym oknie | Eksperymentalne. Grało na Apple TV 4K, ale w jedynym dłuższym teście po około 15 minutach zaczęło się opóźniać i stanęło. |
| Google Cast | HLS na żywo | Napisane, ale nigdy nie próbowane na prawdziwym urządzeniu. |
| Ekran Maca | Pełny ekran. Esc lub kliknięcie kończy pokaz. | Dostępne, ale poza udokumentowanymi testami. |

Informacje o innych telewizorach są bardzo mile widziane: [zgłoś je w Issues](../../issues), podając model i wynik.

## Wymagania

macOS 14 Sonoma lub nowszy, na Apple silicon albo Intelu. Telewizor musi być w tej samej sieci co Mac.

## Instalacja

1. Pobierz `TV-Fotos.zip` z [Releases](../../releases/latest) i rozpakuj.
2. Przenieś **TV Fotos** do Aplikacji i spróbuj otworzyć.
3. macOS to zablokuje, bo aplikacja nie ma płatnego podpisu Apple Developer ID. Wejdź w **Ustawienia systemowe → Prywatność i ochrona** i kliknij **Otwórz mimo to**.
4. Zezwól na dostęp do sieci lokalnej, gdy pojawi się pytanie. Bez tego aplikacja nie znajdzie telewizora.

Jeśli macOS napisze, że aplikacja jest uszkodzona, usuń znacznik pobrania w Terminalu:

```bash
xattr -dr com.apple.quarantine "/Applications/TV Fotos.app"
```

Zrób to tylko wtedy, gdy ufasz pobranemu plikowi. Alternatywą jest samodzielne zbudowanie aplikacji.

## Budowanie ze źródeł

Potrzebne są Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/tomasznonspam-sketch/tv-fotos.git
```

```bash
cd tv-fotos && ./build.sh
```

Aplikacja trafi do `~/Applications/TV Fotos.app` i zastąpi kopię, która już tam jest.

## Jak to działa

1. **Skanowanie:** aplikacja zbiera zdjęcia z folderów i grupuje je według folderów.
2. **Wczytywanie:** ImageIO dekoduje kolejne zdjęcia w rozmiarze wyjściowym, więc nawet duże pliki zajmują mało pamięci.
3. **Rysowanie:** Core Image tworzy klatki: postój, przenikanie i przejście przez czerń.
4. **Kodowanie:** sprzętowy koder (VideoToolbox) zamienia klatki na HEVC lub H.264 w strumieniu MPEG-TS.
5. **Udostępnianie:** mały serwer HTTP w aplikacji przekazuje strumień telewizorowi. DLNA dostaje jeden ciągły strumień, AirPlay i Google Cast dostają HLS na żywo. Ekran Maca pomija strumień i rysuje obraz bezpośrednio.
6. **Sterowanie:** telewizor jest wyszukiwany w sieci (SSDP lub Bonjour) i dostaje polecenie odtwarzania. Stop na pilocie telewizora albo wyłączenie telewizora kończy pokaz; pauza i odtwarzanie z pilota działają normalnie.

Zdjęcia zostają w Twojej sieci. Aplikacja nie ma kont, analityki ani usług online, a w trakcie pokazu strumień może odczytać urządzenie w sieci lokalnej.

## Warto wiedzieć

- **Aplikacja musi być otwarta:** obraz powstaje na bieżąco na Macu, więc po jej zamknięciu pokaz się kończy.
- **Mac nie zasypia:** dopóki pokaz jest oglądany, aplikacja nie pozwala Macowi zasnąć (a przy pokazie na ekranie Maca także ekranowi). Gdy telewizor przez kilka minut nie czyta strumienia, Mac może znów zasnąć.
- **Foldery sieciowe:** folder na NAS-ie musi być dostępny w chwili startu pokazu. Zapisany folder aplikacja potrafi podłączyć ponownie po restarcie.
- **Pamięć:** pokaz 4K zajmuje około 0,8 GB RAM.
- **Amplitunery:** przy HDMI Control (CEC) telewizor i amplituner mogą przełączać sobie wejścia i przerywać pokaz. Może pomóc wyłączenie HDMI Control w amplitunerze.
- **Pliki na Macu:** ustawienia i zapamiętane dane zdjęć są w `~/Library/Application Support/TVFotos`, a dziennik to `~/Library/Logs/TVFotos.log`.

## Test bez telewizora

`test/main.swift` uruchamia silnik bez okna. To polecenie zapisuje np. 12 sekund obrazu Full HD do pliku:

```bash
swiftc -O $(ls Sources/*.swift | grep -v App.swift) test/main.swift -o /tmp/tvfotos-cli && /tmp/tvfotos-cli file /tmp/out.ts 12 fhd
```

Test korzysta z folderów zapisanych w ustawieniach i dopisuje użyte zdjęcia do listy pokazanych.

## Licencja

[MIT](LICENSE). Możesz swobodnie używać, zmieniać i udostępniać ten program. Nie ma żadnej gwarancji.

---

Autor: [Foto Tomasz](https://fo-to.dk), fotograf eventowy w Kopenhadze.
