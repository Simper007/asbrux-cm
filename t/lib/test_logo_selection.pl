#!/usr/bin/env perl
#
# The splash screen and the about dialog pick their logo by palette:
# the bright with-text mark on dark themes, the light variant with dark
# lettering on light ones, plain mark as emergency fallback.  Guard the
# picks and the artwork files against renames and regressions.
#
# Usage:
#   perl t/lib/test_logo_selection.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);

eval { require PACUtils; 1 } or plan skip_all => "PACUtils not loadable: $@";

my $res = File::Spec->catdir($RealBin, '..', '..', 'res');
plan skip_all => "res directory not found: $res" unless -d $res;

subtest 'palette-aware logo pick' => sub {
    my $dark  = PACUtils::_logoFile(1, $res);
    my $light = PACUtils::_logoFile(0, $res);

    like($dark,  qr/asbru-logo-text-400\.png$/,  'dark palette picks the with-text mark');
    like($light, qr/asbru-logo-light-400\.png$/, 'light palette picks the light variant');
    isnt($dark, $light, 'the two palettes pick different files');

    for my $pair ([$dark, 'dark'], [$light, 'light']) {
        my ($file, $label) = @$pair;
        ok(-f $file, "[$label] logo file exists");
        my $pb = PACUtils::_pixBufFromFile($file);
        ok(ref $pb, "[$label] logo loads as a pixbuf");
        if (ref $pb) {
            is($pb->get_width,  400, "[$label] logo is 400 px wide");
            is($pb->get_height, 400, "[$label] logo is 400 px high");
        }
    }
    ok(-f File::Spec->catfile($res, 'asbru-logo-400.png'), 'plain emergency fallback mark exists');
};

subtest 'fallback to plain mark' => sub {
    # An empty directory stands in for an incomplete build: both palette
    # picks must degrade to the plain mark instead of returning nothing.
    my $tmp = tempdir(CLEANUP => 1);
    like(PACUtils::_logoFile(1, $tmp), qr/asbru-logo-400\.png$/, 'missing with-text mark falls back to the plain mark');
    like(PACUtils::_logoFile(0, $tmp), qr/asbru-logo-400\.png$/, 'missing light variant falls back to the plain mark');
};

subtest 'GTK_THEME override priority' => sub {
    my $s = eval { Gtk3::Settings::get_default() };
    plan skip_subtest => 'GtkSettings unavailable' unless $s;
    my $saved = $s->get_property('gtk-application-prefer-dark-theme');
    my $ok = eval { $s->set_property('gtk-application-prefer-dark-theme', 0); 1; };
    plan skip_subtest => "cannot write GtkSettings: $@" unless $ok;

    # Force the property light so the dark override is proven to win
    # (on a dark host the plain OR would pass vacuously).
    local $ENV{GTK_THEME} = 'Adwaita:dark';
    ok(PACUtils::_themeIsDark(), 'a dark GTK_THEME variant wins over prefer-dark=0');

    local $ENV{GTK_THEME} = '';
    ok(!PACUtils::_themeIsDark(), 'with the property light and no override the pick is light');

    # ...and the light variant must cancel a stale prefer-dark=1.
    eval { $s->set_property('gtk-application-prefer-dark-theme', 1); 1; };
    local $ENV{GTK_THEME} = 'Adwaita:light';
    ok(!PACUtils::_themeIsDark(), 'a light GTK_THEME variant wins over prefer-dark=1');

    # The internal asbru-dark theme paints window/dialog dark via its own
    # CSS provider, so it must win even over a contradictory light env.
    # Blessed like the real $PACMain::FUNCS{_MAIN} ($self) to exercise
    # the production ref shape.
    local $PACMain::FUNCS{_MAIN} = bless { _CFG => { defaults => { theme => 'asbru-dark' } } }, 'PACMain';
    ok(PACUtils::_themeIsDark(), 'the asbru-dark internal theme wins over a light GTK_THEME');

    eval { $s->set_property('gtk-application-prefer-dark-theme', $saved); 1; };
};

done_testing();
