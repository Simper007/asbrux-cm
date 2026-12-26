# AsbruX Connection Manager

[![Build Packages](https://github.com/Simper007/asbrux-cm/actions/workflows/build-packages.yml/badge.svg)](https://github.com/Simper007/asbrux-cm/actions/workflows/build-packages.yml)
[![License: GPL v3](https://img.shields.io/badge/License-GPL--3-blue.svg?style=flat)](LICENSE)
[![Release](https://img.shields.io/github/v/release/Simper007/asbrux-cm)](https://github.com/Simper007/asbrux-cm/releases)
[![Downloads](https://img.shields.io/github/downloads/Simper007/asbrux-cm/total)](https://github.com/Simper007/asbrux-cm/releases)
[![Donate on DonationAlerts](https://img.shields.io/static/v1?label=Donate&message=DonationAlerts&color=ff3e80&style=flat)](https://www.donationalerts.com/r/simper007)

[<img src="https://github.com/Simper007/asbrux-cm/blob/master/res/asbru-logo-text-400.png?raw=true" align="right" width="200" height="200" />](https://github.com/Simper007/asbrux-cm)

**О программе на русском.** AsbruX Connection Manager — свободный менеджер
удалённых подключений и терминальных сессий:

- подключайтесь по SSH, Telnet, RDP, VNC и другим протоколам, храните списки
  хостов и группируйте соединения в дерево;
- автоматизируйте повторяющиеся задачи и открывайте несколько сессий в
  вкладках;
- построен на GTK 3 и VTE 2.91, в сессиях Wayland работает через XWayland;
- целевая платформа первого релиза — ALT Linux 11.4 с KDE Plasma;
- интерфейс доступен на английском, русском и итальянском языках — выбор
  языка в настройках или через переменную `ASBRU_UI_LANG`;
- независимое ответвление проекта [Ásbrú Connection Manager](https://github.com/asbru-cm/asbru-cm),
  лицензия — GNU GPL версии 3 или позднее.

*Далее — полная документация на английском языке.*

**Зеркало.** Репозиторий также зеркалируется на
[GitVerse](https://gitverse.ru/simper/asbrux-cm): клонируйте и скачивайте
пакеты оттуда, если GitHub недоступен.

**AsbruX Connection Manager (AsbruX-CM)** is an independent fork of
[Ásbrú Connection Manager](https://github.com/asbru-cm/asbru-cm): a user interface
that helps organize remote terminal sessions and automate repetitive tasks.

- **Target platform:** Alt Linux 11.4 with KDE Plasma. It also runs on any other
  distribution that provides GTK 3, VTE 2.91 and XWayland.
- **GUI toolkit:** GTK 3 with the VTE 2.91 terminal widget. GTK 4 is not used and
  not supported.
- **Wayland:** sessions run through XWayland (`GDK_BACKEND=x11`), so terminal and
  RDP window embedding works on Wayland compositors as well.
- **License:** GNU GPL version 3 or later. See [LICENSE](LICENSE) and
  [COPYRIGHT](COPYRIGHT).
- **Mirror:** the repository is also mirrored on
  [GitVerse](https://gitverse.ru/simper/asbrux-cm) — clone and download
  packages from there if GitHub is unreachable.

> Note: 1.0.0 is the first release of this fork. The application is based on the
> upstream Ásbrú Connection Manager 6.4.1 codebase; everything the fork adds on
> top of it is listed in [CHANGELOG.md](CHANGELOG.md). Internal identifiers
> (`ASBRU_*` variables, `PAC*` modules, `/usr/share/asbru`) are unchanged from
> upstream. Since 1.0.1 the default configuration directory is
> `~/.config/asbrux-cm`, so the fork no longer shares `~/.config/asbru` with
> upstream asbru-cm; on first start with a pre-split profile the app offers to
> copy it into the new directory (`--fresh-profile` skips that prompt).

## Screenshots

Captured with a demo profile (connections on `.example.invalid` hosts). The
light and dark shots run in a Wayland session through XWayland; the target
platform Alt Linux 11.4 with KDE Plasma runs the same GTK 3 application
through XWayland.

![Main window: connection tree and welcome panel (light theme)](screenshots/main-light.png)

![Main window with the asbru-dark theme](screenshots/main-dark.png)

![Main window in Russian, light theme](screenshots/main-ru-light.png)

![Main window in Russian, dark theme](screenshots/main-ru-dark.png)

![Preferences dialog](screenshots/preferences.png)

![Connection editor](screenshots/edit-connection.png)

## Installation

### AppImage (portable, any distribution)

```bash
wget https://github.com/Simper007/asbrux-cm/releases/latest/download/AsbruX-CM.AppImage
chmod +x AsbruX-CM.AppImage
./AsbruX-CM.AppImage
```

### Debian / Ubuntu (DEB)

```bash
sudo apt install ./asbrux-cm_1.0.1-1_all.deb
# or, to resolve dependencies afterwards:
sudo dpkg -i asbrux-cm_1.0.1-1_all.deb || sudo apt -f install
```

### RPM-based distributions

```bash
sudo dnf install ./asbrux-cm-1.0.1-2.noarch.rpm
```

On Alt Linux 11.4 install the `asbrux-cm-1.0.1-alt3.noarch.rpm` asset from the
same release with `apt-get`/`rpm` — ALT's package manager does not resolve the
generic RPM's `perl(...)` virtual dependencies, so the `-alt1` build is the one
to install. Or run the application from source as described below.

All packages are published on the
[releases page](https://github.com/Simper007/asbrux-cm/releases).

### From source

```bash
git clone https://github.com/Simper007/asbrux-cm.git
cd asbrux-cm
./asbrux-cm
```

The application needs Perl with the GTK 3 and VTE 2.91 bindings, plus the usual
clients for the connection methods you use (OpenSSH, telnet, ftp, `xfreerdp` or
`rdesktop`, `vncviewer`, …). On Debian/Ubuntu the Perl runtime packages are:

```bash
sudo apt update
sudo apt install -y perl libgtk3-perl libvte-2.91-0 gir1.2-vte-2.91 \
    libyaml-perl libyaml-libyaml-perl libexpect-perl libnet-arp-perl \
    libnet-ping-perl libdata-uuid-perl libxml-parser-perl \
    libcrypt-cbc-perl libcrypt-cipher-aes-perl libcrypt-blowfish-perl \
    libcrypt-pbkdf2-perl libnet-dbus-perl libnet-ssleay-perl openssh-client
```

## Features

- Connection tree with groups, favourites and clusters; tabbed and windowed
  terminals; Wake On LAN; proxy support (including SOCKS).
- Connection methods: SSH, Telnet, RDP (`xfreerdp`/`rdesktop`), VNC
  (`vncviewer`/TigerVNC), SFTP, FTP, serial (`cu`), mosh, remote-tty, IBM 3270,
  WebDAV and generic commands; local shell.
- Scripting and automation: pre/post connection local commands, macros,
  conditional execution via Expect (tunnels, chains, certificates).
- KeePassXC database (.kdbx) integration for credentials.
- Local and global variables with substitution in connection data and macros.
- Themes, including a full-window `asbru-dark` theme; the `default` theme
  follows the system palette and goes dark only when the active GTK theme
  provides a dark variant (gtk-dark.css), staying consistently light
  otherwise.
- Interface language selection with Russian and Italian translations.
- Tray icon with quick launch, statistics and screenshots panes.
- Keybinding editor for GUI and terminal actions.
- DEB, RPM and AppImage packages built by the release workflow.

## Wayland and RDP embedding

The application is GTK 3. On a Wayland session it runs through XWayland, which
keeps the `GtkSocket`-based window embedding working:

- The real X11 window ID of the socket is passed to `xfreerdp /parent-window:`,
  so the remote desktop is embedded into the AsbruX tab instead of opening a
  detached window.
- FreeRDP 2.x and 3.x are both supported; legacy command-line switches saved in
  connections are translated to the FreeRDP 3 syntax automatically. FreeRDP
  3.x is the recommended version, see [RDP: prefer FreeRDP 3.x](#rdp-prefer-freerdp-3x) below.
- `rdesktop` works for connectivity; use `xfreerdp` for embedding.

Embedding was verified end-to-end in a WSLg/Wayland session (application under
XWayland, `xfreerdp` reparented into the tab). No Alt Linux 11.4 test runs are
claimed for this release; the target platform is chosen for its KDE Plasma
Wayland session, which uses the same XWayland path.

## RDP: prefer FreeRDP 3.x

FreeRDP 2.x cannot copy files from the remote desktop to the local one through
the RDP clipboard (the local→remote direction works). When a file is copied on
the remote side, the client receives it in `FileGroupDescriptorW` format and
fails to convert it to `text/uri-list` for the local desktop (log line
`failed to get clipboard data in format text/uri-list [source format
FileGroupDescriptorW]`), so pasting the file fails — the text clipboard works
fine. This is a known FreeRDP limitation (upstream issue
[#7904](https://github.com/FreeRDP/FreeRDP/issues/7904)).

FreeRDP 3.x adds remote-to-local clipboard file copy together with the URI
conversion fixes (since 3.0.0, December 2023), so **FreeRDP 3.x is recommended
for RDP connections**. On ALT Linux 11.4 install it with:

```bash
sudo apt-get install xfreerdp3
```

On ALT Linux the `xfreerdp3` package installs its client as `/usr/bin/xfreerdp`
and conflicts with (replaces) the 2.x packages (`xfreerdp`, `libfreerdp`, …).
AsbruX detects the installed major version automatically and translates legacy
command-line switches to the FreeRDP 3 syntax, so existing connections keep
working. On distributions whose 3.x package installs the binary as
`xfreerdp3` instead (Debian/Ubuntu `freerdp3-x11`; current Debian/Ubuntu also
offer `freerdp-x11`, which uses the plain `xfreerdp` name), make sure a command
named `xfreerdp` is on `PATH` — AsbruX launches `xfreerdp`, so a symlink such
as `sudo ln -s /usr/bin/xfreerdp3 /usr/local/bin/xfreerdp` does the job.

For file transfers between the local host and the remote desktop, disk
redirection is the most reliable method on any FreeRDP version: add a share in
the connection editor (*RDP (xfreerdp)* method tab → *Disk redirects*) and use
`\\tsclient\<share>` on the remote side.

New RDP connections come with a default redirect out of the box: the editor
shows your `~/RDP` folder (created on demand, mode 0700) shared under your
user name (truncated to 8 characters, the RDP share-name limit). Point it at
another folder to keep the record as an explicit redirect, or remove it if
you don't need one — after removal the default reappears the next time the
connection editor is opened.

## Environment variables

```bash
ASBRU_CFG=/path/to/config     # configuration directory (default ~/.config/asbrux-cm)
ASBRU_TMP=/path/to/tmp        # directory for temporary socket files
ASBRU_DEBUG=1                 # debug output
ASBRU_FORCE_ICON_RESCAN=1     # force internal icon theme directory rescan
ASBRU_ICON_THEME=Adwaita      # override the system GTK icon theme
ASBRU_UI_LANG=ru              # interface language override
ASBRU_FORCE_DARK=1            # debug override for the connection-tree palette only
                              # (1 = dark, 0 = light); follow-system mode ignores it
GTK_THEME=Adwaita:dark        # GTK theme override; a ":dark"/":light" variant or
                              # dark/light in the name forces the palette, otherwise
                              # the theme's own files decide whether dark is possible
ASBRU_DISABLE_COSMIC=1        # disable the optional Cosmic desktop integration
NO_AT_BRIDGE=0                # asbru_conn sets NO_AT_BRIDGE=1 unless already set; spawned commands get the original value
```

## Building packages

```bash
./make_debian.sh              # DEB package in the repository root
bash dist/rpm/build_rpm.sh    # RPM package under dist/rpm/build/RPMS/
bash dist/appimage/make_appimage.sh   # containerized AppImage build
bash dist/alt/build_alt.sh    # ALT Linux RPM (smoke build)
```

The GitHub Actions workflow `.github/workflows/build-packages.yml` builds all
three formats on a `v*` tag, smoke-builds the ALT Linux spec with plain
rpmbuild, and attaches the packages to the release. The -alt1 RPM has been
tested on ALT Linux 11.4 (KDE Plasma) and works; the real ALT workflow uses
gear/hasher.

## Testing

```bash
prove -Ilib t/lib/*.pl
```

The suite covers the connection method modules, option round-trips, crypto and
configuration helpers; GUI shell scripts under `t/gui/` need a real X display.

## Original project and fork

This fork is based on the excellent work of the original
[Ásbrú Connection Manager](https://github.com/asbru-cm/asbru-cm) team. For the
project history before 6.4.1 and for upstream development, see the
[upstream documentation](https://docs.asbru-cm.net/).

The AsbruX name builds on Ásbrú, the rainbow bridge of Norse tradition; the "X"
marks this independent fork while keeping the original heritage. Logo assets are
used under the project's GPLv3 license with attribution to the original authors.

## Authors and copyright

AsbruX-CM is an independent fork. Artem Naumov is the current maintainer of the
fork, not a member of the original Ásbrú project team.

- Copyright © 2026 Artem Naumov
- Copyright © 2025 Anton Isaiev
- Copyright © 2017-2022 Ásbrú Connection Manager team
- Copyright © 2010-2016 David Torrejón Vaquerizas

## License

GPL-3.0-or-later License - see [LICENSE](LICENSE) and [COPYRIGHT](COPYRIGHT).

## Financial support

AsbruX Connection Manager is free, and the fork is maintained in spare time.
If it saves you time, you can support the project via
[DonationAlerts](https://www.donationalerts.com/r/simper007), a direct СБП
transfer, or USDT (TRC-20) — all channels and details are in the
[financial contribution guide](doc/Contributing/Financial_Contribution.md).

## Contributing

Issues and pull requests specific to this fork are welcome in the
[issue tracker](https://github.com/Simper007/asbrux-cm/issues). For general
feature requests, please consider contributing to the
[upstream project](https://github.com/asbru-cm/asbru-cm).

See [CONTRIBUTING.md](CONTRIBUTING.md) for the full guidelines (DCO,
development setup, pull request process). Found a security issue? Please do
not open a public issue — follow [SECURITY.md](SECURITY.md).

## 🎨 Logo

The logo is a rainbow river-road woven from connection cables. AsbruX carries
on the name Ásbrú — in Norse mythology Bifröst, the rainbow bridge linking
Asgard and Midgard. Here the bridge of the gods is rebuilt as a network: the
cables become the rainbow of Bifröst, carrying sessions between hosts the way
the bridge once carried travellers between worlds.

Logo assets are used under the project's GPLv3 license with attribution to the
original authors.
