#!/usr/bin/env perl
###############################################################################
# C23: icon-asset existence test.  Every literal res/<file> asset path in the
# library sources (the PACTray* tray modules, PACTerminal and the other
# window modules that pin $APPICON) and every pixbuf file named by
# res/asbru.glade must resolve to a real file under res/.  A logo rename or
# deletion otherwise surfaces only at runtime as a missing window/tray icon.
#
# Pure source inspection (same pattern as test_menu_icon_resolution.pl): the
# GUI modules are NOT loaded (PACTerminal does `use Gtk3 '-init'`), no
# DISPLAY needed.  Tray icon paths built at runtime from variables
# (PACTrayCosmic's "$icon_path/$tray_icon.png") are not literal and cannot be
# resolved statically -- out of scope by design.
#
# Also anchors the C23 pixbuf cache in PACTerminal::_setTabColour: the window
# icon branch must apply the process-wide cached pixbuf instead of re-reading
# the PNG with set_icon_from_file() on every focus/cursor event.
###############################################################################

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Spec;
use File::Find;

my $ROOT = File::Spec->catdir($RealBin, '..', '..');
my $RES  = File::Spec->catdir($ROOT, 'res');

ok(-d $RES, 'res/ directory found') or BAIL_OUT("missing $RES");

# --- 1. literal res/... asset paths in lib/**/*.pm ---------------------------
my @pm;
find(sub { push @pm, $File::Find::name if -f $_ && /\.pm$/ },
     File::Spec->catdir($ROOT, 'lib'));
@pm = sort @pm;
ok(scalar(@pm) > 10, 'lib/**/*.pm sources found: ' . scalar(@pm));

my (@missing, @distinct, $total);
my %seen;
for my $pm (@pm) {
    open my $fh, '<', $pm or BAIL_OUT("cannot read $pm: $!");
    my $ln = 0;
    while (my $line = <$fh>) {
        $ln++;
        # Literal res/<path>.<ext> only; the lookbehind keeps words such as
        # "features/foo.png" from matching the trailing "res/" inside them.
        while ($line =~ /(?<![A-Za-z0-9_])res\/([A-Za-z0-9_.\/-]+\.(?:png|svg|ico))/g) {
            my $rel = $1;
            $total++;
            push @distinct, $rel unless $seen{$rel}++;
            my $abs = File::Spec->catfile($RES, split m{/}, $rel);
            push @missing, "$pm:$ln: res/$rel" unless -f $abs;
        }
    }
    close $fh;
}

diag('distinct res/ assets referenced: ' . join(', ', sort @distinct));
ok($total >= 15, "source scan found a meaningful reference count: $total")
    or BAIL_OUT('scan regex matches nothing -- test would be vacuous');
is_deeply(\@missing, [], 'every literal res/ asset path in lib resolves to a file');

# --- 2. the assets the tray/window code names explicitly ---------------------
my @key_assets = (
    'asbru-logo-64.png',              # $APPICON in PACTerminal/PACTray*/windows
    'asbru-logo-24.png',              # pixbuf in res/asbru.glade
    'asbru-logo-tray.png',            # $TRAYICON (SNI/AppIndicator)
    'asbru_tray_bw.png',              # black-and-white $TRAYICON variant
    'themes/default/asbru_group.svg', # $GROUPICON_ROOT in PACTray*
);
for my $rel (@key_assets) {
    my $abs = File::Spec->catfile($RES, split m{/}, $rel);
    ok(-f $abs && -s $abs, "key asset present and non-empty: res/$rel");
}

# --- 3. pixbuf files named by res/asbru.glade --------------------------------
my $glade = File::Spec->catfile($RES, 'asbru.glade');
ok(-f $glade, 'res/asbru.glade found') or BAIL_OUT("missing $glade");
open my $gfh, '<', $glade or BAIL_OUT("cannot read $glade: $!");
my $glade_src = do { local $/; <$gfh> };
close $gfh;

my (@glade_missing, @glade_pixbufs);
while ($glade_src =~ /name="pixbuf">\s*([^<>\s]+)\s*</g) {
    my $val = $1;
    next unless $val =~ /\.(?:png|svg|ico|xpm)$/i;   # skip non-file pixbuf refs
    push @glade_pixbufs, $val;
    my $abs = $val =~ m{[/\\]}
        ? File::Spec->catfile($RES, split m{[/\\]}, $val)
        : File::Spec->catfile($RES, $val);            # bare names live in res/
    push @glade_missing, $val unless -f $abs;
}
diag('glade pixbuf files: ' . join(', ', @glade_pixbufs));
ok(scalar(@glade_pixbufs) >= 1, 'glade names at least one pixbuf file');
is_deeply(\@glade_missing, [], 'every glade pixbuf file resolves under res/');

# --- 4. C23 anchor: _setTabColour applies the cached pixbuf ------------------
my $term_path = File::Spec->catfile($ROOT, 'lib', 'PACTerminal.pm');
ok(-f $term_path, 'PACTerminal.pm source found');
open my $tfh, '<', $term_path or BAIL_OUT("cannot read $term_path: $!");
my $term_src = do { local $/; <$tfh> };
close $tfh;

like($term_src, qr/^my \$APPICON_PIXBUF;/m,
     'window icon pixbuf cache declared');
like($term_src, qr/^sub _windowIconPixbuf \{/m,
     'pixbuf loader helper defined');

my ($tab_body) = $term_src =~ /sub _setTabColour\s*\{(.*?)^\}/sm;
ok(defined $tab_body, '_setTabColour body extracted');
like($tab_body, qr/\$APPICON_PIXBUF\s*\/\/=/,
     '_setTabColour fills the cache via //=');
like($tab_body, qr/->set_icon\(\$APPICON_PIXBUF\)/,
     '_setTabColour applies the cached pixbuf via set_icon');
unlike($tab_body, qr/set_icon_from_file/,
     'no per-call set_icon_from_file left in _setTabColour');

done_testing();
