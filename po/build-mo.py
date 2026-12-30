#!/usr/bin/env python3
"""Minimal .po -> .mo compiler for the asbru-cm catalogs.

The catalogs carry no msgid_plural and no msgctxt (verified: 0 each), so
this implements the simple subset of the GNU gettext MO format that
msgfmt produces for them:

  header (28 bytes, little-endian):
    magic 0x950412de | revision 0 | N | orig_off | trans_off | hash_size | hash_off
  then: original-string table (N x (len,off)), translation table (N x (len,off)),
        then the NUL-terminated string data.

Entries are sorted by msgid bytes (== strcmp order; UTF-8 is order
preserving) so a binary-search reader can find them.  No hash table is
emitted (hash_size=0): glibc/Locale::gettext fall back to binary search,
which is the standard minimal MO layout.

Fuzzy entries and entries with an empty msgstr are skipped (gettext
ignores fuzzy; msgfmt omits untranslated), except the header (msgid "").

Usage:
    python3 po/build-mo.py [repo_root]

repo_root defaults to the parent directory of this script's po/ folder,
so the tool works from any working directory and on any platform
(gettext-tools cannot be installed in the WSL build environment, hence
this hand-rolled compiler instead of msgfmt).
"""
import os
import re
import struct
import sys


def repo_root():
    if len(sys.argv) > 1:
        return os.path.abspath(sys.argv[1])
    # script lives in <repo>/po/build-mo.py
    return os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def parse_po(path):
    entries = []
    cur = None
    fuzzy = 0
    pending_drop = 0
    field = None

    def unesc(s):
        out, i = [], 0
        while i < len(s):
            c = s[i]
            if c == '\\' and i + 1 < len(s):
                n = s[i + 1]
                out.append({'n': '\n', 't': '\t', '"': '"', '\\': '\\'}.get(n, '\\' + n))
                i += 2
            else:
                out.append(c)
                i += 1
        return ''.join(out)

    with open(path, encoding='utf-8') as f:
        for line in f:
            line = line.rstrip('\n').rstrip('\r')
            if re.match(r'^#,.*\bfuzzy\b', line):
                fuzzy = 1
            elif re.match(r'^msgctxt\s', line):
                if cur and 'msgid' in cur and 'msgstr' in cur and not cur.get('drop'):
                    entries.append(cur)
                cur = None; pending_drop = 1; fuzzy = 0; field = None
            elif re.match(r'^(msgid_plural|msgstr\[\d+\])\s', line):
                field = None
            elif re.match(r'^(msgid|msgstr) "(.*)"$', line):
                kw, val = line.split(' ', 1)
                val = val[1:-1]
                if kw == 'msgid' or cur is None:
                    if cur and 'msgid' in cur and 'msgstr' in cur and not cur.get('drop'):
                        entries.append(cur)
                    cur = {'msgid': unesc(val), 'fuzzy': fuzzy, 'drop': pending_drop}
                    pending_drop = 0; fuzzy = 0
                else:
                    cur['msgstr'] = unesc(val)
                field = kw
            elif re.match(r'^"(.*)"$', line):
                if cur is not None and field is not None:
                    cur[field] += unesc(line[1:-1])
    if cur and 'msgid' in cur and 'msgstr' in cur and not cur.get('drop'):
        entries.append(cur)
    return entries


def build_mo(entries):
    # dict keyed by msgid bytes; later duplicates override (msgfmt-like).
    table = {}
    for e in entries:
        if e.get('fuzzy'):
            continue
        mid = e['msgid']
        mstr = e.get('msgstr', '')
        if mid == '':          # header: always include
            table[mid.encode('utf-8')] = mstr.encode('utf-8')
            continue
        if mstr == '':         # untranslated: skip
            continue
        table[mid.encode('utf-8')] = mstr.encode('utf-8')

    # sort by msgid bytes (strcmp order)
    keys = sorted(table.keys())
    N = len(keys)

    # lay out string data after the two tables
    header_len = 28
    orig_tab_len = N * 8
    trans_tab_len = N * 8
    data_start = header_len + orig_tab_len + trans_tab_len

    orig_entries = []   # (len, off)
    trans_entries = []
    blob_parts = []
    off = data_start
    for k in keys:
        orig_entries.append((len(k), off))
        blob_parts.append(k)
        blob_parts.append(b'\x00')
        off += len(k) + 1
    for k in keys:
        v = table[k]
        trans_entries.append((len(v), off))
        blob_parts.append(v)
        blob_parts.append(b'\x00')
        off += len(v) + 1

    orig_tab_off = header_len
    trans_tab_off = header_len + orig_tab_len

    out = bytearray()
    out += struct.pack('<IIIIIII',
                       0x950412de, 0, N,
                       orig_tab_off, trans_tab_off, 0, 0)
    for (ln, of) in orig_entries:
        out += struct.pack('<II', ln, of)
    for (ln, of) in trans_entries:
        out += struct.pack('<II', ln, of)
    out += b''.join(blob_parts)
    return bytes(out), N


def main():
    root = repo_root()
    for lang in ('ru', 'it'):
        po_path = os.path.join(root, 'po', f'{lang}.po')
        mo_path = os.path.join(root, 'res', 'locale', lang, 'LC_MESSAGES', 'asbru-cm.mo')
        entries = parse_po(po_path)
        blob, N = build_mo(entries)
        with open(mo_path, 'wb') as f:
            f.write(blob)
        print(f'{lang}: wrote {mo_path}  N={N}  bytes={len(blob)}')


if __name__ == '__main__':
    main()
