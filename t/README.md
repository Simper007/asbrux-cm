# Test Suite

Run all: `perl t/run_all_tests.pl`
Core dependency: Test::More
Optional: Test::MockObject (skips mocked desktop tests if missing)
You can also run `prove -r t` for TAP-style runs.
# AsbruX Connection Manager Test Suite

This directory contains the comprehensive test suite for AsbruX Connection Manager 7.0.0, including automated GUI tests, connection protocol tests, and performance benchmarks.

## Test Structure

- `gui/` - GUI functionality and widget tests
- `protocols/` - Connection protocol validation tests  
- `performance/` - Performance benchmarking and integration tests
- `lib/` - Shared test utilities and frameworks
- `fixtures/` - Test data and configuration files

## Running Tests

### All Tests
```bash
perl t/run_all_tests.pl
```

### GUI Tests Only
```bash
perl t/gui/run_gui_tests.pl
```

### Protocol Tests Only
```bash
perl t/protocols/run_protocol_tests.pl
```

### Connection Method Regression Tests
```bash
# Option parser round-trips for every lib/method/PACMethod_*.pm
perl t/protocols/option_roundtrip.pl

# run_cmd() must not leak its child environment into the GUI process
prove -v t/lib/test_run_cmd_env.pl

# VNC option compatibility (TightVNC switches translated for TigerVNC)
prove -v t/lib/test_vnc_options.pl

# Favourites menu must not warn for connections at the tree root
prove -v t/lib/test_favourites_menu.pl

# Terminal encoding pipeline (raw PTY stream, CP866/CP1251 conversion)
prove -v t/lib/test_encoding.pl

# Windows conhost/Win32-input-mode escapes and their caret echoes are stripped
prove -v t/lib/test_console_filter.pl

# Return-to-tab: windowed terminals carry the button; tab<->window moves
# reparent the content, so the running session is never interrupted
prove -v t/lib/test_return_to_tab.pl

# Title-bar close: hide to tray vs. confirm/cancel/exit the process
t/gui/test_window_close.sh

# Import wizard navigation: real dialog against stubbed config/main objects
t/gui/test_import_wizard.sh

# Full GUI end-to-end run: one connection per method, with stub clients
t/protocols/test_all_methods_e2e.sh            # all methods
t/protocols/test_all_methods_e2e.sh vnc rdesktop
WAIT=15 t/protocols/test_all_methods_e2e.sh    # slower machines
```

`test_all_methods_e2e.sh` copies `~/.config/asbrux-cm` to a temporary directory, so
the real configuration is not modified. It needs a display (X11 or Xwayland),
`python3` and `dbus-launch`; each run uses its own D-Bus session, so an already
running AsbruX instance does not block the test. Use
`ASBRU_SOURCE_CONFIG=/path/to/config` to test another profile.

`test_window_close.sh` starts the real GUI four times from a copy of
`res/asbru.yml` with a private D-Bus session: it checks that closing the main
window exits cleanly when **Close to tray** is off, that the confirmation
dialog ignores a repeated close, can be cancelled and confirmed when
**Confirm exit** is on, that the process stays alive in the tray when
**Close to tray** is on, and that SIGTERM during the confirmation still runs
the shutdown cleanup. It needs `DISPLAY`, `xdotool`, `python3` (with libX11),
`dbus-launch` and Perl modules `Gtk3` and `YAML::XS`; set `KEEP=1` to keep the
temporary config and logs. With `ASBRU_TEST_DIR=DIR` the test uses `DIR/cfg`
and `DIR/logs` and removes only the subdirectories it created.

`test_import_wizard.sh` drives the real import-wizard dialog with xdotool
against stubbed config/main objects (hosted by `t/gui/wizard_probe.pl`), so no
real configuration or import is ever touched: keyboard navigation, the full
YAML and PuTTY import flows (file chooser, proxy opt-in checkbox, Back/Next
re-navigation, result page), chooser cancellation and the error dialog shown
for a non-export `.yml`. It needs `DISPLAY`, `xdotool`, `python3` (with
libX11) and Perl modules `Gtk3` and `YAML`, and is deliberately kept out of
`run_gui_tests.pl` because it is not a Test::More test. Set `KEEP=1` to keep
the temporary fixtures and logs; with `ASBRU_TEST_DIR=DIR` the test uses
`DIR/cfg`, `DIR/logs` and `DIR/src` and removes only the subdirectories it
created.

### Performance Tests Only
```bash
perl t/performance/run_performance_tests.pl
```

## Requirements

- Perl 5.20+
- GTK 3 and VTE 2.91 runtime libraries
- Test::More, Test::MockObject, Benchmark modules
- Xvfb for headless GUI testing
- Docker (optional, for isolated protocol testing)

## Notes

The library test suite used for release verification is `prove -Ilib t/lib/*.pl`.
The GUI and platform scripts under `t/` are development helpers and need a real
X display or a specific desktop environment.