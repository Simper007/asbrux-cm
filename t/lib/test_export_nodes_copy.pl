#!/usr/bin/perl
#
# Functional test for the crypt batch-2 MAJOR fix (review finding #2):
# __exportNodes() must build the export payload COPY-FIRST - _copyNodes()/
# dclone() before any transformation - and run every transformation (bulk
# substitution, decrypt/cipher, marker strip, YAML dump) on that private
# copy only.  The live configuration must stay byte-identical on every
# path; a cipher failure must cancel the export (no file written, user
# notified, dirty lazy state preserved for a retry); an exception from any
# transformation must still destroy the wait window; and plaintext secrets
# may only appear in the file when the user unchecked the "Cipher secure
# strings" box (legacy parity).
#
# PACMain is loaded headless like t/lib/test_save_cipher_failure.pl:
# FindBin is redirected to the repo root and ASBRU_CFG points into a temp
# dir BEFORE the module computes $CFG_DIR at load time.  Every GUI
# touchpoint (_bulkEdit, the file chooser, _wMessage, the GTK event loop)
# is stubbed.  The fixtures use looks_cipher()-compatible fake hex
# ciphertext, so no master password or keyring is involved: untouched
# marked ciphertext is preserved as-is by cipher_pending(), and the
# decrypt-on-copy ordering is proven with a decrypt_env() stand-in that
# carries the real contract (only marked nodes decrypt, marker goes with
# the ciphertext).

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use Storable qw(dclone);
use Cwd qw(abs_path);

my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    require File::Temp;
    $tmp = File::Temp::tempdir('asbru_export_nodes_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

# Deterministic diagnostics: no profiling noise in the captured STDERR.
delete local $ENV{ASBRU_CRYPT_PROFILE};

# Hard require on purpose (same reasoning as test_save_cipher_failure.pl).
require PACMain;
require YAML;

# __dupNodes() deletes statistics entries through the shared FUNCS hash.
no warnings 'once';
$PACMain::FUNCS{_STATS} = { statistics => {} };

# 64 hex chars: looks_cipher() accepts it, so the field counts as
# already-encrypted ciphertext (cipher_pending() skips it, strip() removes
# the marker).
my $ALREADY_CIPHER = 'deadbeef' x 8;
# Deterministic stand-in for what a healthy _encrypt() produces.
my $FAKE_CIPHER = 'cafe' x 16;

sub slurp_raw {
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or die "cannot read $path: $!";
    my $data = do { local $/; <$fh> };
    close($fh);
    return $data;
}

# Lazy-state fixture: u1 carries a marked ciphertext pass (untouched, must
# survive the export as-is) and u2 (its child) a plaintext passphrase (must
# be encrypted into the file when the cipher box is checked).
sub fixture_cfg {
    return {
        environments => {
            u1 => {
                name => 'Parent', method => 'ssh', ip => '10.0.0.1',
                user => 'olduser',
                pass       => $ALREADY_CIPHER,
                _crypt     => { pass => 1 },
                children   => { u2 => 1 },
                parent     => '__PAC__ROOT__',
                expect => [], variables => [],
            },
            u2 => {
                name => 'Child', method => 'ssh', ip => '10.0.0.2',
                user => 'olduser',
                passphrase => 'child-phrase',
                children   => {},
                parent     => 'u1',
                expect => [], variables => [],
            },
        },
    };
}

# Fully-plaintext fixture (the state after the user edited a node in this
# session): no markers anywhere, both secrets pending encryption.
sub fixture_cfg_plaintext {
    return {
        environments => {
            u1 => {
                name => 'Parent', method => 'ssh', ip => '10.0.0.1',
                user => 'olduser',
                pass       => 'plainpass',
                passphrase => 'phrasepass',
                children   => {},
                parent     => '__PAC__ROOT__',
                expect => [], variables => [],
            },
        },
    };
}

# Minimal tree stand-in: __dupNodes() walks first-level children through
# _getChildren(); the selection is passed explicitly to __exportNodes().
{
    package FakeTree;
    sub new {
        my ($class, %a) = @_;
        return bless { children => $a{children} // {} }, $class;
    }
    sub _getChildren {
        my ($self, $uuid) = @_;
        return @{ $self->{children}{$uuid} // [] };
    }
}

sub fixture_self {
    my ($cfg, $children) = @_;
    return bless {
        _CFG => $cfg,
        _COPY => { data => {} },
        _GUI => { treeConnections => FakeTree->new(children => $children) },
        _WINDOWCONFIG => undef,
        _VERBOSE => 0,
    }, 'PACMain';
}

# A %list shaped like _bulkEdit()'s return: every field off except the ones
# turned on by the caller (plain substitution, regexp off).
sub bulk_list {
    my (%changes) = @_;
    my %list;
    foreach my $key ('title', 'ip', 'port', 'user', 'pass', 'passphrase user',
                     'passphrase', 'EXPECT:expect', 'EXPECT:send') {
        $list{$key} = { change => 0, match => '', value => '', regexp => 0 };
        if (defined $changes{$key}) {
            $list{$key}{change} = 1;
            $list{$key}{value}  = $changes{$key};
        }
    }
    $list{'__delete_hidden_fields__'} = 0;
    return \%list;
}

# Run one export with every GUI touchpoint stubbed.  Returns a result
# hashref: the __exportNodes() return value, the captured _wMessage() texts,
# the captured STDERR, and the window/chooser destruction counts.
sub run_export {
    my (%opt) = @_;
    my ($self, $list, $cipher, $target) = @opt{qw(self list cipher target)};

    my @messages;
    my $win_destroyed     = 0;
    my $chooser_destroyed = 0;
    my $stderr = '';

    no warnings qw(redefine once);
    local *PACMain::_bulkEdit = sub {
        my ($sbj, @args) = @_;
        return ($list, 0, $cipher);
    };
    local *PACMain::_wMessage = sub {
        my ($parent, $msg) = @_;
        push @messages, $msg;
        return bless { }, 'FakeWaitWindow';
    };
    local *FakeWaitWindow::destroy = sub { $win_destroyed++ };
    local *Gtk3::FileChooserDialog::new = sub {
        my ($class, @args) = @_;
        return bless { filename => $target }, 'FakeFileChooser';
    };
    local *FakeFileChooser::set_do_overwrite_confirmation = sub { };
    local *FakeFileChooser::set_current_folder           = sub { };
    local *FakeFileChooser::set_current_name             = sub { };
    local *FakeFileChooser::run                          = sub { return 'accept' };
    local *FakeFileChooser::get_filename                 = sub { return $_[0]{filename} };
    local *FakeFileChooser::destroy                      = sub { $chooser_destroyed++ };
    local *Gtk3::events_pending = sub { return 0 };

    my $ret;
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        $ret = PACMain::__exportNodes($self, ['u1']);
    }

    return {
        ret               => $ret,
        messages          => \@messages,
        stderr            => $stderr,
        win_destroyed     => $win_destroyed,
        chooser_destroyed => $chooser_destroyed,
    };
}

#####################################################################
# Cipher box checked: the file holds ciphertext without markers, the
# bulk substitution lands on the copy, and the live configuration is
# untouched (values AND markers) after the export
#####################################################################
{
    my $cfg = fixture_cfg();
    my $self = fixture_self($cfg, { u1 => ['u2'] });
    my $target = "$tmp/export_ciphered.yml";
    my $live_before = dclone($cfg);

    my $r;
    {
        # Deterministic ciphertext stand-in: proves the file holds exactly
        # what _encrypt() produced, without depending on the real cipher.
        no warnings qw(redefine once);
        local *PACCryptStore::_encrypt = sub { return $FAKE_CIPHER; };
        $r = run_export(
            self   => $self,
            list   => bulk_list(user => 'newuser'),
            cipher => 1,
            target => $target,
        );
    }

    is($r->{ret}, 1, 'the export succeeds');
    ok(-e $target, 'the export file is written');
    is($r->{win_destroyed}, 1, 'the wait window is destroyed');
    is($r->{chooser_destroyed}, 1, 'the file chooser is destroyed');

    my $dump = YAML::LoadFile($target);
    ok(exists $dump->{'__PAC__EXPORTED__'}, 'the export keeps the vault wrapper');
    my @nodes = grep { $_ ne '__PAC__EXPORTED__' } keys %$dump;
    is(scalar @nodes, 2, 'the selected node and its child are exported');

    my ($parent) = grep { ($dump->{$_}{pass} // '') eq $ALREADY_CIPHER } @nodes;
    ok($parent, 'the already-encrypted pass is preserved as-is (not double-encrypted)');
    my ($child) = grep { exists $dump->{$_}{passphrase} } @nodes;
    ok($child, 'the child node is present');
    is($child ? $dump->{$child}{passphrase} : undef, $FAKE_CIPHER,
        'the plaintext passphrase is encrypted in the file');
    is($parent ? $dump->{$parent}{user} : undef, 'newuser',
        'the bulk substitution reached the copy');
    is($child ? $dump->{$child}{user} : undef, 'newuser',
        'the bulk substitution reached the child copy');
    ok(!(grep { exists $dump->{$_}{_crypt} } @nodes),
        'no _crypt markers on the exported nodes');

    my $raw = slurp_raw($target);
    unlike($raw, qr/child-phrase/, 'no plaintext secret in the file bytes');
    unlike($raw, qr/_crypt/, 'no _crypt marker text in the file bytes');

    is_deeply($cfg, $live_before,
        'the live configuration is structurally unchanged (values and markers)');
    is($cfg->{environments}{u1}{pass}, $ALREADY_CIPHER, 'the live pass is untouched');
    is($cfg->{environments}{u1}{_crypt}{pass}, 1, 'the live _crypt marker is intact');
    is($cfg->{environments}{u2}{passphrase}, 'child-phrase',
        'the live passphrase is still plaintext (lazy state preserved)');
    is($cfg->{environments}{u1}{user}, 'olduser', 'the live user was not substituted');
}

#####################################################################
# Cipher failure: the export is cancelled - no file is created, an
# existing file survives byte-for-byte, the user is notified without
# secret values, the wait window is destroyed, and the live config keeps
# its plaintext secrets pending (retry-safe)
#####################################################################
{
    my $cfg = fixture_cfg_plaintext();
    my $self = fixture_self($cfg, { u1 => [] });
    my $live_before = dclone($cfg);

    # An existing file at the target path must survive the cancelled export.
    my $target = "$tmp/export_cancelled.yml";
    open(my $fh, '>:raw', $target) or die "cannot write sentinel: $!";
    print $fh "sentinel\n";
    close($fh);
    my $before = slurp_raw($target);

    my $r;
    {
        # Every plaintext secret field fails to encrypt.
        no warnings qw(redefine once);
        local *PACCryptStore::_encrypt = sub { return undef; };
        $r = run_export(
            self   => $self,
            list   => bulk_list(),
            cipher => 1,
            target => $target,
        );
    }

    is($r->{ret}, 0, 'the export is cancelled when encryption fails');
    is(slurp_raw($target), $before,
        'the cancelled export leaves the existing file byte-for-byte untouched');
    is($r->{win_destroyed}, 1, 'the wait window is destroyed on cancellation too');
    is($r->{chooser_destroyed}, 1, 'the file chooser is destroyed');

    my ($notice) = grep { /Could not encrypt all secrets/ } @{ $r->{messages} };
    ok($notice, 'the user is notified about the cancelled export');
    unlike($notice, qr/plainpass|phrasepass/, 'the notice carries no secret values');
    like($r->{stderr},
        qr/ERROR: export cancelled - 2 secret field\(s\) could not be encrypted/,
        'STDERR names the failed-field count without values');

    is_deeply($cfg, $live_before, 'the live configuration is unchanged');
    is($cfg->{environments}{u1}{pass}, 'plainpass',
        'the failed field stays plaintext and pending (a retry re-encrypts it)');

    # And with no pre-existing file at the target, none is created.
    my $fresh = "$tmp/export_cancelled_fresh.yml";
    {
        no warnings qw(redefine once);
        local *PACCryptStore::_encrypt = sub { return undef; };
        run_export(
            self   => fixture_self(fixture_cfg_plaintext(), { u1 => [] }),
            list   => bulk_list(),
            cipher => 1,
            target => $fresh,
        );
    }
    ok(!-e $fresh, 'no export file is created when encryption fails');
}

#####################################################################
# Plaintext export (cipher box unchecked): legacy parity - the file holds
# the plaintext secrets, still without markers, on the copy only
#####################################################################
{
    my $cfg = fixture_cfg_plaintext();
    my $self = fixture_self($cfg, { u1 => [] });
    my $target = "$tmp/export_plaintext.yml";
    my $live_before = dclone($cfg);

    my $r;
    {
        # Guard: should the code encrypt despite the unchecked box, the
        # failing cipher cancels the export and the file assertions fail.
        no warnings qw(redefine once);
        local *PACCryptStore::_encrypt = sub { return undef; };
        $r = run_export(
            self   => $self,
            list   => bulk_list(user => 'newuser'),
            cipher => 0,
            target => $target,
        );
    }

    is($r->{ret}, 1, 'the plaintext export succeeds');
    ok(-e $target, 'the file is written');
    is($r->{win_destroyed}, 1, 'the wait window is destroyed');

    my $dump = YAML::LoadFile($target);
    my ($node) = grep { $_ ne '__PAC__EXPORTED__' } keys %$dump;
    is($dump->{$node}{user}, 'newuser', 'the bulk substitution reached the copy');
    is($dump->{$node}{pass}, 'plainpass',
        'the secret stays plaintext by user choice (legacy parity)');
    ok(!exists $dump->{$node}{_crypt}, 'no markers in the plaintext export');

    is_deeply($cfg, $live_before, 'the live configuration is unchanged');
    is($cfg->{environments}{u1}{user}, 'olduser', 'the live user was not substituted');
    is($cfg->{environments}{u1}{pass}, 'plainpass', 'the live secret is untouched');
}

#####################################################################
# Exception mid-transformation (the core of finding #2): the live config
# is not touched at all, the wait window is destroyed and no file is
# written.  The decrypt_env()/_substCFG() stand-ins also prove the
# ordering: the COPY is decrypted before substitution runs on it.
#####################################################################
{
    my $cfg = fixture_cfg();
    my $self = fixture_self($cfg, { u1 => ['u2'] });
    my $target = "$tmp/export_exception.yml";
    my $live_before = dclone($cfg);

    my @subst_seen;
    my $r;
    {
        no warnings qw(redefine once);
        # decrypt_env() stand-in with the real contract: only marked nodes
        # decrypt, and the marker goes with the ciphertext.
        local *PACCryptStore::decrypt_env = sub {
            my ($dcfg, $uuid) = @_;
            my $env = $dcfg->{'environments'}{$uuid};
            return 0 unless ref $env eq 'HASH';
            my $crypt = $env->{_crypt};
            return 0 unless ref $crypt eq 'HASH';
            $env->{pass} = 'DECRYPTED-ON-COPY';
            delete $crypt->{pass};
            delete $env->{_crypt} unless %$crypt;
            return 1;
        };
        # _substCFG() stand-in: remembers the pass value it sees, then dies
        # on the decrypted node - an exception between copy and serialization.
        # The die text carries markup characters: the error message must
        # escape them (review m3).
        local *PACMain::_substCFG = sub {
            my ($node, $list) = @_;
            push @subst_seen, $node->{pass} if defined $node->{pass};
            if (defined $node->{pass} && $node->{pass} eq 'DECRYPTED-ON-COPY') {
                die "bad regexp '<b>x</b>' near line 3\n";
            }
            return 1;
        };
        $r = run_export(
            self   => $self,
            list   => bulk_list(pass => 'NEWPASS'),
            cipher => 1,
            target => $target,
        );
    }

    ok(!-e $target, 'no file is written when a transformation dies');
    is($r->{win_destroyed}, 1, 'the wait window is destroyed even on exception');
    is($r->{chooser_destroyed}, 1, 'the file chooser is destroyed');
    is_deeply($cfg, $live_before,
        'the live configuration is unchanged after the exception');
    is($cfg->{environments}{u1}{pass}, $ALREADY_CIPHER,
        'the live ciphertext is intact after the exception');
    is($cfg->{environments}{u1}{_crypt}{pass}, 1,
        'the live _crypt marker is intact after the exception');
    ok((grep { $_ eq 'DECRYPTED-ON-COPY' } @subst_seen),
        'substitution saw the decrypted copy (decrypt ran on the copy first)');
    my ($notice) = grep { /Could not export/ } @{ $r->{messages} };
    ok($notice, 'the user is notified about the export failure');
    like($notice, qr/&lt;b&gt;x&lt;\/b&gt;/,
        'the exception text is markup-escaped in the message (review m3)');
    unlike($notice, qr/<b>x<\/b>/,
        'no raw <b> tag from the exception reaches the markup message');
    like($r->{stderr}, qr/ERROR: export failed: bad regexp/,
        'STDERR carries the exception');
}

done_testing();
