#!/usr/bin/env python3
"""Genera src/render/predefined_cmaps.bin a partir de adobe-type-tools/cmap-resources (BSD-3).

Uso:
  python tools/gen_cmaps.py [--cache DIR] [--out src/render/predefined_cmaps.bin]

Formato binario (little-endian):
  Header:
    magic: [4]u8 = "ZCM1"
    count: u16
  Directory (count entradas de 20 bytes):
    name_off: u16   (offset relativo al inicio de la tabla de nombres)
    name_len: u8
    flags:    u8    (bit 0 = vertical / WMode 1)
    parent:   u16   (indice en Directory o 0xFFFF si no tiene usecmap)
    pad:      u16   (0)
    data_off: u32   (offset absoluto desde inicio del fichero)
    comp_len: u32   (bytes comprimidos en raw Deflate, RFC 1951 sin cabecera zlib)
    raw_len:  u32   (bytes descomprimidos)
  Name table (ASCII concatenado)
  Chunks raw Deflate (uno por CMap). Cada chunk descomprimido contiene:
    ncode: u16
    codes: ncode * (len: u8, lo: u32, hi: u32)
    Por cada longitud de codigo len en 1..4:
      ncid: u32
      ncid entradas ordenadas por lo y no solapadas:
        dlo:  uleb128  (lo para i==0; lo - prev_hi para i>0)
        span: uleb128  (hi - lo)
        dcid: uleb128  (zigzag de cid - prev_cid_end)
"""
import argparse
import concurrent.futures
import os
import re
import struct
import urllib.request
import zlib

# Coleccion completa de CMaps predefinidos ISO 32000-1 Tabla 118 + variantes heredadas
CMAPS = [
    ("Adobe-GB1-6", [
        "GB-EUC-H", "GB-EUC-V", "GBpc-EUC-H", "GBpc-EUC-V",
        "GBK-EUC-H", "GBK-EUC-V", "GBKp-EUC-H", "GBKp-EUC-V",
        "GBK2K-H", "GBK2K-V",
        "UniGB-UCS2-H", "UniGB-UCS2-V", "UniGB-UTF16-H", "UniGB-UTF16-V",
        "GB-H", "GB-V",
    ]),
    ("Adobe-CNS1-7", [
        "B5pc-H", "B5pc-V", "HKscs-B5-H", "HKscs-B5-V",
        "ETen-B5-H", "ETen-B5-V", "ETenms-B5-H", "ETenms-B5-V",
        "CNS-EUC-H", "CNS-EUC-V",
        "UniCNS-UCS2-H", "UniCNS-UCS2-V", "UniCNS-UTF16-H", "UniCNS-UTF16-V",
        "B5-H", "B5-V", "CNS1-H", "CNS1-V", "CNS2-H", "CNS2-V",
    ]),
    ("Adobe-Korea1-2", [
        "KSC-EUC-H", "KSC-EUC-V",
        "KSCms-UHC-H", "KSCms-UHC-V", "KSCms-UHC-HW-H", "KSCms-UHC-HW-V",
        "KSCpc-EUC-H", "KSCpc-EUC-V",
        "UniKS-UCS2-H", "UniKS-UCS2-V", "UniKS-UTF16-H", "UniKS-UTF16-V",
        "KSC-H", "KSC-V",
    ]),
    ("Adobe-Japan1-7", [
        "83pv-RKSJ-H",
        "90ms-RKSJ-H", "90ms-RKSJ-V", "90msp-RKSJ-H", "90msp-RKSJ-V",
        "90pv-RKSJ-H", "90pv-RKSJ-V",
        "Add-RKSJ-H", "Add-RKSJ-V",
        "EUC-H", "EUC-V",
        "Ext-RKSJ-H", "Ext-RKSJ-V",
        "H", "V",
        "UniJIS-UCS2-H", "UniJIS-UCS2-V", "UniJIS-UCS2-HW-H", "UniJIS-UCS2-HW-V",
        "UniJIS-UTF16-H", "UniJIS-UTF16-V",
        "UniJIS2004-UTF16-H", "UniJIS2004-UTF16-V",
        "78-EUC-H", "78-EUC-V", "78-RKSJ-H", "78-RKSJ-V", "78ms-RKSJ-H", "78ms-RKSJ-V",
        "78-H", "78-V", "Add-H", "Add-V", "Ext-H", "Ext-V", "RKSJ-H", "RKSJ-V",
    ]),
]

BASE_URL = "https://raw.githubusercontent.com/adobe-type-tools/cmap-resources/master"


def fetch_cmap(cache_dir, col, name):
    path = os.path.join(cache_dir, name)
    if os.path.exists(path):
        with open(path, "rb") as f:
            return name, f.read()
    url = f"{BASE_URL}/{col}/CMap/{name}"
    req = urllib.request.Request(url, headers={"User-Agent": "zpdf-cmap-builder"})
    with urllib.request.urlopen(req, timeout=25) as resp:
        data = resp.read()
    with open(path, "wb") as f:
        f.write(data)
    return name, data


def parse_cmap(text):
    usecmap = None
    m = re.search(r"/([^\s]+)\s+usecmap", text)
    if m:
        usecmap = m.group(1)
    wmode = 0
    m = re.search(r"/WMode\s+(\d+)\s+def", text)
    if m:
        wmode = int(m.group(1))
    codes = []
    for blk in re.findall(r"begincodespacerange(.*?)endcodespacerange", text, re.S):
        for a, b in re.findall(r"<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>", blk):
            ln = len(a) // 2
            assert 1 <= ln <= 4 and len(a) == len(b)
            codes.append((ln, int(a, 16), int(b, 16)))
    cids = []
    for blk in re.findall(r"begincidrange(.*?)endcidrange", text, re.S):
        for a, b, c in re.findall(r"<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*(\d+)", blk):
            ln = len(a) // 2
            lo, hi, cid = int(a, 16), int(b, 16), int(c)
            if 1 <= ln <= 4 and lo <= hi:
                cids.append((ln, lo, hi, cid))
    for blk in re.findall(r"begincidchar(.*?)endcidchar", text, re.S):
        for a, c in re.findall(r"<([0-9A-Fa-f]+)>\s*(\d+)", blk):
            ln = len(a) // 2
            v, cid = int(a, 16), int(c)
            if 1 <= ln <= 4:
                cids.append((ln, v, v, cid))
    # Ordenar por (len, lo), resolver solapes conservando el primero y fusionar contiguos.
    by_len = {1: [], 2: [], 3: [], 4: []}
    for ln, lo, hi, cid in cids:
        by_len[ln].append((lo, hi, cid))
    for ln in (1, 2, 3, 4):
        arr = sorted(by_len[ln], key=lambda x: x[0])
        merged = []
        for lo, hi, cid in arr:
            if merged:
                plo, phi, pcid = merged[-1]
                if lo <= phi:
                    if hi <= phi:
                        continue
                    adv = (phi + 1) - lo
                    lo = phi + 1
                    cid += adv
                if lo == phi + 1 and cid == pcid + (phi - plo + 1):
                    merged[-1] = (plo, hi, pcid)
                    continue
            merged.append((lo, hi, cid))
        by_len[ln] = merged
    return usecmap, wmode, codes, by_len


def put_uleb(buf, v):
    assert v >= 0
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            buf.append(b | 0x80)
        else:
            buf.append(b)
            break


def encode_chunk(codes, by_len):
    b = bytearray()
    b += struct.pack("<H", len(codes))
    for ln, lo, hi in codes:
        b += struct.pack("<BII", ln, lo, hi)
    for ln in (1, 2, 3, 4):
        arr = by_len[ln]
        b += struct.pack("<I", len(arr))
        prev_hi = 0
        prev_cid_end = 0
        for idx, (lo, hi, cid) in enumerate(arr):
            dlo = lo if idx == 0 else (lo - prev_hi)
            assert dlo >= (0 if idx == 0 else 1)
            put_uleb(b, dlo)
            put_uleb(b, hi - lo)
            dc = cid - prev_cid_end
            zz = (dc << 1) if dc >= 0 else ((-dc << 1) - 1)
            put_uleb(b, zz)
            prev_hi = hi
            prev_cid_end = cid + (hi - lo)
    return bytes(b)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cache", default=".cmap-cache")
    ap.add_argument("--out", default=os.path.join("src", "render", "predefined_cmaps.bin"))
    args = ap.parse_args()
    os.makedirs(args.cache, exist_ok=True)
    jobs = [(col, name) for col, names in CMAPS for name in names]
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as ex:
        raw_map = dict(ex.map(lambda j: fetch_cmap(args.cache, j[0], j[1]), jobs))

    names = sorted(raw_map.keys())
    name_to_idx = {n: i for i, n in enumerate(names)}
    parsed = {n: parse_cmap(raw_map[n].decode("latin1")) for n in names}

    name_blob = bytearray()
    name_offs = []
    chunks = []
    for n in names:
        nb = n.encode("ascii")
        name_offs.append((len(name_blob), len(nb)))
        name_blob += nb
        uc, wm, codes, by_len = parsed[n]
        raw_chunk = encode_chunk(codes, by_len)
        co = zlib.compressobj(9, zlib.DEFLATED, -15)
        comp = co.compress(raw_chunk) + co.flush()
        parent_idx = name_to_idx[uc] if uc else 0xFFFF
        chunks.append((wm, parent_idx, comp, len(raw_chunk)))

    header_size = 6 + len(names) * 20 + len(name_blob)
    out = bytearray()
    out += b"ZCM1"
    out += struct.pack("<H", len(names))
    cur_off = header_size
    for (noff, nlen), (wm, parent_idx, comp, raw_len) in zip(name_offs, chunks):
        out += struct.pack("<HBBHHIII", noff, nlen, 1 if wm else 0, parent_idx, 0, cur_off, len(comp), raw_len)
        cur_off += len(comp)
    out += name_blob
    for _, _, comp, _ in chunks:
        out += comp

    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out, "wb") as f:
        f.write(out)
    print(f"Wrote {args.out}: {len(names)} CMaps, {len(out)} bytes ({len(out)/1024:.1f} KiB)")


if __name__ == "__main__":
    main()
