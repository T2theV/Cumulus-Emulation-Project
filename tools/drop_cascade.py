#!/usr/bin/env python3
"""Compute the drop-cascade on scan_export.py outputs.

Usage:
  python3 tools/drop_cascade.py <scan-dir> --remove NAME...
  python3 tools/drop_cascade.py <scan-dir> --devs          # remove every *-dev seg
  python3 tools/drop_cascade.py <scan-dir> --devs --remove NAME...

Removes the named segs (and all segs that then lose every referrer), and
reports what drops. Forest roots (contents roots, forest.json) are anchors:
they stay no matter what. The result is an OVER-approximation of what a
rebuild would drop - byte-scan catches more than the Nix closure does.

Names may be full segs (hash-name) or plain package names (systemd-262).
"""
import json, sys, os

def main():
    args = sys.argv[1:]
    scan_dir = args[0]
    args = args[1:]
    remove, devs = [], False
    i = 0
    while i < len(args):
        if args[i] == '--devs':
            devs = True
        elif args[i] == '--remove':
            i += 1
            while i < len(args) and not args[i].startswith('--'):
                remove.append(args[i]); i += 1
            continue
        i += 1
    segs = json.load(open(os.path.join(scan_dir, 'segs.json')))
    refs = json.load(open(os.path.join(scan_dir, 'refs.json')))
    forest = json.load(open(os.path.join(scan_dir, 'forest.json')))

    F = set(forest.values())
    pointed = {k: v for k, v in refs.items() if k in segs}  # drop phantom keys
    match = lambda want: {s for s in segs if s == want or s[33:] == want or s[33:].startswith(want + '-')}
    D0 = set()
    for want in remove:
        D0 |= match(want)
    if devs:
        D0 |= {s for s in segs if s[33:].endswith('-dev')}
    missing = [w for w in remove if not (match(w) & set(segs))]
    if missing:
        print(f"warning: no seg matches {missing}", file=sys.stderr)

    remaining = set(segs) - D0
    changed = True
    while changed:
        changed = False
        for s in list(remaining):
            if s in F:
                continue
            if not any(r in remaining and r != s for r in pointed.get(s, [])):
                remaining.discard(s)
                changed = True

    drop = set(segs) - remaining
    n_dev = sum(1 for s in drop if s[33:].endswith('-dev'))
    print(f"removed D0={len(D0 & set(segs))} segs")
    print(f"cascade drops {len(drop)} segs, {sum(segs[s] for s in drop)/1e6:.1f} MB raw "
          f"(of which {n_dev} -dev, {len(drop)-n_dev} non-dev)")
    for s in sorted(drop, key=lambda x: -segs[x])[:25]:
        print(f"  {segs[s]/1e6:6.1f} MB  {s[33:]}")
    if len(drop) > 25:
        print(f"  ... {len(drop)-25} more")

if __name__ == '__main__':
    main()
