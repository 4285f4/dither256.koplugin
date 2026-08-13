import os
import re
import struct
import sys

def unescape(s):
    return s.replace('\\\\', '\x00').replace('\\"', '"').replace('\\n', '\n').replace('\\t', '\t').replace('\x00', '\\')

def parse_po(path):
    entries = []
    with open(path, 'r', encoding='utf-8') as f:
        lines = f.read().split('\n')
    i = 0
    n = len(lines)
    cur = None
    def flush():
        nonlocal cur
        if cur:
            entries.append(cur)
            cur = None
    while i < n:
        line = lines[i].strip()
        if not line or line.startswith('#'):
            i += 1
            continue
        m = re.match(r'^msgid\s+"(.*)"\s*$', line)
        if m:
            flush()
            cur = {'msgid': [m.group(1)]}
            i += 1
            while i < n and lines[i].strip().startswith('"'):
                cur['msgid'].append(lines[i].strip()[1:-1])
                i += 1
            continue
        m = re.match(r'^msgstr\s+"(.*)"\s*$', line)
        if m and cur is not None:
            cur['msgstr'] = [m.group(1)]
            i += 1
            while i < n and lines[i].strip().startswith('"'):
                cur['msgstr'].append(lines[i].strip()[1:-1])
                i += 1
            continue
        i += 1
    flush()
    result = []
    for e in entries:
        msgid = unescape(''.join(e['msgid']))
        msgstr = unescape(''.join(e.get('msgstr', [''])))
        result.append((msgid, msgstr))
    return result

def compile_mo(entries, out_path):
    entries = [(o.encode('utf-8'), t.encode('utf-8')) for o, t in entries]
    n = len(entries)
    header_size = 32
    table_size = n * 8
    string_data = b''
    offsets = []
    for orig, trans in entries:
        offsets.append(len(string_data))
        string_data += orig + b'\x00' + trans + b'\x00'
    strings_start = header_size + 2 * table_size
    orig_table_off = header_size
    trans_table_off = header_size + table_size
    with open(out_path, 'wb') as f:
        f.write(struct.pack('<IIIIIIII', 0x950412de, 0, n, orig_table_off, trans_table_off, 0, 0, 0))
        for i, (orig, trans) in enumerate(entries):
            f.write(struct.pack('<II', len(orig), strings_start + offsets[i]))
        for i, (orig, trans) in enumerate(entries):
            f.write(struct.pack('<II', len(trans), strings_start + offsets[i] + len(orig) + 1))
        f.write(string_data)

if __name__ == '__main__':
    src, dst = sys.argv[1], sys.argv[2]
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    compile_mo(parse_po(src), dst)
    print('wrote', dst)
