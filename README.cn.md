<div align="center">
  <img src="https://nas.cab/home/logo.png" width="120" alt="NasCabOS" />

  <h1>NasCabOS</h1>

  <p><b>跨平台 NAS 软件，远程管理照片、影音、音乐、图书和文件</b></p>
  <p>无需专用设备 · 全端覆盖 · 100% 开源</p>

  <p>
    <a href="https://nas.cab">官方网站</a> ·
    <a href="https://nas.cab/#download">立即下载</a> ·
    <a href="https://nas.cab/client">网页端</a> ·
    <a href="https://nas.cab/others/help.html">帮助中心</a>
  </p>

  <p>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MITNC-blue.svg" alt="MITNC 许可证" /></a>
    <img src="https://img.shields.io/badge/100%25-Open%20Source-2ea44f.svg" alt="100% 开源" />
    <img src="https://img.shields.io/badge/Server-Windows%20%7C%20macOS%20%7C%20Docker%20%7C%20Node.js-555555.svg" alt="服务端平台" />
    <img src="https://img.shields.io/badge/Client-Windows%20%7C%20macOS%20%7C%20Android%20%7C%20iOS%20%7C%20TV%20%7C%20Web-555555.svg" alt="客户端平台" />
  </p>

  <p><b>简体中文</b> | <a href="README.md">English</a></p>
</div>

---

## 为什么需要使用 NasCabOS？

- 照片太多不好整理？
- 几百部电影想用 iPad 和手机随时看？
- 想把文件集中存储和管理，不知怎么办？
- 想把重要文件定期备份？
- 网络存储硬件太贵太复杂，公有云又太慢？
- 公司需要管理每个员工的文件访问权限？

**NasCabOS 帮您解决以上问题。**

不改变您原有的文件夹结构和存放位置，只需要告诉 NasCabOS 您的照片、电影、音乐、图书的位置，它会为您把一切都整理好 —— 安装即用，不使用时可随时卸载。

## 功能

| 功能 | 说明 | 亮点 |
| --- | --- | --- |
| <img src="https://nas.cab/home/app_icons/photo.webp" width="32" alt=""> **照片管理** | 独具创意的智能相册：创建一个「智能日期」相册，日期选择您的生日，几秒钟就能创建好每年的生日照片集锦 | `时间轴查看` `地图查看` `智能相册` `人脸识别` `智能分类` `EXIF 查看` `AI 识别` `360 全景照片` |
| <img src="https://nas.cab/home/app_icons/movie.webp" width="32" alt=""> **影音管理** | 支持几乎所有视频文件格式，可根据文件名自动匹配海报，实时转码并支持硬件解码 | `实时转码` `海报匹配` `蓝光原盘` `全格式支持` `多种分类方式` |
| <img src="https://nas.cab/home/app_icons/music.webp" width="32" alt=""> **音乐管理** | 支持读取音乐 ID3 标签，自动匹配歌词 / 加载本地歌词 | `MP3` `FLAC` `WAV` `WMA` `AAC` `M4A` `OGG` `OPUS` |
| <img src="https://nas.cab/home/app_icons/folder.webp" width="32" alt=""> **文件管理** | 通过网络浏览您计算机上的文件系统，上传下载文件，支持查看 PDF、图片、视频（实时转码）、各类文档 | `文档查看` `图片浏览` `视频播放` `上传下载` `在线解压预览` `挂载网盘` `快速分享` `操作日志` |
| <img src="https://nas.cab/home/app_icons/share.webp" width="32" alt=""> **磁盘共享** | 把您电脑中的文件共享给网络上其他 PC 使用，在不同设备间传递文件 | `FTP 协议` `SFTP 协议` `WebDAV 协议` |
| <img src="https://nas.cab/home/app_icons/mounts.webp" width="32" alt=""> **挂载网络磁盘** | 支持挂载 FTP / SFTP / WebDAV 协议的网络磁盘到您的服务端本地，作为本地磁盘使用 | `FTP` `SFTP` `WebDAV` |
| <img src="https://nas.cab/home/app_icons/book.webp" width="32" alt=""> **图书管理** | 管理您的图书和漫画，支持自定义书单、收藏 | `Mobi/Azw3` `Epub` `Txt` `PDF` `zip/rar/cbz/cbr 漫画` |
| <img src="https://nas.cab/home/app_icons/encrypted.webp" width="32" alt=""> **加密空间** | 创建加密空间，隐藏敏感文件 | `AES256 加密` `隐藏敏感文件` |
| <img src="https://nas.cab/home/app_icons/terminal.webp" width="32" alt=""> **终端功能** | 远程连接，通过命令行控制您的设备 | `远程终端` `命令行控制` |
| <img src="https://nas.cab/home/app_icons/user.webp" width="32" alt=""> **多用户** | 创建多个用户，为每个用户设置独立权限 | `多用户管理` `独立权限` |
| <img src="https://nas.cab/home/app_icons/docker.webp" width="32" alt=""> **Docker** | 随时管理服务器上的 Docker 容器和镜像 | `容器管理` `镜像管理` |
| <img src="https://nas.cab/home/app_icons/transmission.webp" width="32" alt=""> **Transmission** | 随时随地远程管理您的 PT/BT 下载任务 | `PT/BT 下载` `远程管理` |

## P2P 远程访问

支持 P2P 直连和中继远程访问，使用会员专属配对码，直接连接到自己的主机，无需担心复杂的网络问题。[了解详情](https://nas.cab/others/helpP2p.html)

**安全性**

- 使用 WebRTC 加密协议传输
- 支持 2FA 双因素认证（谷歌、微软等验证器软件）
- 支持黑白名单登录 IP

## 支持平台

**服务端** —— 配置要求：4G 可用内存，双核心 CPU，以及至少预留 10GB 系统盘空间

| 平台 | 系统要求 | 获取方式 |
| --- | --- | --- |
| <img src="https://nas.cab/home/assets/windows.png" width="20" alt=""> Windows (x64) | Windows 10 或以上 | [下载](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/macos.png" width="20" alt=""> macOS (Apple Silicon / Intel) | macOS 14 或以上 | [下载](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/docker.png" width="20" alt=""> Docker | x86-64 / ARM64 | [部署指南](https://nas.cab/others/helpDocker.html) |
| 任意支持 Node.js 的计算机 | — | [源码运行](#源码运行) |

**客户端**

| 平台 | 获取方式 |
| --- | --- |
| <img src="https://nas.cab/home/assets/windows.png" width="20" alt=""> Windows (x64) | [下载](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/macos.png" width="20" alt=""> macOS (Universal) | [下载](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/android.png" width="20" alt=""> Android | [下载](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/androidtv.png" width="20" alt=""> Android TV | [下载](https://nas.cab/#download) |
| <img src="https://nas.cab/home/assets/apple.png" width="20" alt=""> iOS | [App Store](https://apps.apple.com/app/nascabos) |
| <img src="https://nas.cab/home/assets/appletv.png" width="20" alt=""> Apple TV | [App Store](https://apps.apple.com/us/app/nascabos-tv/id6761257977) |
| <img src="https://nas.cab/home/assets/harmony.png" width="20" alt=""> HarmonyOS | [应用市场](https://appgallery.huawei.com/app/nascabos) |
| <img src="https://nas.cab/home/assets/web.png" width="20" alt=""> 网页端 | [nas.cab/client](https://nas.cab/client) |

## 版本区别

| | 免费版 | 家庭版 | 企业版 |
| --- | --- | --- | --- |
| 全部本地功能 | ✓ | ✓ | ✓ |
| 无限制局域网访问 | ✓ | ✓ | ✓ |
| 可自建外网访问通道 | ✓ | ✓ | ✓ |
| 官方远程访问服务 | — | ✓ | ✓ |
| 独立配对码连接 | — | ✓ | ✓ |
| 可绑定服务端设备 | — | 最多 2 台 | 最多 10 台 |
| 每台设备绑定自定义 DDNS 域名 | — | ✓ | ✓ |

详情查看[会员和版本区别](https://nas.cab/others/vipDiff.html)。

## 项目结构

本代码包含主要以下几个项目：

| 项目 | 说明 |
| --- | --- |
| electron_server | 后端，使用 electron + express 实现本地服务功能 |
| flutter_client | Android + iOS + Windows + Mac 客户端，使用 flutter 实现跨平台客户端 |
| tv_android | Android TV 端 |
| tv_apple | Apple TV 端 |
| harmony_client | 鸿蒙端 |

## 源码运行

**服务端**

先要将项目中 [releases](https://github.com/nascab/NasCabOS/releases) 提供的依赖库和插件下载到本地，然后将对应平台的 `libs` 以及 `onnx_models` 解压缩后放到 `electron_server` 根目录下。`libs` 中是第三方相关插件，`onnx_models` 中是 OCR 相关模型文件，用于图像识别。

```bash
npm i
npm start
```

**服务端（无头模式，不启动桌面界面）**

在没有桌面环境的机器上（无头服务器、虚拟机、类容器环境），可以不使用 Electron、直接用 Node.js 运行后端服务，此时不会启动窗口、托盘和自动更新：

```bash
npm run start:headless   # 等价于：node src/main_nascab_os.js
```

`npm i` 会执行 `postinstall`（`npx @electron/rebuild`），把原生模块按 Electron 的 ABI 重新编译。无头模式使用纯 Node.js 运行，因此原生模块必须按当前 Node.js 的 ABI 重新编译：

```bash
cd electron_server

# 1. 安装依赖，跳过所有安装脚本（避免按 Electron ABI 重编）
npm ci --ignore-scripts

# 2. 按当前 Node.js 重新执行原生模块的安装脚本
npm rebuild
```

- 涉及的原生模块：`better-sqlite3`、`bcrypt`、`node-pty`、`nodejieba`、`sharp`、`onnxruntime-node`、`node-datachannel`。第 2 步会优先下载预编译产物，没有可用产物时从源码编译。
- 推荐 Node.js 22。可用 `node -p process.versions.modules` 查看 ABI；更换 Node.js 大版本后需要重新执行 `npm rebuild`。
- 从源码编译需要工具链：macOS 执行 `xcode-select --install`，Debian/Ubuntu 安装 `build-essential` 与 `python3`。如需强制某个模块从源码编译，使用 `npm rebuild better-sqlite3 --build-from-source`；`nodejieba` 使用自带的 `node-pre-gyp` 脚本，当它的预编译产物与系统不匹配（例如 glibc 版本偏低）时，在 `node_modules/nodejieba` 目录下执行 `npx @mapbox/node-pre-gyp install --fallback-to-build`。
- 验证（会真正加载原生绑定 —— 只 `require()` 可能在 ABI 不匹配时仍然通过，因为 `better-sqlite3` 是延迟加载绑定的）：`node -e "new (require('better-sqlite3'))(':memory:').close();require('bcrypt');require('node-pty');require('nodejieba');require('sharp');require('onnxruntime-node');require('node-datachannel');console.log('native modules ok')"`
- `npm run rebuild` 与 `npm run rebuild-sqlite` 是给 Electron 用的，无头模式不要执行。桌面模式与无头模式的编译产物会互相覆盖，切换运行模式后需要重新编译。
- 无头模式下 `NODE_ENV` 默认取 `production`，可用环境变量显式覆盖。
- **数据目录**（数据库、缓存等）：使用环境变量 `NASCAB_DATA_DIR`（仍兼容旧变量 `userDataFolder`）。未设置时使用平台默认目录 —— Linux 为 `$XDG_DATA_HOME/nascab` 或 `~/.local/share/nascab`，macOS 为 `~/Library/Application Support/NasCabOS`，Windows 为 `%APPDATA%/NasCabOS`。如果存在旧版默认目录 `<cwd>/data/database`，会继续沿用并打印告警，避免升级后看起来像「数据丢失」。建议始终把 `NASCAB_DATA_DIR` 指向代码目录之外的独立目录。
- **日志目录**：使用环境变量 `NASCAB_LOG_DIR`，未设置时为 `<数据目录>/logs`。
- **管理员凭据**：启动时会把当前超级管理员的用户名和密码以明文写入 `<数据目录>/nascabos_admin_account`（权限 `0600`，每次启动都会覆盖）。首次登录后请立即修改密码。
- 网页端静态资源由 `electron_server/web/main` 提供，参见下方「网页端」。

**客户端**

```bash
flutter pub get
flutter run -d win/ios/android/mac
```

**网页端**

将 flutter 打包 web 端后放入 `electron_server/web/main` 目录下，即可实现静态网页端的访问。

## 常见问题

**问：NasCab 和 NasCabOS 有什么区别，客户端和 App 是否通用？**

答：NasCab 和 NasCabOS 是两个完全不同的产品，客户端、App 和服务端都不通用，旧版 NasCab 已经停止维护，NasCabOS 更智能更好用，设备覆盖更全，请尽快转为使用 NasCabOS。

**问：NasCabOS 是不是操作系统？**

答：不是操作系统，是基于操作系统的跨平台软件。

**问：NasCabOS 和传统 NAS 硬件设备有哪些区别？**

答：NasCabOS 不需要专用硬件，可以直接安装在您现有的操作系统上，无需复杂的设置，安装即用，不使用时可随时卸载，不改变您现有的系统磁盘和文件夹结构，只做整理和读取。

**问：NasCabOS 是否支持磁盘 RAID？**

答：RAID 属于操作系统的底层功能，需要您在您的操作系统上实现，NasCabOS 作为应用软件不支持直接操作磁盘结构。

**问：安装后局域网无法访问怎么办？**

答：检查防火墙是否放行了 NasCabOS。

**问：安装后忘记管理员账号密码怎么办？**

答：在服务端 UI 界面的「管理员」模块可以直接重置。

**问：旧版 NasCab 会员是否支持转到 NasCabOS？**

答：完全支持，请在[个人中心](https://nas.cab/user/transfer)完成会员迁移。

更多问题请查看[帮助中心](https://nas.cab/others/help.html)。

## 捐助支持

如果 NasCab OS 对您有帮助，欢迎捐助支持我们：

<div align="center">

| 微信扫码捐助 | PayPal |
| --- | --- |
| <img src="qrcode-wx.webp" width="200" alt="微信捐助二维码" /> | [PayPal.Me/nascabos](https://paypal.me/nascabos) |

</div>

商务合作 / 联系我们：ypptec@126.com / ypptec@gmail.com

## 许可证

本项目基于 [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) 开源。
