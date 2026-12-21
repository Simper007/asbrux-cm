#!/usr/bin/perl

###############################################################################
# Follow-system dark-capability smoke test (theme fix, plan section 5.4).
#
# Verifies end-to-end that the tree theme follows what the active GTK theme
# can actually draw, not what the desktop merely prefers:
#
#   1. temp theme with gtk.css but NO gtk-dark.css + prefer_dark=1
#      -> the tree stays LIGHT (the reported ALT/KDE regression case);
#   2. add gtk-dark.css to the same temp theme
#      -> the tree becomes DARK;
#   3. GTK_THEME=Adwaita:dark
#      -> DARK regardless of any files (explicit variant wins).
#
# The GTK theme name and the dark preference are forced on the default
# GtkSettings object and restored at exit, so the result does not depend on
# the host desktop.  Needs a real display: DISPLAY=:0 perl t/gui/...
###############################################################################

use strict;
use warnings;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";

use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);

use PACCompat;

# GTK needs a display; skip instead of failing in headless environments.
my $gtk_ok = eval {
    require Gtk3;
    Gtk3->import('-init');
    1;
};
plan skip_all => "GTK3/display not available: $@" unless $gtk_ok;

my $settings = Gtk3::Settings::get_default();
plan skip_all => "No GtkSettings available" unless $settings;

# --- hermetic environment ----------------------------------------------------
my $tmp = tempdir(CLEANUP => 1);
my $theme_css_dir = "$tmp/themes/TestPlainTheme/gtk-3.0";
make_path($theme_css_dir) or die "Cannot create $theme_css_dir: $!";
_write_file("$theme_css_dir/gtk.css", "/* light-only test theme */\n");

$ENV{XDG_DATA_HOME}    = $tmp;
$ENV{GTK_THEME}        = 'TestPlainTheme';
delete $ENV{ASBRU_FORCE_DARK};
delete $ENV{ASBRU_IS_APPIMAGE};

# Force "dark desktop, plain theme name, explicit dark preference" - exactly
# the reported case - and restore the user's values on exit.
my $saved_theme_name  = $settings->get_property('gtk-theme-name');
my $saved_prefer_dark = $settings->get_property('gtk-application-prefer-dark-theme');
END {
    local $@;
    eval {
        my $s = Gtk3::Settings::get_default();
        if ($s) {
            $s->set_property('gtk-theme-name', $saved_theme_name) if defined $saved_theme_name;
            $s->set_property('gtk-application-prefer-dark-theme', $saved_prefer_dark) if defined $saved_prefer_dark;
        }
        1;
    };
}
$settings->set_property('gtk-theme-name', 'TestPlainTheme');
$settings->set_property('gtk-application-prefer-dark-theme', 1);

# Same inputs _applyTreeTheme() feeds into tree_dark_decision().
sub _tree_decision {
    my (%info) = @_;
    return PACCompat::tree_dark_decision(
        gtk_env      => $ENV{GTK_THEME},
        name         => $info{name},
        de           => $info{desktop_environment},
        is_dark      => $info{is_dark},
        prefer_dark  => $info{prefer_dark},
        appimage     => $ENV{ASBRU_IS_APPIMAGE},
        dark_capable => $info{dark_capable},
    );
}

sub _write_file {
    my ($path, $content) = @_;
    open my $fh, '>', $path or die "Cannot write $path: $!";
    print $fh $content;
    close $fh or die "Cannot close $path: $!";
    return 1;
}

# --- scenario 1: theme without a dark variant stays light --------------------
PACCompat::clear_theme_cache();
my %info = PACCompat::get_cached_theme_info(1);

is($info{name}, 'TestPlainTheme', 'forced theme name is visible to detection');
is($info{prefer_dark}, 1, 'forced dark preference is visible to detection');
is($info{dark_capable}, 0, 'theme without gtk-dark.css is not dark capable');

my $tree = Gtk3::TreeView->new();
ok(PACCompat::_applyTreeTheme($tree), 'tree theme applied (light-only theme)');
is(_tree_decision(%info), 0, 'dark desktop + incapable theme -> light tree (regression case)');

# --- scenario 2: adding gtk-dark.css makes the theme dark --------------------
_write_file("$theme_css_dir/gtk-dark.css", "/* dark variant test theme */\n");

%info = PACCompat::get_cached_theme_info(1);
is($info{dark_capable}, 1, 'theme with gtk-dark.css is dark capable');
is(_tree_decision(%info), 1, 'dark desktop + capable theme -> dark tree');
ok(PACCompat::_applyTreeTheme($tree), 'tree theme applied (dark-capable theme)');

# --- scenario 3: explicit :dark variant wins without any files ---------------
$ENV{GTK_THEME} = 'Adwaita:dark';

%info = PACCompat::get_cached_theme_info(1);
is($info{dark_capable}, 1, 'explicit :dark variant is capable without files');
is(_tree_decision(%info), 1, 'GTK_THEME=Adwaita:dark -> dark tree regardless of files');

done_testing();
