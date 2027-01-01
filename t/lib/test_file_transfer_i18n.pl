#!/usr/bin/perl
#
# Catalog regression tests for the F4 file-transfer window translations:
#   - the 110 user-visible msgids of the two-panel SFTP file-transfer
#     window (the 104 unique _t() literals of PACFileTransferUI.pm plus
#     the 6 PACMain menu/tooltip/dialog msgids) must stay byte-identical
#     between the code and the catalogs (po/asbru-cm.pot, po/ru.po,
#     po/it.po): gettext matches msgids exactly, so any drift silently
#     reverts the window to English;
#   - the Russian/Italian translations must exist, be non-empty,
#     non-fuzzy (gettext ignores fuzzy entries) and differ from the
#     msgid - except '%s: %s', a pure placeholder string whose
#     translation legitimately equals the msgid;
#   - the printf directive sequence (%d/%s - order and type) of each
#     translation must match its msgid (the strings are sprintf'd with
#     the producer args at runtime) and carry no stray '%';
#   - literal tokens the interface depends on (the known_hosts file
#     name, the KeePassXC product name, the sftp/SFTP program names,
#     the '->' transfer separator) survive in the translations;
#   - the tracked compiled catalogs (res/locale/*/LC_MESSAGES/*.mo)
#     must exist and contain the msgid and the translated bytes, i.e.
#     not be stale .po edits.  .mo strings are NUL-terminated, so the
#     search is anchored on the trailing NUL: a bare substring would
#     false-pass on a catalog that only carries a longer or shorter
#     look-alike.
#
# The behavioural contract (event_text mapping, gate, wiring, secret
# safety) is pinned by t/lib/test_f4_transfer_ui_wiring.pl and
# t/lib/test_file_transfer_ui_logic.pl; this file guards the l10n
# pipeline side of the same strings.
#
# Usage:
#   perl t/lib/test_file_transfer_i18n.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use Test::More;
use Cwd qw(abs_path);
use Encode qw(encode);

my $ROOT = abs_path("$RealBin/../..") or die "cannot resolve repo root";

###################################################################
# Minimal PO/POT parser (same shape as test_import_warnings_i18n.pl):
# unfolds "msgid ""/msgstr "" continuation blocks and unescapes
# \n \t \" \\.  Obsolete (#~) entries are comments and are ignored.
###################################################################

sub po_unescape {
    my ($s) = @_;
    $s =~ s{\\(.)}{
        $1 eq 'n'  ? "\n"
      : $1 eq 't'  ? "\t"
      : $1 eq '"'  ? '"'
      : $1 eq '\\' ? '\\'
      : "\\$1"
    }geux;
    return $s;
}

sub parse_po {
    my ($path) = @_;
    open my $fh, '<:encoding(UTF-8)', $path or die "cannot open $path: $!";
    my (@entries, $cur, $field, $fuzzy, $pending_drop);
    while (my $line = <$fh>) {
        $line =~ s/\r?\n\z//;
        # Composite flag lists (e.g. "#, perl-format, fuzzy") must count
        # as fuzzy too, not just a bare "#, fuzzy".
        if ($line =~ /^#,.*\bfuzzy\b/) {
            $fuzzy = 1;                    # flag applies to the next entry
        } elsif ($line =~ /^msgctxt\s/) {
            push @entries, $cur
                if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
                   && !$cur->{drop};
            $cur          = undef;
            $pending_drop = 1;   # msgctxt entries are unsupported: drop them
            $fuzzy = 0;                     # a stale flag must not leak past
            $field = undef;
        } elsif ($line =~ /^(msgid_plural|msgstr\[\d+\])\s/) {
            $field = undef;                # drop plural forms
        } elsif ($line =~ /^(msgid|msgstr) "(.*)"$/) {
            my ($kw, $val) = ($1, $2);
            if ($kw eq 'msgid' || !$cur) {
                push @entries, $cur
                    if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
                       && !$cur->{drop};
                $cur = { msgid => po_unescape($val),
                         fuzzy => ($fuzzy ? 1 : 0),
                         drop  => ($pending_drop ? 1 : 0) };
                $pending_drop = 0;  # consume: the flag applies to this entry
                $fuzzy = 0;
            } else {
                $cur->{msgstr} = po_unescape($val);
            }
            $field = $kw;
        } elsif ($line =~ /^"(.*)"$/) {
            $cur->{$field} .= po_unescape($1) if $cur && defined $field;
        }
    }
    push @entries, $cur
        if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
           && !$cur->{drop};
    close $fh;
    return @entries;
}

# Parse each catalog once and group its entries by msgid (identical
# semantics to a per-msgid find_entry scan, without re-reading the
# catalog hundreds of times).
my %CAT;
for my $cat ('po/asbru-cm.pot', 'po/ru.po', 'po/it.po') {
    my %by_id;
    for my $e (parse_po("$ROOT/$cat")) {
        push @{ $by_id{ $e->{msgid} } }, $e if defined $e->{msgid};
    }
    $CAT{$cat} = \%by_id;
}
sub hits {
    my ($cat, $msgid) = @_;
    return @{ $CAT{$cat}{$msgid} // [] };
}

###################################################################
# 1. The msgids under test come from the sources themselves
###################################################################

# PACFileTransferUI.pm: every user-visible string is a single-quoted
# literal _t('...') call (xgettext only extracts literals).
my $ui = do {
    open my $fh, '<:encoding(UTF-8)', "$ROOT/lib/PACFileTransferUI.pm"
        or die "cannot open PACFileTransferUI.pm: $!";
    local $/; <$fh>;
};
my @lits = $ui =~ /_t\('([^']*)'\)/g;
my %seen;
$seen{$_}++ for @lits;
my @ui_msgids = sort keys %seen;
is(scalar @ui_msgids, 118,
   'PACFileTransferUI.pm carries 118 unique _t() msgids');

# No dynamic _t() call in the UI module: xgettext cannot see a variable
# argument, so one would silently escape the catalogs.  Full-line
# comments are excluded - they mention _t() in prose.
(my $ui_code = $ui) =~ s/^\s*#.*$//mg;
my $n_all = () = $ui_code =~ /_t\(/g;
# Count COMPLETE single-quoted literals, not just the "_t('" prefix: a
# call like _t('x' . $y) or _t('x\'y') would pass a prefix-only count yet
# be invisible to the extraction regex above, silently escaping the check.
my $n_lit = () = $ui_code =~ /_t\('[^']*'\)/g;
is($n_all, $n_lit, 'PACFileTransferUI.pm has no non-literal _t() call');

# PACMain.pm: the 6 F4 msgids (tree-menu label + gate suffixes,
# tooltip, error dialog) are pinned explicitly - PACMain carries many
# other _t() calls outside F4.
my $pacmain = do {
    open my $fh, '<:encoding(UTF-8)', "$ROOT/lib/PACMain.pm"
        or die "cannot open PACMain.pm: $!";
    local $/; <$fh>;
};
my @pacmain_msgids = (
    'Transfer files...',
    ' (unavailable for proxy connections)',
    ' (unavailable for manual authentication)',
    ' (unavailable)',
    'Open the two-panel SFTP file transfer window for this connection',
    'Could not open the file transfer window: %s',
);
for my $msgid (@pacmain_msgids) {
    like($pacmain, qr/_t\(\s*(['"])\Q$msgid\E\1\s*\)/,
         "PACMain passes '$msgid' as one _t() literal");
}

my %all = map { $_ => 1 } (@ui_msgids, @pacmain_msgids);
my @MSGIDS = sort keys %all;
is(scalar @MSGIDS, 124, '124 unique F4 msgids under test (118 UI + 6 PACMain)');

###################################################################
# 2. Every catalog carries each msgid exactly once
###################################################################

for my $cat ('po/asbru-cm.pot', 'po/ru.po', 'po/it.po') {
    for my $msgid (@MSGIDS) {
        is(scalar hits($cat, $msgid), 1,
           "$cat contains '$msgid' exactly once");
    }
}

###################################################################
# 3. Translations are sane (ru, it): non-empty, non-fuzzy, different
#    from the msgid (except the allowed placeholder string), same
#    printf directive sequence, tokens preserved, expected phrases
###################################################################

# '%s: %s' is a pure placeholder string: there is nothing to translate
# but the two directives and the separator, so its translation
# legitimately equals the msgid.  It is the ONLY msgid allowed to be
# byte-identical to its translation.
my %IDENTITY_ALLOWED = ('%s: %s' => 1);

# Tokens that must survive verbatim (case-sensitive): the known_hosts
# file name, the KeePassXC product name, the sftp/SFTP program names
# and the '->' transfer separator used by the log lines.
my @TOKENS = ('known_hosts', 'KeePassXC', 'SFTP', 'sftp', '->');

# printf directives: optional flags/width/precision then a conversion
# letter.  '%%' is deliberately not matched (no F4 string carries an
# escaped percent, so a stray one must fail the check below).  The space
# flag is deliberately excluded too (review of bc8d042): with it, a
# translation carrying a literal percent ("100% success") would scan as
# a space-flagged "% s" directive and misreport as a sequence mismatch;
# without it, such a literal fails loudly via the no-stray-% check.  No
# current string uses the space flag.
my $DIR = qr/%(?!%)[-+#0]*[0-9]*(?:\.[0-9]+)?[a-zA-Z]/;

# Phrase checks per msgid (a representative subset per language: the
# generic guards above cover every msgid).  They pin the window
# terminology the panel headings, the buttons and the transfer log
# rely on.  The C21 button phrases pin the '_' too: the underscore IS
# the mnemonic marker and its position is part of the contract (the it
# '_Overwrite' translation keeps it off the leading 'S', which
# '_Scarica' owns on that page - a duplicate would be a dead key).
my %lang_checks = (
    'po/ru.po' => {
        'Name'             => ['Имя'],
        'Size'             => ['Размер'],
        'Local'            => ['Локально'],
        'Remote'           => ['Удалённо'],
        '_Upload'          => ['_Загрузить'],
        '_Download'        => ['_Скачать'],
        'Transfer files...' => ['Передача файлов'],
        '_Overwrite existing files' => ['_Перезаписывать'],
        '_Cancel'          => ['_Отмена'],
        'Create directory' => ['Создать каталог'],
        'Delete the selected item(s)?' => ['Удалить'],
        'Could not read the password from KeePassXC'
                                => ['KeePassXC'],
        'The host key has changed (%s) - connection refused. '
        . 'known_hosts was not modified.'
                                => ['known_hosts'],
    },
    'po/it.po' => {
        'Name'             => ['Nome'],
        'Size'             => ['Dimensione'],
        'Local'            => ['Locale'],
        'Remote'           => ['Remoto'],
        '_Upload'          => ['_Carica'],
        '_Download'        => ['_Scarica'],
        'Transfer files...' => ['Trasferimento file'],
        '_Overwrite existing files' => ['S_ovrascrivi'],
        '_Cancel'          => ['_Annulla'],
        'Create directory' => ['Crea cartella'],
        'Delete the selected item(s)?' => ['Eliminare'],
        'Could not read the password from KeePassXC'
                                => ['KeePassXC'],
        'The host key has changed (%s) - connection refused. '
        . 'known_hosts was not modified.'
                                => ['known_hosts'],
    },
);

for my $cat ('po/ru.po', 'po/it.po') {
    for my $msgid (@MSGIDS) {
        my ($entry) = hits($cat, $msgid);
        ok($entry, "$cat: entry for '$msgid' found");
        next unless $entry;
        ok(!$entry->{fuzzy},
           "$cat: '$msgid' entry is not fuzzy (gettext ignores fuzzy entries)");
        my $msgstr = $entry->{msgstr};
        isnt($msgstr, '', "$cat: '$msgid' translation is non-empty");
        if ($IDENTITY_ALLOWED{$msgid}) {
            is($msgstr, $msgid,
               "$cat: '$msgid' is the allowed placeholder identity translation");
        } else {
            isnt($msgstr, $msgid,
                 "$cat: '$msgid' translation differs from the msgid");
        }
        # The PACMain menu suffixes begin with a space (they are appended
        # to the menu label); the translation must keep it.
        if ($msgid =~ /^ /) {
            like($msgstr, qr/^ /,
                 "$cat: '$msgid' translation keeps the leading space");
        }
        # Directive sequence parity: same directives, same order, same
        # types (the strings are sprintf'd with the producer args, so a
        # reordering or a type change would misrender at runtime).
        my @d_want = $msgid =~ /($DIR)/g;
        my @d_got  = $msgstr =~ /($DIR)/g;
        is_deeply(\@d_got, \@d_want,
                  "$cat: '$msgid' translation keeps the printf directive sequence");
        (my $rest = $msgstr) =~ s/$DIR//g;
        unlike($rest, qr/%/,
               "$cat: '$msgid' translation carries no stray %");
        for my $token (@TOKENS) {
            next unless index($msgid, $token) >= 0;
            like($msgstr, qr/\Q$token\E/,
                 "$cat: '$msgid' translation preserves the '$token' token");
        }
        for my $phrase (@{ $lang_checks{$cat}{$msgid} // [] }) {
            like($msgstr, qr/\Q$phrase\E/,
                 "$cat: '$msgid' translation carries the expected phrase");
        }
    }
}

###################################################################
# 4. The tracked compiled catalogs exist and are current
###################################################################

for my $pair (['po/ru.po', 'res/locale/ru/LC_MESSAGES/asbru-cm.mo'],
              ['po/it.po', 'res/locale/it/LC_MESSAGES/asbru-cm.mo']) {
    my ($cat, $mo_rel) = @$pair;
    my $mo_path = "$ROOT/$mo_rel";
    ok(-f $mo_path, "$mo_rel exists (tracked compiled catalog)");
    next unless -f $mo_path;
    my $blob = do {
        open my $mfh, '<:raw', $mo_path or die "cannot open $mo_path: $!";
        local $/; <$mfh>;
    };
    my $magic_ok = substr($blob, 0, 4) eq pack('V', 0x950412de)
                || substr($blob, 0, 4) eq pack('N', 0x950412de);
    ok($magic_ok, "$mo_rel has valid MO magic");
    for my $msgid (@MSGIDS) {
        my ($entry) = hits($cat, $msgid);
        # One assertion: entry present, translation non-empty, AND both
        # the msgid and the translated bytes in the .mo (a missing entry
        # must fail, not vacuously pass).  The trailing NUL anchors the
        # match: .mo strings are NUL-terminated, and several msgids
        # share long prefixes ("Could not ..." / "... directory: %s"),
        # so a bare substring would false-pass on a stale catalog.
        ok($entry && defined $entry->{msgstr} && length($entry->{msgstr}) > 0
           && index($blob, encode('UTF-8', $msgid) . "\0") >= 0
           && index($blob, encode('UTF-8', $entry->{msgstr}) . "\0") >= 0,
           "$mo_rel contains the msgid and translated bytes for '$msgid' "
           . '(catalog rebuilt)');
    }
}

done_testing();
