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
use File::Spec;
use lib "$Bin/../../lib";

use PACUtils;

# Test 1: Empty and undef inputs
is(PACUtils::xfreerdp_sanitize_options(undef), '', "undef returns empty string");
is(PACUtils::xfreerdp_sanitize_options(''), '', "empty string returns empty string");
is(PACUtils::xfreerdp_sanitize_options('   '), '', "whitespace-only returns empty string");

# Test 2: Remove all rdesktop-style single-letter flags
is(PACUtils::xfreerdp_sanitize_options(' -x l'), '', "-x l is removed");
is(PACUtils::xfreerdp_sanitize_options(' -P'), '', "-P is removed");
is(PACUtils::xfreerdp_sanitize_options(' -z'), '', "-z is removed");
is(PACUtils::xfreerdp_sanitize_options(' -5'), '', "-5 is removed");
is(PACUtils::xfreerdp_sanitize_options(' -a 24'), '', "-a 24 is removed");
is(PACUtils::xfreerdp_sanitize_options(' -f -C -D -B -b -N'), '', "multiple no-arg flags removed");

# Test 3: Keep FreeRDP options
is(PACUtils::xfreerdp_sanitize_options(' /bpp:24'), '/bpp:24', "/bpp:24 is kept");
is(PACUtils::xfreerdp_sanitize_options(' /dynamic-resolution'), '/dynamic-resolution', "/dynamic-resolution is kept");
is(PACUtils::xfreerdp_sanitize_options(' +clipboard'), '+clipboard', "+clipboard is kept");
is(PACUtils::xfreerdp_sanitize_options(' -sec-rdp'), '-sec-rdp', "-sec-rdp (long option) is kept");
is(PACUtils::xfreerdp_sanitize_options(' -fast-path'), '-fast-path', "-fast-path (long option) is kept");
is(PACUtils::xfreerdp_sanitize_options(' --wallpaper'), '--wallpaper', "--wallpaper is kept");

# Test 4: Remove /size: (we add our own for embedding)
is(PACUtils::xfreerdp_sanitize_options(' /size:1024x768'), '', "/size: is removed");
is(PACUtils::xfreerdp_sanitize_options(' /size:99%'), '', "/size:99% is removed");

# Test 5: Mixed options - keep FreeRDP, remove rdesktop
is(
    PACUtils::xfreerdp_sanitize_options(' /bpp:24 /dynamic-resolution +clipboard -sec-rdp /size:800x600'),
    '/bpp:24 /dynamic-resolution +clipboard -sec-rdp',
    "mixed options: FreeRDP kept, /size removed"
);

is(
    PACUtils::xfreerdp_sanitize_options(' -5 -a 24 -r sound:off -r clipboard:PRIMARYCLIPBOARD'),
    '',
    "all rdesktop flags removed"
);

is(
    PACUtils::xfreerdp_sanitize_options(' -x l -P -z /cert-ignore /bpp:16'),
    '/cert-ignore /bpp:16',
    "rdesktop flags stripped, FreeRDP options kept"
);

# Test 6: Idempotency
my $once = PACUtils::xfreerdp_sanitize_options(' /bpp:24 -x l +clipboard');
my $twice = PACUtils::xfreerdp_sanitize_options($once);
is($once, $twice, "function is idempotent");

# Test 7: No single-letter dash flags in output
my $input = ' -x l -P -z -5 -a 16 /bpp:24 +clipboard -sec-rdp';
my $output = PACUtils::xfreerdp_sanitize_options($input);
unlike($output, qr/(?:^|\s)-[A-Za-z0-9](?:\s|$)/, "no single-letter dash flags in output");

# Test 8: Complex rdesktop options with arguments
is(
    PACUtils::xfreerdp_sanitize_options(' -r disk:share=/tmp -g 1280x800 -a 16 -T "My Window" /cert-ignore'),
    '/cert-ignore',
    "rdesktop flags with arguments removed"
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

done_testing();
