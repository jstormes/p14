#!/usr/bin/env python3
"""Compare two GGML_VK_PERF_LOGGER logs per operation, split into prefill and decode.

  perfdiff.py A.log B.log [topN]

Each "Vulkan Timings:" block is one graph. A graph is prefill if any matmul in it
has n >= 256 (the -ub-sized batch), else decode (n = 1..4 with MTP drafts).
Ops are keyed by name + dtype with shapes dropped, so differing tile choices compare.
"""
import re, sys
from collections import defaultdict

LINE = re.compile(r'^(.*?):\s+(\d+) x ([\d.]+) us = ([\d.]+) us')

def key(desc):
    d = desc.split(' dst(')[0]
    d = re.sub(r'\s+m=\d+.*$', '', d)            # MUL_MAT q8_0 m=.. n=.. -> MUL_MAT q8_0
    d = re.sub(r'\(.*$', '', d).strip()          # RMS_NORM(128,..) -> RMS_NORM
    return d

def load(path):
    phases = {'prefill': defaultdict(float), 'decode': defaultdict(float)}
    graphs = {'prefill': 0, 'decode': 0}
    cur = []
    def flush():
        if not cur: return
        big = any(int(m.group(1)) >= 256 for desc, _ in cur for m in [re.search(r'\bn=(\d+)', desc)] if m)
        ph = 'prefill' if big else 'decode'
        graphs[ph] += 1
        for desc, tot in cur: phases[ph][key(desc)] += tot
        cur.clear()
    for ln in open(path, errors='replace'):
        if ln.startswith('Vulkan Timings'):
            flush(); continue
        m = LINE.match(ln.strip())
        if m: cur.append((m.group(1), float(m.group(4))))
    flush()
    return phases, graphs

a, b = sys.argv[1], sys.argv[2]
top = int(sys.argv[3]) if len(sys.argv) > 3 else 15
A, ga = load(a); B, gb = load(b)
for ph in ('prefill', 'decode'):
    ta, tb = sum(A[ph].values()), sum(B[ph].values())
    print(f'\n== {ph}: graphs A={ga[ph]} B={gb[ph]}  total A={ta/1e6:.2f}s B={tb/1e6:.2f}s  '
          f'per-graph A={ta/max(ga[ph],1)/1e3:.2f}ms B={tb/max(gb[ph],1)/1e3:.2f}ms')
    keys = set(A[ph]) | set(B[ph])
    # rank by absolute per-graph time difference
    rows = []
    for k in keys:
        pa = A[ph][k] / max(ga[ph], 1); pb = B[ph][k] / max(gb[ph], 1)
        rows.append((pb - pa, k, pa, pb))
    rows.sort(key=lambda r: -abs(r[0]))
    print(f'{"op":44s} {"A ms/graph":>11s} {"B ms/graph":>11s} {"B-A":>9s}')
    for d, k, pa, pb in rows[:top]:
        print(f'{k[:44]:44s} {pa/1e3:11.3f} {pb/1e3:11.3f} {d/1e3:+9.3f}')
