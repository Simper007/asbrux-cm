#!/usr/bin/perl
#
# Mapping guards for the OQ-6 warning codes (owner decision 2026-12-29):
# PACImport warnings are coded entries { code, args } and the GUI layer maps
# each code to a translated msgid in PACUtils::_importWarningText.  These
# guards pin the contract between the two layers:
#   - the producer code set (the _warning('code', ...) call sites in
#     PACImport) is exactly the accepted 15-code inventory and is fully
#     mapped by one branch per code;
#   - every branch is a single line with a literal _t() msgid, so xgettext
#     extracts it (no computed msgids - the l10n pipeline needs literals);
#   - the %s placeholder count of each msgid matches the producer arity and
#     the accepted arity table;
#   - an unknown code falls back to the translated 'Unrecognized import
#     warning: %s' carrying the code itself; plain strings (defensive
#     producers such as PACConfig's parse-error fallback) pass through;
#   - _importWarningText is exported through @EXPORT and BOTH wizard display
#     sites plus PACConfig::_importNoSessionsMessage render through it;
#   - the PACImport POD documents the full code inventory.
#
# The functional block extracts the REAL _importWarningText source verbatim
# and runs it in a sandbox package with _t stubbed to msgid pass-through:
# headless (no Gtk3 - PACUtils pulls it at compile time, no locale/catalog
# state) yet testing the real code; the real gettext path is the i18n test's
# job.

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

my $import_src = slurp(File::Spec->catfile($lib, 'PACImport.pm'), 'PACImport.pm');
my $utils_src  = slurp(File::Spec->catfile($lib, 'PACUtils.pm'), 'PACUtils.pm');
my $wizard_src = slurp(File::Spec->catfile($lib, 'PACImportWizard.pm'), 'PACImportWizard.pm');
my $config_src = slurp(File::Spec->catfile($lib, 'PACConfig.pm'), 'PACConfig.pm');

# POD and the __END__ tail are documentation, not code (same stripping as
# the gettext-free guard in test_import_parsers.pl).
sub strip_pod {
    my ($src) = @_;
    (my $code = $src) =~ s{^=[a-zA-Z]\w*\b.*?^=cut\b[^\n]*\n}{}msg;
    $code =~ s{^__END__\b.*\z}{}ms;
    return $code;
}

my $import_code = strip_pod($import_src);
my $utils_code  = strip_pod($utils_src);

# --- The accepted inventory (owner decision 2026-12-29) -----------------------
# Arity = number of args the producer sites pass = number of %s in the msgid.
my @inventory = qw(
    cannot_read dir_open_failed path_not_found file_too_large
    putty_no_hostname putty_unsupported_protocol
    superputty_empty_name superputty_empty_host superputty_unsupported_proto
    remmina_no_server remmina_unsupported_protocol
    port_missing_session port_invalid_session
    port_missing_remmina port_invalid_remmina
);
my %arity = (
    cannot_read => 2, dir_open_failed => 2, path_not_found => 1,
    file_too_large => 2, putty_no_hostname => 1,
    putty_unsupported_protocol => 2, superputty_empty_name => 0,
    superputty_empty_host => 1, superputty_unsupported_proto => 2,
    remmina_no_server => 1, remmina_unsupported_protocol => 2,
    port_missing_session => 2, port_invalid_session => 3,
    port_missing_remmina => 2, port_invalid_remmina => 3,
);

# --- Producer side: PACImport::_warning builds the coded entry ---------------
like($import_code,
    qr/sub _warning \{\s*my \(\$code, \@args\) = \@_;\s*return \{ code => \$code, args => \[ \@args \] \};\s*\}/,
    'PACImport::_warning builds the { code, args } entry shape');

# Every _warning('code', args...) call site (all single-line; POD stripped).
# $rest starts with the comma that separates the code from the first arg, so
# the comma count IS the arg count (0 for a call without args; no arg in the
# inventory contains a comma of its own - a future one must update %arity).
my %producer;    # code => [ arity per call site ]
while ($import_code =~ /_warning\(\s*'([a-z_]+)'\s*(.*?)\)/g) {
    my ($code, $rest) = ($1, $2);
    my $n = (length $rest > 0) ? (() = $rest =~ /,/g) : 0;
    push @{ $producer{$code} }, $n;
}
is_deeply([sort keys %producer], [sort @inventory],
    'the producer codes are exactly the accepted inventory');

# --- Mapping side: PACUtils::_importWarningText branch table -----------------
my ($helper) = $utils_code =~ /sub _importWarningText\s*\{(.*?)\n\}/s;
ok(defined $helper, 'PACUtils::_importWarningText found');

my %mapping;     # code => msgid
while ($helper =~ /^\s*(?:if|elsif)\s+\(\s*\$code eq '([a-z_]+)'\s*\)\s*\{\s*\$text = _t\((["'])(.*?)\2\);\s*\}\s*$/gm) {
    $mapping{$1} = $3;
}
is_deeply([sort keys %mapping], [sort @inventory],
    'the mapping branches are exactly the accepted inventory');

# One branch per LINE with a literal msgid (xgettext extractability): the
# line-anchored regex above only matches single-line branches, so a branch
# count mismatch means a malformed (multi-line or computed) branch slipped in.
my @branch_lines = $helper =~ /^\s*(?:if|elsif)\b.*$/gm;
is(scalar @branch_lines, scalar keys %mapping,
    'every mapping branch is a single-line one-branch-per-line entry');
is(scalar(() = $helper =~ /\b_t\(/g), 16,
    'the helper holds exactly 16 literal _t() msgids (15 codes + fallback)');
like($helper, qr/return \$w unless \(ref \$w\) eq 'HASH';/,
    'plain strings (defensive producers) pass through unchanged');
like($helper, qr/else \{ return sprintf\(_t\('Unrecognized import warning: %s'\), \$code\); \}/,
    'an unknown code falls back to a translated message carrying the code');
like($helper, qr/return sprintf\(\$text, \@args\);/,
    'a known code is sprintf-ed with its args in msgid order');

# --- Arity: producer sites, accepted table and msgid placeholders agree ------
for my $code (@inventory) {
    my @sites = @{ $producer{$code} // [] };
    ok(scalar @sites > 0, "$code: produced by at least one call site");
    my %distinct;
    $distinct{$_}++ for @sites;
    is(scalar keys %distinct, 1, "$code: all call sites agree on arity");
    my ($got) = sort keys %distinct;
    is($got, $arity{$code}, "$code: producer arity matches the accepted table");
    my $ph = () = ($mapping{$code} // '') =~ /%s/g;
    is($ph, $arity{$code}, "$code: msgid carries exactly $arity{$code} %s placeholder(s)");
}

# --- Export and display sites --------------------------------------------------
my ($export) = $utils_code =~ /\@EXPORT\s*=\s*qw\((.*?)\)/s;
ok(defined $export, 'PACUtils @EXPORT block found');
like($export, qr/\b_importWarningText\b/,
    '_importWarningText is exported by default (wizard and PACConfig call it unqualified)');

is(scalar(() = $wizard_src =~ /__\(_importWarningText\(\$_\)\)/g), 2,
    'BOTH wizard warning display sites render through _importWarningText');
unlike($wizard_src, qr/map \{ __\(\$_\) \} \@\$shown/,
    'no un-translated warning display site remains in the wizard');

my ($no_sess) = $config_src =~ /sub _importNoSessionsMessage\s*\{(.*?)\n\}/s;
ok(defined $no_sess, 'PACConfig::_importNoSessionsMessage found');
like($no_sess, qr/PACImport::trim_warnings\(\$summary->\{'warnings'\}, 5\)/,
    'the no-sessions message caps the warnings via trim_warnings');
like($no_sess, qr/map \{ __\(_importWarningText\(\$_\)\) \} \@\$shown/,
    'the no-sessions message translates and escapes each warning');
like($config_src, qr/warnings => \[\$err\]/,
    "the defensive parse-error fallback stays a plain string (pass-through)");

# --- POD documents the contract -----------------------------------------------
like($import_src, qr/^=head2 Warning entries$/m,
    'PACImport documents the coded warning entries');
for my $code (@inventory) {
    like($import_src, qr/^\s+\Q$code\E\s{2,}\S/m,
        "the PACImport POD inventory lists $code");
}
like($utils_src, qr/^=head2 sub _importWarningText/m,
    'PACUtils documents _importWarningText');

# --- Functional block: the real helper source against a stubbed _t ------------
my ($helper_src) = $utils_src =~ /(sub _importWarningText \{.*?\n\});/s;
ok(defined $helper_src, 'the _importWarningText source was extracted for the functional block');
my $compiled = eval qq{
    package PACImportWarningSandbox;
    sub _t { my \$s = shift // ''; return \$s }
    $helper_src
    1;
};
ok($compiled, 'the sandbox package with the real helper compiled') or diag($@);

is(PACImportWarningSandbox::_importWarningText(
        { code => 'cannot_read', args => ['/tmp/x.reg', 'permission denied'] }),
    'cannot read /tmp/x.reg: permission denied',
    'a coded entry fills its msgid in arg order');
is(PACImportWarningSandbox::_importWarningText({ code => 'superputty_empty_name' }),
    'session: empty name and SessionId, skipped',
    'a coded entry without args needs no formatting');
is(PACImportWarningSandbox::_importWarningText(
        { code => 'port_invalid_remmina', args => ['f.remmina', 'abc', 22] }),
    "remmina file 'f.remmina': port 'abc', using protocol default 22",
    'numeric args are stringified into %s');
is(PACImportWarningSandbox::_importWarningText(
        { code => 'file_too_large', args => [1048577, '/big.reg'] }),
    'file too large (>1048577 bytes): /big.reg',
    'a msgid with parentheses formats correctly');
is(PACImportWarningSandbox::_importWarningText({ code => 'brand_new_code', args => ['x'] }),
    'Unrecognized import warning: brand_new_code',
    'an unknown code falls back to the translated message with the code');
is(PACImportWarningSandbox::_importWarningText('plain string'), 'plain string',
    'a plain string passes through unchanged');
is(PACImportWarningSandbox::_importWarningText(undef), undef,
    'undef passes through unchanged');

done_testing();
