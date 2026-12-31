#!/usr/bin/perl
#
# Source-inspection guards for the F7 unified import wizard wiring:
#   - lib/PACImportWizard.pm: the 4-page wizard (format radios -> source ->
#     summary -> result), the OQ decisions it implements (OQ-2 radio list,
#     OQ-3 error on mismatch with NO auto-switch, OQ-4 YAML ends at the
#     summary page, OQ-7 Remmina folder-only chooser, B3 case-aware filters)
#     and its side of the _doImport result contract;
#   - B9 guards: response ids are integer constants (string nicks collapse to
#     0 on XS / fail marshalling on GI), the run loop and the chooser compare
#     numerically, action buttons are default-capable (no grab_default
#     CRITICAL), no string id reaches add_action_widget/set_default_response;
#   - PACConfig::_importWizard is a thin entry: target validation + wizard
#     construction; _doImport returns a result hash and shows no dialog;
#   - PACMain: ONE 'Import connections...' tree menu item (owner decision
#     OQ-5 variant A sensitivity) replacing the two legacy items, and
#     __importNodes gaining ONLY optional ($file, $parent_override) args -
#     the chooser stays as backward-compatible fallback (OQ-8 variant A),
#     the FULL/partial branches stay untouched;
#   - C12.1 l10n gate: the wizard's mnemonic-label msgids exist in the POT and
#     are translated (non-empty, non-fuzzy) in ru/it (C12 ui review MAJOR-2).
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
like($run, qr/\$resp <= 0/,
    'every GTK-generated response ends the run loop (review critical: dialog re-showed on Close; B9: the terminal condition is numeric)');
unlike($wizard_src, qr/\$resp eq '/,
    'B9: response comparisons are numeric, never string nicks');
like($run, qr/if \(!\$self->_sourceReady\(\)\)/,
    'the import branch refuses an unsourced state (review major: Import with path=undef)');
like($run, qr/\$self->_syncButtons\(\);\s*\n\s*next;/,
    'a failed _prepareSummary refreshes the buttons before staying on page 1 (review minor)');
like($wizard_src, qr/set_show_tabs\(0\)/,
    'the notebook tab strip is hidden - the page flow is linear (review major: tab-click bypass)');
my $sync = extract_sub($wizard_src, '_syncButtons');
ok(defined $sync, '_syncButtons body extracted');
like($sync, qr/\$default = \$self->_sourceReady\(\) \? RESP_NEXT : RESP_NOOP/,
    'page 1 without a ready source defaults to RESP_NOOP - a response no button carries, so Enter is a no-op (review minors; B9)');
my $fmt_page = extract_sub($wizard_src, '_buildFormatPage');
ok(defined $fmt_page, '_buildFormatPage body extracted');
like($fmt_page, qr/\$self->_syncButtons\((?:0)?\);/,
    'changing the format recalculates the button sensitivity (review critical)');
like($wizard_src, qr/No \*\.remmina files found in the selected folder/,
    'an empty Remmina folder gets its own message (review minor)');
my $prepare = extract_sub($wizard_src, '_prepareSummary');
ok(defined $prepare, '_prepareSummary body extracted');
like($prepare, qr/\$plan->\{'class'\} \/\/ classify_asbru_export/,
    'the YAML summary reuses the plan classification instead of re-classifying (review minor)');

# --- PACImportWizard: B9 integer response-ids ----------------------------------
# B9: string response nicks ('next', 'back', ...) are unknown to Gtk3 - XS
# coerces them to 0 ("Argument ... isn't numeric"), GI fails marshalling - so
# all buttons shared response 0 and the wizard never advanced.  Pin the
# integer scheme: positive wizard actions, numeric comparisons, default-capable
# buttons, no string ids left anywhere in the wiring.
like($wizard_src, qr/use constant \{/, 'B9: response ids are named constants');
my ($const_block) = $wizard_src =~ /(use constant \{.*?\};)/s;
ok(defined $const_block, 'B9: the constant block was extracted');
my %resp_vals;
for my $name (qw(RESP_BACK RESP_NEXT RESP_IMPORT RESP_NOOP)) {
    if (defined $const_block && $const_block =~ /\b$name\s*=>\s*(\d+)\s*,/) {
        $resp_vals{$name} = $1;
        ok($1 >= 1, "B9: $name is a positive integer (never 0, never a GTK id)");
    } else {
        fail("B9: $name is a positive integer (never 0, never a GTK id)");
    }
}
is(scalar keys %resp_vals, 4, 'B9: all four wizard action constants are defined');
my %seen;
is(scalar(grep { !$seen{$_}++ } values %resp_vals), 4,
    'B9: the wizard action ids are unique');
for my $pair ([RESP_GTK_DELETE_EVENT => -4], [RESP_GTK_ACCEPT => -3],
              [RESP_GTK_CANCEL => -6], [RESP_GTK_CLOSE => -7]) {
    my ($cname, $cval) = @$pair;
    like($const_block // '', qr/\b$cname\s*=>\s*\Q$cval\E\b/,
        "B9: $cname keeps its GtkResponseType value ($cval)");
}
my $action = extract_sub($wizard_src, '_actionButton');
ok(defined $action, '_actionButton body extracted');
like($action // '', qr/set_can_default\(1\)/,
    'B9: action buttons are default-capable (kills the grab_default CRITICAL)');
like($action // '', qr/set_receives_default\(1\)/,
    'B9: action buttons receive default');
like($action // '', qr/add_action_widget\(\$btn, \$id\)/,
    'B9: the numeric id is passed through unchanged');
like($run, qr/_actionButton\(\$dlg, RESP_GTK_CANCEL,/, 'B9: Cancel carries RESP_GTK_CANCEL');
like($run, qr/_actionButton\(\$dlg, RESP_BACK,/,       'B9: Back carries RESP_BACK');
like($run, qr/_actionButton\(\$dlg, RESP_NEXT,/,       'B9: Next carries RESP_NEXT');
like($run, qr/_actionButton\(\$dlg, RESP_IMPORT,/,     'B9: Import carries RESP_IMPORT');
like($run, qr/_actionButton\(\$dlg, RESP_GTK_CLOSE,/,  'B9: Close carries RESP_GTK_CLOSE');
like($sync, qr/\$default = RESP_GTK_CLOSE/, 'B9: page 3 defaults to Close');
like($sync, qr/\$default = RESP_IMPORT/,   'B9: page 2 defaults to Import');
like($sync, qr/set_default_response\(\$default\)/,
    'B9: the default response is still set per page');
unlike($sync, qr/\$default = ['"]/, 'B9: no string default response remains');
unlike($sync, qr/my \$default = ['"]/, 'B9: no string default initializer remains');
like($wizard_src, qr/sub _respId/, 'B9: run() responses are normalized by _respId');
like($wizard_src, qr/'delete-event'\s*=>\s*RESP_GTK_DELETE_EVENT/,
    'B9: the delete-event nick maps to its integer id');
like($wizard_src, qr/return int\(\$raw\) if \$raw =~/,
    'B9: _respId passes integer ids through untouched');
like($wizard_src, qr/\\A-\?\[0-9\]\+\\z/,
    'B9: the integer check is a strict full-string digit pattern (no Unicode \\d)');
like($run, qr/_respId\(\$dlg->run\(\)\)/, 'B9: the run loop normalizes the raw response');
like($run, qr/\$resp == RESP_BACK/,   'B9: Back compares numerically');
like($run, qr/\$resp == RESP_NEXT/,   'B9: Next compares numerically');
like($run, qr/\$resp == RESP_IMPORT/, 'B9: Import compares numerically');
unlike($choose, qr/GTK_RESPONSE_ACCEPT['"]|GTK_RESPONSE_CANCEL['"]/,
    'B9: the chooser no longer passes string response ids');
unlike($choose, qr/\$out eq 'accept'/, 'B9: the chooser compares numerically');
like($choose, qr/_respId\(\$chooser->run\(\)\)/, 'B9: the chooser normalizes its response');
like($choose, qr/RESP_GTK_ACCEPT/, 'B9: the chooser accept path uses the integer id');
unlike($wizard_src, qr/(?:add_action_widget|set_default_response)\([^)]*['"]/,
    'B9: recurrence guard - no string literal inside the action/default wiring');

# B9 (review minor): _respId is pure Perl - run it for real instead of only
# eyeballing the source.  Lift the constants, the nick table and the sub into
# a throw-away package and put the whole input table through it: integers and
# numeric strings pass through, known GTK nicks map to their enum id, and
# everything else (undef, the old B9 string nicks, junk like '1.5' or '+1')
# normalizes to undef, which the run loop treats as terminal.
my $respid_body = extract_sub($wizard_src, '_respId');
ok(defined $respid_body, 'B9: _respId body extracted for the behavioural test');
my ($nick_block) = $wizard_src =~ /(my %NICK_TO_RESP = \(.*?\);)/s;
ok(defined $nick_block, 'B9: the nick table was extracted');
like($nick_block // '', qr/'accept'\s*=>\s*RESP_GTK_ACCEPT\b/,
    'B9: the accept nick maps to RESP_GTK_ACCEPT (a typo would silently break the chooser)');
like($respid_body // '', qr/return undef unless defined \$raw/,
    'B9: _respId normalizes undef to undef');
like($respid_body // '', qr/return undef;\s*\z/,
    'B9: _respId ends in the undef fallback for unknown inputs');
my $sandbox = "package B9_RespId_Sandbox;\nuse strict;\nuse warnings;\n"
            . ($const_block // '') . "\n" . ($nick_block // '') . "\n"
            . 'sub _respId {' . ($respid_body // '') . "\n}\n1;\n";
my $sandbox_ok = eval $sandbox;
ok($sandbox_ok, 'B9: the _respId sandbox compiles') or diag($@);
SKIP: {
    skip 'sandbox did not compile', 22 unless $sandbox_ok;
    my @cases = (
        [undef,          'undef'],
        [0,              '0'],
        [1,              '1'],
        [2,              '2'],
        [3,              '3'],
        [4,              '4'],
        [-7,             '-7'],
        ['-7',           '-7'],
        ['close',        '-7'],
        ['cancel',       '-6'],
        ['accept',       '-3'],
        ['delete-event', '-4'],
        ['none',         '-1'],
        ['next',         'undef'],   # the old B9 string nicks must not pass through
        ['back',         'undef'],
        ['import',       'undef'],
        ['noop',         'undef'],
        ['1.5',          'undef'],
        ['+1',           'undef'],
        [' 2 ',          'undef'],
        ["2\n",          'undef'],
        ['',             'undef'],
    );
    for my $case (@cases) {
        my ($in, $want) = @$case;
        my $got = B9_RespId_Sandbox::_respId($in);
        my $in_label   = defined $in   ? "'$in'" : 'undef';
        my $want_label = defined $want ? $want   : 'undef';
        my $got_label  = defined $got  ? $got    : 'undef';
        is($got_label, $want_label, "B9: _respId($in_label) => $want_label");
    }
}

# --- PACImportWizard: B9 UI-review fixes (the pages 2-3 the fix opens) ----------
# The integer response ids let the wizard reach the summary/result pages for
# the first time - and there the UI review found: children packed into the
# already-shown page boxes stayed hidden (empty pages), _sourceHint lost its
# invocant and showed the Remmina hint for every format, and Enter re-opened
# the chooser instead of advancing because focus never moved to the default
# button.  Pin all three, plus the Cancel visibility on the result page.
my $sum_sub = extract_sub($wizard_src, '_rebuildSummaryPage');
ok(defined $sum_sub, 'the summary builder body was extracted');
my $sum_shows = () = ($sum_sub // '') =~ /\$box->show_all\(\)/g;
is($sum_shows, 2,
    'the summary builder shows its children on both exits (YAML early return + external fall-through)');
my $res_sub = extract_sub($wizard_src, '_rebuildResultPage');
ok(defined $res_sub, 'the result builder body was extracted');
my $res_shows = () = ($res_sub // '') =~ /\$box->show_all\(\)/g;
is($res_shows, 1, 'the result builder shows its children');
like($sync, qr/'btn_cancel'\}->set_visible\(\$page <= 2\)/,
    'Cancel is hidden on the result page (the import cannot be cancelled there)');
like($sync, qr/\$focus->grab_focus\(\) if \$grab && defined \$focus/,
    'focus follows the page-default button so Enter advances instead of re-opening the chooser');
like($sync, qr/\$page == 1 && \$self->_sourceReady\(\)\)\s*\{\s*\$focus = \$self->\{'btn_next'\};/,
    'page 1 focuses Next only once a valid source is ready');
like($fmt_page, qr/_syncButtons\(0\)/,
    'B9 (UI re-review): the format-radio toggled handler refreshes buttons without moving focus (arrow-key navigation)');
# _sourceHint is called as a method - run it for real with an invocant.
my $hint_body = extract_sub($wizard_src, '_sourceHint');
ok(defined $hint_body, 'the _sourceHint body was extracted');
like($hint_body // '', qr/my \(\$self, \$format\) = \@_;/,
    '_sourceHint takes the invocant first (it is called as a method)');
my $hint_sandbox = "package B9_Hint_Sandbox;\nuse strict;\nuse warnings;\n"
                  . 'sub _t { return $_[0]; }' . "\n"
                  . 'sub _sourceHint {' . ($hint_body // '') . "\n}\n1;\n";
my $hint_ok = eval $hint_sandbox;
ok($hint_ok, 'the _sourceHint sandbox compiles') or diag($@);
SKIP: {
    skip 'sandbox did not compile', 4 unless $hint_ok;
    my $invocant = bless {}, 'B9_Hint_Caller';
    is(B9_Hint_Sandbox::_sourceHint($invocant, 'asbru_yml'),
       'Choose an AsbruX YAML export or backup file.',
       '_sourceHint(asbru_yml) returns the YAML hint');
    is(B9_Hint_Sandbox::_sourceHint($invocant, 'putty_reg'),
       'Choose a PuTTY registry export file (.reg).',
       '_sourceHint(putty_reg) returns the registry hint');
    is(B9_Hint_Sandbox::_sourceHint($invocant, 'superputty_xml'),
       'Choose a SuperPutty Sessions.XML file.',
       '_sourceHint(superputty_xml) returns the SuperPutty hint');
    is(B9_Hint_Sandbox::_sourceHint($invocant, 'remmina_ini'),
       'Choose a folder containing *.remmina files (all of them are imported).',
       '_sourceHint(remmina_ini) returns the folder hint');
}

# --- PACImportWizard: C12 NIT-6/NIT-7 (mnemonics, enum params, hint width) -------
# C12: the action buttons and the dynamic Choose button parse leading-'_'
# mnemonics via new_with_mnemonic (NIT-6).  The dialog flags and the chooser
# action stay GI enum nick strings: GI 0.038 rejects integers for enum
# parameters (Gtk3.pm:1136/:1190), unlike B9's gint response ids (NIT-7).
# The page-1 hint gets a max-width-chars cap so long translations wrap
# instead of stretching the dialog (TODO: wizard layout).
# Review M1: pin the exact constructor call - the _actionButton comment also
# contains 'new_with_mnemonic', so a bare substring pin stayed green even if
# the code regressed to new()+set_label().
like($action // '', qr/Gtk3::Button->new_with_mnemonic\(\$label\)/,
    'C12: action buttons parse mnemonics (NIT-6)');
for my $pair ([RESP_GTK_CANCEL => '_Cancel'], [RESP_BACK => '_Back'],
              [RESP_NEXT => '_Next'], [RESP_IMPORT => '_Import'],
              [RESP_GTK_CLOSE => '_Close']) {
    my ($cname, $mnem) = @$pair;
    like($run, qr/_actionButton\(\$dlg, $cname,\s*_t\('\Q$mnem\E'\)\)/,
        "C12: the $cname button carries the '$mnem' mnemonic label");
}
my $src_page = extract_sub($wizard_src, '_buildSourcePage');
ok(defined $src_page, '_buildSourcePage body extracted');
like($src_page // '', qr/'btn_choose'\} = Gtk3::Button->new_with_mnemonic\(''\)/,
    'C12: the Choose button parses mnemonics for its dynamic label');
like($src_page // '', qr/'lbl_source_info'\}->set_max_width_chars\(60\)/,
    'C12: the page-1 hint natural width is capped (TODO: wizard layout)');
my $upd_src = extract_sub($wizard_src, '_updateSourceUi');
ok(defined $upd_src, '_updateSourceUi body extracted');
like($upd_src // '', qr/set_label\(\$is_folder \? _t\('Choose _folder\.\.\.'\) : _t\('Choose _file\.\.\.'\)\)/,
    'C12: the dynamic Choose labels carry an f-mnemonic (Cancel owns C)');
unlike($upd_src // '', qr/_t\('_Choose (?:file|folder)/,
    'C12.1: no duplicate-mnemonic _Choose label (Alt+C dead key, ui review)');
like($run, qr/new_with_buttons\([^;]*'modal'/s,
    'C12: the dialog flags stay the GI nick string (GI rejects integer flags - NIT-7)');

# --- PACImportWizard: C12.1 msgid l10n gate (C12 ui review MAJOR-2) -------------
# The mnemonic labels are user-visible msgids and must ship with their
# catalogs: the original C24 deferral left ru/it users an English button row
# (Back/Next/Import/Close/Choose) between C12 and C24, so the l10n part was
# pulled forward into the fix commit.  '_Cancel' already existed (PACTerminal;
# its pot/ru/it refs now list PACImportWizard too).  The ru/it translations
# keep each page's mnemonic letters unique (GTK never activates duplicates):
# it «I_ndietro» underlines 'n' because «_Indietro» and «_Importa» would both
# store 'i' on the summary page (Cancel/Back/Import).
my $pot = slurp(File::Spec->catfile($root, 'po', 'asbru-cm.pot'), 'po/asbru-cm.pot');
my $ru  = slurp(File::Spec->catfile($root, 'po', 'ru.po'),        'po/ru.po');
my $it  = slurp(File::Spec->catfile($root, 'po', 'it.po'),        'po/it.po');
for my $msgid ('_Cancel', '_Back', '_Next', '_Import', '_Close',
               'Choose _file...', 'Choose _folder...') {
    like($pot, qr/^msgid "\Q$msgid\E"$/m, "l10n: '$msgid' is in the POT");
    for my $lang (['ru', $ru], ['it', $it]) {
        my ($name, $cat) = @$lang;
        my ($str) = $cat =~ /^msgid "\Q$msgid\E"\nmsgstr "(.*)"$/m;
        ok(defined $str && length $str, "l10n: $name translates '$msgid'");
        unlike($cat, qr/^#, fuzzy\nmsgid "\Q$msgid\E"$/m,
            "l10n: the $name '$msgid' entry is not fuzzy");
    }
}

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