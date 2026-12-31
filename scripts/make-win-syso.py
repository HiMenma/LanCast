#!/usr/bin/env python3
"""Build a Windows/amd64 COFF resource object (.syso) carrying an .ico as RT_ICON/RT_GROUP_ICON.

Go's linker (cmd/link/internal/ld/pe.go addpersrc) merges .rsrc sections from
.syso files in a package directory into the final PE resource directory.
This script writes the same two-section layout the common rsrc tools produce:
  .rsrc$01  resource directory tree + data entries (with ADDR32NB relocations)
  .rsrc$02  raw icon image blobs and the RT_GROUP_ICON directory

Usage: python3 scripts/make-win-syso.py <in.ico> <out.syso>
"""
import struct
import sys

RT_ICON = 3
RT_GROUP_ICON = 14
LANG_EN_US = 0x0409
IMAGE_SCN_CNT_INITIALIZED_DATA = 0x00000040
IMAGE_SCN_MEM_READ = 0x40000000
IMAGE_REL_AMD64_ADDR32NB = 0x0003
IMAGE_FILE_MACHINE_AMD64 = 0x8664
IMAGE_SYM_CLASS_STATIC = 3


def align(n, a):
    return (n + a - 1) & ~(a - 1)


def parse_ico(path):
    data = open(path, "rb").read()
    reserved, typ, count = struct.unpack_from("<HHH", data, 0)
    if reserved != 0 or typ != 1:
        raise SystemExit(f"{path}: not an ICO file")
    entries = []
    for i in range(count):
        w, h, colors, res, planes, bpp, size, off = struct.unpack_from("<BBBBHHII", data, 6 + i * 16)
        w = w or 256
        h = h or 256
        entries.append({
            "w": w, "h": h, "colors": colors, "planes": planes or 1, "bpp": bpp or 32,
            "data": data[off:off + size],
        })
    return entries


def build_group(entries):
    out = bytearray(struct.pack("<HHH", 0, 1, len(entries)))
    for i, e in enumerate(entries):
        out += struct.pack(
            "<BBBBHHIH",
            0 if e["w"] >= 256 else e["w"],
            0 if e["h"] >= 256 else e["h"],
            e["colors"], 0, e["planes"], e["bpp"], len(e["data"]), i + 1,
        )
    return bytes(out)


def build_rsrc(entries):
    group = build_group(entries)
    # .rsrc$02 layout: [icon1..iconN][group]
    data02 = bytearray()
    icon_offsets = []
    for e in entries:
        icon_offsets.append(len(data02))
        data02 += e["data"]
    group_offset = len(data02)
    data02 += group

    n = len(entries)
    # Layout of .rsrc$01
    pos = 0
    root_off = pos
    pos += 16 + 2 * 8
    icon_dir_off = pos
    pos += 16 + n * 8
    group_dir_off = pos
    pos += 16 + 1 * 8
    icon_l3 = []
    for _ in range(n):
        icon_l3.append(pos)
        pos += 16 + 8
    group_l3 = pos
    pos += 16 + 8
    icon_de = []
    for _ in range(n):
        icon_de.append(pos)
        pos += 16
    group_de = pos
    pos += 16
    total01 = pos

    rsrc01 = bytearray(total01)

    def put_dir(off, ids_offsets):
        struct.pack_into("<IIHHHH", rsrc01, off, 0, 0, 0, 0, 0, len(ids_offsets))
        for i, (ident, target, is_dir) in enumerate(ids_offsets):
            val = (0x80000000 | target) if is_dir else target
            struct.pack_into("<II", rsrc01, off + 16 + i * 8, ident, val)

    put_dir(root_off, [(RT_ICON, icon_dir_off, True), (RT_GROUP_ICON, group_dir_off, True)])
    put_dir(icon_dir_off, [(i + 1, icon_l3[i], True) for i in range(n)])
    put_dir(group_dir_off, [(1, group_l3, True)])
    for i in range(n):
        put_dir(icon_l3[i], [(LANG_EN_US, icon_de[i], False)])
    put_dir(group_l3, [(LANG_EN_US, group_de, False)])

    relocs = []
    for i, e in enumerate(entries):
        # Placeholder is the addend: offset inside .rsrc$02 (linker adds section RVA).
        struct.pack_into("<IIII", rsrc01, icon_de[i], icon_offsets[i], len(e["data"]), 0, 0)
        relocs.append((icon_de[i], 1, IMAGE_REL_AMD64_ADDR32NB))
    struct.pack_into("<IIII", rsrc01, group_de, group_offset, len(group), 0, 0)
    relocs.append((group_de, 1, IMAGE_REL_AMD64_ADDR32NB))
    return bytes(rsrc01), bytes(data02), relocs


def build_syso(entries):
    rsrc01, rsrc02, relocs = build_rsrc(entries)
    rsrc01_padded = rsrc01 + b"\0" * (align(len(rsrc01), 4) - len(rsrc01))
    rsrc02_padded = rsrc02 + b"\0" * (align(len(rsrc02), 4) - len(rsrc02))

    coff_header_size = 20
    sec_headers_size = 40 * 2
    off01 = coff_header_size + sec_headers_size
    off02 = align(off01 + len(rsrc01_padded), 4)
    reloc_off = align(off02 + len(rsrc02_padded), 4)
    reloc_bytes = b"".join(struct.pack("<IIH", va, sym, typ) for va, sym, typ in relocs)
    symtab_off = align(reloc_off + len(reloc_bytes), 4)

    out = bytearray()
    out += struct.pack(
        "<HHIIIHH",
        IMAGE_FILE_MACHINE_AMD64,
        2,              # NumberOfSections
        0,              # TimeDateStamp
        symtab_off,     # PointerToSymbolTable
        2,              # NumberOfSymbols
        0,              # SizeOfOptionalHeader
        0,              # Characteristics
    )
    # Section 1: .rsrc$01 (directory), relocations point at .rsrc$02 symbol (index 1)
    out += struct.pack(
        "<8sIIIIIIHHI",
        b".rsrc$01",
        len(rsrc01), 0, len(rsrc01_padded), off01,
        reloc_off, 0, len(relocs), 0,
        IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ,
    )
    # Section 2: .rsrc$02 (data)
    out += struct.pack(
        "<8sIIIIIIHHI",
        b".rsrc$02",
        len(rsrc02), 0, len(rsrc02_padded), off02,
        0, 0, 0, 0,
        IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ,
    )
    out += b"\0" * (off01 - len(out))
    out += rsrc01_padded
    out += b"\0" * (off02 - len(out))
    out += rsrc02_padded
    out += b"\0" * (reloc_off - len(out))
    out += reloc_bytes
    out += b"\0" * (symtab_off - len(out))
    # Symbol 0: section symbol for .rsrc$01; Symbol 1: section symbol for .rsrc$02
    out += struct.pack("<8sIhHBB", b".rsrc$01", 0, 1, 0, IMAGE_SYM_CLASS_STATIC, 0)
    out += struct.pack("<8sIhHBB", b".rsrc$02", 0, 2, 0, IMAGE_SYM_CLASS_STATIC, 0)
    # COFF string table: 4-byte total length (including itself), empty table = 4.
    out += struct.pack("<I", 4)
    return bytes(out)


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    ico, out_path = sys.argv[1], sys.argv[2]
    entries = parse_ico(ico)
    blob = build_syso(entries)
    with open(out_path, "wb") as f:
        f.write(blob)
    sizes = ",".join(str(e["w"]) for e in entries)
    print(f"wrote {out_path} ({len(blob)} bytes) from {ico}: {len(entries)} icon(s) [{sizes}]")


if __name__ == "__main__":
    main()
