#!/usr/bin/perl
#
# Favourite connections menu must not warn for connections at the tree root.
# '__PAC__ROOT__' has no 'name', so naively prefixing a favourite with its
# parent name produced "Use of uninitialized value in concatenation" and a
# bogus " : " prefix (seen when opening the terminal context menu to copy).

use strict;
use warnings;
use FindBin qw($Bin);
use File::Spec;

use Test::More;

if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACUtils initializes Gtk3)';
}
unshift @INC, map { File::Spec->catdir($Bin, '..', '..', $_) } qw(lib lib/ex lib/method);
use File::Temp ();
$ENV{ASBRU_CFG} ||= File::Temp::tempdir('asbrux-unittest-XXXX', TMPDIR => 1, CLEANUP => 1);
require PACUtils;

my $cfg = {
    environments => {
        '__PAC__ROOT__' => { children => {} },
        'group-1' => {
            name      => 'Group',
            _is_group => 1,
            parent    => '__PAC__ROOT__',
        },
        'fav-root' => {
            name      => 'Root favourite',
            favourite => 1,
            parent    => '__PAC__ROOT__',
            method    => 'SSH',
        },
        'fav-group' => {
            name      => 'Grouped favourite',
            favourite => 1,
            parent    => 'group-1',
            method    => 'SSH',
        },
        'fav-orphan' => {
            name      => 'Orphan favourite',
            favourite => 1,
            parent    => 'missing-group',
            method    => 'SSH',
        },
        'not-fav' => {
            name      => 'Plain connection',
            favourite => 0,
            parent    => '__PAC__ROOT__',
            method    => 'SSH',
        },
    },
};

local $PACMain::FUNCS{_MAIN}{_CFG} = $cfg;

my @warnings;
my $favourites;
{
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    $favourites = PACUtils::_menuFavouriteConnections();
}

is_deeply(\@warnings, [], 'no warnings while building the favourites menu');
is(scalar @$favourites, 3, 'only favourite connections are listed');

my %labels = map { $_->{label} => 1 } @$favourites;
ok($labels{'Root favourite'}, 'root favourite has no group prefix');
ok($labels{'Group : Grouped favourite'}, 'grouped favourite keeps the group prefix');
ok($labels{'Orphan favourite'}, 'orphaned parent does not produce a prefix');
ok(!exists $labels{' : Root favourite'}, 'no bogus " : " prefix');

done_testing();
