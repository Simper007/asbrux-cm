#!/usr/bin/env perl
#
# Test that the logical icon names 'about' and 'quit' resolve to the bundled
# asbru-about.svg / asbru-quit.svg files in every theme directory, so the
# about/quit buttons no longer depend on (bright) system icon themes.
#
# Usage:
#   perl t/lib/test_icon_names.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Spec;

eval { require PACIcons; 1 } or plan skip_all => "PACIcons not loadable: $@";

my $themes_root = File::Spec->catdir($RealBin, '..', '..', 'res', 'themes');
plan skip_all => "themes directory not found: $themes_root" unless -d $themes_root;

foreach my $theme ('asbru-dark', 'default', 'asbru-color') {
    my $dir = File::Spec->catdir($themes_root, $theme);
    next unless -d $dir;

    PACIcons::set_theme_dir($dir, force => 1);

    my $about = PACIcons::_find_theme_file('about');
    my $quit  = PACIcons::_find_theme_file('quit');

    ok(defined $about && -f $about, "[$theme] 'about' resolves to a bundled file");
    like($about // '', qr/asbru-about\.svg$/, "[$theme] 'about' is asbru-about.svg");
    ok(defined $quit && -f $quit, "[$theme] 'quit' resolves to a bundled file");
    like($quit // '', qr/asbru-quit\.svg$/, "[$theme] 'quit' is asbru-quit.svg");

    # quit_action (tray/menu variant) must resolve too
    my $qa = PACIcons::_find_theme_file('quit_action');
    ok(defined $qa && -f $qa, "[$theme] 'quit_action' resolves to a bundled file");
}

done_testing();
