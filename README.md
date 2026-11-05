# TV Fotos

**English** · [Dansk](README.da.md) · [Polski](README.pl.md)

A small native macOS app that plays an endless slideshow of your photo folders on a TV, with no ffmpeg, no server to set up and no cloud. Point it at a folder on your Mac or NAS, choose a TV and press Start.

**New in 1.1:** choose which photos to show, by date, tag, rating or label. See [Filters](#filters).

![The TV Fotos window](docs/screenshot.png)

## What it does

- **Endless show:** it keeps going through your folders until you stop it.
- **Grouped by folder:** each folder, and optionally each subfolder, is a group. Photos crossfade inside a group and fade through black between groups.
- **Your choice of order:** folders and photos can each be random or in order, with all photos of a folder or only a set number.
- **No repeats too soon:** photos already shown are skipped until a folder has been shown completely. You can reset this at any time.
- **Adjustable pace:** 3–15 seconds per photo and 0.5–3 seconds per transition.
- **Quality:** 4K (HEVC), or Full HD (H.264) for older TVs.
- **Photo formats:** JPEG, HEIC, PNG and TIFF, with camera orientation respected.
- **Filters:** show only photos from a chosen period, years or seasons, or with chosen tags, a minimum rating or a label.
- **Languages:** English, Polish and Danish, following the language of your Mac.

The show has no sound. Start your music separately if you want some.

## Filters

![The Filters section](docs/filters.png)

Filters use what is already stored in your photos: the capture date (EXIF or XMP), tags (IPTC or XMP), and the rating and label (XMP), such as those written by Lightroom. Different kinds of filters must all match. Within a kind any choice is enough, and for tags you can ask for all chosen ones instead. A counter shows how many photos match, and photos stay grouped by folder.

The app reads this data once and remembers it in `photo-index.json`, next to its settings:

- **First time:** this runs in the background, one photo at a time. On a home NAS, 7,578 photos took about 11 minutes. Until it ends, filters cover only the photos read so far.
- **After that:** only new and changed photos are read, and deleted ones are forgotten. Checking those 7,578 photos took about 30 seconds.
- **When it checks:** when the app opens and when you press Start, if filters are on, or when you click **Check for new photos**. With filters off, nothing is read.
- **New photos:** photos found when you press Start join the next start of the show.

Filtering by place and by people is not available yet.

## Where it can show photos

| Target | How | Status |
|---|---|---|
| DLNA / UPnP TV | One continuous video stream | Tested on a Panasonic TX-55HZ1000E. Other TVs may behave differently. |
| AirPlay (Apple TV) | Live HLS, using the AirPlay button in a small window | Experimental. It played on an Apple TV 4K, but in the only long test it fell behind and stalled after about 15 minutes. |
| Google Cast | Live HLS | Written, but never tried on a real device. |
| A display of your Mac | Full screen. Esc or a click ends the show. | Included, not part of the recorded tests. |

Reports from other TVs are very welcome: please [open an issue](../../issues) with your TV model and the result.

## Requirements

macOS 14 Sonoma or later, on Apple silicon or Intel. A TV needs to be on the same network as the Mac.

## Install

1. Download `TV-Fotos.zip` from [Releases](../../releases/latest) and unzip it.
2. Move **TV Fotos** to Applications and try to open it.
3. macOS will block it, because the app is not signed with a paid Apple Developer ID. Go to **System Settings → Privacy & Security** and click **Open Anyway**.
4. Allow access to the local network when asked. Without it the app cannot find your TV.

If macOS says the app is damaged, remove the download flag in Terminal:

```bash
xattr -dr com.apple.quarantine "/Applications/TV Fotos.app"
```

Do this only if you trust the download. Building it yourself is the alternative.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/tomasznonspam-sketch/tv-fotos.git
```

```bash
cd tv-fotos && ./build.sh
```

This puts the app in `~/Applications/TV Fotos.app`, replacing any copy already there.

## How it works

1. **Scan:** the app lists the photos in your folders and groups them by folder.
2. **Load:** ImageIO decodes the next photos at the output size, so even large files use little memory.
3. **Render:** Core Image draws the frames: holds, crossfades and fades through black.
4. **Encode:** the hardware encoder (VideoToolbox) turns the frames into HEVC or H.264 in an MPEG-TS stream.
5. **Serve:** a small HTTP server inside the app gives the stream to the TV. DLNA gets one continuous stream, AirPlay and Google Cast get live HLS. A display of the Mac skips streaming and draws directly.
6. **Control:** the TV is found on the network (SSDP or Bonjour) and told to play the stream. If a DLNA TV stops, the app starts the stream again.

Your photos stay on your network. The app has no accounts, analytics or online services, and the stream is readable by devices on your local network while a show is running.

## Good to know

- **Keep the app open:** the video is made live on the Mac, so the show ends if the app is closed.
- **Keep the Mac awake:** the app does not prevent sleep yet, so set your Mac not to sleep during a show.
- **Network folders:** a NAS folder needs to be available when the show starts. The app can reconnect a saved folder after a restart.
- **Memory:** expect about 0.8 GB of RAM for a 4K show.
- **Receivers:** with HDMI Control (CEC), a TV and an AV receiver can switch each other's inputs and interrupt the show. Turning HDMI Control off on the receiver can help.
- **Files on your Mac:** settings and remembered photo data are in `~/Library/Application Support/TVFotos` and the log is `~/Library/Logs/TVFotos.log`.

## Testing without a TV

`test/main.swift` runs the engine without the window. For example, this writes 12 seconds of Full HD video to a file:

```bash
swiftc -O $(ls Sources/*.swift | grep -v App.swift) test/main.swift -o /tmp/tvfotos-cli && /tmp/tvfotos-cli file /tmp/out.ts 12 fhd
```

It uses the folders saved in your settings and adds the photos it uses to the list of shown photos.

## License

[MIT](LICENSE). You can use, change and share it freely. It comes with no warranty.

---

Made by [Foto Tomasz](https://fo-to.dk), event photographer in Copenhagen.
