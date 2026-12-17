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

# Full GUI end-to-end run: one connection per method, with stub clients
t/protocols/test_all_methods_e2e.sh            # all methods
t/protocols/test_all_methods_e2e.sh vnc rdesktop
WAIT=15 t/protocols/test_all_methods_e2e.sh    # slower machines
```

`test_all_methods_e2e.sh` copies `~/.config/asbru` to a temporary directory, so
the real configuration is not modified. It needs a display (X11 or Xwayland),
`python3` and `dbus-launch`; each run uses its own D-Bus session, so an already
running AsbruX instance does not block the test. Use
`ASBRU_SOURCE_CONFIG=/path/to/config` to test another profile.

### Performance Tests Only
```bash
perl t/performance/run_performance_tests.pl
```

## Requirements

- Perl 5.20+
- GTK4 development libraries
- Test::More, Test::MockObject, Benchmark modules
- Xvfb for headless GUI testing
- Docker (optional, for isolated protocol testing)

## AI Assistance Disclosure

This test suite was developed with AI assistance as part of the AsbruX Connection Manager modernization project. All test implementations follow established Perl testing best practices while ensuring compatibility with the GTK4 migration.