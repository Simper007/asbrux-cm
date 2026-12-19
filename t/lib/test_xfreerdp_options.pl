#!/usr/bin/perl
#
# Test xfreerdp_sanitize_options() function.
#
# xfreerdp documents exactly three token forms (xfreerdp --help):
#   /option[:value], +toggle, -long-toggle
# Single-char dash flags are rdesktop syntax and must be dropped together
# with their values; '--...' tokens are rejected by xfreerdp as well.
#
# Usage:
#   perl t/lib/test_xfreerdp_options.pl
#

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);

# Skip if no display (PACUtils initializes Gtk3)
if (!$ENV{DISPLAY} && !$ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACUtils initializes Gtk3)';
}

use lib "$Bin/../../lib", "$Bin/../../lib/ex", "$Bin/../../lib/method";

use PACUtils;

# Test 1: Empty and undef inputs
is(PACUtils::xfreerdp_sanitize_options(undef), '', "undef returns empty string");
is(PACUtils::xfreerdp_sanitize_options(''), '', "empty string returns empty string");
is(PACUtils::xfreerdp_sanitize_options('   '), '', "whitespace-only returns empty string");

# Test 2: Single-char dash flags (rdesktop syntax) are removed with their values
is(PACUtils::xfreerdp_sanitize_options(' -x l'), '', "-x l is removed");
is(PACUtils::xfreerdp_sanitize_options(' -P'), '', "-P is removed");
is(PACUtils::xfreerdp_sanitize_options(' -z'), '', "-z is removed");
is(PACUtils::xfreerdp_sanitize_options(' -5'), '', "-5 is removed");
is(PACUtils::xfreerdp_sanitize_options(' -a 24'), '', "-a 24 is removed");
is(PACUtils::xfreerdp_sanitize_options(' -g 1280x800'), '', "-g 1280x800 is removed");
is(PACUtils::xfreerdp_sanitize_options(' -T "My Window"'), '', "-T with quoted value is removed");
is(PACUtils::xfreerdp_sanitize_options(' -r disk:share=/tmp'), '', "-r with value is removed");

# Test 3: FreeRDP documented syntax is kept
is(PACUtils::xfreerdp_sanitize_options(' /bpp:24'), '/bpp:24', "/bpp:24 is kept");
is(PACUtils::xfreerdp_sanitize_options(' /dynamic-resolution'), '/dynamic-resolution', "/dynamic-resolution is kept");
is(PACUtils::xfreerdp_sanitize_options(' +clipboard'), '+clipboard', "+clipboard is kept");
is(PACUtils::xfreerdp_sanitize_options(' -sec-rdp'), '-sec-rdp', "-sec-rdp (long toggle) is kept");
is(PACUtils::xfreerdp_sanitize_options(' -fast-path'), '-fast-path', "-fast-path (long toggle) is kept");
is(PACUtils::xfreerdp_sanitize_options(' -wallpaper'), '-wallpaper', "-wallpaper (long toggle) is kept");

# Test 4: '--...' tokens are rejected by xfreerdp and removed
is(PACUtils::xfreerdp_sanitize_options(' --wallpaper'), '', "--wallpaper is removed");
is(PACUtils::xfreerdp_sanitize_options(' --compression /bpp:24'), '/bpp:24', "--compression is removed, /bpp:24 kept");
is(PACUtils::xfreerdp_sanitize_options(' --compression on /bpp:24'), '/bpp:24', "bare value of a dropped --option is removed");
is(PACUtils::xfreerdp_sanitize_options(' --'), '', "bare '--' is removed and eats nothing");
is(PACUtils::xfreerdp_sanitize_options(' -- -x /bpp:24'), '/bpp:24', "bare '--' does not eat the following flag");

# Test 4b: bare leftovers (no sigil) are not valid xfreerdp options
is(PACUtils::xfreerdp_sanitize_options('foo /bpp:24'), '/bpp:24', "bare token is removed");
is(PACUtils::xfreerdp_sanitize_options(' -T My Title /bpp:24'), '/bpp:24', "words of an unquoted multi-word value are removed");
is(PACUtils::xfreerdp_sanitize_options(' -x'), '', "single-char flag at end of string is removed");
is(PACUtils::xfreerdp_sanitize_options(' /size:800x600 /size:640x480', strip_size => 1), '', "multiple /size: tokens are removed with strip_size");

# Documented residual of the syntax-only rule: a value starting with '/', '+'
# or '-' after a dropped flag looks like an option and is kept (an arity table
# would be needed to tell them apart; see xfreerdp_sanitize_options comment).
is(PACUtils::xfreerdp_sanitize_options(' -T /tmp/title /bpp:24'), '/tmp/title /bpp:24', "documented residual: sigil-prefixed value after dropped flag is kept");

# Test 5: /size: is kept by default, removed only with strip_size => 1
is(PACUtils::xfreerdp_sanitize_options(' /size:1024x768'), '/size:1024x768', "/size: is kept by default");
is(PACUtils::xfreerdp_sanitize_options(' /size:1024x768', strip_size => 1), '', "/size: is removed with strip_size => 1");
is(PACUtils::xfreerdp_sanitize_options(' /size:99%', strip_size => 1), '', "/size:99% is removed with strip_size => 1");

# Test 6: Mixed options - keep documented syntax, drop the rest
is(
    PACUtils::xfreerdp_sanitize_options(' /bpp:24 /dynamic-resolution +clipboard -sec-rdp /size:800x600'),
    '/bpp:24 /dynamic-resolution +clipboard -sec-rdp /size:800x600',
    "mixed modern options: all kept by default"
);

is(
    PACUtils::xfreerdp_sanitize_options(' -5 -a 24 -r sound:off -r clipboard:PRIMARYCLIPBOARD'),
    '',
    "all rdesktop-style flags removed"
);

is(
    PACUtils::xfreerdp_sanitize_options(' -x l -P -z /cert-ignore /bpp:16'),
    '/cert-ignore /bpp:16',
    "rdesktop flags stripped, FreeRDP options kept"
);

# The exact failing combination from the bug report: embedded command with
# /parent-window + /size plus rdesktop flags must come out parseable.
is(
    PACUtils::xfreerdp_sanitize_options('/parent-window:123 /size:800x600 -x l -P -z', strip_size => 1),
    '/parent-window:123',
    "embedded case: rdesktop flags and profile /size stripped"
);

# Test 7: Idempotency
my $once = PACUtils::xfreerdp_sanitize_options(' /bpp:24 -x l +clipboard');
my $twice = PACUtils::xfreerdp_sanitize_options($once);
is($once, $twice, "function is idempotent");

# Test 8: No single-char dash flags or '--' tokens in output
my $input = ' -x l -P -z -5 -a 16 --wallpaper /bpp:24 +clipboard -sec-rdp';
my $output = PACUtils::xfreerdp_sanitize_options($input);
unlike($output, qr/(?:^|\s)-(?:.)(?:\s|$)/, "no single-char dash flags in output");
unlike($output, qr/--/, "no '--' tokens in output");

# Test 9: FreeRDP options with special characters
is(
    PACUtils::xfreerdp_sanitize_options('/drive:share,"/tmp/my dir"'),
    '/drive:share,"/tmp/my dir"',
    "quoted paths preserved"
);

is(
    PACUtils::xfreerdp_sanitize_options('/d:DOMAIN\\user'),
    '/d:DOMAIN\\user',
    "backslashes preserved"
);

# Test 10: '+option' after a removed flag is NOT eaten as its argument
is(
    PACUtils::xfreerdp_sanitize_options(' -x l +clipboard'),
    '+clipboard',
    "+clipboard is not eaten after removed -x flag"
);

is(
    PACUtils::xfreerdp_sanitize_options(' -P +compression +fonts'),
    '+compression +fonts',
    "+options are not eaten after removed -P flag"
);

# Test 11: A following flag is not eaten as an argument either
is(
    PACUtils::xfreerdp_sanitize_options(' -x -P /cert-ignore'),
    '/cert-ignore',
    "consecutive dropped flags do not swallow each other's position"
);

# Test 12: Quoted value with multiple spaces survives (no whitespace collapsing)
is(
    PACUtils::xfreerdp_sanitize_options('/t:"My  Window" /bpp:24'),
    '/t:"My  Window" /bpp:24',
    "multiple spaces inside quotes preserved"
);

done_testing();
