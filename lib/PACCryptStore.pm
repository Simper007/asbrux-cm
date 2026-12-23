package PACCryptStore;

###############################################################################
# This file is part of AsbruX Connection Manager
#
# Copyright (C) 2026 Artem Naumov <simper@outlook.com>
#
# AsbruX Connection Manager is free software: you can redistribute it and/or
# modify it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# AsbruX Connection Manager is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License version 3
# along with AsbruX Connection Manager.
# If not, see <http://www.gnu.org/licenses/gpl-3.0.html>.
##############

# Lazy-crypt store for the in-memory configuration.
#
# The configuration keeps every secret field encrypted on disk, but decoding
# the whole profile at startup costs one PBKDF2-SHA256 (100k iterations) call
# per field (~0.15 s each), which turns a 200-connection profile into tens of
# seconds of pure CPU on every load and every save.  This module tracks WHICH
# secret fields are still ciphertext ("marked") and which are plaintext, so
# the expensive work happens only where it is actually needed:
#
#   - load:   mark_all() tags every ciphertext field WITHOUT any crypto;
#   - use:    decrypt_env()/decrypt_defaults()/decrypt_all() decode one
#             connection (or the defaults) on demand and clear the markers;
#   - save:   cipher_pending() encrypts ONLY the fields that are not marked
#             (plaintext entered by the user, imported values, bulk edits);
#             a field whose encryption fails keeps its value, stays pending
#             and is counted (cipher_error_count()) so callers can cancel
#             the write instead of storing plaintext;
#             then the write sequence is
#                 cipher_pending($cfg) -> strip($cfg) -> write -> mark_all($cfg)
#             (strip() removes the markers so nothing leaks to disk; the
#             final mark_all() restores the ciphertext+marker invariant
#             without any crypto, so the next save stays cheap).
#
# The markers live inside the configuration records themselves (key
# '_crypt'), so they travel with dclone()/clone/paste operations and stay
# aligned with the records they describe.  They are ALWAYS stripped before
# anything is written to disk (nfreeze, YAML, dumper, remote copies).
#
# Field inventory (mirrors PACUtils::_cipherCFG / _decipherCFG exactly):
#   defaults:
#     'sudo password'
#     'keepass'{'password'}              (when keepass is defined)
#     'global variables'{$var}{'value'} (when hidden eq '1')
#   environments{$uuid}:
#     'pass'
#     'passphrase'
#     'expect'[$i]{'send'}              (when hidden eq '1')
#     'variables'[$i]{'txt'}            (when hide eq '1')
#
# Marker layout (all under the record's own '_crypt' sub-hash):
#   defaults:
#     _crypt{'sudo password'}        = 1
#     _crypt{'keepass password'}     = 1
#     _crypt{'global variables'}{$var} = 1
#   environments{$uuid}:
#     _crypt{'pass'}                 = 1
#     _crypt{'passphrase'}           = 1
#     _crypt{'expect'}{$i}           = 1   (array index of the entry)
#     _crypt{'variables'}{$i}        = 1   (array index of the entry)
#
# Invariant: a field is marked 1  <=>  its value is ciphertext.  Empty values
# are never marked (encrypt_hex('') is '', exactly like the legacy path).
# mark_all() is content-driven, so it also clears markers left stale by a
# consumer that changed a value without going through decrypt_*();
# cipher_pending() re-encrypts a marked field whose value is no longer
# ciphertext, which keeps that invariant self-healing.
#
# The encode/decode semantics of the legacy PACUtils::_cipherCFG /
# _decipherCFG are reproduced byte for byte, including the asymmetry where
# 'expect'->{'send'} and 'variables'->{'txt'} are encrypted with an UTF-8
# encode but decrypted WITHOUT the matching decode (a pre-existing quirk that
# must not change here; fixing it is a separate task).
#
# One deliberate difference from the legacy path: when decryption fails, the
# ciphertext and its marker are KEPT and an ERROR line is printed, instead of
# the legacy eval silently wiping the field to ''.

use strict;
use warnings;
use utf8;

use Encode qw(encode decode);
use PACCryptoCompat;

use Exporter 'import';
our @EXPORT_OK = qw(
    looks_cipher
    mark_all
    mark_env
    pending_count
    cipher_pending
    cipher_error_count
    strip
    has_markers
    decrypt_env
    decrypt_defaults
    decrypt_global_variables
    decrypt_all
);

# Same key and migration mode as PACUtils' $CIPHER, so ciphertexts produced
# here are readable by the legacy paths and vice versa.  The salt accessor is
# a compatibility no-op in PACCryptoCompat (salts are random and per-field),
# but the call is kept so both paths configure the cipher object identically.
my $CIPHER;

# Per-attempt failure counters: one stack slot per in-flight cipher_pending()
# call, each holding how many secret fields could not be encrypted (their
# _encrypt() returned undef) in that attempt.  A top-level call reuses a single
# slot (reset on entry); a re-entrant (nested) call pushes its own slot, so it
# can never reset the outer attempt's tally - the outer caller's
# cipher_error_count() still reports its own failures.  $cipher_depth tracks
# how many cipher_pending() calls are in flight so each attempt hands its slot
# back on exit - on EVERY path, a die from the body included (cipher_pending()
# releases the slot after its eval), so a crashed attempt can never wedge the
# counter stack for the next one.  cipher_error_count() reports the innermost
# in-flight attempt, or the most recent top-level one once every call has
# returned, so a caller can cancel a write instead of putting plaintext on disk.
my @CIPHER_ERRORS;
my $cipher_depth = 0;

sub _cipher {
    return $CIPHER if $CIPHER;
    $CIPHER = PACCryptoCompat->new(
        -key       => 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)',
        -migration => 1,
    ) or die "ERROR: Failed to initialize crypto system";
    $CIPHER->salt(pack('Q', '12345678')) unless $CIPHER->salt();
    return $CIPHER;
}

# Heuristic for data of unknown provenance (imported YAML, hand-edited
# configs).  Modern encrypt_hex() output is always lowercase hex of at least
# 96 characters (16-byte salt + 16-byte IV + at least one 16-byte AES block);
# legacy Blowfish-era ciphertexts are at least 16 hex characters (8-byte
# block).  The floor of 16 therefore catches both formats.  A value that is
# plain text but happens to be >=16 hex characters is a false positive: it
# gets marked, its decryption fails, and decrypt_*() keeps the value and logs
# ERROR - harmless and visible, unlike a missed ciphertext which would be
# re-encrypted (double-encrypted) on the next save.
sub looks_cipher {
    my ($value) = @_;
    return 0 unless defined $value && length $value;
    return 0 unless $value =~ /\A[0-9a-fA-F]+\z/;
    return 0 if length($value) % 2;
    return 0 if length($value) < 16;
    return 1;
}

# ---------------------------------------------------------------------------
# Marker access helpers.  Reads never autovivify intermediate hashes; writes
# create them as needed.  @path always starts with '_crypt'.
# ---------------------------------------------------------------------------

sub _marker_at {
    my ($record, @path) = @_;
    my $node = $record;
    for my $i (0 .. $#path - 1) {
        return undef unless ref $node eq 'HASH';
        $node = $node->{$path[$i]};
    }
    return undef unless ref $node eq 'HASH';
    return $node->{$path[-1]};
}

sub _set_marker_at {
    my ($record, @path) = @_;
    return 0 unless ref $record eq 'HASH';
    my $key = pop @path;
    my $node = $record;
    for my $p (@path) {
        $node->{$p} = {} unless ref $node->{$p} eq 'HASH';
        $node = $node->{$p};
    }
    $node->{$key} = 1;
    return 1;
}

sub _clear_marker_at {
    my ($record, @path) = @_;
    return 0 unless @path;
    my $key = pop @path;
    my $node = $record;
    for my $p (@path) {
        return 0 unless ref $node eq 'HASH';
        $node = $node->{$p};
    }
    return 0 unless ref $node eq 'HASH';
    return delete $node->{$key} ? 1 : 0;
}

sub _drop_empty_crypt {
    my ($record) = @_;
    return unless ref $record eq 'HASH';
    if (exists $record->{_crypt}
        && ref $record->{_crypt} eq 'HASH'
        && !%{$record->{_crypt}}) {
        delete $record->{_crypt};
    }
    return;
}

# ---------------------------------------------------------------------------
# Marking (no crypto)
# ---------------------------------------------------------------------------

sub mark_all {
    my ($cfg) = @_;
    return 0 unless ref $cfg eq 'HASH';

    my $marked = _mark_defaults($cfg->{'defaults'});

    my $envs = $cfg->{'environments'};
    if (ref $envs eq 'HASH') {
        foreach my $uuid (keys %$envs) {
            my $env = $envs->{$uuid};
            next unless ref $env eq 'HASH';
            next if $uuid =~ /^HASH/;         # legacy junk key (deleted on save)
            next if $env->{'_is_group'};      # groups carry no secrets
            $marked += _mark_env($env);
        }
    }

    return $marked;
}

sub mark_env {
    my ($cfg, $uuid) = @_;
    return 0 unless ref $cfg eq 'HASH';
    my $env = $cfg->{'environments'}{$uuid};
    return 0 unless ref $env eq 'HASH';
    return _mark_env($env);
}

sub _mark_defaults {
    my ($d) = @_;
    return 0 unless ref $d eq 'HASH';

    my $marked = 0;
    $marked += _mark_field($d, 'sudo password');

    if (ref $d->{'keepass'} eq 'HASH') {
        my $v = $d->{'keepass'}{password};
        if (defined $v && length $v && looks_cipher($v)) {
            _set_marker_at($d, '_crypt', 'keepass password');
            $marked++;
        } else {
            _clear_marker_at($d, '_crypt', 'keepass password');
        }
    }

    my $gv = $d->{'global variables'};
    if (ref $gv eq 'HASH') {
        foreach my $var (keys %$gv) {
            my $h = $gv->{$var};
            next unless ref $h eq 'HASH';
            my $v = ($h->{'hidden'} // '') eq '1' ? $h->{value} : undef;
            if (defined $v && length $v && looks_cipher($v)) {
                _set_marker_at($d, '_crypt', 'global variables', $var);
                $marked++;
            } else {
                _clear_marker_at($d, '_crypt', 'global variables', $var);
            }
        }
        _prune_subhash($d, 'global variables');
    }

    _drop_empty_crypt($d);
    return $marked;
}

sub _mark_env {
    my ($env) = @_;

    my $marked = 0;
    $marked += _mark_field($env, 'pass');
    $marked += _mark_field($env, 'passphrase');
    $marked += _mark_indexed($env, 'expect', 'send', 'hidden');
    $marked += _mark_indexed($env, 'variables', 'txt', 'hide');

    _drop_empty_crypt($env);
    return $marked;
}

# Marker for a top-level field of the record itself: _crypt{$field}.
sub _mark_field {
    my ($record, $field) = @_;
    my $v = $record->{$field};
    if (defined $v && length $v && looks_cipher($v)) {
        _set_marker_at($record, '_crypt', $field);
        return 1;
    }
    _clear_marker_at($record, '_crypt', $field);
    return 0;
}

# Markers for entries of an array field, keyed by array index:
# _crypt{$arr_key}{$i}.  Entries whose hidden flag is not '1' (or that are no
# longer present) get their markers cleared, so mark_all() is self-healing.
sub _mark_indexed {
    my ($env, $arr_key, $field, $hide_key) = @_;
    my $arr = $env->{$arr_key};
    return 0 unless ref $arr eq 'ARRAY';

    my $marked = 0;
    for my $i (0 .. $#$arr) {
        my $h = $arr->[$i];
        next unless ref $h eq 'HASH';
        my $v = ($h->{$hide_key} // '') eq '1' ? $h->{$field} : undef;
        if (defined $v && length $v && looks_cipher($v)) {
            _set_marker_at($env, '_crypt', $arr_key, $i);
            $marked++;
        } else {
            _clear_marker_at($env, '_crypt', $arr_key, $i);
        }
    }

    # Drop markers for array slots that no longer exist.
    _prune_subhash($env, $arr_key, $#$arr);

    return $marked;
}

# Remove stale keys of an _crypt sub-hash: markers for indices beyond the
# current end of the array (max_idx), or the whole empty sub-hash.
sub _prune_subhash {
    my ($record, $sub_key, $max_idx) = @_;
    my $crypt = $record->{_crypt};
    return unless ref $crypt eq 'HASH';
    my $sub = $crypt->{$sub_key};
    return unless ref $sub eq 'HASH';
    if (defined $max_idx) {
        foreach my $k (keys %$sub) {
            delete $sub->{$k} if $k > $max_idx;
        }
    }
    delete $crypt->{$sub_key} unless %$sub;
    return;
}

# ---------------------------------------------------------------------------
# Pending work / encryption (save path)
# ---------------------------------------------------------------------------

# A field needs encryption when it is not marked, or when it is marked but
# its value is no longer ciphertext (a consumer replaced it without clearing
# the marker).  Marked + ciphertext is skipped: re-encrypting it would
# destroy the password.  Empty values are never encrypted (legacy parity:
# encrypt_hex('') is '').
sub _needs_cipher {
    my ($marked, $v) = @_;
    return 0 unless defined $v && length $v;
    return 1 unless $marked;
    return 0 if looks_cipher($v);
    return 1;
}

sub pending_count {
    my ($cfg) = @_;
    return 0 unless ref $cfg eq 'HASH';

    my $n = 0;
    my $d = $cfg->{'defaults'};
    if (ref $d eq 'HASH') {
        $n += _needs_cipher(_marker_at($d, '_crypt', 'sudo password'),
                            $d->{'sudo password'}) ? 1 : 0;
        if (ref $d->{'keepass'} eq 'HASH') {
            $n += _needs_cipher(_marker_at($d, '_crypt', 'keepass password'),
                                $d->{'keepass'}{password}) ? 1 : 0;
        }
        my $gv = $d->{'global variables'};
        if (ref $gv eq 'HASH') {
            foreach my $var (keys %$gv) {
                my $h = $gv->{$var};
                next unless ref $h eq 'HASH';
                next unless ($h->{'hidden'} // '') eq '1';
                $n += _needs_cipher(_marker_at($d, '_crypt', 'global variables', $var),
                                    $h->{value}) ? 1 : 0;
            }
        }
    }

    my $envs = $cfg->{'environments'};
    if (ref $envs eq 'HASH') {
        foreach my $uuid (keys %$envs) {
            my $env = $envs->{$uuid};
            next unless ref $env eq 'HASH';
            next if $uuid =~ /^HASH/;
            next if $env->{'_is_group'};
            $n += _env_pending_count($env);
        }
    }

    return $n;
}

sub _env_pending_count {
    my ($env) = @_;
    my $n = 0;
    $n += _needs_cipher(_marker_at($env, '_crypt', 'pass'), $env->{pass}) ? 1 : 0;
    $n += _needs_cipher(_marker_at($env, '_crypt', 'passphrase'), $env->{passphrase}) ? 1 : 0;

    my $arr = $env->{expect};
    if (ref $arr eq 'ARRAY') {
        for my $i (0 .. $#$arr) {
            my $h = $arr->[$i];
            next unless ref $h eq 'HASH';
            next unless ($h->{'hidden'} // '') eq '1';
            $n += _needs_cipher(_marker_at($env, '_crypt', 'expect', $i),
                                $h->{send}) ? 1 : 0;
        }
    }

    my $vars = $env->{variables};
    if (ref $vars eq 'ARRAY') {
        for my $i (0 .. $#$vars) {
            my $h = $vars->[$i];
            next unless ref $h eq 'HASH';
            next unless ($h->{'hide'} // '') eq '1';
            $n += _needs_cipher(_marker_at($env, '_crypt', 'variables', $i),
                                $h->{txt}) ? 1 : 0;
        }
    }

    return $n;
}

sub cipher_pending {
    my ($cfg, %opt) = @_;

    # This attempt gets its own counter slot (see @CIPHER_ERRORS above): a
    # top-level call starts a single clean slot, a re-entrant (nested) call
    # pushes its own so it cannot reset the outer attempt's tally.
    if ($cipher_depth == 0) {
        @CIPHER_ERRORS = (0);
    } else {
        push @CIPHER_ERRORS, 0;
    }
    $cipher_depth++;

    # The body runs inside an eval so the slot is handed back on EVERY path -
    # including a die from _cipher() (crypto init failure) or from a progress
    # callback that pumps the GTK loop.  A died body used to leave
    # $cipher_depth >= 1 and its slot on the stack: every later attempt then
    # pushed/popped against the stale slot instead of starting clean, so
    # cipher_error_count() reported the dead attempt's tally - a zero slot
    # lets plaintext secrets reach disk, a non-zero one cancels every later
    # save.  The die is re-raised after the slot is released, so the failure
    # still aborts the write.
    my $ret;
    my $ok = eval { $ret = _cipher_pending_body($cfg, %opt); 1 };
    my $err = $@;

    _cipher_attempt_done();

    die $err unless $ok;
    return $ret;
}

# The ciphering pass itself; always runs inside cipher_pending()'s eval, so
# it must NOT hand the counter slot back - releasing it on every path, a die
# included, is the wrapper's job.  Returns the number of fields encrypted.
sub _cipher_pending_body {
    my ($cfg, %opt) = @_;

    unless (ref $cfg eq 'HASH') {
        return 0;
    }

    my $progress = $opt{progress};
    my $chunk    = $opt{chunk} // 25;
    my $cipher   = _cipher();
    my $done     = 0;
    my $total    = pending_count($cfg);

    my $on_cipher = sub {
        $done++;
        $progress->($done, $total) if $progress && ($done % $chunk == 0);
    };

    my $d = $cfg->{'defaults'};
    if (ref $d eq 'HASH') {
        _cipher_field($d, 'sudo password', $cipher, $on_cipher);

        if (ref $d->{'keepass'} eq 'HASH') {
            my $kp = $d->{'keepass'};
            if (_needs_cipher(_marker_at($d, '_crypt', 'keepass password'),
                              $kp->{password})) {
                my $out = _encrypt($kp->{password}, $cipher);
                if (defined $out) {
                    $kp->{password} = $out;
                    _set_marker_at($d, '_crypt', 'keepass password');
                    $on_cipher->();
                } else {
                    $CIPHER_ERRORS[-1]++;
                }
            }
        }

        my $gv = $d->{'global variables'};
        if (ref $gv eq 'HASH') {
            foreach my $var (keys %$gv) {
                my $h = $gv->{$var};
                next unless ref $h eq 'HASH';
                next unless ($h->{'hidden'} // '') eq '1';
                next unless _needs_cipher(_marker_at($d, '_crypt', 'global variables', $var),
                                          $h->{value});
                my $out = _encrypt($h->{value}, $cipher);
                if (defined $out) {
                    $h->{value} = $out;
                    _set_marker_at($d, '_crypt', 'global variables', $var);
                    $on_cipher->();
                } else {
                    $CIPHER_ERRORS[-1]++;
                }
            }
        }
    }

    my $envs = $cfg->{'environments'};
    if (ref $envs eq 'HASH') {
        foreach my $uuid (keys %$envs) {
            my $env = $envs->{$uuid};
            next unless ref $env eq 'HASH';
            if ($uuid =~ /^HASH/) {
                # Legacy junk key: _cipherCFG deletes the whole entry.
                delete $envs->{$uuid};
                next;
            }
            if ($env->{'_is_group'}) {
                # Groups carry no secrets: _cipherCFG deletes a stray 'pass'.
                delete $env->{pass};
                next;
            }
            _cipher_env($env, $cipher, $on_cipher);
        }
    }

    # Final completion tick, but only when the last per-chunk callback did
    # not already report the total.  With chunk => 1 (the save path) every
    # save ends with $done == $total && $total % $chunk == 0, so the
    # unconditional call below used to fire a duplicate 100% refresh of the
    # progress dialog on EVERY save - each _wProgress() call re-sets the
    # title, markup and bar text and drains the GTK event queue (review
    # follow-up).  When encryption failures left $done < $total the final
    # tick is still needed to bring the bar to the end.
    $progress->($total, $total)
        if $progress && $total && !($done == $total && $total % $chunk == 0);
    return $done;
}

# Hand back this attempt's counter slot.  A nested attempt pops its slot so
# the outer attempt's tally becomes the top again; the top-level attempt keeps
# its slot as the result cipher_error_count() reports.  cipher_pending()
# calls this after its eval, so the slot is released on every path - a die
# from the body included.
sub _cipher_attempt_done {
    my $was_top = ($cipher_depth == 1);
    $cipher_depth--;
    pop @CIPHER_ERRORS unless $was_top;
}

# Number of secret fields whose encryption failed in the current cipher
# attempt: the innermost in-flight cipher_pending() call, or - once every call
# has returned - the most recent top-level one (each top-level attempt starts
# from a clean count).  0 means every pending field was encrypted; a non-zero
# count means those fields are still plaintext, so callers must NOT write the
# configuration to disk yet - a retry re-encrypts them (failed fields stay
# pending by design).  After a die (crypto init failure, a progress callback
# dying) the slot is handed back as the top-level result, so this reports the
# dead attempt's tally - the die itself is the failure signal.  The count is
# consulted only AFTER the crypto operation returned normally - _cipherCFG()'s
# `cipher_error_count() > 0 ? 0 : 1`, or a direct cipher_pending() caller (the
# export path) reading it right after the call.  A die propagates out before
# any of those reads, so the write/export aborts on the exception instead of
# consulting the count.
sub cipher_error_count {
    return @CIPHER_ERRORS ? $CIPHER_ERRORS[-1] : 0;
}

sub _cipher_env {
    my ($env, $cipher, $on_cipher) = @_;

    _cipher_field($env, 'pass', $cipher, $on_cipher);
    _cipher_field($env, 'passphrase', $cipher, $on_cipher);
    _cipher_indexed($env, $cipher, $on_cipher, 'expect', 'send', 'hidden');
    _cipher_indexed($env, $cipher, $on_cipher, 'variables', 'txt', 'hide');

    return 1;
}

# Marker for a top-level field of the record itself: _crypt{$field}.
sub _cipher_field {
    my ($record, $field, $cipher, $on_cipher) = @_;
    my $v = $record->{$field};
    return 0 unless _needs_cipher(_marker_at($record, '_crypt', $field), $v);
    my $out = _encrypt($v, $cipher);
    if (!defined $out) {
        # Keep the current value and set no marker: the field stays pending,
        # so the next attempt retries it (retry-safe by construction).
        $CIPHER_ERRORS[-1]++;
        return 0;
    }
    $record->{$field} = $out;
    _set_marker_at($record, '_crypt', $field);
    $on_cipher->() if $on_cipher;
    return 1;
}

# Markers for array entries, keyed by array index: _crypt{$arr_key}{$i}.
sub _cipher_indexed {
    my ($env, $cipher, $on_cipher, $arr_key, $field, $hide_key) = @_;
    my $arr = $env->{$arr_key};
    return 0 unless ref $arr eq 'ARRAY';

    my $n = 0;
    for my $i (0 .. $#$arr) {
        my $h = $arr->[$i];
        next unless ref $h eq 'HASH';
        next unless ($h->{$hide_key} // '') eq '1';
        next unless _needs_cipher(_marker_at($env, '_crypt', $arr_key, $i),
                                  $h->{$field});
        my $out = _encrypt($h->{$field}, $cipher);
        if (!defined $out) {
            $CIPHER_ERRORS[-1]++;
            next;
        }
        $h->{$field} = $out;
        _set_marker_at($env, '_crypt', $arr_key, $i);
        $on_cipher->() if $on_cipher;
        $n++;
    }
    return $n;
}

# Returns the hex ciphertext, or undef on failure (the caller keeps the
# current value).  Encryption mirrors the legacy call exactly:
# encrypt_hex(encode('UTF-8', $value)).
sub _encrypt {
    my ($v, $cipher) = @_;
    my $out = eval { $cipher->encrypt_hex(encode('UTF-8', $v)) };
    if ($@ || !defined $out || $out eq '') {
        print STDERR "ERROR: could not encrypt secret field; keeping current value\n";
        return undef;
    }
    return $out;
}

# ---------------------------------------------------------------------------
# Decryption (on demand)
# ---------------------------------------------------------------------------

sub decrypt_env {
    my ($cfg, $uuid) = @_;
    return 0 unless ref $cfg eq 'HASH';
    my $env = $cfg->{'environments'}{$uuid};
    return 0 unless ref $env eq 'HASH';
    my $crypt = $env->{_crypt};
    return 0 unless ref $crypt eq 'HASH';

    my $n = 0;

    foreach my $field ('pass', 'passphrase') {
        next unless $crypt->{$field};
        if (_decrypt_field($env, $field, 'decode', "environments/$uuid/$field")) {
            delete $crypt->{$field};
            $n++;
        }
    }

    if (ref $crypt->{expect} eq 'HASH') {
        my $arr = $env->{'expect'};
        if (ref $arr eq 'ARRAY') {
            foreach my $i (sort { $a <=> $b } keys %{$crypt->{expect}}) {
                my $h = $arr->[$i];
                next unless ref $h eq 'HASH';
                next unless ($h->{'hidden'} // '') eq '1';
                if (_decrypt_field($h, 'send', 'raw', "environments/$uuid/expect/$i/send")) {
                    delete $crypt->{expect}{$i};
                    $n++;
                }
            }
            delete $crypt->{expect} unless %{$crypt->{expect}};
        }
    }

    if (ref $crypt->{variables} eq 'HASH') {
        my $arr = $env->{'variables'};
        if (ref $arr eq 'ARRAY') {
            foreach my $i (sort { $a <=> $b } keys %{$crypt->{variables}}) {
                my $h = $arr->[$i];
                next unless ref $h eq 'HASH';
                next unless ($h->{'hide'} // '') eq '1';
                if (_decrypt_field($h, 'txt', 'raw', "environments/$uuid/variables/$i/txt")) {
                    delete $crypt->{variables}{$i};
                    $n++;
                }
            }
            delete $crypt->{variables} unless %{$crypt->{variables}};
        }
    }

    _drop_empty_crypt($env);
    return $n;
}

# Decrypts the sudo password and the keepass password - the parts
# _decipherCFG() does even for a single uuid.  Global variables are NOT
# touched here (see decrypt_global_variables()), so that
# _decipherCFG($cfg, $uuid) keeps its legacy contract.
sub decrypt_defaults {
    my ($cfg) = @_;
    return 0 unless ref $cfg eq 'HASH';
    my $d = $cfg->{'defaults'};
    return 0 unless ref $d eq 'HASH';
    my $crypt = $d->{_crypt};
    return 0 unless ref $crypt eq 'HASH';

    my $n = 0;
    if ($crypt->{'sudo password'}
        && _decrypt_field($d, 'sudo password', 'decode', 'defaults/sudo password')) {
        delete $crypt->{'sudo password'};
        $n++;
    }
    if (ref $d->{'keepass'} eq 'HASH' && $crypt->{'keepass password'}
        && _decrypt_field($d->{'keepass'}, 'password', 'decode', 'defaults/keepass/password')) {
        delete $crypt->{'keepass password'};
        $n++;
    }

    _drop_empty_crypt($d);
    return $n;
}

sub decrypt_global_variables {
    my ($cfg) = @_;
    return 0 unless ref $cfg eq 'HASH';
    my $d = $cfg->{'defaults'};
    return 0 unless ref $d eq 'HASH';
    my $crypt = $d->{_crypt};
    return 0 unless ref $crypt eq 'HASH';
    return 0 unless ref $crypt->{'global variables'} eq 'HASH';

    my $gv = $d->{'global variables'};
    return 0 unless ref $gv eq 'HASH';

    my $n = 0;
    foreach my $var (keys %{$crypt->{'global variables'}}) {
        my $h = $gv->{$var};
        next unless ref $h eq 'HASH';
        next unless ($h->{'hidden'} // '') eq '1';
        if (_decrypt_field($h, 'value', 'decode', "defaults/global variables/$var/value")) {
            delete $crypt->{'global variables'}{$var};
            $n++;
        }
    }
    delete $crypt->{'global variables'} unless %{$crypt->{'global variables'}};

    _drop_empty_crypt($d);
    return $n;
}

sub decrypt_all {
    my ($cfg) = @_;
    return 0 unless ref $cfg eq 'HASH';

    my $n = decrypt_defaults($cfg);
    $n += decrypt_global_variables($cfg);

    my $envs = $cfg->{'environments'};
    if (ref $envs eq 'HASH') {
        foreach my $uuid (keys %$envs) {
            $n += decrypt_env($cfg, $uuid);
        }
    }

    return $n;
}

# mode: 'decode' -> decode('UTF-8', decrypt_hex($v))   (pass/passphrase and
#       the defaults, as the legacy _decipherCFG does)
#       'raw'    -> decrypt_hex(encode('UTF-8', $v))   (expect/variables: the
#       legacy asymmetry reproduced byte for byte)
# On failure the ciphertext is KEPT (the caller also keeps its marker) and an
# ERROR line goes to STDERR.  Returns 1 on success, 0 on failure/no-op.
sub _decrypt_field {
    my ($hash, $field, $mode, $where) = @_;
    my $v = $hash->{$field};
    return 0 unless defined $v && length $v;

    my $cipher = _cipher();
    my $out = eval {
        $mode eq 'decode'
            ? decode('UTF-8', $cipher->decrypt_hex($v))
            : $cipher->decrypt_hex(encode('UTF-8', $v));
    };
    if ($@ || !defined $out || $out eq '') {
        print STDERR "ERROR: could not decrypt '$where'; keeping encrypted value\n";
        return 0;
    }

    $hash->{$field} = $out;
    return 1;
}

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------

# Remove every '_crypt' marker from the whole configuration tree, so no
# service key ever reaches disk (nfreeze, YAML, dumper, remote copies).
sub strip {
    my ($cfg) = @_;
    _strip_node($cfg);
    return 1;
}

sub _strip_node {
    my ($node) = @_;
    return unless ref $node;

    if (ref $node eq 'HASH') {
        delete $node->{_crypt} if exists $node->{_crypt};
        _strip_node($_) for values %$node;
    } elsif (ref $node eq 'ARRAY') {
        _strip_node($_) for @$node;
    }
    return;
}

# True when any '_crypt' marker is still present anywhere in the tree.
# decrypt_*() delete a marker only when the field actually decrypted, so a
# surviving marker means that field is still ciphertext. Consumers that need a
# fail-closed guarantee after decrypt_all() - e.g. PACEdit's 'Get Command line'
# snapshot, which must never hand ciphertext to asbru_conn - use this instead
# of trusting the return count.
sub has_markers {
    my ($node) = @_;
    return 0 unless ref $node;

    if (ref $node eq 'HASH') {
        return 1 if exists $node->{_crypt};
        foreach my $v (values %$node) {
            return 1 if has_markers($v);
        }
    } elsif (ref $node eq 'ARRAY') {
        foreach my $e (@$node) {
            return 1 if has_markers($e);
        }
    }
    return 0;
}

1;
