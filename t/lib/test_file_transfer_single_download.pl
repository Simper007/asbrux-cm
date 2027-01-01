#!/usr/bin/perl
#
# Kernel tests for the explicit single-file download (TODO MAJOR-1 / plan
# C10): build_download_plan with an optional `files` arrayref of plain names
# inside remote_base.  The scanner must observe ONLY the base directory (one
# ls, no child queueing) and plan gets for the requested names with the same
# per-file semantics as the whole-directory scan (skip mode, special files,
# symlinks).  The files land FLAT in local_target - no <target>/<basename>/
# subfolder (owner decision, 2027-01-01).  A requested name that resolves to a dir or is
# missing yields a coded warning instead of failing the plan; malformed
# `files` shapes fail with bad_files before any observation.
#
# Synchronous plan-builder level only (ls_cb injection), no session/GTK -
# same harness style as the build_download_plan subtests in
# test_file_transfer_core.pl.

use strict;
use warnings;
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);

use PACFileTransfer qw(build_download_plan);

# ---- helpers -----------------------------------------------------------------

my $TMP = tempdir(CLEANUP => 1);

# ls_cb over a plain dir => [entries] model, counting observations.
sub mk_ls_cb {
    my ($model, $count_ref) = @_;
    return sub {
        my ($path) = @_;
        $$count_ref++;
        my $entries = $model->{$path};
        return { ok => 0, code => 'not_found' } unless defined $entries;
        return { ok => 1, entries => [ map { { %$_ } } @$entries ], warnings => [] };
    };
}

sub warn_codes {
    my ($plan) = @_;
    return map { $_->{code} } @{ $plan->{warnings} };
}

sub get_names {
    my ($plan) = @_;
    return map { $_->{name} } grep { $_->{op} eq 'get' } @{ $plan->{ops} };
}

# The standard fixture: /srv/data with two files, one other file, a child dir
# (with a file inside) and a fifo.  Local target <TMP>/dl exists.
sub fixture {
    my (%opts) = @_;
    my $target = tempdir(DIR => $TMP, CLEANUP => 1);
    my %model = (
        '/srv/data' => [
            { name => 'sub',    type => 'dir',     size => 4096 },
            { name => 'a.txt',  type => 'file',    size => 100 },
            { name => 'fifo',   type => 'special', size => 0 },
            { name => 'b.txt',  type => 'file',    size => 200 },
            { name => 'c.txt',  type => 'file',    size => 300 },
        ],
        '/srv/data/sub' => [
            { name => 'deep.txt', type => 'file', size => 50 },
        ],
    );
    my $count = 0;
    my $plan = build_download_plan(
        remote_base  => '/srv/data',
        local_target => $target,
        overwrite    => $opts{overwrite} // 1,
        files        => $opts{files},
        ls_cb        => mk_ls_cb(\%model, \$count),
    );
    return ($plan, $target, \$count, \%model);
}

# ---- 1. basic explicit selection --------------------------------------------

subtest 'plans only the requested files, one observation' => sub {
    my ($plan, $target, $count) = fixture(files => [ 'b.txt', 'a.txt' ]);
    ok($plan->{ok}, "plan built");
    is($$count, 1, "only the base directory was observed");
    is_deeply([ get_names($plan) ], [ 'a.txt', 'b.txt' ],
        "gets only for the requested files (listing order)");
    is_deeply([ map { $_->{op} } @{ $plan->{ops} } ],
        [ 'get', 'get' ], "the gets only - no mkdir_local (flat files-mode)");
    is($plan->{ops}[0]{remote}, '/srv/data/a.txt', "remote path joined onto base");
    is($plan->{ops}[0]{local}, "$target/a.txt",
        "local path FLAT in the target dir (owner decision, 2027-01-01)");
    is($plan->{ops}[0]{size}, 100, "size taken from the listing");
    is_deeply([ warn_codes($plan) ], [], "no warnings");
};

subtest 'unrequested entries are ignored silently' => sub {
    my ($plan, undef, $count) = fixture(files => [ 'a.txt' ]);
    ok($plan->{ok}, "plan built");
    is($$count, 1, "the child dir was NOT observed (never queued)");
    is_deeply([ get_names($plan) ], [ 'a.txt' ], "only a.txt");
    is_deeply([ warn_codes($plan) ], [],
        "the unrequested fifo/c.txt/sub produced no warnings");
};

subtest 'duplicate names are deduplicated' => sub {
    my ($plan, undef, $count) = fixture(files => [ 'a.txt', 'a.txt' ]);
    ok($plan->{ok}, "plan built");
    is_deeply([ get_names($plan) ], [ 'a.txt' ], "a.txt planned once");
};

# ---- 2. per-file semantics match the directory scan --------------------------

subtest 'skip mode skips locally existing files' => sub {
    my $target = tempdir(DIR => $TMP, CLEANUP => 1);
    open my $fh, '>', "$target/a.txt" or die "cannot write: $!";
    print $fh 'old';
    close $fh;
    my $count = 0;
    my $plan = build_download_plan(
        remote_base  => '/srv/data',
        local_target => $target,
        overwrite    => 0,
        files        => [ 'a.txt', 'b.txt' ],
        ls_cb        => mk_ls_cb({ '/srv/data' => [
            { name => 'a.txt', type => 'file', size => 100 },
            { name => 'b.txt', type => 'file', size => 200 },
        ] }, \$count),
    );
    ok($plan->{ok}, "plan built");
    is($plan->{skipped}, 1, "existing local a.txt counted as skipped");
    is_deeply([ get_names($plan) ], [ 'b.txt' ], "only b.txt gets a get op");
};

subtest 'overwrite mode fetches even existing files' => sub {
    my ($plan, $target) = fixture(files => [ 'a.txt' ], overwrite => 1);
    open my $fh, '>', "$target/a.txt" or die "cannot write: $!";
    print $fh 'old';
    close $fh;
    is_deeply([ get_names($plan) ], [ 'a.txt' ], "existing local file still fetched");
    is($plan->{ops}[0]{local}, "$target/a.txt",
        "the get targets the flat local path");
};

subtest 'requested special file warns and is skipped' => sub {
    my ($plan, undef, $count) = fixture(files => [ 'fifo', 'a.txt' ]);
    ok($plan->{ok}, "plan built despite the special file");
    is_deeply([ get_names($plan) ], [ 'a.txt' ], "fifo not fetched");
    is_deeply([ warn_codes($plan) ], [ 'special_file' ], "special_file warning");
};

subtest 'requested symlink is fetched like in the directory scan' => sub {
    my $target = tempdir(DIR => $TMP, CLEANUP => 1);
    my $count = 0;
    my $plan = build_download_plan(
        remote_base  => '/srv/data',
        local_target => $target,
        overwrite    => 1,
        files        => [ 'link' ],
        ls_cb        => mk_ls_cb({ '/srv/data' => [
            { name => 'link', type => 'symlink', size => 7 },
        ] }, \$count),
    );
    ok($plan->{ok}, "plan built");
    is_deeply([ get_names($plan) ], [ 'link' ],
        "symlink gets a get op (server follows it, as in the dir scan)");
};

# ---- 3. requested names that do not resolve ----------------------------------

subtest 'requested name resolving to a dir warns not_a_file' => sub {
    my ($plan, undef, $count) = fixture(files => [ 'sub', 'a.txt' ]);
    ok($plan->{ok}, "plan built despite the dir");
    is($$count, 1, "the child dir was not observed");
    is_deeply([ get_names($plan) ], [ 'a.txt' ], "sub not fetched, a.txt still planned");
    is_deeply([ warn_codes($plan) ], [ 'not_a_file' ], "not_a_file warning");
    is($plan->{warnings}[0]{args}[0], '/srv/data/sub', "warning carries the remote path");
};

subtest 'missing requested names warn in requested order' => sub {
    my ($plan, undef, $count) = fixture(files => [ 'gone1.txt', 'a.txt', 'gone2.txt' ]);
    ok($plan->{ok}, "plan built despite missing names");
    is_deeply([ get_names($plan) ], [ 'a.txt' ], "existing file still planned");
    is_deeply([ warn_codes($plan) ], [ 'path_not_found', 'path_not_found' ],
        "one warning per missing name");
    is($plan->{warnings}[0]{args}[0], '/srv/data/gone1.txt', "first warning in requested order");
    is($plan->{warnings}[1]{args}[0], '/srv/data/gone2.txt', "second warning in requested order");
};

subtest 'all names missing yields an empty plan, not an error' => sub {
    my ($plan, undef, $count) = fixture(files => [ 'nope.txt' ]);
    ok($plan->{ok}, "plan still ok");
    is_deeply([ get_names($plan) ], [], "no gets");
    is_deeply([ warn_codes($plan) ], [ 'path_not_found' ], "path_not_found warning");
};

# ---- 4. malformed files shapes ------------------------------------------------

subtest 'malformed files rejected with bad_files' => sub {
    my $target = tempdir(DIR => $TMP, CLEANUP => 1);
    my @bad = (
        [ 'not an arrayref', 'a.txt' ],
        [ 'empty arrayref', [] ],
        [ 'path separator', [ 'sub/a.txt' ] ],
        [ 'dotdot', [ '..' ] ],
        [ 'dot', [ '.' ] ],
        [ 'empty name', [ '' ] ],
        [ 'undef name', [ undef ] ],
        [ 'ref name', [ \do { my $x = 'a' } ] ],
    );
    for my $case (@bad) {
        my ($label, $files) = @$case;
        my $count = 0;
        my $plan = build_download_plan(
            remote_base  => '/srv/data',
            local_target => $target,
            overwrite    => 1,
            files        => $files,
            ls_cb        => mk_ls_cb({ '/srv/data' => [] }, \$count),
        );
        ok(!$plan->{ok}, "rejected: $label");
        is($plan->{error}{code}, 'bad_files', "bad_files code: $label");
        is($count, 0, "no observation before rejection: $label");
    }
};

subtest 'files undef keeps the whole-directory behaviour' => sub {
    my $target = tempdir(DIR => $TMP, CLEANUP => 1);
    my $count = 0;
    my $plan = build_download_plan(
        remote_base  => '/srv/data',
        local_target => $target,
        overwrite    => 1,
        files        => undef,
        ls_cb        => mk_ls_cb({
            '/srv/data'     => [
                { name => 'sub',   type => 'dir',  size => 4096 },
                { name => 'a.txt', type => 'file', size => 100 },
            ],
            '/srv/data/sub' => [ { name => 'deep.txt', type => 'file', size => 50 } ],
        }, \$count),
    );
    ok($plan->{ok}, "plan built");
    is($count, 2, "both dirs observed (directory scan intact)");
    is_deeply([ get_names($plan) ], [ 'a.txt', 'deep.txt' ], "whole tree planned");
};

done_testing();
