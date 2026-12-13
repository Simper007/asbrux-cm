# AsbruX Connection Manager 1.0.0 — Rebranding Release

## Highlights

- Rebranded this independent fork as **AsbruX Connection Manager (AsbruX-CM)**.
- Version numbering starts at **1.0.0**.
- Current maintainer of the fork: **Artem Naumov** `<simper@outlook.com>`
  (not a member of the original Ásbrú project team).
- New package and command name: `asbrux-cm`.
- Updated desktop entry, icon name, man page and AppStream metadata.
- Preserved the historical copyright notices:
  - Copyright © 2026 Artem Naumov
  - Copyright © 2025 Anton Isaiev
  - Copyright © 2017-2022 Ásbrú Connection Manager team
  - Copyright © 2010-2016 David Torrejón Vaquerizas
- Includes the Russian localization and UI fixes from the 7.1 development line.
- Italian now works even when the `it_IT` locale is not installed.
- Keybindings and cluster context-menu entries are fully translated.
- The gradient banner is permanent, and `asbru-dark` covers the whole window.

## Compatibility

- Configuration directory remains `~/.config/asbru`.
- `ASBRU_*` environment variables remain unchanged.
- Internal `PAC*` Perl module names remain unchanged.
- Existing connection files and migration paths continue to work.

## Installation

- DEB: `asbrux-cm_1.0.0-1_all.deb`
- RPM: `dist/rpm/build/RPMS/noarch/asbrux-cm-1.0.0-1.noarch.rpm`
- AppImage: `dist/appimage/build/AsbruX-CM.AppImage`

Run the application with:

```bash
asbrux-cm
```

## Notes

- GTK3 is the supported toolkit. Wayland sessions use XWayland for terminal
  embedding compatibility; native GTK4 is not supported in this release.
- AppImage bundles AppStream metadata by default.
- Optional module `Test::MockObject` is not required; related tests are skipped.
- Use `ASBRU_DISABLE_COSMIC=1` to disable Cosmic-specific paths.
