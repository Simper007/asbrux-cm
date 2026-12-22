#!/usr/bin/perl
#
# Functional test for the crypt batch-2 MAJOR fix (review finding #4):
# PACConfig::_exporter() must work entirely on a private copy of the
# configuration:
#   - the live cfg is never mutated: _cfgSanityCheck() normalizes the COPY
#     (the old code "repaired" the live cfg as an export side effect),
#     cipher_pending() encrypts the COPY only, and strip() removes the
#     markers from the COPY only;
#   - a cipher failure cancels the export: no file is written (a pre-existing
#     file stays untouched), no success is reported, the wait window is still
#     destroyed, and the generic cipher-failure message (no secret values)
#     only pops up on the chooser/GUI path - explicit-file callers (quit
#     sequence, scripts) stay silent as before;
#   - a successful export writes ciphertext only - no plaintext secrets and
#     no _crypt markers - and returns the file name (legacy caller parity).
#
# Every user-facing entry point is stubbed: _wMessage/_wConfirm never open a
# dialog (incident 2026-12-22), the file chooser is replaced by a fake that
# accepts a preset path, and Gdk cursors are never created for real.  The
# cipher side uses the real PACCryptStore (headless-safe hardcoded key); the
# failure injection stubs PACCryptStore::_encrypt to return undef, which is
# exactly how batch-1 signals "this field could not be encrypted".

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use Storable qw(dclone);
use Cwd qw(abs_path);
use File::Temp qw(tempdir);

our @WMESSAGES;     # captured _wMessage() texts - no real dialog ever opens
our $DESTROYED;     # wait-window destroy counter
our $CHOOSER_FILE;  # path the fake file chooser will "accept"

my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    require File::Temp;
    $tmp = File::Temp::tempdir('asbru_exporter_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

require PACCryptStore;
require PACConfig;    # pulls Gtk3 '-init' - loads fine under WSLg

# ---------------------------------------------------------------------------
# Stubs: dialogs, file chooser, Gdk cursors
# ---------------------------------------------------------------------------
{
    no warnings qw(redefine once);
    *PACConfig::_wMessage = sub {
        push @WMESSAGES, defined $_[1] ? $_[1] : '';
        return FakeWaitWindow->new();
    };
    *PACConfig::_wConfirm = sub { return 1; };
    *Gtk3::FileChooserDialog::new = sub {
        return bless { file => $CHOOSER_FILE }, 'FakeChooser';
    };
    *Gtk3::Gdk::Cursor::new = sub {
        return bless { name => $_[1] }, 'Gtk3::Gdk::Cursor';
    };
}

package FakeWaitWindow;
sub new     { return bless {}, shift; }
sub destroy { $main::DESTROYED++; return 1; }

package FakeChooser;
sub run                           { return 'accept'; }
sub get_filename                  { return $_[0]{file}; }
sub destroy                       { return 1; }
sub set_do_overwrite_confirmation { return 1; }
sub set_current_folder            { return 1; }
sub set_current_name              { return 1; }

package FakeMainWin;
sub new {
    my ($cls) = @_;
    return bless { gdk => FakeGdkWin->new() }, $cls;
}
sub get_window { return $_[0]{gdk}; }

package FakeGdkWin;
sub new        { return bless { cursors => [] }, shift; }
sub set_cursor { push @{ $_[0]{cursors} }, $_[1]; return 1; }

package main;

# ---------------------------------------------------------------------------
# Fixture: the connection in its lazy in-memory shape - plaintext secrets
# WITHOUT _crypt markers, i.e. pending for cipher_pending().  The defaults
# deliberately miss language/theme/version/...: _cfgSanityCheck() adds them
# to the COPY only; if the live cfg grows them, the export mutated it (the
# old behaviour this fix removes).
# ---------------------------------------------------------------------------
sub fixture_cfg {
    return {
        defaults => {
            'sudo password' => 'plain-sudo-secret',
        },
        environments => {
            e1 => {
                name       => 'ExpTarget',
                method     => 'ssh',
                ip         => '10.1.1.1',
                pass       => 'plain-pass-secret',
                passphrase => '',
                expect => [
                    { expect => 'prompt1', send => 'plain-send-secret',
                      hidden => '1', active => 1 },
                ],
                variables => [],
                children  => {},
            },
        },
        tmp => { changed => 0 },
    };
}

sub fake_config_obj {
    my ($cfg) = @_;
    return bless {
        _CFG          => $cfg,
        _WINDOWCONFIG => FakeMainWin->new(),
    }, 'PACConfig';
}

# True when the tree carries a '_crypt' marker anywhere.
sub find_crypt {
    my ($node) = @_;
    return 0 unless ref $node;
    if (ref $node eq 'HASH') {
        return 1 if exists $node->{_crypt};
        for my $k (keys %$node) {
            return 1 if find_crypt($node->{$k});
        }
    } elsif (ref $node eq 'ARRAY') {
        for my $e (@$node) {
            return 1 if find_crypt($e);
        }
    }
    return 0;
}

# True when the tree carries the exact scalar $value anywhere.
sub contains_value {
    my ($node, $value) = @_;
    return 0 unless ref $node;
    if (ref $node eq 'HASH') {
        for my $k (keys %$node) {
            return 1 if !ref $node->{$k} && $node->{$k} eq $value;
            return 1 if contains_value($node->{$k}, $value);
        }
    } elsif (ref $node eq 'ARRAY') {
        for my $e (@$node) {
            return 1 if !ref $e && $e eq $value;
            return 1 if contains_value($e, $value);
        }
    }
    return 0;
}

sub cursors_of {
    my ($self) = @_;
    return [ map { $_->{name} } @{ $self->{_WINDOWCONFIG}{gdk}{cursors} } ];
}

#####################################################################
# 1. Explicit file, perl format: copy-only export, legacy return parity
#####################################################################

subtest 'export writes a ciphered marker-free copy and leaves the live cfg lazy' => sub {
    @WMESSAGES = ();
    $DESTROYED = 0;
    my $cfg      = fixture_cfg();
    my $snapshot = dclone($cfg);
    my $self     = fake_config_obj($cfg);
    my $file     = "$tmp/export_ok.dumper";

    is(PACConfig::_exporter($self, 'perl', $file), $file,
        'legacy parity: the return value is the file name');
    ok(-e $file, 'the export file was created');

    open my $raw, '<', $file or BAIL_OUT("cannot read $file: $!");
    my $raw_text = do { local $/; <$raw> };
    close $raw;
    unlike($raw_text, qr/_crypt/, 'the file contains no _crypt marker');

    my $dumped = do $file;
    ok(ref $dumped eq 'HASH', 'the file parses as a Perl data structure');

    ok(PACCryptStore::looks_cipher($dumped->{environments}{e1}{pass}),
        'the exported pass is ciphertext');
    ok(PACCryptStore::looks_cipher($dumped->{environments}{e1}{expect}[0]{send}),
        'the hidden expect send is ciphertext');
    ok(PACCryptStore::looks_cipher($dumped->{defaults}{'sudo password'}),
        'the sudo password is ciphertext');
    ok(!find_crypt($dumped), 'no _crypt marker anywhere in the exported cfg');
    for my $pt ('plain-pass-secret', 'plain-sudo-secret', 'plain-send-secret') {
        ok(!contains_value($dumped, $pt), "no plaintext '$pt' in the exported cfg");
        ok(index($raw_text, $pt) < 0, "no plaintext '$pt' in the raw file");
    }
    is($dumped->{'__PAC__EXPORTED__FULL__'}, 1, 'the full-export flag is set');
    is($dumped->{defaults}{language}, 'auto',
        'the sanity check normalized the COPY (language added)');
    ok(exists $dumped->{environments}{__PAC_SHELL__},
        'the sanity check added PACShell to the COPY');

    # The live cfg is untouched: no ciphering, no markers, no sanity keys.
    is_deeply($cfg, $snapshot, 'the live cfg is byte-identical after the export');
    is($cfg->{environments}{e1}{pass}, 'plain-pass-secret',
        'the live pass is still plaintext (lazy state)');
    ok(!exists $cfg->{defaults}{language},
        'the sanity check did not add keys to the live cfg');
    ok(!exists $cfg->{environments}{e1}{_crypt},
        'no markers were added to the live cfg');

    is(scalar @WMESSAGES, 0, 'the explicit-file success path stays silent');
    is($DESTROYED, 0, 'no wait window was created (explicit file)');
    is_deeply(cursors_of($self), ['left-ptr'],
        'the cleanup reset the cursor to left-ptr');
};

#####################################################################
# 2. YAML format (the menu / PACScripts path): same copy-only contract
#####################################################################

subtest 'yaml export follows the same copy-only contract' => sub {
    @WMESSAGES = ();
    my $cfg      = fixture_cfg();
    my $snapshot = dclone($cfg);
    my $self     = fake_config_obj($cfg);
    my $file     = "$tmp/export_ok.yml";

    is(PACConfig::_exporter($self, 'yaml', $file), $file,
        'the return value is the file name');
    ok(-e $file, 'the YAML file was created');

    open my $raw, '<', $file or BAIL_OUT("cannot read $file: $!");
    my $raw_text = do { local $/; <$raw> };
    close $raw;
    unlike($raw_text, qr/_crypt/, 'the YAML file contains no _crypt marker');
    for my $pt ('plain-pass-secret', 'plain-sudo-secret', 'plain-send-secret') {
        ok(index($raw_text, $pt) < 0, "no plaintext '$pt' in the YAML file");
    }

    my $dumped = eval { YAML::XS::LoadFile($file) };
    ok(ref $dumped eq 'HASH', 'the YAML file loads') or diag("load error: $@");
    ok(PACCryptStore::looks_cipher($dumped->{environments}{e1}{pass}),
        'the exported pass is ciphertext');
    ok(!find_crypt($dumped), 'no _crypt marker in the loaded YAML');

    is_deeply($cfg, $snapshot, 'the live cfg is byte-identical after the YAML export');
};

#####################################################################
# 3. Cipher failure: the export is cancelled, the live cfg stays intact
#####################################################################

subtest 'a cipher failure cancels the export: no file, silent on the explicit path, live intact' => sub {
    @WMESSAGES = ();
    $DESTROYED = 0;
    my $cfg      = fixture_cfg();
    my $snapshot = dclone($cfg);
    my $self     = fake_config_obj($cfg);
    my $file     = "$tmp/export_fail.dumper";

    my $ret;
    {
        no warnings qw(redefine once);
        local *PACCryptStore::_encrypt = sub { return undef; };
        $ret = PACConfig::_exporter($self, 'perl', $file);
    }
    is($ret, $file, 'legacy parity on failure: the file name is still returned');
    ok(!-e $file, 'the file was never created');

    is_deeply($cfg, $snapshot, 'the live cfg is byte-identical');
    is($cfg->{environments}{e1}{pass}, 'plain-pass-secret',
        'the live pass is untouched');
    ok(!exists $cfg->{environments}{e1}{_crypt},
        'no markers were added to the live cfg');

    # Legacy parity (review M1): explicit-file callers - the quit sequence
    # and $PAC{cfg_export} - get NO modal dialog on cipher failure; the
    # diagnostic goes to STDERR only.  The GUI path is covered in subtest 5.
    is(scalar @WMESSAGES, 0,
        'the explicit-file cipher failure stays silent (no modal on quit/script paths)');
    is($DESTROYED, 0, 'no wait window on the explicit-file path');
};

#####################################################################
# 4. Cipher failure leaves a pre-existing export file untouched
#####################################################################

subtest 'a cipher failure leaves a pre-existing export file untouched' => sub {
    my $file = "$tmp/export_pre.dumper";
    open my $fh, '>', $file or BAIL_OUT("cannot write $file: $!");
    print $fh "SENTINEL - previous export\n";
    close $fh;

    my $cfg  = fixture_cfg();
    my $self = fake_config_obj($cfg);
    {
        no warnings qw(redefine once);
        local *PACCryptStore::_encrypt = sub { return undef; };
        PACConfig::_exporter($self, 'perl', $file);
    }

    open my $in, '<', $file or BAIL_OUT("cannot read $file: $!");
    my $content = do { local $/; <$in> };
    close $in;
    is($content, "SENTINEL - previous export\n",
        'the pre-existing file is byte-identical');
};

#####################################################################
# 5. File-chooser path: the wait window lifecycle on every exit
#####################################################################

subtest 'the file-chooser path destroys the wait window on every exit' => sub {
    # Never spin the real GTK event loop inside a test (review m4).
    local *Gtk3::events_pending = sub { return 0 };

    # 5a: success through the chooser
    @WMESSAGES = ();
    $DESTROYED = 0;
    my $cfg  = fixture_cfg();
    my $snap = dclone($cfg);
    my $self = fake_config_obj($cfg);
    $CHOOSER_FILE = "$tmp/export_chooser_ok.dumper";

    PACConfig::_exporter($self, 'perl');
    ok(-e $CHOOSER_FILE, 'the chooser path wrote the file');
    is($DESTROYED, 1, 'the wait window was destroyed exactly once');
    is(scalar @WMESSAGES, 2, 'wait message + success message');
    like($WMESSAGES[0], qr/being created/, 'the wait message was shown');
    like($WMESSAGES[1], qr/succesfully saved/, 'the success message was shown');
    is_deeply($cfg, $snap, 'the live cfg is byte-identical');
    is_deeply(cursors_of($self), ['watch', 'left-ptr'],
        'the watch cursor was reset to left-ptr');

    # 5b: cipher failure through the chooser
    @WMESSAGES = ();
    $DESTROYED = 0;
    $CHOOSER_FILE = "$tmp/export_chooser_fail.dumper";
    {
        no warnings qw(redefine once);
        local *PACCryptStore::_encrypt = sub { return undef; };
        PACConfig::_exporter($self, 'perl');
    }
    ok(!-e $CHOOSER_FILE, 'no file on cipher failure');
    is($DESTROYED, 1, 'the wait window was destroyed on the failure path too');
    is(scalar @WMESSAGES, 2, 'wait message + generic error message');
    like($WMESSAGES[1], qr/Could not encrypt all secrets/,
        'the generic error was shown');
    unlike($WMESSAGES[1], qr/plain-pass-secret|plain-sudo-secret|plain-send-secret/,
        'the generic error carries no secret values');
};

#####################################################################
# 6. Dump failure: the dynamic error text is markup-escaped (review m3)
#####################################################################

subtest 'a dump failure reports a markup-escaped error text' => sub {
    local *Gtk3::events_pending = sub { return 0 };
    @WMESSAGES = ();
    $DESTROYED = 0;
    my $cfg  = fixture_cfg();
    my $snap = dclone($cfg);
    my $self = fake_config_obj($cfg);
    # Nonexistent directory: open() inside the dumper fails and dies with
    # the file name embedded in the error text - markup characters and all.
    $CHOOSER_FILE = "$tmp/no_such_dir/<b>x</b>.dumper";

    PACConfig::_exporter($self, 'perl');

    ok(!-e $CHOOSER_FILE, 'no file was written');
    is($DESTROYED, 1, 'the wait window was destroyed');
    is(scalar @WMESSAGES, 2, 'wait message + error message');
    my ($err) = grep { /Could not save/ } @WMESSAGES;
    ok($err, 'the user is notified about the dump failure');
    like($err, qr/&lt;b&gt;x&lt;\/b&gt;/,
        'the file name is markup-escaped in the message');
    unlike($err, qr/<b>x<\/b>/,
        'no raw <b> tag from the file name reaches the markup message');
    is_deeply($cfg, $snap, 'the live cfg is byte-identical');
};

done_testing();