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

# Known conhost sequences are removed.
$st = {};
is(filt($st, "A\e[?9001hB\e[?9001lC\e[OD"),
   'ABCD', 'complete conhost sequences are stripped');
is(filt($st, "X\e[?1004hY\e[?1004lZ"), 'XYZ',
   'focus reporting markers are stripped');

# Sequences split across reads are held back and stripped.
$st = {};
is(filt($st, "A\e"), 'A', 'trailing ESC is held');
is(filt($st, '[?90'), '', 'partial sequence is held');
is(filt($st, '01hB'), 'B', 'split Win32-input-mode sequence is stripped');

$st = {};
is(filt($st, "X\e["), 'X', 'partial CSI is held');
is(filt($st, 'OY'), 'Y', 'split ESC[O is stripped');

# Conhost echoes an early focus report as caret text in front of the banner.
$st = {};
is(filt($st, '^[[OMicrosoft Windows [Version 10.0]'),
   'Microsoft Windows [Version 10.0]',
   'caret focus-out is stripped at the start of the stream');

$st = {};
is(filt($st, '^[[I^[[Ox'), 'x',
   'repeated caret focus-in/focus-out reports are stripped');

$st = {};
is(filt($st, "^[[O\e[?9001h\e[?1004h\e[?25l\e[2J\e[m\e[HMicrosoft"),
   "\e[?25l\e[2J\e[m\e[HMicrosoft",
   'caret artifact before the conhost preamble is stripped');

# The artifact can be split across reads; the prefix is held back.
$st = {};
is(filt($st, '^'), '', 'a lone caret is held');
is(filt($st, '['), '', 'a caret plus bracket is held');
is(filt($st, "[O\e[?9001hMicrosoft"), 'Microsoft',
   'a split caret artifact is stripped');

# The artifact may follow control sequences or whitespace in the prelude.
$st = {};
is(filt($st, "\e[?25l^[[OMicrosoft"), "\e[?25lMicrosoft",
   'caret artifact after a control sequence is stripped');

$st = {};
is(filt($st, "\r\n^[[OMicrosoft"), "\r\nMicrosoft",
   'caret artifact after a newline is stripped');

$st = {};
is(filt($st, "\ePpayload\e\\^[[OMicrosoft"), "\ePpayload\e\\Microsoft",
   'caret artifact after a DCS string is stripped');

# A large first read must not disable the cleanup, even past the 64 KiB cap.
$st = {};
is(filt($st, "^[[O\e[?9001h" . ('x' x 70000)), 'x' x 70000,
   'a first read larger than the prelude limit is still cleaned');

# The cap ends the prelude for later reads even without the Win32 marker.
$st = {};
my $pad = ' ' x 66000;
is(filt($st, $pad), $pad, 'a long whitespace prelude passes through');
is(filt($st, '^[[Ox'), '^[[Ox',
   'caret text after the prelude limit is preserved');

# After the Win32 marker the same text is real output.
$st = {};
is(filt($st, "\e[?9001h^[[OMicrosoft"), '^[[OMicrosoft',
   'caret text after the Win32 marker is preserved');

# Empty reads must not drop a held prefix.
$st = {};
is(filt($st, '^['), '', 'partial caret artifact is held');
is(filt($st, ''), '', 'an empty read keeps the pending prefix');
is(filt($st, '[OMicrosoft'), 'Microsoft', 'the prefix survives an empty read');

# Split CSI in the prelude is held until it is complete.
$st = {};
is(filt($st, "\e[2"), '', 'partial CSI in the prelude is held');
is(filt($st, "J^[[OMicrosoft"), "\e[2JMicrosoft",
   'split CSI and caret artifact are handled');

# Already emitted prelude data must be kept when a tail is held back.
$st = {};
is(filt($st, "\e[?25l^[["), "\e[?25l",
   'prelude data is kept when a caret tail is held');
is(filt($st, 'Ox'), 'x', 'the held caret tail is completed on the next read');

# A lone ESC at the end of an OSC/DCS may start its ST terminator.
$st = {};
is(filt($st, "\e]0;title\e"), '', 'OSC with a split ST is held');
is(filt($st, "\\^[[OMicrosoft"), "\e]0;title\e\\Microsoft",
   'split OSC ST is kept and the caret artifact stripped');

$st = {};
is(filt($st, "\ePdata\e"), '', 'DCS with a split ST is held');
is(filt($st, "\\^[[OMicrosoft"), "\ePdata\e\\Microsoft",
   'split DCS ST is kept and the caret artifact stripped');

# Private CSI parameters and intermediates are not visible text.
$st = {};
is(filt($st, "\e[>0;276c^[[OMicrosoft"), "\e[>0;276cMicrosoft",
   'private CSI and the following caret artifact are handled');

# The real stream is delivered in arbitrary chunks; byte-by-byte must work too.
$st = {};
my $raw_prelude = "^[[O\e[?9001h\e[?1004h\e[?25l\e[2J\e[m\e[HMicrosoft Windows\r\n";
my $clean = join('', map { filt($st, $_) } split //, $raw_prelude);
is($clean, "\e[?25l\e[2J\e[m\e[HMicrosoft Windows\r\n",
   'byte-by-byte conhost prelude is cleaned');

# Once the session is running the same text is legitimate output.
$st = {};
is(filt($st, "Banner\r\n"), "Banner\r\n", 'the banner passes through');
is(filt($st, "cat -v: ^[[O\r\n"), "cat -v: ^[[O\r\n",
   'caret text after the prelude is left untouched');

# Focus reporting markers are stripped at any point: leaving 1004 on would
# make VTE answer focus changes with ESC[I/ESC[O, which the PTY echoes back
# as caret text while the connection is still authenticating.
$st = {};
is(filt($st, "Banner\r\n\e[?1004hX\e[?1004lY"), "Banner\r\nXY",
   'focus reporting markers are stripped after the prelude');

# A focus marker split across reads must not reach VTE in pieces.
$st = {};
is(filt($st, "A\e[?100"), 'A', 'a partial focus marker is held');
is(filt($st, '4hB'), 'B', 'a split focus marker is stripped');
$st = {};
is(filt($st, "\e[?1004"), '', 'a complete-prefix focus marker is held');
is(filt($st, 'lX'), 'X', 'a split focus disable is stripped');

# Mouse tracking and other private modes keep working.
$st = {};
is(filt($st, "\e[?1000h\e[?1006lM"), "\e[?1000h\e[?1006lM",
   'mouse tracking sequences pass through');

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

# Two live Expect children keep independent prelude state.
my ($log1, $log2) = ('', '');
my $c1 = Expect->spawn($^X, '-e',
    'binmode STDOUT, ":raw"; $| = 1; print "^[["; select undef, undef, undef, 0.3; print "OMicrosoft1\r\n";');
my $c2 = Expect->spawn($^X, '-e',
    'binmode STDOUT, ":raw"; print "^[[OMicrosoft2\r\n";');
$c1->log_stdout(0);
$c2->log_stdout(0);
$c1->log_file(sub { $log1 .= defined $_[0] ? $_[0] : '' });
$c2->log_file(sub { $log2 .= defined $_[0] ? $_[0] : '' });
$c2->expect(5, [qr/Microsoft2/]);
$c1->expect(5, [qr/Microsoft1/]);
$c1->expect(1);
$c2->expect(1);
$c1->hard_close();
$c2->hard_close();
unlike($log1, qr/\^\[\[/, 'first Expect child has its caret echo stripped');
unlike($log2, qr/\^\[\[/, 'second Expect child has its caret echo stripped');
like($log1, qr/Microsoft1/, 'first Expect child keeps its banner');
like($log2, qr/Microsoft2/, 'second Expect child keeps its banner');

# Input objects (stdin forwarding) must not be filtered.
my $in_captured = '';
my $sink = File::Temp->new();
my $in = Expect->exp_init($sink);
$in->log_stdout(0);
$in->log_file(sub { $in_captured .= defined $_[0] ? $_[0] : '' });
$in->_print_handles("\e[?9001h\e[OZ");
is($in_captured, "\e[?9001h\e[OZ", 'stdin/input sequences are not filtered');

done_testing();
