#!/usr/bin/env perl
#
# Headless coverage for the message type/CSS resolution extracted from
# _wMessage into the private helper _message_style (C8b, 8514751): the
# msg_type parameter, its priority over the /error/i heuristic, and the
# w-warning -> w-error sync were not covered by any test.
#
# PACUtils loads without a display (the suite already does `use
# PACUtils`), and the helper is called fully qualified (it is not
# exported), so no widget is built and no GUI program is launched.
# The source-pin at the end checks that _wMessage delegates to the
# helper (same extract_sub pattern as test_f4_transfer_ui_wiring.pl).

use strict; use warnings; use utf8;
use FindBin qw($Bin);
use File::Spec;
use lib "$Bin/../../lib";
use Test::More;
use PACUtils;

# 1. legacy: no explicit type, no class, text without "error"
subtest 'legacy default is WARNING + w-warning' => sub {
    my ($type, $class) = PACUtils::_message_style('Everything is fine', undef, undef);
    is($type, 'GTK_MESSAGE_WARNING', 'default type is WARNING');
    is($class, 'w-warning', 'default class is w-warning');
};

# 2. legacy: no type, text matches /error/i -> ERROR + w-error
subtest 'error text infers ERROR + w-error' => sub {
    my ($type, $class) = PACUtils::_message_style('Transfer error: x', undef, undef);
    is($type, 'GTK_MESSAGE_ERROR', 'heuristic infers ERROR');
    is($class, 'w-error', 'heuristic syncs the class to w-error');
};

# 3. explicit INFO + error text -> INFO + w-warning (heuristic skipped)
subtest 'explicit type skips the heuristic' => sub {
    my ($type, $class) = PACUtils::_message_style('Transfer error: x', undef, 'GTK_MESSAGE_INFO');
    is($type, 'GTK_MESSAGE_INFO', 'explicit type wins');
    is($class, 'w-warning', 'class stays w-warning (heuristic skipped)');
};

# 4. explicit ERROR without class -> ERROR + w-error (sync)
subtest 'explicit ERROR syncs the class' => sub {
    my ($type, $class) = PACUtils::_message_style('Something broke', undef, 'GTK_MESSAGE_ERROR');
    is($type, 'GTK_MESSAGE_ERROR', 'explicit ERROR kept');
    is($class, 'w-error', 'class synced to w-error');
};

# 5. explicit class + INFO -> the class wins
subtest 'explicit class wins over the default' => sub {
    my ($type, $class) = PACUtils::_message_style('hello', 'w-error', 'GTK_MESSAGE_INFO');
    is($type, 'GTK_MESSAGE_INFO', 'explicit type kept');
    is($class, 'w-error', 'explicit class kept');
};

# 6. explicit ERROR + explicit class w-warning -> class_given beats the sync
subtest 'explicit class beats the ERROR sync' => sub {
    my ($type, $class) = PACUtils::_message_style('Something broke', 'w-warning', 'GTK_MESSAGE_ERROR');
    is($type, 'GTK_MESSAGE_ERROR', 'explicit ERROR kept');
    is($class, 'w-warning', 'explicit class wins over the sync');
};

# 7. legacy quirk pinned: on the TEXT-HEURISTIC path an explicitly passed
#    $class IS replaced by w-error (only the sync triggered by an explicit
#    GTK_MESSAGE_ERROR respects an explicit class). This is the behaviour
#    from before the extraction, preserved on purpose; the subtest stops a
#    future "fix" of the heuristic branch from changing it silently.
subtest 'heuristic replaces even an explicit class (legacy)' => sub {
    my ($type, $class) = PACUtils::_message_style('Transfer error: x', 'w-info', undef);
    is($type, 'GTK_MESSAGE_ERROR', 'heuristic infers ERROR');
    is($class, 'w-error', 'legacy: the heuristic replaces an explicit class');
};

# 8. source-pin: _wMessage delegates the resolution to the helper with the
#    exact argument order, and the inline heuristic no longer lives in its
#    body. The like-pin is bound to the full assignment form so a mere
#    comment cannot satisfy it and a swapped argument list fails; the
#    unlike-pin runs on the comment-stripped body and tolerates both the
#    // and the m// spelling of the match operator.
my $src_file = File::Spec->catfile($Bin, '..', '..', 'lib', 'PACUtils.pm');
ok(-f $src_file, "PACUtils source found") or BAIL_OUT("missing $src_file");
open my $fh, '<', $src_file or BAIL_OUT("cannot read $src_file: $!");
my $src = do { local $/; <$fh> };
close $fh;
my ($body) = $src =~ /sub _wMessage\s*\{(.*?)\n\}/s;
ok(defined $body, "_wMessage body located") or BAIL_OUT("the _wMessage body was not found");
(my $code = $body) =~ s/^\s*#.*$//mg;
like($code, qr/\(\s*\$msg_type\s*,\s*\$class\s*\)\s*=\s*_message_style\(\s*\$msg\s*,\s*\$class\s*,\s*\$msg_type\s*\)/,
    '_wMessage delegates to _message_style with the pinned argument order');
unlike($code, qr/\$msg\s*=~\s*m?\s*\/[^\/]*error/i, 'the inline /error/i heuristic moved into the helper');

done_testing();
