# Third-party licenses

OmniFly includes two Windows programs built with PyInstaller: `DroneBridge`
(gamepad) and `PanoramaWorker` (panorama and image conversion). They contain the
components below. Each stays under its own license. Full texts are in
`licenses/`. Versions are pinned in `requirements.txt`.

| Component | Version | License | Text |
|---|---|---|---|
| CPython runtime and its bundled libraries (OpenSSL, libffi, zlib and others) | 3.12 | PSF-2.0 and others; OpenSSL Apache-2.0 | `licenses/python/`, `licenses/common/Apache-2.0.txt` |
| PyInstaller bootloader and runtime hooks | 6.22.3 / 2026.11 | GPL-2.0-or-later with bootloader exception; runtime hooks Apache-2.0 | `licenses/pyinstaller/` |
| setuptools, packaging, altgraph (if included by the build) | 84.2.1 / 26.4 / 0.17.5 | MIT; Apache-2.0 or BSD; MIT | `licenses/setuptools/`, `licenses/packaging/`, `licenses/altgraph/` |
| NumPy, OpenBLAS and other bundled code | 2.6.0 | BSD-3-Clause and others | `licenses/numpy/` |
| Pillow and bundled image libraries | 13.0.0 | MIT-CMU and others | `licenses/pillow/` |
| pillow-avif-plugin, libavif and codecs | 1.6.0 | BSD-style and others | `licenses/pillow-avif-plugin/` |
| pi-heif (Python code) | 1.4.0 | BSD-3-Clause | `licenses/pi-heif/` |
| **libheif** | 1.23.0 | **LGPL-3.0** | `licenses/common/LGPL-3.0.txt`, `GPL-3.0.txt` |
| **libde265** | 1.1.1 | **LGPL-3.0** | `licenses/common/LGPL-3.0.txt`, `GPL-3.0.txt` |
| libgcc, libstdc++ | MinGW-w64 | GPL-3.0 with GCC Runtime Library Exception | `licenses/common/` |
| libwinpthread | MinGW-w64 | MIT and BSD | `licenses/common/winpthreads.txt` |
| **pygame** | 2.6.1 | **LGPL-2.1** | `licenses/pygame/` |
| SDL2, SDL_image, SDL_mixer, SDL_ttf, zlib | shipped with pygame | Zlib | `licenses/pygame-bundled/` |
| FreeType | shipped with pygame | FreeType License (FTL) | `licenses/pygame-bundled/` |
| libpng, libjpeg, libtiff, libwebp | shipped with pygame | permissive | `licenses/pygame-bundled/` |
| libogg, libopus, opusfile, libmodplug, PortMidi | shipped with pygame | BSD, public domain, MIT-style | `licenses/pygame-bundled/` |
| Microsoft Visual C++ runtime | as shipped | Microsoft redistributable terms | Microsoft |

Note: `licenses/pi-heif/LICENSES_bundled.txt` is the upstream file and lists
older libheif and libde265 version numbers. The table above gives the versions
found in the Windows binaries.

This software is based in part on the work of the Independent JPEG Group.
Portions of this software are copyright The FreeType Project
(https://freetype.org). All rights reserved.

## LGPL components: source code and replacement

OmniFly uses libheif, libde265 and pygame, which are covered by the LGPL.

Their source code is included in the installed package, in
`licenses/source/third_party/` (in the repository: `third_party_sources/`),
together with the libheif build scripts. The source of the two helper programs
and the build script are in `licenses/source/`.

These libraries are separate files inside the program folders. You may replace
them with your own compatible builds, and you may reverse engineer the programs
as far as needed to debug such changes.
