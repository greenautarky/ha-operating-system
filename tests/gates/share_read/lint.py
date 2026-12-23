#!/usr/bin/env python3
"""share_read lint: no overlay script reads an add-on-writable path directly.

Add-ons can write /mnt/data/supervisor/share and /mnt/data/supervisor/homeassistant, so a root
script must read files there through /usr/libexec/ga-share-read (regular file, no symlink, size cap,
time bound). This lint finds a direct read: a reader command (cat, sed, grep, jq, head, ...), a
`< path` redirect, or `. path` / `source path` whose argument is such a path, written literally or
held in a variable assigned from one (followed through further assignments within the file).

usage: lint.py --root <repo>          scan the live overlay trees; exit 1 on a violation or 0 files
       lint.py --file <script> ...    scan the named files only
Prints "violation: file:line: text" per hit and "inspected N files, M violations".
"""
import os
import re
import sys

SHARED_LIT = re.compile(r'supervisor/(?:share|homeassistant)(?:/|["\'}\s]|$)')
READERS = {
    'cat', 'sed', 'grep', 'egrep', 'fgrep', 'head', 'tail', 'jq', 'awk', 'cut', 'tr', 'sort', 'uniq',
    'wc', 'od', 'xxd', 'hexdump', 'cmp', 'diff', 'strings', 'base64', 'sha256sum', 'md5sum', 'read',
    'readlink', '.', 'source', 'yq', 'python3', 'python',
}
WRAPPERS = {'if', 'then', 'else', 'elif', 'while', 'until', 'do', '!', '{', '(', 'command', 'exec', 'nice', 'env'}
# the one reader, and the one place that may open these paths itself
EXEMPT_NAMES = {'ga-share-read'}
SKIP_PARTS = ('/tests/', '/docs/', '/patches', '/.git/')
ROOTS = ('buildroot-external', 'buildroot-ihost', 'buildroot-dsgw210')


def strip_comment(line):
    out, q = [], None
    for i, c in enumerate(line):
        if q:
            if c == q:
                q = None
        elif c in '"\'':
            q = c
        elif c == '#' and (i == 0 or line[i - 1] in ' \t;|&('):
            break
        out.append(c)
    return ''.join(out)


ASSIGN = re.compile(r'^\s*(?:export\s+|readonly\s+|local\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$')


def tainted_vars(lines):
    t = set()
    changed = True
    while changed:
        changed = False
        for ln in lines:
            m = ASSIGN.match(ln)
            if not m or m.group(1) in t:
                continue
            rhs = m.group(2)
            if 'dirname' in rhs or 'basename' in rhs:      # a directory or a bare name, not a file's content
                continue
            if SHARED_LIT.search(rhs) or any(re.search(r'\$\{?%s\b' % re.escape(v), rhs) for v in t):
                t.add(m.group(1))
                changed = True
    return t


def segments(line):
    """Split a shell line into simple commands, honouring quotes ('a|b' is one word)."""
    out, cur, q, i = [], [], None, 0
    while i < len(line):
        c = line[i]
        if q == "'":
            cur.append(c)
            if c == "'":
                q = None
        elif line.startswith('$(', i) or c == '`':
            out.append(''.join(cur)); cur = []
            i += 1 if c == '`' else 2
            continue
        elif q == '"':
            cur.append(c)
            if c == '\\' and i + 1 < len(line):
                cur.append(line[i + 1])
                i += 2
                continue
            if c == '"':
                q = None
        elif c in '"\'':
            q = c
            cur.append(c)
        elif c in '|;&()\n':
            out.append(''.join(cur)); cur = []
        else:
            cur.append(c)
        i += 1
    out.append(''.join(cur))
    return [x.strip() for x in out if x.strip()]


def names_shared(text, tv):
    if SHARED_LIT.search(text):
        return True
    return any(re.search(r'\$\{?%s\b' % re.escape(v), text) for v in tv)


def first_word(seg):
    words = seg.split()
    i = 0
    while i < len(words):
        w = words[i]
        if w in WRAPPERS or ASSIGN.match(w):
            i += 1
        elif w == 'timeout':
            i += 2 if i + 1 < len(words) else 1
        else:
            return w.strip('"\''), words[i + 1:]
    return None, []


WRITE_REDIR = re.compile(r'[0-9&]*>>?\s*\S+')
REDIR = re.compile(r'(?<![0-9<])<(?![<(])\s*(\S+)')


def scan_file(path):
    hits = []
    try:
        raw = open(path, encoding='utf-8', errors='replace').read().splitlines()
    except OSError:
        return hits
    lines = [strip_comment(l) for l in raw]
    # a trailing backslash continues the command on the next line: scan them as one
    joined, buf, start = [], '', 0
    for n0, l in enumerate(lines):
        if not buf:
            start = n0
        if l.rstrip().endswith('\\'):
            buf += l.rstrip()[:-1] + ' '
            continue
        joined.append((start, buf + l)); buf = ''
    if buf:
        joined.append((start, buf))
    tv = tainted_vars([j for _, j in joined])
    for n0, ln in joined:
        n = n0 + 1
        if not ln.strip():
            continue
        flagged = False
        for seg in segments(ln):
            w, args = first_word(WRITE_REDIR.sub(' ', seg))
            if w in READERS and names_shared(' '.join(args), tv):
                flagged = True
            for m in REDIR.finditer(seg):
                if names_shared(m.group(1), tv):
                    flagged = True
        if flagged:
            hits.append((n, raw[n - 1].strip()))
    return hits


def is_shell(path):
    if path.endswith(('.md', '.patch', '.json', '.conf', '.service', '.path', '.timer', '.mk', '.yaml', '.yml', '.py')):
        return False
    try:
        with open(path, 'rb') as f:
            head = f.read(120)
    except OSError:
        return False
    return head.startswith(b'#!') and (b'sh' in head.split(b'\n')[0]) or head.startswith(b'# shellcheck shell=')


def live_files(root):
    for top in ROOTS:
        for d, _, fs in os.walk(os.path.join(root, top)):
            if any(p in d + '/' for p in SKIP_PARTS):
                continue
            for f in fs:
                p = os.path.join(d, f)
                if f in EXEMPT_NAMES or os.path.islink(p) or not is_shell(p):
                    continue
                yield p


def main(argv):
    if len(argv) >= 3 and argv[1] == '--root':
        files = list(live_files(argv[2]))
        base = argv[2]
    elif len(argv) >= 3 and argv[1] == '--file':
        files, base = argv[2:], ''
    else:
        print(__doc__)
        return 2
    nviol = 0
    for p in sorted(files):
        for n, text in scan_file(p):
            nviol += 1
            print('violation: %s:%d: %s' % (os.path.relpath(p, base) if base else p, n, text))
    print('inspected %d files, %d violations' % (len(files), nviol))
    return 1 if (nviol or not files) else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
