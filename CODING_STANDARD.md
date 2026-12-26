# Coding Standard

Guidelines for contributing code to AsbruX Connection Manager. They exist to
keep a large legacy Perl/GTK 3 codebase consistent and safe to change. When in
doubt, match the style of the surrounding file rather than rewriting it.

## Perl style

- Every module starts with `use strict; use warnings; use utf8;`.
- One package per file; the file name matches the package name.
- Use spaces for indentation — 4 spaces per level, no tabs, no trailing
  whitespace.
- Declare local variables with `my` at the top of the block; avoid
  mid-block declarations unless the variable is a short-lived temporary.
- Prefer explicit conditionals (`if (...) { ... }`) over `unless` or
  reversed-control-flow one-liners when they hurt readability. Ternaries are
  allowed as long as the code does not obfuscate.
- Keep conditional blocks and loops on multiple lines even when they contain a
  single statement.
- Naming: camelCase for functions (`myLongNameFunction`); a leading underscore
  marks private helpers (`_myPrivateFunction`).
- Objects are blessed hashrefs. Both `$self->{...}` and the legacy `$$self{...}`
  styles occur — match the file you are editing.
- Export public helpers through `Exporter` (`@EXPORT` / `@EXPORT_OK`).

## GTK 3 and Glade

- Build the main UI with `Gtk3::Builder` from `res/asbru.glade`; look widgets
  up by Glade id instead of walking the widget tree.
- Wire signals centrally in `_setupCallbacks()`; return `1` from a handler
  when the event must not propagate.
- Defer work that must run after the current event with `Glib::Timeout->add`
  or idle callbacks; do not add new `while (Gtk3::events_pending)` busy loops.
- Use the shared dialogs in `PACUtils.pm` (`_wMessage`, `_wConfirm`,
  `_wYesNoCancel`, `_wProgress`) instead of ad-hoc message dialogs.
- `set_markup` parses `<`, `&` and tags: escape dynamic values (use `__()`) or
  use `set_text`.

## User-visible strings and localization

- Wrap user-visible strings in `_t()`; use `__()` when the string is passed to
  GTK markup. Do not add untranslated literals to the UI.
- Translation catalogs live in `po/` (gettext domain `asbru-cm`); keep
  placeholders, markup tags and escape sequences intact when editing them.

## Error handling and logging

- Use `eval { ... }` + `$@`, `or die`, and `print STDERR` as in the surrounding
  code.
- Prefix log messages with `WARN:`, `ERROR:` or `INFO:` and include the
  failing path or command.
- Never silently swallow an error that changes user data or leaves a terminal
  half-initialized; surface user-facing failures through `_wMessage`.
- Return conventions are mixed (`1`/`0`, `undef`, empty list) — match the
  function you are editing and document a new contract in a comment.

## Security-sensitive code

- Run external commands in list form (`PACUtils::run_cmd`, `IPC::Open3` with
  an argv list) or escape them explicitly. Never interpolate user-controlled
  values into a single-string `system`, backticks, `open3`, or `sh -c`.
- Never write plaintext passwords to disk, logs, debug dumps, or the
  environment. Configuration passwords are encrypted via `_cipherCFG` /
  `_decipherCFG` in `PACUtils.pm`.
- If your change touches credential handling, configuration persistence, or
  command execution, call it out explicitly in the pull request.

## Configuration

- The configuration directory is `$ENV{ASBRU_CFG}` (default
  `~/.config/asbrux-cm`). Keep the directory layout and file names stable
  (`asbru.yml`, `asbru.nfreeze`, `asbru.tree`, ...).
- Add new configuration keys to `_cfgSanityCheck` and the sample YAML rather
  than relying on ad-hoc defaults.

## In-code documentation

- Scripts and modules end with an `__END__` marker followed by POD.
- Minimum POD sections: **NAME**, **SYNOPSIS**, **DESCRIPTION**; add
  **BUGS/CAVEATS**, **COPYRIGHT/LICENSE** and **AUTHOR** as relevant.
- See [`perldoc perlpod`](https://perldoc.perl.org/perlpod) for the markup
  reference; run `perldoc asbrux-cm` for a worked example.

## Tests

- Library tests: `prove -Ilib t/lib/*.pl` (or a single file).
- Tests must never launch real user-facing programs (browsers via
  `xdg-open`/`kde-open`, editors, terminals, mail clients) or attach to the
  real session bus. Stub external handlers on `PATH` (see
  `t/lib/test_open_integration.pl`) and use a private
  `dbus-daemon --session --fork --print-address=1` for D-Bus tests.
- GUI tests are shell scripts under `t/gui/` and run against a real X display.
- Changes to option parsing must also pass `t/lib/option_roundtrip.pl`.
