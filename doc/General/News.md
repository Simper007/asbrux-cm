# What's new about AsbruX Connection Manager ?

News of this fork is published in
[CHANGELOG.md](https://github.com/Simper007/asbrux-cm/blob/master/CHANGELOG.md)
and on the [GitHub releases page](https://github.com/Simper007/asbrux-cm/releases).

## 1.0.0 — first release of the fork

**AsbruX Connection Manager 1.0.0** is the first release of this independent
fork of [Ásbrú Connection Manager](https://github.com/asbru-cm/asbru-cm).
The target platform is **Alt Linux 11.4 with KDE Plasma**; the application is
GTK 3 based (VTE 2.91) and runs through XWayland on Wayland sessions.

Highlights, documented against the pre-fork upstream baseline 6.4.1:

- Russian and Italian interface translations with a language selector
- Full-window `asbru-dark` theme; the default theme follows the system palette,
  going dark only when the active GTK theme provides a dark variant
- Fixed RDP embedding under X11 and Wayland/XWayland, FreeRDP 2/3 option
  mapping, TigerVNC option mapping
- Terminal encoding fixes (UTF-8 double-encoding, CP866/CP1251 support)
- DEB, RPM and AppImage packages

The full list of changes is in the
[changelog](https://github.com/Simper007/asbrux-cm/blob/master/CHANGELOG.md).

## Upstream history

The project history before 6.4.1 belongs to the original Ásbrú Connection
Manager project; see the
[upstream changelog](https://docs.asbru-cm.net/General/Changelog/) and the
[upstream news archive](https://github.com/asbru-cm/asbru-cm).
