#!/usr/bin/perl
#
# Unit tests for PACSafe (shell quoting, atomic writes, name sanitizers,
# sandboxed legacy-dumper loading).
#
# Pure module: no Gtk3 and no DISPLAY required.
#
# Usage:
#   prove -Ilib t/lib/test_pacsafe.pl
#

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use File::Spec;
use Storable qw(retrieve);
use Data::Dumper;
use lib "$Bin/../../lib";

use PACSafe;

sub file_mode {
    my ($path) = @_;
    return sprintf('%o', (lstat($path))[2] & 07777);
}

sub slurp {
    my ($path) = @_;
    open(my $fh, '<:utf8', $path) or die "open '$path': $!";
    local $/;
    my $data = <$fh>;
    close($fh);
    return $data;
}

###############################################################################
# sh_quote()
###############################################################################

is(PACSafe::sh_quote('plain'), "'plain'", 'plain word is single-quoted');
is(PACSafe::sh_quote('two words'), "'two words'", 'spaces stay inside the quotes');
is(PACSafe::sh_quote(''), "''", 'empty word becomes an empty quoted string');
is(PACSafe::sh_quote(undef), "''", 'undef word becomes an empty quoted string');
is(PACSafe::sh_quote("it's"), "'it'\\''s'", 'embedded single quote is escaped');
is(PACSafe::sh_quote('a;b'), "'a;b'", 'semicolons are not special inside quotes');
is(PACSafe::sh_quote('$(touch /tmp/x)'), "'\$(touch /tmp/x)'", '$() stays literal');
is(PACSafe::sh_quote('`id`'), "'\`id\`'", 'backticks stay literal');
is(PACSafe::sh_quote('$HOME'), "'\$HOME'", 'variable expansion stays literal');
is(PACSafe::sh_quote("a\nb"), "'a\nb'", 'newline stays literal (still one argument)');

# The quote must survive a real shell round-trip: every test word comes back
# byte-identical as one argv element.
{
    my @words = ('plain', 'two words', '', "it's", 'a;b', '$(echo hi)',
                 '`echo hi`', '$HOME', '*', '?', '"dq"', "sq'q");
    for my $w (@words) {
        my $quoted = PACSafe::sh_quote($w);
        my $out = qx(/bin/sh -c 'printf %s "\$1"' sh $quoted 2>/dev/null);
        is($out, $w, "shell round-trip keeps '$w' intact");
    }
}

###############################################################################
# atomic_write()
###############################################################################

{
    my $dir = tempdir(CLEANUP => 1);
    my $path = File::Spec->catfile($dir, 'out.txt');

    my ($ok, $err) = PACSafe::atomic_write($path, "hello\n");
    is($ok, 1, 'atomic_write succeeds') or diag $err;
    is(slurp($path), "hello\n", 'content written correctly');
    is(file_mode($path), '600', 'new file has mode 0600');

    # No temporary files left behind. The temp files are dot-files
    # (.pacsafe_XXXXXX), so the glob pattern has to start with a dot:
    # glob(..., '*') skips hidden files and would pass vacuously.
    my @left = glob(File::Spec->catfile($dir, '.pacsafe_*'));
    is(scalar @left, 0, 'no temporary files left behind');

    # Overwrite keeps atomicity and the mode.
    ($ok, $err) = PACSafe::atomic_write($path, "second\n");
    is($ok, 1, 'overwrite succeeds') or diag $err;
    is(slurp($path), "second\n", 'overwritten content is correct');
    is(file_mode($path), '600', 'mode stays 0600 after overwrite');

    # UTF-8 content with the default :utf8 layer.
    ($ok, $err) = PACSafe::atomic_write($path, "привет\n");
    is($ok, 1, 'utf8 write succeeds') or diag $err;
    is(slurp($path), "привет\n", 'utf8 content round-trips');

    # Raw layer for binary-ish content.
    ($ok, $err) = PACSafe::atomic_write($path, "raw\n", layer => ':raw');
    is($ok, 1, 'raw-layer write succeeds') or diag $err;
    is(slurp($path), "raw\n", 'raw content round-trips');

    # Failure: missing target directory -> error, no crash, nothing created.
    ($ok, $err) = PACSafe::atomic_write(File::Spec->catfile($dir, 'no', 'dir', 'x.txt'), 'x');
    is($ok, 0, 'write into a missing directory fails');
    like($err, qr/tempfile|Cannot create a temporary file/, 'error reports the temp file problem');

    # Failure: no path.
    ($ok, $err) = PACSafe::atomic_write(undef, 'x');
    is($ok, 0, 'write without a path fails');
}

###############################################################################
# atomic_nstore()
###############################################################################

{
    my $dir = tempdir(CLEANUP => 1);
    my $path = File::Spec->catfile($dir, 'store.nfreeze');
    my $data = { a => 1, b => [qw(x y)], c => { deep => 'value' } };

    my ($ok, $err) = PACSafe::atomic_nstore($data, $path);
    is($ok, 1, 'atomic_nstore succeeds') or diag $err;
    is(file_mode($path), '600', 'stored file has mode 0600');
    is_deeply(retrieve($path), $data, 'Storable round-trip is identical');

    my @left = glob(File::Spec->catfile($dir, '.pacsafe_*'));
    is(scalar @left, 0, 'no temporary files left behind after nstore');

    # Failure: missing directory.
    ($ok, $err) = PACSafe::atomic_nstore($data, File::Spec->catfile($dir, 'no', 'x'));
    is($ok, 0, 'nstore into a missing directory fails');
    like($err, qr/tempfile|Cannot create a temporary file/, 'nstore error is reported');

    # Failure: no data / no path.
    ($ok, $err) = PACSafe::atomic_nstore(undef, $path);
    is($ok, 0, 'nstore without data fails');
    ($ok, $err) = PACSafe::atomic_nstore($data, undef);
    is($ok, 0, 'nstore without a path fails');

    # Failure injection (BUG-05): a dying Storable::nstore must come back as
    # an error pair (the die must not propagate out of the primitive), and
    # the pre-seeded target file must stay byte-identical with its mode
    # untouched - the rename never happened, so the working file cannot be
    # truncated by a failed save.
    {
        my $seed = File::Spec->catfile($dir, 'seeded.nfreeze');
        my ($wok, $werr) = PACSafe::atomic_write($seed, 'original content');
        is($wok, 1, 'seed file written') or diag $werr;
        my $seed_before = slurp($seed);
        my $mode_before = file_mode($seed);
        {
            local *Storable::nstore = sub { die "mock ENOSPC\n" };
            ($ok, $err) = PACSafe::atomic_nstore($data, $seed);
        }
        is($ok, 0, 'nstore failure is reported as an error pair');
        like($err, qr/Storable::nstore to .* failed/, 'error names the failed nstore');
        is(slurp($seed), $seed_before, 'target file untouched after nstore failure');
        is(file_mode($seed), $mode_before, 'target mode untouched after nstore failure');
        my @left2 = glob(File::Spec->catfile($dir, '.pacsafe_*'));
        is(scalar @left2, 0, 'temp file cleaned up after nstore failure');
    }

    # fsync before rename: exactly one call on the success path; a failed
    # fsync is best-effort (warn on STDERR, the save still succeeds). The mock
    # targets IO::Handle::sync, the method PACSafe calls (POSIX::fsync is not
    # implemented on every Perl build).
    {
        my $path2 = File::Spec->catfile($dir, 'fsynced.nfreeze');
        my $fsync_calls = 0;
        {
            local *IO::Handle::sync = sub { $fsync_calls++; return '0 but true' };
            ($ok, $err) = PACSafe::atomic_nstore($data, $path2);
        }
        is($ok, 1, 'nstore with a mocked fsync succeeds') or diag $err;
        is($fsync_calls, 1, 'temp file is fsynced exactly once before the rename');
        is_deeply(retrieve($path2), $data, 'round-trip is intact with the fsync mock');

        my $warn = '';
        {
            local *IO::Handle::sync = sub { return undef };    # fake failure
            local *STDERR;
            open(STDERR, '>', \$warn) or die "cannot redirect STDERR: $!";
            ($ok, $err) = PACSafe::atomic_nstore($data, File::Spec->catfile($dir, 'fsync_fail.nfreeze'));
            is($ok, 1, 'a failed fsync does not abort the save (best effort)') or diag $err;
        }
        like($warn, qr/fsync failed/, 'failed fsync warns on STDERR');

        # A dying sync() must be reported as a die (with its message), not
        # mixed up with a stale $! from an unrelated syscall.
        my $warn2 = '';
        {
            local *IO::Handle::sync = sub { die "mock fsync die\n" };
            local *STDERR;
            open(STDERR, '>', \$warn2) or die "cannot redirect STDERR: $!";
            ($ok, $err) = PACSafe::atomic_nstore($data, File::Spec->catfile($dir, 'fsync_die.nfreeze'));
            is($ok, 1, 'a dying fsync does not abort the save (best effort)') or diag $err;
        }
        like($warn2, qr/fsync died/, 'a dying fsync reports the die itself');

        # A stale $@ inherited from the caller must NOT be mistaken for a
        # dying sync(): eval BLOCK leaves $@ set on success, so the branch has
        # to key off the eval result, not off $@.
        my $warn3 = '';
        {
            local *IO::Handle::sync = sub { return '0 but true' };
            local *STDERR;
            open(STDERR, '>', \$warn3) or die "cannot redirect STDERR: $!";
            eval { die "stale caller error\n" };    # leave $@ set on purpose
            ($ok, $err) = PACSafe::atomic_nstore($data, File::Spec->catfile($dir, 'fsync_stale.nfreeze'));
            is($ok, 1, 'save with a stale $@ and a healthy fsync succeeds') or diag $err;
        }
        unlike($warn3, qr/fsync died/, 'a stale $@ is not reported as a dying fsync');
    }
}

###############################################################################
# log_relpath_clean()
###############################################################################

is(PACSafe::log_relpath_clean('session.log'), 'session.log', 'plain file name passes');
is(PACSafe::log_relpath_clean('sub/dir/name.log'), 'sub/dir/name.log', 'subdirectories are allowed');
is(PACSafe::log_relpath_clean('./name.log'), 'name.log', 'harmless ./ prefix is stripped');
is(PACSafe::log_relpath_clean(undef), undef, 'undef is rejected');
is(PACSafe::log_relpath_clean(''), undef, 'empty name is rejected');
is(PACSafe::log_relpath_clean('/etc/passwd'), undef, 'absolute path is rejected');
is(PACSafe::log_relpath_clean('../../.bashrc'), undef, '.. component is rejected');
is(PACSafe::log_relpath_clean('sub/../../x'), undef, '.. in the middle is rejected');
is(PACSafe::log_relpath_clean(".."), undef, 'a lone .. is rejected');
is(PACSafe::log_relpath_clean("name\0.log"), undef, 'NUL byte is rejected');
is(PACSafe::log_relpath_clean("name\n.log"), undef, 'newline is rejected');

###############################################################################
# valid_script_name()
###############################################################################

is(PACSafe::valid_script_name('myscript'), 'myscript', 'plain name passes');
is(PACSafe::valid_script_name('my-script_1'), 'my-script_1', 'dash and underscore pass');
is(PACSafe::valid_script_name('myscript.pl'), 'myscript', 'trailing .pl is stripped');
is(PACSafe::valid_script_name('script.PL'), undef, 'uppercase .PL is not stripped, the dot is rejected');
is(PACSafe::valid_script_name(undef), undef, 'undef is rejected');
is(PACSafe::valid_script_name(''), undef, 'empty name is rejected');
is(PACSafe::valid_script_name('.pl'), undef, 'only the extension is rejected');
is(PACSafe::valid_script_name('../../etc/x'), undef, 'path traversal is rejected');
is(PACSafe::valid_script_name('a/b'), undef, 'separator is rejected');
is(PACSafe::valid_script_name('/abs/path'), undef, 'absolute path is rejected');
is(PACSafe::valid_script_name('.hidden'), undef, 'leading dot is rejected');
is(PACSafe::valid_script_name('-option'), undef, 'leading dash is rejected');
is(PACSafe::valid_script_name('has space'), undef, 'space is rejected');
is(PACSafe::valid_script_name('cyрилл'), undef, 'non-ASCII is rejected');

###############################################################################
# load_legacy_dumper()
###############################################################################
{
    local $Data::Dumper::Indent = 1;
    local $Data::Dumper::Purity = 1;

    # --- legitimate dumps load unchanged ---
    my $cfg = {
        defaults => {
            keepass  => { use_keepass => 1, password => q{p'q"p}, database => '/h/u/db.kdbx' },
            language => 'ru', timeout => 30, empty => undef, neg => -5,
        },
        environments => { 'uuid-1' => { name => 'Srv', list => [1, 'x', undef, { deep => ['a', 'b'] }] } },
        tmp => {},
    };
    my ($data, $err) = PACSafe::load_legacy_dumper(Dumper($cfg));
    is($err, '', 'legit Dumper output loads without error') or diag $err;
    is_deeply($data, $cfg, 'loaded structure matches the original');

    # Circular references (Purity fixups) survive the round-trip.
    $cfg->{defaults}{selfref} = $cfg->{defaults};
    ($data, $err) = PACSafe::load_legacy_dumper(Dumper($cfg));
    is($err, '', 'circular Dumper output loads without error') or diag $err;
    ok(ref($data) eq 'HASH', 'circular dump root is a hash');
    ok($data->{defaults}{selfref} == $data->{defaults}, 'circular reference points back');

    # UTF-8 content round-trips (real configs contain non-ASCII).
    ($data, $err) = PACSafe::load_legacy_dumper(Dumper({ s => 'привет' }));
    is($err, '', 'utf8 dump loads') or diag $err;
    is($data->{s}, 'привет', 'utf8 value round-trips');

    # Scalar references are pure data and accepted.
    ($data, $err) = PACSafe::load_legacy_dumper(q{$VAR1 = { s => \'plain' }; $VAR1});
    is($err, '', 'scalar reference passes validation') or diag $err;
    is(${$data->{s}}, 'plain', 'scalar reference value is readable');

    # --- hostile payloads: rejected, and nothing happens on disk ---
    my $dir = tempdir(CLEANUP => 1);
    my @evil = (
        ['system',     qq{\$VAR1 = {x=>1}; system('touch $dir/p1'); \$VAR1}],
        ['backtick',   qq{\$VAR1 = {x=>1}; my \$o = `touch $dir/p2`; \$VAR1}],
        ['qx',         qq{\$VAR1 = {x=>1}; qx(touch $dir/p3); \$VAR1}],
        ['open-write', qq{\$VAR1 = {x=>1}; open(my \$fh, '>', '$dir/p4'); \$VAR1}],
        ['open-pipe',  qq{\$VAR1 = {x=>1}; open(my \$fh, '|-', 'touch $dir/p5'); \$VAR1}],
        ['unlink',     qq{unlink('$dir/p6'); \$VAR1 = {x=>1}}],
        ['require',    qq{\$VAR1 = {x=>1}; require POSIX; \$VAR1}],
        ['call-ref',   qq{\$VAR1 = {x=>1}; my \$f = \\&CORE::system; \$f->('touch $dir/p7'); \$VAR1}],
        ['eval-str',   qq{\$VAR1 = {x=>1}; eval "system('touch $dir/p8')"; \$VAR1}],
        ['smuggled',   qq{\$VAR1 = {ok=>1}; system('touch $dir/p9'); \$VAR1}],
    );
    for my $e (@evil) {
        my ($name, $code) = @$e;
        my ($d, $lerr) = PACSafe::load_legacy_dumper($code);
        is($d, undef, "payload '$name' returns no data");
        ok(defined $lerr && $lerr ne '', "payload '$name' reports an error");
    }
    my @pwned = grep { -e "$dir/$_" } 1..9;
    is_deeply(\@pwned, [], 'no payload produced a side-effect file');

    # A payload cannot call subroutines of already-loaded packages either.
    {
        package T::Helper;
        sub run { my ($t) = @_; open(my $fh, '>', $t) or return; print {$fh} 'x'; close $fh; return 1; }
    }
    ($data, $err) = PACSafe::load_legacy_dumper(qq{\$VAR1 = {x=>1}; T::Helper::run('$dir/p10'); \$VAR1});
    is($data, undef, 'call to an external package sub returns no data');
    ok(!-e "$dir/p10", 'external package sub was not executed');

    # --- post-load validation rejects non-pure-data results ---
    {
        package T::Blessed;
        sub new { my ($c) = @_; return bless { v => 1 }, $c; }
    }
    ($data, $err) = PACSafe::load_legacy_dumper(Dumper({ x => T::Blessed->new }));
    is($data, undef, 'blessed object dump is rejected');
    like($err, qr/blessed/, 'blessed rejection explains why');

    ($data, $err) = PACSafe::load_legacy_dumper(q{$VAR1 = { f => sub { 1 } }; $VAR1});
    is($data, undef, 'code reference dump is rejected');
    ok(defined $err && $err ne '', 'code reference rejection reports an error');

    ($data, $err) = PACSafe::load_legacy_dumper(q{$VAR1 = { g => \*STDOUT }; $VAR1});
    is($data, undef, 'glob reference dump is rejected');
    ok(defined $err && $err ne '', 'glob reference rejection reports an error');

    # Root must be a plain hash (the _CFG contract).
    ($data, $err) = PACSafe::load_legacy_dumper(q{$VAR1 = [1, 2]; $VAR1});
    is($data, undef, 'array root is rejected');
    like($err, qr/not a plain hash/, 'array root rejection explains why');
    ($data, $err) = PACSafe::load_legacy_dumper(q{$VAR1 = 42; $VAR1});
    is($data, undef, 'scalar root is rejected');

    # Nesting depth is bounded.
    my $deep = '$VAR1 = ' . ('{a=>' x 120) . '1' . ('}' x 120) . '; $VAR1';
    ($data, $err) = PACSafe::load_legacy_dumper($deep);
    is($data, undef, 'deeply nested dump is rejected');
    like($err, qr/deeper than/, 'depth limit explains the rejection');

    # Degenerate input.
    ($data, $err) = PACSafe::load_legacy_dumper(undef);
    is($data, undef, 'undef content is rejected');
    ($data, $err) = PACSafe::load_legacy_dumper('');
    is($data, undef, 'empty content is rejected');
    ($data, $err) = PACSafe::load_legacy_dumper(q{$VAR1 = undef; $VAR1});
    is($data, undef, 'dump evaluating to undef is rejected');
    {
        # The broken syntax below legitimately emits compile warnings; keep
        # the test output clean.
        my @warns;
        local $SIG{__WARN__} = sub { push @warns, $_[0] };
        ($data, $err) = PACSafe::load_legacy_dumper(q{$VAR1 = {x=>1}; $VAR1 oops syntax});
        is($data, undef, 'syntax error in dump is rejected');
        ok(scalar @warns > 0, 'syntax error produced compile warnings');
    }

    # --- hardening: size limit, denied operators, alarm hygiene ---
    {
        # BUG-09: the dump text is size-limited before it is evaluated.
        local $PACSafe::DUMPER_MAX_BYTES = 64;
        ($data, $err) = PACSafe::load_legacy_dumper(Dumper({ x => 'y' x 200 }));
        is($data, undef, 'oversized dump is rejected');
        like($err, qr/too large/, 'oversized dump explains the rejection');
    }

    # Operators the :default mask would otherwise allow (verified on Perl
    # 5.38: infinite loops, the x repetition operator and sprintf all
    # execute there) are denied, so a payload cannot spin or build huge
    # strings. The range operator is neither denied nor tested here: on
    # Perl 5.38 denying it traps no range form, so that memory-attack
    # class stays open (see the load_legacy_dumper POD).
    #
    # The 'timed out' assertion is the regression guard for the deny list
    # itself: a denied operator must fail at compile time, not via the
    # alarm. Without it, dropping :base_loop from the deny list would
    # still keep this loop green - the payload would spin for
    # $DUMPER_LOAD_TIMEOUT seconds and then die on the alarm (same
    # non-empty error, just slower). The timeout path itself is not
    # tested: after the deny set no interruptible hanging payload is
    # left, and the untested vectors (regex bombs) cannot be interrupted
    # by the alarm and would hang CI forever.
    for my $t (
        ['loop',    q{$VAR1 = {x=>1}; while (1) { } $VAR1}],
        ['repeat',  q{$VAR1 = {x=>('a' x 3)}; $VAR1}],
        ['sprintf', q{$VAR1 = {x=>sprintf('%d', 1)}; $VAR1}],
    ) {
        my ($name, $code) = @$t;
        my ($d, $lerr) = PACSafe::load_legacy_dumper($code);
        is($d, undef, "denied op '$name' returns no data");
        ok(defined $lerr && $lerr ne '', "denied op '$name' reports an error");
        unlike($lerr // '', qr/timed out/,
            "denied op '$name' fails at compile time, not via the alarm");
    }

    # The evaluation alarm must not leak into the caller.
    is(alarm(0), 0, 'no alarm is left pending after loading');
}

done_testing();
