#!/usr/bin/env python3
"""Verify that a Windows PE executable embeds the expected icon resources.

Usage: python3 scripts/verify-pe-icon.py <exe> <expected.ico>
Exits 0 and prints a summary when RT_GROUP_ICON + RT_ICON resources match the ICO.
"""
import struct
import sys

RT_ICON = 3
RT_GROUP_ICON = 14


def parse_ico(path):
    data = open(path, "rb").read()
    reserved, typ, count = struct.unpack_from("<HHH", data, 0)
    assert reserved == 0 and typ == 1, "not an ICO"
    entries = []
    for i in range(count):
        w, h, colors, res, planes, bpp, size, off = struct.unpack_from("<BBBBHHII", data, 6 + i * 16)
        entries.append({"w": w or 256, "h": h or 256, "size": size, "data": data[off:off + size]})
    return entries


def parse_pe_resources(path):
    data = open(path, "rb").read()
    if data[:2] != b"MZ":
        raise SystemExit("not a PE file")
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe_off:pe_off + 4] != b"PE\0\0":
        raise SystemExit("missing PE signature")
    coff = pe_off + 4
    machine, nsec, _, _, _, opt_size, _ = struct.unpack_from("<HHIIIHH", data, coff)
    opt = coff + 20
    magic = struct.unpack_from("<H", data, opt)[0]
    if magic != 0x20B:
        raise SystemExit(f"unexpected optional header magic {magic:#x}")
    rsrc_rva, rsrc_size = struct.unpack_from("<II", data, opt + 112 + 2 * 8)
    if rsrc_rva == 0 or rsrc_size == 0:
        raise SystemExit("no resource data directory")

    sections = []
    sec_off = opt + opt_size
    for i in range(nsec):
        name, vsize, vaddr, rsize, rptr = struct.unpack_from("<8sIIII", data, sec_off + i * 40)
        sections.append((name.rstrip(b"\0").decode("ascii", "replace"), vaddr, vsize, rsize, rptr))

    def rva_to_off(rva):
        for name, vaddr, vsize, rsize, rptr in sections:
            if vaddr <= rva < vaddr + max(vsize, rsize):
                return rptr + (rva - vaddr)
        raise SystemExit(f"RVA {rva:#x} not in any section")

    base = rva_to_off(rsrc_rva)
    # Resource tree: type -> id -> lang -> (data_rva, size, bytes)
    out = {}

    def read_dir(off):
        _, _, _, _, n_named, n_id = struct.unpack_from("<IIHHHH", data, base + off)
        entries = []
        for i in range(n_named + n_id):
            name, target = struct.unpack_from("<II", data, base + off + 16 + i * 8)
            if name & 0x80000000:
                # string name: not expected here
                so = base + (name & 0x7FFFFFFF)
                ln = struct.unpack_from("<H", data, so)[0]
                ident = data[so + 2:so + 2 + ln * 2].decode("utf-16le")
            else:
                ident = name
            entries.append((ident, target))
        return entries

    for typ, tgt in read_dir(0):
        if not (tgt & 0x80000000):
            continue
        for ident, tgt2 in read_dir(tgt & 0x7FFFFFFF):
            if not (tgt2 & 0x80000000):
                continue
            for lang, tgt3 in read_dir(tgt2 & 0x7FFFFFFF):
                if tgt3 & 0x80000000:
                    continue
                data_rva, size, _, _ = struct.unpack_from("<IIII", data, base + tgt3)
                raw = data[rva_to_off(data_rva):rva_to_off(data_rva) + size]
                out.setdefault(typ, {}).setdefault(ident, {})[lang] = raw
    return out, sections


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    exe, ico_path = sys.argv[1], sys.argv[2]
    ico = parse_ico(ico_path)
    res, sections = parse_pe_resources(exe)
    rsrc_secs = [s for s in sections if s[0].startswith(".rsrc")]
    print(f"PE sections with .rsrc: {[s[0] for s in rsrc_secs]}")

    icons = res.get(RT_ICON, {})
    groups = res.get(RT_GROUP_ICON, {})
    if not icons:
        raise SystemExit("FAIL: no RT_ICON resources")
    if not groups:
        raise SystemExit("FAIL: no RT_GROUP_ICON resources")
    print(f"RT_ICON ids: {sorted(icons.keys())}")
    print(f"RT_GROUP_ICON ids: {sorted(groups.keys())}")

    gid = min(groups.keys())
    langs = groups[gid]
    lang = min(langs.keys())
    gdata = langs[lang]
    reserved, typ, count = struct.unpack_from("<HHH", gdata, 0)
    print(f"RT_GROUP_ICON id={gid} lang={lang:#06x}: count={count} type={typ}")
    if reserved != 0 or typ != 1:
        raise SystemExit("FAIL: bad GRPICONDIR header")
    if count != len(ico):
        raise SystemExit(f"FAIL: group count {count} != ico count {len(ico)}")

    group_sizes = []
    for i in range(count):
        w, h, colors, rsv, planes, bpp, nbytes, nid = struct.unpack_from("<BBBBHHIH", gdata, 6 + i * 14)
        w = w or 256
        h = h or 256
        group_sizes.append((w, h, nbytes, nid))
        exp = ico[i]
        if w != exp["w"] or h != exp["h"] or nbytes != exp["size"]:
            raise SystemExit(f"FAIL: group entry {i} {(w, h, nbytes)} != ico {(exp['w'], exp['h'], exp['size'])}")
        if nid not in icons:
            raise SystemExit(f"FAIL: group entry {i} references missing RT_ICON id {nid}")
        blob = next(iter(icons[nid].values()))
        if blob != exp["data"]:
            raise SystemExit(f"FAIL: RT_ICON id {nid} bytes differ from ICO entry {i}")
        print(f"  entry {i}: {w}x{h} {bpp}bpp {nbytes} bytes -> RT_ICON id={nid} lang={next(iter(icons[nid].keys())):#06x} [bytes match ICO]")
    print(f"PASS: {exe} embeds {len(icons)} RT_ICON resource(s) and RT_GROUP_ICON id={gid} matching {ico_path}")


if __name__ == "__main__":
    main()
