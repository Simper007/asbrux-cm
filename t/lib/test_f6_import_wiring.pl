#!/usr/bin/perl
#
# Source-inspection guards for the F6 external-import wiring:
#   - the Glade footer button btnImportExternal (config footer, stock open);
#   - the PACConfig wizard (_importWizard -> _doImport) and its contract:
#     format detection, preview with counts/warnings, the PuTTY-only
#     ProxyPassword opt-in checkbox (OQ-5), secrets never imported by
#     default, container+folder groups via resolve_group_name, flat proxy
#     keys, lazy-crypt mark_all (never hand-encrypted), tree/tray/changed
#     refresh;
#   - the PACMain tree context-menu item delegating to the wizard;
#   - the legacy YAML import (__importNodes) stays untouched.
#
# PACConfig/PACMain pull Gtk3 '-init' at compile time and a functional test
# would need a display plus a live configuration; these guards inspect the
# source text only - same pattern as test_lazy_crypt_wiring.pl.  The parser
# behaviour is covered by test_import_parsers.pl.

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
like($config, qr/_\(\$self, 'btnImportExternal'\)->set_label\(_t\('Import sessions\.\.\.'\)\);/,
    'btnImportExternal gets an explicit translatable label');
like($config, qr/_\(\$self, 'btnImportExternal'\)->signal_connect\('clicked' => sub \{\s*\n\s*\$self->_importWizard\(\);/,
    'btnImportExternal clicked opens the import wizard');

# --- PACConfig: the wizard ---------------------------------------------------
my $wizard = extract_sub($config, '_importWizard');
ok(defined $wizard, '_importWizard body extracted');
like($wizard, qr/PACImport::detect_format\(\$path\)/, 'the wizard detects the format');
like($wizard, qr/!defined \$format/, 'an unrecognized file is reported, not imported');
# Target validation: root or a non-protected group only.
like($wizard, qr/'_is_group'/, 'the wizard requires a group target');
like($wizard, qr/'_protected'/, 'the wizard refuses protected targets');
# First parse without proxy passwords (OQ-5 default), then the preview.
like($wizard, qr/_parseImportFile\(\$path, \$format, 0\)/,
    'the preview parse drops proxy passwords by default (OQ-5)');
like($wizard, qr/Sessions to import/, 'the preview shows the session count');
like($wizard, qr/Passwords not imported/, 'the preview shows the not-imported password count');
# The opt-in checkbox: PuTTY only, and only when passwords were dropped.
like($wizard, qr/\$format eq 'putty_reg' && \$summary->\{'secrets_skipped'\} > 0/,
    'the ProxyPassword checkbox appears for PuTTY only when passwords were dropped');
like($wizard, qr/Gtk3::CheckButton->new\(_t\(/, 'the checkbox label is translatable');
like($wizard, qr/Read the checkbox BEFORE destroying the dialog/,
    'the checkbox is read before the dialog is destroyed (widget lifetime)');
like($wizard, qr/\$self->_doImport\(\$path, \$format, \$include_proxy, \$parent_uuid\)/,
    'accepting the preview applies the import');
# Markup safety: the path and warnings are escaped with __().
like($wizard, qr/__\(\$path\)/, 'the file path is escaped with __() in markup messages');
like($wizard, qr/map \{ __\(\$_\) \} \@warnings/, 'parser warnings are escaped with __()');
# B3: GTK globs are case-sensitive on Linux, so EVERY chooser filter needs an
# upper-case variant next to its lower-case patterns (the owner's Sessions.XML
# was hidden by the lower-case-only filter). Pin each filter's pattern list
# separately: a token surviving only in the combined "Supported exports"
# filter would hide a per-filter regression.
like($wizard, qr/_t\('Supported exports'\),\s*\['\*\.reg',\s*'\*\.REG',\s*'\*\.xml',\s*'\*\.XML',\s*'\*\.remmina',\s*'\*\.REMMINA'\]/,
    'the combined filter lists both cases for all three extensions');
like($wizard, qr/_t\('PuTTY registry export'\),\s*\['\*\.reg',\s*'\*\.REG'\]/,
    'the PuTTY filter carries *.REG next to *.reg');
like($wizard, qr/_t\('SuperPutty sessions file'\),\s*\['\*\.xml',\s*'\*\.XML'\]/,
    'the SuperPutty filter carries *.XML next to *.xml');
like($wizard, qr/_t\('Remmina profile files'\),\s*\['\*\.remmina',\s*'\*\.REMMINA'\]/,
    'the Remmina filter carries *.REMMINA next to *.remmina');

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
like($doimport, qr/PACImport::resolve_group_name\(\$\$self\{_CFG\}, \$parent_uuid, \$base_name\)/,
    'the container group name is sibling-unique');
like($doimport, qr/PACImport::resolve_group_name\(\$\$self\{_CFG\}, \$parent, \$folders\[\$i\]\)/,
    'folder group names are sibling-unique too');
# Regression (review finding, F6 commit 2): a cache hit on the folder chain
# must re-parent the record from the cache, otherwise sessions sharing a
# folder (the SuperPutty/Remmina norm) land at the container level instead
# of inside their folder.  NOTE: source inspection cannot verify placement -
# PACConfig pulls Gtk3 '-init' so a behavioural test needs a Gtk-free helper
# (two records with one folder_path -> same parent uuid, folder built once);
# that refactor is deliberately out of scope here, the pattern pin guards the
# fix.
like($doimport, qr/if \(defined \$folder_groups\{\$key\}\) \{\s*\n\s*\$parent = \$folder_groups\{\$key\};\s*\n\s*next;/,
    'a cached folder level re-parents the record (shared-folder regression)');
like($doimport, qr/PACImport::resolve_group_name\(\$\$self\{_CFG\}, \$parent, \$rec->\{'name'\}\)/,
    'connection names are sibling-unique within their parent');
# Group records: same shape as groupAddBtn.
like($doimport, qr/_addImportGroup\(\$self, \$container_uuid, \$parent_uuid, \$container_name, \$group_icon\)/,
    'the container group is created through the shared helper');
my $addgroup = extract_sub($config, '_addImportGroup');
ok(defined $addgroup, '_addImportGroup body extracted');
like($addgroup, qr/'_is_group'\} = 1/, 'imported groups are marked _is_group');
like($addgroup, qr/'children' => \{\}|'children'\} = \{\}/, 'imported groups get an empty children hash');
like($addgroup, qr/sprintf\(_t\("Connection group '%s'"\)/, 'group description is the localized auto text');
like($addgroup, qr/'children'\}\{\$uuid\} = 1/, 'the parent child list is updated');
like($addgroup, qr/__treeBuildNodeName\(\$uuid\)/, 'the tree node name goes through the escaping builder');
# Connection records: F2 name==title, no password, flat proxy keys.
like($doimport, qr/'title'\} = \$cname;/, 'F2: the imported title equals the name');
like($doimport, qr/'pass'\} = '';/, 'imported connections never carry a password');
like($doimport, qr/'use proxy'\} = 1;/, 'a proxy record enables use proxy');
like($doimport, qr/'proxy ip'\} = \$proxy->\{'ip'\}/, 'the proxy ip is mapped to the flat key');
like($doimport, qr/'proxy port'\} = \$proxy->\{'port'\}/, 'the proxy port is mapped to the flat key');
like($doimport, qr/'proxy user'\} = \$proxy->\{'user'\}/, 'the proxy user is mapped to the flat key');
like($doimport, qr/'proxy pass'\} = \$proxy->\{'pass'\}/, 'the proxy pass is mapped to the flat key');
like($doimport, qr/'use proxy'\} = 0;/, 'non-proxy connections keep use proxy off');
# Tree + state refresh.
like($doimport, qr/\$tree->_addNode\(\$parent, \$cuuid, \$main->__treeBuildNodeName\(\$cuuid\), \$conn_icon\)/,
    'connections are added to the tree with their method icon');
like($doimport, qr/\$main->\{_METHODS\}\{\$method\}\{'icon'\}/, 'the method icon comes from _METHODS');
like($doimport, qr/_cfgSanityCheck\(\$\$self\{_CFG\}\);/, 'the batch is normalized by _cfgSanityCheck');
like($doimport, qr/PACCryptStore::mark_all\(\$\$self\{_CFG\}\);/,
    'imported secrets are marked for the save-time cipher (lazy-crypt)');
like($doimport, qr/\$tree->_setTreeFocus\(\$container_uuid\);/, 'the tree focuses the new container');
like($doimport, qr/\$tray->set_tray_menu\(\) if defined \$tray;/, 'the tray menu is refreshed (optional tray safe)');
like($doimport, qr/\$main->_setCFGChanged\(1\);/, 'the cfg is marked changed');
like($doimport, qr/__\(\$container_name\)/, 'the success message escapes the group name');
# No hand-rolled crypto: the save path owns encryption.
unlike($doimport, qr/_cipherCFG|encrypt_env|_wSetPACPassword/,
    'the import never encrypts by hand (lazy-crypt contract)');

# --- PACMain: the tree context-menu item -------------------------------------
like($main, qr/label => _t\('Import from PuTTY \/ SuperPutty \/ Remmina\.\.\.'\)/,
    'the tree menu offers the external import');
like($main, qr/\$PACMain::FUNCS\{_CONFIG\}->_importWizard\(\$ext_import_parent\)/,
    'the menu item delegates to the PACConfig wizard');
like($main, qr/my \$ext_import_parent = \(\$\$self\{_CFG\}\{'environments'\}\{\$sel\[0\]\}\{'_is_group'\} \|\| \$sel\[0\] eq '__PAC__ROOT__'\)/,
    'the parent is the selected group (or root)');
like($main, qr/\$\$self\{_CFG\}\{'environments'\}\{\$sel\[0\]\}\{'parent'\} \/\/ '__PAC__ROOT__'\);/,
    'a missing parent falls back to root');
like($main, qr/\$\$self\{_CFG\}\{'environments'\}\{\$sel\[0\]\}\{'parent'\} \/\/ '__PAC__ROOT__'/,
    'a selected connection imports under its own parent group');

# --- PACMain: the legacy YAML import stays untouched --------------------------
like($main, qr/sub __importNodes \{/, 'the legacy YAML import sub still exists');
my $legacy = extract_sub($main, '__importNodes');
ok(defined $legacy, '__importNodes body extracted');
like($legacy, qr/YAML::LoadFile\(\$file\)/, 'the legacy import still reads YAML');
like($legacy, qr/\$self->_pasteNodes\(\$parent_uuid, \$child\)/, 'the legacy import still pastes nodes');
like($main, qr/label => _t\('Import connection\.\.\.'\)|label => _t\('Import connection\(s\)\.\.\.'\)/,
    'the legacy YAML import menu item is still offered');

done_testing();
