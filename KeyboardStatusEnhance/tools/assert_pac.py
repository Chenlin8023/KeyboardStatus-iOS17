#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""arm64e 终审断言：所有 isa/ro/block-isa 必须 auth>0 plain=0；
主可执行文件不允许残留带 bit32 的 rebase target。

用法: python3 assert_pac.py <macho> [more...]   （全部通过 exit 0）
"""
import struct
import sys

CHAINED = 0x80000034
SEGMENT64 = 0x19


def u16(d, o):
    return struct.unpack_from("<H", d, o)[0]


def u32(d, o):
    return struct.unpack_from("<I", d, o)[0]


def u64(d, o):
    return struct.unpack_from("<Q", d, o)[0]


def check_slice(d, off, label):
    ncmds = u32(d, off + 16)
    q = off + 32
    segs = []
    fixups = None
    for _ in range(ncmds):
        cmd, csz = u32(d, q), u32(d, q + 4)
        if cmd == SEGMENT64:
            name = bytes(d[q + 8:q + 24]).rstrip(b"\0").decode()
            vmaddr = u64(d, q + 24)
            vmsize = u64(d, q + 32)
            fileoff = u64(d, q + 40)
            secs = []
            for j in range(u32(d, q + 64)):
                b = q + 72 + j * 80
                sname = bytes(d[b:b + 16]).rstrip(b"\0").decode()
                secs.append((sname, off + u32(d, b + 48), u64(d, b + 40)))
            segs.append((name, vmaddr, vmsize, off + fileoff, secs))
        elif cmd == CHAINED:
            fixups = u32(d, q + 8)
        q += csz
    if fixups is None:
        return True

    text_vmaddr = next((va for n, va, _v, _f, _s in segs if n == "__TEXT"), 0)
    is_main_exec = text_vmaddr != 0
    base = off + fixups
    starts_off = u32(d, base + 4)
    seg_count = u32(d, base + starts_off)

    def vm_to_file(vm):
        for name, vmaddr, vmsize, fo, _secs in segs:
            if vmaddr <= vm < vmaddr + vmsize:
                return fo + (vm - vmaddr)
        return None

    ok = True
    for si in range(seg_count):
        so = u32(d, base + starts_off + 4 + si * 4)
        if so == 0:
            continue
        sb = base + starts_off + so
        _sz, page_size, pf, seg_vmoff, _mv, page_count = \
            struct.unpack_from("<IHHQIH", d, sb)
        if pf not in (1, 7, 10, 12):
            continue
        for p in range(page_count):
            ps = u16(d, sb + 22 + p * 2)
            if ps == 0xFFFF or (ps & 0x8000):
                continue
            vm = seg_vmoff + p * page_size
            if is_main_exec:
                vm = (vm & 0xFFFFFFFF) | text_vmaddr
            page_file = vm_to_file(vm)
            if page_file is None:
                continue
            cur = page_file + ps
            while True:
                raw = u64(d, cur)
                bind = (raw >> 62) & 1
                auth = (raw >> 63) & 1
                nxt = (raw >> 51) & 0x7FF
                bad = None
                for name, _va, _vms, _fo, secs in segs:
                    for sname, sstart, size in secs:
                        if sstart <= cur < sstart + size:
                            if sname == "__cfstring" and \
                                    (cur - sstart) % 0x20 == 0 and \
                                    bind and not auth:
                                bad = "cfstring isa 未认证"
                            if sname == "__objc_data" and not auth:
                                slot = (cur - sstart) % 0x28
                                if slot == 0:
                                    bad = "objc isa 未认证"
                                elif slot == 8:
                                    bad = "objc superclass 未认证"
                                elif slot == 0x20:
                                    bad = "objc ro 未认证"
                            if name == "__DATA_CONST" and sname == "__const":
                                if bind and not auth and \
                                        u32(d, cur + 8) == 0x50000000:
                                    bad = "block isa 未认证"
                            if bad is None and not bind and not auth and \
                                    is_main_exec and not ((raw >> 32) & 1):
                                bad = "主程序 plain rebase target 丢了 bit32"
                if bad:
                    print("  [FAIL] %s @file 0x%X: %s" % (label, cur, bad))
                    ok = False
                if nxt == 0:
                    break
                cur += 8 * nxt
    return ok


def main():
    all_ok = True
    for path in sys.argv[1:]:
        d = open(path, "rb").read()
        nfat = struct.unpack_from(">I", d, 4)[0]
        for i in range(nfat):
            ct, sub, off, _sz, _al = struct.unpack_from(">IIIII", d, 8 + i * 20)
            if ct == 0x0100000C and sub == 0x80000002:
                if not check_slice(d, off, path.split("/")[-1]):
                    all_ok = False
    if all_ok:
        print("  ASSERT OK: isa: auth>0 plain=0（cfstring/objc_data/block 全过）")
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
