#!/usr/bin/perl
#
# Round-trip test for the option parsers of every connection method module.
#
# For each lib/method/PACMethod_*.pm that implements _parseCfgToOptions and
# _parseOptionsToCfg, this checks that
#
#     options -> hash -> options -> hash -> options
#
# is stable and that parsing produces no "uninitialized value" warnings.
#
# Usage:
#   perl t/protocols/option_roundtrip.pl
#
# Requires a display (Gtk3 is initialized by the method modules); on a headless
# machine run it under xvfb-run.

use strict;
use warnings;
use FindBin qw($Bin);
use File::Spec;

my $root = File::Spec->rel2abs(File::Spec->catdir($Bin, '..', '..'));
unshift @INC, map { File::Spec->catdir($root, $_) } qw(lib lib/ex lib/method);

if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    print "SKIP: DISPLAY is not set (use xvfb-run on headless machines)\n";
    exit 0;
}

use Gtk3 '-init';

# Representative option strings (as stored in existing connection profiles).
my %SAMPLE = (
    'PACMethod_3270'       => ' -model 3279-4',
    'PACMethod_cu'         => ' --parity=none',
    'PACMethod_mosh'       => ' -p 60000:60005',
    'PACMethod_rdesktop'   => [' -5 -a 24 -r sound:off -r clipboard:PRIMARYCLIPBOARD',
                               ' -5 -a 24 -r disk:alice="/home/alice/RDP" -r clipboard:PRIMARYCLIPBOARD',
                               # Paths containing '-' used to be split by the
                               # generic tokenizer; quoted ones are pre-extracted.
                               ' -5 -r disk:work="/home/john-doe/RDP"',
                               ' -5 -r disk:work="/home/john-doe/RDP" -r disk:home="/home/a b/RDP"',
                               # Legacy unquoted form: kept verbatim in otherOptions.
                               ' -5 -r disk:work=/home/john/RDP -a 24'],
    'PACMethod_realvnc'    => ' -colorlevel full -quality auto',
    'PACMethod_ssh'        => ' -x',
    'PACMethod_telnet'     => ' -e "^]"',
    'PACMethod_tigervnc'   => ' -FullScreen=0 -listen=0 -ViewOnly=0 -CompressLevel=8 -QualityLevel=5 ',
    'PACMethod_vncviewer'  => ' -compresslevel 8 -quality 5 -encodings "Tight Zlib Hextile CoRRE RRE CopyRect Raw" -autopass',
    'PACMethod_xfreerdp'   => [' /bpp:24 /dynamic-resolution /size:2508x1382',
                               ' /cert:ignore /drive:alice,/home/alice/RDP /bpp:24',
                               ' /cert:ignore /drive:work,/home/john-doe/RDP'],
);

my @files = sort glob(File::Spec->catfile($root, 'lib', 'method', 'PACMethod_*.pm'));
my $fail = 0;
my $checked = 0;

for my $file (@files) {
    (my $module = $file) =~ s{.*/}{};
    $module =~ s{\.pm$}{};

    my $ok = eval {
        require $file;
        no strict 'refs';
        my $parse = \&{"${module}::_parseCfgToOptions"};
        my $build = \&{"${module}::_parseOptionsToCfg"};
        if (!$parse || !$build) {
            print sprintf("%-22s SKIP (no option parsers)\n", $module);
            return 1;
        }

        my @samples = ('');
        if (exists $SAMPLE{$module}) {
            my $sample = $SAMPLE{$module};
            push @samples, ref $sample eq 'ARRAY' ? @$sample : $sample;
        }

        for my $sample (@samples) {
            my @warnings;
            my ($first, $third);
            {
                local $SIG{__WARN__} = sub { push @warnings, $_[0] };
                my $hash1 = $parse->($sample);
                $first = $build->($hash1);
                my $hash2 = $parse->($first);
                $third = $build->($hash2);
            }
            die "unstable round-trip for '$sample':\n  1: $first\n  2: $third\n"
                if $first ne $third;
            my @uninit = grep { /uninitialized/i } @warnings;
            die "uninitialized value while parsing '$sample': @uninit\n"
                if @uninit;

            print sprintf("%-22s ok  %s\n", $module, substr($first, 0, 70));
            $checked++;
        }
        1;
    };

    if (!$ok) {
        $fail++;
        print sprintf("%-22s FAIL: %s\n", $module, $@);
    }
}

print "\n";
if ($fail) {
    print "FAILED: $fail module(s), $checked round-trip(s) passed\n";
    exit 1;
}
print "All method option parsers passed ($checked round-trip(s)).\n";
exit 0;
