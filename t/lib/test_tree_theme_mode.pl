#!/usr/bin/env perl
#
# Unit tests for PACCompat::tree_dark_decision() - the pure dark/light
# decision behind the connection tree CSS provider.  No GTK/display needed.
#
# Usage:
#   perl t/lib/test_tree_theme_mode.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;

eval { require PACCompat; 1 } or plan skip_all => "PACCompat not loadable: $@";

my $decide = \&PACCompat::tree_dark_decision;

# Regression case for the reported bug: dark KDE desktop with a plain
# Adwaita/Breeze GTK theme name and an explicit dark preference must give a
# dark tree (the old KDE heuristic forced light whenever the name lacked
# "dark").
is($decide->(de => 'kde', name => 'Adwaita', prefer_dark => 1), 1,
   'KDE + plain theme name + prefer_dark=1 -> dark');
is($decide->(de => 'kde', name => 'Breeze', prefer_dark => 0), 0,
   'KDE + plain theme name + prefer_dark=0 -> light (conservative)');
is($decide->(de => 'kde', name => 'Breeze'), 0,
   'KDE + plain theme name + no preference -> light (conservative)');
is($decide->(de => 'kde', name => 'BreezeDark', prefer_dark => 0), 1,
   'KDE + dark theme name -> dark regardless of preference');
is($decide->(de => 'kde', name => 'Adwaita', prefer_dark => 1, appimage => 1), 0,
   'AppImage stays conservative: prefer_dark ignored, plain name -> light');
is($decide->(de => 'kde', name => 'BreezeDark', appimage => 1), 1,
   'AppImage + explicit dark name -> dark');

# Explicit application theme mode overrides everything but the force flags
is($decide->(mode => 'dark', de => 'kde', name => 'Adwaita', prefer_dark => 0), 1,
   'mode=dark overrides the KDE conservative rule');
is($decide->(mode => 'light', de => 'kde', name => 'BreezeDark'), 0,
   'mode=light overrides a dark system theme');
is($decide->(mode => 'dark', gtk_env => 'light'), 1,
   'mode beats GTK_THEME env');
is($decide->(force => 1, mode => 'light'), 1,
   'force=1 beats mode');
is($decide->(force => 0, mode => 'dark'), 0,
   'force=0 beats mode');

# GTK_THEME env when no mode is set
is($decide->(de => 'gnome', name => 'Adwaita', gtk_env => 'Adwaita-dark'), 1,
   'GTK_THEME with dark wins');
is($decide->(de => 'gnome', name => 'Adwaita', gtk_env => 'Adwaita'), 0,
   'GTK_THEME without dark/light hint falls through to auto');

# Auto detection fallback
is($decide->(de => 'gnome', name => 'Adwaita', is_dark => 1), 1,
   'auto is_dark=1 -> dark');
is($decide->(de => 'gnome', name => 'Adwaita', is_dark => 0), 0,
   'auto is_dark=0 -> light');
is($decide->(de => '', name => '', is_dark => 1), 1,
   'no DE info -> auto decision');

# --- dark_capable contract (follow-system theme fix) -----------------------
# dark_capable says whether the active GTK theme can actually render dark
# (ships gtk-dark.css).  When the caller passes it, the decision must agree
# with what GTK can draw, not with what the desktop merely wants.

# Regression case for the reported bug: dark KDE desktop, plain theme name,
# explicit dark preference, but the GTK theme has NO dark variant -> light.
is($decide->(de => 'kde', name => 'Adwaita', prefer_dark => 1, dark_capable => 0), 0,
   'KDE + prefer_dark=1 + theme without dark variant -> light (bug regression)');
is($decide->(de => 'kde', name => 'Adwaita', prefer_dark => 1, dark_capable => 1), 1,
   'KDE + prefer_dark=1 + capable theme -> dark');
is($decide->(de => 'kde', name => 'Adwaita', prefer_dark => 0, dark_capable => 1), 0,
   'KDE + no preference + capable theme -> light');
is($decide->(de => 'kde', name => 'Adwaita', is_dark => 1, prefer_dark => 0, dark_capable => 1), 1,
   'KDE + color-scheme dark (is_dark) + capable theme -> dark');

# Same gate on GNOME: color-scheme dark alone must not darken an incapable theme.
is($decide->(de => 'gnome', name => 'Adwaita', is_dark => 1, dark_capable => 0), 0,
   'GNOME + is_dark=1 + theme without dark variant -> light');
is($decide->(de => 'gnome', name => 'Adwaita', is_dark => 1, dark_capable => 1), 1,
   'GNOME + is_dark=1 + capable theme -> dark');

# GTK_THEME hint still beats the capability gate in both directions.
is($decide->(gtk_env => 'gnome-professional-40.1', prefer_dark => 1, dark_capable => 0), 0,
   'ALT case: plain GTK_THEME + prefer_dark + incapable theme -> light');
is($decide->(gtk_env => 'Adwaita-dark', dark_capable => 0), 1,
   'explicit dark GTK_THEME beats dark_capable=0');
is($decide->(gtk_env => 'Adwaita:light', dark_capable => 1), 0,
   'explicit light GTK_THEME beats dark_capable=1');

# AppImage rule unchanged inside the dark_capable contract.
is($decide->(appimage => 1, prefer_dark => 1, is_dark => 1, dark_capable => 1, name => 'Adwaita'), 0,
   'AppImage + capable theme + preferences -> light (unchanged rule)');

# mode/force still sit above the capability gate.
is($decide->(mode => 'dark', dark_capable => 0), 1,
   'mode=dark beats dark_capable=0');
is($decide->(mode => 'light', dark_capable => 1), 0,
   'mode=light beats dark_capable=1');
is($decide->(force => 1, dark_capable => 0), 1,
   'force=1 beats dark_capable=0');

# Without dark_capable the legacy behaviour is untouched (covered by the
# cases above); an explicit undef must behave like "not passed".
is($decide->(de => 'kde', name => 'Adwaita', prefer_dark => 1, dark_capable => undef), 1,
   'dark_capable=undef falls back to the legacy KDE rule');

done_testing();
