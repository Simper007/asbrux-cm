#!/usr/bin/env perl
###############################################################################
# F6: headless import parsers (PACImport).
#
# Covers:
#   - detect_format for .reg / .xml / .remmina / directory / unknown
#   - parse_putty_reg: percent-decoded CP1251 names, hex dword ports, protocol
#     mapping (ssh/telnet kept, rlogin skipped), Default Settings skipped,
#     empty-host skipped, proxy fields ignored entirely (BUG-1: no proxy is
#     ever imported, the ncat failure came from exactly those artifacts)
#   - parse_superputty_xml: folder tree from SessionId (nested + root), XML
#     entity decoding, SSH/RDP mapping, custom port, empty-host/unknown-proto skip
#   - parse_remmina: group= -> folder, protocol defaults (22/3389), password
#     counted but never imported, no-server skipped, directory scanning
#   - resolve_group_name: sibling-unique " (N)" suffixing, per-parent scope
#   - UTF-16LE BOM .reg decoding
#   - F7: classify_asbru_export (full/partial/invalid by __PAC__EXPORTED__
#     markers), plan_import_source (per-format source validation: Remmina
#     folder-only, mismatch is an error - no auto-switch), trim_warnings
#   - OQ-6: warnings are coded { code, args } entries, never display strings
#     and never secret values: every skip/read/port/size reason is asserted
#     by code and args
#   - source guards: PACImport stays Gtk3-free and gettext-free (headless)
#
# Headless: no Gtk3 initialization, no real dialogs, no real programs.
###############################################################################

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Temp qw(tempdir);
use Encode qw(encode);
use PACImport qw(detect_format parse_putty_reg parse_superputty_xml parse_remmina resolve_group_name classify_asbru_export plan_import_source trim_warnings IMPORT_MAX_FILE_SIZE);
binmode STDOUT, ':utf8';

my $FIX = "$RealBin/fixtures/import";

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or die "cannot open $path: $!";
    local $/;
    my $content = <$fh>;
    close $fh;
    return $content;
}

sub write_text {
    my ($path, $content) = @_;
    open my $fh, '>:raw', $path or die "cannot write $path: $!";
    print {$fh} $content;
    close $fh;
}

# OQ-6: warnings are coded entries { code, args }; these helpers assert them.
# wflat flattens code+args to one string per entry so the secret-value guards
# can scan everything a warning could ever carry.
sub wcodes {
    my ($r) = @_;
    return [ map { (ref $_) eq 'HASH' ? ($_->{code} // '') : "PLAIN:$_" }
             @{ $r->{warnings} // [] } ];
}
sub wfind {
    my ($r, $code) = @_;
    my ($w) = grep { (ref $_) eq 'HASH' && ($_->{code} // '') eq $code }
              @{ $r->{warnings} // [] };
    return $w;
}
sub wflat {
    my ($r) = @_;
    return join("\n", map {
        (ref $_) eq 'HASH'
            ? join(' ', $_->{code} // '', @{ $_->{args} // [] })
            : "$_"
    } @{ $r->{warnings} // [] });
}

###############################################################################
# detect_format
###############################################################################

subtest 'detect_format: by extension and content' => sub {
    is(detect_format("$FIX/mini_putty.reg"), 'putty_reg', '.reg -> putty_reg');
    is(detect_format("$FIX/mini_superputty.xml"), 'superputty_xml', '.xml -> superputty_xml');
    is(detect_format("$FIX/mini_remmina/ural_ssh_nginx.remmina"), 'remmina_ini', '.remmina -> remmina_ini');
    is(detect_format("$FIX/mini_remmina"), 'remmina_ini', 'directory with *.remmina -> remmina_ini');
    is(detect_format("$RealBin/../../lib/PACImport.pm"), undef, 'non-matching file -> undef');
    is(detect_format('/nonexistent/path.reg'), undef, 'missing file -> undef');
    is(detect_format(undef), undef, 'undef -> undef');
    is(detect_format(''), undef, 'empty string -> undef');
};

###############################################################################
# parse_putty_reg
###############################################################################

subtest 'parse_putty_reg: names, ports, protocols, skips' => sub {
    my $r = parse_putty_reg("$FIX/mini_putty.reg");
    is(ref $r, 'HASH', 'returns a hashref');
    ok(exists $r->{$_}, "summary has key '$_'") for qw(sessions skipped secrets_skipped warnings);

    my %by_name = map { $_->{name} => $_ } @{ $r->{sessions} };
    is(scalar @{ $r->{sessions} }, 3, 'three sessions kept (Default Settings/rlogin/nohost skipped)');
    is($r->{skipped}, 3, 'three entries skipped');
    is($r->{secrets_skipped}, 0, 'ProxyPassword is ignored entirely (BUG-1: not even counted)');

    # CP1251 percent-decoded name + hex port + ssh
    ok(exists $by_name{'Сервер tr17'}, 'CP1251 percent-name decoded to "Сервер tr17"');
    is($by_name{'Сервер tr17'}{host}, '10.0.0.1', 'HostName mapped');
    is($by_name{'Сервер tr17'}{port}, 22, 'hex dword 0x16 -> 22');
    is($by_name{'Сервер tr17'}{method}, 'SSH', 'ssh -> SSH');
    is($by_name{'Сервер tr17'}{user}, 'admin', 'UserName mapped');
    ok(!exists $by_name{'Сервер tr17'}{proxy}, 'records carry no proxy key (BUG-1)');

    # custom hex port; proxy fields ignored (BUG-1)
    is($by_name{'proxy-box'}{port}, 443, 'hex dword 0x1bb -> 443');
    ok(!exists $by_name{'proxy-box'}{proxy},
        'ProxyHost/ProxyPort/ProxyUsername never reach the record');

    # telnet
    is($by_name{telny}{method}, 'Telnet', 'telnet -> Telnet');
    is($by_name{telny}{port}, 23, 'telnet port 0x17 -> 23');

    # skipped reasons present as coded entries, secret value absent
    is_deeply(wcodes($r),
        [ 'putty_unsupported_protocol', 'putty_no_hostname' ],
        'skip reasons coded (rlogin unsupported, empty host)');
    is_deeply(wfind($r, 'putty_unsupported_protocol')->{args},
        [ 'rloginny', 'rlogin' ], 'rlogin skip carries name and proto');
    is_deeply(wfind($r, 'putty_no_hostname')->{args},
        [ 'nohost' ], 'empty-host skip carries the session name');
    unlike(wflat($r), qr/p\@ss/, 'ProxyPassword value never appears in warnings');
    ok(!exists $by_name{'Default Settings'}, 'Default Settings not imported');
    ok(!exists $by_name{rloginny}, 'rlogin not imported');
    ok(!exists $by_name{nohost}, 'empty-host session not imported');
};

subtest 'parse_putty_reg: proxy settings are never imported (BUG-1)' => sub {
    # The include_proxy_pass option is gone; even if a caller still passes
    # it, the parser must not produce proxy artifacts - the owner's ncat
    # failure came from exactly those.  mini_putty.reg carries
    # ProxyHost/ProxyPort/ProxyUsername/ProxyPassword on 'proxy-box'.
    my $r = parse_putty_reg("$FIX/mini_putty.reg", include_proxy_pass => 1);
    my %by_name = map { $_->{name} => $_ } @{ $r->{sessions} };
    ok(!exists $by_name{'proxy-box'}{proxy}, 'no proxy key even with include_proxy_pass passed');
    is($r->{secrets_skipped}, 0, 'ProxyPassword is not counted');
    unlike(wflat($r), qr/proxy\.corp|puser|p\@ss/, 'no proxy value leaks into the summary');
};

subtest 'parse_putty_reg: UTF-16LE BOM file' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $reg_text = join("\n",
        'Windows Registry Editor Version 5.00',
        '',
        '[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\%D1%E5%F0%E2%E5%F0]',
        '"HostName"="10.9.9.9"',
        '"Protocol"="ssh"',
        '"PortNumber"=dword:00000016',
        '"UserName"="u1"',
        '') . "\n";
    my $bytes = "\xFF\xFE" . encode('UTF-16LE', $reg_text);
    my $path = "$dir/utf16.reg";
    open my $fh, '>:raw', $path or die "cannot write $path: $!";
    print {$fh} $bytes;
    close $fh;

    my $r = parse_putty_reg($path);
    is(scalar @{ $r->{sessions} }, 1, 'UTF-16LE .reg parsed');
    my $s = $r->{sessions}[0];
    is($s->{name}, 'Сервер', 'percent-name decoded through UTF-16 path');
    is($s->{host}, '10.9.9.9', 'HostName read from UTF-16 file');
    is($s->{port}, 22, 'port read from UTF-16 file');
};

subtest 'parse_putty_reg: unreadable file is reported, not fatal' => sub {
    my $r = parse_putty_reg("$FIX/does_not_exist.reg");
    is(ref $r, 'HASH', 'still returns a summary');
    is(scalar @{ $r->{sessions} }, 0, 'no sessions');
    my $w = wfind($r, 'cannot_read');
    ok($w, 'read failure warned as a cannot_read code');
    is($w->{args}[0], "$FIX/does_not_exist.reg", 'warning carries the failed path');
    ok(defined $w->{args}[1] && length $w->{args}[1], 'warning carries the error text');
};

###############################################################################
# parse_superputty_xml
###############################################################################

subtest 'parse_superputty_xml: folders, entities, protocols' => sub {
    my $r = parse_superputty_xml("$FIX/mini_superputty.xml");
    ok(exists $r->{$_}, "summary has key '$_'") for qw(sessions skipped secrets_skipped warnings);
    is($r->{skipped}, 2, 'nohost + badproto skipped');
    is($r->{secrets_skipped}, 0, 'SuperPutty carries no passwords');

    my %by_name = map { $_->{name} => $_ } @{ $r->{sessions} };
    is(scalar @{ $r->{sessions} }, 5, 'five sessions kept');

    is_deeply($by_name{host1}{folder_path}, ['FolderA'], 'single-level folder');
    is($by_name{host1}{port}, 22, 'port 22');
    is($by_name{host1}{user}, 'user1', 'username');

    is_deeply($by_name{host2}{folder_path}, ['FolderA', 'Sub'], 'nested folder path');
    is($by_name{host2}{port}, 2222, 'custom port kept');

    is($by_name{'rdp-box'}{method}, 'RDP (xfreerdp)', 'RDP -> RDP (xfreerdp)');
    is($by_name{'rdp-box'}{port}, 3389, 'RDP port');

    is_deeply($by_name{'root-session'}{folder_path}, [], 'SessionId without slash -> root');

    is($by_name{'weird & name'}{host}, '10.4.0.1', 'XML entity decoded in SessionName');
    ok(!exists $by_name{nohost}, 'empty-host skipped');
    ok(!exists $by_name{badproto}, 'unknown proto skipped');

    is_deeply(wcodes($r),
        [ 'superputty_empty_host', 'superputty_unsupported_proto' ],
        'skip reasons coded (empty host, bad proto)');
    is_deeply(wfind($r, 'superputty_empty_host')->{args},
        [ 'nohost' ], 'empty-host warning carries the session name');
    is_deeply(wfind($r, 'superputty_unsupported_proto')->{args},
        [ 'badproto', 'XYZ' ], 'bad-proto warning carries name and proto');
};

subtest 'parse_superputty_xml: unreadable file is reported, not fatal' => sub {
    my $r = parse_superputty_xml("$FIX/does_not_exist.xml");
    is(scalar @{ $r->{sessions} }, 0, 'no sessions');
    my $w = wfind($r, 'cannot_read');
    ok($w, 'read failure warned as a cannot_read code');
    is($w->{args}[0], "$FIX/does_not_exist.xml", 'warning carries the failed path');
    ok(defined $w->{args}[1] && length $w->{args}[1], 'warning carries the error text');
};

###############################################################################
# parse_remmina
###############################################################################

subtest 'parse_remmina: directory, groups, defaults, password skipped' => sub {
    my $r = parse_remmina("$FIX/mini_remmina");
    ok(exists $r->{$_}, "summary has key '$_'") for qw(sessions skipped secrets_skipped warnings);
    is($r->{skipped}, 1, 'noserver skipped');
    is($r->{secrets_skipped}, 2, 'two opaque passwords counted, none imported');

    my %by_name = map { $_->{name} => $_ } @{ $r->{sessions} };
    is(scalar @{ $r->{sessions} }, 3, 'three sessions kept');

    is_deeply($by_name{nginx}{folder_path}, ['Ural'], 'group= -> folder');
    is($by_name{nginx}{port}, 22, 'SSH default port 22');
    is($by_name{nginx}{method}, 'SSH', 'protocol SSH');
    ok(!exists $by_name{nginx}{pass}, 'password never lands in the record');

    is($by_name{'has-preprod'}{method}, 'RDP (xfreerdp)', 'protocol RDP -> xfreerdp');
    is($by_name{'has-preprod'}{port}, 3389, 'RDP default port 3389');
    is_deeply($by_name{'has-preprod'}{folder_path}, ['SZ'], 'group SZ');

    is_deeply($by_name{orphan}{folder_path}, [], 'empty group= -> root');

    is_deeply(wcodes($r), [ 'remmina_no_server' ], 'no-server skip coded');
    is_deeply(wfind($r, 'remmina_no_server')->{args},
        [ "$FIX/mini_remmina/noserver.remmina" ], 'no-server warning carries the file path');
};

subtest 'parse_remmina: single file path' => sub {
    my $r = parse_remmina("$FIX/mini_remmina/ural_ssh_nginx.remmina");
    is(scalar @{ $r->{sessions} }, 1, 'single file parsed');
    is($r->{sessions}[0]{name}, 'nginx', 'name from key');
};

subtest 'parse_remmina: missing path reported, not fatal' => sub {
    my $r = parse_remmina("$FIX/does_not_exist");
    is(scalar @{ $r->{sessions} }, 0, 'no sessions');
    is_deeply(wcodes($r), [ 'path_not_found' ], 'missing path coded');
    is_deeply(wfind($r, 'path_not_found')->{args},
        [ "$FIX/does_not_exist" ], 'missing-path warning carries the path');
};

###############################################################################
# resolve_group_name
###############################################################################

subtest 'resolve_group_name: suffixing and per-parent scope' => sub {
    my $cfg = { environments => {} };
    is(resolve_group_name($cfg, '__PAC__ROOT__', 'Imported from Putty'),
        'Imported from Putty', 'free name returned as-is');

    # a child with the same name exists at the root
    $cfg->{environments}{aaa} = { name => 'Imported from Putty', parent => '__PAC__ROOT__' };
    is(resolve_group_name($cfg, '__PAC__ROOT__', 'Imported from Putty'),
        'Imported from Putty (1)', 'collision -> (1)');

    # (1) also taken
    $cfg->{environments}{bbb} = { name => 'Imported from Putty (1)', parent => '__PAC__ROOT__' };
    is(resolve_group_name($cfg, '__PAC__ROOT__', 'Imported from Putty'),
        'Imported from Putty (2)', 'two collisions -> (2)');

    # a same-named child under a DIFFERENT parent does not affect the root
    $cfg->{environments}{ccc} = { name => 'Imported from Putty', parent => 'other-uuid' };
    is(resolve_group_name($cfg, 'another-uuid', 'Imported from Putty'),
        'Imported from Putty', 'per-parent scope: other parent unaffected');

    # missing/undef parent treated as root: ddd holds "X (1)" at the root,
    # so resolving "X (1)" there bumps the suffix on the base name itself.
    $cfg->{environments}{ddd} = { name => 'X (1)' };   # no parent key
    is(resolve_group_name($cfg, '__PAC__ROOT__', 'X (1)'), 'X (1) (1)',
        'record without parent counts as root child');
};

subtest 'resolve_group_name: empty/undef config is safe' => sub {
    is(resolve_group_name({}, '__PAC__ROOT__', 'Name'), 'Name', 'empty config');
    is(resolve_group_name(undef, '__PAC__ROOT__', 'Name'), 'Name', 'undef config');
    is(resolve_group_name({ environments => 'not-a-hash' }, '__PAC__ROOT__', 'Name'),
        'Name', 'non-hash environments');
};

###############################################################################
# Review-fix coverage: escapes, ports, sniffing, CP1251 fallback, size guard
###############################################################################

subtest 'putty reg: embedded \" unescaped, empty HostName skipped' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $reg = join("\n",
        'Windows Registry Editor Version 5.00',
        '',
        '[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\quoted]',
        '"HostName"="10.0.0.2"',
        '"Protocol"="ssh"',
        '"PortNumber"=dword:00000016',
        '"UserName"="a\"b"',
        '',
        '[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\emptyhost]',
        '"HostName"=""',
        '"Protocol"="ssh"',
        '"PortNumber"=dword:00000016',
        '') . "\n";
    my $path = "$dir/quoted.reg";
    write_text($path, $reg);

    my $r = parse_putty_reg($path);
    is(scalar @{ $r->{sessions} }, 1, 'only the quoted session kept');
    is($r->{sessions}[0]{user}, 'a"b', 'embedded \" unescaped to "');
    is($r->{skipped}, 1, 'empty-HostName session skipped');
    is_deeply(wfind($r, 'putty_no_hostname')->{args},
        [ 'emptyhost' ], 'empty HostName warning carries the name');
};

subtest 'ports: zero and out-of-range fall back to protocol default' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $reg = join("\n",
        'Windows Registry Editor Version 5.00',
        '',
        '[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\zero]',
        '"HostName"="10.0.0.3"',
        '"Protocol"="ssh"',
        '"PortNumber"=dword:00000000',
        '',
        '[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\huge]',
        '"HostName"="10.0.0.4"',
        '"Protocol"="telnet"',
        '"PortNumber"=dword:ffffffff',
        '') . "\n";
    my $path = "$dir/ports.reg";
    write_text($path, $reg);

    my $r = parse_putty_reg($path);
    my %by_name = map { $_->{name} => $_ } @{ $r->{sessions} };
    is($by_name{zero}{port}, 22, 'port 0 -> SSH default 22');
    is($by_name{huge}{port}, 23, 'port 0xffffffff -> Telnet default 23');
    my @pw = grep { (ref $_) eq 'HASH' && ($_->{code} // '') eq 'port_invalid_session' }
             @{ $r->{warnings} };
    is(scalar @pw, 2, 'two invalid ports warned');
    is_deeply([ map { "$_" } @{ $pw[0]{args} } ], [ 'zero', '0', '22' ],
        "zero port warned (name, raw port, default)");
    is_deeply([ map { "$_" } @{ $pw[1]{args} } ], [ 'huge', '4294967295', '23' ],
        'huge port warned (name, raw port, default)');
};

subtest 'decode: CP1251 fallback without BOM' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $reg_text = join("\n",
        'Windows Registry Editor Version 5.00',
        '',
        '[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\win]',
        '"HostName"="сервер.example"',
        '"Protocol"="ssh"',
        '"PortNumber"=dword:00000016',
        '') . "\n";
    my $path = "$dir/cp1251.reg";
    open my $fh, '>:raw', $path or die "cannot write $path: $!";
    print {$fh} encode('cp1251', $reg_text);
    close $fh;

    my $r = parse_putty_reg($path);
    is(scalar @{ $r->{sessions} }, 1, 'CP1251 file parsed');
    is($r->{sessions}[0]{host}, 'сервер.example', 'CP1251 bytes decoded via fallback');
};

subtest 'size guard: oversized file refused, counted as skipped' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $path = "$dir/huge.reg";
    open my $fh, '>', $path or die "cannot create $path: $!";
    truncate($fh, IMPORT_MAX_FILE_SIZE + 1) or die "truncate failed: $!";
    close $fh;

    my $r = parse_putty_reg($path);
    is(scalar @{ $r->{sessions} }, 0, 'no sessions');
    is($r->{skipped}, 1, 'oversized file counted as skipped');
    my $w = wfind($r, 'file_too_large');
    ok($w, 'oversized file warned with a code');
    is($w->{args}[0], IMPORT_MAX_FILE_SIZE + 1, 'warning carries the actual size');
    is($w->{args}[1], $path, 'warning carries the path');
};

subtest 'detect_format: content rules for wrong/missing extensions' => sub {
    my $dir = tempdir(CLEANUP => 1);

    write_text("$dir/plain.reg",
        "Windows Registry Editor Version 5.00\n\n[HKEY_LOCAL_MACHINE\\Software\\Foo]\n");
    is(detect_format("$dir/plain.reg"), undef, '.reg without SimonTatham -> undef');

    write_text("$dir/noext",
        "[HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\x]\n\"HostName\"=\"10.0.0.1\"\n");
    is(detect_format("$dir/noext"), 'putty_reg', 'extension-less PuTTY export sniffed');

    write_text("$dir/other.xml", "<?xml version=\"1.0\"?>\n<foo/>\n");
    is(detect_format("$dir/other.xml"), undef, 'non-SuperPutty .xml -> undef');

    write_text("$dir/bad.remmina", "name=x\nserver=y\n");
    is(detect_format("$dir/bad.remmina"), undef, '.remmina without [remmina] -> undef');
};

subtest 'superputty: > inside attribute value does not break the scan' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $xml = qq{<?xml version="1.0" encoding="utf-8"?>\n}
        . qq{<ArrayOfSessionData>\n}
        . qq{  <SessionData SessionId="F/gt" SessionName="a>b" Host="10.7.0.1" Port="22" Proto="SSH" />\n}
        . qq{</ArrayOfSessionData>\n};
    my $path = "$dir/gt.xml";
    write_text($path, $xml);

    my $r = parse_superputty_xml($path);
    is(scalar @{ $r->{sessions} }, 1, 'one session parsed');
    is($r->{sessions}[0]{name}, 'a>b', 'name with > kept');
    is_deeply($r->{sessions}[0]{folder_path}, ['F'], 'folder kept');
};

subtest 'remmina: password values never appear in warnings' => sub {
    my $r = parse_remmina("$FIX/mini_remmina");
    my $warn = wflat($r);
    unlike($warn, qr/L3GQZxxrQyc/, 'first opaque password absent');
    unlike($warn, qr/Di51W\+gcRmw/, 'second opaque password absent');
};

###############################################################################
# OQ-6: coded-warning coverage for the sites the fixtures do not reach
###############################################################################

subtest 'superputty: empty name and SessionId skipped with code' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $xml = qq{<?xml version="1.0" encoding="utf-8"?>\n}
        . qq{<ArrayOfSessionData>\n}
        . qq{  <SessionData SessionId="" SessionName="" Host="10.8.0.1" Port="22" Proto="SSH" />\n}
        . qq{</ArrayOfSessionData>\n};
    my $path = "$dir/empty.xml";
    write_text($path, $xml);

    my $r = parse_superputty_xml($path);
    is(scalar @{ $r->{sessions} }, 0, 'nothing kept');
    is($r->{skipped}, 1, 'entry skipped');
    my $w = wfind($r, 'superputty_empty_name');
    ok($w, 'empty name warned with a code');
    is_deeply($w->{args}, [], 'the nameless warning carries no args');
};

subtest 'putty: missing port falls back with a coded warning' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $reg = join("\n",
        'Windows Registry Editor Version 5.00',
        '',
        '[HKEY_CURRENT_USER\Software\SimonTatham\PuTTY\Sessions\noport]',
        '"HostName"="10.0.0.5"',
        '"Protocol"="ssh"',
        '') . "\n";
    my $path = "$dir/noport.reg";
    write_text($path, $reg);

    my $r = parse_putty_reg($path);
    is(scalar @{ $r->{sessions} }, 1, 'session kept');
    is($r->{sessions}[0]{port}, 22, 'missing port -> SSH default 22');
    my $w = wfind($r, 'port_missing_session');
    ok($w, 'missing port warned with a code');
    is_deeply([ map { "$_" } @{ $w->{args} } ], [ 'noport', '22' ],
        'args: session name and default port');
};

subtest 'remmina: unsupported protocol warned with code' => sub {
    my $dir = tempdir(CLEANUP => 1);
    write_text("$dir/foo.remmina",
        "[remmina]\nname=foo\nserver=10.0.0.8\nprotocol=foo\n");

    my $r = parse_remmina("$dir/foo.remmina");
    is(scalar @{ $r->{sessions} }, 0, 'nothing kept');
    is($r->{skipped}, 1, 'entry skipped');
    my $w = wfind($r, 'remmina_unsupported_protocol');
    ok($w, 'unsupported protocol warned');
    is_deeply($w->{args}, [ "$dir/foo.remmina", 'FOO' ],
        'args: file path and uppercased protocol');
};

subtest 'remmina: invalid and empty ports fall back with coded warnings' => sub {
    my $dir = tempdir(CLEANUP => 1);
    write_text("$dir/badport.remmina",
        "[remmina]\nname=bp\nserver=10.0.0.6\nprotocol=SSH\nport=abc\n");
    write_text("$dir/emptyport.remmina",
        "[remmina]\nname=ep\nserver=10.0.0.7\nprotocol=RDP\nport=\n");

    my $r1 = parse_remmina("$dir/badport.remmina");
    is($r1->{sessions}[0]{port}, 22, 'invalid port -> SSH default');
    my $w1 = wfind($r1, 'port_invalid_remmina');
    ok($w1, 'invalid port warned with a code');
    is_deeply([ map { "$_" } @{ $w1->{args} } ],
        [ "$dir/badport.remmina", 'abc', '22' ], 'args: file, raw port, default');

    my $r2 = parse_remmina("$dir/emptyport.remmina");
    is($r2->{sessions}[0]{port}, 3389, 'empty port -> RDP default');
    my $w2 = wfind($r2, 'port_missing_remmina');
    ok($w2, 'empty port warned with a code');
    is_deeply([ map { "$_" } @{ $w2->{args} } ],
        [ "$dir/emptyport.remmina", '3389' ], 'args: file and default port');
};

subtest '_normalize_port: ctx_kind guards the warning-code family (C15)' => sub {
    # Valid kinds: no die, and a bad port lands in the matching code family.
    my @w1;
    my $p1 = eval { PACImport::_normalize_port('abc', 'SSH', 'session', 'srv', \@w1) };
    ok(defined $p1, "valid ctx_kind 'session' does not die") or diag($@);
    is($p1, 22, 'session: invalid port falls back to the protocol default');
    is($w1[0]{code}, 'port_invalid_session', "kind 'session' -> port_*_session");

    my @w2;
    my $p2 = eval { PACImport::_normalize_port('', 'RDP (xfreerdp)', 'remmina', 'f.remmina', \@w2) };
    ok(defined $p2, "valid ctx_kind 'remmina' does not die") or diag($@);
    is($p2, 3389, 'remmina: missing port falls back to the protocol default');
    is($w2[0]{code}, 'port_missing_remmina', "kind 'remmina' -> port_*_remmina");

    # A typo or undef is a caller bug, not user input: die loudly instead of
    # silently folding it into the session family (which would report
    # "session '%s'" for a file context).
    for my $bad_kind ('sesion', 'Session', 'file', undef) {
        my $label = defined $bad_kind ? "'$bad_kind'" : 'undef';
        my @w;
        ok(!eval { PACImport::_normalize_port('22', 'SSH', $bad_kind, 'x', \@w); 1 },
            "ctx_kind $label dies instead of guessing a code family");
        like($@, qr/ctx_kind must be 'session' or 'remmina'/,
            "ctx_kind $label die message names the contract");
        is(scalar @w, 0, "ctx_kind $label pushed no warnings");
    }
};

subtest 'remmina: unreadable *.remmina entry warned with code' => sub {
    my $dir = tempdir(CLEANUP => 1);
    write_text("$dir/ok.remmina",
        "[remmina]\nname=ok\nserver=10.0.0.9\nprotocol=SSH\n");
    # A dangling symlink passes the size guard (-s is undef) but fails to
    # open: a deterministic unreadable entry without permission tricks
    # (root-safe; the tempdir lives on the Linux filesystem).
    symlink("$dir/does_not_exist.remmina", "$dir/broken.remmina")
        or die "symlink failed: $!";

    my $r = parse_remmina($dir);
    is(scalar @{ $r->{sessions} }, 1, 'readable file kept');
    is($r->{skipped}, 1, 'unreadable entry counted as skipped');
    my $w = wfind($r, 'cannot_read');
    ok($w, 'unreadable entry warned with a code');
    is($w->{args}[0], "$dir/broken.remmina", 'warning carries the entry path');
    ok(defined $w->{args}[1] && length $w->{args}[1], 'warning carries the error text');
};

subtest 'guard: coded warnings never carry secret values (all fixtures)' => sub {
    my $rp = parse_putty_reg("$FIX/mini_putty.reg");
    unlike(wflat($rp), qr/p\@ss/, 'PuTTY ProxyPassword absent from coded args');
    my $rr = parse_remmina("$FIX/mini_remmina");
    unlike(wflat($rr), qr/L3GQZxxrQyc/, 'Remmina password 1 absent from coded args');
    unlike(wflat($rr), qr/Di51W\+gcRmw/, 'Remmina password 2 absent from coded args');
};

###############################################################################
# F7: YAML export classification and import-source planning
###############################################################################

# Fixtures shared by the F7 subtests: a full backup, a partial export, a
# plain config without markers, broken YAML, a YAML array, an unknown file
# and an upper-case SuperPutty copy (B3: detect_format is case-insensitive).
sub write_yaml_fixtures {
    my ($dir) = @_;
    write_text("$dir/full_backup.yml", join("\n",
        '---',
        'environments:',
        '  grp1:',
        '    name: Group One',
        '    _is_group: 1',
        '  con1:',
        '    name: Conn One',
        '  con2:',
        '    name: Conn Two',
        '__PAC__EXPORTED__FULL__: 1',
        '') . "\n");
    # Realistic partial export: children maps uuid => 1 (SCALARS) and the
    # pasted records sit at the TOP LEVEL - the shape utils/asbru_from_
    # superputty.py writes (its lines 222-225) and PACMain::_pasteNodes()
    # reads.  Review 2026-12-29: the first fixture had records inside the
    # children map, which no exporter ever produces.
    write_text("$dir/partial_export.yml", join("\n",
        '---',
        '__PAC__EXPORTED__:',
        '  children:',
        '    grp1: 1',
        '    con1: 1',
        '    con2: 1',
        'grp1:',
        '  name: Exported Group',
        '  _is_group: 1',
        'con1:',
        '  name: Conn One',
        'con2:',
        '  name: Conn Two',
        '') . "\n");
    # Marker without a children hash: the legacy import dies on these.
    write_text("$dir/nocildren.yml", join("\n",
        '---',
        '__PAC__EXPORTED__:',
        '  note: something else',
        '') . "\n");
    write_text("$dir/plain_config.yml", join("\n",
        '---',
        'environments:',
        '  con1:',
        '    name: Conn One',
        '') . "\n");
    # Tab indentation is unconditionally invalid for YAML.pm, so this fixture
    # really exercises the 'not valid YAML' branch.
    write_text("$dir/broken.yml", "a:\n\tb: 1\n");
    write_text("$dir/notamap.yml", "- one\n- two\n");
    write_text("$dir/empty.yml", "");
    write_text("$dir/unknown.txt", "just some text\n");
    write_text("$dir/Sessions.XML", slurp("$FIX/mini_superputty.xml"));
}

subtest 'classify_asbru_export: full backup counted' => sub {
    my $dir = tempdir(CLEANUP => 1);
    write_yaml_fixtures($dir);
    my $r = classify_asbru_export("$dir/full_backup.yml");
    is($r->{kind}, 'full', 'FULL marker -> kind full');
    is($r->{connections}, 2, 'non-group records counted as connections');
    is($r->{groups}, 1, '_is_group record counted as group');
    is($r->{elements}, 3, 'elements = connections + groups');
    is($r->{error}, undef, 'no error for a valid full backup');
};

subtest 'classify_asbru_export: partial export counted' => sub {
    my $dir = tempdir(CLEANUP => 1);
    write_yaml_fixtures($dir);
    my $r = classify_asbru_export("$dir/partial_export.yml");
    is($r->{kind}, 'partial', 'PARTIAL marker -> kind partial');
    is($r->{elements}, 3, 'elements counts the marker children');
    is($r->{connections}, 2, 'top-level records: connections counted');
    is($r->{groups}, 1, 'top-level records: groups counted');
    is($r->{error}, undef, 'no error for a valid partial export');
};

subtest 'classify_asbru_export: invalid inputs never die' => sub {
    my $dir = tempdir(CLEANUP => 1);
    write_yaml_fixtures($dir);

    my $plain = classify_asbru_export("$dir/plain_config.yml");
    is($plain->{kind}, 'invalid', 'plain config without marker -> invalid');
    is($plain->{error}, 'no AsbruX export marker', 'plain config reason');

    my $broken = classify_asbru_export("$dir/broken.yml");
    is($broken->{kind}, 'invalid', 'broken YAML -> invalid');
    is($broken->{error}, 'not valid YAML', 'broken YAML reason');

    my $notamap = classify_asbru_export("$dir/notamap.yml");
    is($notamap->{kind}, 'invalid', 'YAML array (not a mapping) -> invalid');
    is($notamap->{error}, 'no AsbruX export marker', 'array reason');

    my $empty = classify_asbru_export("$dir/empty.yml");
    is($empty->{kind}, 'invalid', 'empty file -> invalid');
    is($empty->{error}, 'no AsbruX export marker', 'empty file reason');

    # Review 2026-12-29: a marker whose value is not a children hash would
    # kill the legacy import; the classifier must refuse it, not accept it.
    my $noc = classify_asbru_export("$dir/nocildren.yml");
    is($noc->{kind}, 'invalid', 'marker without children hash -> invalid');
    is($noc->{error}, 'malformed export marker', 'malformed marker reason');

    my $missing = classify_asbru_export("$dir/nope.yml");
    is($missing->{kind}, 'invalid', 'missing file -> invalid');
    is($missing->{error}, 'file not found', 'missing file reason');

    my $undef = classify_asbru_export(undef);
    is($undef->{kind}, 'invalid', 'undef path -> invalid');
    is($undef->{error}, 'file not found', 'undef path reason');

    # Review 2026-12-29: YAML::LoadFile must never see a huge file - the
    # same cap the parsers apply.  Sparse file, so this stays cheap.
    my $big = "$dir/big.yml";
    open(my $bfh, '>', $big) or die "open failed: $!";
    truncate($bfh, IMPORT_MAX_FILE_SIZE + 1) or die "truncate failed: $!";
    close($bfh);
    my $huge = classify_asbru_export($big);
    is($huge->{kind}, 'invalid', 'oversized file -> invalid');
    is($huge->{error}, 'file too large', 'oversized file reason');
};

subtest 'plan_import_source: AsbruX YAML format' => sub {
    my $dir = tempdir(CLEANUP => 1);
    write_yaml_fixtures($dir);

    my $full = plan_import_source('asbru_yml', "$dir/full_backup.yml");
    ok($full->{ok}, 'full backup accepted');
    is($full->{detected}, 'asbru_yml', 'detected asbru_yml');
    is($full->{kind}, 'full', 'kind full passed through');
    is($full->{class}{kind}, 'full', 'the plan carries the classification for wizard reuse');

    my $part = plan_import_source('asbru_yml', "$dir/partial_export.yml");
    ok($part->{ok}, 'partial export accepted');
    is($part->{kind}, 'partial', 'kind partial passed through');
    is($part->{class}{kind}, 'partial', 'partial classification carried too');

    my $plain = plan_import_source('asbru_yml', "$dir/plain_config.yml");
    ok(!$plain->{ok}, 'plain config refused');
    is($plain->{error}, 'yaml_invalid', 'error yaml_invalid');

    my $dirtarget = plan_import_source('asbru_yml', $dir);
    ok(!$dirtarget->{ok}, 'folder refused for the YAML format');
    is($dirtarget->{error}, 'bad_target_for_format', 'error bad_target_for_format');

    my $reg = plan_import_source('asbru_yml', "$FIX/mini_putty.reg");
    ok(!$reg->{ok}, 'PuTTY .reg refused under the YAML format');
    is($reg->{error}, 'yaml_invalid', 'error yaml_invalid');

    my $missing = plan_import_source('asbru_yml', "$dir/nope.yml");
    ok(!$missing->{ok}, 'missing path refused');
    is($missing->{error}, 'not_found', 'error not_found');
};

subtest 'plan_import_source: external formats, folder-only Remmina, no auto-switch' => sub {
    my $dir = tempdir(CLEANUP => 1);
    write_yaml_fixtures($dir);

    my $putty = plan_import_source('putty_reg', "$FIX/mini_putty.reg");
    ok($putty->{ok}, 'matching .reg accepted');
    is($putty->{detected}, 'putty_reg', 'detected putty_reg');

    my $mismatch = plan_import_source('putty_reg', "$FIX/mini_superputty.xml");
    ok(!$mismatch->{ok}, 'SuperPutty file under PuTTY format refused');
    is($mismatch->{error}, 'format_mismatch', 'error format_mismatch (no auto-switch)');
    is($mismatch->{detected}, 'superputty_xml', 'detected format reported');

    my $upper = plan_import_source('superputty_xml', "$dir/Sessions.XML");
    ok($upper->{ok}, 'upper-case .XML accepted (detect_format is case-insensitive)');
    is($upper->{detected}, 'superputty_xml', 'detected superputty_xml');

    my $yamlfile = plan_import_source('putty_reg', "$dir/full_backup.yml");
    ok(!$yamlfile->{ok}, 'YAML export under an external format refused');
    is($yamlfile->{error}, 'looks_like_yaml', 'error looks_like_yaml');
    is($yamlfile->{detected}, 'asbru_yml', 'looks_like_yaml reports the YAML format');

    my $folder = plan_import_source('remmina_ini', "$FIX/mini_remmina");
    ok($folder->{ok}, 'Remmina folder accepted');
    is($folder->{detected}, 'remmina_ini', 'detected remmina_ini');

    # Empty folder under remmina_ini: detect_format() needs at least one
    # *.remmina to call a folder remmina_ini, so this lands on the
    # not-recognised branch.  Pinned deliberately: the wizard shows its
    # generic 'cannot read' wording rather than a special empty-folder code.
    my $emptydir = "$dir/emptyremmina";
    mkdir($emptydir) or die "mkdir failed: $!";
    my $nofiles = plan_import_source('remmina_ini', $emptydir);
    ok(!$nofiles->{ok}, 'folder without *.remmina refused');
    is($nofiles->{error}, 'not_recognized', 'error not_recognized');

    my $single = plan_import_source('remmina_ini', "$FIX/mini_remmina/ural_ssh_nginx.remmina");
    ok(!$single->{ok}, 'single .remmina file refused (owner decision: folder only)');
    is($single->{error}, 'bad_target_for_format', 'error bad_target_for_format');

    my $puttydir = plan_import_source('putty_reg', $dir);
    ok(!$puttydir->{ok}, 'folder refused for a file format');
    is($puttydir->{error}, 'bad_target_for_format', 'error bad_target_for_format');

    my $unknown = plan_import_source('putty_reg', "$dir/unknown.txt");
    ok(!$unknown->{ok}, 'unrecognised file refused');
    is($unknown->{error}, 'not_recognized', 'error not_recognized');

    my $missing = plan_import_source('putty_reg', "$dir/nope.reg");
    ok(!$missing->{ok}, 'missing path refused');
    is($missing->{error}, 'not_found', 'error not_found');
};

subtest 'plan_import_source: unknown format keys never slip through' => sub {
    my $dir = tempdir(CLEANUP => 1);
    write_yaml_fixtures($dir);

    # Review 2026-12-29: undef/empty/garbage format keys used to return
    # error => undef (empty wizard message) or fall into the external branch.
    for my $bad (undef, '', 'yaml', 'PUTTY_REG') {
        my $r = plan_import_source($bad, "$dir/full_backup.yml");
        ok(!$r->{ok}, 'format ' . (defined $bad && length $bad ? "'$bad'" : 'undef') . ' refused');
        is($r->{error}, 'unknown_format', 'error unknown_format for bad format');
    }

    # Even a missing path must report the format problem, not not_found.
    my $r = plan_import_source('bogus', "$dir/nope.reg");
    is($r->{error}, 'unknown_format', 'unknown format wins over missing path');
};

subtest 'trim_warnings: display cap' => sub {
    my @seven = (1 .. 7);
    my ($shown, $more) = trim_warnings(\@seven, 5);
    is(scalar @$shown, 5, 'five shown with limit 5');
    is($more, 2, 'two counted as overflow');

    ($shown, $more) = trim_warnings(\@seven);
    is(scalar @$shown, 5, 'default limit is 5');
    is($more, 2, 'overflow counted with default limit');

    my @three = (1 .. 3);
    ($shown, $more) = trim_warnings(\@three, 5);
    is_deeply($shown, [1, 2, 3], 'short list returned intact');
    is($more, 0, 'no overflow for a short list');

    ($shown, $more) = trim_warnings([], 5);
    is(scalar @$shown, 0, 'empty list -> empty shown');
    is($more, 0, 'empty list -> no overflow');

    ($shown, $more) = trim_warnings(undef, 5);
    is(scalar @$shown, 0, 'undef list treated as empty');

    # Review 2026-12-29: exact boundary and bad-limit fallbacks.
    my @five = (1 .. 5);
    ($shown, $more) = trim_warnings(\@five, 5);
    is(scalar @$shown, 5, 'exact boundary: all five shown');
    is($more, 0, 'exact boundary: no overflow');

    ($shown, $more) = trim_warnings(\@seven, 0);
    is(scalar @$shown, 5, 'limit 0 falls back to 5');
    is($more, 2, 'limit 0 overflow still counted');

    ($shown, $more) = trim_warnings(\@seven, -1);
    is(scalar @$shown, 5, 'negative limit falls back to 5');

    # Non-numeric and fractional limits must not emit numeric warnings and
    # must not produce fractional overflow counts.
    ($shown, $more) = trim_warnings(\@seven, 'abc');
    is(scalar @$shown, 5, 'string limit falls back to 5');
    is($more, 2, 'string limit overflow counted');

    ($shown, $more) = trim_warnings(\@seven, 2.5);
    is(scalar @$shown, 5, 'fractional limit falls back to 5');
    is($more, 2, 'fractional limit overflow counted');

    ($shown, $more) = trim_warnings('not an array', 5);
    is(scalar @$shown, 0, 'non-array input treated as empty');
    is($more, 0, 'non-array input: no overflow');
};

###############################################################################
# Source guards
###############################################################################

my $import_src = slurp("$RealBin/../../lib/PACImport.pm");

subtest 'guard: PACImport stays headless (no Gtk3)' => sub {
    unlike($import_src, qr/use\s+Gtk3/, 'PACImport does not use Gtk3');
    unlike($import_src, qr/Gtk3::/, 'no Gtk3:: references');
};

subtest 'guard: PACImport stays gettext-free (OQ-6 headless rule)' => sub {
    # OQ-6: warnings are coded entries; the code->msgid mapping and all
    # _t() calls live in the GUI layer (PACUtils::_importWarningText), so
    # the parser module must not import PACUtils or translate anything.
    # The POD is documentation, not code (it legitimately mentions _t()),
    # so =head...=cut blocks and the __END__ tail are stripped first.
    (my $code = $import_src) =~ s{^=[a-zA-Z]\w*\b.*?^=cut\b[^\n]*\n}{}msg;
    $code =~ s{^__END__\b.*\z}{}ms;
    unlike($code, qr/use\s+PACUtils/, 'no PACUtils import');
    unlike($code, qr/\b_t\s*\(/, 'no _t() calls');
    unlike($code, qr/push\s+\@\$?warnings,\s*['"]/,
        'warnings are coded entries, never plain strings');
};

subtest 'guard: PACImport never prints secret values' => sub {
    # The module must not print anything at all (no STDERR/STDOUT leakage of
    # parsed passwords); warnings are returned as data, never printed.
    unlike($import_src, qr/print\s/, 'no print statements');
    unlike($import_src, qr/STDOUT|STDERR/, 'no STDOUT/STDERR handles');
};

subtest 'constant: IMPORT_MAX_FILE_SIZE exported' => sub {
    ok(defined IMPORT_MAX_FILE_SIZE, 'IMPORT_MAX_FILE_SIZE defined');
    is(IMPORT_MAX_FILE_SIZE, 50 * 1024 * 1024, '50 MiB');
};

done_testing();
