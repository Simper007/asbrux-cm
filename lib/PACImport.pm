package PACImport;

###############################################################################
# This file is part of AsbruX Connection Manager
#
# Copyright (C) 2026 Artem Naumov <simper@outlook.com>
#
# AsbruX Connection Manager is free software: you can redistribute it and/or
# modify it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# AsbruX Connection Manager is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License version 3
# along with AsbruX Connection Manager.
# If not, see <http://www.gnu.org/licenses/gpl-3.0.html>.
###############################################################################

# F6: headless import core for foreign session managers.
#
# This module turns the export files of three popular tools into plain
# "raw session" records that the import wizard (PACConfig) converts into
# AsbruX environment records:
#
#   - PuTTY      a Windows .reg registry export of
#                HKCU\Software\SimonTatham\PuTTY\Sessions\<Name>
#   - SuperPutty the Sessions.XML add-in export (flat <SessionData/> list,
#                folders encoded in the SessionId "Folder/Name" prefix)
#   - Remmina    one or more *.remmina INI-style files (folder in the "group="
#                key)
#
# DESIGN RULES (owner decisions 2026-12-28, recorded in TODO.md):
#   * No Gtk3 here - every function is pure and headless-testable.  The GUI
#     wizard lives in PACConfig.pm and only consumes the records below.
#   * Secrets are NEVER imported by default and NEVER logged:
#       - Remmina "password=" is an opaque libsecret artifact, not plaintext;
#         it is counted (secrets_skipped) and dropped (OQ-2).
#       - PuTTY "ProxyPassword" is only carried when the caller explicitly
#         asks for it (include_proxy_pass => 1, the wizard checkbox); by
#         default it is counted and dropped (OQ-5).
#     Warnings are coded entries ({ code, args }, OQ-6 owner decision
#     2026-12-29) so the GUI layer can translate them; args carry
#     session/file names, protocols, raw ports and error text only, never
#     secret values.
#   * Defensive parsing: a malformed entry is skipped with a counter and a
#     warning.  Read errors are converted to warnings inside the summary too:
#     none of these functions ever dies.
#   * No new CPAN dependencies: .reg is parsed as text (never Win32::TieRegistry,
#     which does not exist on Linux), the XML is parsed with a line/attribute
#     regex (no XML::Parser), Remmina is parsed as INI.
#
# Raw record shape returned inside the summaries (all keys always present):
#   {
#     name        => $str,  # display name (already percent/XML decoded)
#     host        => $str,  # ip or hostname, never empty for a kept session
#     port        => $int,  # numeric port
#     method      => $str,  # canonical AsbruX method: 'SSH'|'Telnet'|'RDP (xfreerdp)'
#     user        => $str,  # may be ''
#     proxy       => $href, # undef, or { ip, port, user[, pass] } (PuTTY only)
#     folder_path => \@arr, # arrayref of folder names root..leaf (may be empty)
#   }
#
# Summary shape:
#   {
#     sessions        => \@records,
#     skipped         => $int,  # entries dropped for non-secret reasons
#     secrets_skipped => $int,  # passwords present but deliberately not imported
#     warnings        => \@entries, # coded { code, args } entries for the
#                                   # GUI to translate (no secret values)
#   }
#
# F7 addition (owner decisions 2026-12-29): headless decision helpers for the
# unified import wizard (PACImportWizard) -
#   * classify_asbru_export() recognises AsbruX YAML full backups and partial
#     exports by the same __PAC__EXPORTED__ markers PACMain::__importNodes
#     branches on, and counts connections/groups for the summary page;
#   * plan_import_source() validates a wizard-chosen source against the chosen
#     format: Remmina takes a folder only, and a format/file mismatch is an
#     error - never an automatic format switch;
#   * trim_warnings() caps long parser warning lists for the summary pages.
#
# OQ-6 addition (owner decision 2026-12-29): parser warnings are coded
# ({ code, args }) entries instead of display strings - see the "Warning
# entries" POD section; the GUI translates them in PACUtils::_importWarningText.

use strict;
use warnings;
use utf8;

use Encode qw(decode);
use Exporter 'import';
use Scalar::Util qw(reftype);

our @EXPORT_OK = qw(
    detect_format
    parse_putty_reg
    parse_superputty_xml
    parse_remmina
    resolve_group_name
    place_import
    classify_asbru_export
    plan_import_source
    trim_warnings
    IMPORT_MAX_FILE_SIZE
);
our $VERSION = '1.0';

# Refuse absurdly large inputs (pathological files); 50 MiB is far beyond any
# real export (the largest sample, putty.reg, is ~2 MiB).
use constant IMPORT_MAX_FILE_SIZE => 50 * 1024 * 1024;

# Protocol -> canonical AsbruX method.  Keys that AsbruX has no method for are
# simply absent, which makes the parsers skip them with a warning.
#   PuTTY: ssh/telnet exist in AsbruX; rlogin does not (OQ-6: skip + warn).
#   SuperPutty/Remmina: SSH and RDP; RDP maps to xfreerdp (OQ-3).
my %PUTTY_PROTO = (
    ssh    => 'SSH',
    telnet => 'Telnet',
);
my %RDP_METHOD = (
    ssh => 'SSH',
    rdp => 'RDP (xfreerdp)',
);
my %DEFAULT_PORT = (
    'SSH'             => 22,
    'Telnet'          => 23,
    'RDP (xfreerdp)'  => 3389,
);

###############################################################################
# Public API
###############################################################################

=head1 NAME

PACImport - headless parsers for PuTTY / SuperPutty / Remmina session exports

=head1 DESCRIPTION

Converts foreign session-manager export files into plain raw-session records
that the import wizard (PACConfig) turns into AsbruX environment records.  No
Gtk3, no new dependencies, secrets never imported by default and never logged.

=head2 detect_format($path)

Returns C<'putty_reg'>, C<'superputty_xml'>, C<'remmina_ini'> or C<undef>.
A directory is recognised as C<'remmina_ini'> when it contains C<*.remmina>
files.  Detection is extension-first with a content sanity check.

=cut

sub detect_format {
    my ($path) = @_;
    return undef unless defined $path && length $path;

    if (-d $path) {
        opendir(my $dh, $path) or return undef;
        my @f = grep { /\.remmina$/i } readdir($dh);
        closedir($dh);
        return 'remmina_ini' if @f;
        return undef;
    }
    return undef unless -f $path;

    if ($path =~ /\.reg$/i) {
        my $head = _read_text_head($path, 65536);
        # Require the PuTTY key marker, not just any registry-export header.
        return 'putty_reg' if defined $head && $head =~ /SimonTatham/i;
        return undef;
    }
    if ($path =~ /\.xml$/i) {
        my $head = _read_text_head($path, 65536);
        return 'superputty_xml' if defined $head
            && $head =~ /<ArrayOfSessionData|<SessionData\b/i;
        return undef;
    }
    if ($path =~ /\.remmina$/i) {
        my $head = _read_text_head($path, 8192);
        return 'remmina_ini' if defined $head && $head =~ /\[remmina\]|^protocol=/im;
        return undef;
    }

    # Unknown extension: content sniff, line-anchored so that a file merely
    # mentioning the markers (e.g. this module's own source) is not detected.
    my $head = _read_text_head($path, 65536);
    return undef unless defined $head;
    return 'putty_reg'      if $head =~ /^\[HKEY_CURRENT_USER\\Software\\SimonTatham/im;
    return 'superputty_xml' if $head =~ /^\s*<ArrayOfSessionData\b/im;
    return 'remmina_ini'    if $head =~ /^\[remmina\]/im;
    return undef;
}

=head2 parse_putty_reg($path, %opts)

Parses a PuTTY C<.reg> registry export.  Options: C<include_proxy_pass> (bool,
default 0) carries C<ProxyPassword> into the record's proxy hash only when set.
The C<Default Settings> template session is always skipped.

=cut

sub parse_putty_reg {
    my ($path, %opts) = @_;

    my $too_big = _check_size($path);
    return $too_big if $too_big;

    my $text = eval { _decode_bytes(_read_file_bytes($path)) };
    if (my $err = $@) {
        chomp $err;
        return _summary([], 0, 0, [ _warning('cannot_read', $path, $err) ]);
    }

    # First pass: collect the raw values of every session section.
    my @raw;
    my ($cur, $cur_name, $is_default);
    for my $line (split /\r?\n/, $text) {
        if ($line =~ m{^\[HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\(.+?)\]\s*$}) {
            push @raw, { name => $cur_name, vals => $cur, is_default => $is_default } if $cur;
            $cur_name   = _percent_decode_name($1);
            $is_default = ($cur_name eq 'Default Settings') ? 1 : 0;
            $cur        = {};
            next;
        }
        if ($line =~ /^\s*\[/) {
            # Any other section closes the current session.
            push @raw, { name => $cur_name, vals => $cur, is_default => $is_default } if $cur;
            $cur = undef;
            $cur_name = undef;
            next;
        }
        next unless $cur;
        if    ($line =~ /^"([^"]+)"="(.*)"\s*$/) {
            my ($k, $v) = ($1, $2);   # lexical copies: s/// below clobbers $1
            $v =~ s/\\"/"/g;          # regedit stores embedded quotes as \"
            $cur->{$k} = $v;
        }
        elsif ($line =~ /^"([^"]+)"=dword:([0-9A-Fa-f]+)\s*$/) { $cur->{$1} = hex($2); }
        # hex(...)/hex(7)/multi-line values are irrelevant here and ignored.
    }
    push @raw, { name => $cur_name, vals => $cur, is_default => $is_default } if $cur;

    # Second pass: filter and map.
    my (@sessions, @warnings);
    my ($skipped, $secrets_skipped) = (0, 0);
    for my $r (@raw) {
        my $name = $r->{name};
        my $vals = $r->{vals} || {};
        if ($r->{is_default}) { $skipped++; next; }

        my $host = $vals->{HostName};
        if (!defined $host || $host eq '') {
            $skipped++;
            push @warnings, _warning('putty_no_hostname', $name);
            next;
        }
        my $proto  = lc($vals->{Protocol} // 'ssh');
        my $method = $PUTTY_PROTO{$proto};
        if (!defined $method) {
            $skipped++;
            push @warnings, _warning('putty_unsupported_protocol', $name, $proto);
            next;
        }
        my $port = _normalize_port($vals->{PortNumber}, $method,
            'session', $name, \@warnings);

        my $proxy;
        my $phost = $vals->{ProxyHost};
        if (defined $phost && $phost ne '') {
            my $pp = $vals->{ProxyPort};
            $proxy = {
                ip   => $phost,
                port => ((defined $pp && $pp =~ /^\d+$/) ? $pp : 80),
                user => ($vals->{ProxyUsername} // ''),
            };
            my $ppass = $vals->{ProxyPassword};
            if (defined $ppass && $ppass ne '') {
                if ($opts{include_proxy_pass}) { $proxy->{pass} = $ppass; }
                else                           { $secrets_skipped++; }
            }
        }

        push @sessions, {
            name        => $name,
            host        => $host,
            port        => $port + 0,
            method      => $method,
            user        => ($vals->{UserName} // ''),
            proxy       => $proxy,
            folder_path => [],
        };
    }
    return _summary(\@sessions, $skipped, $secrets_skipped, \@warnings);
}

=head2 parse_superputty_xml($path)

Parses a SuperPutty C<Sessions.XML> export.  Folder structure is recovered from
the C<SessionId> C<"Folder/Name"> prefix (arbitrary depth); a SessionId without
C</> is a root-level session.  C<ExtraArgs> and C<PuttySession> are ignored.

=cut

sub parse_superputty_xml {
    my ($path) = @_;

    my $too_big = _check_size($path);
    return $too_big if $too_big;

    my $text = eval { _decode_bytes(_read_file_bytes($path)) };
    if (my $err = $@) {
        chomp $err;
        return _summary([], 0, 0, [ _warning('cannot_read', $path, $err) ]);
    }

    my (@sessions, @warnings);
    my ($skipped, $secrets_skipped) = (0, 0);

    # <SessionData .../> is self-closing.  The scan is attribute-aware: a '>'
    # inside a quoted attribute value (legal XML - only '<' and '&' must be
    # escaped there) does not end the element.  Non-self-closing
    # <SessionData> tags are not produced by SuperPutty's XmlWriter and are
    # not matched (they would be silently ignored).
    while ($text =~ m{<SessionData\b((?:[^>"]|"[^"]*")*)\s*/>}gs) {
        my $attrs = $1;
        my %a;
        while ($attrs =~ /(\w+)="([^"]*)"/g) { $a{$1} = _xml_decode($2); }

        my $sid  = $a{SessionId}  // '';
        my $name = $a{SessionName};
        $name = '' unless defined $name;

        my (@folder, $base);
        if ($sid =~ m{^(.*)/([^/]+)$}) {
            @folder = grep { length } split m{/}, $1;
            $base   = ($name ne '' ? $name : $2);
        } else {
            $base = ($name ne '' ? $name : $sid);
        }
        if ($base eq '') {
            $skipped++;
            push @warnings, _warning('superputty_empty_name');
            next;
        }

        my $host = $a{Host} // '';
        if ($host eq '') {
            $skipped++;
            push @warnings, _warning('superputty_empty_host', $base);
            next;
        }
        my $proto  = uc($a{Proto} // '');
        my $method = $RDP_METHOD{ lc $proto };
        if (!defined $method) {
            $skipped++;
            push @warnings, _warning('superputty_unsupported_proto', $base, $proto);
            next;
        }
        my $port = _normalize_port($a{Port}, $method,
            'session', $base, \@warnings);

        push @sessions, {
            name        => $base,
            host        => $host,
            port        => $port + 0,
            method      => $method,
            user        => ($a{Username} // ''),
            proxy       => undef,
            folder_path => \@folder,
        };
    }
    return _summary(\@sessions, $skipped, $secrets_skipped, \@warnings);
}

=head2 parse_remmina($path)

Parses Remmina C<*.remmina> file(s).  C<$path> may be a single file or a
directory (every C<*.remmina> inside is imported).  The folder comes from the
C<group=> key (a single top-level folder); the port falls back to the protocol
default (Remmina exports do not carry one).  C<password=> is an opaque
libsecret artifact and is never imported - it is only counted.

=cut

sub parse_remmina {
    my ($path) = @_;

    my @files;
    if (-d $path) {
        opendir(my $dh, $path)
            or return _summary([], 0, 0, [ _warning('dir_open_failed', $path, "$!") ]);
        my @f = sort grep { /\.remmina$/i } readdir($dh);
        closedir($dh);
        @files = map { "$path/$_" } @f;
    } elsif (-f $path) {
        @files = ($path);
    } else {
        return _summary([], 0, 0, [ _warning('path_not_found', $path) ]);
    }

    my (@sessions, @warnings);
    my ($skipped, $secrets_skipped) = (0, 0);

    for my $file (@files) {
        my $too_big = _check_size($file);
        if ($too_big) {
            push @warnings, @{ $too_big->{warnings} };
            $skipped++;
            next;
        }
        my $text = eval { _decode_bytes(_read_file_bytes($file)) };
        if (my $err = $@) {
            chomp $err;
            $skipped++;
            push @warnings, _warning('cannot_read', $file, $err);
            next;
        }

        my %kv;
        my $section = '_none_';
        for my $line (split /\r?\n/, $text) {
            $line =~ s/^\s+//;
            $line =~ s/\s+$//;
            next if $line eq '' || $line =~ /^[#;]/;
            if ($line =~ /^\[(.+?)\]\s*$/) { $section = lc $1; next; }
            next unless $section eq '_none_' || $section eq 'remmina';
            if ($line =~ /^([^=]+?)=(.*)$/) { $kv{$1} = $2; }
        }

        my $server = $kv{server};
        $server = '' unless defined $server;
        if ($server eq '') {
            $skipped++;
            push @warnings, _warning('remmina_no_server', $file);
            next;
        }
        my $proto  = uc($kv{protocol} // '');
        my $method = $RDP_METHOD{ lc $proto };
        if (!defined $method) {
            $skipped++;
            push @warnings, _warning('remmina_unsupported_protocol', $file, $proto);
            next;
        }

        my $name = $kv{name};
        $name = '' unless defined $name;
        if ($name eq '') {
            # Fallback: the basename without extension (Remmina names files
            # "<group>_<protocol>_<name>_<server>"; the name key is normally set).
            (my $base = $file) =~ s{.*/}{};
            $base =~ s/\.remmina$//i;
            $name = $base;
        }

        # Remmina exports do not carry a port at all: a missing key is normal
        # and silently defaults, a present-but-invalid one is warned about.
        my $port = exists $kv{port}
            ? _normalize_port($kv{port}, $method, 'remmina', $file, \@warnings)
            : ($DEFAULT_PORT{$method} // 22);

        my $group = $kv{group};
        $group = '' unless defined $group;
        my @folder = ($group ne '' ? ($group) : ());

        if (defined $kv{password} && $kv{password} ne '') { $secrets_skipped++; }

        push @sessions, {
            name        => $name,
            host        => $server,
            port        => $port + 0,
            method      => $method,
            user        => ($kv{username} // ''),
            proxy       => undef,
            folder_path => \@folder,
        };
    }
    return _summary(\@sessions, $skipped, $secrets_skipped, \@warnings);
}

=head2 resolve_group_name($cfg, $parent_uuid, $base_name)

Returns a sibling-unique name under C<$parent_uuid> inside the configuration
C<$cfg>: C<$base_name> when free, otherwise C<<"$base_name (1)">, C<<" (2)">, ...
Collisions are checked among the children of the same parent only (never across
the whole tree).  Used for the import container group and, with the same rule,
for imported connection names.

=cut

sub resolve_group_name {
    my ($cfg, $parent_uuid, $base_name) = @_;
    $base_name = '' unless defined $base_name;
    $parent_uuid = '__PAC__ROOT__' unless defined $parent_uuid;

    # reftype() so blessed references are handled like plain hashes too.
    my $envs = ((reftype($cfg) // '') eq 'HASH') ? $cfg->{'environments'} : undef;
    $envs = {} unless (reftype($envs) // '') eq 'HASH';

    my %taken;
    for my $uuid (keys %$envs) {
        my $e = $envs->{$uuid};
        next unless (reftype($e) // '') eq 'HASH';
        my $p = defined $e->{'parent'} ? $e->{'parent'} : '__PAC__ROOT__';
        next unless $p eq $parent_uuid;
        $taken{ defined $e->{'name'} ? $e->{'name'} : '' } = 1;
    }
    return $base_name unless $taken{$base_name};
    my $n = 1;
    while ($taken{ "$base_name ($n)" }) { $n++; }
    return "$base_name ($n)";
}

=head2 place_import($cfg, $sessions, $parent_uuid, $base_name, %opts)

Applies a parsed session list to the configuration: creates the container
group (sibling-unique name from C<$base_name>), one group per folder-path
level below it, and one connection record per session - all written
directly into C<$cfg>.  Gtk-free and headless-testable (C14): no tree
update, no icons, no sanity pass, no dialogs - the caller owns the widget
side and the batch normalization.

Placement rules (behaviour pinned by t/lib/test_import_placement.pl):
  - folder chains are cached by joined prefix (root..level), so records
    sharing a folder land in the SAME group at the right level and each
    folder level is created exactly once (shared folders are the norm in
    SuperPutty/Remmina exports);
  - group and connection names are sibling-unique through
    resolve_group_name (records added so far in this batch count as taken);
  - record key layout matches the hand-made ones (groupAddBtn/connAddBtn +
    the _cfgSanityCheck defaults): groups carry _is_group/name/uuid/
    description/parent/screenshots/children, connections carry
    _is_group=0/name/title/parent/description/method/ip/port/user/pass=''
    /screenshots plus the flat proxy keys (PuTTY) or use proxy=0;
  - secrets are never imported: pass stays empty; a proxy password stays
    plaintext like a hand-typed one (OQ-5), never logged.

C<%opts> (all optional):
  uuid_gen        object with create_str() (default: lazily required
                  Data::UUID - headless callers can inject a stub)
  group_text      coderef C<< $name -> string >> building the group
                  description (default: untranslated "Connection group
                  '<name>'" - PACConfig passes the _t() literal so
                  xgettext still extracts it)
  connection_text coderef C<< $name -> string >> building the connection
                  description (default: untranslated "Connection with
                  '<name>'")

Returns C<< { container_uuid, container_name, added, nodes } >>:
C<added> counts the connection records; C<nodes> is the creation-ordered
placement list C<< { uuid, parent, kind, name, method } >> (kind is
'group' or 'connection', the container is the first node) for the caller
to add to the tree - groups with the group icon, connections with their
method icon.  Every node's parent was created before it, so adding the
nodes in list order never references a missing tree node.

=cut

sub place_import {
    my ($cfg, $sessions, $parent_uuid, $base_name, %opts) = @_;
    die 'place_import: a cfg hashref is required'
        unless (reftype($cfg) // '') eq 'HASH';
    die 'place_import: sessions must be an arrayref'
        unless (reftype($sessions) // '') eq 'ARRAY';
    $parent_uuid = '__PAC__ROOT__' unless defined $parent_uuid && length $parent_uuid;
    $base_name = '' unless defined $base_name;

    my $uuid_gen = $opts{'uuid_gen'};
    if (!defined $uuid_gen) {
        require Data::UUID;    # lazy: keeps the module loadable without it
        $uuid_gen = Data::UUID->new();
    }
    my $group_text = $opts{'group_text'};
    $group_text = sub { sprintf("Connection group '%s'", $_[0]) } unless defined $group_text;
    my $connection_text = $opts{'connection_text'};
    $connection_text = sub { sprintf("Connection with '%s'", $_[0]) } unless defined $connection_text;

    my $envs = $cfg->{'environments'};
    $envs = $cfg->{'environments'} = {} unless (reftype($envs) // '') eq 'HASH';

    my @nodes;
    my $added = 0;

    # One place writes every group record (container and folder levels):
    # the same keys _addImportGroup used to write, minus the tree side.
    my $new_group = sub {
        my ($uuid, $parent, $name) = @_;
        $envs->{$uuid}{'_is_group'} = 1;
        $envs->{$uuid}{'name'} = $name;
        $envs->{$uuid}{'uuid'} = $uuid;
        $envs->{$uuid}{'description'} = $group_text->($name);
        $envs->{$uuid}{'parent'} = $parent;
        $envs->{$uuid}{'screenshots'} = [];
        $envs->{$uuid}{'children'} = {};
        # Parent's child list (same shape as groupAddBtn/connAddBtn); at the
        # root this autovivifies environments{__PAC__ROOT__}{children} exactly
        # like the pre-C14 code did.
        $envs->{$parent}{'children'}{$uuid} = 1;
        push @nodes, { uuid => $uuid, parent => $parent, kind => 'group', name => $name };
    };

    # --- container group ------------------------------------------------------
    my $container_name = resolve_group_name($cfg, $parent_uuid, $base_name);
    my $container_uuid = lc($uuid_gen->create_str());
    $new_group->($container_uuid, $parent_uuid, $container_name);

    # --- sessions -------------------------------------------------------------
    my %folder_groups;   # joined folder path (root..level) -> group uuid
    for my $rec (@$sessions) {
        my $parent = $container_uuid;

        # Folder chain: one group per level, created on demand and reused.
        # Keys are added incrementally (root..level), so a cache hit implies
        # every shorter prefix is cached too - re-parent from the cache, or
        # records sharing a folder chain would land at the wrong level.
        my @folders = @{ $rec->{'folder_path'} // [] };
        for (my $i = 0; $i < @folders; ++$i) {
            my $key = join("\x{0}", @folders[0 .. $i]);
            if (defined $folder_groups{$key}) {
                $parent = $folder_groups{$key};
                next;
            }
            my $fname = resolve_group_name($cfg, $parent, $folders[$i]);
            my $fuuid = lc($uuid_gen->create_str());
            $new_group->($fuuid, $parent, $fname);
            $folder_groups{$key} = $fuuid;
            $parent = $fuuid;
        }

        # Connection: name unique among the final parent's children
        # (resolve_group_name sees the records added so far in this batch too).
        my $cname = resolve_group_name($cfg, $parent, $rec->{'name'});
        my $cuuid = lc($uuid_gen->create_str());
        my $method = $rec->{'method'};

        # Same key layout as connAddBtn + the _cfgSanityCheck defaults.
        $envs->{$cuuid}{'_is_group'} = 0;
        $envs->{$cuuid}{'name'} = $cname;
        $envs->{$cuuid}{'title'} = $cname;   # F2: name == title
        $envs->{$cuuid}{'parent'} = $parent;
        $envs->{$cuuid}{'description'} = $connection_text->($cname);
        $envs->{$cuuid}{'method'} = $method;
        $envs->{$cuuid}{'ip'} = $rec->{'host'} // '';
        $envs->{$cuuid}{'port'} = $rec->{'port'};
        $envs->{$cuuid}{'user'} = $rec->{'user'} // '';
        $envs->{$cuuid}{'pass'} = '';          # secrets are never imported
        $envs->{$cuuid}{'screenshots'} = [];

        # Proxy (PuTTY only): flat keys as consumed by asbru_conn.  Note:
        # 'proxy pass' is NOT in the PACCryptStore secret inventory - an
        # imported proxy password stays plaintext like any other hand-typed
        # one until the save-time cipher pass (accepted, OQ-5).
        my $proxy = $rec->{'proxy'};
        if ((reftype($proxy) // '') eq 'HASH') {
            $envs->{$cuuid}{'use proxy'} = 1;
            $envs->{$cuuid}{'proxy ip'} = $proxy->{'ip'} // '';
            $envs->{$cuuid}{'proxy port'} = $proxy->{'port'} // '';
            $envs->{$cuuid}{'proxy user'} = $proxy->{'user'} // '';
            $envs->{$cuuid}{'proxy pass'} = $proxy->{'pass'} // '';
        } else {
            $envs->{$cuuid}{'use proxy'} = 0;
        }

        $envs->{$parent}{'children'}{$cuuid} = 1;
        push @nodes, {
            uuid => $cuuid, parent => $parent, kind => 'connection',
            name => $cname, method => $method,
        };
        $added++;
    }

    return {
        container_uuid => $container_uuid,
        container_name => $container_name,
        added          => $added,
        nodes          => \@nodes,
    };
}

=head2 classify_asbru_export($path)

Inspects an AsbruX YAML export/backup and classifies it the same way the
legacy full-config import (PACMain::__importNodes) branches on:

    {
      kind        => 'full'|'partial'|'invalid',
      elements    => $int,          # full: connections+groups; partial: children
      connections => $int,
      groups      => $int,
      error       => $str|undef,    # short reason, always set when invalid
    }

'full'    - the C<__PAC__EXPORTED__FULL__> marker is defined: the file is a
            whole-configuration backup (written by the PACConfig exporter);
            C<connections>/C<groups> count the C<environments> records (a
            record is a group when C<_is_group> is truthy).
'partial' - the C<__PAC__EXPORTED__> marker is a hash with a C<children>
            hash: selected nodes only.  C<elements> counts the children (the
            entries the legacy import pastes under the target group); the
            pasted records themselves live at the TOP LEVEL of the document
            (children maps uuid => 1, the shape utils/asbru_from_superputty.py
            writes and PACMain::_pasteNodes reads), so C<connections>/C<groups>
            are counted from those top-level records.  A marker without a
            children hash is refused as 'invalid' - the legacy import dies on
            such a file.
'invalid' - plain configuration, broken YAML, unreadable/missing/oversized
            file, or any other content; C<error> always carries a short
            reason.

Loads the file with YAML::LoadFile (the loader the legacy import uses, same
trust model).  Never dies and never prints: every failure becomes kind
'invalid'.  The marker position in the file is irrelevant (YAML::Dump emits
keys in arbitrary order), so the whole file is loaded, not a fixed head -
but files over IMPORT_MAX_FILE_SIZE are refused before loading.

=cut

sub classify_asbru_export {
    my ($path) = @_;
    my %res = (
        kind        => 'invalid',
        elements    => 0,
        connections => 0,
        groups      => 0,
        error       => undef,
    );
    unless (defined $path && length $path && -f $path) {
        $res{error} = 'file not found';
        return \%res;
    }

    # Same size cap as the parsers: YAML::LoadFile is slow and memory-hungry,
    # and this classifier also runs on arbitrary unrecognised files picked
    # under an external format (the plan_import_source fallback).
    my $size = -s $path;
    if (defined $size && $size > IMPORT_MAX_FILE_SIZE) {
        $res{error} = 'file too large';
        return \%res;
    }

    # NOTE: same loader and trust model as the legacy import (PACMain hands
    # user-picked files to YAML::LoadFile too); YAML's code-loading tags are
    # off by default, so this adds no new input class over the legacy path.
    my $data = eval {
        require YAML;
        YAML::LoadFile($path);
    };
    if ($@) {
        # Keep the reason short and content-free: YAML error strings can quote
        # the file and span many lines; the wizard shows its own wording.
        $res{error} = 'not valid YAML';
        return \%res;
    }
    if ((reftype($data) // '') ne 'HASH') {
        $res{error} = 'no AsbruX export marker';
        return \%res;
    }

    # Same test as the legacy FULL branch: defined() is enough, the exporter
    # writes 1 but any defined value marks a full backup.
    if (defined $data->{'__PAC__EXPORTED__FULL__'}) {
        $res{kind} = 'full';
        my $envs = $data->{'environments'};
        if ((reftype($envs) // '') eq 'HASH') {
            for my $uuid (keys %$envs) {
                my $e = $envs->{$uuid};
                next unless (reftype($e) // '') eq 'HASH';
                if ($e->{'_is_group'}) { $res{groups}++ } else { $res{connections}++ }
            }
        }
        $res{elements} = $res{connections} + $res{groups};
        return \%res;
    }

    # Partial export.  The pasted records themselves live at the TOP LEVEL of
    # the document and the marker's children map uuid => 1 (the shape
    # utils/asbru_from_superputty.py writes and _pasteNodes() reads), so the
    # group/connection counts come from the top-level records, not from the
    # children values.
    if ((reftype($data->{'__PAC__EXPORTED__'}) // '') eq 'HASH') {
        my $children = $data->{'__PAC__EXPORTED__'}{'children'};
        unless ((reftype($children) // '') eq 'HASH') {
            # The legacy import dies on such a file (keys %{...{children}});
            # refuse it instead of accepting an import that pastes nothing.
            $res{error} = 'malformed export marker';
            return \%res;
        }
        $res{kind}     = 'partial';
        $res{elements} = scalar keys %$children;
        for my $uuid (keys %$children) {
            my $rec = $data->{$uuid};
            next unless (reftype($rec) // '') eq 'HASH';
            if ($rec->{'_is_group'}) { $res{groups}++ } else { $res{connections}++ }
        }
        return \%res;
    }

    $res{error} = 'no AsbruX export marker';
    return \%res;
}

=head2 plan_import_source($format, $path)

Step-2 decision helper of the import wizard: validates a user-chosen source
against the chosen import format, headlessly.  C<$format> is one of
C<asbru_yml>, C<putty_reg>, C<superputty_xml>, C<remmina_ini>:

    {
      ok       => 0|1,
      detected => 'asbru_yml'|'putty_reg'|'superputty_xml'|'remmina_ini'|undef,
      kind     => 'full'|'partial'|undef,   # successful AsbruX YAML only
      class    => {...},                    # full classify_asbru_export()
                                            # result, successful AsbruX YAML
                                            # only - lets the wizard summary
                                            # reuse it (no duplicate classify
                                            # within that step)
      error    => undef|<code>,
    }

Error codes (the wizard maps each to a translated message):

    unknown_format        C<$format> is missing or not one of the four known
                          format keys - never let an empty message reach the UI
    not_found             the path does not exist
    bad_target_for_format wrong kind of target: a folder for a file format,
                          or a single file for C<remmina_ini> - owner decision
                          2026-12-29: the Remmina import always takes a folder
                          and scans its C<*.remmina> files (bug B2)
    yaml_invalid          C<asbru_yml> chosen but the file is not a valid
                          AsbruX export (C<classify_asbru_export> kind invalid)
    looks_like_yaml       an external format was chosen but the file is an
                          AsbruX YAML export (C<detected> is 'asbru_yml'); the
                          wizard points at the YAML format instead of
                          switching automatically (owner decision 2026-12-29:
                          never auto-switch formats)
    format_mismatch       the file was detected as a DIFFERENT external format
                          (C<detected> carries it); again no auto-switch
    not_recognized        the file matches no known format

=cut

sub plan_import_source {
    my ($format, $path) = @_;
    my %res = ( ok => 0, detected => undef, kind => undef, error => undef );

    # Whitelist first: an unknown or empty format key must never fall through
    # into the external-format branch and surface a misleading error code.
    unless (defined $format && $format =~ /\A(?:asbru_yml|putty_reg|superputty_xml|remmina_ini)\z/) {
        $res{error} = 'unknown_format';
        return \%res;
    }

    unless (defined $path && length $path && -e $path) {
        $res{error} = 'not_found';
        return \%res;
    }

    if ($format eq 'asbru_yml') {
        if (-d $path) {
            $res{error} = 'bad_target_for_format';
            return \%res;
        }
        my $class = classify_asbru_export($path);
        if ($class->{kind} eq 'invalid') {
            $res{error} = 'yaml_invalid';
            return \%res;
        }
        $res{ok}       = 1;
        $res{detected} = 'asbru_yml';
        $res{kind}     = $class->{kind};
        # The wizard's summary step reuses this classification instead of
        # running classify_asbru_export() again over the same (possibly
        # large) backup file within that step.
        $res{class}    = $class;
        return \%res;
    }

    # External formats.  Remmina is folder-only (owner decision 2026-12-29):
    # a single .remmina file is refused with the same code as a folder given
    # to a file format - the wizard explains the folder requirement itself.
    if ($format eq 'remmina_ini') {
        unless (-d $path) {
            $res{error} = 'bad_target_for_format';
            return \%res;
        }
    } elsif (-d $path) {
        $res{error} = 'bad_target_for_format';
        return \%res;
    }

    my $detected = detect_format($path);
    if (!defined $detected) {
        # A YAML export picked under an external format: point at the YAML
        # format, never switch automatically.
        my $class = classify_asbru_export($path);
        if ($class->{kind} ne 'invalid') {
            $res{error}    = 'looks_like_yaml';
            $res{detected} = 'asbru_yml';
        } else {
            $res{error} = 'not_recognized';
        }
        return \%res;
    }
    if ($detected ne $format) {
        $res{error}    = 'format_mismatch';
        $res{detected} = $detected;
        return \%res;
    }

    $res{ok}       = 1;
    $res{detected} = $detected;
    return \%res;
}

=head2 trim_warnings(\@warnings, $limit)

Pure display helper shared by the import wizard pages: returns
C<(\@shown, $more)> where C<\@shown> holds at most C<$limit> entries
(default 5; anything that is not a positive integer - undef, a string, a
fraction, zero or a negative value - falls back to 5) and C<$more> is
the number of entries that did not fit.  The display layer translates each
entry (C<PACUtils::_importWarningText>) and escapes it with C<__()>; this
helper is element-type agnostic.  Never emits warnings itself: the limit
check keeps non-numeric values out of numeric comparisons.

=cut

=head2 Warning entries

Parser warnings are B<coded entries>, not display strings (OQ-6, owner
decision 2026-12-29): every element of C<warnings> is
C<< { code => '<code>', args => [ ... ] } >>.  The display layer
(C<PACUtils::_importWarningText>) maps each code to a translated C<_t()>
message and formats C<args> into it; plain strings remain accepted as a
fallback for defensive producers.  This module never translates and never
formats for display - the C<args> order matches the C<%s> placeholder order
of the mapped msgid.

Codes produced by the parsers (args in msgid-placeholder order):

    cannot_read                     path, error text
    dir_open_failed                 directory path, error text
    path_not_found                  path
    file_too_large                  size in bytes, path
    putty_no_hostname               session name
    putty_unsupported_protocol      session name, protocol
    superputty_empty_name           (no args)
    superputty_empty_host           session name
    superputty_unsupported_proto    session name, protocol
    remmina_no_server               file path
    remmina_unsupported_protocol    file path, protocol
    port_missing_session            session name, default port
    port_invalid_session            session name, raw port, default port
    port_missing_remmina            file path, default port
    port_invalid_remmina            file path, raw port, default port

C<args> carry session/file names, protocols, raw ports, sizes and error
text only - never secret values (see the secret rules in the module header).

=cut

sub trim_warnings {
    my ($warnings, $limit) = @_;
    $warnings = [] unless (reftype($warnings) // '') eq 'ARRAY';
    $limit = 5 unless defined $limit && $limit =~ /\A[0-9]+\z/ && $limit > 0;
    my $total = scalar @$warnings;
    return ([], 0) if $total == 0;
    return ([@$warnings[0 .. $limit - 1]], $total - $limit) if $total > $limit;
    return ([@$warnings], 0);
}

###############################################################################
# Private helpers
###############################################################################

# OQ-6 (owner decision 2026-12-29): parser warnings are coded entries, not
# display strings, so the GUI layer can translate them - this module stays
# headless (no translation here).  Shape: { code => '<code>', args => [...] };
# the args order matches the %s placeholder order of the translated message
# (see the "Warning entries" POD section and PACUtils::_importWarningText).
sub _warning {
    my ($code, @args) = @_;
    return { code => $code, args => [ @args ] };
}

sub _summary {
    my ($sessions, $skipped, $secrets_skipped, $warnings) = @_;
    return {
        sessions        => $sessions,
        skipped         => $skipped,
        secrets_skipped => $secrets_skipped,
        warnings        => $warnings,
    };
}

# Port normalisation shared by all parsers: only 1..65535 is accepted;
# anything else (missing, zero, out of range, non-numeric) falls back to the
# protocol default with a warning, so imported records stay sane.
# OQ-6: warnings are coded entries; $ctx_kind ('session' | 'remmina') selects
# the code family and $ctx_name the entity being named (session name / file).
sub _normalize_port {
    my ($raw, $method, $ctx_kind, $ctx_name, $warnings) = @_;
    # C15 (OQ-6 review): $ctx_kind selects the warning-code family
    # ('port_*_session' vs 'port_*_remmina').  Anything else is a caller bug,
    # not user input, so die loudly instead of silently folding a typo into
    # the session family (which would report "session '%s'" for a file).
    unless (defined $ctx_kind && ($ctx_kind eq 'session' || $ctx_kind eq 'remmina')) {
        die "_normalize_port: ctx_kind must be 'session' or 'remmina', got '"
            . (defined $ctx_kind ? $ctx_kind : 'undef') . "'\n";
    }
    my $default = $DEFAULT_PORT{$method} // 22;
    if (defined $raw && $raw =~ /\A\d+\z/ && $raw >= 1 && $raw <= 65535) {
        return $raw + 0;
    }
    if (defined $raw && $raw ne '') {
        if ($ctx_kind eq 'remmina') {
            push @$warnings, _warning('port_invalid_remmina', $ctx_name, $raw, $default);
        } else {
            push @$warnings, _warning('port_invalid_session', $ctx_name, $raw, $default);
        }
    } else {
        if ($ctx_kind eq 'remmina') {
            push @$warnings, _warning('port_missing_remmina', $ctx_name, $default);
        } else {
            push @$warnings, _warning('port_missing_session', $ctx_name, $default);
        }
    }
    return $default;
}

sub _check_size {
    my ($path) = @_;
    my $size = -s $path;
    if (defined $size && $size > IMPORT_MAX_FILE_SIZE) {
        return _summary([], 1, 0, [ _warning('file_too_large', $size, $path) ]);
    }
    return undef;
}

sub _read_file_bytes {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "open $path: $!";
    local $/;
    my $bytes = <$fh>;
    close $fh;
    return $bytes;
}

sub _read_text_head {
    my ($path, $n) = @_;
    $n ||= 65536;
    open my $fh, '<:raw', $path or return undef;
    my $bytes;
    my $got = read($fh, $bytes, $n);
    close $fh;
    return undef unless defined $got && length $bytes;
    return _decode_bytes($bytes);
}

# Decode raw file bytes to text.  regedit exports are UTF-16LE with a BOM on
# modern Windows and ANSI/CP1251 on older ones; SuperPutty/Remmina are UTF-8.
# The BOM is sniffed explicitly; without a BOM a strict UTF-8 decode is tried
# first and CP1251 (1:1 byte mapping for 0x80-0xFF) is the fallback.
sub _decode_bytes {
    my ($bytes) = @_;
    return '' unless defined $bytes;
    my $len = length $bytes;

    if ($len >= 2) {
        my $b0 = ord substr($bytes, 0, 1);
        my $b1 = ord substr($bytes, 1, 1);
        if ($b0 == 0xFF && $b1 == 0xFE) {          # UTF-16LE BOM
            my $body = substr($bytes, 2);
            $body = substr($body, 0, length($body) - (length($body) % 2)) if length($body) % 2;
            return decode('UTF-16LE', $body);
        }
        if ($b0 == 0xFE && $b1 == 0xFF) {          # UTF-16BE BOM
            my $body = substr($bytes, 2);
            $body = substr($body, 0, length($body) - (length($body) % 2)) if length($body) % 2;
            return decode('UTF-16BE', $body);
        }
    }
    if ($len >= 3
        && ord(substr($bytes, 0, 1)) == 0xEF
        && ord(substr($bytes, 1, 1)) == 0xBB
        && ord(substr($bytes, 2, 1)) == 0xBF) {    # UTF-8 BOM: drop it
        return substr($bytes, 3);
    }

    my $text = eval { decode('UTF-8', $bytes, Encode::FB_CROAK) };
    return $text if defined $text;
    return decode('cp1251', $bytes);
}

# Percent-decode a PuTTY session name.  PuTTY stores non-ASCII names as %XX
# bytes in the system code page.  Collect the bytes, then try a strict UTF-8
# decode and fall back to CP1251 (owner-confirmed order).  Literal characters
# (always ASCII in a .reg key) pass through unchanged.
sub _percent_decode_name {
    my ($s) = @_;
    return '' unless defined $s && length $s;

    my $bytes = '';
    pos($s) = 0;
    while ($s =~ /\G(%[0-9A-Fa-f]{2}|.)/gs) {
        my $tok = $1;
        if ($tok =~ /^%([0-9A-Fa-f]{2})$/) { $bytes .= chr hex $1; }
        else                               { $bytes .= $tok; }
    }
    if (utf8::is_utf8($bytes)) {
        eval { utf8::downgrade($bytes, 1) };   # wide chars: keep as-is on failure
    }
    my $decoded = eval { decode('UTF-8', $bytes, Encode::FB_CROAK) };
    return $decoded if defined $decoded;
    my $cp = eval { decode('cp1251', $bytes) };
    return defined $cp ? $cp : $bytes;
}

# Decode the five XML predefined entities plus numeric character references.
# &amp; is replaced last so that "&amp;lt;" becomes "&lt;" and not "<".
sub _xml_decode {
    my ($s) = @_;
    return '' unless defined $s;
    $s =~ s/&lt;/</g;
    $s =~ s/&gt;/>/g;
    $s =~ s/&quot;/"/g;
    $s =~ s/&apos;/'/g;
    $s =~ s/&#([0-9]+);/chr($1)/ge;
    $s =~ s/&#x([0-9A-Fa-f]+);/chr(hex($1))/ge;
    $s =~ s/&amp;/&/g;
    return $s;
}

1;

__END__

=head1 AUTHOR

Artem Naumov <simper@outlook.com>

=head1 LICENSE

GPL-3.0-or-later, same as AsbruX Connection Manager.
