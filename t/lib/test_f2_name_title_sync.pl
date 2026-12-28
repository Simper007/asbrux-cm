#!/usr/bin/env perl
###############################################################################
# F2: unify connection name/title into a single value.
#
# Covers:
#   - _cfgSanityCheck title fallback (undef OR '' -> name, non-empty kept,
#     KPX title regexp built from the fallback, __PAC_SHELL__ untouched,
#     groups stay name-only)
#   - _syncAutoDescription (auto-generated descriptions follow renames,
#     user-written ones are never touched)
#   - source-wiring guards for the refactor (single-value dialog, both-key
#     writes, removal of the dead 'append group name' setting)
#
# Headless: no Gtk3 initialization, no real dialogs.
###############################################################################

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use PACUtils;

my $ROOT = "$RealBin/../..";

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or die "cannot open $path: $!";
    local $/;
    my $content = <$fh>;
    close $fh;
    return $content;
}

###############################################################################
# _cfgSanityCheck: name/title single value
###############################################################################

subtest 'sanity: undef title falls back to name' => sub {
    my $cfg = { defaults => {}, environments => { u1 => { name => 'webserver' } } };
    PACUtils::_cfgSanityCheck($cfg);
    is($cfg->{environments}{u1}{title}, 'webserver', 'undef title -> name');
};

subtest 'sanity: empty title falls back to name' => sub {
    my $cfg = { defaults => {}, environments => { u1 => { name => 'webserver', title => '' } } };
    PACUtils::_cfgSanityCheck($cfg);
    is($cfg->{environments}{u1}{title}, 'webserver', "'' title -> name");
};

subtest 'sanity: divergent non-empty title is kept' => sub {
    # Convergence of a legacy divergent title happens on the next card save,
    # not on load: sanity must not clobber it.
    my $cfg = { defaults => {}, environments => { u1 => { name => 'webserver', title => 'LegacyTitle' } } };
    PACUtils::_cfgSanityCheck($cfg);
    is($cfg->{environments}{u1}{title}, 'LegacyTitle', 'non-empty title kept');
};

subtest 'sanity: KPX title regexp uses the fallback title' => sub {
    my $cfg = { defaults => {}, environments => { u1 => { name => 'db01' } } };
    PACUtils::_cfgSanityCheck($cfg);
    is($cfg->{environments}{u1}{'KPX title regexp'}, '.*db01.*',
        'KPX regexp built from name-backed title');
};

subtest 'sanity: __PAC_SHELL__ keeps its fixed identity' => sub {
    my $cfg = { defaults => {}, environments => {} };
    PACUtils::_cfgSanityCheck($cfg);
    is($cfg->{environments}{__PAC_SHELL__}{name},  'PACShell', 'PAC_SHELL name');
    is($cfg->{environments}{__PAC_SHELL__}{title}, 'Local',    'PAC_SHELL title untouched');
};

subtest 'sanity: groups stay name-only' => sub {
    my $cfg = { defaults => {}, environments => {
        g1 => { _is_group => 1, name => 'Servers', parent => '__PAC__ROOT__', children => [] },
    } };
    PACUtils::_cfgSanityCheck($cfg);
    ok(!exists $cfg->{environments}{g1}{title}, 'group has no title key');
    is($cfg->{environments}{g1}{name}, 'Servers', 'group name kept');
};

###############################################################################
# _syncAutoDescription
###############################################################################

subtest 'sync: auto connection description follows the rename' => sub {
    my $cfg = { environments => { u1 => {
        name => 'newname', description => "Connection with 'oldname'",
    } } };
    PACUtils::_syncAutoDescription($cfg, 'u1', 'oldname');
    is($cfg->{environments}{u1}{description}, "Connection with 'newname'",
        'auto description updated to the new name');
};

subtest 'sync: user-written description is never touched' => sub {
    my $cfg = { environments => { u1 => {
        name => 'newname', description => 'my own notes about this host',
    } } };
    PACUtils::_syncAutoDescription($cfg, 'u1', 'oldname');
    is($cfg->{environments}{u1}{description}, 'my own notes about this host',
        'manual description unchanged');
};

subtest 'sync: group auto description follows the rename' => sub {
    my $cfg = { environments => { g1 => {
        _is_group => 1, name => 'NewGroup', description => "Connection group 'OldGroup'",
    } } };
    PACUtils::_syncAutoDescription($cfg, 'g1', 'OldGroup');
    is($cfg->{environments}{g1}{description}, "Connection group 'NewGroup'",
        'group auto description updated');
};

subtest 'sync: group-form description on a connection is left alone' => sub {
    my $cfg = { environments => { u1 => {
        name => 'newname', description => "Connection group 'oldname'",
    } } };
    PACUtils::_syncAutoDescription($cfg, 'u1', 'oldname');
    is($cfg->{environments}{u1}{description}, "Connection group 'oldname'",
        'non-group keeps foreign auto-form untouched');
};

subtest 'sync: returns 1 and tolerates missing description' => sub {
    my $cfg = { environments => { u1 => { name => 'newname' } } };
    is(PACUtils::_syncAutoDescription($cfg, 'u1', 'oldname'), 1, 'returns 1');
    ok(!exists $cfg->{environments}{u1}{description}, 'no description invented');
};

###############################################################################
# Source-wiring guards (the refactor must stay in place)
###############################################################################

subtest 'wiring: _wAddRenameNode is single-value' => sub {
    my $src = slurp("$ROOT/lib/PACUtils.pm");
    like($src, qr/sub _wAddRenameNode/, 'sub present');
    like($src, qr/_t\('Enter new TITLE '\)/, 'asks for the TITLE once');
    unlike($src, qr/_t\('Enter new NAME '\)/, 'old NAME label gone');
    like($src, qr/return \$new_value;/, 'returns a single scalar');
    like($src, qr/^\s*_syncAutoDescription$/m, 'helper exported via @EXPORT');
};

subtest 'wiring: PACMain callers use one scalar' => sub {
    my $src = slurp("$ROOT/lib/PACMain.pm");
    unlike($src, qr/my \(\$new_name, \$new_title\)/, 'no two-value destructure (rename)');
    unlike($src, qr/my \(\$new_conn, \$new_title\)/, 'no two-value destructure (add)');
    like($src, qr/\$new_name = _wAddRenameNode\('rename'/, 'rename: scalar assignment');
    like($src, qr/my \$new_conn = _wAddRenameNode\('add'/, 'add: scalar assignment');
    like($src, qr/_syncAutoDescription\(\$\$self\{_CFG\}, \$node_uuid, \$old_name\)/,
        'rename syncs auto-description via helper');
    like($src, qr/if \(!\$\$self\{_CFG\}\{'environments'\}\{\$uuid\}\{'_is_group'\}\) \{\s*\n\s*my \$src_title/,
        'dup: title written only for non-groups (groups stay name-only)');
};

subtest 'wiring: PACEdit card writes both keys' => sub {
    my $src = slurp("$ROOT/lib/PACEdit.pm");
    like($src, qr/\$\$self\{_CFG\}\{'environments'\}\{\$uuid\}\{'name'\} = \$card_title;/,
        'card save writes name');
    like($src, qr/\$\$self\{_CFG\}\{'environments'\}\{\$uuid\}\{'title'\} = \$card_title;/,
        'card save writes title');
    like($src, qr/_syncAutoDescription\(\$\$self\{_CFG\}, \$uuid, \$old_name\)/,
        'card save syncs auto-description');
    like($src, qr/if \(\$renamed\)/, 'card save refreshes tree/tray on rename');
};

subtest 'wiring: dead append-group-name setting removed everywhere' => sub {
    for my $rel (qw(lib/PACConfig.pm res/asbru.glade po/ru.po po/it.po po/asbru-cm.pot)) {
        unlike(slurp("$ROOT/$rel"), qr/cbCfgAutoAppendGroupName|append group name/i,
            "$rel clean of the dead setting");
    }
    my $ru = slurp("$ROOT/po/ru.po");
    unlike($ru, qr/msgid "Enter new NAME "/, 'ru.po: stale NAME msgid removed');
    like($ru,   qr/msgid "Enter new TITLE "/, 'ru.po: TITLE msgid kept');
};

done_testing();
