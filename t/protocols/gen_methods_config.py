#!/usr/bin/env python3
"""Create one test connection per connection method in an AsbruX config.

The first regular (non-group, non-SSH, non-local-shell) connection is used as
a template, so the script does not depend on a particular user configuration.

Usage:
    gen_methods_config.py <asbru.yml> <stub-dir>

Prints one TSV line per generated connection:
    <tag> <uuid> <binary> <embed> <kind>

`kind` is either "client" (a stub binary must be on PATH) or "shell"
(PACShell, which starts a shell directly inside the terminal).
"""
import io
import os
import re
import sys
import uuid as uuidlib

# tag, method, ip, port, options, embed, binary, kind
SPECS = [
    ('telnet',   'Telnet',              '127.0.0.1', 2323, '',                            0, 'telnet',     'client'),
    ('mosh',     'MOSH',                '127.0.0.1', 60022, '',                           0, 'mosh',       'client'),
    ('webdav',   'WebDAV',              '127.0.0.1', 8080, '',                            0, 'cadaver',    'client'),
    ('cu',       'Serial (cu)',         '/dev/null', 1,    '',                            0, 'cu',         'client'),
    ('rtty',     'Serial (remote-tty)', '127.0.0.1', 7000, '',                            0, 'remote-tty', 'client'),
    ('ibm3270',  'IBM 3270/5250',       '127.0.0.1', 3270, '',                            0, 'c3270',      'client'),
    ('sftp',     'SFTP',                '127.0.0.1', 2222, '',                            0, 'sftp',       'client'),
    ('ftp',      'FTP',                 '127.0.0.1', 2121, '',                            0, 'ftp',        'client'),
    ('vnc',      'VNC',                 '127.0.0.1', 5901, ' -compresslevel 8 -quality 5', 0, 'vncviewer', 'client'),
    ('generic',  'Generic Command',     None,        0,    '',                            0, 'genericcmd', 'client'),
    ('pacshell', 'PACShell',            'bash',      0,    '',                            0, 'bash',       'shell'),
    ('rdesktop', 'RDP (rdesktop)',      '127.0.0.1', 3389, ' -a 24',                       1, 'rdesktop',   'client'),
]

KEYS = ('name', 'title', 'description', 'method', 'ip', 'port', 'user',
        'auth type', 'options', 'embed')


def read_blocks(lines):
    """Split the environments section into per-UUID line blocks."""
    blocks = []
    cur = None
    for line in lines:
        if re.match(r'^  [0-9a-f]{8}-[0-9a-f-]{27}:\s*$', line):
            if cur:
                blocks.append(cur)
            cur = [line]
        elif cur is not None:
            if line == 'tmp:':
                blocks.append(cur)
                cur = None
            else:
                cur.append(line)
    if cur:
        blocks.append(cur)
    return blocks


def pick_template(blocks):
    fallback = None
    for block in blocks:
        text = '\n'.join(block)
        if '_is_group: 0' not in text:
            continue
        match = re.search(r'^    method: (.*)$', text, re.M)
        if not match:
            continue
        if match.group(1) not in ('SSH', 'PACShell'):
            return block
        if fallback is None:
            fallback = block
    return fallback


def main():
    if len(sys.argv) != 3:
        sys.exit('usage: gen_methods_config.py <asbru.yml> <stub-dir>')
    path, stub_dir = sys.argv[1], sys.argv[2]

    lines = io.open(path, encoding='utf-8').read().splitlines()
    template = pick_template(read_blocks(lines))
    if not template:
        sys.exit('no suitable template connection found in %s' % path)
    while template and template[-1].strip() == '':
        template.pop()

    new_blocks = []
    result = []
    for tag, method, ip, port, options, embed, binary, kind in SPECS:
        conn_uuid = str(uuidlib.uuid4())
        block = list(template)
        block[0] = '  ' + conn_uuid + ':'
        if ip is None:
            ip = os.path.join(stub_dir, binary)
        seen = set()
        for i, line in enumerate(block):
            match = re.match(r'^    ([a-z_ ]+):(.*)$', line)
            if not match or match.group(1) not in KEYS:
                continue
            key = match.group(1)
            seen.add(key)
            if key in ('name', 'title'):
                block[i] = "    %s: 'TEST %s'" % (key, tag)
            elif key == 'description':
                block[i] = "    description: 'TEST %s'" % tag
            elif key == 'method':
                block[i] = '    method: %s' % method
            elif key == 'ip':
                block[i] = '    ip: %s' % ip
            elif key == 'port':
                block[i] = '    port: %d' % port
            elif key == 'user':
                block[i] = '    user: test'
            elif key == 'auth type':
                block[i] = '    auth type: userpass'
            elif key == 'options':
                block[i] = "    options: '%s'" % options
            elif key == 'embed':
                block[i] = '    embed: %d' % embed
        if 'title' not in seen:
            block.insert(1, "    title: 'TEST %s'" % tag)
        new_blocks.extend(block)
        result.append('%s\t%s\t%s\t%d\t%s' % (tag, conn_uuid, binary, embed, kind))

    insert_at = next(i for i, line in enumerate(lines) if line == 'tmp:')
    lines[insert_at:insert_at] = new_blocks
    io.open(path, 'w', encoding='utf-8').write('\n'.join(lines) + '\n')

    for line in result:
        print(line)


if __name__ == '__main__':
    main()
