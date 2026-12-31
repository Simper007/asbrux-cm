#!/usr/bin/env perl
###############################################################################
# C14: headless placement test for PACImport::place_import - the Gtk-free
# record-placement helper extracted from PACConfig::_doImport.  PACConfig
# pulls Gtk3 '-init' at compile time, so before C14 the placement rules were
# verifiable only by source-pattern pins (see the F6 wiring NOTE); this test
# verifies the behaviour functionally instead.
#
# Covers:
#   - the shared-folder contract: two records with one folder_path land in
#     the SAME parent group and the folder is created exactly once;
#   - prefix-cache re-parenting: a deeper chain reuses the shared prefix and
#     the deeper record still lands at the right level (the F6 regression the
#     old cache-hit pin guarded);
#   - record key layout: group records (groupAddBtn shape) and connection
#     records (connAddBtn + _cfgSanityCheck defaults shape), F2 name==title,
#     pass never imported, flat proxy keys vs use proxy=0;
#   - sibling-unique names via resolve_group_name (container, folder levels,
#     connections; in-batch records count as taken);
#   - nodes list: creation order, container first, every node's parent was
#     created before it (the tree side adds the nodes in this order);
#   - uuid_gen injection and the default Data::UUID path, custom description
#     callbacks vs the untranslated defaults.
#
# Headless: no Gtk3, no display, no real programs.
###############################################################################

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use PACImport qw(place_import);
binmode STDOUT, ':utf8';

# Deterministic UUIDs so the expected parents can be spelled out.
{
    package FakeUUID;
    sub new { my $c = shift; return bless { n => 0 }, $c }
    sub create_str { my $s = shift; return sprintf('TESTUUID%04d', ++$s->{n}) }
}

sub fresh_cfg { return { environments => {} } }

sub is_group { my ($e) = @_; return ($e->{'_is_group'} // 0) == 1 }

# A placement record (group or connection).  The root parent gets an
# autovivified child-list stub (environments{__PAC__ROOT__}{children}), exactly
# like the pre-C14 _addImportGroup did - it is not a record and must not pollute
# the helpers below.
sub is_env_record { my ($e) = @_; return (ref $e) eq 'HASH' && exists $e->{'name'} }

# name => [ uuids ] over the group records
sub groups_by_name {
    my ($cfg) = @_;
    my %g;
    for my $uuid (keys %{ $cfg->{'environments'} }) {
        my $e = $cfg->{'environments'}{$uuid};
        next unless is_env_record($e) && is_group($e);
        push @{ $g{ $e->{'name'} } }, $uuid;
    }
    return \%g;
}

sub conns_by_ip {
    my ($cfg) = @_;
    my %c;
    for my $uuid (keys %{ $cfg->{'environments'} }) {
        my $e = $cfg->{'environments'}{$uuid};
        next unless is_env_record($e) && !is_group($e);
        $c{ $e->{'ip'} } = $uuid;
    }
    return \%c;
}

###############################################################################
# The shared-folder contract (the plan's C14 behaviour test)
###############################################################################
subtest 'shared folder_path -> same parent, folder created once' => sub {
    my $cfg = fresh_cfg();
    my $sessions = [
        { name => 'host1', host => '10.0.0.1', port => 22, method => 'ssh',
          folder_path => ['Prod', 'Web'] },
        { name => 'host2', host => '10.0.0.2', port => 22, method => 'ssh',
          folder_path => ['Prod', 'Web'] },
    ];
    my $r = place_import($cfg, $sessions, '__PAC__ROOT__', 'Imported from SuperPutty',
        uuid_gen => FakeUUID->new());

    is($r->{'added'}, 2, 'both records are added');
    my $envs = $cfg->{'environments'};
    is(scalar(grep { is_env_record($envs->{$_}) } keys %$envs), 5,
        'container + 2 folder levels + 2 connections, nothing else');

    my $gb = groups_by_name($cfg);
    is(scalar @{ $gb->{'Prod'} // [] }, 1, 'the Prod folder is created exactly once');
    is(scalar @{ $gb->{'Web'} // [] }, 1, 'the Web folder is created exactly once');
    my ($prod) = @{ $gb->{'Prod'} };
    my ($web)  = @{ $gb->{'Web'} };
    ok(defined $prod && defined $web, 'both folder groups exist');
    is($envs->{$web}{'parent'}, $prod, 'Web sits under Prod');
    is($envs->{$prod}{'parent'}, $r->{'container_uuid'}, 'Prod sits under the container');
    is($envs->{ $r->{'container_uuid'} }{'parent'}, '__PAC__ROOT__',
        'the container sits at the root');

    my $cb = conns_by_ip($cfg);
    is($envs->{ $cb->{'10.0.0.1'} }{'parent'}, $web, 'host1 lands in Web');
    is($envs->{ $cb->{'10.0.0.2'} }{'parent'}, $web, 'host2 lands in the SAME Web');
    is($envs->{$web}{'children'}{ $cb->{'10.0.0.1'} }, 1, 'host1 registered in Web children');
    is($envs->{$web}{'children'}{ $cb->{'10.0.0.2'} }, 1, 'host2 registered in Web children');
};

subtest 'prefix cache re-parents a deeper chain (F6 regression)' => sub {
    my $cfg = fresh_cfg();
    my $sessions = [
        { name => 'shallow', host => 'h1', port => 22, method => 'ssh', folder_path => ['Prod'] },
        { name => 'deep',    host => 'h2', port => 22, method => 'ssh', folder_path => ['Prod', 'Web', 'EU'] },
    ];
    my $r = place_import($cfg, $sessions, '__PAC__ROOT__', 'Imported',
        uuid_gen => FakeUUID->new());
    my $envs = $cfg->{'environments'};
    my $gb = groups_by_name($cfg);
    is(scalar @{ $gb->{'Prod'} // [] }, 1, 'Prod created once across both records');
    my ($prod) = @{ $gb->{'Prod'} };
    is(scalar @{ $gb->{'Web'} // [] }, 1, 'Web created once');
    my ($web) = @{ $gb->{'Web'} };
    is($envs->{$web}{'parent'}, $prod, 'Web under the SHARED Prod (not a second Prod)');
    my ($eu) = @{ $gb->{'EU'} // [] };
    is($envs->{$eu}{'parent'}, $web, 'EU under Web');
    my $cb = conns_by_ip($cfg);
    is($envs->{ $cb->{'h1'} }{'parent'}, $prod, 'the shallow record stays at Prod');
    is($envs->{ $cb->{'h2'} }{'parent'}, $eu, 'the deep record lands at EU, not at the container');
};

subtest 'no folder_path -> the record lands in the container' => sub {
    my $cfg = fresh_cfg();
    my $r = place_import($cfg,
        [ { name => 'rootless', host => 'h1', port => 22, method => 'ssh' } ],
        '__PAC__ROOT__', 'Imported', uuid_gen => FakeUUID->new());
    my $envs = $cfg->{'environments'};
    my $cb = conns_by_ip($cfg);
    is($envs->{ $cb->{'h1'} }{'parent'}, $r->{'container_uuid'}, 'undef folder_path -> container');
};

###############################################################################
# Record key layout (the shapes _doImport used to write inline)
###############################################################################
subtest 'group and connection record layout' => sub {
    my $cfg = fresh_cfg();
    my $r = place_import($cfg,
        [ { name => 'host1', host => '10.0.0.1', port => 2222, method => 'ssh',
            user => 'alice', folder_path => ['F'] } ],
        '__PAC__ROOT__', 'Imported from Putty', uuid_gen => FakeUUID->new());
    my $envs = $cfg->{'environments'};
    my $gb = groups_by_name($cfg);
    my ($fuuid) = @{ $gb->{'F'} };
    my ($g) = grep { is_group($envs->{$_}) && $envs->{$_}{'name'} eq 'Imported from Putty' } keys %$envs;
    ok(defined $g, 'the container record exists');

    # Group shape (groupAddBtn): every key, plus the parent child list.
    for my $pair ([ $g, 'container' ], [ $fuuid, 'folder group' ]) {
        my ($uuid, $label) = @$pair;
        my $e = $envs->{$uuid};
        is($e->{'_is_group'}, 1, "$label: marked _is_group");
        is($e->{'uuid'}, $uuid, "$label: uuid key matches");
        ok(exists $e->{'name'}, "$label: has name");
        ok(defined $e->{'description'}, "$label: has description");
        ok(exists $e->{'parent'}, "$label: has parent");
        is_deeply($e->{'screenshots'}, [], "$label: empty screenshots");
        # children starts empty and accumulates as children are registered
        # (the exact empty-at-creation shape is pinned by the contract-guard
        # subtest below via a containerless placement).
        ok(exists $e->{'children'} && (ref $e->{'children'}) eq 'HASH',
            "$label: children hash exists");
    }
    is($envs->{$g}{'description'}, "Connection group 'Imported from Putty'",
        'default group description is the untranslated auto text');
    is($envs->{ $envs->{$g}{'parent'} }{'children'}{$g}, 1, 'the container is registered at the root');
    is($envs->{$fuuid}{'parent'}, $g, 'the folder group sits under the container');
    is($envs->{$g}{'children'}{$fuuid}, 1, 'the folder group is registered in the container children');

    # Connection shape (connAddBtn + defaults): F2 name==title, no secrets.
    my $cb = conns_by_ip($cfg);
    my $c = $envs->{ $cb->{'10.0.0.1'} };
    is($c->{'_is_group'}, 0, 'connection: _is_group off');
    is($c->{'name'}, 'host1', 'connection: name');
    is($c->{'title'}, 'host1', 'F2: title equals the name');
    is($c->{'description'}, "Connection with 'host1'", 'default connection description');
    is($c->{'method'}, 'ssh', 'connection: method');
    is($c->{'port'}, 2222, 'connection: port');
    is($c->{'user'}, 'alice', 'connection: user');
    is($c->{'pass'}, '', 'connection: pass never imported');
    is_deeply($c->{'screenshots'}, [], 'connection: empty screenshots');
    is($c->{'use proxy'}, 0, 'connection without proxy: use proxy off');
    is($envs->{ $c->{'parent'} }{'children'}{ $cb->{'10.0.0.1'} }, 1,
        'the connection is registered in its parent children');
};

subtest 'proxy record: flat keys, values defaulted to empty string' => sub {
    my $cfg = fresh_cfg();
    place_import($cfg,
        [ { name => 'p', host => 'h', port => 22, method => 'ssh',
            proxy => { ip => '10.9.9.9', port => 8080, user => 'pu', pass => 'pp' } } ],
        '__PAC__ROOT__', 'Imported', uuid_gen => FakeUUID->new());
    my $envs = $cfg->{'environments'};
    my ($c) = grep { is_env_record($envs->{$_}) && !is_group($envs->{$_}) } keys %$envs;
    is($envs->{$c}{'use proxy'}, 1, 'use proxy on');
    is($envs->{$c}{'proxy ip'}, '10.9.9.9', 'flat proxy ip');
    is($envs->{$c}{'proxy port'}, 8080, 'flat proxy port');
    is($envs->{$c}{'proxy user'}, 'pu', 'flat proxy user');
    is($envs->{$c}{'proxy pass'}, 'pp', 'flat proxy pass (plaintext, OQ-5)');

    # Missing proxy fields fall back to '' (same as the pre-C14 code).
    my $cfg2 = fresh_cfg();
    place_import($cfg2,
        [ { name => 'q', host => 'h', port => 22, method => 'ssh', proxy => { ip => 'x' } } ],
        '__PAC__ROOT__', 'Imported', uuid_gen => FakeUUID->new());
    my $e2 = $cfg2->{'environments'};
    my ($c2) = grep { is_env_record($e2->{$_}) && !is_group($e2->{$_}) } keys %$e2;
    is($e2->{$c2}{'proxy port'}, '', 'missing proxy port -> empty string');
    is($e2->{$c2}{'proxy pass'}, '', 'missing proxy pass -> empty string');
};

subtest 'missing user/host default to empty string' => sub {
    my $cfg = fresh_cfg();
    place_import($cfg, [ { name => 'bare', port => 22, method => 'telnet' } ],
        '__PAC__ROOT__', 'Imported', uuid_gen => FakeUUID->new());
    my $envs = $cfg->{'environments'};
    my ($c) = grep { is_env_record($envs->{$_}) && !is_group($envs->{$_}) } keys %$envs;
    is($envs->{$c}{'user'}, '', 'user defaults to empty');
    is($envs->{$c}{'ip'}, '', 'ip defaults to empty');
};

###############################################################################
# Sibling-unique naming (resolve_group_name integration)
###############################################################################
subtest 'names are sibling-unique, in-batch records count as taken' => sub {
    my $cfg = fresh_cfg();
    # A pre-existing sibling with the container name.
    $cfg->{'environments'}{'OLDGROUP'} = {
        _is_group => 1, name => 'Imported', parent => '__PAC__ROOT__',
    };
    my $r = place_import($cfg,
        [ { name => 'dup', host => 'h1', port => 22, method => 'ssh', folder_path => ['F'] },
          { name => 'dup', host => 'h2', port => 22, method => 'ssh', folder_path => ['F'] } ],
        '__PAC__ROOT__', 'Imported', uuid_gen => FakeUUID->new());
    is($r->{'container_name'}, 'Imported (1)',
        'the container avoids the pre-existing sibling name');
    my $envs = $cfg->{'environments'};
    my $gb = groups_by_name($cfg);
    is(scalar @{ $gb->{'F'} // [] }, 1, 'the shared folder F is created once');
    my ($fuuid) = @{ $gb->{'F'} };
    my @names = sort map { $envs->{$_}{'name'} }
                  grep { is_env_record($envs->{$_}) && !is_group($envs->{$_})
                         && ( $envs->{$_}{'parent'} // '' ) eq $fuuid } keys %$envs;
    is_deeply(\@names, ['dup', 'dup (1)'],
        'two same-name records under one parent get the (1) suffix');
};

###############################################################################
# The nodes list (the tree side contract)
###############################################################################
subtest 'nodes: creation order, container first, parents always precede' => sub {
    my $cfg = fresh_cfg();
    my $sessions = [
        { name => 'a', host => 'h1', port => 22, method => 'ssh', folder_path => ['F1', 'F2'] },
        { name => 'b', host => 'h2', port => 22, method => 'rdp', folder_path => ['F1'] },
    ];
    my $r = place_import($cfg, $sessions, '__PAC__ROOT__', 'Imported',
        uuid_gen => FakeUUID->new());
    my $nodes = $r->{'nodes'};
    ok(scalar @$nodes >= 5, 'every record has a node');
    is($nodes->[0]{'kind'}, 'group', 'the first node is the container group');
    is($nodes->[0]{'uuid'}, $r->{'container_uuid'}, 'the first node is the container');
    is($nodes->[0]{'parent'}, '__PAC__ROOT__', 'the container node points at the root');

    # Every node's parent was created before it (or is the passed parent).
    my %seen;
    for my $node (@$nodes) {
        $seen{ $node->{'uuid'} } = 1;
        ok($seen{ $node->{'parent'} } || $node->{'parent'} eq '__PAC__ROOT__',
            'node ' . $node->{'kind'} . " '" . ($node->{'name'} // '') . "' has a preceding parent");
    }
    # Creation order: folder groups precede the connection that uses them.
    my %idx;
    $idx{ $nodes->[$_]{ 'uuid' } } = $_ for 0 .. $#$nodes;
    my $envs = $cfg->{'environments'};
    my $cb = conns_by_ip($cfg);
    my $a = $envs->{ $cb->{'h1'} };
    ok($idx{ $a->{'parent'} } < $idx{ $cb->{'h1'} },
        'a connection node comes after its parent group node');
    # Connection nodes carry the method for the icon lookup.
    my @conn_nodes = grep { $_->{'kind'} eq 'connection' } @$nodes;
    is(scalar @conn_nodes, 2, 'two connection nodes');
    is_deeply([ sort map { $_->{'method'} } @conn_nodes ], ['rdp', 'ssh'],
        'connection nodes carry their method');
    is(scalar(() = grep { $_->{'kind'} eq 'group' } @$nodes), 3,
        'three group nodes (container + F1 + F2)');
};

###############################################################################
# Options: description callbacks and the default UUID generator
###############################################################################
subtest 'custom description callbacks are used' => sub {
    my $cfg = fresh_cfg();
    place_import($cfg,
        [ { name => 'x', host => 'h', port => 22, method => 'ssh', folder_path => ['F'] } ],
        '__PAC__ROOT__', 'Base',
        uuid_gen        => FakeUUID->new(),
        group_text      => sub { 'G:' . $_[0] },
        connection_text => sub { 'C:' . $_[0] },
    );
    my $envs = $cfg->{'environments'};
    my @desc = sort map { $envs->{$_}{'description'} }
                 grep { is_env_record($envs->{$_}) } keys %$envs;
    is_deeply(\@desc, ['C:x', 'G:Base', 'G:F'], 'both callbacks build the descriptions');
};

subtest 'default uuid_gen produces lowercase UUID records' => sub {
    my $have_du = eval { require Data::UUID; 1; } ? 1 : 0;
    SKIP: {
        skip 'Data::UUID not installed', 3 unless $have_du;
        my $cfg = fresh_cfg();
        my $r = place_import($cfg,
            [ { name => 'x', host => 'h', port => 22, method => 'ssh' } ],
            '__PAC__ROOT__', 'Base');
        like($r->{'container_uuid'}, qr/\A[0-9a-f-]+\z/, 'the container uuid is lowercase');
        is($cfg->{'environments'}{ $r->{'container_uuid'} }{'uuid'}, $r->{'container_uuid'},
            'the record uuid key matches the generated uuid');
        is($r->{'added'}, 1, 'the default path adds the record');
    };
};

subtest 'contract guards' => sub {
    eval { place_import('not a hash', [], '__PAC__ROOT__', 'x'); };
    like($@, qr/cfg hashref/, 'a non-hash cfg dies with a clear message');
    eval { place_import(fresh_cfg(), 'not an array', '__PAC__ROOT__', 'x'); };
    like($@, qr/sessions must be an arrayref/, 'a non-array sessions dies');
    # A missing environments key is autovivified (the root child list needs it).
    my $cfg = { };
    my $r = place_import($cfg, [], '__PAC__ROOT__', 'Base', uuid_gen => FakeUUID->new());
    is_deeply($cfg, { environments => {
        $r->{'container_uuid'} => {
            _is_group => 1, name => 'Base', uuid => $r->{'container_uuid'},
            description => "Connection group 'Base'", parent => '__PAC__ROOT__',
            screenshots => [], children => {},
        },
        '__PAC__ROOT__' => { children => { $r->{'container_uuid'} => 1 } },
    } }, 'an empty cfg yields exactly the container record (exact key layout)');
};

done_testing();