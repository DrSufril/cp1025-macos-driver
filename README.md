# HP LaserJet CP1025 driver for macOS

A native driver for the **HP LaserJet CP1025 / CP1025nw** color laser printer on current
macOS, for **Apple Silicon and Intel**. It also includes **Printer Status**, a small menu bar app
that shows the printer's connection, print jobs and **toner levels**.

HP's official driver for this printer (2015) is Intel-only and fails on recent macOS:
jobs end with **"Filter failed"** (`hpcp1020` crashes on a missing color profile).
This project replaces it with the open-source [foo2zjs](https://github.com/koenkooi/foo2zjs)
engine plus a small adapter for the macOS printing system.

> Not affiliated with or endorsed by HP Inc. "HP" and "LaserJet" are trademarks of HP Inc.

## Install

1. Download **`CP1025-macOS-Driver-<version>.pkg`** from the
   [Releases](../../releases/latest) page.
2. Connect the printer by **USB** and switch it on.
3. Open the `.pkg`. It's signed with a Developer ID and notarized by Apple, so it opens normally.
4. Follow the installer. It adds a printer named **HP LaserJet CP1025** for every connected CP1025.

If the printer wasn't connected during install, connect it later and add it in
**System Settings → Printers & Scanners → Add Printer**. Check that **Use** shows
*HP LaserJet CP1025 (foo2zjs, native)*.

Requires macOS 13 Ventura or later.

## Features

**Driver**
- Color and black & white, 600 dpi
- A4, Letter, Legal, Executive, A5, B5, A6, Envelope #10 and DL
- Native universal binaries: no Rosetta and no Ghostscript needed

**Printer Status (menu bar app)**
- USB connection and print queue state, with an icon that changes when there's a problem
- Waiting print jobs, which you can cancel one by one or all at once
- **Toner levels** for black, cyan, magenta and yellow plus the imaging drum, with part numbers,
  read straight from the printer
- Printer notices such as "non-HP cartridge"
- Notifications when the printer disconnects, a job fails, printing finishes, or toner gets low (≤ 10%)
- Print Test Page, Resume Printer, and Open at login

## Troubleshooting

| Problem | Fix |
|---|---|
| The job "completes" but nothing prints | Switch the printer **off and on**, then print again. A crashed HP-driver job can leave it waiting for data. |
| "Filter failed" | The queue is still using HP's old driver. Remove the printer and add it again with *HP LaserJet CP1025 (foo2zjs, native)*. |
| Toner levels say "didn't report" | Check the USB connection. Toner levels are only available over USB. |
| Colors look off | The color conversion is basic and doesn't use HP's calibration profiles. Black and white is unaffected. |

## Uninstall

```sh
sudo /Library/Printers/foo2zjs/uninstall.sh
```

This removes the printer queues that use this driver, the driver files and Printer Status.

## How it works

```
App ──PDF──▶ cgpdftoraster (macOS) ──CUPS raster──▶ rastertozjs ──PBM/CMYK bitmaps──▶ foo2zjs ──ZjStream──▶ USB
```

- **`driver/rastertozjs.c`** is a CUPS filter. It reads macOS's raster output, converts RGB to CMYK,
  applies Floyd–Steinberg dithering to 1 bit, and pipes the pages to foo2zjs with the CP1025 settings
  (`-z3 -P -L0`).
- **`driver/HP-LaserJet-CP1025-foo2zjs.ppd`** is the printer description, installed to
  `/Library/Printers/PPDs/Contents/Resources/` so macOS can match the printer automatically.
- **`third_party/foo2zjs/`** contains the unmodified foo2zjs ZjStream encoder and JBIG library
  (version 20200505, from Debian's source package).
- **`app/ledmquery.c`** reads toner levels over HP's LEDM interface: HTTP requests sent over a
  vendor-specific USB interface (class ff/04/01). It requests `/DevMgmt/ConsumableConfigDyn.xml` and
  `/DevMgmt/ProductStatusDyn.xml`.
- **`app/PrinterStatus.swift`** is the SwiftUI menu bar app.

## Build from source

Requires the Xcode Command Line Tools (`xcode-select --install`).

```sh
./build.sh                  # -> dist/CP1025-macOS-Driver-1.0.0.pkg
VERSION=1.0.1 ./build.sh    # set a different version
```

### Signing and notarization

Without signing settings, `build.sh` produces an ad-hoc signed build with an unsigned installer.
To sign with Developer ID and notarize, save a `notarytool` login once:

```sh
xcrun notarytool store-credentials <profile> --apple-id <apple-id> --team-id <TEAMID>
```

Then build with your identities:

```sh
APP_SIGN="Developer ID Application: Your Name (TEAMID)" \
PKG_SIGN="Developer ID Installer: Your Name (TEAMID)" \
NOTARY_PROFILE=<profile> VERSION=1.0.1 ./build.sh
```

The script signs every binary with the hardened runtime, signs the installer, submits it to Apple,
staples the notarization ticket, and checks it with `spctl`.

## Credits and license

- [foo2zjs](https://github.com/koenkooi/foo2zjs) by Rick Richardson, GPL-2.0-or-later
- JBIG-KIT by Markus Kuhn, GPL-2.0-or-later

This project is distributed under the **GNU General Public License v2.0 or later**. See
[LICENSE](LICENSE).
