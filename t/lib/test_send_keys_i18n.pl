#!/usr/bin/env perl
#
# Regression tests for the send-keys / auto-layout clipboard strings:
#   - the English msgids must stay byte-identical between PACTerminal.pm
#     and the catalogs (po/asbru-cm.pot, po/ru.po, po/it.po): gettext
#     matches msgids exactly, so any drift silently reverts the menu and
#     dialogs to English;
#   - the Russian/Italian translations must exist, be non-empty and
#     non-fuzzy, and keep the markup tags (the warning label goes through
#     Gtk3 set_markup()) and the explicit line breaks (they bound the
#     dialog width);
#   - the generic "Russian"/"English" msgids (renamed to
#     "Russian layout"/"English layout" so the gendered translations stay
#     context-safe) must be gone from the catalogs;
#   - the tracked compiled catalogs (res/locale/*/LC_MESSAGES/*.mo) must
#     exist and contain the msgid and the translated bytes, i.e. not be
#     stale .po edits.  .mo strings are NUL-terminated, so the search is
#     anchored on the trailing NUL: several msgids are prefixes of others
#     (the short timeout notice of the long one, 'Send text from
#     clipboard' of the auto-layout menu item), and a bare substring
#     would false-pass on a catalog that only carries the longer form.
#
# Usage:
#   perl t/lib/test_send_keys_i18n.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use Test::More;
use Cwd qw(abs_path);
use Encode qw(encode);

my $ROOT = abs_path("$RealBin/../..") or die "cannot resolve repo root";

# The exact English msgids, as they appear in PACTerminal.pm and in every
# catalog.  The two dialog strings carry real newlines (the _t() literals
# are double-quoted in the source); the PO parser below unfolds the \n
# escapes, so the comparison works on the decoded values.
my $MSGID_MENU      = 'Send text from clipboard with auto-layout (experimental)';
my $MSGID_LBLUP     = "<b>Auto-layout (experimental)</b>\n"
    . "If the local and remote keyboard layouts differ,\n"
    . "part of the text may be garbled or lost.";
my $MSGID_LBLDOWN   = "Which keyboard layout is currently active in the remote (RDP) session?\n"
    . "While typing, the remote layout is switched as needed with Alt+Shift.";
my $MSGID_RU_LAYOUT = 'Russian layout';
my $MSGID_EN_LAYOUT = 'English layout';
my $MSGID_SWITCHERR = 'ERROR: Failed to switch the keyboard layout in the embedded RDP session';
my $MSGID_TIMEOUT   = 'Timed out sending the clipboard text';
my $MSGID_PLAIN     = 'Send text from clipboard';

# Minimal PO/POT parser: unfolds "msgid ""/msgstr "" continuation blocks
# and unescapes \n \t \" \\. Enough for the entries under test; it does
# not model plural semantics - plural entries are dropped cleanly.  A
# msgctxt entry is dropped WITH its msgid/msgstr (the msgid that follows
# the msgctxt line belongs to the dropped entry), so a contextual entry
# can never masquerade as a plain one in find_entry().  Obsolete (#~)
# entries are comments and are ignored, so the stale-msgid checks below
# look at live entries only.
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

my @MSGIDS = ($MSGID_MENU, $MSGID_LBLUP, $MSGID_LBLDOWN,
              $MSGID_RU_LAYOUT, $MSGID_EN_LAYOUT, $MSGID_SWITCHERR,
              $MSGID_TIMEOUT, $MSGID_PLAIN);

###################################################################
# 1. PACTerminal.pm passes the msgids as literals; the generic
#    "Russian"/"English" pair is gone
###################################################################

my $term = do {
    open my $tfh, '<:encoding(UTF-8)', "$ROOT/lib/PACTerminal.pm"
        or die "cannot open PACTerminal.pm: $!";
    local $/; <$tfh>;
};

for my $msgid ($MSGID_MENU, $MSGID_RU_LAYOUT, $MSGID_EN_LAYOUT,
               $MSGID_TIMEOUT, $MSGID_PLAIN, $MSGID_SWITCHERR) {
    like($term, qr/\b_t\(\s*'\Q$msgid\E'\s*\)/,
         "PACTerminal passes '$msgid' as one _t() literal");
}
# The two dialog strings are double-quoted in the source with literal \n
# escapes; match the source-level text (single-quoted here, so \n is the
# two characters backslash + n exactly as they appear in the file).
ok(index($term, '<b>Auto-layout (experimental)</b>\nIf the local and remote keyboard layouts differ,\npart of the text may be garbled or lost.') >= 0,
   'PACTerminal passes the auto-layout warning with both line breaks');
ok(index($term, 'Which keyboard layout is currently active in the remote (RDP) session?\nWhile typing, the remote layout is switched as needed with Alt+Shift.') >= 0,
   'PACTerminal passes the baseline question with its line break');
# The renamed pair must not linger as bare _t('Russian')/_t('English'):
# the gendered translations belong to the layout-question context only.
unlike($term, qr/\b_t\(\s*'Russian'\s*\)/,
       "PACTerminal no longer passes the generic 'Russian' msgid");
unlike($term, qr/\b_t\(\s*'English'\s*\)/,
       "PACTerminal no longer passes the generic 'English' msgid");

###################################################################
# 2. Every catalog carries each msgid exactly once
###################################################################

for my $cat ('po/asbru-cm.pot', 'po/ru.po', 'po/it.po') {
    for my $msgid (@MSGIDS) {
        my @hits = find_entry("$ROOT/$cat", $msgid);
        is(scalar @hits, 1, "$cat contains '$msgid' exactly once");
    }
    # The generic pair must be gone from the live entries.
    for my $old ('Russian', 'English') {
        my @stale = find_entry("$ROOT/$cat", $old);
        is(scalar @stale, 0, "$cat no longer carries the generic '$old' msgid");
    }
}

###################################################################
# 3. Translations are sane (ru, it)
###################################################################

my %lang_checks = (
    'po/ru.po' => {
        $MSGID_MENU      => ['автораскладкой'],
        $MSGID_LBLUP     => ['Автораскладка'],
        $MSGID_LBLDOWN   => ['Какая раскладка'],
        $MSGID_RU_LAYOUT => ['Русская'],
        $MSGID_EN_LAYOUT => ['Английская'],
        $MSGID_SWITCHERR => ['переключить раскладку'],
        $MSGID_TIMEOUT   => ['Превышено время отправки'],
    },
    'po/it.po' => {
        $MSGID_MENU      => ['layout automatico'],
        $MSGID_LBLUP     => ['Layout automatico'],
        $MSGID_LBLDOWN   => ['Quale layout'],
        $MSGID_RU_LAYOUT => ['Russo'],
        $MSGID_EN_LAYOUT => ['Inglese'],
        $MSGID_SWITCHERR => ['cambiare il layout'],
        $MSGID_TIMEOUT   => ['Tempo scaduto'],
    },
);

for my $cat (sort keys %lang_checks) {
    for my $msgid (sort keys %{$lang_checks{$cat}}) {
        my ($entry) = find_entry("$ROOT/$cat", $msgid);
        ok($entry, "$cat: entry for '$msgid' found");
        next unless $entry;
        ok(!$entry->{fuzzy},
           "$cat: '$msgid' entry is not fuzzy (gettext ignores fuzzy entries)");
        my $msgstr = $entry->{msgstr};
        isnt($msgstr, '', "$cat: '$msgid' translation is non-empty");
        isnt($msgstr, $msgid, "$cat: '$msgid' translation differs from the msgid");
        for my $phrase (@{$lang_checks{$cat}{$msgid}}) {
            like($msgstr, qr/\Q$phrase\E/,
                 "$cat: '$msgid' translation carries the expected phrase");
        }
    }
    # The warning label is rendered through set_markup(): the <b> tags
    # must survive; the question must not gain any.
    my ($up) = find_entry("$ROOT/$cat", $MSGID_LBLUP);
    ok($up && $up->{msgstr} =~ /<b>.*<\/b>/s,
       "$cat: the auto-layout warning keeps the markup tags");
    my ($down) = find_entry("$ROOT/$cat", $MSGID_LBLDOWN);
    ok($down && $down->{msgstr} !~ /<\/?[a-zA-Z]/,
       "$cat: the baseline question carries no markup");
    # The dialog strings carry explicit line breaks (they bound the dialog
    # width); the translations must keep the same count, or the dialog
    # regresses to one very long line.
    for my $msgid ($MSGID_LBLUP, $MSGID_LBLDOWN) {
        my ($entry) = find_entry("$ROOT/$cat", $msgid);
        next unless $entry;
        my $want = () = $msgid =~ /\n/g;
        my $got  = () = $entry->{msgstr} =~ /\n/g;
        is($got, $want, "$cat: the '$msgid' translation keeps $want line break(s)");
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
    for my $msgid ($MSGID_MENU, $MSGID_LBLUP, $MSGID_LBLDOWN,
                   $MSGID_RU_LAYOUT, $MSGID_EN_LAYOUT, $MSGID_SWITCHERR,
                   $MSGID_TIMEOUT, $MSGID_PLAIN) {
        my ($entry) = find_entry("$ROOT/$cat", $msgid);
        # One assertion: entry present, translation non-empty, AND both
        # the msgid and the translated bytes in the .mo (a missing entry
        # must fail, not vacuously pass).  The trailing NUL anchors the
        # match: .mo strings are NUL-terminated, and without it the short
        # timeout msgid / 'Send text from clipboard' would false-pass on
        # a stale catalog via their longer prefix siblings.  The length
        # guard rejects an empty translation (index of '' is always >= 0).
        ok($entry && defined $entry->{msgstr} && length($entry->{msgstr}) > 0
           && index($blob, encode('UTF-8', $msgid) . "\0") >= 0
           && index($blob, encode('UTF-8', $entry->{msgstr}) . "\0") >= 0,
           "$mo_rel contains the msgid and translated bytes for '$msgid' (catalog rebuilt)");
    }
}

done_testing();
