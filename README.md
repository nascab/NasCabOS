<div align="center">
  <img src="https://nas.cab/home/logo.png" width="120" alt="NasCabOS" />

  <h1>NasCabOS</h1>

  <p><b>Cross-platform NAS software for remotely managing photos, videos, music, books and files</b></p>
  <p>No dedicated hardware required · Full platform coverage · 100% open source</p>

  <p>
    <a href="https://nas.cab">Official Website</a> ·
    <a href="https://nas.cab/#download">Download</a> ·
    <a href="https://nas.cab/client">Web Client</a> ·
    <a href="https://nas.cab/others/help.html">Help Center</a>
  </p>

  <p>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MITNC-blue.svg" alt="MITNC License" /></a>
    <img src="https://img.shields.io/badge/100%25-Open%20Source-2ea44f.svg" alt="100% Open Source" />
    <img src="https://img.shields.io/badge/Server-Windows%20%7C%20macOS%20%7C%20Docker%20%7C%20Node.js-555555.svg" alt="Server platforms" />
    <img src="https://img.shields.io/badge/Client-Windows%20%7C%20macOS%20%7C%20Android%20%7C%20iOS%20%7C%20TV%20%7C%20Web-555555.svg" alt="Client platforms" />
  </p>

  <p><b>English</b> | <a href="README.cn.md">简体中文</a></p>
</div>

---

## Why do you need NasCabOS?

- Too many photos to organize?
- Want to watch hundreds of movies on your iPad and phone anytime?
- Want to centrally store and manage files but don't know how?
- Want to regularly back up important files?
- Network storage hardware is too expensive and complex, public cloud is too slow?
- Company needs to manage file access permissions for each employee?

**NasCabOS solves all these problems for you.**

It does not change your existing folder structure or storage location. Just tell NasCabOS where your photos, movies, music and books are stored, and it organizes everything for you — install and use immediately, uninstall anytime.

## Features

| Feature | What it does | Highlights |
| --- | --- | --- |
| <img src="https://nas.cab/home/app_icons/photo.webp" width="32" alt=""> **Photo Management** | Creative smart albums: create a `Smart Date` album, pick your birthday, and get a birthday photo collection for every year in seconds | `Timeline` `Map view` `Smart album` `Face recognition` `Smart classification` `EXIF` `AI recognition` `360 panoramas` |
| <img src="https://nas.cab/home/app_icons/movie.webp" width="32" alt=""> **Video Management** | Supports almost all video formats, matches posters automatically by filename, real-time transcoding with hardware decoding | `Real-time transcoding` `Poster matching` `Blu-ray` `All formats` `Multiple classifications` |
| <img src="https://nas.cab/home/app_icons/music.webp" width="32" alt=""> **Music Management** | Reads ID3 tags, matches lyrics automatically or loads local lyrics | `MP3` `FLAC` `WAV` `WMA` `AAC` `M4A` `OGG` `OPUS` |
| <img src="https://nas.cab/home/app_icons/folder.webp" width="32" alt=""> **File Management** | Browse your computer's file system over the network, upload and download files, preview PDFs, images, videos and documents | `Document view` `Image browser` `Video playback` `Upload/Download` `Online unzip preview` `Mount cloud drive` `Quick share` `Operation log` |
| <img src="https://nas.cab/home/app_icons/share.webp" width="32" alt=""> **Disk Sharing** | Share files from your computer with other PCs on the network and transfer files between devices | `FTP` `SFTP` `WebDAV` |
| <img src="https://nas.cab/home/app_icons/mounts.webp" width="32" alt=""> **Mount Network Disk** | Mount FTP / SFTP / WebDAV network disks to your server as local disks | `FTP` `SFTP` `WebDAV` |
| <img src="https://nas.cab/home/app_icons/book.webp" width="32" alt=""> **Book Management** | Manage books and comics, with custom reading lists and favorites | `Mobi/Azw3` `Epub` `Txt` `PDF` `zip/rar/cbz/cbr comics` |
| <img src="https://nas.cab/home/app_icons/encrypted.webp" width="32" alt=""> **Encrypted Space** | Create encrypted spaces to hide sensitive files | `AES256 encryption` `Hide sensitive files` |
| <img src="https://nas.cab/home/app_icons/terminal.webp" width="32" alt=""> **Terminal** | Remote connection, control your device via command line | `Remote terminal` `Command line control` |
| <img src="https://nas.cab/home/app_icons/user.webp" width="32" alt=""> **Multi-User** | Create multiple users and set independent permissions for each of them | `Multi-user management` `Independent permissions` |
| <img src="https://nas.cab/home/app_icons/docker.webp" width="32" alt=""> **Docker** | Manage Docker containers and images on your server anytime | `Container management` `Image management` |
| <img src="https://nas.cab/home/app_icons/transmission.webp" width="32" alt=""> **Transmission** | Remotely manage your PT/BT download tasks anytime, anywhere | `PT/BT download` `Remote management` |

## P2P Remote Access

Supports P2P direct connection and relay remote access. Use a member-exclusive pairing code to connect directly to your own host — no need to worry about complex network issues. [Learn more](https://nas.cab/others/helpP2p.html)

**Security**

- WebRTC encrypted protocol transmission
- 2FA two-factor authentication (Google, Microsoft and other authenticator apps)
- Blacklist / whitelist login IP support

## Platforms

**Server** — requirements: 4 GB available RAM, dual-core CPU, at least 10 GB free system disk space

| Platform | Requirements | Get it |
| --- | --- | --- |
| <img src="https://nas.cab/home/assets/windows.png" width="20" alt=""> Windows (x64) | Windows 10 or later | [Download](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/macos.png" width="20" alt=""> macOS (Apple Silicon / Intel) | macOS 14 or later | [Download](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/docker.png" width="20" alt=""> Docker | x86-64 / ARM64 | [Deployment guide](https://nas.cab/others/helpDocker.html) |
| Any computer with Node.js | — | [Run from source](#run-from-source) |

**Client**

| Platform | Get it |
| --- | --- |
| <img src="https://nas.cab/home/assets/windows.png" width="20" alt=""> Windows (x64) | [Download](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/macos.png" width="20" alt=""> macOS (Universal) | [Download](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/android.png" width="20" alt=""> Android | [Download](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/androidtv.png" width="20" alt=""> Android TV | [Download](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/apple.png" width="20" alt=""> iOS | [App Store](https://apps.apple.com/app/nascabos) |
| <img src="https://nas.cab/home/assets/appletv.png" width="20" alt=""> Apple TV | [App Store](https://apps.apple.com/us/app/nascabos-tv/id6761257977) |
| <img src="https://nas.cab/home/assets/harmony.png" width="20" alt=""> HarmonyOS | [AppGallery](https://appgallery.huawei.com/app/nascabos) |
| <img src="https://nas.cab/home/assets/web.png" width="20" alt=""> Web | [nas.cab/client](https://nas.cab/client) |

## Editions

| | Free | Family | Enterprise |
| --- | --- | --- | --- |
| All local features | ✓ | ✓ | ✓ |
| Unlimited LAN access | ✓ | ✓ | ✓ |
| Self-hosted remote access | ✓ | ✓ | ✓ |
| Official remote access service | — | ✓ | ✓ |
| Independent pairing code | — | ✓ | ✓ |
| Server devices | — | Up to 2 | Up to 10 |
| Custom DDNS domain per device | — | ✓ | ✓ |

See [membership and version differences](https://nas.cab/others/vipDiff.html) for details.

## Project Structure

This repository contains the following projects:

| Project | Description |
| --- | --- |
| electron_server | Backend, uses electron + express to provide local services |
| flutter_client | Android + iOS + Windows + Mac clients, built with flutter for cross-platform support |
| tv_android | Android TV client |
| tv_apple | Apple TV client |
| harmony_client | HarmonyOS client |

## Run from Source

**Server**

First, download the dependency libraries and plugins provided in the [releases](https://github.com/nascab/NasCabOS/releases), then extract the `libs` and `onnx_models` of the corresponding platform to the root directory of `electron_server`. `libs` contains third-party plugins, and `onnx_models` contains OCR model files used for image recognition.

```bash
npm i
npm start
```

**Server (headless, no desktop UI)**

On machines without a desktop environment (headless servers, VMs, container-like hosts), run the backend with plain Node.js instead of Electron — no window, tray or auto-update is started:

```bash
npm run start:headless   # equivalent to: node src/main_nascab_os.js
```

`npm i` runs `postinstall` (`npx @electron/rebuild`), which rebuilds native modules for the Electron ABI. Headless mode runs on plain Node.js, so native modules must be rebuilt for the Node.js ABI:

```bash
cd electron_server

# 1. Install dependencies without running any install script (skips the Electron rebuild)
npm ci --ignore-scripts

# 2. Re-run the install scripts of native modules against the current Node.js
npm rebuild
```

- Native modules in use: `better-sqlite3`, `bcrypt`, `node-pty`, `nodejieba`, `sharp`, `onnxruntime-node`, `node-datachannel`. Step 2 downloads a prebuilt binary when one is available and compiles from source otherwise.
- Node.js 22 is recommended. Check the ABI with `node -p process.versions.modules`, and run `npm rebuild` again after changing the Node.js major version.
- Compiling from source needs a toolchain: `xcode-select --install` on macOS, `build-essential` and `python3` on Debian/Ubuntu. To force a source build for one module, use `npm rebuild better-sqlite3 --build-from-source`. `nodejieba` ships its own `node-pre-gyp` script, so run `npx @mapbox/node-pre-gyp install --fallback-to-build` inside `node_modules/nodejieba` when its prebuilt binary does not match your system (for example an older glibc).
- Verify (this really loads the native bindings — a plain `require()` can succeed even when the ABI mismatches, because `better-sqlite3` loads its binding lazily): `node -e "new (require('better-sqlite3'))(':memory:').close();require('bcrypt');require('node-pty');require('nodejieba');require('sharp');require('onnxruntime-node');require('node-datachannel');console.log('native modules ok')"`
- `npm run rebuild` and `npm run rebuild-sqlite` target Electron — do not use them for headless. Desktop and headless builds overwrite each other, so rebuild again after switching modes.
- `NODE_ENV` defaults to `production` in headless mode; set it explicitly to override.
- **Data directory** (databases, cache): set `NASCAB_DATA_DIR` (the legacy `userDataFolder` variable is still honoured). When unset, the platform default is used — Linux `$XDG_DATA_HOME/nascab` or `~/.local/share/nascab`, macOS `~/Library/Application Support/NasCabOS`, Windows `%APPDATA%/NasCabOS`. If a legacy `<cwd>/data/database` directory exists it keeps being used and a warning is printed, so upgrades do not look like data loss. Always point `NASCAB_DATA_DIR` to a directory outside the code tree.
- **Log directory**: `NASCAB_LOG_DIR`, defaults to `<data directory>/logs`.
- **Admin credentials**: on start, the current super admin username and password are written in plain text to `<data directory>/nascabos_admin_account` (mode `0600`, rewritten on every start). Change the password right after the first login.
- The web client is served from `electron_server/web/main`, see the Web section below.

**Client**

```bash
flutter pub get
flutter run -d win/ios/android/mac
```

**Web**

To serve the compiled web client from the server (static web access), build the flutter web version and place it under the `electron_server/web/main` directory.

## FAQ

**Q: What is the difference between NasCab and NasCabOS? Are the client and App compatible?**

A: NasCab and NasCabOS are two completely different products. The client, App and server are not compatible. The old version of NasCab is no longer maintained. NasCabOS is smarter, easier to use, and has broader device coverage. Please switch to NasCabOS as soon as possible.

**Q: Is NasCabOS an operating system?**

A: No, it is cross-platform software based on operating systems.

**Q: What are the differences between NasCabOS and traditional NAS hardware devices?**

A: NasCabOS does not require dedicated hardware. It can be installed directly on your existing operating system without complex settings. Install and use immediately. When not in use, it can be uninstalled at any time without changing your existing system disk and folder structure. It only organizes and reads data.

**Q: Does NasCabOS support disk RAID?**

A: RAID is a low-level function of the operating system that needs to be implemented on your operating system. As application software, NasCabOS does not support direct disk structure operations.

**Q: What should I do if I cannot access from LAN after installation?**

A: Check if the firewall has allowed NasCabOS.

**Q: What should I do if I forget the administrator account password after installation?**

A: You can reset it directly in the "Administrator" module of the server UI interface.

**Q: Can old NasCab membership be transferred to NasCabOS?**

A: Fully supported. Please complete the membership transfer in your [personal center](https://nas.cab/user/transfer).

More questions: [Help Center](https://nas.cab/others/help.html)

## Donations

If NasCab OS is helpful to you, we welcome your support:

<div align="center">

| WeChat Scan to Donate | PayPal |
| --- | --- |
| <img src="qrcode-wx.webp" width="200" alt="WeChat donation QR code" /> | [PayPal.Me/nascabos](https://paypal.me/nascabos) |

</div>

Business cooperation / Contact us: ypptec@126.com / ypptec@gmail.com

## License

Released under the [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE).
