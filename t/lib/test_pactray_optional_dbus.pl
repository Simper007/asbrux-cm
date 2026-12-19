#!/usr/bin/perl
#
# Test that PACTray loads successfully without Net::DBus installed.
#
# Usage:
#   perl t/lib/test_pactray_optional_dbus.pl
#

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use File::Spec;

# Skip if no display (PACTray requires Gtk3)
if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACTray requires Gtk3)';
}

my $root = File::Spec->rel2abs(File::Spec->catdir($Bin, '..', '..'));
my $libdir = File::Spec->catdir($root, 'lib');

# Test: Subprocess with Net::DBus blocked — PACTray should still load
my $tmpdir = tempdir(CLEANUP => 1);
my $child_code = <<'PERL';
use strict;
use warnings;
use lib '__LIBDIR__';

# Block Net::DBus from loading by intercepting require
BEGIN {
    unshift @INC, sub {
        my ($subclass, $filename) = @_;
        return undef unless defined $filename;
        if ($filename =~ m{Net/DBus(?:/Object)?\.pm$}i) {
            die "Net::DBus blocked for test\n";
        }
        return undef;
    };
}

# Try to load PACTray
my $ok = eval { require PACTray; 1 };
if (!$ok) {
    print "FAIL: PACTray failed to load: $@\n";
    exit 1;
}

# PACTray should have loaded successfully even without Net::DBus
# The PACTrayStatusNotifierItem package should exist but @ISA should be empty
no strict 'refs';
my @isa = @{'PACTrayStatusNotifierItem::ISA'};
if (@isa) {
    print "FAIL: PACTrayStatusNotifierItem::ISA should be empty without Net::DBus\n";
    exit 1;
}

print "OK\n";
exit 0;
PERL

# Replace __LIBDIR__ with actual path
$child_code =~ s/__LIBDIR__/$libdir/g;

my $tmp_script = File::Spec->catfile($tmpdir, 'child_test.pl');
open my $fh, '>', $tmp_script or die "Cannot write test script: $!";
print $fh $child_code;
close $fh;

my $result = system($^X, $tmp_script);
is($result, 0, "PACTray loads without Net::DBus (subprocess test)");

done_testing();
