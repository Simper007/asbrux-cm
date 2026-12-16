#!/usr/bin/perl
#
# Conhost/Win32-input-mode sequences from Windows OpenSSH hosts must not be
# shown literally before the Windows banner.  The output filter strips only
# the known sequences, keeps the pattern-matching data intact and never touches
# stdin input (function keys are ESC sequences too).

use strict;
use warnings;
use FindBin qw($Bin);
use File::Spec;
use File::Temp ();

use Test::More;

if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACUtils initializes Gtk3)';
}
unshift @INC, map { File::Spec->catdir($Bin, '..', '..', $_) } qw(lib lib/ex lib/method);
$ENV{ASBRU_CFG} ||= File::Temp::tempdir('asbrux-unittest-XXXX', TMPDIR => 1, CLEANUP => 1);
require PACUtils;

sub filt {
    my ($state, $data) = @_;
    return PACUtils::filter_console_sequences($state, $data);
}

# Plain text and normal escape sequences are untouched.
my $st = {};
is(filt($st, "hello\r\n"), "hello\r\n", 'plain text passes through');
is(filt($st, "\e[31mred\e[0m"), "\e[31mred\e[0m", 'SGR colours pass through');
is(filt($st, "\e[?25hX"), "\e[?25hX", 'cursor visibility sequence passes through');
is(filt($st, "\e[?1004hX"), "\e[?1004hX", 'focus reporting sequence passes through');

# Known conhost sequences are removed.
$st = {};
is(filt($st, "A\e[?9001hB\e[?9001lC\e[OD"),
   'ABCD', 'complete conhost sequences are stripped');

# Sequences split across reads are held back and stripped.
$st = {};
is(filt($st, "A\e"), 'A', 'trailing ESC is held');
is(filt($st, '[?90'), '', 'partial sequence is held');
is(filt($st, '01hB'), 'B', 'split Win32-input-mode sequence is stripped');

$st = {};
is(filt($st, "X\e["), 'X', 'partial CSI is held');
is(filt($st, 'OY'), 'Y', 'split ESC[O is stripped');

# State does not leak between streams.
my $s1 = {};
my $s2 = {};
filt($s1, "A\e[");
is(filt($s2, 'OB'), 'OB', 'separate states do not share a partial sequence');

# Integration with Expect: child output is filtered before it is logged.
require Expect;
ok(PACUtils::install_expect_output_filter(), 'Expect output filter installed');

my $captured = '';
my $exp = Expect->spawn($^X, '-e',
    'binmode STDOUT, ":raw"; print "A\\e[?9001hB\\e[O C\\r\\nEND\\r\\n";');
$exp->log_stdout(0);
$exp->log_file(sub { $captured .= defined $_[0] ? $_[0] : '' });
$exp->expect(5, [qr/END/]);
$exp->hard_close();

like($captured, qr/AB C/, 'Expect child output has the sequences removed');
like($captured, qr/END/, 'Expect child output still reaches the log');
unlike($captured, qr/\e\[\?9001[hl]/, 'no Win32-input-mode sequence in child output');
unlike($captured, qr/\e\[O/, 'no ESC[O sequence in child output');

# Input objects (stdin forwarding) must not be filtered.
my $in_captured = '';
my $sink = File::Temp->new();
my $in = Expect->exp_init($sink);
$in->log_stdout(0);
$in->log_file(sub { $in_captured .= defined $_[0] ? $_[0] : '' });
$in->_print_handles("\e[?9001h\e[OZ");
is($in_captured, "\e[?9001h\e[OZ", 'stdin/input sequences are not filtered');

done_testing();
