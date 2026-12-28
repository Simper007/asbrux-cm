#!/usr/bin/perl
#
# Source-inspection guards for the lazy-crypt rewiring (stages K1-K4):
# every consumer of the secret fields must either work on plaintext (after
# an on-demand decrypt) or on a copy; the in-memory '_crypt' markers must
# never reach disk; and the save path must stay idempotent behind a
# best-effort progress dialog.
#
# PACMain/PACConfig/PACEdit/PACTerminal pull Gtk3 and the whole crypto
# stack at compile time, and a functional test would need a display plus a
# live configuration; these guards inspect the source text only - same
# pattern as test_save_config_atomic.pl.  The behavioural side is covered
# by test_crypt_lazy.pl, test_cipher_cfg.pl, test_cipher_compat.pl and
# test_lazy_crypt_smoke.pl.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use Test::More;

my $lib = File::Spec->catdir($Bin, '..', '..', 'lib');

sub slurp {
    my ($name) = @_;
    my $path = File::Spec->catfile($lib, $name);
    ok(-f $path, "$name source found") or BAIL_OUT("missing $path");
    open my $fh, '<', $path or BAIL_OUT("cannot read $path: $!");
    my $src = do { local $/; <$fh> };
    close $fh;
    return $src;
}

# The closing brace of a sub sits in column 0 (nested blocks are indented),
# same extraction as test_save_config_atomic.pl.
sub extract_sub {
    my ($src, $name) = @_;
    my ($body) = $src =~ /sub \Q$name\E\s*\{(.*?)\n\}/s;
    return $body;
}

sub count_matches {
    my ($src, $re) = @_;
    my @m = $src =~ /$re/g;
    return scalar @m;
}

# --- PACMain ----------------------------------------------------------------
my $main = slurp('PACMain.pm');

like($main, qr/^use PACCryptStore;/m, 'PACMain imports PACCryptStore');

# Load marks every ciphertext field without crypto; the eager full decrypt
# stays opt-in behind ASBRU_LAZY_DECRYPT=0.
is(count_matches($main, qr/PACCryptStore::mark_all\(\$\$self\{_CFG\}\);/), 2,
    'load and partial node import re-mark the cfg without crypto');
like($main, qr/\(\$ENV\{ASBRU_LAZY_DECRYPT\} \/\/ 1\) eq '0'/,
    'eager decrypt_all is opt-in (ASBRU_LAZY_DECRYPT=0)');

# Bulk edit: the substitution gate only prepares the secret fields the list
# actually overwrites - per-field decrypt_env_field()/decrypt_expect_send()
# for regexp changes, marker-only clear_env_marker() for literal overwrites -
# instead of decrypt_env() on every marked field of the affected envs.
# F5: the gate receives the explicit (condition-filtered) affected list, so
# excluded connections are never decrypted at all.
like($main, qr/if \(_bulkListTouchesSecrets\(\$list\)\) \{/,
    'bulk edit gates the decipher on the secret-field list');
my $helper = extract_sub($main, '_bulkListTouchesSecrets');
ok(defined $helper, '_bulkListTouchesSecrets helper extracted');
like($helper, qr/'pass', 'passphrase', 'EXPECT:expect', 'EXPECT:send'/,
    'the gate covers pass/passphrase/expect/send');
like($helper, qr/__delete_hidden_fields__/,
    'the gate covers the hidden-field deletion flag');
is(count_matches($main, qr/\$self->_prepareBulkSecrets\(\\\@sel, \$list, \$all, \\\@affected\);/),
    1, 'bulk edit prepares the secret fields via _prepareBulkSecrets');
like($main, qr/\$self->_prepareBulkSecrets\(\\\@sel, \$list, \$all, \\\@affected\);\s*\n\s*\}\s*\n\s*foreach my \$uuid \(\@affected\) \{/,
    'the plan runs before the _substCFG loop it prepares for');
is(count_matches($main,
        qr/PACCryptStore::decrypt_env\(\$\$self\{_CFG\}, \$_\) for keys %affected;/),
    0, 'bulk edit no longer blanket-decrypts the affected envs');
my $prep = extract_sub($main, '_prepareBulkSecrets');
ok(defined $prep, '_prepareBulkSecrets helper extracted');
like($prep, qr/\$self->_bulkListAffectedEnvs\(\$sel, \$all\)/,
    'the plan walks the same env expansion the _substCFG loop uses');
like($prep, qr/PACCryptStore::decrypt_env_field\(\$cfg, \$uuid, \$field\);/,
    'regexp changes decrypt the touched pass/passphrase');
like($prep, qr/PACCryptStore::clear_env_marker\(\$cfg, \$uuid, \$field\);/,
    'literal pass/passphrase changes only clear the marker');
like($prep, qr/PACCryptStore::decrypt_expect_send\(\$cfg, \$uuid, \$i\);/,
    'regexp EXPECT:send decrypts the touched expect entries');
like($prep, qr/PACCryptStore::clear_env_marker\(\$cfg, \$uuid, 'expect', \$i\);/,
    'literal EXPECT:send / hidden-field deletion only clear the marker');

# Both global-variables context menus in _bulkEdit() decipher the GV values.
is(count_matches($main,
        qr/PACCryptStore::decrypt_global_variables\(\$\$self\{_CFG\}\);/),
    2, 'both _bulkEdit GV menus decrypt the global variables');

# Node export: copy-first contract (crypt review #2, MAJOR).  The payload
# is built with _copyNodes()/dclone() BEFORE any transformation and every
# transformation runs on that private copy, so the live cfg is never
# mutated and the old backup/restore round-trip is gone.  The _cipherCFG()
# result is checked (a failure cancels the write) and the wait window is
# destroyed on every exit path.
my $export = extract_sub($main, '__exportNodes');
ok(defined $export, '__exportNodes body extracted');
like($export, qr/\$self->_copyNodes\(0, '__PAC__EXPORTED__', \$sel\);/,
    'the export copies the selection into the export vault first');
like($export, qr/\$cfg = dclone\(\$\$self\{_COPY\}\{'data'\}\);/,
    'the export payload is a dclone of the vault (a private copy)');
like($export, qr/eval \{\s*\n\s*\$self->_copyNodes\(0, '__PAC__EXPORTED__', \$sel\);/,
    'the copy is built inside the eval (no wait-window leak if _copyNodes/dclone dies)');
unlike($export, qr/dclone\(\$\$self\{_CFG\}\)/,
    'the export never dclones the whole live cfg (no backup dclone; _copyNodes clones only the selected nodes)');
unlike($export, qr/\$backup/,
    'the old backup/restore round-trip is gone');
like($export, qr/if \(\(!\$cipher\) \|\| _bulkListTouchesSecrets\(\$list\)\) \{/,
    'export decrypts when the cipher box is unchecked or the list touches secrets');
like($export, qr/PACCryptStore::decrypt_env\(\$flat, \$uuid\);/,
    'the gated decrypt runs on the copied nodes, not the live cfg');
like($export, qr/PACCryptStore::strip\(\$cfg\);/,
    'the dumped copy is stripped of _crypt markers');
like($export, qr/\$ex_cipher_ok = _cipherCFG\(\{ environments => \$cfg \}\);/,
    'the cipher of the copy is checked, not fired and forgotten');
like($export, qr/unless \(\$ex_cipher_ok\) \{/,
    'a cipher failure cancels the export (fail closed)');
like($export, qr/\$w->destroy\(\);/,
    'the wait window is destroyed on every exit path');
unlike($main, qr/dclone\(\$\$self\{_CFG\}\{'environments'\}\)/,
    'no environments-only dclone backup left in PACMain');

# Partial node import re-marks instead of decrypting the whole cfg.
my $import = extract_sub($main, '__importNodes');
ok(defined $import, '__importNodes body extracted');
like($import, qr/PACCryptStore::mark_all\(\$\$self\{_CFG\}\);/,
    'partial import re-marks the pasted nodes');
unlike($import, qr/_decipherCFG/,
    'partial import no longer runs the full-cfg _decipherCFG');

# Save: progress dialog for large encryptions, idempotent plain fallback
# (crypt review #5 split the save into the _saveConfiguration guard wrapper
# + the _saveConfigurationLocked body; the dialog wiring lives in the body).
my $save = extract_sub($main, '_saveConfigurationLocked');
ok(defined $save, '_saveConfigurationLocked body extracted');
like($save, qr/my \$sc_snapshot = PACCryptStore::pending_snapshot\(\$save_cfg\);/,
    'the save snapshots the pending secret fields (paths + plaintexts)');
like($save, qr/my \$sc_pending = scalar \@\$sc_snapshot;/,
    'the progress-dialog count comes from the snapshot walk');
like($save, qr/\$sc_pending > 20/,
    'the progress dialog kicks in above 20 pending fields');
like($save, qr/_wProgress\(\$\$self\{_GUI\}\{main\}, \$sc_title, \$sc_msg/,
    'the dialog is the shared _wProgress window');
like($save, qr/my \$sc_title = _t\('Saving configuration'\);/,
    'the dialog title is the plain msgid (_wProgress prefixes app+version itself)');
like($save, qr/my \$sc_label = _t\('<b>Saving configuration\.\.\.<\/b>'\);/,
    'the dialog headline explicitly says configuration is being saved');
like($save, qr/'0\/' \. \$sc_pending, \$sc_label\)/,
    'the opening call passes the label together with the initial count');
like($save, qr/"\$done\/\$total", \$sc_label\)/,
    'every chunk update keeps the explicit headline label');
like($save, qr/chunk => 1/,
    'the ciphering reports progress after every field (smooth bar)');
unlike($save, qr/sprintf\(_t\('%s \(v%s\) : Saving configuration'\)/,
    'the double app-name prefix is gone from the dialog title');
like($save, qr/_cipherCFG\(\$save_cfg\) unless \$sc_dialoged;/,
    'a plain _cipherCFG fallback keeps the save complete when the dialog fails');
like($save, qr/PACCryptStore::apply_encrypted\(\$\$self\{_CFG\}, \$save_cfg, \$sc_snapshot\);/,
    'the committed save mirrors the ciphertext back into the live cfg (sync-back)');

# --- PACConfig ---------------------------------------------------------------
my $config = slurp('PACConfig.pm');

like($config, qr/^use PACCryptStore;/m, 'PACConfig imports PACCryptStore');

my $init_gui = extract_sub($config, '_initGUI');
ok(defined $init_gui, 'PACConfig _initGUI body extracted');
my $dd_pos = index($init_gui, 'PACCryptStore::decrypt_defaults($$self{_CFG});');
# The actual constructor call (the explanatory comment above it mentions
# PACKeePass->new() without arguments, so match the '1' argument form).
my $kp_pos = index($init_gui, 'PACKeePass->new(1,');
ok($dd_pos >= 0 && $kp_pos >= 0 && $dd_pos < $kp_pos,
    'the KeePass master password is read from decrypted defaults');

my $prefs = extract_sub($config, '_updateGUIPreferences');
ok(defined $prefs, 'PACConfig _updateGUIPreferences body extracted');
like($prefs, qr/PACCryptStore::decrypt_defaults\(\$\$self\{_CFG\}\);/,
    'the preferences GUI decrypts the defaults secrets');
like($prefs, qr/PACCryptStore::decrypt_global_variables\(\$\$self\{_CFG\}\);/,
    'the preferences GUI decrypts the global variables');

my $exporter = extract_sub($config, '_exporter');
ok(defined $exporter, 'PACConfig _exporter body extracted');
like($exporter, qr/\$dumpcfg = dclone\(\$\$self\{_CFG\}\);/,
    'the export dumps a dcloned copy of the cfg');
like($exporter, qr/_cfgSanityCheck\(\$dumpcfg\);/,
    'the sanity check normalizes the dump copy');
unlike($exporter, qr/_cfgSanityCheck\(\$\$self\{_CFG\}\)/,
    'the export never sanity-checks the live cfg (copy-first, review #4)');
like($exporter, qr/PACCryptStore::cipher_pending\(\$dumpcfg\);/,
    'the dump copy is ciphered (pending fields only)');
like($exporter, qr/\$ex_cipher_ok = 0 if PACCryptStore::cipher_error_count\(\);/,
    'a cipher failure cancels the export (batch-1 failure counter)');
like($exporter, qr/PACCryptStore::strip\(\$dumpcfg\) if \$ex_cipher_ok;/,
    'the dump copy is stripped of _crypt markers, only when ciphering succeeded');
like($exporter, qr/\$\$dumpcfg\{'__PAC__EXPORTED__FULL__'\} = 1;/,
    'the full-export flag is present in the dumped copy');
like($exporter, qr/local \$self->\{_CFG\} = \$dumpcfg;/,
    'the dumper sees the dump copy, not the live cfg');
like($exporter, qr/\$w->destroy\(\) if defined \$w;/,
    'the wait window is destroyed on every exit path');
unlike($exporter, qr/_decipherCFG/,
    'no post-export _decipherCFG on the live cfg (it stays lazy)');

# --- PACEdit -----------------------------------------------------------------
my $edit = slurp('PACEdit.pm');

like($edit, qr/^use PACCryptStore;/m, 'PACEdit imports PACCryptStore');
is(count_matches($edit, qr/PACCryptStore::decrypt_env\(\$\$self\{_CFG\}, \$uuid\);/),
    1, 'the editor decrypts exactly the connection it displays');
is(count_matches($edit, qr/PACCryptStore::decrypt_defaults\(\$\$self\{_CFG\}\);/),
    2, 'both KeePass handlers decrypt the defaults first');
is(count_matches($edit, qr/PACCryptStore::decrypt_global_variables\(\$\$self\{_CFG\}\);/),
    2, 'both GV context menus decrypt the global variables');
my $edit_prefs = extract_sub($edit, '_updateGUIPreferences');
ok(defined $edit_prefs, 'PACEdit _updateGUIPreferences body extracted');
like($edit_prefs, qr/PACCryptStore::decrypt_env\(\$\$self\{_CFG\}, \$uuid\);/,
    'the editor GUI update decrypts the displayed connection');

# Get Command line must hand asbru_conn a decrypted, marker-free temp snapshot
# instead of the raw on-disk asbru.nfreeze (crypt GetCMD fix).
like($edit, qr/^use File::Temp qw\(tempfile\);/m,
    'PACEdit imports File::Temp tempfile');
my $edit_snap = extract_sub($edit, '_getCMDSnapshot');
ok(defined $edit_snap, 'PACEdit _getCMDSnapshot body extracted');
like($edit_snap, qr/\$snap\{'defaults'\} = dclone\(\$cfg->\{'defaults'\}\)/,
    'the snapshot copies defaults');
like($edit_snap, qr/\$snap\{'environments'\}\{\$uuid\} = dclone\(\$cfg->\{'environments'\}\{\$uuid\}\);/,
    'the snapshot copies only the edited connection');
like($edit_snap, qr/\$snap\{'tmp'\} = dclone\(\$cfg->\{'tmp'\}\)/,
    'the snapshot copies tmp (asbru_conn reads $CFG{tmp})');
like($edit_snap, qr/delete \@.*\{qw\(xid width height randomSocksTunnel\)\};/,
    'session-shared tmp fields are dropped from the snapshot copy');
like($edit_snap, qr/PACCryptStore::decrypt_all\(\\%snap\);/,
    'the snapshot decrypts its own copy');
like($edit_snap, qr/PACCryptStore::has_markers\(\\%snap\);/,
    'the snapshot checks for leftover _crypt markers');
like($edit_snap,
    qr/PACCryptStore::has_markers\(\\%snap\);.*?PACCryptStore::strip\(\\%snap\);/s,
    'strip runs only after the has_markers fail-closed check');
my $edit_getcmd = extract_sub($edit, '_getCommandLine');
ok(defined $edit_getcmd, 'PACEdit _getCommandLine body extracted');
like($edit_getcmd, qr/tempfile\('getcmd_XXXXXX'/,
    'the temp snapshot uses a random getcmd_ name');
like($edit_getcmd, qr/DIR => "\$cfg_dir\/tmp"/,
    'the temp snapshot is created under the call-time config dir');
like($edit, qr/my \$CFG_DIR = PACConfigDir::config_dir\(\);/,
    'PACEdit resolves $CFG_DIR through PACConfigDir (empty ASBRU_CFG safe)');
like($edit, qr/^use PACConfigDir;/m,
    'PACEdit imports PACConfigDir');
like($edit_getcmd, qr/UNLINK => 0/,
    'the temp file is not auto-unlinked (explicit cleanup)');
like($edit_getcmd, qr/nstore_fd\(\$snap, \$fh\);/,
    'the snapshot is serialised through the tempfile handle (no reopen by name)');
unlike($edit_getcmd, qr/chmod\(0600, \$path\)/,
    'no chmod: File::Temp creates the snapshot owner-only (0600)');
like($edit_getcmd, qr/lib\/asbru_conn", \$path,/,
    'asbru_conn is spawned on the temp snapshot path');
like($edit_getcmd, qr/defined \$path && !unlink \$path/,
    'the temp snapshot is removed after the synchronous run');
like($edit_getcmd, qr/\$ccode != 0/,
    'a non-zero asbru_conn exit code fails closed (generic error, not empty info)');
unlike($edit_getcmd, qr/asbru\.nfreeze/,
    'the GetCMD path no longer references the raw on-disk cfg');

# --- PACTerminal --------------------------------------------------------------
my $term = slurp('PACTerminal.pm');

like($term, qr/^use PACCryptStore;/m, 'PACTerminal imports PACCryptStore');
like($term,
    qr/PACCryptStore::decrypt_defaults\(\$\$self\{_CFG\}\);\s*\n\s*if \(!\$PACMain::FUNCS\{_KEEPASS\}->hasMasterPassword\(\)/,
    'the KeePass master password is read from decrypted defaults');
like($term,
    qr/PACCryptStore::decrypt_all\(\\%new_cfg\);\s*\n\s*PACCryptStore::strip\(\\%new_cfg\);/,
    'the asbru_conn snapshot is deciphered and stripped');
like($term,
    qr/PACCryptStore::strip\(\\%new_cfg\);\s*\n\s*nstore\(\\%new_cfg,/,
    'the snapshot is stored only after decrypt_all + strip');

# --- PACUtils ------------------------------------------------------------------
my $utils = slurp('PACUtils.pm');

like($utils, qr/sub _cipherCFG \{\s*\n\s*my \$cfg = shift;\s*\n\s*my %opt = \@_;/,
    '_cipherCFG accepts optional pass-through options');
like($utils, qr/PACCryptStore::cipher_pending\(\$cfg, %opt\);/,
    '_cipherCFG passes its options to cipher_pending');
my $decipher = extract_sub($utils, '_decipherCFG');
ok(defined $decipher, 'PACUtils _decipherCFG body extracted');
like($decipher, qr/PACCryptStore::mark_all\(\$cfg\);/,
    '_decipherCFG marks before decrypting (works marker-less too)');
like($decipher, qr/PACCryptStore::decrypt_defaults\(\$cfg\);/,
    '_decipherCFG decrypts the defaults');
like($decipher, qr/PACCryptStore::decrypt_env\(\$cfg, \$single_uuid\);/,
    '_decipherCFG honours the single-uuid contract');

done_testing();