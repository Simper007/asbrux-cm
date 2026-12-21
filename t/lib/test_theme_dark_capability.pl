#!/usr/bin/env perl
#
# Unit tests for PACCompat::theme_supports_dark_variant() - the pure
# "can this GTK theme draw dark?" check behind the follow-system theme
# fix.  No GTK/display needed; theme directories come from File::Temp.
#
# Usage:
#   perl t/lib/test_theme_dark_capability.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;

eval { require PACCompat; 1 } or plan skip_all => "PACCompat not loadable: $@";

my $supports = \&PACCompat::theme_supports_dark_variant;

# Create a fresh temp root and write one file inside it, creating parent
# dirs as needed.  Returns the absolute path of the written file.
sub write_in_root {
    my ($root, @rel) = @_;
    my $path = File::Spec->catfile($root, @rel);
    my ($vol, $dir, $file) = File::Spec->splitpath($path);
    make_path($dir);
    open(my $fh, '>', $path) or die "cannot write $path: $!";
    print $fh "/* test theme */\n";
    close($fh) or die "cannot close $path: $!";
    return $path;
}

sub fresh_root {
    return tempdir(CLEANUP => 1);
}

# --- explicit GTK_THEME variants -------------------------------------------

is($supports->(name => 'Adwaita', gtk_env => 'Adwaita:dark', dirs => []), 1,
   'GTK_THEME Adwaita:dark -> dark');
is($supports->(name => 'Adwaita', gtk_env => 'Adwaita:light', dirs => []), 0,
   'GTK_THEME Adwaita:light -> light');

# --- dark/light markers in the theme name -----------------------------------

is($supports->(name => 'BreezeDark', dirs => []), 1,
   'name BreezeDark without any files -> dark');
is($supports->(name => 'Adwaita-light', dirs => []), 0,
   'name Adwaita-light -> light');

# --- gtk-dark.css presence ---------------------------------------------------

my $root = fresh_root();
write_in_root($root, 'DarkTheme', 'gtk-3.0', 'gtk.css');
write_in_root($root, 'DarkTheme', 'gtk-3.0', 'gtk-dark.css');
is($supports->(name => 'DarkTheme', dirs => [$root]), 1,
   'theme dir with gtk.css + gtk-dark.css -> dark');

$root = fresh_root();
write_in_root($root, 'LightTheme', 'gtk-3.0', 'gtk.css');
is($supports->(name => 'LightTheme', dirs => [$root]), 0,
   'theme dir with only gtk.css -> light');

# First version dir that ships gtk.css decides: gtk-3.20 beats gtk-3.0.
$root = fresh_root();
write_in_root($root, 'MixedTheme', 'gtk-3.20', 'gtk.css');
write_in_root($root, 'MixedTheme', 'gtk-3.0', 'gtk.css');
write_in_root($root, 'MixedTheme', 'gtk-3.0', 'gtk-dark.css');
is($supports->(name => 'MixedTheme', dirs => [$root]), 0,
   'gtk-3.20/gtk.css without dark beats gtk-3.0/gtk-dark.css -> light');

# Newest version dir with dark wins when an older one has none.
$root = fresh_root();
write_in_root($root, 'NewTheme', 'gtk-3.0', 'gtk.css');
write_in_root($root, 'NewTheme', 'gtk-3.22', 'gtk.css');
write_in_root($root, 'NewTheme', 'gtk-3.22', 'gtk-dark.css');
is($supports->(name => 'NewTheme', dirs => [$root]), 1,
   'gtk-3.22/gtk.css + gtk-dark.css wins over gtk-3.0 -> dark');

# --- theme not found ----------------------------------------------------------

$root = fresh_root();
is($supports->(name => 'NoSuchTheme', dirs => [$root]), 0,
   'unknown theme name -> light (conservative)');

# Theme dir exists but ships no gtk.css at all.
$root = fresh_root();
make_path(File::Spec->catdir($root, 'EmptyTheme', 'gtk-3.0'));
is($supports->(name => 'EmptyTheme', dirs => [$root]), 0,
   'theme dir without gtk.css -> light (conservative)');

# --- the reported ALT case -----------------------------------------------------

$root = fresh_root();
write_in_root($root, 'gnome-professional-40.1', 'gtk-3.0', 'gtk.css');
is($supports->(name => 'Default', gtk_env => 'gnome-professional-40.1', dirs => [$root]), 0,
   'ALT case: GTK_THEME=gnome-professional-40.1 without gtk-dark.css -> light');

# GTK_THEME overrides the detected name entirely.
$root = fresh_root();
write_in_root($root, 'PlainTheme', 'gtk-3.0', 'gtk.css');
is($supports->(name => 'FooDark', gtk_env => 'PlainTheme', dirs => [$root]), 0,
   'GTK_THEME overrides a dark-looking detected name');

# --- first search dir wins ------------------------------------------------------

my $root_a = fresh_root();
my $root_b = fresh_root();
write_in_root($root_a, 'MultiTheme', 'gtk-3.0', 'gtk.css');
write_in_root($root_b, 'MultiTheme', 'gtk-3.0', 'gtk.css');
write_in_root($root_b, 'MultiTheme', 'gtk-3.0', 'gtk-dark.css');
is($supports->(name => 'MultiTheme', dirs => [$root_a, $root_b]), 0,
   'first theme dir without dark wins over later dir with dark');

# --- invalid names ---------------------------------------------------------------

my @bad = (
    ['../foo',        'parent traversal'],
    ['Foo:bar:baz',   'two colons'],
    ['',              'empty name'],
    ['foo/bar',       'slash in name'],
    ['.hidden',       'leading dot'],
    ['a\\b',          'backslash in name'],
    ['x' x 129,       'name too long'],
    ["nul\0name",     'NUL byte in name'],
);
for my $case (@bad) {
    my ($bad_name, $label) = @$case;
    my ($capable, $reason) = $supports->(name => $bad_name, dirs => [fresh_root()]);
    is($capable, 0, "invalid name ($label) -> light");
    is($reason, 'invalid-name', "invalid name ($label) -> reason invalid-name");
}

# An unsafe variant part is rejected too (no path is built from it).
my ($cap, $reason) = $supports->(name => 'Adwaita:../evil', dirs => []);
is($cap, 0, 'unsafe variant -> light');
is($reason, 'invalid-name', 'unsafe variant -> reason invalid-name');

# --- list context reasons ----------------------------------------------------------

$root = fresh_root();
write_in_root($root, 'ReasonTheme', 'gtk-3.0', 'gtk.css');
write_in_root($root, 'ReasonTheme', 'gtk-3.0', 'gtk-dark.css');
my @r = $supports->(name => 'ReasonTheme', dirs => [$root]);
is(scalar(@r), 2, 'list context returns (capable, reason)');
is($r[0], 1, 'list context capable');
is($r[1], 'gtk-dark.css', 'list context reason gtk-dark.css');

# Empty dirs list never finds anything.
is($supports->(name => 'Anything', dirs => []), 0,
   'empty dirs -> light');

# Default search path (no dirs arg): read-only -d/-f checks, must not die
# and must return a plain 0/1 regardless of what the host ships.
my $default = $supports->(name => 'Adwaita');
ok(defined $default && ($default == 0 || $default == 1),
   'default search dirs return 0/1 without crashing');

done_testing();