#!/usr/bin/perl
#
# Source-inspection guard for the BUG-01 fix in lib/asbru_conn: the session
# command file (which may embed secrets) must be created atomically under an
# unpredictable name with owner-only permissions, and the fallback cleanup in
# _hardClose must target the REAL file path.
#
# asbru_conn cannot be loaded headless (Gtk3 '-init' at compile time plus the
# Expect runtime), so this test inspects the source text only - no GTK, no
# display, no spawned processes. Same pattern as
# test_asbru_conn_no_at_bridge.pl.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use Test::More;

my $conn = File::Spec->catfile($Bin, '..', '..', 'lib', 'asbru_conn');
ok(-f $conn, "asbru_conn source found") or BAIL_OUT("missing $conn");

open my $fh, '<', $conn or BAIL_OUT("cannot read $conn: $!");
my $src = do { local $/; <$fh> };
close $fh;

# 1. File::Temp import present (core module; its position relative to the
#    NO_AT_BRIDGE BEGIN block is guarded by test_asbru_conn_no_at_bridge.pl).
like($src, qr/^use File::Temp\s*;/m, "File::Temp is imported");

# 2. The predictable rand() name suffix is gone.
unlike($src, qr/int\(rand\(123456789\)\)/, "no predictable rand() cmd-file name");

# 3. The dead cleanup name in _hardClose is gone.
unlike($src, qr/cmd_\$uuid\.run/, "no dead cmd_\$uuid.run cleanup name");

# 4. our $CMD_FILE / our $CMD_TEMP declared before _hardClose: the package
#    vars are what let the fallback cleanup see the real path, and keeping
#    the File::Temp object in $CMD_TEMP is what stops its UNLINK hook from
#    deleting the file before sh has read it.
like($src, qr/our\s+\$CMD_FILE\s*;/, "our \$CMD_FILE declared");
like($src, qr/our\s+\$CMD_TEMP\s*;/, "our \$CMD_TEMP declared");
# Position via regex match, not an exact string, so whitespace tweaks do not
# break the ordering check below.
my ($decl_str) = $src =~ /(our\s+\$CMD_FILE\s*;)/;
my $decl_pos = defined $decl_str ? index($src, $decl_str) : -1;
my $hc_pos   = index($src, 'sub _hardClose');
ok($decl_pos >= 0 && $hc_pos >= 0 && $decl_pos < $hc_pos,
    "\$CMD_FILE declared before _hardClose");

# 5. _hardClose unlinks the real path (first \n} in column 0 ends the sub;
#    nested braces are indented).
my ($hc_body) = $src =~ /sub _hardClose\s*\{(.*?)\n\}/s;
ok(defined $hc_body, "_hardClose body extracted")
    or BAIL_OUT("cannot extract _hardClose body");
like($hc_body, qr/defined\s+\$CMD_FILE/, "_hardClose guards on defined \$CMD_FILE");
like($hc_body, qr/unlink\s*\(\$CMD_FILE\b/, "_hardClose unlinks \$CMD_FILE");

# 6. The cmd-file section: between the comment anchor and the spawn.
my $sec_start = index($src, '# Prepare command file');
my $sec_end   = index($src, '$EXP->spawn');
ok($sec_start >= 0 && $sec_end >= 0 && $sec_start < $sec_end,
    "cmd-file section located between anchors")
    or BAIL_OUT("cmd-file anchors not found");
my $sec = substr($src, $sec_start, $sec_end - $sec_start);

like($sec, qr/File::Temp->new\s*\(/, "cmd file created via File::Temp->new (O_EXCL, unpredictable name)");
# Anchor on the call form (with open paren): the explanatory comment above
# also contains the bare words "File::Temp->new".
my $ft_pos = index($sec, 'File::Temp->new(');
ok($ft_pos >= 0, "File::Temp->new call located");
my $win    = substr($sec, $ft_pos, 400);
like($win, qr/DIR\s*=>\s*"\$CFG_DIR\/tmp"/, "File::Temp DIR is \$CFG_DIR/tmp");
like($win, qr/TEMPLATE\s*=>\s*"[^"]*XXXXXX/, "File::Temp TEMPLATE carries an unpredictable XXXXXX suffix");
like($win, qr/UNLINK\s*=>\s*1/, "File::Temp UNLINK enabled (exit safety net)");

like($sec, qr/\$CMD_TEMP\s*=\s*eval/,
    "File::Temp object assigned to \$CMD_TEMP inside eval (failure warns and falls back, no die)");
like($sec, qr/binmode\s*\(\s*\$CMD_TEMP[^;]*utf8/,
    "':utf8' layer preserved on the handle");
like($sec, qr/chmod\s*\(\s*0400\s*,\s*\$CMD_FILE\s*\)\s*or/,
    "chmod 0400 applied to the real path with a warn-check");
unlike($sec, qr/chmod\s*\(\s*0400\s*,\s*\$CMD\s*[,)]/,
    "no chmod passed a bare filehandle variable");
like($sec, qr/rm\s+-f\s+\\"\$CMD_FILE\\"/,
    "self-delete rm -f first line preserved");
# The self-delete must be the FIRST print (the command text follows it), and
# the handle must be closed before the spawn, or sh would execute an empty
# (or missing) script - the most destructive possible regression here.
my $rm_pos    = index($sec, 'rm -f');
my $cmd_print = index($sec, 'print { $CMD_TEMP } $connection_cmd');
ok($rm_pos >= 0 && $cmd_print >= 0 && $rm_pos < $cmd_print,
    "rm -f self-delete is written before the command text");
like($sec, qr/close\s*\(\s*\$CMD_TEMP\s*\)/,
    "cmd file handle closed before spawn");
like($sec, qr/\$do_connection_cmd\s*=\s*"sh\s+\\"\$CMD_FILE\\""/,
    "command still spawned via sh \"\$CMD_FILE\"");

# 7. PACShell guard and the spawn line are untouched.
like($src, qr/\$METHOD\s+ne\s+'PACShell'/, "PACShell skip guard preserved");
like($src, qr/\$EXP->spawn\("\$do_connection_cmd\s*2>&1"\)/, "spawn line unchanged");
my $ft_global = index($src, 'File::Temp->new(');
ok($ft_global >= 0 && $ft_global < $sec_end,
    "File::Temp creation precedes the spawn");

done_testing();
