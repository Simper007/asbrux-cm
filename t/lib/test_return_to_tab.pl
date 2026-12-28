#!/usr/bin/perl
#
# Wiring + i18n regression tests for the "Return to tab" feature (F3):
#   - every standalone connection window carries a visible "Return to tab"
#     button: _buildWindowContainer() builds the shared toolbar (button +
#     icon + tooltip) and is used by BOTH window paths - _tabToWin() (tab
#     detached) and the window branch of _initGUI() (connection opened
#     directly as a window);
#   - clicking the button runs _winToTab(), which re-attaches the RUNNING
#     session to the main notebook without reconnecting;
#   - _tabToWin() reparents the terminal content instead of destroying it,
#     so the running session and the embedded (RDP/VNC) socket survive the
#     move - the old EMBED branch destroyed _VBOX, which broke the return
#     path and could kill the embedded session when the window died;
#   - the notebook page is dropped by its CURRENT index (the reparent
#     detaches it by itself with current GTK, so the removal is defensive
#     and index-based, never the stale page number the old code reused);
#   - _POST_SPLIT is reset on both directions, the stale _BTNRETURNTAB
#     reference is dropped when the window dies, and _tabToWin()/_winToTab()
#     guard against wrong-mode / re-entrant calls and against a locked GUI;
#   - the split branches never touch a stale _SPLIT partner: the partner is
#     fetched through exists() (no autovivified ghost entries in
#     %PACMain::RUNNING) and destroy() is only called on a defined window;
#   - the new msgid "_Return to tab" is catalogued (pot/ru/it) with sane
#     non-fuzzy translations, and the tracked compiled .mo catalogs are
#     recompiled (msgid + translated bytes present).
#
# PACTerminal is a GUI module and cannot be loaded headlessly, so the
# contracts are pinned with source anchors (the pattern established by
# test_path_traversal_wiring.pl / test_subst_regression.pl); the i18n part
# follows test_send_keys_i18n.pl (same minimal PO parser and .mo byte
# checks).  No DISPLAY needed: nothing is loaded or executed.
#
# Usage:
#   prove -Ilib t/lib/test_return_to_tab.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use Test::More;
use Cwd qw(abs_path);
use Encode qw(encode);

my $ROOT = abs_path("$RealBin/../..") or die "cannot resolve repo root";

###############################################################################
# helpers
###############################################################################

sub slurp_utf8 {
    my ($rel) = @_;
    open(my $fh, '<:encoding(UTF-8)', "$ROOT/$rel") or die "cannot open $rel: $!";
    local $/;
    my $text = <$fh>;
    close($fh);
    return $text;
}

sub slurp_raw {
    my ($rel) = @_;
    open(my $fh, '<:raw', "$ROOT/$rel") or return undef;
    local $/;
    my $blob = <$fh>;
    close($fh);
    return $blob;
}

# Extract a whole sub body.  Subs in this codebase end with a "}" in column
# 0 and every nested block is indented, so the lazy match cannot run past
# the function.  The whole match is wrapped in a capture group: in list
# context a groupless regex would only yield the match boolean ("1").
sub sub_body {
    my ($src, $name) = @_;
    my ($body) = $src =~ /^(sub \Q$name\E \{.*?\n\})/sm;
    return $body;
}

# Minimal PO/POT parser (same as test_send_keys_i18n.pl): unfolds
# "msgid ""/msgstr "" continuation blocks and unescapes \n \t \" \\;
# plural and msgctxt entries are dropped cleanly; obsolete (#~) entries are
# comments and ignored.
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
        if ($line =~ /^#,.*\bfuzzy\b/) {
            $fuzzy = 1;
        } elsif ($line =~ /^msgctxt\s/) {
            push @entries, $cur
                if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
                   && !$cur->{drop};
            $cur   = { drop => 1 };
            $field = undef;
        } elsif ($line =~ /^(msgid_plural|msgstr\[\d+\])\s/) {
            $field = undef;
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

###############################################################################
# 1. the shared window container
###############################################################################

my $pt = slurp_utf8('lib/PACTerminal.pm');

subtest '_buildWindowContainer: the shared toolbar with the button' => sub {
    my $body = sub_body($pt, '_buildWindowContainer');
    ok(defined $body, 'the helper exists');
    return unless $body;

    like($body, qr/Gtk3::Button->new_with_mnemonic\(_t\('_Return to tab'\)\)/,
        'the button carries the translatable _Return to tab label');
    like($body, qr/PACIcons::icon_image\('view-restore', 'view-restore'\)/,
        'the button uses the view-restore icon');
    like($body,
        qr/set_tooltip_text\(_t\('Put this connection window into main tabbed window'\)\)/,
        'the tooltip reuses the existing F11 menu msgid (already translated)');
    like($body, qr/signal_connect\('clicked' => sub \{\s*\$self->_winToTab\(\);/,
        'clicking the button runs _winToTab');
    like($body, qr/\$\$self\{_GUI\}\{_BTNRETURNTAB\} = \$btn;/,
        'the button is stored under _BTNRETURNTAB for later cleanup');
    like($body, qr/\$win->add\(\$outer\);/,
        'the container becomes the window child (toolbar above the content)');
};

subtest 'both window paths build through the shared helper' => sub {
    # Assignments only: the helper's own comment also mentions its name.
    my $calls = () = $pt =~ /= _buildWindowContainer\(\$self\);/g;
    is($calls, 2,
        'exactly _tabToWin and the _initGUI window branch call the helper');

    # Pin the two calls to their actual bodies (a whole-file count alone
    # would also be satisfied by a stray comment plus a missing call).
    my $tb = sub_body($pt, '_tabToWin');
    like($tb, qr/my \$outer = _buildWindowContainer\(\$self\);/,
        '_tabToWin builds the detached window through the helper');
    my $ig = sub_body($pt, '_initGUI');
    like($ig, qr/my \$outer = _buildWindowContainer\(\$self\);\s*\$outer->pack_start\(\$\$self\{_GUI\}\{_VBOX\}, 1, 1, 0\);/,
        'the _initGUI window branch wraps _VBOX in the container');
    unlike($pt, qr/\$\$self\{_WINDOWTERMINAL\}->add\(\$\$self\{_GUI\}\{_VBOX\}\);/,
        'the old direct add(_VBOX) to the window is gone');
};

###############################################################################
# 2. _tabToWin: detach without killing the session
###############################################################################

subtest '_tabToWin: guards, reparent-not-destroy, current page index' => sub {
    my $body = sub_body($pt, '_tabToWin');
    ok(defined $body, 'the function source located');
    return unless $body;

    like($body, qr/return 0 if !\$\$self\{_TABBED\};/,
        'a non-tabbed terminal is a no-op (all callers stay safe)');

    like($body, qr/my \$page_widget = \$\$self\{_SPLIT_VPANE\} \|\| \$\$self\{_GUI\}\{_VBOX\};/,
        'the notebook page is the split pane while split, otherwise _VBOX');

    like($body, qr/my \$outer = _buildWindowContainer\(\$self\);/,
        'the detached window is built through the shared container');

    like($body, qr/\$\$self\{_GUI\}\{_VBOX\}->reparent\(\$outer\);/,
        'the terminal content is reparented into the container');
    unlike($body, qr/->destroy\(/,
        '_tabToWin never destroys a widget: the running session, the EMBED '
      . 'socket and _VBOX itself survive the move');

    like($body,
        qr/my \$attached = \$tabs->page_num\(\$page_widget\);\s*\$tabs->remove_page\(\$attached\) if \$attached >= 0;/,
        'the page is dropped by its CURRENT index, only if still attached');
    unlike($body, qr/remove_page\(\$i\b/,
        'the stale page-number removal of the old code is gone');

    like($body, qr/\$\$self\{_POST_SPLIT\} = 0;/,
        'the post-Unsplit marker is reset so the next detach recomputes');

    # Split-partner safety: the partner may already be gone (stopped with
    # deep=0 or removed by a script), so every %PACMain::RUNNING touch goes
    # through the exists()-guarded fetch and a defined check.
    like($body,
        qr/my \$partner = \(\$\$self\{_SPLIT\} && exists \$PACMain::RUNNING\{\$\$self\{_SPLIT\}\}\)\s*\? \$PACMain::RUNNING\{\$\$self\{_SPLIT\}\}\{terminal\} : undef;/,
        'the split partner is fetched through exists() (no ghost autovivification)');
    like($body, qr/if \(\$partner\) \{\s*\$partner->\{_TABBED\} = 0;/,
        'the partner is only flipped to windowed when it is a live terminal');
    like($body, qr/\$partner->\{_PARENTWINDOW\} = \$\$self\{_WINDOWTERMINAL\};/,
        'the partner dialogs are re-parented to the shared window');
    like($body, qr/\$partner->\{_WINDOWTERMINAL\} = \$\$self\{_WINDOWTERMINAL\} if \$partner;/,
        'the partner window reference is only shared with a live partner');
    unlike($body, qr/\$PACMain::RUNNING\{\$\$self\{_SPLIT\}\}\{terminal\}\{_TABBED\}\s*=/,
        'the partner _TABBED flag is never written through a direct _SPLIT lookup');
    unlike($body, qr/\$PACMain::RUNNING\{\$\$self\{_SPLIT\}\}\{terminal\}\{_WINDOWTERMINAL\}\s*=/,
        'the partner window reference is never written through a direct _SPLIT lookup');

    # The classic right-click menu entry stays as-is next to the new button.
    like($pt, qr/_t\('Attach Window to main tab bar'\)/,
        'the classic "Attach Window to main tab bar" menu entry is kept');
};

###############################################################################
# 3. _winToTab: re-attach without reconnecting
###############################################################################

subtest '_winToTab: guards, reference cleanup, marker reset' => sub {
    my $body = sub_body($pt, '_winToTab');
    ok(defined $body, 'the function source located');
    return unless $body;

    like($body,
        qr/return 0 if \$\$self\{_GUILOCKED\} \|\| \$\$self\{_TABBED\} \|\| !defined \$\$self\{_WINDOWTERMINAL\};/,
        'locked, re-entrant or windowless calls are no-ops');

    # Split branch: destroy the shared window once through the partner
    # reference (only when it is defined), then clear BOTH references (the
    # old code left a dangling pointer behind and could die on an undefined
    # window when the partner was already gone).
    my $i_destroy = index($body, '$partner->{_WINDOWTERMINAL}->destroy();');
    my $i_undef_other = index($body, 'undef($partner->{_WINDOWTERMINAL});');
    my $i_undef_own   = index($body, 'undef($$self{_WINDOWTERMINAL});');
    ok($i_destroy >= 0 && $i_undef_other > $i_destroy && $i_undef_own > $i_undef_other,
        'the split branch destroys the shared window, then clears both references');

    # The partner may be gone: every %PACMain::RUNNING touch goes through
    # the exists()-guarded fetch, and destroy() never runs on an undefined
    # window reference.
    like($body,
        qr/my \$partner = \(\$\$self\{_SPLIT\} && exists \$PACMain::RUNNING\{\$\$self\{_SPLIT\}\}\)\s*\? \$PACMain::RUNNING\{\$\$self\{_SPLIT\}\}\{terminal\} : undef;/,
        'the split partner is fetched through exists() (no ghost autovivification)');
    like($body, qr/if \(\$partner\) \{\s*\$partner->\{_TABBED\} = 1;/,
        'the partner is only flipped back to tabbed when it is a live terminal');
    like($body, qr/if \(defined \$partner->\{_WINDOWTERMINAL\}\) \{\s*\$partner->\{_WINDOWTERMINAL\}->destroy\(\);/,
        'destroy() is only called on a defined partner window');
    like($body, qr/\$partner->\{_PARENTWINDOW\} = \$\$self\{_NOTEBOOKWINDOW\};/,
        'the partner dialogs are re-parented back to the notebook window');
    like($body, qr/delete \$partner->\{_GUI\}\{_BTNRETURNTAB\} if defined \$partner->\{_GUI\};/,
        'the partner dead Return-to-tab reference is dropped too');
    unlike($body, qr/\$PACMain::RUNNING\{\$\$self\{_SPLIT\}\}\{terminal\}\{_WINDOWTERMINAL\}->destroy/,
        'no direct unguarded destroy through _SPLIT remains');
    unlike($body, qr/\$PACMain::RUNNING\{\$\$self\{_SPLIT\}\}\{terminal\}\{_TABBED\}\s*=/,
        'the partner _TABBED flag is never written through a direct _SPLIT lookup');
    unlike($body, qr/\{\_VBOX\}->destroy/,
        'the terminal content is never destroyed on the way back to a tab');

    my $i_del  = index($body, 'delete $$self{_GUI}{_BTNRETURNTAB};');
    my $i_post = index($body, '$$self{_POST_SPLIT} = 0;');
    my $i_tab  = index($body, '$$self{_TABBED} = 1;');
    ok($i_del >= 0 && $i_post > $i_del && $i_tab > $i_post,
        'the stale button reference and _POST_SPLIT are cleared BEFORE the '
      . 'terminal flips back to tabbed');
};

###############################################################################
# 4. i18n: new msgid catalogued, translations sane, .mo current
###############################################################################

my $MSGID_RETURN = '_Return to tab';
my $MSGID_TOOLTIP = 'Put this connection window into main tabbed window';

subtest 'catalogs carry the new msgid and the reused tooltip msgid' => sub {
    for my $cat ('po/asbru-cm.pot', 'po/ru.po', 'po/it.po') {
        my @hits = find_entry("$ROOT/$cat", $MSGID_RETURN);
        is(scalar @hits, 1, "$cat contains '$MSGID_RETURN' exactly once");

        # The tooltip msgid must stay catalogued: the button reuses it and
        # gettext would fall back to English without it.
        my @tip = find_entry("$ROOT/$cat", $MSGID_TOOLTIP);
        is(scalar @tip, 1, "$cat still carries the tooltip msgid exactly once");
    }
};

subtest 'ru/it translations are present, non-fuzzy and sane' => sub {
    my %expected = (
        'po/ru.po' => 'Вернуть во _вкладку',
        'po/it.po' => 'Riporta nella _scheda',
    );
    for my $cat (sort keys %expected) {
        my ($entry) = find_entry("$ROOT/$cat", $MSGID_RETURN);
        ok($entry, "$cat: entry for '$MSGID_RETURN' found");
        next unless $entry;
        ok(!$entry->{fuzzy},
            "$cat: '$MSGID_RETURN' entry is not fuzzy (gettext ignores fuzzy entries)");
        # ASCII-only description (the expected wording itself is compared
        # exactly below; Test2's TAP printer chokes on wide characters).
        is($entry->{msgstr}, $expected{$cat},
            "$cat: translation matches the expected wording exactly (mnemonic kept)");
    }
};

subtest 'the tracked compiled catalogs are current' => sub {
    my %mo_trans = (
        'res/locale/ru/LC_MESSAGES/asbru-cm.mo' => 'Вернуть во _вкладку',
        'res/locale/it/LC_MESSAGES/asbru-cm.mo' => 'Riporta nella _scheda',
    );
    for my $rel (sort keys %mo_trans) {
        my $blob = slurp_raw($rel);
        ok(defined $blob, "$rel exists (tracked compiled catalog)");
        next unless defined $blob;

        my $magic_ok = substr($blob, 0, 4) eq pack('V', 0x950412de)
                  || substr($blob, 0, 4) eq pack('N', 0x950412de);
        ok($magic_ok, "$rel has valid MO magic");

        # .mo strings are NUL-terminated; anchor on the trailing NUL so a
        # prefix collision cannot false-pass.
        ok(index($blob, $MSGID_RETURN . "\0") >= 0,
            "$rel carries the new msgid (not a stale .mo)");
        ok(index($blob, encode('UTF-8', $mo_trans{$rel}) . "\0") >= 0,
            "$rel carries the translated bytes");
    }
};

done_testing();
