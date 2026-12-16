#!/usr/bin/perl
#
# VNC option compatibility: options saved by older profiles use TightVNC
# switches ('-quality', '-encodings', '-autopass') that TigerVNC rejects with
# "Unrecognized option". They must be translated at launch, without touching
# already valid TigerVNC options.

use strict;
use warnings;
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

is(PACUtils::vncviewer_flavor('TigerVNC viewer v1.15.0'), 'TigerVNC', 'TigerVNC detected');
is(PACUtils::vncviewer_flavor('RealVNC VNC Viewer'), 'RealVNC', 'RealVNC detected');
is(PACUtils::vncviewer_flavor('TightVNC viewer version 1.3'), 'TightVNC', 'TightVNC detected');

my %cases = (
    ' -quality 5 -compresslevel 8 -encodings "Tight Zlib Hextile CoRRE RRE CopyRect Raw" -autopass'
        => '-QualityLevel=5 -CompressLevel=8 -PreferredEncoding=Tight',
    ' -fullscreen -listen -viewonly -depth 16'
        => '-FullScreen=1 -listen=1 -ViewOnly=1 -FullColor=0',
    ' -depth 24'                  => '-FullColor=1',
    ' -depth default'             => '',
    ' -quality 11 -compresslevel 12' => '-QualityLevel=9 -CompressLevel=9',
    ' -quality=7'                 => '-QualityLevel=7',
    ' -FullScreen=1 -QualityLevel=9 -CompressLevel=3' => '-FullScreen=1 -QualityLevel=9 -CompressLevel=3',
    ' -geometry 1024x768 -PreferredEncoding=ZRLE'     => '-geometry 1024x768 -PreferredEncoding=ZRLE',
    ' -encodings "ZRLE Raw"'      => '-PreferredEncoding=ZRLE',
    ' -fullscreen -quality 5'     => '-FullScreen=1 -QualityLevel=5',
);

for my $input (sort keys %cases) {
    my $got = PACUtils::vncviewer_modernize_options($input);
    is($got, $cases{$input}, "translate: $input");
    is(PACUtils::vncviewer_modernize_options($got), $got,
       "idempotent: $input");
}

is(PACUtils::vncviewer_modernize_options(''), '', 'empty input stays empty');
is(PACUtils::vncviewer_modernize_options(undef), '', 'undef input is safe');

# The connection editor must understand legacy options saved by older profiles,
# otherwise opening and saving a connection silently resets the sliders.
require PACMethod_tigervnc;
my $parsed = PACMethod_tigervnc::_parseCfgToOptions(
    ' -quality 8 -compresslevel 3 -fullscreen -viewonly -listen');
is($parsed->{quality}, 8, 'legacy -quality parsed by the TigerVNC method');
is($parsed->{compressLevel}, 3, 'legacy -compresslevel parsed by the TigerVNC method');
is($parsed->{fullScreen}, 1, 'legacy -fullscreen parsed by the TigerVNC method');
is($parsed->{viewOnly}, 1, 'legacy -viewonly parsed by the TigerVNC method');
is($parsed->{listen}, 1, 'legacy -listen parsed by the TigerVNC method');

my $written = PACMethod_tigervnc::_parseOptionsToCfg({
    %$parsed, quality => 12, compressLevel => -1,
});
like($written, qr/-QualityLevel=9(?: |$)/, 'quality clamped to the TigerVNC range');
like($written, qr/-CompressLevel=0(?: |$)/, 'compression clamped to the TigerVNC range');

done_testing();
