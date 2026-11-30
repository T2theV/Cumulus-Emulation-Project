#!/usr/bin/env python3
"""Scan a docker export tar for /nix/store references.

Usage: python3 tools/scan_export.py <export.tar> <out-dir>

Produces in <out-dir>:
  segs.json   {seg: uncompressed_bytes}   - every store seg present in the image
  refs.json   {seg: [referrers]}          - who references whom (byte scan + symlinks)
  forest.json {rootlink: seg}             - root-level symlinks into the store
                                             (these are the contents-roots; anchors)

Method: byte-scan every file under nix/store/ for "/nix/store/<seg>" occurrences,
plus a pass over symlink members. A seg name is a 32-char base32 hash followed by
'-name'. This is an over-approximation of the real Nix closure (it catches
RUNPATH, shebangs, and embedded paths, but misses closure edges that are not
byte-references in the files): a rebuild is ground truth. See tools/drop_cascade.py
for the drop-set computation on top of these outputs.
"""
import tarfile, json, sys, os, time

tar_path, out_dir = sys.argv[1], sys.argv[2]
os.makedirs(out_dir, exist_ok=True)
t0 = time.time()

def is_store_seg(seg):
    # <32-char base32 hash>-<name>
    if len(seg) < 34:
        return False
    h = seg[:32]
    return seg[32] == '-' and all(c in 'abcdefghijklmnopqrstuvwxyz0123456789' for c in h)

pointed = {}   # seg -> set of segs that reference it
sizes = {}     # seg -> byte total
forest = {}    # root-level symlink name -> target seg
nt = nf = 0

tar = tarfile.open(tar_path)
raw = open(tar_path, 'rb')
# raw.seek(m.offset_data) + read is ~100x faster than tar.extractfile(m).read()
for m in tar.getmembers():
    name = m.name
    if m.issym() or m.islnk():
        target = m.linkname
        if not name.startswith('nix/store/'):
            # forest: root symlinks pointing into the store
            j = target.find('store/')
            if j >= 0:
                tseg = target[j+6:].split('/')[0]
                if is_store_seg(tseg):
                    forest[name] = tseg
            continue
        s = name[10:].split('/')[0]
        if not is_store_seg(s):
            continue
        if target.startswith('/nix/store/'):
            tseg = target[11:].split('/')[0]
        else:
            j = target.find('store/')
            if j < 0:
                continue
            tseg = target[j+6:].split('/')[0]
        if is_store_seg(tseg):
            pointed.setdefault(tseg, set()).add(s)
        nf += 1
        continue
    if not m.isfile() or not name.startswith('nix/store/'):
        continue
    seg = name[10:].split('/')[0]
    if not is_store_seg(seg):
        continue
    sizes[seg] = sizes.get(seg, 0) + (m.size or 0)
    try:
        raw.seek(m.offset_data)
        data = raw.read(m.size)
    except Exception:
        continue
    nt += 1
    n = len(data)
    pos = 0
    while pos < n:
        i = data.find(b'/nix/store/', pos)
        if i < 0:
            break
        seg_start = i + 11
        # seg names: alnum, '-', '.', '_', '+' (versions contain dots: qtbase-6.12.0-dev)
        j = seg_start
        while j < n and (data[j:j+1].isalnum() or data[j:j+1] in (b'-', b'.', b'_', b'+')):
            j += 1
        tseg = data[seg_start:j].rstrip(b'.').decode('latin1')
        if is_store_seg(tseg):
            pointed.setdefault(tseg, set()).add(seg)
        # must advance past this match or the loop re-matches it forever
        pos = seg_start
print(f"files_scanned={nt} symlink_members={nf} elapsed={time.time()-t0:.1f}s", flush=True)

json.dump({k: sorted(v) for k, v in pointed.items()}, open(os.path.join(out_dir, 'refs.json'), 'w'))
json.dump(sizes, open(os.path.join(out_dir, 'segs.json'), 'w'))
json.dump(forest, open(os.path.join(out_dir, 'forest.json'), 'w'))
print(f"segs={len(sizes)} pointed={len(pointed)} forest={len(forest)}", flush=True)
