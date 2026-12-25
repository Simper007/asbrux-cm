# Changelog

## 1.0.2 - 2026-12-26

A polish, RDP and compatibility update on top of 1.0.1: a new
high-contrast logo set and a cleaner dark theme, faster saving,
convenient tools for embedded RDP sessions, and AsbruX can now run in
parallel with upstream asbru-cm.

### 🖼️ High-contrast logo and icon set

- The res/asbru-logo-* base set (24/64/256/400 px, tray icon and the
  scalable SVG) is replaced with the new transparent-background
  artwork: start-menu, taskbar, tray and window icons keep their
  contrast on dark themes; the old white-background vector trace is
  gone.
- The splash screen and the about dialog pick their logo by the active
  palette: the bright with-text mark on dark themes, the light variant
  with dark lettering on light ones.  The logo carries the program name
  (`program_name` stays empty in the about dialog), so the loading
  window clearly states what starts on any theme.  Both fall back to
  the plain mark when the chosen file is absent from an incomplete
  build.
- The asbru-color theme now writes the light palette hint to GTK at
  startup as well (the runtime theme switch already did), so the window
  background and the palette-aware logo pick agree with the chosen theme
  on dark desktops.

### 🎨 asbru-dark theme polish

- The asbru-dark theme no longer paints a differently coloured patch
  behind button captions and notebook tab names: a hovered, checked or
  disabled button (for example "Auto saving ACTIVE" or Wake-on-LAN) now
  fills its whole surface uniformly, and the gray rectangle behind tab
  names that showed up as light strips around them is gone.
- Notebook tabs also reset the gradient, frame, shadow and outline
  decoration the desktop GTK theme may add to tab states: light and blue
  strips around tab names were reported on ALT Linux 10.4, with the
  system theme as the suspected source of the blue ones (final visual
  confirmation pending on that machine).
- The desktop theme's focus ring on notebook tabs is suppressed; the
  active tab stays marked by its fill.

### 🌍 Migration prompt

- The first-start profile-migration prompt is now translated (Russian,
  Italian) and additionally warns that copying a large profile with many
  connections may take some time.

### 🔀 Parallel operation with upstream asbru-cm

- AsbruX now owns its own D-Bus application id (`org.asbrux-cm.main`)
  instead of sharing `org.asbru-cm.main` with upstream asbru-cm, so both
  can run at the same time; previously AsbruX exited with "AsbruX is
  already running." whenever upstream was up. The AsbruX single-instance
  rule and the "allow more instances" option behave as before. Note:
  AsbruX 1.0.1 and earlier and a newer AsbruX use different ids and
  therefore do not detect each other while both run; quit a running
  AsbruX 1.0.1 or earlier before starting the new version, otherwise
  both instances would write the same profile.

### 💾 Faster saves and bulk edits

- The save progress window states explicitly that the configuration is
  being saved and reports real progress while secrets are encrypted.
- Saving no longer re-encrypts secrets that were already encrypted:
  after a successful save the freshly encrypted values are mirrored back
  into the in-memory configuration, so the next save skips the
  key-derivation work (~0.15 s per field) for untouched secrets. A
  secret edited while a save runs keeps its new value and rides the
  next save.
- Bulk edits decrypt only the secret fields they actually change: a
  literal overwrite clears the encryption marker without decrypting the
  old value, and a regexp overwrite decrypts just the touched field, so
  editing one password across a large selection no longer pays the
  decryption cost for every stored secret of the selected nodes.
- Changing an icon theme or another quick preference in Preferences now
  saves the configuration exactly once: the preference handlers used to
  trigger the auto-save and an explicit save back to back, which on
  large profiles (more than 20 secrets still unencrypted) could show the
  "Saving configuration" window twice in a row. A READ ONLY instance no
  longer writes on such changes, and in manual mode a successful save of
  a quick preference clears the unsaved-changes flag right away.

### 🖥️ Embedded RDP and sessions

- New "Send key combinations" button in embedded RDP sessions (FreeRDP
  and rdesktop), next to "Set keyboard focus": its menu offers **Send
  CTRL+ALT+DEL** for the remote security screen when the local window
  manager swallows the combo, and **Send text from clipboard**, which
  types the clipboard content as keystrokes (xdotool XTEST) because
  clipboard redirection is often blocked by policy on the remote. Only
  the embedded RDP client's own window is ever targeted: focus is
  re-verified before every chunk, so a session that loses focus
  mid-typing stops instead of leaking the rest of the clipboard into
  another window.
- New experimental item **Send text from clipboard with auto-layout**:
  mixed Cyrillic+Latin clipboard text is typed correctly by switching
  the remote keyboard layout (Alt+Shift) at script boundaries — xdotool
  alone types both scripts, but the remote renders them with its own
  active layout and garbles one of them. The current remote layout is
  asked on every run and never persisted; Cancel types nothing.
- Right-clicking a connection tab offers **Close terminals to the
  right**: it closes only the terminal tabs to the right of the clicked
  one in the same notebook (split panes count as one; detached windows
  and the info tab are untouched), asks for confirmation like the
  existing close items, and greys out when nothing is to the right.

### 🐛 Fixes

- Stray `^[[O` caret text no longer appears at the start of SSH sessions
  to Windows hosts: conhost's focus-reporting (DECSET 1004) markers are
  stripped before VTE sees them, so no focus reports are echoed back by
  the PTY while the connection is still authenticating.
- The **UI emojis** preference now takes effect in the running app: the
  production guard never matched the blessed main-controller object, so
  the preference was silently ignored and the environment override
  always won.
- The start-menu tooltip is translated into Russian: the desktop entry
  now carries `Comment[ru]`.
- The GUI keeps the selected interface language for the whole session:
  Gtk3 re-applies the environment locale on every `use Gtk3 '-init'`,
  and the lazily built connection-method widgets (see Packaging)
  triggered that after the entry script had switched `LANG` for child
  processes, which made gettext fall back to English mid-startup.
  Gtk3's locale re-application is now disabled once the first window
  has been initialized, so the message locale chosen at startup sticks.

### 📦 Packaging

- The ALT package recommends `fonts-ttf-dejavu`, so the localized
  (Russian) interface renders on minimal installs without a Cyrillic
  font, and `xdotool` for the embedded RDP key injection.
- Connection-method widgets are built lazily, so `PACMethod` compiles
  without a display.
- The GitVerse mirror release workflow publishes from tags and manual
  dispatch, uploads real ZIPs for the DEB/RPM mirror, fails fast on a
  rejected token and verifies the asset downloads in parallel.

## 1.0.1 - 2026-12-22

A performance, reliability and security update on top of 1.0.0: secrets are
decrypted on demand so large profiles load and save fast, configuration saves
are atomic and cancellable, and the default profile directory is split away
from upstream asbru-cm.

### 📁 Configuration directory split

- Default configuration directory is now `~/.config/asbrux-cm`, so the fork no
  longer shares `~/.config/asbru` with upstream asbru-cm. On first start with a
  pre-split profile the app offers to copy it into the new directory (the old
  directory is never moved, modified or deleted); `--fresh-profile` (or
  `ASBRU_MIGRATE=0`) skips the prompt. `ASBRU_CFG`, `--config-dir`, the `PAC*`
  names and the gettext domain `asbru-cm` are unchanged. The TLS certificate
  store, the security configuration, the encryption migration and the
  `asbru2pac`/`pac2asbru` tools all honour `ASBRU_CFG` again.
- The interactive migration copy is hardened against partial and misplaced
  copies, only names a leftover tree that actually exists, and the Compact
  migration auto-save keeps the session clean.

### ⚡ Performance

- Startup and saving are much faster on large profiles: configuration
  secrets are now decrypted on demand - only the connection or preference
  page a screen actually shows - instead of running one PBKDF2-100k call
  per field at load time (a 200-connection profile went from tens of
  seconds of crypto to well under a second). Saving re-encrypts only the
  fields that changed, and when more than 20 secrets still need
  encrypting (for example right after a bulk edit) a progress dialog shows
  the work instead of a hung window. The on-disk format is unchanged -
  existing configuration files load as-is - and `ASBRU_LAZY_DECRYPT=0`
  restores the old eager behaviour. A secret that cannot be decrypted is
  now kept as ciphertext with an `ERROR:` log line instead of being
  silently wiped to an empty value.
- Config load, save and export stages report millisecond-precision `DIAG`
  timings, and a headless crypto benchmark is available behind
  `ASBRU_BENCH` for tuning.

### 🛡️ Security hardening

- New `PACSafe` primitives back the hardening below; the launcher no longer
  shell-interpolates its arguments and configuration directories are created
  mode 0700.
- The KeePass master password stays out of `%ENV`, and `keepassxc-cli` is
  spawned with argv lists.
- The legacy dumper configuration is loaded inside a `Safe` compartment with
  a size cap, operator denies and an eval timeout.
- The session command file is created atomically and owner-only (BUG-01);
  keyring passwords are never written to predictable `/tmp` temp files, and
  scripts receive plaintext secrets through `$COMMON{cfg}`/`$COMMON{subst}`
  instead of the environment.
- Session log file names are validated against path traversal: the
  substituted `session log pattern` goes through
  `PACUtils::_sessionLogPath()` (PACSafe name check), so a crafted pattern
  or connection name can no longer write outside the configured logs
  folder, and the "New script" name is validated with
  `PACSafe::valid_script_name()` before the `.pl` file is created (BUG-06,
  BUG-07). The "invalid script name" error dialog escapes the rejected name
  before rendering it as markup, so a crafted name can no longer distort the
  dialog.

### 🧱 Reliability

- Command substitution no longer hangs the GUI or the connection:
  substitution loops are bounded, token matching is fixed, and the
  `_wEnterValue` option lists work again (a crafted pattern could spin
  forever before).
- Configuration saves are atomic and run on a copy, so a failed save can
  never corrupt or truncate the live config. A save is cancelled when
  secret encryption fails, re-entrant saves are skipped, mid-save changes
  are persisted with a bounded re-run, and a failed pass is not re-run as
  if it succeeded. Whole-config and single-node export run entirely on a
  private decrypted copy and never touch the live config.
- The connection editor's "Get Command line" works on a decrypted private
  snapshot, cleans up its temp file and reports failures instead of showing
  wrong output.
- The Save button state is synced at startup (READ ONLY / auto save /
  manual) and the auto-save startup guards are hardened.
- The Power Cluster Controller text (`asbru.pcc`) is now saved through a
  checked, atomic write (temp file + rename, mode 0600): a failing save no
  longer silently loses the text — the reason goes to the log and a dialog
  informs the user. Loading an unreadable PCC file reports the problem
  instead of starting from an empty buffer, and the language combo is
  checked before its value is read (BUG-08, BUG-10).
- A cancelled Wake-on-LAN dialog no longer clears the unsaved-changes flag.

### 🖥️ Connections and terminal

- RDP method tabs (xfreerdp and rdesktop) now pre-fill a default disk
  redirect in the editor: the `~/RDP` folder, shared under the current user
  name (truncated to 8 characters, the RDP share-name limit). The folder is
  created on first open (mode 0700); an explicit redirect saved in the
  connection always takes precedence, and the default record can be deleted
  per connection (it reappears the next time the editor opens).
- Fixed the rdesktop option parser dropping `-r disk:` records whose quoted
  path contains a dash (e.g. `/home/john-doe/RDP`): such tokens are now
  extracted before the generic tokenizer splits them.
- When the `xfreerdp` client is missing, the editor suggests FreeRDP 3.x;
  the README recommends it for RDP connections too.
- `PACUtils::run_cmd()` no longer deadlocks on children that fill the stderr
  pipe: stdout and stderr are drained concurrently (`IO::Select`), stdin is
  written in non-blocking chunks and `SIGPIPE` from an early-exiting child is
  ignored. An optional `timeout` (SIGTERM → grace → SIGKILL, exit code 124)
  and a 10 MiB per-stream output cap were added; the default stays unlimited
  so long-lived callers (`ssh -f` tunnels, interactive sessions) are not cut.
  Children killed by a signal now report 128+signo instead of 0.
- `asbru_conn` now sets `NO_AT_BRIDGE=1` before GTK initialises, so a broken
  session accessibility bus no longer prints `dbind-WARNING ... Couldn't
  connect to accessibility bus` into the terminal on every connection. An
  explicit `NO_AT_BRIDGE` in the environment still wins, and the spawned
  connection command receives the original value.

### 🎨 Themes

- The follow-system theme now applies dark only when the GTK theme actually
  provides a dark variant - at startup and when switching back to `default`
  at runtime; theme detection exposes and caches `dark_capable`.
- The tree theme CSS provider is replaced instead of stacked, so repeated
  theme switches no longer accumulate providers on the style context.
- `asbru-dark` polish: disabled+checked toggles stay recessed, and the
  focus, disabled and trough states were fixed.

### 📦 Packaging

- RPM builds pin the gzip payload and the legacy fmt4 header so one package
  installs on ALT 10/11 and el7-era rpm readers; scriptlets are POSIX-sh
  safe, and the CI fails the build when the payload/header contract is
  violated.
- The AppImage bundles `Locale::gettext` so translations load, passes
  `XAUTHORITY` to child processes, and follows the configured theme.

### 🌍 Localization

- Refreshed the translation template and the Russian catalog for this
  release's user-visible strings; the KeePass settings tab is fully
  translated and its dynamic capability values are markup-escaped.

## 1.0.0 - 2026-12-19

First release of **AsbruX Connection Manager**, an independent fork of
[Ásbrú Connection Manager](https://github.com/asbru-cm/asbru-cm). The baseline
is the upstream 6.4.1 codebase; the entries below describe everything the fork
changes or adds on top of it. Pre-fork history (versions up to 6.4.1) lives in
the [upstream changelog](https://docs.asbru-cm.net/General/Changelog/); the
internal development milestones used during fork work were never released as
versions and are not listed here.

The first 1.0.0 build (2026-12-18) was replaced on 2026-12-19: it shipped
packages that did not start on a clean system and a batch of interface
defects. See "Replacement-release fixes" below.

### 🏷️ Rebranding and licensing

- The project is renamed to **AsbruX Connection Manager (AsbruX-CM)**:
  executable `asbrux-cm`, DEB/RPM/AppImage package names, desktop entry, icon
  name, man page and AppStream metadata updated accordingly.
- New application artwork; the original Ásbrú artwork and logo remain under the
  project's GPLv3 license with attribution to the original authors.
- `LICENSE` is the verbatim GNU GPL version 3; a new `COPYRIGHT` file lists the
  copyright holders:
  - Copyright © 2026 Artem Naumov (current fork maintainer)
  - Copyright © 2025 Anton Isaiev
  - Copyright © 2017-2022 Ásbrú Connection Manager team
  - Copyright © 2010-2016 David Torrejón Vaquerizas

### 🔧 Compatibility kept from upstream

- `~/.config/asbru`, the `ASBRU_*` environment variables, the `PAC*` module
  names, `/usr/share/asbru` and the gettext domain `asbru-cm` are unchanged, so
  existing 6.4.1 configurations and profiles keep working.
- The application remains GTK 3 based with the VTE 2.91 terminal widget; GTK 4
  and libadwaita are not used anywhere.

### 🪟 Platform and display server

- Target platform for this release: **Alt Linux 11.4 with KDE Plasma**; the
  application also runs on any distribution providing GTK 3, VTE 2.91 and
  XWayland.
- On Wayland sessions the application runs through XWayland (`GDK_BACKEND=x11`),
  which keeps `GtkSocket`-based window embedding working. Embedding was verified
  end-to-end in a WSLg/Wayland session (application under XWayland, remote
  desktop reparented into the tab).
- Fixed RDP embedding on X11 and under Wayland/XWayland: the real XID of the
  `GtkSocket` is passed to `xfreerdp /parent-window:` unchanged. The previous
  code added a synthetic offset to the XID, so the client opened a detached
  window instead of plugging into the tab.
- FreeRDP 3.x support: legacy switches saved in connections are translated
  automatically (`/cert-ignore` → `/cert:ignore`, `-sec-rdp|-sec-tls|-sec-nla` →
  `/sec:rdp:off`, `/tls-seclevel:` → `/tls:seclevel:`, …); the removed
  `-fast-path` toggle is dropped. FreeRDP 2.x receives the original syntax.

### 🔌 Connection methods and terminal

- Fixed `PACUtils::run_cmd()` leaking its sanitized child environment into the
  GUI process: after the first helper command, `PATH` stayed `/usr/bin:/bin` and
  `LD_LIBRARY_PATH`/GTK variables stayed removed for the rest of the session, so
  clients installed in `~/.local/bin`, `/usr/local/bin` or `/snap/bin` could not
  be launched by any method.
- VNC connections work with TigerVNC: options saved in the legacy TightVNC
  syntax (`-quality`, `-compresslevel`, `-depth`, `-encodings`, `-autopass`) are
  translated to the TigerVNC equivalents at launch, and the TigerVNC detection
  in the connection editor now inspects stdout and stderr (the `--help` output
  goes to stderr). Stored connection data is not rewritten.
- Fixed double-encoded terminal output from UTF-8 hosts: `asbru_conn` put a
  `:utf8` layer on its standard output, so raw remote UTF-8 bytes were treated
  as Latin-1 and re-encoded into mojibake. The PTY stream is now kept raw and
  only AsbruX's own messages are encoded.
- Added `CP866` and `CP1251` to the terminal character encoding list; AsbruX
  status messages are converted to the selected charset so they remain readable
  on legacy Windows consoles.
- Removed the stray conhost control fragments (such as `^[[O`) that could appear
  before the Windows OpenSSH banner: Win32-input-mode sequences are stripped
  from the displayed stream, and an early caret-notation focus echo copied back
  by conhost is stripped during the session prelude only.
- Fixed `Use of uninitialized value in concatenation` when opening the terminal
  context menu: favourite connections at the tree root were prefixed with the
  nameless `__PAC__ROOT__` entry.

### 🌍 Localization and interface language

- Added gettext-based interface translation with an interface language selector
  in Preferences; Russian and Italian catalogs ship with the application.
- Completed the Russian and Italian catalogs; technical defaults that must not
  change (variable names, ports, paths and similar placeholders) stay
  untranslated.
- The Italian interface now loads even when the `it_IT` system locale is not
  generated: `LANGUAGE` selects the catalog independently of the base locale,
  and child processes get a forced `LANG` so terminal sessions stay in the
  user's locale.
- Translated the Keybindings window names, action descriptions and column
  headers, the terminal tab cluster menu entries, the connection editor window
  titles and the status messages; existing configurations refresh stored
  keybinding labels.
- Fixed the SSH connection start line so the whole `Establishing ...
  connection...` message is translated.

### 🎨 Themes and widgets

- `asbru-dark` now styles the whole window (header bar, notebook, menus,
  entries, dialogs, settings pages and cluster manager panels) instead of only
  the connection tree.
- Switching back to `default` follows the system palette again instead of
  forcing the light stylesheet; `default` honors a dark system palette at
  startup and at runtime.
- The blue gradient banner is shown in Preferences and Edit Connection for every
  theme.
- Icon themes: the built-in theme set is complemented by a system GTK icon
  theme selection (also overridable with `ASBRU_ICON_THEME`), with a single
  guarded scan per theme directory.
- Closing the main window with the title-bar close button now follows the
  **Close to tray** setting: with it disabled the normal exit flow runs
  (confirmation when **Confirm exit** is enabled, saving and stopping terminals);
  with it enabled the window hides to the tray as before.
- Fixed the main window pane width persistence, the connection tree sort
  warning and several About dialog texts and credits.

### 🧪 Tests

- Added a regression suite for the connection method modules (telnet, mosh,
  WebDAV, serial, remote-tty, IBM 3270, SFTP, FTP, VNC, generic commands, local
  shell, rdesktop) plus option round-trip tests for every method; the library
  suite runs with `prove -Ilib t/lib/*.pl`.

### 📦 Packaging

- DEB, RPM and AppImage builds are produced by `make_debian.sh`,
  `dist/rpm/build_rpm.sh` and `dist/appimage/make_appimage.sh`, and attached to
  GitHub releases by the `v*` tag workflow.
- The RPM ships the full `res/` tree; package dependencies describe the real
  GTK 3 / VTE 2.91 requirement set.
- AppStream metadata (`res/org.asbru.cm.appdata.xml`) passes `appstreamcli`
  validation and uses the fork's repository as homepage.

### 📚 Documentation

- README, the documentation site, the man page and the desktop/AppStream
  metadata were rewritten to describe the application as it is: GTK 3 + VTE 2.91,
  Wayland via XWayland, Alt Linux 11.4 KDE Plasma as the target platform.
- Removed stale claims about GTK 4, libadwaita, AES-256-GCM password storage and
  distribution-specific integrations that never landed in this fork.

### 🛠️ Replacement-release fixes (2026-12-19)

- The RPM now declares `JSON::PP` and `Net::DBus` explicitly: the first 1.0.0
  build shipped without them and failed to start on a clean ALT Linux system.
- The xfreerdp launcher filters connection options by the syntax documented in
  `xfreerdp --help` instead of an rdesktop-style whitelist: single-dash-letter
  flags and `--...` tokens are rdesktop syntax that FreeRDP 3 rejects (and that
  broke the whole command line together with `/parent-window:` and `/size:`),
  and bare leftover tokens are dropped from the filter.
- The "Allow more than one instance" setting is honoured: with it disabled a
  second launch forwards the requested connection to the running instance and
  exits without reloading the configuration or prompting for the GUI password;
  the headless diagnostics (`--list-uuids`, `--dump-uuid`) keep working while
  an instance is running.
- The `asbru-dark` theme chrome is unified into a single gray with outlined
  buttons, mirroring the system dark theme; the quit/About buttons got dark
  icon variants, the action rows and the connection tree use the dark palette
  and the pressed/focus outline of tree buttons is neutral instead of blue.
- Connection tooltips are translated, the About-dialog platform line gained a
  Russian translation and `po/asbru-cm.pot` was regenerated so these msgids
  survive the next `msgmerge`.
- The library test suite no longer launches real user programs (the URL opener
  is stubbed on `PATH`), and instance-mode/remote-command mapping gained unit
  tests.
