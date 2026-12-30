#!/usr/bin/perl
#
# Source-inspection guard + behavioural regression for the B11 fix in the
# asbrux-cm launcher: GTK >= 3.24 prints
#   Gtk-WARNING **: gtk_disable_setlocale() must be called before gtk_init()
# when the helper runs after the first gtk_init().  The first init happens
# at compile time (the first `use Gtk3 '-init'` among PACMain/PACUtils and
# their transitive deps, e.g. PACIcons.pm / PACTray.pm), so the helper must
# be called from a BEGIN block before any project module loads, and the old
# runtime call must stay only as a guarded fallback - an unguarded second
# call after init re-triggers the very warning.
#
# The launcher cannot be executed here (it would start the GUI and collide
# with the single-instance check), so this test inspects the source text and
# exercises the extracted preinit block against a stub Gtk3 - no GTK, no
# display, no spawned processes. Same pattern as
# test_asbru_conn_ssh_destination.pl.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use Test::More;

my $launcher = File::Spec->catfile($Bin, '..', '..', 'asbrux-cm');
ok(-f $launcher, "asbrux-cm launcher found") or BAIL_OUT("missing $launcher");

open my $fh, '<', $launcher or BAIL_OUT("cannot read $launcher: $!");
my $src = do { local $/; <$fh> };
close $fh;

# 1. Position: the preinit BEGIN block must sit between 'use lib' (so the
#    stubbed require can resolve project libs) and the first project module
#    that pulls in Gtk3 '-init' (PACMain/PACUtils and their transitive deps),
#    otherwise the BEGIN runs too late and gtk_init() beats the helper.  The
#    flag declaration must precede the BEGIN block: a BEGIN above the 'my'
#    would write a package global that the later lexical shadows, leaving
#    $GTK_LOCALE_PREINIT_DONE permanently undef at the runtime fallback.
my $use_lib  = index($src, 'use lib "$RealBin/lib"');
my $preinit  = index($src, 'my $GTK_LOCALE_PREINIT_DONE;');
ok($use_lib >= 0, "'use lib' line located");
ok($preinit >= 0, "preinit declaration found") or BAIL_OUT("no preinit declaration");
my $begin = index($src, 'BEGIN {', $preinit);
my $pacmain  = index($src, 'use PACMain;');
my $pacutils = index($src, 'use PACUtils qw');
ok($preinit > $use_lib, "preinit declaration comes after 'use lib'");
ok($begin > $preinit, "BEGIN block follows the flag declaration");
ok($pacmain > $begin, "BEGIN block comes before 'use PACMain'");
ok($pacutils > $begin, "BEGIN block comes before 'use PACUtils'");

# 2. Slice the preinit block (declaration + BEGIN ... closing brace at
#    column 0) for structural checks and the sandbox below.
my $end = index($src, "\n}\n", $preinit);
ok($end > $preinit, "preinit block has a closing brace") or BAIL_OUT("unterminated block");
my $slice = substr($src, $preinit, $end - $preinit + 3);

like($slice, qr/BEGIN \{/, "preinit runs in a BEGIN block (compile time)");
like($slice, qr/require Gtk3;/, "loads Gtk3 with require");
like($slice, qr/Gtk3->import\(\);/, "runs Gtk3->import() (registers the typelib function table)");
unlike($slice, qr/\buse Gtk3\b/, "preinit never 'use's Gtk3 (that would run gtk_init itself)");
like($slice, qr/if \(defined &Gtk3::disable_setlocale\)/, "helper presence is guarded for old Gtk3 builds");
like($slice, qr/Gtk3::disable_setlocale\(\);/, "preinit calls the helper");
like($slice, qr/\$GTK_LOCALE_PREINIT_DONE = 1;/, "preinit records success in the flag");

# 3. The runtime call must survive as a fallback, but wrapped in
#    'unless ($GTK_LOCALE_PREINIT_DONE)' - calling it a second time after
#    init is exactly what makes GTK >= 3.24 warn.
like($src,
     qr/unless \(\$GTK_LOCALE_PREINIT_DONE\) \{\s*if \(defined &Gtk3::disable_setlocale\) \{\s*Gtk3::disable_setlocale\(\);\s*\} else \{\s*print STDERR "WARN: Gtk3 has no disable_setlocale/,
     "runtime fallback stays guarded by the preinit flag and keeps its WARN branch");
my $calls = () = $src =~ /Gtk3::disable_setlocale\(\)/g;
is($calls, 2, "helper called exactly twice: early BEGIN + guarded fallback");

# 4. Behavioural sandbox: run the real extracted block against a stub Gtk3
#    that records calls. %INC is preloaded so 'require Gtk3' resolves to the
#    stub on every platform; the stub needs import() because the block
#    registers the (stub) typelib through Gtk3->import().
{
    package Gtk3;
    our @STUB_CALLS;
    our @STUB_IMPORTS;
    sub import { push @Gtk3::STUB_IMPORTS, 1; }
    sub disable_setlocale { push @Gtk3::STUB_CALLS, 1; }
}
{
    local $INC{'Gtk3.pm'} = 'stub';
    my $flag = eval $slice . "\n\$GTK_LOCALE_PREINIT_DONE\n";
    ok(!$@, "preinit block compiles and runs against a stub Gtk3") or diag $@;
    is($flag, 1, "stub Gtk3 with the helper sets the preinit flag");
    is(scalar @Gtk3::STUB_IMPORTS, 1, "Gtk3->import() ran exactly once in preinit");
    is(scalar @Gtk3::STUB_CALLS, 1, "disable_setlocale called exactly once in preinit");
}

# 5. Negative control: without the helper the flag must stay unset (the
#    runtime fallback then takes over) - proves the guard is not vacuous.
{
    undef &Gtk3::disable_setlocale;
    local $INC{'Gtk3.pm'} = 'stub';
    my $flag = eval $slice . "\n\$GTK_LOCALE_PREINIT_DONE\n";
    ok(!$@, "preinit block survives a Gtk3 without the helper") or diag $@;
    ok(!$flag, "no helper -> preinit flag stays unset");
    is(scalar @Gtk3::STUB_CALLS, 1, "no helper -> disable_setlocale not called again");
}

# 5b. Negative control: a Gtk3 whose import() dies must also leave the flag
#     unset and must not propagate (the BEGIN's eval keeps it silent, the
#     runtime fallback retries) - proves the eval guard is not vacuous.
{
    no warnings 'redefine';
    local *Gtk3::import = sub { die "stub import failure\n" };
    local $INC{'Gtk3.pm'} = 'stub';
    my $flag = eval $slice . "\n\$GTK_LOCALE_PREINIT_DONE\n";
    ok(!$@, "preinit block survives a Gtk3 whose import() dies") or diag $@;
    ok(!$flag, "import failure -> preinit flag stays unset");
}

done_testing();
