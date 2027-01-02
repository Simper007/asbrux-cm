#!/usr/bin/perl
#
# Source-inspection guards for the F4 file-transfer window wiring:
#   - lib/PACFileTransferUI.pm: the GTK layer - module shape (Gtk3 WITHOUT
#     -init), the B9 dialog rules (no own ->run(), no Gtk3::MessageDialog, no
#     events_pending busy loops), the Glib::Timeout pump with its tick/wait
#     ratio pin (a per-tick expect wait as long as the interval starves
#     idle-priority repaints - the window-freeze bug), all 14 manager
#     event branches, the event_text mapper (literal msgids + placeholder
#     arity), secret safety, the prepare_auth chain, the remote browser,
#     the C21 keyboard access (mnemonic action row, Escape/F5 accelerators,
#     tab-chain exclusions) and the C3 editable path bars (Enter navigates,
#     Escape reverts a focused bar, failed navigation reverts the text,
#     empty bars and a closing window are inert); plus the C5 context-menu
#     file operations (right-click menu on both panels, Create directory /
#     Rename / Delete with D4 sensitivity, the fs-op queue plumbing and the
#     fsop_done/fsop_failed event bookkeeping);
#   - PACMain: ONE 'Transfer files...' tree menu item gated by
#     PACFileTransfer::evaluate_gate (lazy require of the UI module inside
#     code) and the _quitProgram shutdown_all hook after the terminal loop;
#   - dist/rpm/asbru.spec: openssh-clients dependency for the sftp client.
#
# PACFileTransferUI/PACMain pull Gtk3 at compile time and a functional test
# would need a display plus a live configuration; these guards inspect the
# source text only - same pattern as test_f7_import_wizard_wiring.pl.  The
# headless behaviour (event_text / local_list / plan_requests / prepare_auth)
# is covered by test_file_transfer_ui_logic.pl.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use Test::More;

my $root = File::Spec->catdir($Bin, '..', '..');
my $lib  = File::Spec->catdir($root, 'lib');

sub slurp {
    my ($path, $label) = @_;
    ok(-f $path, "$label source found") or BAIL_OUT("missing $path");
    open my $fh, '<', $path or BAIL_OUT("cannot read $path: $!");
    my $src = do { local $/; <$fh> };
    close $fh;
    return $src;
}

# The closing brace of a sub sits in column 0 (nested blocks are indented),
# same extraction as test_f7_import_wizard_wiring.pl.
sub extract_sub {
    my ($src, $name) = @_;
    my ($body) = $src =~ /sub \Q$name\E\s*\{(.*?)\n\}/s;
    return $body;
}

my $ui   = slurp(File::Spec->catfile($lib, 'PACFileTransferUI.pm'), 'PACFileTransferUI.pm');
my $core = slurp(File::Spec->catfile($lib, 'PACFileTransfer.pm'), 'PACFileTransfer.pm');
my $main = slurp(File::Spec->catfile($lib, 'PACMain.pm'), 'PACMain.pm');
my $rpm  = slurp(File::Spec->catfile($root, 'dist', 'rpm', 'asbru.spec'), 'dist/rpm/asbru.spec');
my $alt  = slurp(File::Spec->catfile($root, 'dist', 'alt', 'asbru.spec'), 'dist/alt/asbru.spec');

# --- 1. module shape -----------------------------------------------------------
like($ui, qr/^package PACFileTransferUI;/m, 'the module declares its package');
like($ui, qr/use strict;\s*use warnings;\s*use utf8;/, 'the module uses strict/warnings/utf8');
# Gtk3 is loaded WITHOUT -init: PACUtils/PACMain already ran gtk_init (same
# pattern as PACImportWizard.pm), so no widget is created at load time.
like($ui, qr/^use Gtk3;/m, 'the module loads Gtk3 (no -init)');
unlike($ui, qr/use Gtk3 '-init'/, 'the module never re-initializes Gtk3');
like($ui, qr/^use PACUtils;/m, 'the module uses PACUtils');
like($ui, qr/^use PACFileTransfer;/m, 'the module uses the headless core');

# --- 2. B9 dialog rules ---------------------------------------------------------
unlike($ui, qr/Gtk3::MessageDialog->new/, 'the module never builds its own MessageDialog');
unlike($ui, qr/\{window\}\s*->\s*run\b/, 'the window never calls ->run() on itself');
unlike($ui, qr/^\s*while \(Gtk3::events_pending/m, 'no events_pending busy loop');
like($ui, qr/_wMessage\(/, 'feedback goes through _wMessage');
like($ui, qr/_wConfirm\(/, 'confirmation goes through _wConfirm');

# --- 3. the pump ----------------------------------------------------------------
like($ui, qr/Glib::Timeout->add\(50,/, 'the pump is a 50 ms Glib timeout');
# Freeze invariant: the per-tick expect() wait must stay far below the
# timer interval - a callback that blocks for its whole interval is
# re-dispatched immediately and starves idle-priority repaints.  The core
# constant is the single source of the number; the UI must NOT override it.
# [^;] (not [^;\n]) so the guard also sees a tick => sitting on its own line
# inside a reformatted multiline call (reviewer MINOR-3).
unlike($ui, qr/new_transfer\([^;]*tick\s*=>/,
    'the UI relies on the core default tick (single source of the number)');
my ($pump_tick) = $core =~ /use constant _PUMP_TICK\s*=>\s*([0-9.]+)/;
ok(defined $pump_tick, 'the core defines the _PUMP_TICK constant');
ok(defined $pump_tick && $pump_tick > 0 && $pump_tick <= 50 / 1000 / 4,
    'the per-tick expect wait is at most a quarter of the 50 ms pump interval');
like($core, qr/tick\s*=>\s*\(defined \$opts\{tick\}[^\n]*_PUMP_TICK/,
    'new_transfer defaults tick to _PUMP_TICK');
my $tick = extract_sub($ui, '_tick');
ok(defined $tick, '_tick body extracted');
like($tick, qr/->pump\(\)/, '_tick drives the core pump');
# The freeze invariant needs BOTH factors: the slice (pinned above) AND one
# slice per tick.  A loop calling pump() several times per tick would multiply
# the blocked time while keeping every value pin green (reviewer NIT-3).
my $pump_calls = () = $tick =~ /->pump\(\)/g;
is($pump_calls, 1, 'each tick drives the core pump exactly once');
like($tick, qr/->drain_events\(\)/, '_tick drains the event queue');
like($tick, qr/Glib::Source->remove/, 'a failed pump removes its timeout source');
like($tick, qr/return 1 if \$self->\{paused\};/, '_tick honours the paused flag');
like($tick, qr/return 1 if \$self->\{closing\};/, '_tick honours the closing flag');
like($tick, qr/eval \{ \$m->pump\(\); 1 \}/, 'pump() runs inside eval (never dies outward)');

# --- 4. every manager event has a branch ----------------------------------------
my $apply = extract_sub($ui, '_apply_event');
ok(defined $apply, '_apply_event body extracted');
for my $type (qw(phase request_start request_done request_failed progress
                 warning error fatal cancelled queue_dropped ls_done ls_failed
                 fsop_done fsop_failed)) {
    like($apply, qr/\$type eq '\Q$type\E'/, "event branch: $type");
}

# --- 5. the event_text mapper ----------------------------------------------------
# code => [min_args, max_args, msgid] from plan 1.1.10.
my %mapper = (
    malformed_line     => [1, 1, 'Unrecognized line in the remote listing: %s'],
    unsafe_names_skipped => [1, 1, 'Skipped remote entries with unsafe names: %s'],
    bad_local_path     => [1, 1, 'Invalid local path: %s'],
    path_not_found     => [1, 1, 'Path not found: %s'],
    broken_symlink     => [1, 1, 'Broken symbolic link skipped: %s'],
    special_file       => [1, 1, 'Special file skipped: %s'],
    unreadable_dir     => [1, 1, 'Directory could not be read: %s'],
    depth_cap          => [2, 2, 'Too deeply nested, skipped: %s (limit %s)'],
    dir_loop           => [1, 1, 'Directory loop detected, skipped: %s'],
    symlink_loop       => [1, 1, 'Symbolic link loop detected, skipped: %s'],
    remote_ls_failed   => [2, 2, 'Could not list remote directory %s: %s'],
    remote_not_a_dir   => [2, 2, 'Remote path %s is not a directory (%s), skipped'],
    bad_local_target   => [1, 1, 'Local target is not a directory: %s'],
    bad_entries        => [0, 0, 'Internal error: the transfer plan has no entries'],
    bad_files          => [0, 0, 'Internal error: the file selection is malformed'],
    not_a_file         => [1, 1, 'Not a file, skipped: %s'],
    remote_base_missing => [1, 1, 'Remote directory does not exist: %s'],
    bad_remote_base    => [1, 1, 'Invalid remote path: %s'],
    bad_direction      => [1, 1, 'Invalid transfer direction: %s'],
    bad_ls_cb          => [0, 0, 'Internal error: no directory listing callback'],
    unquotable_path    => [1, 1, 'The path cannot be quoted for SFTP: %s'],
    mkdir_local_failed => [2, 2, 'Could not create the local directory %s: %s'],
    mkdir_failed       => [1, 1, 'Could not create the remote directory: %s'],
    transfer_failed    => [1, 1, 'Transfer failed: %s'],
    browse_busy        => [0, 0, 'The connection is busy, try again later'],
    manager_shutdown   => [0, 0, 'The transfer session is already closed'],
    not_found          => [0, 0, 'Directory not found'],
    exists             => [0, 0, 'A file or directory with that name already exists.'],
    not_empty          => [0, 0, 'Cannot delete a non-empty directory.'],
    bad_op             => [1, 1, 'Unsupported operation: %s'],
    fsop_busy          => [0, 0, 'The connection is busy, try again later'],
    error              => [0, 1, 'File operation failed: %s'],
    cancelled          => [0, 0, 'Operation cancelled'],
    hostkey_changed    => [1, 1, 'The host key has changed (%s) - connection refused. known_hosts was not modified.'],
    hostkey_refused    => [1, 1, 'The host key was refused: %s'],
    conn_lost          => [1, 1, 'Connection lost: %s'],
    connect_lost       => [1, 1, 'Connection could not be established: %s'],
    dns_error          => [1, 1, 'Could not resolve the host name: %s'],
    auth_denied        => [1, 1, 'Authentication failed: %s'],
    no_passphrase      => [1, 1, 'The private key needs a passphrase: %s'],
    spawn_failed       => [0, 1, 'Could not start sftp: %s'],
    connect_timeout    => [1, 1, 'Connection timed out (the connect limit was exceeded by %s seconds)'],
    connect_failed     => [0, 0, 'Connection failed'],
    session_error      => [0, 0, 'Session error'],
    session_eof        => [0, 0, 'The sftp session ended unexpectedly'],
    session_exit       => [0, 0, 'The sftp client exited unexpectedly'],
    bad_auth_type      => [0, 1, 'Unsupported authentication type: %s'],
    bad_host           => [0, 0, 'The connection has no valid host name'],
    bad_user           => [0, 0, 'The user name contains invalid characters'],
    bad_port           => [1, 1, 'Invalid port: %s'],
    no_password        => [0, 0, 'No password is saved for this connection'],
    bad_key            => [0, 0, 'The private key path contains invalid characters'],
    bad_pass           => [0, 0, 'The password contains invalid characters'],
    bad_passphrase     => [0, 0, 'The passphrase contains invalid characters'],
    invalid_dest       => [0, 0, 'Invalid destination for sftp'],
    decrypt_failed     => [0, 0, 'Could not decrypt the saved credentials for this connection'],
    keepass_failed     => [0, 0, 'Could not read the password from KeePassXC'],
    no_connection      => [0, 0, 'The connection no longer exists'],
);
my $event_src = extract_sub($ui, 'event_text');
ok(defined $event_src, 'event_text body extracted');
for my $code (sort keys %mapper) {
    my ($min, $max, $msgid) = @{ $mapper{$code} };
    like($event_src, qr/\$code eq '\Q$code\E'\)\s*\{\s*\$text = _t\('\Q$msgid\E'\); \}/,
        "event_text has a literal branch for $code");
    my $n = () = $msgid =~ /%s/g;
    ok($n >= $min && $n <= $max,
        "$code msgid carries $n placeholder(s), allowed $min..$max");
}
like($event_src, qr/sprintf\(_t\('Unrecognized transfer message: %s'\), \$code\)/,
    'unknown codes fall back to a message naming the code');
# ls_failed-specific texts (plan 2 p.3): pinned exactly.  C5 moved the
# cancelled text inline into _apply_event - the event_text 'cancelled'
# branch is fsop-only now.
like($event_src, qr/\$code eq 'not_found'\)\s*\{\s*\$text = _t\('Directory not found'\); \}/,
    'ls_failed not_found text is the panel label, not a dialog');
like($apply, qr/_set_remote_error\(_t\('Listing cancelled'\)\);/,
    'ls_failed cancelled text is the panel label');

# --- 6. secret safety -------------------------------------------------------------
unlike($ui, qr/(?:_wMessage|_show_message)\([^;]*\{pass(?:word|phrase)\}/s,
    'no dialog interpolates a password/passphrase');
unlike($ui, qr/_log\([^;]*\{pass(?:word|phrase)\}/s,
    'the log never interpolates a password/passphrase');
unlike($ui, qr/print\s+STDERR[^\n]*\{auth\}/,
    'no STDERR dump of the auth hash');
unlike($ui, qr/\$ENV\{PASS/,
    'the module never writes password environment variables');
my $destroy = extract_sub($ui, '_destroy');
ok(defined $destroy, '_destroy body extracted');
like($destroy, qr/\{password\}\s*=\s*''/, 'the password is wiped on destroy');
like($destroy, qr/\{passphrase\}\s*=\s*''/, 'the passphrase is wiped on destroy');
like($destroy, qr/delete \$m->\{auth\}/, 'the auth hash is dropped on destroy');

# --- 7. the authorization chain ---------------------------------------------------
my $prep = extract_sub($ui, 'prepare_auth');
ok(defined $prep, 'prepare_auth body extracted');
like($prep, qr/dclone\(\$env_live\)/, 'prepare_auth works on a dclone of the live env');
like($prep, qr/PACCryptStore::decrypt_env\(/, 'the copy is decrypted, never the live cfg');
like($prep, qr/PACCryptStore::has_markers\(/, 'a surviving _crypt marker fails closed');
like($prep, qr/PACCryptStore::decrypt_defaults\(/, 'defaults decryption is idempotent and live-safe');
like($prep, qr/hasKeePassField\(/, 'the KeePass field check reads the live cfg');
like($prep, qr/setMasterPassword\(/, 'a saved master password is applied');
like($prep, qr/getMasterPassword\(/, 'the modal prompt exists for the no-password case');
like($prep, qr/_subst\([^;]*,\s*1,\s*\$kpxc\)/,
    '_subst runs with asbru_conn=1 and the KeePass object');
like($prep, qr/PACFileTransfer::resolve_auth\(/, 'resolve_auth validates the substituted env');
like($prep, qr/decrypt_failed/, 'the decrypt failure code is returned');
like($prep, qr/keepass_failed/, 'the KeePass failure code is returned');
like($ui, qr/eval \{ \$self->_build_auth\(\); 1 \}/,
    'open_for wraps the auth build so a dying chain cannot leave a broken window registered');

# --- 8. the remote browser ----------------------------------------------------------
like($ui, qr/->browse_ls\(/, 'the browser drives browse_ls');
like($ui, qr/\$self->_maybe_browse\(1\)/,
    'Refresh forces a re-listing (the recovery path after a fatal)');
my ($busy_seg) = $apply =~ /(browse_busy.*?)(?=\} elsif|\z)/s;
ok(defined $busy_seg, 'the browse_busy branch was isolated');
unlike($busy_seg // '', qr/_show_message|_wMessage/,
    'browse_busy is silent for the user (plan 2 p.2)');
like($ui, qr/sub remote_child \{/, 'remote_child exists');
like($ui, qr/sub remote_parent \{/, 'remote_parent exists');
like($ui, qr/sub remote_norm \{/, 'remote_norm exists');
my @rowact = $ui =~ /signal_connect\('row-activated'/g;
is(scalar(@rowact), 2, 'row-activated is connected on both panels');
like($ui, qr/set_mode\('multiple'\)/, 'both panels use multiple selection');

# --- 9. the PACMain menu item and the quit hook ---------------------------------------
like($main, qr/label\s*=>\s*_t\('Transfer files\.\.\.'\)/, 'the tree menu offers the transfer item');
like($main, qr/PACFileTransfer::evaluate_gate\(/, 'the item is gated by evaluate_gate');
like($main, qr/_t\(' \(unavailable for proxy connections\)'\)/, 'the proxy suffix is translatable');
like($main, qr/_t\(' \(unavailable for manual authentication\)'\)/, 'the manual-auth suffix is translatable');
like($main, qr/sensitive\s*=>\s*\$ft_gate->\{ok\}/, 'sensitivity follows the gate');
like($main, qr/code\s*=>\s*sub \{\s*\n\s*eval \{ require PACFileTransferUI;/,
    'the UI module is required lazily INSIDE the menu code');
like($main, qr/PACFileTransferUI->open_for\(\$self, \$ft_uuid\)/,
    'the item opens the window for the captured uuid');
unlike($main, qr/^use PACFileTransferUI;/m, 'PACMain has no static use of the UI module');
# Ordering: after the Start block of the connections menu, before the
# 'Execute in New Cluster...' separator group.
my $i_tf    = index($main, "_t('Transfer files...')");
my $i_start = rindex($main, "stockicon => 'gtk-execute'", $i_tf);
# The same label also lives in the favourites menu; compare against the NEXT
# occurrence (the separator group of the connections menu itself).
my $i_exec  = index($main, "_t('Execute in New Cluster...')", $i_tf);
ok($i_tf >= 0 && $i_start >= 0 && $i_tf > $i_start,
    'the transfer item sits after the Start block');
ok($i_tf >= 0 && $i_exec >= 0 && $i_tf < $i_exec,
    'the transfer item sits before Execute in New Cluster');
my $quit = extract_sub($main, '_quitProgram');
ok(defined $quit, '_quitProgram body extracted');
like($quit, qr/eval \{ PACFileTransferUI->shutdown_all\(\) if keys %PACFileTransferUI::WINDOWS; \};/,
    'the quit hook shuts every transfer window down without dialogs');
ok(index($quit, 'shutdown_all') > index($quit, '->stop(1, 0)'),
    'the hook runs after the terminal stop loop');

# --- 10. the RPM spec -----------------------------------------------------------------
like($rpm, qr/^Requires:\s+openssh-clients\s*$/m, 'the RPM requires openssh-clients');
like($rpm, qr/^# F4: sftp client for the file-transfer window$/m, 'the dependency carries the F4 comment');
my $i_bash = index($rpm, "Requires:   bash");
my $i_sftp = index($rpm, "Requires:   openssh-clients");
my $i_tty  = index($rpm, "Requires:   perl-IO-Tty");
ok($i_bash >= 0 && $i_sftp > $i_bash && $i_tty > $i_sftp,
    'the dependency sits between bash and perl-IO-Tty');
my $n_alt = () = $alt =~ /openssh-clients/g;
is($n_alt, 1, 'the ALT spec still carries exactly one openssh-clients (untouched)');

# --- 11. Appendix A.6 guards ---------------------------------------------------------
like($ui, qr/sub plan_requests \{/, 'the module defines plan_requests');
my @plan_calls = $ui =~ /\bplan_requests\(/g;
ok(scalar(@plan_calls) >= 3,
    'plan_requests is called from both enqueue paths and the control update');
my $plan = extract_sub($ui, 'plan_requests');
ok(defined $plan, 'plan_requests body extracted');
like($plan, qr/direction\s*=> 'download'/, 'plan_requests forms download jobs');
like($plan, qr/if \(\(\(\$e->\{type\}\) \/\/ ''\) eq 'dir'\) \{\s*push \@jobs, \{\s*direction\s*=> 'download'/,
    'download jobs are formed per selected folder');
like($plan, qr/files\s*=> \\\@files,/,
    'the non-dir selection is grouped into one explicit-file job (TODO MAJOR-1/C11)');
my $upd = extract_sub($ui, '_update_controls');
ok(defined $upd, '_update_controls body extracted');
like($upd, qr/\{btn_download\}/, '_update_controls drives btn_download');
like($upd, qr/Download the selected remote item\(s\) to the current local directory/,
    '_update_controls keeps the single folder+file tooltip (C11)');
like($ui, qr/my \$chk = Gtk3::CheckButton->new_with_mnemonic\(\s*_t\('_Overwrite existing files'\)\);\s*\n\s*\$chk->set_active\(0\);/,
    'the overwrite checkbox starts unchecked (destinations skipped by default)');

# --- 12. C21 keyboard access (MINOR-3) ------------------------------------------
# Mnemonic action row: the renamed labels and the reused '_Cancel' are built
# with new_with_mnemonic so the '_' in the translated label becomes a real
# underline; Close stays plain (en 'C' would collide with '_Cancel' on this
# page - Escape is the keyboard path to close).
like($ui, qr/my \$btn_upload = Gtk3::Button->new_with_mnemonic\(''\);/,
    'the Upload button is built mnemonicized');
like($ui, qr/\$btn_upload->set_label\(_t\('_Upload'\)\);/,
    'the Upload label carries the mnemonic msgid');
like($ui, qr/my \$btn_download = Gtk3::Button->new_with_mnemonic\(''\);/,
    'the Download button is built mnemonicized');
like($ui, qr/\$btn_download->set_label\(_t\('_Download'\)\);/,
    'the Download label carries the mnemonic msgid');
like($ui, qr/\$btn_cancel->set_label\(_t\('_Cancel'\)\);/,
    'Cancel reuses the catalog _Cancel msgid');
like($ui, qr/my \$btn_close = Gtk3::Button->new\(\);/,
    'Close stays a plain button (no mnemonic - en C collision)');
unlike($ui, qr/_t\('_Close'\)/, 'the module never asks for a _Close msgid');
# Count code only: the explanatory comment above the action row also
# mentions new_with_mnemonic in prose.
(my $ui_code = $ui) =~ s/^\s*#.*$//mg;
my $n_mnem = () = $ui_code =~ /->new_with_mnemonic\(/g;
is($n_mnem, 4,
    'exactly four controls are mnemonicized (upload/download/overwrite/cancel)');
# Window accelerators: the handler delegates to the named _on_key_press so
# the headless logic tests can drive it; Escape rides _on_close (the busy
# confirmation still applies) UNLESS a path Entry holds the focus (C3/D6);
# F5 rides both panel refreshes.
like($ui, qr/signal_connect\('key-press-event' => sub \{/,
    'the window listens for key presses');
like($ui, qr/return \$self->_on_key_press\(\$ev\);/,
    'the signal handler delegates to _on_key_press');
my $kp = extract_sub($ui, '_on_key_press');
ok(defined $kp, '_on_key_press body extracted');
like($kp, qr/my \$kv = \$ev->keyval;/, '_on_key_press reads the keyval');
like($kp, qr/\$kv == 65307/, 'Escape uses GDK_KEY_Escape (65307)');
like($kp, qr/\$self->_on_close;/, 'Escape routes through _on_close');
like($kp, qr/\$kv == 65474/, 'F5 uses GDK_KEY_F5 (65474)');
like($kp, qr/return 0 if \$self->\{closing\} \|\| \$self->\{destroyed\};/,
    'F5 is inert while closing/destroyed');
like($kp, qr/\$self->_local_refresh\(\);\s*\n\s*\$self->_remote_refresh\(\);/,
    'F5 refreshes the local panel then the remote one');
# The forced re-list is ONE helper shared by the Refresh button and F5.
my $rr = extract_sub($ui, '_remote_refresh');
ok(defined $rr, '_remote_refresh body extracted');
like($rr, qr/return if \$self->\{remote_inflight\};/,
    'an inflight listing is not re-issued');
like($rr, qr/\$self->\{remote_blocked\} = 0;/, 'the fatal block is cleared');
like($rr, qr/\$self->\{remote_desired\} = \$self->\{remote_path\} \/\/ '\/';/,
    'the current directory is the re-list target');
like($rr, qr/\$self->_maybe_browse\(1\);/, 'the re-list is forced');
like($ui, qr/\$g->\{btn_remote_refresh\}->signal_connect\('clicked' => sub \{\s*\n\s*\$self->_remote_refresh\(\);/,
    'the Refresh button drives the same helper');
# C3 (R4): the path bars navigate on Enter and Escape reverts a focused bar.
like($kp, qr/my \$bar = \$self->_focused_path_bar\(\);/,
    'Escape checks the focused path bar before closing');
like($kp, qr/my \$had_anchor = delete \$self->\{remote_pending\};\s*\n\s*if \(defined \$had_anchor\) \{\s*\n\s*\$self->\{remote_desired\} = \$self->\{remote_path\} \/\/ '\/';/,
    'Escape consumes an ANCHORED deferred Enter navigation only (C3 review MINOR-2 + ui review)');
like($ui, qr/\$g->\{lbl_local_path\}->signal_connect\('activate' => sub \{/,
    'the local path bar navigates on Enter');
like($ui, qr/\$g->\{lbl_remote_path\}->signal_connect\('activate' => sub \{/,
    'the remote path bar navigates on Enter');
my $reg = extract_sub($ui, '_remote_entry_go');
ok(defined $reg, '_remote_entry_go body extracted');
like($reg, qr/\$self->\{remote_pending\} = \$typed;/,
    'the typed path becomes the revert anchor');
like($reg, qr/\$self->_maybe_browse\(1\);/,
    'the Enter navigation is forced (dedup would swallow it)');
my $rev = extract_sub($ui, '_revert_remote_entry');
ok(defined $rev, '_revert_remote_entry body extracted');
like($rev, qr/\$entry->get_text\(\) eq \$pending/,
    'the revert spares a newer user edit');
like($apply, qr/\$self->_revert_remote_entry\(\);/,
    'a failed listing reverts the path bar');
my $lg = extract_sub($ui, '_local_goto');
ok(defined $lg, '_local_goto body extracted');
like($lg, qr/lbl_local_path\}->set_text\(\$self->\{local_cwd\}/,
    'a failed local navigation reverts the bar');
like($ui, qr/\$g->\{lbl_local_path\}->signal_connect\('activate' => sub \{\s*\n\s*\$self->_local_entry_go\(\);/,
    'the local activate handler routes through the guard helper');
my $leg = extract_sub($ui, '_local_entry_go');
ok(defined $leg, '_local_entry_go body extracted');
like($leg, qr/return if \$self->\{destroyed\} \|\| \$self->\{closing\};/,
    'the local Enter helper guards a dying window (ui review MINOR-1)');
like($leg, qr/\$typed eq ''/,
    'an empty local bar is a silent no-op (ui review NIT-2)');
like($reg, qr/\$typed eq ''/,
    'an empty remote bar is a silent no-op too (ui review NIT-2)');
my $mb = extract_sub($ui, '_maybe_browse');
ok(defined $mb, '_maybe_browse body extracted');
like($mb, qr/\$self->_revert_remote_entry\(\);/,
    'a thrown browse_ls reverts the bar as well (C3 review MINOR-1)');
my $uc = extract_sub($ui, '_update_controls');
ok(defined $uc, '_update_controls body extracted');
like($uc, qr/\$g->\{lbl_local_path\}->set_sensitive\(\$closing \? 0 : 1\);/,
    'the local path bar greys out with the window (ui review MINOR-1)');
like($uc, qr/\$g->\{lbl_remote_path\}->set_sensitive\(\$closing \? 0 : 1\);/,
    'the remote path bar greys out too');
# Non-interactive elements stay out of the tab chain (MINOR-3): the
# connection label and the read-only log view.  C3 (D8): the path bars
# became editable Entries and JOIN the chain - the old can_focus(0)
# guard on lbl_path is gone on purpose.
like($ui, qr/my \$lbl_path = Gtk3::Entry->new\(\);/,
    'the path bar is an editable Entry (C3)');
unlike($ui, qr/\$lbl_path->set_can_focus/,
    'the path Entry stays in the tab chain');
like($ui, qr/\$lbl_conn->set_can_focus\(0\);/,
    'the connection label is not focusable');
like($ui, qr/\$log_view->set_can_focus\(0\);/,
    'the read-only log is not focusable');
my $n_nofocus = () = $ui_code =~ /set_can_focus\(0\)/g;
is($n_nofocus, 2, 'exactly two widgets leave the tab chain');

# --- 13. C5 context-menu file operations ------------------------------------------
# Both TreeViews AND both empty-label EventBoxes route the right button
# through the shared handler; the handler hit-tests the clicked row, fixes
# the selection (D4) and pops the shared transient menu with per-item
# sensitivity.
my @bp = $ui =~ /signal_connect\('button-press-event' => sub \{/g;
is(scalar(@bp), 4, 'button-press-event is connected on both trees AND both empty-label EventBoxes');
like($ui, qr/return \$self->_on_context_menu\('local', \$ev\);/,
    'the local tree routes the context menu to the shared handler');
like($ui, qr/return \$self->_on_context_menu\('remote', \$ev\);/,
    'the remote tree routes it too');
# M1 (ui review): a windowless GtkLabel never receives button events, so
# the "Empty directory" labels sit in EventBoxes - a right-click on an
# EMPTY panel opens the same menu (hidden tree => get_path_at_pos undef =>
# D4 empty-area sensitivity).
like($ui, qr/my \$eb_empty = Gtk3::EventBox->new\(\);\s*\n\s*\$eb_empty->add\(\$lbl_empty\);/,
    'the empty label is wrapped in an EventBox (M1)');
like($ui, qr/\$box->pack_start\(\$eb_empty, 1, 1, 0\);/,
    'the EventBox takes the label\'s old slot with the same geometry');
like($ui, qr/\$g->\{eb_local_empty\}\s*= \$local->\{eb_empty\};/,
    'the local EventBox is aliased into the gui hash');
like($ui, qr/\$g->\{eb_remote_empty\}\s*= \$remote->\{eb_empty\};/,
    'the remote EventBox too');
like($ui, qr/\$g->\{eb_local_empty\}->hide\(\);\s*\n\s*\$g->\{lbl_local_empty\}->hide\(\);/,
    "show_all's re-hide covers the EventBox beside the label");
like($ui, qr/\$g->\{eb_remote_empty\}->hide\(\);\s*\n\s*\$g->\{lbl_remote_empty\}->hide\(\);/,
    'the remote re-hide too');
like($ui, qr/\$self->\{gui\}\{eb_local_empty\}->show\(\); \$self->\{gui\}\{lbl_local_empty\}->show\(\);/,
    'the fill pass shows the EventBox and the label together');
like($ui, qr/\$self->\{gui\}\{eb_remote_empty\}->hide\(\); \$self->\{gui\}\{lbl_remote_empty\}->hide\(\);/,
    'and hides them together once the store fills');
my $cm = extract_sub($ui, '_on_context_menu');
ok(defined $cm, '_on_context_menu body extracted');
like($cm, qr/return 0 unless defined \$ev && \$ev->button == 3;/,
    'only the right button is consumed');
like($cm, qr/return 1 if \$self->\{destroyed\} \|\| \$self->\{closing\};/,
    'a dying window swallows the menu');
like($cm, qr/get_path_at_pos\(\$ev->x, \$ev->y\)/,
    'the handler hit-tests the clicked row');
like($cm, qr/\$tree->get_selection\(\)->unselect_all\(\);\s*\n\s*\$tree->get_selection\(\)->select_path\(\$path\);/,
    'an unselected clicked row becomes the ONLY selection (D4)');
like($cm, qr/_wPopUpMenu\(\\\@items, \$ev\);/, 'the menu is the shared transient popup');
like($cm, qr/label\s*=> _t\('Create directory'\),\s*\n(?:\s*#[^\n]*\n)*\s*sensitive => \(\$panel eq 'local' \|\| defined \$self->\{remote_path\}\) \? 1 : 0,/,
    'Create needs a live directory: local always, remote only after the first listing (m1)');
like($cm, qr/label\s*=> _t\('Rename'\),\s*\n\s*sensitive => \(\$on_row && \$n == 1\) \? 1 : 0,/,
    'Rename needs a single selection on a row (D2/D4)');
like($cm, qr/label\s*=> _t\('Delete'\),\s*\n\s*sensitive => \(\$on_row && \$n >= 1\) \? 1 : 0,/,
    'Delete needs a row under the cursor (D4)');
# Name validation: one trimmed path component, no slashes/control chars.
my $cn = extract_sub($ui, '_fsop_check_name');
ok(defined $cn, '_fsop_check_name body extracted');
like($cn, qr/\$name =~ s\/\\A\\s\+\/\/;/, 'the typed name is left-trimmed');
like($cn, qr/return \(\$name, 'bad'\) if \$name =~ m\{\/\};/, 'a slash is refused');
like($cn, qr/return \(\$name, 'bad'\) if \$name =~ \/\[\\x00-\\x1f\\x7f\]\//,
    'control characters are refused');
# The three handlers: shared entry dialog, sync local helpers, fs_op remote.
my $cd = extract_sub($ui, '_on_create_dir');
ok(defined $cd, '_on_create_dir body extracted');
like($cd, qr/_wEnterValue\(\$self->\{window\},/,
    'the create prompt is the shared entry dialog (no MessageDialog)');
like($cd, qr/local_mkdir\(/, 'the local create uses the sync helper');
like($cd, qr/_fsop_submit\(op => 'mkdir'/, 'the remote create is an fs_op mkdir');
my $rnm = extract_sub($ui, '_on_rename');
ok(defined $rnm, '_on_rename body extracted');
like($rnm, qr/_wEnterValue\(\$self->\{window\},/, 'the rename prompt is the shared entry dialog');
like($rnm, qr/return unless \@\$rows == 1;/, 'rename re-checks the single selection');
like($rnm, qr/local_rename\(/, 'the local rename uses the sync helper');
like($rnm, qr/_fsop_submit\(op => 'rename'/, 'the remote rename is an fs_op rename');
my $dl = extract_sub($ui, '_on_delete');
ok(defined $dl, '_on_delete body extracted');
like($dl, qr/_show_confirm\(_t\('Delete the selected item\(s\)\?'\)\)/,
    'delete always asks first, one confirm for the whole selection (D5)');
like($dl, qr/local_delete\(/, 'the local delete uses the sync helper');
like($dl, qr/last unless \$rc;/,
    'a synchronous remote refusal stops the batch (no error per row)');
# MINOR-1 (C5 review): a second REMOTE delete while the previous batch is
# still draining would overwrite fsop_batch (mixed counters, lost summary)
# - refuse with the manager's own busy wording, BEFORE the confirm dialog.
like($dl, qr/if \(\$panel eq 'remote'\s*\n\s*&& \(\$self->\{fsop_inflight\} \|\| \@\{ \$self->\{fsop_queue\} \}\s*\n\s*\|\| \(ref \$self->\{fsop_batch\} eq 'HASH'\)\)\) \{\s*\n\s*\$self->_log\(_t\('The connection is busy, try again later'\)\);/,
    'a second remote delete during an active batch is refused with the busy msgid (MINOR-1)');
like($dl, qr/\$self->_log\(_t\('The connection is busy, try again later'\)\);\s*\n(?:\s*#[^\n]*\n)*\s*\$self->_set_status\(_t\('The connection is busy, try again later'\)\);/,
    'the busy refusal also rides the status bar (ui review MINOR-1)');
ok(index($dl, 'The connection is busy') < index($dl, '_show_confirm'),
    'the busy refusal comes BEFORE the confirm dialog (no wasted prompt)');
# Queue plumbing: submit guards on the in-flight op, the tick drains.
my $fs = extract_sub($ui, '_fsop_submit');
ok(defined $fs, '_fsop_submit body extracted');
like($fs, qr/if \(\$self->\{fsop_inflight\}\) \{/, 'submit queues while an fs_op is in flight');
like($fs, qr/push \@\{ \$self->\{fsop_queue\} \}/, 'the busy op is queued, not lost');
like($fs, qr/\@\{ \$self->\{fsop_queue\} \} = \(\);\s*\n\s*\$self->\{fsop_batch\} = undef;/,
    'a synchronous refusal drops the queue AND the batch');
# NIT-2 (C5 review): the no-manager branch keeps the same "refusal drops
# the batch" contract - a batch set before a vanished manager must not
# survive.
like($fs, qr/if \(!\$m\) \{\s*\n\s*\@\{ \$self->\{fsop_queue\} \} = \(\);\s*\n\s*\$self->\{fsop_batch\} = undef;\s*\n\s*return 0;\s*\}/,
    'the no-manager branch drops the queue and the batch too (NIT-2)');
# MINOR-2 (C5 review): fs_op answers refusals with coded events, so a THROWN
# exception is an internal bug - it must be logged, not swallowed.
like($fs, qr/my \$rc = eval \{ \$m->fs_op\(%args\) \};\s*\n\s*if \(!\$rc\) \{\s*\n(?:\s*#[^\n]*\n)*\s*my \$why = \$@;/,
    'a thrown fs_op exception is captured (MINOR-2)');
like($fs, qr/if \(\$why\) \{\s*\n\s*\$why =~ s\/\\s\+\\z\/\/;\s*\n\s*\$self->_log\(sprintf\(_t\('ERROR: %s'\), \$why\)\);/,
    'and logged through the shared ERROR msgid (MINOR-2)');
like($tick, qr/if \(\$self->\{fsop_drain\}\) \{\s*\n\s*\$self->\{fsop_drain\} = 0;\s*\n\s*\$self->_fsop_next\(\);/,
    'the tick drains the fs-op queue once per pass');
# Terminal events: per-op log + batch bookkeeping + drain; fatal clears all.
like($apply, qr/_fsop_done_text\(\$op, \$ev->\{path\}, \$ev->\{target\}\)/,
    'fsop_done logs the concrete result');
like($apply, qr/\$self->\{fsop_batch\}\{ok\}\+\+;/,
    'a successful rm/rmdir advances the delete batch');
like($apply, qr/\$self->\{fsop_refresh\} = 1;\s*\n\s*\$self->\{fsop_drain\} = 1;/,
    'fsop_done raises the listing refresh and the drain');
like($apply, qr/\$self->\{fsop_batch\}\{fail\}\+\+;/,
    'a failed rm/rmdir counts toward the batch summary');
like($apply, qr/if \(\$code eq 'cancelled'\) \{\s*\n\s*\@\{ \$self->\{fsop_queue\} \} = \(\);\s*\n\s*\$self->\{fsop_batch\} = undef;/,
    'a user cancel drops the rest of the batch');
like($apply, qr/\@\{ \$self->\{fsop_queue\} \} = \(\);\s*\n\s*\$self->\{fsop_batch\}\s*= undef;\s*\n\s*\$self->\{fsop_inflight\} = 0;\s*\n\s*\$self->\{fsop_refresh\} = 0;/,
    'a fatal death clears the whole fs-op state');
# MINOR-3 (C5 review): fs ops are cancellable by the manager too, so the
# control surface must reflect them - Cancel lights up during a batch, and
# closing mid-batch confirms + cancels instead of silently dropping it.
like($upd, qr/\$self->\{fsop_inflight\} \|\| \@\{ \$self->\{fsop_queue\} \}\s*\n\s*\|\| \$phase eq 'connecting'/,
    'Cancel lights up while an fs-op batch is in flight or queued (MINOR-3)');
my $oc = extract_sub($ui, '_on_close');
ok(defined $oc, '_on_close body extracted');
like($oc, qr/my \$busy\s*=\s*\$self->\{active\} \|\| \$self->\{queued\} > 0\s*\n\s*\|\| \$self->\{fsop_inflight\} \|\| \@\{ \$self->\{fsop_queue\} \};/,
    'an fs-op batch counts as busy on close: confirm + cancel, no silent drop (MINOR-3)');

done_testing();
