#!/usr/bin/perl
#
# Source-inspection guards for the F6 external-import wiring:
#   - the Glade footer button btnImportExternal (config footer, stock open);
#   - the PACConfig import pipeline (_importWizard -> PACImportWizard ->
#     _doImport): target validation, the parse dispatch, delegation to the
#     Gtk-free PACImport::place_import (C14), lazy-crypt mark_all (never
#     hand-encrypted), tree/tray/changed refresh, and the F7 result contract
#     (a result hash, no dialog in the apply path);
#   - the legacy YAML import (__importNodes) branches stay untouched.
#
# F7 NOTE: the wizard UI itself (PACImportWizard.pm), the unified tree menu
# item and the B3 chooser filters moved to test_f7_import_wizard_wiring.pl.
#
# PACConfig/PACMain pull Gtk3 '-init' at compile time and a functional test
# would need a display plus a live configuration; these guards inspect the
# source text only - same pattern as test_lazy_crypt_wiring.pl.  The parser
# behaviour is covered by test_import_parsers.pl and the Gtk-free record
# placement (C14) by test_import_placement.pl.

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
# same extraction as test_lazy_crypt_wiring.pl.
sub extract_sub {
    my ($src, $name) = @_;
    my ($body) = $src =~ /sub \Q$name\E\s*\{(.*?)\n\}/s;
    return $body;
}

my $glade    = slurp(File::Spec->catfile($root, 'res', 'asbru.glade'), 'asbru.glade');
my $config   = slurp(File::Spec->catfile($lib, 'PACConfig.pm'), 'PACConfig.pm');
my $main     = slurp(File::Spec->catfile($lib, 'PACMain.pm'), 'PACMain.pm');
my $import   = slurp(File::Spec->catfile($lib, 'PACImport.pm'), 'PACImport.pm');

# --- Glade: the footer button ------------------------------------------------
like($glade, qr/id="btnImportExternal"/, 'glade defines btnImportExternal');
like($glade, qr/id="btnImportExternal">\s*<property name="label">gtk-open<\/property>/,
    'btnImportExternal uses the gtk-open stock label');
# It must sit inside hbuttonbox2 (the left footer box), after btnExportYAML.
my ($footer) = $glade =~ /id="hbuttonbox2"(.*?)id="hbuttonbox1"/s;
ok(defined $footer, 'footer button box extracted');
like($footer, qr/id="btnImportExternal"/, 'btnImportExternal lives in hbuttonbox2');
ok(index($footer, 'id="btnExportYAML"') < index($footer, 'id="btnImportExternal"'),
    'btnImportExternal is ordered after btnExportYAML');
like($footer, qr/id="btnImportExternal".*?<property name="position">2<\/property>/s,
    'btnImportExternal is packed at position 2');

# --- PACConfig: imports and button wiring -----------------------------------
like($config, qr/^use PACImport;/m, 'PACConfig imports PACImport');
like($config, qr/^use Data::UUID;/m, 'PACConfig imports Data::UUID');
# Sibling convention (btnResetDefaults/btnExportYAML): explicit image + label.
like($config, qr/_\(\$self, 'btnImportExternal'\)->set_image\(Gtk3::Image->new_from_icon_name\('document-open', 'button'\)\);/,
    'btnImportExternal gets the document-open button image');
like($config, qr/_\(\$self, 'btnImportExternal'\)->set_label\(_t\('Import connections\.\.\.'\)\);/,
    'btnImportExternal gets an explicit translatable label (F7 OQ-1)');
like($config, qr/_\(\$self, 'btnImportExternal'\)->signal_connect\('clicked' => sub \{\s*\n\s*\$self->_importWizard\(\);/,
    'btnImportExternal clicked opens the import wizard');

# --- PACConfig: the wizard entry (F7: thin delegate) ---------------------------
my $wizard = extract_sub($config, '_importWizard');
ok(defined $wizard, '_importWizard body extracted');
# Target validation: root or a non-protected group only (single choke point
# for both entry paths - footer button and tree menu).
like($wizard, qr/'_is_group'/, 'the entry requires a group target');
like($wizard, qr/'_protected'/, 'the entry refuses protected targets');
like($wizard, qr/PACImportWizard->new\(/, 'the entry constructs the F7 wizard');
like($wizard, qr/return \$wizard->run\(\);/, 'the entry delegates to the wizard run loop');
# The wizard UI (preview counts/warnings, the PuTTY-only ProxyPassword
# opt-in checkbox, B3 filters) and the tree-menu wiring are pinned in
# test_f7_import_wizard_wiring.pl.

# --- PACConfig: the parse dispatch -------------------------------------------
my $parse = extract_sub($config, '_parseImportFile');
ok(defined $parse, '_parseImportFile body extracted');
like($parse, qr/PACImport::parse_putty_reg\(\$path, include_proxy_pass => \(\$include_proxy_pass \? 1 : 0\)\)/,
    'PuTTY is parsed with the explicit include_proxy_pass flag');
like($parse, qr/PACImport::parse_superputty_xml\(\$path\)/, 'SuperPutty is parsed');
like($parse, qr/PACImport::parse_remmina\(\$path\)/, 'Remmina is parsed');
like($parse, qr/unknown import format/, 'an unknown format fails into an empty summary');

# --- PACConfig: applying the import ------------------------------------------
my $doimport = extract_sub($config, '_doImport');
ok(defined $doimport, '_doImport body extracted');
like($doimport, qr/_parseImportFile\(\$path, \$format, \$include_proxy_pass\)/,
    'the import re-parses with the confirmed options');
# Container group name: translated base + sibling-unique suffix.  The base
# names are direct _t() literals in a helper (not a hash lookup) so that
# xgettext extracts them into the catalog.
like($doimport, qr/_importGroupBaseName\(\$format\)/, 'the container group name goes through the base-name helper');
my $basename = extract_sub($config, '_importGroupBaseName');
ok(defined $basename, '_importGroupBaseName body extracted');
like($basename, qr/_t\('Imported from Putty'\)/, 'the PuTTY container name is a translatable literal');
like($basename, qr/_t\('Imported from SuperPutty'\)/, 'the SuperPutty container name is a translatable literal');
like($basename, qr/_t\('Imported from Remmina'\)/, 'the Remmina container name is a translatable literal');
like($basename, qr/_t\('Imported sessions'\)/, 'the fallback container name is a translatable literal');
# C16 (F6 review commit 3): bind each format to its container name - the
# literals above could be swapped between branches without notice.  The
# fallback must stay the unconditional tail return (unknown formats).
like($basename, qr/return _t\('Imported from Putty'\)\s+if \$format eq 'putty_reg';/,
    "format 'putty_reg' maps to 'Imported from Putty'");
like($basename, qr/return _t\('Imported from SuperPutty'\)\s+if \$format eq 'superputty_xml';/,
    "format 'superputty_xml' maps to 'Imported from SuperPutty'");
like($basename, qr/return _t\('Imported from Remmina'\)\s+if \$format eq 'remmina_ini';/,
    "format 'remmina_ini' maps to 'Imported from Remmina'");
like($basename, qr/return _t\('Imported sessions'\);\s*\z/,
    'the fallback name is the unconditional tail return');
# C14: the record-placement data side (container group, folder chain cache,
# connection records) moved to the Gtk-free PACImport::place_import helper;
# its behaviour is verified functionally in t/lib/test_import_placement.pl
# (shared folder -> same parent uuid, folder created once, record key layout,
# sibling-unique names, nodes order).  These guards pin the wiring: _doImport
# delegates placement, keeps the translatable description literals here for
# xgettext, and owns the widget/state side.  The shared-folder regression
# guard (review finding, F6 commit 2) now pins the helper's cache-hit
# re-parenting.
like($doimport, qr/PACImport::place_import\(\$\$self\{_CFG\}, \\\@sessions, \$parent_uuid, \$base_name,/,
    'record placement is delegated to the Gtk-free helper');
like($import, qr/sub place_import \{/, 'the placement helper exists in PACImport');
like($import, qr/if \(defined \$folder_groups\{\$key\}\) \{\s*\n\s*\$parent = \$folder_groups\{\$key\};\s*\n\s*next;/,
    'a cached folder level re-parents the record (shared-folder regression)');
like($import, qr/resolve_group_name\(\$cfg, \$parent_uuid, \$base_name\)/,
    'the container group name is sibling-unique');
like($import, qr/resolve_group_name\(\$cfg, \$parent, \$folders\[\$i\]\)/,
    'folder group names are sibling-unique too');
like($import, qr/resolve_group_name\(\$cfg, \$parent, \$rec->\{'name'\}\)/,
    'connection names are sibling-unique within their parent');
# The description literals stay in PACConfig so xgettext extracts them; the
# helper stays gettext-free (OQ-6) and receives them via callbacks.
like($doimport, qr/sprintf\(_t\("Connection group '%s'"\)/,
    'the group description literal stays extractable in PACConfig');
like($doimport, qr/sprintf\(_t\("Connection with '%s'"\)/,
    'the connection description literal stays extractable in PACConfig');
# Group records (helper): same shape as groupAddBtn.
like($import, qr/'_is_group'\} = 1/, 'imported groups are marked _is_group');
like($import, qr/'children'\} = \{\}/, 'imported groups get an empty children hash');
like($import, qr/'children'\}\{\$uuid\} = 1/, 'the parent child list is updated');
# Connection records (helper): F2 name==title, no password, flat proxy keys.
like($import, qr/'title'\} = \$cname;/, 'F2: the imported title equals the name');
like($import, qr/'pass'\} = '';/, 'imported connections never carry a password');
like($import, qr/'use proxy'\} = 1;/, 'a proxy record enables use proxy');
like($import, qr/'proxy ip'\} = \$proxy->\{'ip'\}/, 'the proxy ip is mapped to the flat key');
like($import, qr/'proxy port'\} = \$proxy->\{'port'\}/, 'the proxy port is mapped to the flat key');
like($import, qr/'proxy user'\} = \$proxy->\{'user'\}/, 'the proxy user is mapped to the flat key');
like($import, qr/'proxy pass'\} = \$proxy->\{'pass'\}/, 'the proxy pass is mapped to the flat key');
like($import, qr/'use proxy'\} = 0;/, 'non-proxy connections keep use proxy off');
# Tree + state refresh (_doImport's widget side): nodes in creation order,
# every parent precedes its child, so no _addNode can miss its tree parent.
like($doimport, qr/\$tree->_addNode\(\$node->\{'parent'\}, \$node->\{'uuid'\}, \$main->__treeBuildNodeName\(\$node->\{'uuid'\}\), \$icon\)/,
    'placed nodes are added to the tree in creation order');
like($doimport, qr/\$main->\{_METHODS\}\{ \$node->\{'method'\} \}\{'icon'\}/,
    'connection nodes get their method icon');
like($doimport, qr/_cfgSanityCheck\(\$\$self\{_CFG\}\);/, 'the batch is normalized by _cfgSanityCheck');
like($doimport, qr/PACCryptStore::mark_all\(\$\$self\{_CFG\}\);/,
    'imported secrets are marked for the save-time cipher (lazy-crypt)');
like($doimport, qr/\$tree->_setTreeFocus\(\$container_uuid\);/, 'the tree focuses the new container');
like($doimport, qr/\$tray->set_tray_menu\(\) if defined \$tray;/, 'the tray menu is refreshed (optional tray safe)');
like($doimport, qr/\$main->_setCFGChanged\(1\);/, 'the cfg is marked changed');
# F7: the outcome is a result hash for the wizard - no dialog in this path.
like($doimport, qr/return \{ ok => 0, error => 'no_sessions'/, 'an empty parse returns the no_sessions result');
unlike($doimport, qr/_wMessage/, 'the apply path shows no dialog (the wizard renders the outcome)');
# No hand-rolled crypto: the save path owns encryption.
unlike($doimport, qr/_cipherCFG|encrypt_env|_wSetPACPassword/,
    'the import never encrypts by hand (lazy-crypt contract)');

# --- PACMain: tree-menu wiring moved to F7 --------------------------------------
# The unified 'Import connections...' item (OQ-5 sensitivity, parent
# resolution, delegation) is pinned in test_f7_import_wizard_wiring.pl.

# --- PACMain: the legacy YAML import stays untouched --------------------------
like($main, qr/sub __importNodes \{/, 'the legacy YAML import sub still exists');
my $legacy = extract_sub($main, '__importNodes');
ok(defined $legacy, '__importNodes body extracted');
like($legacy, qr/YAML::LoadFile\(\$file\)/, 'the legacy import still reads YAML');
like($legacy, qr/\$self->_pasteNodes\(\$parent_uuid, \$child\)/, 'the legacy import still pastes nodes');

done_testing();
