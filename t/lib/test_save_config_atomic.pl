#!/usr/bin/perl
#
# Source-inspection guard for the BUG-05 fix in PACMain::_saveConfiguration:
# the save must run on a deep copy (the live config must never be left
# ciphered or half-normalised when something fails) and must persist through
# PACSafe::atomic_nstore (temp file + fsync + 0600 + rename) instead of a
# bare nstore straight into the working file.  It also guards the crypt
# batch-1 cancellation: when a secret field cannot be encrypted, the save is
# cancelled before atomic_nstore runs (no plaintext on disk, dirty flag kept,
# user notified), and the crypt batch-3 re-entrancy guard: _saveConfiguration
# is a thin wrapper that skips a nested call while another save is in flight,
# releases its flag on every exit and re-raises the original exception; the
# unchanged save body lives in _saveConfigurationLocked, and its tail clears
# the dirty flag directly instead of going through _setCFGChanged() (which
# would re-enter the guard and log a bogus skip on every auto-save).  The
# wrapper also implements the pending-save re-run: a change arriving
# mid-save is persisted by exactly one bounded re-run - unless the pass
# reported a failure (review pass, major), which is never re-run.
#
# PACMain pulls Gtk3 '-init' at compile time, so a functional test would need
# a display plus the whole crypto/GUI stack; this guard inspects the source
# text only - same pattern as test_asbru_conn_cmd_file.pl. A functional test
# (headless PACMain load, per t/lib/test_dumper_config_load.pl) is a
# documented follow-up.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use Test::More;

my $main_pm = File::Spec->catfile($Bin, '..', '..', 'lib', 'PACMain.pm');
ok(-f $main_pm, "PACMain.pm source found") or BAIL_OUT("missing $main_pm");

open my $fh, '<', $main_pm or BAIL_OUT("cannot read $main_pm: $!");
my $src = do { local $/; <$fh> };
close $fh;

# The save module must come from the reviewed primitives module.
like($src, qr/^use PACSafe;/m, "PACSafe is imported");

# Extract the re-entrancy guard wrapper and the save body (crypt review #5
# split the original sub into _saveConfiguration (guard) +
# _saveConfigurationLocked (unchanged body)); the closing brace sits in
# column 0 (nested blocks are indented), same extraction as the _hardClose
# guard.
my ($guard) = $src =~ /sub _saveConfiguration\s*\{(.*?)\n\}/s;
ok(defined $guard, "_saveConfiguration guard extracted")
    or BAIL_OUT("cannot extract _saveConfiguration guard");
my ($body) = $src =~ /sub _saveConfigurationLocked\s*\{(.*?)\n\}/s;
ok(defined $body, "_saveConfigurationLocked body extracted")
    or BAIL_OUT("cannot extract _saveConfigurationLocked body");

# 0. Re-entrancy guard (crypt review #5, batch 3): a nested call while
#    another save is in flight is skipped (INFO log, undef return, no
#    _setCFGChanged re-trigger), the flag is released on every exit
#    (exceptions included) and the original exception is re-raised.
#    Review follow-up: the body call is sentinel-eval-wrapped ("; 1"), so
#    success is recognised independently of $@.
like($guard, qr/if \(\$\$self\{_SAVING\}\) \{/,
    "the wrapper checks the _SAVING guard flag");
like($guard, qr/print STDERR "INFO: configuration save skipped/,
    "the skipped nested save is logged (INFO, no values)");
unlike($guard, qr/_setCFGChanged/,
    "the skip path never calls _setCFGChanged (no infinite skip loop)");
like($guard, qr/\$\$self\{_SAVING\} = 1;.*?\$sc_ok = eval \{ \$sc_ret = \$self->_saveConfigurationLocked\(\@_\); 1 \};/s,
    "the flag is set before the sentinel-eval-wrapped body runs");
like($guard, qr/\$sc_err = \$@;\s*last unless \$sc_ok;.*?\$\$self\{_SAVING\} = 0;\s*die \$sc_err unless \$sc_ok;/s,
    "the guard is released before the original exception is re-raised");
unlike($guard, qr/\$\$self\{_SAVING\} = 0;.*?next;/s,
    "the guard is never released before the re-run (no unbounded recursion)");
like($guard, qr/return \$sc_ret;/,
    "the wrapper passes the body's return value through");
# Pending-save state machine (B1): a re-entrant call marks the save
# pending, every pass starts from a cleared flag, and a pending change
# triggers exactly one bounded re-run of the body.
like($guard, qr/\$\$self\{_SAVE_PENDING\} = 1;/,
    "a re-entrant call marks the save pending");
like($guard, qr/\$\$self\{_SAVE_PENDING\} = 0;/,
    "every pass starts from a cleared pending flag");
like($guard, qr/if \(\$\$self\{_SAVE_PENDING\} && !\$sc_rerun\)/,
    "a pending change triggers exactly one bounded re-run");
like($guard, qr/while \(1\) \{.*?\$\$self\{_SAVE_PENDING\} = 0;/s,
    "the re-run is a bounded loop (labelled-statement redo is unreliable)");
like($guard, qr/\$sc_rerun = 1;.*?next;/s,
    "the pending change restarts the body through the loop, once");
# Review pass (major): a pass that reported a failure (_SAVE_FAILED) is NOT
# re-run even when a change arrived during its modal dialog - the dialog
# pumped the event loop (that is where the change came from) and re-running
# would repeat the same error dialog instead of persisting anything.
like($guard, qr/if \(\$\$self\{_SAVE_FAILED\}\) \{/,
    "the wrapper checks the failed-pass flag before re-running");
like($guard, qr/configuration save re-run skipped - the pass reported a failure/,
    "the skipped re-run is logged (INFO, no values)");
like($body, qr/\$\$self\{_SAVE_FAILED\} = 0;/,
    "every pass starts from a cleared failed-pass flag");
my $sf_reset = index($body, '$$self{_SAVE_FAILED} = 0;');
my $sf_first = index($body, '$$self{_SAVE_FAILED} = 1;');
ok($sf_reset >= 0 && $sf_first > $sf_reset,
    "the failed-pass flag is cleared on entry, before the failure branches set it");
my @sfails = $body =~ /\$\$self\{_SAVE_FAILED\} = 1;/g;
is(scalar @sfails, 2,
    "cipher-failure and write-failure branches set the failed-pass flag");

# 1. Deep copy at entry, before anything mutates the config.
my $dclone_pos = index($body, 'dclone(');
ok($dclone_pos >= 0, "the config is dcloned before the save passes run");
my $purge_pos  = index($body, '_purgeUnusedOrMissingScreenshots(');
my $sanity_pos = index($body, '_cfgSanityCheck(');
my $cipher_pos = index($body, '_cipherCFG(');
ok($dclone_pos >= 0 && $purge_pos >= 0 && $dclone_pos < $purge_pos,
    "dclone happens before the screenshot purge");
ok($dclone_pos >= 0 && $sanity_pos >= 0 && $dclone_pos < $sanity_pos,
    "dclone happens before the sanity check");
ok($dclone_pos >= 0 && $cipher_pos >= 0 && $dclone_pos < $cipher_pos,
    "dclone happens before _cipherCFG (live config is never ciphered)");

# 2. The mutating passes run on the copy, not on the caller's hash.
like($body, qr/_purgeUnusedOrMissingScreenshots\(\$save_cfg\)/,
    "purge runs on the copy");
like($body, qr/_cfgSanityCheck\(\$save_cfg\)/,
    "sanity check runs on the copy");
like($body, qr/_cipherCFG\(\$save_cfg\)/,
    "cipher runs on the copy");

# 3. Persistence goes through the reviewed atomic primitive, for both copies.
my @ns = $body =~ /PACSafe::atomic_nstore\(/g;
is(scalar @ns, 2, "atomic_nstore is used for both local and remote copies");
like($body, qr/PACSafe::atomic_nstore\(\$save_cfg,\s*\$CFG_FILE_NFREEZE\)/,
    "local copy saved via atomic_nstore");
like($body, qr/PACSafe::atomic_nstore\(\$save_cfg,\s*\$R_CFG_FILE\)/,
    "remote copy saved via atomic_nstore");
# The lookbehind excludes PACSafe::atomic_nstore( itself.
unlike($body, qr/(?<![\w:])nstore\(/,
    "no bare nstore( left in the save path");

# 4. The live config is not part of a cipher/decipher round-trip or a
#    temp-session save/restore dance any more (the copy is dropped).
unlike($body, qr/_decipherCFG/,
    "no _decipherCFG restore needed (the ciphered copy is dropped)");
unlike($body, qr/_cfgGetTmpSessions|_cfgAddSessions/,
    "no temp-session save/restore dance (sanity runs on the copy)");

# 5. Failure handling: a cipher failure cancels before the write, the
#    write-failure dialog + early return stay as they were, and the
#    changed flag is cleared only after the save attempts.
like($body, qr/\$sc_cipher_ok = _cipherCFG\(\$save_cfg, progress =>/,
    "the dialog path captures the cipher result");
like($body, qr/\$sc_cipher_ok = _cipherCFG\(\$save_cfg\) unless \$sc_dialoged;/,
    "the fallback path captures the cipher result");
my $cfail_pos  = index($body, 'unless ($sc_cipher_ok)');
my $cipher_ret = index($body, 'return $CFG_FILE_NFREEZE;');
my $ns_pos     = index($body, 'PACSafe::atomic_nstore($save_cfg, $CFG_FILE_NFREEZE)');
ok($cfail_pos >= 0 && $cipher_ret > $cfail_pos && $cipher_ret < $ns_pos,
    "cipher-failure branch returns early, before atomic_nstore");
like($body, qr/_wMessage\(\$\$self\{_GUI\}\{main\},\s*_t\('ERROR: Could not encrypt all secrets/,
    "cipher-failure dialog uses generic translated wording (no field values)");
like($body, qr/unless\s*\(\s*\$saved\s*\)/,
    "local-save failure branch is guarded");
like($body, qr/_wMessage\(\$\$self\{_GUI\}\{main\},\s*sprintf\(_t\("ERROR: Could not save config file '%s':\\n\\n%s"\)/,
    "local error dialog keeps the existing translated wording");
like($body, qr/Local copy saved at '%s'/,
    "remote error dialog keeps the 'local copy saved' wording");
my $fail_pos   = index($body, 'unless ($saved)');
my $saved_ret  = index($body, 'return $CFG_FILE_NFREEZE;', $fail_pos);
ok($fail_pos >= 0 && $saved_ret > $fail_pos,
    "local-save failure branch returns early");
my $set_flag = index($body, '{tmp}{changed} = 0');
ok($set_flag >= 0 && $set_flag > $cipher_pos,
    "changed flag is cleared only after the save succeeded");
ok($set_flag > $saved_ret,
    "changed flag is reset outside the failure branch (after the early return)");
like($body, qr/if \(\$normal\) \{.*?\{tmp\}\{changed\} = 0/s,
    "dirty-flag clearing still honours the \$normal contract");
unlike($body, qr/_setCFGChanged/,
    "the save tail never re-triggers a save (no bogus skip line on auto-save)");
like($body, qr/\{tmp\}\{changed\} = 0.*?_SAVE_PENDING/s,
    "the dirty flag survives a pending change (manual mode)");

# 5b. Pending-save marking in _setCFGChanged (B1): manual mode has no
#     save re-entry via the auto-save trigger, so a change landing while a
#     save is in flight must be marked pending explicitly.  Review pass
#     (minor): only a DIRTY marking ($stat) is pending-worthy - a $stat=0
#     reset landing mid-save must not schedule a re-run of nothing.
my ($setter) = $src =~ /sub _setCFGChanged\s*\{(.*?)\n\}/s;
ok(defined $setter, "_setCFGChanged extracted")
    or BAIL_OUT("cannot extract _setCFGChanged");
like($setter, qr/\$\$self\{_SAVE_PENDING\} = 1 if \$stat && \$\$self\{_SAVING\};/,
    'manual-mode dirty changes during a save are marked pending (guarded by $stat)');

# 6. The return contract is unchanged: the file path comes back on the
#    cipher-failure early return, on the write-failure early return and at
#    the end.
my @rets = $body =~ /return \$CFG_FILE_NFREEZE;/g;
ok(scalar @rets >= 3,
    "cipher-failure, write-failure and final contract returns are present");

# 7. Tree saving keeps its early-migration guard.
like($body, qr/eval\s*\{\s*\$self->_saveTreeExpanded\(\)/,
    "_saveTreeExpanded still wrapped in eval");

# 8. Review follow-up (BUG-05): stale references to missing screenshot files
#    are mirrored out of the live config, but only after the local save
#    committed - a failed save must never mutate the live configuration.
my $mirror_pos = index($body, 'refaddr($cfg) == refaddr($$self{_CFG})');
my $local_ns_pos = index($body, 'PACSafe::atomic_nstore($save_cfg, $CFG_FILE_NFREEZE)');
ok($mirror_pos >= 0 && $local_ns_pos >= 0 && $mirror_pos > $local_ns_pos,
    "live-config screenshot mirror runs only after the local save committed");
ok($mirror_pos > $saved_ret,
    "mirror sits after the failure early-return, not between save and its guard");
like($body, qr/grep\s*\{\s*-f \$_\s*\}/,
    "mirror keeps only screenshot files that still exist");

done_testing();
