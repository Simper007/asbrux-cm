#!/usr/bin/perl
###############################################################################
# wizard_probe.pl - runtime harness for PACImportWizard (B9 GUI test).
#
# Starts the REAL wizard dialog (t/gui/test_import_wizard.sh drives it with
# xdotool) against stub PACConfig/PACMain objects, so no real configuration,
# main window or import is ever touched.  Everything the driver needs is
# printed as machine-readable markers on STDOUT (flushed per line):
#
#   STATE page=N format=F path=P ready=0|1    on every wizard state change
#   WIDGET key label x=N y=N w=N h=N vis=0|1  widgets (action buttons, format
#                                             radios, Choose, proxy checkbox);
#                                             0x0 geometry until allocated
#   PAGE_LABEL page=N <text>                  labels of the current page
#   STUB_PARSE / STUB_DO_IMPORT /             config/main calls the wizard
#   STUB_IMPORT_NODES                         made (path/format/args echoed)
#   WIZARD_DONE rc=N                          run() returned normally
#   PROBE_ERROR <msg>                         the probe died
#
# One wizard run per process; NOT a Test::More test (see the plan in
# t/gui/test_import_wizard.sh - it stays out of run_gui_tests.pl).
#
# Binding notes (GI libgtk3-perl 0.038 and XS perl-Gtk3): get_allocation
# returns a {x,y,width,height} hashref under GI and a Gtk3::Gdk::Rectangle
# under XS; alloc_of tolerates blessed variants of both shapes plus a plain
# (x, y, w, h) list.  get_children may come back as a list or as an arrayref
# (both handled below).
###############################################################################

use strict;
use warnings;
use utf8;
use Scalar::Util qw(reftype);
$| = 1;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex", "$RealBin/../../lib/edit";
use Gtk3 '-init';
binmode STDOUT, ':utf8';
binmode STDERR, ':utf8';

# Stubs first (BEGIN), then load the module under test: the wizard only
# requires the config object to be blessed into PACConfig and calls
# _parseImportFile/_doImport/_importNoSessionsMessage on it, plus
# PACMain::FUNCS{_MAIN}->__importNodes for the YAML hand-over.
BEGIN {
    package PACConfig;
    sub _parseImportFile {
        my ($self, $path, $fmt, $secrets) = @_;
        print "STUB_PARSE path=[$path] fmt=[$fmt] secrets=[" . ($secrets // '') . "]\n";
        return {
            sessions        => [ { name => 'Fixture session 1' }, { name => 'Fixture session 2' } ],
            skipped         => 1,
            secrets_skipped => 2,
            warnings        => [ { code => 'cannot_read', args => [ 'fixture.reg', 'permission denied' ] } ],
        };
    }
    sub _doImport {
        my ($self, $path, $fmt, $proxy, $uuid) = @_;
        print "STUB_DO_IMPORT path=[$path] fmt=[$fmt] proxy=[" . ($proxy // '') . "] uuid=[" . ($uuid // '') . "]\n";
        return {
            ok              => 1,
            added           => 2,
            container_name  => 'Imported fixtures',
            warnings        => [ { code => 'cannot_read', args => [ 'fixture.reg', 'permission denied' ] } ],
            secrets_skipped => 1,
        };
    }
    sub _importNoSessionsMessage { return 'No sessions found.'; }

    package PACMain;
    our %FUNCS;

    package PACMainProbeStub;
    sub __importNodes {
        my ($self, $path, $uuid) = @_;
        print "STUB_IMPORT_NODES path=[$path] uuid=[" . ($uuid // '') . "]\n";
    }
}

$PACMain::FUNCS{_MAIN} = bless { '_GUI' => {} }, 'PACMainProbeStub';

require PACImportWizard;

# The wizard parents its dialog and every _wMessage() to $cfg->{_WINDOWCONFIG};
# hand it a real (never shown) window so no fallback to a main-window global
# is ever needed.  An unshown toplevel is invisible to xdotool --onlyvisible.
my $parent_win = Gtk3::Window->new();
my $cfg = bless { '_WINDOWCONFIG' => $parent_win }, 'PACConfig';
my $wiz = PACImportWizard->new(config => $cfg, parent_uuid => 'WIZARD_TEST_UUID');

###############################################################################
# Helpers tolerant to both Gtk3 bindings
###############################################################################

# Allocation of a widget as (x, y, width, height) or () when unavailable.
# Tolerates every shape the two bindings produce: a GI hashref (blessed or
# not), an arrayref of the four numbers, an XS Gtk3::Gdk::Rectangle (method
# access) and a plain list.  reftype() sees through blessing, which the old
# ref() eq 'HASH' test missed for blessed hashrefs.
sub alloc_of {
    my ($w) = @_;
    my @al = eval { $w->get_allocation };
    return () unless @al;
    if (@al == 1 && ref($al[0])) {
        my $v  = $al[0];
        my $rt = reftype($v) // '';
        if ($rt eq 'HASH') {                          # GI struct (or blessed)
            my @hv = (@{$v}{qw(x y width height)});
            return @hv unless grep { !defined $_ } @hv;
        }
        return (@$v)[0..3] if $rt eq 'ARRAY' && @$v >= 4;      # arrayref shape
        return ($v->x, $v->y, $v->width, $v->height) if $v->can('x');  # XS Rectangle
    }
    return (@al == 4) ? @al : ();                     # plain list
}

# Children of a container as a plain list (list or arrayref return shapes).
sub children_of {
    my ($c) = @_;
    my @k = eval { $c->get_children };
    if (@k == 1 && ref($k[0]) eq 'ARRAY') { @k = @{ $k[0] }; }
    return grep { defined $_ } @k;
}

sub label_of {
    my ($w) = @_;
    my $t = eval { $w->can('get_label') ? $w->get_label : '' } // '';
    $t =~ s/\s+/ /g;
    return $t;
}

# Widgets to report for the current page: the five action buttons, the
# Choose button, the proxy checkbox (when built) and the format radios.
sub page_widgets {
    my @out = (
        [ cancel => $wiz->{'btn_cancel'} ],
        [ back   => $wiz->{'btn_back'}   ],
        [ next   => $wiz->{'btn_next'}   ],
        [ import => $wiz->{'btn_import'} ],
        [ close  => $wiz->{'btn_close'}  ],
        [ choose => $wiz->{'btn_choose'} ],
    );
    push @out, [ proxy => $wiz->{'cb_proxy'} ] if defined $wiz->{'cb_proxy'};

    my $p0 = eval { $wiz->{'notebook'}->get_nth_page(0) };
    if (defined $p0) {
        my $i = 0;
        for my $k (children_of($p0)) {
            next unless eval { $k->isa('Gtk3::RadioButton') };
            push @out, [ 'radio' . $i, $k ];
            $i++;
        }
    }
    return @out;
}

###############################################################################
# State printer (runs inside the dialog's nested main loop, chooser included):
#   STATE ...        on every wizard state change (page/format/path/ready)
#   WIDGET/PAGE_LABEL whenever the rendered block changes - freshly built
#   widgets (e.g. the proxy checkbox on the summary page) may lack an
#   allocation for a main-loop iteration after the state flip, so the block
#   is re-emitted as soon as its content differs from the last print.
###############################################################################

my $last_sig   = '';
my $last_block = '';
Glib::Timeout->add(200, sub {
    my $dlg = $wiz->{'dlg'};
    return 1 unless defined $dlg;
    my $mapped = eval { $dlg->get_mapped } // 0;
    return 1 unless $mapped;

    my $page  = $wiz->{'page'} // 0;
    my $ready = ($wiz->{'plan'} && ref($wiz->{'plan'}) eq 'HASH' && $wiz->{'plan'}{'ok'}) ? 1 : 0;
    my $sig   = join('|', $page, $wiz->{'format'} // '', $wiz->{'path'} // '', $ready);
    if ($sig ne $last_sig) {
        $last_sig = $sig;
        printf "STATE page=%s format=%s path=%s ready=%s\n",
            $page, $wiz->{'format'} // '?',
            (defined $wiz->{'path'} ? $wiz->{'path'} : '-'), $ready;
    }

    my @lines;
    for my $pair (page_widgets()) {
        my ($key, $w) = @$pair;
        next unless defined $w;
        my $vis = eval { $w->get_visible } ? 1 : 0;
        # vis is the widget's OWN Gtk visible flag, not page membership (a
        # widget on a hidden notebook page keeps vis=1).  Hidden or
        # not-yet-allocated widgets are printed with a 0x0 geometry too: the
        # driver needs their vis flag (per-page button visibility) and
        # refuses to click a 0x0 box.
        my @al = alloc_of($w);
        my ($x, $y, $wd, $h) = (@al == 4) ? @al : (0, 0, 0, 0);
        push @lines, sprintf('WIDGET %s %s x=%d y=%d w=%d h=%d vis=%d',
            $key, label_of($w), $x, $y, $wd, $h, $vis);
    }
    my $p = eval { $wiz->{'notebook'}->get_nth_page($page) };
    if (defined $p) {
        for my $k (children_of($p)) {
            next unless eval { $k->isa('Gtk3::Label') };
            my $t = eval { $k->get_text } // '';
            $t =~ s/\s+/ /g;
            push @lines, "PAGE_LABEL page=$page $t" if length $t;
        }
    }

    my $block = join("\n", @lines);
    if ($block ne $last_block) {
        $last_block = $block;
        print "$_\n" for @lines;
    }
    return 1;
});

###############################################################################
# Run one wizard
###############################################################################

my $rc = eval { $wiz->run() };
if (my $err = $@) {
    print "PROBE_ERROR $err\n";
    exit 1;
}
print "WIZARD_DONE rc=" . (defined $rc ? $rc : '') . "\n";
exit 0;
