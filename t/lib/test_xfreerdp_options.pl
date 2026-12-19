#!/usr/bin/perl
#
# Test xfreerdp_sanitize_options() function.
#
# Usage:
#   perl t/lib/test_xfreerdp_options.pl
#

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);

# Skip if no display (PACUtils initializes Gtk3)
if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACUtils initializes Gtk3)';
}

use lib "$Bin/../../lib", "$Bin/../../lib/ex", "$Bin/../../lib/method";

use PACUtils;

# Test 1: Empty and undef inputs
is(PACUtils::xfreerdp_sanitize_options(undef), '', "undef returns empty string");
is(PACUtils::xfreerdp_sanitize_options(''), '', "empty string returns empty string");
is(PACUtils::xfreerdp_sanitize_options('   '), '', "whitespace-only returns empty string");

# Test 2: Remove rdesktop-only flags
is(PACUtils::xfreerdp_sanitize_options(' -x l'), '', "-x l is removed");
is(PACUtils::xfreerdp_sanitize_options(' -P'), '', "-P is removed");
is(PACUtils::xfreerdp_sanitize_options(' -z'), '', "-z is removed");
is(PACUtils::xfreerdp_sanitize_options(' -5'), '', "-5 is removed");
is(PACUtils::xfreerdp_sanitize_options(' -f -C -D -B -b -N'), '-f', "rdesktop-only flags removed, -f kept");

# Test 3: Keep FreeRDP options
is(PACUtils::xfreerdp_sanitize_options(' /bpp:24'), '/bpp:24', "/bpp:24 is kept");
is(PACUtils::xfreerdp_sanitize_options(' /dynamic-resolution'), '/dynamic-resolution', "/dynamic-resolution is kept");
is(PACUtils::xfreerdp_sanitize_options(' +clipboard'), '+clipboard', "+clipboard is kept");
is(PACUtils::xfreerdp_sanitize_options(' -sec-rdp'), '-sec-rdp', "-sec-rdp (long option) is kept");
is(PACUtils::xfreerdp_sanitize_options(' -fast-path'), '-fast-path', "-fast-path (long option) is kept");
is(PACUtils::xfreerdp_sanitize_options(' --wallpaper'), '--wallpaper', "--wallpaper is kept");

# Test 4: /size: is kept by default, removed only with strip_size => 1
is(PACUtils::xfreerdp_sanitize_options(' /size:1024x768'), '/size:1024x768', "/size: is kept by default");
is(PACUtils::xfreerdp_sanitize_options(' /size:1024x768', strip_size => 1), '', "/size: is removed with strip_size => 1");
is(PACUtils::xfreerdp_sanitize_options(' /size:99%', strip_size => 1), '', "/size:99% is removed with strip_size => 1");

# Test 5: Mixed options - keep FreeRDP, remove rdesktop-only
is(
    PACUtils::xfreerdp_sanitize_options(' /bpp:24 /dynamic-resolution +clipboard -sec-rdp /size:800x600'),
    '/bpp:24 /dynamic-resolution +clipboard -sec-rdp /size:800x600',
    "mixed options: all kept by default"
);

is(
    PACUtils::xfreerdp_sanitize_options(' -5 -a 24 -r sound:off -r clipboard:PRIMARYCLIPBOARD'),
    '-a 24',
    "rdesktop-only flags removed, -a kept (might be valid xfreerdp alias)"
);

is(
    PACUtils::xfreerdp_sanitize_options(' -x l -P -z /cert-ignore /bpp:16'),
    '/cert-ignore /bpp:16',
    "rdesktop-only flags stripped, FreeRDP options kept"
);

# Test 6: Idempotency
my $once = PACUtils::xfreerdp_sanitize_options(' /bpp:24 -x l +clipboard');
my $twice = PACUtils::xfreerdp_sanitize_options($once);
is($once, $twice, "function is idempotent");

# Test 7: No rdesktop-only flags in output
my $input = ' -x l -P -z -5 -r sound:off /bpp:24 +clipboard -sec-rdp';
my $output = PACUtils::xfreerdp_sanitize_options($input);
unlike($output, qr/(?:^|\s)(?:-x|-P|-z|-5|-r)(?:\s|$)/, "no rdesktop-only flags in output");

# Test 8: Complex rdesktop options with arguments
is(
    PACUtils::xfreerdp_sanitize_options(' -r disk:share=/tmp -g 1280x800 -a 16 -T "My Window" /cert-ignore'),
    '-g 1280x800 -a 16 /cert-ignore',
    "rdesktop-only flags removed, -g/-a kept"
);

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

# Test 10: +option after removed flag is NOT eaten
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

done_testing();
