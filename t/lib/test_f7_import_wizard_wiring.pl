#!/usr/bin/perl
#
# Source-inspection guards for the F7 unified import wizard wiring:
#   - lib/PACImportWizard.pm: the 4-page wizard (format radios -> source ->
#     summary -> result), the OQ decisions it implements (OQ-2 radio list,
#     OQ-3 error on mismatch with NO auto-switch, OQ-4 YAML ends at the
#     summary page, OQ-7 Remmina folder-only chooser, B3 case-aware filters)
#     and its side of the _doImport result contract;
#   - PACConfig::_importWizard is a thin entry: target validation + wizard
#     construction; _doImport returns a result hash and shows no dialog;
#   - PACMain: ONE 'Import connections...' tree menu item (owner decision
#     OQ-5 variant A sensitivity) replacing the two legacy items, and
#     __importNodes gaining ONLY optional ($file, $parent_override) args -
#     the chooser stays as backward-compatible fallback (OQ-8 variant A),
#     the FULL/partial branches stay untouched.
#
# PACConfig/PACMain/PACImportWizard pull Gtk3 at compile time and a functional
# test would need a display plus a live configuration; these guards inspect the
# source text only - same pattern as test_f6_import_wiring.pl.  The headless
# behaviour (classify_asbru_export / plan_import_source / trim_warnings) is
# covered by test_import_parsers.pl.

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
# same extraction as test_f6_import_wiring.pl.
sub extract_sub {
    my ($src, $name) = @_;
    my ($body) = $src =~ /sub \Q$name\E\s*\{(.*?)\n\}/s;
    return $body;
}

my $wizard_src = slurp(File::Spec->catfile($lib, 'PACImportWizard.pm'), 'PACImportWizard.pm');
my $config     = slurp(File::Spec->catfile($lib, 'PACConfig.pm'), 'PACConfig.pm');
my $main       = slurp(File::Spec->catfile($lib, 'PACMain.pm'), 'PACMain.pm');

# --- PACImportWizard: module shape -------------------------------------------
like($wizard_src, qr/^package PACImportWizard;/m, 'PACImportWizard declares its package');
like($wizard_src, qr/use strict;\s*use warnings;\s*use utf8;/, 'PACImportWizard uses strict/warnings/utf8');
# Gtk3 is loaded WITHOUT -init: PACConfig initializes it before loading this
# module (a second -init here would re-run gtk_init).
like($wizard_src, qr/^use Gtk3;/m, 'PACImportWizard loads Gtk3 (no -init)');
unlike($wizard_src, qr/^use Gtk3 '-init'/m, 'PACImportWizard never re-initializes Gtk3');

# 4 notebook pages: format / source / summary / result.
like($wizard_src, qr/Gtk3::Notebook->new\(\)/, 'the wizard is a Notebook dialog');
like($wizard_src, qr/append_page\(\$self->_buildFormatPage\(\)/, 'page 0: format selection');
like($wizard_src, qr/append_page\(\$self->_buildSourcePage\(\)/, 'page 1: source selection');
like($wizard_src, qr/append_page\(\$self->\{'summary_box'\}/, 'page 2: summary');
like($wizard_src, qr/append_page\(\$self->\{'result_box'\}/, 'page 3: result');

# --- PACImportWizard: OQ-2 radio list, all four formats -----------------------
like($wizard_src, qr/Gtk3::RadioButton->new_with_label\(/, 'OQ-2: the format step is a radio list');
my @fmt_labels = (
    'AsbruX connections (YAML export or backup)',
    'PuTTY (registry export, .reg)',
    'SuperPutty (Sessions.XML)',
    'Remmina (folder of *.remmina files)',
);
for my $fmt (@fmt_labels) {
    like($wizard_src, qr/_t\('\Q$fmt\E'\)/, "the radio list offers: $fmt");
}

# --- PACImportWizard: OQ-7 Remmina takes a FOLDER, others a file --------------
my $choose = extract_sub($wizard_src, '_chooseSource');
ok(defined $choose, '_chooseSource body extracted');
like($choose, qr/\$is_folder = \(\$format eq 'remmina_ini'\)/, 'OQ-7: only Remmina switches to folder mode');
like($choose, qr/GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER/, 'Remmina uses the folder chooser action');
like($choose, qr/GTK_FILE_CHOOSER_ACTION_OPEN/, 'the other formats keep the file chooser action');
like($choose, qr/plan_import_source\(\$format, \$path\)/, 'the pick is validated headlessly before it is stored');
like($choose, qr/\$self->_syncButtons\(\);/,
    'the chooser recalculates the button sensitivity on every path (review critical: Next stuck after choosing)');

# --- PACImportWizard: B3 case-aware filters, per format ------------------------
my $filters = extract_sub($wizard_src, '_filtersFor');
ok(defined $filters, '_filtersFor body extracted');
like($filters, qr/\[\s*_t\('AsbruX YAML files'\),\s*\['\*\.yml',\s*'\*\.YML',\s*'\*\.yaml',\s*'\*\.YAML'\]\s*\]/,
    'the YAML filter carries both cases and the .yaml spelling');
like($filters, qr/\[\s*_t\('PuTTY registry export'\),\s*\['\*\.reg',\s*'\*\.REG'\]\s*\]/,
    'the PuTTY filter carries *.REG next to *.reg (B3)');
like($filters, qr/\[\s*_t\('SuperPutty sessions file'\),\s*\['\*\.xml',\s*'\*\.XML'\]\s*\]/,
    'the SuperPutty filter carries *.XML next to *.xml (B3)');

# --- PACImportWizard: OQ-3 mismatch is an error, NEVER an auto-switch ----------
like($wizard_src, qr/sub _sourceErrorMessage/, 'mismatch errors have a dedicated mapper');
like($wizard_src, qr/_t\(["']The file does not match the selected format/, 'the mismatch error names the problem');
like($wizard_src, qr/looks_like_yaml/, 'a YAML file under an external format gets the YAML hint');
unlike($wizard_src, qr/\$self->\{'format'\}\s*=\s*\$plan->\{'detected'\}/,
    'OQ-3: the chosen format is never switched to the detected one');

# --- PACImportWizard: OQ-4 the YAML branch ends at the summary page ------------
my $run = extract_sub($wizard_src, 'run');
ok(defined $run, 'run body extracted');
# The wizard must DESTROY itself before handing over to the legacy import
# (the FULL branch shows _wConfirm and exec()s the application).
ok(index($run, '$dlg->destroy()') >= 0, 'run destroys the dialog');
ok(index($run, '$dlg->destroy()') < index($run, '__importNodes('),
    'OQ-4: the dialog is gone BEFORE __importNodes is called');
like($run, qr/\$main->__importNodes\(\$self->\{'path'\}, \$self->\{'parent_uuid'\}\)/,
    'the YAML branch calls the legacy import with ($file, $parent_uuid)');
like($run, qr/\$self->\{'page'\}\s*=\s*3;/, 'the external branch advances to the result page');
# F6 OQ-5 opt-in checkbox: read before any widget goes away.
like($run, qr/cb_proxy.*get_active/s, 'the ProxyPassword opt-in is read in the run loop');
ok(index($run, "get_active()") < index($run, '$dlg->destroy()'),
    'the checkbox is read BEFORE the dialog is destroyed (widget lifetime)');
like($wizard_src, qr/Gtk3::CheckButton->new\(_t\('Also import the proxy passwords \(ProxyPassword\)'\)\)/,
    'the opt-in checkbox label is translatable');
like($wizard_src, qr/\$self->\{'format'\} eq 'putty_reg' && \(\$summary->\{'secrets_skipped'\} \/\/ 0\) > 0/,
    'the opt-in checkbox appears for PuTTY only when passwords were dropped');

# --- PACImportWizard: review-fix guards (navigation state machine) -------------
like($run, qr/\$resp eq 'close'/,
    'the page-3 Close button ends the run loop (review critical: dialog re-showed on Close)');
like($run, qr/if \(!\$self->_sourceReady\(\)\)/,
    'the import branch refuses an unsourced state (review major: Import with path=undef)');
like($run, qr/\$self->_syncButtons\(\);\s*\n\s*next;/,
    'a failed _prepareSummary refreshes the buttons before staying on page 1 (review minor)');
like($wizard_src, qr/set_show_tabs\(0\)/,
    'the notebook tab strip is hidden - the page flow is linear (review major: tab-click bypass)');
my $sync = extract_sub($wizard_src, '_syncButtons');
ok(defined $sync, '_syncButtons body extracted');
like($sync, qr/\$default = \$self->_sourceReady\(\) \? 'next' : 'noop'/,
    'page 1 without a ready source defaults to a response no button carries - Enter is a no-op (review minors)');
my $fmt_page = extract_sub($wizard_src, '_buildFormatPage');
ok(defined $fmt_page, '_buildFormatPage body extracted');
like($fmt_page, qr/\$self->_syncButtons\(\);/,
    'changing the format recalculates the button sensitivity (review critical)');
like($wizard_src, qr/No \*\.remmina files found in the selected folder/,
    'an empty Remmina folder gets its own message (review minor)');
my $prepare = extract_sub($wizard_src, '_prepareSummary');
ok(defined $prepare, '_prepareSummary body extracted');
like($prepare, qr/\$plan->\{'class'\} \/\/ classify_asbru_export/,
    'the YAML summary reuses the plan classification instead of re-classifying (review minor)');

# --- PACImportWizard: summary pages consume the commit-1 contracts -------------
like($wizard_src, qr/classify_asbru_export\(\$path\)/, 'the YAML summary uses classify_asbru_export');
like($wizard_src, qr/trim_warnings\(\$summary->\{'warnings'\}, 5\)/, 'the external summary trims warnings via trim_warnings');
like($wizard_src, qr/trim_warnings\(\$res->\{'warnings'\}, 5\)/, 'the result page trims warnings via trim_warnings');
# Markup safety: every dynamic value inside set_markup is escaped with __().
like($wizard_src, qr/__\(\$self->\{'path'\} \/\/ ''\)/, 'the source path is escaped with __()');
like($wizard_src, qr/map \{ __\(_importWarningText\(\$_\)\) \} \@\$shown/,
    'warnings are translated (_importWarningText, OQ-6) and escaped with __()');
like($wizard_src, qr/__\(\$res->\{'container_name'\} \/\/ ''\)/, 'the result group name is escaped with __()');
# Lazy-crypt contract: the wizard never touches crypto (apply does, in PACConfig).
unlike($wizard_src, qr/_cipherCFG|_decipherCFG|PACCryptStore::mark_all/,
    'the wizard never touches crypto (lazy-crypt contract)');

# --- PACImportWizard: the _doImport result contract it renders ------------------
like($run, qr/\(ref \$res \/\/ ''\) ne 'HASH' \|\| !\$res->\{'ok'\}/, 'the wizard checks the _doImport result hash');
like($wizard_src, qr/\$res->\{'added'\}/, 'the result page renders the added count');
like($wizard_src, qr/\$res->\{'secrets_skipped'\}/, 'the result page renders the not-imported password count');
like($wizard_src, qr/\$err eq 'no_sessions'/, 'the failure path maps the no_sessions error code');
like($wizard_src, qr/\$err eq 'no_main'/, 'the failure path maps the no_main error code');

# --- PACConfig: thin entry point ------------------------------------------------
my $import_wizard = extract_sub($config, '_importWizard');
ok(defined $import_wizard, '_importWizard body extracted');
# Target validation stays in PACConfig: the single choke point for both entries.
like($import_wizard, qr/'_is_group'/, 'the thin entry still requires a group target');
like($import_wizard, qr/'_protected'/, 'the thin entry still refuses protected targets');
like($import_wizard, qr/PACImportWizard->new\(\s*config\s*=> \$self,\s*parent_uuid => \$parent_uuid,\s*\)/,
    'the entry constructs the wizard with config + parent');
like($import_wizard, qr/return \$wizard->run\(\);/, 'the entry delegates to the wizard run loop');
# The old inline chooser/preview flow is gone.
unlike($import_wizard, qr/FileChooserDialog/, 'the entry no longer opens a chooser itself');
unlike($config, qr/IMPORT_FORMAT_LABEL/, 'the dead preview-label hash is removed');
# Load order: Gtk3 '-init' must run BEFORE PACImportWizard is loaded.
ok(index($config, "use Gtk3 '-init';") < index($config, 'use PACImportWizard;'),
    'PACConfig initializes Gtk3 before loading PACImportWizard');

# --- PACConfig: _doImport returns a result hash, shows no dialog ---------------
my $doimport = extract_sub($config, '_doImport');
ok(defined $doimport, '_doImport body extracted');
like($doimport, qr/return \{ ok => 0, error => 'no_sessions', warnings => \$summary->\{'warnings'\} \};/,
    'an empty parse returns the no_sessions result');
like($doimport, qr/return \{ ok => 0, error => 'no_main' \};/, 'a missing main window returns the no_main result');
like($doimport, qr/ok\s*=> 1,\s*added\s*=> \$added,\s*container_name\s*=> \$container_name/,
    'success returns the result hash with counts and the container name');
like($doimport, qr/secrets_skipped => \$summary->\{'secrets_skipped'\},\s*warnings\s*=> \$summary->\{'warnings'\},/,
    'the result hash carries the summary secrets/warnings data');
unlike($doimport, qr/_wMessage/, 'the import apply path never shows a dialog (the wizard renders the outcome)');

# --- PACMain: ONE unified menu item (OQ-5 variant A) -----------------------------
like($main, qr/label => _t\('Import connections\.\.\.'\)/, 'the tree menu offers the unified import item');
unlike($main, qr/label => _t\('Import connection\(s\)\.\.\.'\)/, 'the legacy YAML-only menu item is gone');
unlike($main, qr/label => _t\('Import from PuTTY \/ SuperPutty \/ Remmina\.\.\.'\)/, 'the legacy external menu item is gone');
like($main, qr/if \(\@sel == 1\) \{\s*\n\s*\$import_target = /, 'OQ-5: the target resolves only for a single selection');
like($main, qr/\$\$self\{_CFG\}\{'environments'\}\{\$sel\[0\]\}\{'_is_group'\} \|\| \$sel\[0\] eq '__PAC__ROOT__'/,
    'a group/root target is the node itself');
like($main, qr/\$\$self\{_CFG\}\{'environments'\}\{\$sel\[0\]\}\{'parent'\} \/\/ '__PAC__ROOT__'\);/,
    'a connection target is its parent group (root fallback)');
like($main, qr/sensitive => \(defined \$import_target\) \? 1 : 0/, 'OQ-5: multi-selection (no target) disables the item');
like($main, qr/\$PACMain::FUNCS\{_CONFIG\}->_importWizard\(\$import_target\)/, 'the item delegates to the PACConfig wizard');

# --- PACMain: __importNodes gains ONLY optional args (OQ-8 variant A) ------------
like($main, qr/sub __importNodes \{/, 'the legacy YAML import sub still exists');
my $legacy = extract_sub($main, '__importNodes');
ok(defined $legacy, '__importNodes body extracted');
like($legacy, qr/my \$file\s*= shift;\s*my \$parent_override = shift;/,
    'the first two shift()s are the optional ($file, $parent_override)');
like($legacy, qr/my \$parent_uuid = \$parent_override \/\/ \$sel\[0\];/,
    'the override wins over the selection, selection still works');
unlike($legacy, qr/my \$parent_name = /,
    'the dead $parent_name read is gone (it autovivified a junk environments{\'\'}, review major)');
# Chooser fallback (OQ-8): still there for the no-arg form.
like($legacy, qr/if \(!defined \$file\) \{\s*\n\s*my \$choose = Gtk3::FileChooserDialog->new\(/,
    'the chooser block stays as the no-arg fallback');
like($legacy, qr/add_pattern\('\*\.YML'\)/, 'the fallback chooser filter carries the upper-case variants (B3)');
like($legacy, qr/add_pattern\('\*\.yaml'\)/, 'the fallback chooser filter accepts the .yaml spelling');
# Case-insensitive extension check.
like($legacy, qr/\.ya\?ml\\z\/io/, 'the extension check is case-insensitive and accepts .yaml');
# Untouched branches (the plan: only the args/chooser-check change here).
like($legacy, qr/YAML::LoadFile\(\$file\)/, 'the legacy import still reads YAML');
like($legacy, qr/'__PAC__EXPORTED__FULL__'/, 'the FULL branch test is untouched');
like($legacy, qr/exec\(\$\^X, \$0\)/, 'the FULL branch still restarts the application');
like($legacy, qr/\$self->_pasteNodes\(\$parent_uuid, \$child\)/, 'the partial branch still pastes nodes');
like($legacy, qr/PACCryptStore::mark_all\(\$\$self\{_CFG\}\);/, 'the partial branch still re-marks pasted nodes (lazy-crypt)');

done_testing();