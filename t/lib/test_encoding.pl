#!/usr/bin/perl
#
# Terminal encoding pipeline.
#
# VTE decodes the bytes written to the PTY using the connection's configured
# character set.  asbru_conn used to put a ':utf8' layer on STDOUT, which made
# Perl treat the raw (already UTF-8) remote bytes as Latin-1 characters and
# encode them again: Windows SSH output such as "операция" was shown as
# "Ð¾Ð¿ÐµÑ€Ð°Ñ†Ð¸Ñ".  The PTY stream must stay raw and only our own text may be
# transcoded, both in asbru_conn and when feeding status messages to VTE.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;

use Test::More;

if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACUtils initializes Gtk3)';
}
unshift @INC, map { File::Spec->catdir($Bin, '..', '..', $_) } qw(lib lib/ex lib/method);
use File::Temp ();
$ENV{ASBRU_CFG} ||= File::Temp::tempdir('asbrux-unittest-XXXX', TMPDIR => 1, CLEANUP => 1);
require PACUtils;
use Encode qw(encode);

my $text = 'операция';

my %expected = (
    'UTF-8'  => 'd0bed0bfd0b5d180d0b0d186d0b8d18f',
    'CP866'  => 'aeafa5e0a0e6a8ef',
    'CP1251' => 'eeefe5f0e0f6e8ff',
);

for my $enc (sort keys %expected) {
    is(unpack('H*', PACUtils::encode_terminal_text($text, $enc)),
       $expected{$enc}, "encode_terminal_text converts to $enc");
}

# A UTF-8 byte string (as returned by Expect) is converted as well.
is(unpack('H*', PACUtils::encode_terminal_text(encode('UTF-8', $text), 'CP866')),
   $expected{'CP866'}, 'UTF-8 byte input is converted to CP866');

# Unknown charsets must not abort output: fall back to UTF-8 bytes.
is(unpack('H*', PACUtils::encode_terminal_text($text, 'NOT-A-CHARSET')),
   $expected{'UTF-8'}, 'unknown charset falls back to UTF-8');
is(PACUtils::encode_terminal_text(undef, 'CP866'), '', 'undef text is safe');

# _vteFeed must honour the terminal's current encoding.
{
    package MockVTE;
    sub new {
        my ($class, $enc) = @_;
        return bless { enc => $enc, bytes => '' }, $class;
    }
    sub get_encoding { return $_[0]{enc}; }
    sub feed {
        my ($self, $arr) = @_;
        $self->{bytes} .= pack('C*', @$arr);
    }
}

my $cp866 = MockVTE->new('CP866');
PACUtils::_vteFeed($cp866, $text);
is(unpack('H*', $cp866->{bytes}), $expected{'CP866'},
   '_vteFeed converts status text to CP866');

my $utf8 = MockVTE->new('UTF-8');
PACUtils::_vteFeed($utf8, $text);
is(unpack('H*', $utf8->{bytes}), $expected{'UTF-8'},
   '_vteFeed keeps UTF-8 for a UTF-8 terminal');

# The PTY stream must stay raw in asbru_conn.
my $conn_file = File::Spec->catfile($Bin, '..', '..', 'lib', 'asbru_conn');
my $conn = do {
    open my $fh, '<:raw', $conn_file or die "cannot read $conn_file: $!";
    local $/;
    <$fh>;
};
like($conn, qr/binmode\s+STDOUT,\s*':raw'/, 'asbru_conn keeps the PTY stream raw');
unlike($conn, qr/binmode\s+STDOUT,\s*':utf8'/, 'asbru_conn does not decode raw PTY bytes as UTF-8');

# The connection editor must offer the legacy Russian code pages.
my $encodings = PACUtils::_getEncodings();
ok(exists $encodings->{'CP866'}, 'CP866 is available in the encoding list');
ok(exists $encodings->{'CP1251'}, 'CP1251 is available in the encoding list');

done_testing();
