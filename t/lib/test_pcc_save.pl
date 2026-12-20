#!/usr/bin/perl
#
# Behaviour tests for the BUG-08/BUG-10 fixes in PACPCC:
#   - _pccBuildPayload() assembles the asbru.pcc payload (LANG/POSITION/
#     SIZE headers + optional MULTILINE marker + text) from plain values,
#     byte-identical to the legacy writer, with a round-trippable language
#     fallback for the "no active combo item" case (SourceView2 missing).
#   - _pccWritePayload() writes it through PACSafe::atomic_write (checked,
#     temp file + rename, mode 0600) and returns (0, $err) plus a STDERR
#     WARN instead of silently losing the PCC text on an open/print/close
#     failure.
#   - The btnClose handler and the autoload block no longer use an
#     unchecked global filehandle for $CFG_DIR/asbru.pcc; the handler
#     itself needs a live GUI, so its call sites are pinned with source
#     anchors (the pattern established by test_subst_regression.pl and
#     test_path_traversal_wiring.pl).
#
# Usage:
#   DISPLAY=:0 prove -Ilib t/lib/test_pcc_save.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;

use Test::More;

if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACPCC initializes Gtk3)';
}
unshift @INC, map { File::Spec->catdir($Bin, '..', '..', $_) } qw(lib lib/ex lib/method);
use File::Temp ();
$ENV{ASBRU_CFG} ||= File::Temp::tempdir('asbrux-unittest-XXXX', TMPDIR => 1, CLEANUP => 1);
require PACPCC;

###############################################################################
# helpers
###############################################################################

my $tmpdir   = File::Temp::tempdir('asbrux-pcc-XXXX', TMPDIR => 1, CLEANUP => 1);
my $pcc_path = File::Spec->catfile($tmpdir, 'asbru.pcc');

# Run $code with STDERR redirected to a scalar; return what it printed.
sub capture_stderr (&) {
    my ($code) = @_;
    my $captured = '';
    open(my $cap, '>', \$captured) or die "cannot open the memory handle: $!";
    local *STDERR = $cap;
    $code->();
    close($cap);
    return $captured;
}

sub slurp {
    my ($path) = @_;
    open(my $fh, '<:utf8', $path) or die "cannot read $path: $!";
    local $/;
    my $text = <$fh>;
    close($fh);
    return $text;
}

# Read a saved payload back the way PACPCC::new() does: lines, then the
# header regexes in order. Returns (count of headers consumed, @body_lines).
sub read_like_new {
    my ($path) = @_;
    open(my $fh, '<:utf8', $path) or die "cannot read $path: $!";
    my @content = <$fh>;
    close($fh);
    my $headers = 0;
    for my $re (qr/^__PAC__PCC__LANG__(.+)$/,
                qr/^__PAC__PCC__POSITION__(\d+):(\d+)$/,
                qr/^__PAC__PCC__SIZE__(\d+):(\d+)$/,
                qr/^__PAC__PCC__MULTILINE__$/) {
        if (defined $content[0] && $content[0] =~ $re) {
            $headers++;
            shift @content;
        } else {
            last;
        }
    }
    return ($headers, \@content);
}

###############################################################################
# payload assembly
###############################################################################

is(
    PACPCC::_pccBuildPayload('Bash', 10, 20, 640, 480, 1, "echo hi\n"),
    "__PAC__PCC__LANG__Bash\n"
  . "__PAC__PCC__POSITION__10:20\n"
  . "__PAC__PCC__SIZE__640:480\n"
  . "__PAC__PCC__MULTILINE__\n"
  . "echo hi\n",
    'payload layout is byte-identical to the legacy writer (with MULTILINE)'
);

is(
    PACPCC::_pccBuildPayload(' <NO HIGHLIGHT>', 0, 0, 100, 200, 0, ''),
    "__PAC__PCC__LANG__ <NO HIGHLIGHT>\n"
  . "__PAC__PCC__POSITION__0:0\n"
  . "__PAC__PCC__SIZE__100:200\n",
    'no MULTILINE marker when unchecked; empty text leaves no trailing data'
);

is(
    PACPCC::_pccBuildPayload(undef, 1, 2, 3, 4, 0, 'x'),
    "__PAC__PCC__LANG__ <NO HIGHLIGHT>\n"
  . "__PAC__PCC__POSITION__1:2\n"
  . "__PAC__PCC__SIZE__3:4\n"
  . "x",
    'undef language (BUG-10: no active combo item) falls back to the placeholder'
);

is(
    PACPCC::_pccBuildPayload('', 0, 0, 1, 1, 0, undef),
    "__PAC__PCC__LANG__ <NO HIGHLIGHT>\n"
  . "__PAC__PCC__POSITION__0:0\n"
  . "__PAC__PCC__SIZE__1:1\n",
    'empty language and undef text are both neutralised'
);

is(
    PACPCC::_pccBuildPayload('Bash', undef, undef, undef, undef, 0, 'x'),
    "__PAC__PCC__LANG__Bash\n"
  . "__PAC__PCC__POSITION__0:0\n"
  . "__PAC__PCC__SIZE__0:0\n"
  . "x",
    'undef geometry defaults to 0 instead of warning'
);

###############################################################################
# round trip through the header parsing used by PACPCC::new()
###############################################################################

subtest 'saved payload round-trips through the reader header parsing' => sub {
    my $text = "line one\nline two\n";
    ok(PACPCC::_pccWritePayload($pcc_path,
            PACPCC::_pccBuildPayload('Bash', 1, 2, 3, 4, 1, $text)),
        'save succeeds');

    my ($headers, $body) = read_like_new($pcc_path);
    is($headers, 4, 'all four header lines are recognised in order');
    is(join('', @$body), $text, 'text body survives byte-identically');
};

subtest 'UTF-8 payload survives the round trip' => sub {
    my $text = "echo \x{43f}\x{440}\x{438}\x{432}\x{435}\x{442}\n";
    ok(PACPCC::_pccWritePayload($pcc_path,
            PACPCC::_pccBuildPayload('Bash', 0, 0, 10, 10, 0, $text)),
        'save utf8 text');
    my ($headers, $body) = read_like_new($pcc_path);
    is($headers, 3, 'headers recognised without MULTILINE');
    is(join('', @$body), $text, 'utf8 text is intact');
};

subtest 'autosave-off payload keeps headers only' => sub {
    # cbAutoSave unchecked: the legacy writer emitted the headers and no
    # text; the payload builder must stay byte-identical for that case.
    ok(PACPCC::_pccWritePayload($pcc_path,
            PACPCC::_pccBuildPayload('Python', 5, 6, 7, 8, 0, '')),
        'save headers-only payload');
    is(slurp($pcc_path),
       "__PAC__PCC__LANG__Python\n"
     . "__PAC__PCC__POSITION__5:6\n"
     . "__PAC__PCC__SIZE__7:8\n",
        'headers-only payload has no trailing newline or text');
};

###############################################################################
# checked, atomic write
###############################################################################

subtest 'successful write: content, mode and overwrite semantics' => sub {
    ok(PACPCC::_pccWritePayload($pcc_path, 'AAAA'), 'first write succeeds');
    is(slurp($pcc_path), 'AAAA', 'content on disk');
    my ($saved, $save_err) = PACPCC::_pccWritePayload($pcc_path, 'BB');
    is($saved, 1, 'second write returns 1');
    ok(!defined $save_err, 'no error on success');
    is(slurp($pcc_path), 'BB', 'overwrite replaces, never appends');

    my $mode = (lstat $pcc_path)[2] & 07777;
    is(sprintf('%o', $mode), '600',
        'written file is owner read/write (0600), like the other config writes');
};

subtest 'write failure is reported, not silent' => sub {
    # A directory as target: the temp file in the parent is created fine,
    # the rename over the directory fails - the old target stays intact
    # and no temp file is left behind.
    my $dir_target = File::Spec->catdir($tmpdir, 'i-am-a-dir');
    mkdir $dir_target or die "cannot mkdir $dir_target: $!";

    my ($ok, $err);
    my $warn = capture_stderr(sub {
        ($ok, $err) = PACPCC::_pccWritePayload($dir_target, 'data');
    });
    ok(!$ok, 'failure is returned as 0');
    ok(defined $err && $err ne '', 'error message is non-empty');
    like($warn, qr/^WARN: Cannot save PCC text to /, 'WARN logged with the project prefix');
    like($warn, qr/\Q$dir_target\E/, 'WARN names the target path');
    ok(-d $dir_target, 'the existing target is left intact');

    opendir(my $dh, $tmpdir) or die "cannot opendir $tmpdir: $!";
    my @leftovers = grep { /^\.pacsafe_/ } readdir($dh);
    closedir($dh);
    is_deeply(\@leftovers, [], 'no temp files left behind after the failure');
};

subtest 'write into a missing directory fails cleanly' => sub {
    my $missing = File::Spec->catfile(
        File::Spec->catdir($tmpdir, 'no-such-dir'), 'asbru.pcc');
    my ($ok, $err);
    my $warn = capture_stderr(sub {
        ($ok, $err) = PACPCC::_pccWritePayload($missing, 'data');
    });
    ok(!$ok, 'failure is returned as 0');
    ok(defined $err && $err ne '', 'error message is non-empty');
    like($warn, qr/^WARN: Cannot save PCC text to /, 'WARN logged');
    ok(!-e $missing, 'no target file was created');
};

###############################################################################
# source anchors: the GUI call sites (a live window is needed to run them)
###############################################################################

my $src_path = File::Spec->catfile($Bin, '..', '..', 'lib', 'PACPCC.pm');
my $src = slurp($src_path);

unlike($src, qr/open\(F,">:utf8","/,
    'no unchecked global-F open for the PCC write path left');
unlike($src, qr/open\(F,"<:utf8","/,
    'no global-F open for the PCC read path left');
like($src, qr/_pccWritePayload\("\$CFG_DIR\/asbru\.pcc", \$payload\)/,
    'btnClose saves through the checked atomic helper');
like($src, qr/_pccBuildPayload\(/,
    'btnClose assembles the payload via the pure helper');
like($src, qr/get_active >= 0/,
    'combo activity is checked before get_active_text (BUG-10)');
like($src, qr/WARN: Cannot read PCC text from/,
    'unreadable PCC file is reported on STDERR');
like($src, qr/The PCC text could not be saved/,
    'save failure is surfaced to the user (static string, no markup risk)');

done_testing();