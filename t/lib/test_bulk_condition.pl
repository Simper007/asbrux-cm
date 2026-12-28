#!/usr/bin/env perl
###############################################################################
# F5: bulk-edit condition ('field = value').
#
# Covers:
#   - _parseBulkCondition (trim, split on the FIRST '=', empty value allowed,
#     empty field / missing '=' / blank input refused, secret fields refused)
#   - _bulkConditionMatches (exact, case-sensitive, only defined scalar
#     fields match, missing/ref/undef never match)
#   - source-wiring guards: the bulk-edit handler filters the affected set
#     BEFORE any crypto runs, the export phase stays unconditional,
#     _bulkEdit returns the parsed condition, the handler captures all four
#     of its return values (B4), _prepareBulkSecrets honors an explicit
#     affected list (backward compatible when absent)
#
# Headless: no Gtk3 initialization, no real dialogs.
###############################################################################

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use PACUtils;

my $ROOT = "$RealBin/../..";

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or die "cannot open $path: $!";
    local $/;
    my $content = <$fh>;
    close $fh;
    return $content;
}

###############################################################################
# _parseBulkCondition
###############################################################################

subtest 'parse: simple condition' => sub {
    is_deeply(PACUtils::_parseBulkCondition('user = Simper'),
        { field => 'user', value => 'Simper' }, 'field and value parsed');
};

subtest 'parse: both sides trimmed' => sub {
    is_deeply(PACUtils::_parseBulkCondition("  user   =   admin  \t"),
        { field => 'user', value => 'admin' }, 'surrounding whitespace trimmed');
};

subtest 'parse: splits on the first = only' => sub {
    is_deeply(PACUtils::_parseBulkCondition('pre-login = echo a=b'),
        { field => 'pre-login', value => 'echo a=b' }, 'value keeps later = characters');
};

subtest 'parse: empty value is valid' => sub {
    is_deeply(PACUtils::_parseBulkCondition('user ='),
        { field => 'user', value => '' }, "'field =' yields an empty value");
};

subtest 'parse: invalid input refused' => sub {
    is(PACUtils::_parseBulkCondition('justfield'), undef, 'no = -> undef');
    is(PACUtils::_parseBulkCondition(''), undef, 'empty string -> undef');
    is(PACUtils::_parseBulkCondition(undef), undef, 'undef -> undef');
    is(PACUtils::_parseBulkCondition('   '), undef, 'blank -> undef');
    is(PACUtils::_parseBulkCondition('= value'), undef, 'empty field -> undef');
    is(PACUtils::_parseBulkCondition('  =  '), undef, 'blank field -> undef');
};

subtest 'parse: secret fields refused' => sub {
    # Conditions always match against plaintext; secret fields may still be
    # ciphertext, so they can never be used as the condition field.
    for my $f (qw(pass passphrase EXPECT:expect EXPECT:send)) {
        is(PACUtils::_parseBulkCondition("$f = secret"), undef, "$f refused");
        is(PACUtils::_parseBulkCondition(" $f = x "), undef, "$f refused after trim");
    }
};

###############################################################################
# _bulkConditionMatches
###############################################################################

subtest 'match: exact, case-sensitive' => sub {
    my $env = { user => 'Simper', port => '22' };
    ok( PACUtils::_bulkConditionMatches($env, 'user', 'Simper'), 'exact match');
    ok(!PACUtils::_bulkConditionMatches($env, 'user', 'simper'), 'case-sensitive');
    ok(!PACUtils::_bulkConditionMatches($env, 'user', 'Simper '), 'no implicit trim');
    ok(!PACUtils::_bulkConditionMatches($env, 'user', 'Simp'), 'no substring match');
    ok( PACUtils::_bulkConditionMatches($env, 'port', '22'), 'numeric-looking string matches');
};

subtest 'match: non-matching fields never match' => sub {
    my $env = { user => 'Simper', missing => undef, ref => { a => 1 } };
    ok(!PACUtils::_bulkConditionMatches($env, 'nope', 'x'), 'missing field never matches');
    ok(!PACUtils::_bulkConditionMatches($env, 'missing', ''), 'missing field vs empty value');
    ok(!PACUtils::_bulkConditionMatches($env, 'ref', 'x'), 'reference field never matches');
    ok(!PACUtils::_bulkConditionMatches(undef, 'user', 'Simper'), 'undef environment');
};

subtest 'match: empty value vs empty field' => sub {
    my $env = { user => '' };
    ok( PACUtils::_bulkConditionMatches($env, 'user', ''), 'empty value matches empty field');
    ok(!PACUtils::_bulkConditionMatches($env, 'user', 'x'), 'empty value does not match a value');
};

###############################################################################
# Source-wiring guards (PACMain)
###############################################################################

my $main_src = slurp("$ROOT/lib/PACMain.pm");

subtest 'wiring: handler filters the affected set before any crypto' => sub {
    my $i_expand = index($main_src, 'my @affected = $self->_bulkListAffectedEnvs(\@sel, $all);');
    my $i_filter = index($main_src, "_bulkConditionMatches(\$\$self{_CFG}{'environments'}{\$_}");
    my $i_crypto = index($main_src, '$self->_prepareBulkSecrets(\@sel, $list, $all, \@affected);');
    ok($i_expand > 0, 'handler expands the affected set');
    ok($i_filter > $i_expand, 'condition filter runs after the expansion');
    ok($i_crypto > $i_filter, 'decryption runs after filtering (excluded nodes stay ciphertext)');
};

subtest 'wiring: zero matches aborts with a message' => sub {
    like($main_src, qr/if \(!\@affected\) \{\s*\n\s*return _wMessage\(\$\$self\{_GUI\}\{main\}, sprintf\(_t\("No connection matches the condition/,
        'an empty filtered set shows a message and changes nothing');
    like($main_src, qr/if \(\$cond && \@affected\) \{/,
        'an empty expansion skips the condition filter (silent no-op, review fix)');
};

subtest 'wiring: substitution loops over the filtered set' => sub {
    like($main_src, qr/foreach my \$uuid \(\@affected\) \{\s*\n\s*_substCFG\(\$\$self\{_CFG\}\{'environments'\}\{\$uuid\}, \$list\);/,
        '_substCFG is applied to @affected, not to the raw selection');
};

subtest 'wiring: export stays unconditional' => sub {
    # The export call passes exactly four arguments (title, label, groups,
    # cipher flag): no condition parameter, so no condition row and no
    # filtering during export.
    like($main_src, qr/Export phase'\), \$APPNAME, \$APPVERSION\), _t\("[^"]*"\), 0, 'ask for cipher'\);/,
        'export call passes no condition flag');
};

subtest 'wiring: _bulkEdit contract' => sub {
    like($main_src, qr/my \$condition = shift \/\/ 0;/,
        '_bulkEdit accepts the condition flag (default: off)');
    like($main_src, qr/if \(\$condition && \$w\{gui\}\{cbCond\}->get_active\(\)\) \{/,
        'the condition is parsed only when the row is shown AND checked');
    like($main_src, qr/return \\%list, \$w\{gui\}\{rballlevel\}->get_active\(\), \$cipher \? \$w\{gui\}\{cbCipher\}->get_active\(\) : undef, \$cond;/,
        '_bulkEdit returns the parsed condition (or undef)');
    like($main_src, qr/\$w\{gui\}\{entryCond\}->set_sensitive\(0\);\s*\n\s*\$w\{gui\}\{cbCond\}->signal_connect\('toggled' => sub \{\s*\n\s*\$w\{gui\}\{entryCond\}->set_sensitive\(\$w\{gui\}\{cbCond\}->get_active\(\)\);/,
        'the condition entry is insensitive until the checkbox is checked');
};

subtest 'wiring: bulk-edit handler captures all four return values' => sub {
    # B4 regression: _bulkEdit returns (\%list, $all, cipher-slot, $cond).
    # The handler passes cipher=0, so the cipher slot is always undef; it must
    # be skipped explicitly.  Capturing only three variables put the cipher
    # slot into $cond, the real condition was dropped and every connection
    # was changed regardless of the condition.
    like($main_src, qr/my \(\$list, \$all, undef, \$cond\) = \$self->_bulkEdit\(/,
        'the bulk-edit call skips the cipher slot and captures $cond');
    unlike($main_src, qr/my \(\$list, \$all, \$cond\) = \$self->_bulkEdit\(/,
        'the three-variable capture that caused B4 is gone');
    # Same silent-disable class as B4: without the trailing condition flag the
    # condition row never appears and $cond stays undef while all guards above
    # would still pass.
    like($main_src, qr/scalar\(\@sel\)\), \$is_group, 0, 1\);/,
        'the bulk-edit call requests the condition row (trailing flags intact)');
};

subtest 'wiring: _prepareBulkSecrets honors the explicit list' => sub {
    like($main_src, qr/my \@targets = \(defined \$affected && ref \$affected eq 'ARRAY'\)\s*\n\s*\? \@\$affected\s*\n\s*: \$self->_bulkListAffectedEnvs\(\$sel, \$all\);/,
        'explicit affected list wins; without it the selection expands as before');
};

done_testing();
