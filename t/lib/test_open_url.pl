#!/usr/bin/env perl
#
# Test PACUtils::open_url().
#
# open_url() hands the URL to the desktop default handler via xdg-open,
# which on a real desktop pops up a browser window. The test puts a stub
# xdg-open early on PATH (same pattern as test_open_integration.pl) and
# only checks that open_url validates the URL and invokes the handler.
#
# Usage:
#   perl t/lib/test_open_url.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Temp qw(tempdir);

use PACUtils;

my $stubdir = tempdir(CLEANUP => 1);
my $marker = "$stubdir/called.txt";

open my $stub, '>', "$stubdir/xdg-open" or die $!;
print {$stub} "#!/bin/sh\nprintf '%s\n' \"\$@\" > '$marker'\nexit 0\n";
close $stub;
chmod 0755, "$stubdir/xdg-open";

$ENV{PATH} = "$stubdir:$ENV{PATH}";
my $xdg = PACUtils::which_cached('xdg-open');
unless (defined $xdg && $xdg eq "$stubdir/xdg-open") {
    plan skip_all => 'cannot stub xdg-open on PATH (got: ' . ($xdg // 'undef') . ')';
}

ok(PACUtils::open_url('http://127.0.0.1'), 'open_url invokes the handler');

ok(-f $marker, 'the handler was actually invoked');
open my $m, '<', $marker or die $!;
my $called = do { local $/; <$m> };
close $m;
chomp $called;
is($called, 'http://127.0.0.1', 'the handler received the URL');

# Non-HTTP schemes and junk must be rejected without touching the handler.
unlink $marker;
ok(!PACUtils::open_url('file:///etc/passwd'), 'file:// URL is rejected');
ok(!PACUtils::open_url('not a url'), 'junk input is rejected');
ok(!-f $marker, 'rejected inputs never reach the handler');

done_testing();