#!/usr/bin/perl
#
# Catalog regression tests for the OQ-6 import-warning translations:
#   - the 16 English msgids of PACUtils::_importWarningText must stay
#     byte-identical between the code and the catalogs (po/asbru-cm.pot,
#     po/ru.po, po/it.po): gettext matches msgids exactly, so any drift
#     silently reverts the import warning dialogs to English;
#   - the Russian/Italian translations must exist, be non-empty, non-fuzzy
#     (gettext ignores fuzzy entries) and differ from the msgid, and the
#     %s placeholder count of each translation must match its msgid (the
#     coded warnings are sprintf'd with the producer args);
#   - the tracked compiled catalogs (res/locale/*/LC_MESSAGES/*.mo) must
#     exist and contain the msgid and the translated bytes, i.e. not be
#     stale .po edits.  .mo strings are NUL-terminated, so the search is
#     anchored on the trailing NUL: a bare substring would false-pass on
#     a catalog that only carries a longer or shorter look-alike.
#
# The code-side contract (one literal _t() branch per warning code, args
# order == %s order, producer inventory) is pinned by
# t/lib/test_import_warning_mapping.pl; this file guards the l10n pipeline
# side of the same contract.
#
# Usage:
#   perl t/lib/test_import_warnings_i18n.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use Test::More;
use Cwd qw(abs_path);
use Encode qw(encode);

my $ROOT = abs_path("$RealBin/../..") or die "cannot resolve repo root";

# The exact English msgids, as they appear in PACUtils.pm and in every
# catalog.  Order mirrors the _importWarningText branch table.
my @MSGIDS = (
    'cannot read %s: %s',
    'cannot open directory %s: %s',
    'path not found: %s',
    'file too large (>%s bytes): %s',
    "session '%s': no HostName, skipped",
    "session '%s': unsupported protocol '%s', skipped",
    'session: empty name and SessionId, skipped',
    "session '%s': empty Host, skipped",
    "session '%s': unsupported proto '%s', skipped",
    "remmina file '%s': no server, skipped",
    "remmina file '%s': unsupported protocol '%s', skipped",
    "session '%s': no port, using protocol default %s",
    "session '%s': port '%s', using protocol default %s",
    "remmina file '%s': no port, using protocol default %s",
    "remmina file '%s': port '%s', using protocol default %s",
    'Unrecognized import warning: %s',
);

# Minimal PO/POT parser (same shape as test_send_keys_i18n.pl): unfolds
# "msgid ""/msgstr "" continuation blocks and unescapes \n \t \" \\.
# Obsolete (#~) entries are comments and are ignored.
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
    my (@entries, $cur, $field, $fuzzy);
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
            $cur   = { drop => 1 };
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
                         drop  => ($cur && $cur->{drop} ? 1 : 0) };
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

sub find_entry {
    my ($path, $msgid) = @_;
    my @hits = grep { defined $_->{msgid} && $_->{msgid} eq $msgid }
               parse_po($path);
    return wantarray ? @hits : $hits[0];
}

###################################################################
# 1. PACUtils.pm carries each msgid as one literal _t() call
#    (single-quoted, or double-quoted when the msgid itself contains
#    an apostrophe - xgettext only extracts literal msgids)
###################################################################

my $utils = do {
    open my $ufh, '<:encoding(UTF-8)', "$ROOT/lib/PACUtils.pm"
        or die "cannot open PACUtils.pm: $!";
    local $/; <$ufh>;
};

for my $msgid (@MSGIDS) {
    like($utils, qr/_t\(\s*(['"])\Q$msgid\E\1\s*\)/,
         "PACUtils passes '$msgid' as one _t() literal");
}

###################################################################
# 2. Every catalog carries each msgid exactly once
###################################################################

for my $cat ('po/asbru-cm.pot', 'po/ru.po', 'po/it.po') {
    for my $msgid (@MSGIDS) {
        my @hits = find_entry("$ROOT/$cat", $msgid);
        is(scalar @hits, 1, "$cat contains '$msgid' exactly once");
    }
}

###################################################################
# 3. Translations are sane (ru, it): non-empty, non-fuzzy, different
#    from the msgid, same %s count, and the expected phrase for the
#    spot-checked entries
###################################################################

# Phrase checks per msgid (a representative subset per language: the
# generic guards above cover all 16).  They pin the terminology the
# import dialogs rely on ("skipped"/"saltata" vs "saltato" gender,
# "protocol default port" wording, the fallback notice).
my %lang_checks = (
    'po/ru.po' => {
        'cannot read %s: %s'                  => ['Не удалось прочитать'],
        'file too large (>%s bytes): %s'     => ['слишком большой'],
        "session '%s': no HostName, skipped" => ['HostName', 'пропущена'],
        'session: empty name and SessionId, skipped'
                                              => ['SessionId'],
        "session '%s': unsupported proto '%s', skipped"
                                              => ['протокол'],
        "remmina file '%s': no server, skipped"
                                              => ['нет сервера', 'пропущен'],
        "session '%s': port '%s', using protocol default %s"
                                              => ['порт протокола по умолчанию'],
        'Unrecognized import warning: %s'     => ['Нераспознанное'],
    },
    'po/it.po' => {
        'cannot read %s: %s'                  => ['Impossibile leggere'],
        'file too large (>%s bytes): %s'     => ['troppo grande'],
        "session '%s': no HostName, skipped" => ['HostName', 'saltata'],
        'session: empty name and SessionId, skipped'
                                              => ['Sessione', 'SessionId'],
        "remmina file '%s': no server, skipped"
                                              => ['nessun server', 'saltato'],
        "session '%s': port '%s', using protocol default %s"
                                              => ['porta predefinita'],
        'Unrecognized import warning: %s'     => ['non riconosciuto'],
    },
);

for my $cat (sort keys %lang_checks) {
    for my $msgid (@MSGIDS) {
        my ($entry) = find_entry("$ROOT/$cat", $msgid);
        ok($entry, "$cat: entry for '$msgid' found");
        next unless $entry;
        ok(!$entry->{fuzzy},
           "$cat: '$msgid' entry is not fuzzy (gettext ignores fuzzy entries)");
        my $msgstr = $entry->{msgstr};
        isnt($msgstr, '', "$cat: '$msgid' translation is non-empty");
        isnt($msgstr, $msgid, "$cat: '$msgid' translation differs from the msgid");
        my $n_want = () = $msgid =~ /%s/g;
        my $n_got  = () = $msgstr =~ /%s/g;
        is($n_got, $n_want,
           "$cat: '$msgid' translation keeps the %s count ($n_want)");
        # No other printf directive may sneak in: the helper sprintf's the
        # translation with string args, so a stray %d would render the wrong
        # type at runtime (0 + a STDERR warning).
        (my $rest = $msgstr) =~ s/%s//g;
        unlike($rest, qr/%/,
               "$cat: '$msgid' translation carries no other % directives");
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
        my ($entry) = find_entry("$ROOT/$cat", $msgid);
        # One assertion: entry present, translation non-empty, AND both
        # the msgid and the translated bytes in the .mo (a missing entry
        # must fail, not vacuously pass).  The trailing NUL anchors the
        # match: .mo strings are NUL-terminated, and several msgids share
        # long prefixes ("session '%s': ...", "remmina file '%s': ..."),
        # so a bare substring would false-pass on a stale catalog.
        ok($entry && defined $entry->{msgstr} && length($entry->{msgstr}) > 0
           && index($blob, encode('UTF-8', $msgid) . "\0") >= 0
           && index($blob, encode('UTF-8', $entry->{msgstr}) . "\0") >= 0,
           "$mo_rel contains the msgid and translated bytes for '$msgid' (catalog rebuilt)");
    }
}

done_testing();
