#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
arm64e PAC 后处理第三版（clang19 / ld64 956 构建的 iOS 二进制）。

与 Xcode 官方构建产物逐指针对比得出的完整签名规格（均为实测）：

1. __DATA_CONST,__cfstring 的 isa
   plain bind -> auth bind24: div=0x6AE1, addrDiv=1, key=2 (IA)

2. __DATA,__objc_data 每个 class_t (0x28 步进):
      isa       (0x00)  div=0x6AE1, addrDiv=1, key=2
      superclass(0x08)  div=0xB5AB, addrDiv=1, key=2
      ro        (0x20)  div=0x61F8, addrDiv=1, key=2
   （clang19 无 -fptrauth-objc-class-ro 选项，只能链接后补）

3. __DATA_CONST,__const 中的 block literal isa
   plain bind -> auth bind24: div=0x6AE1, addrDiv=1, key=2
   结构校验：+0x10 invoke 是指向 __TEXT,__text 的 rebase（plain 或 auth），
             +0x18 descriptor 是指向 __DATA_CONST,__const 的 rebase/bind，
             +0x08 flags==0x50000000（全局 block）。

4. 主可执行文件（__TEXT vmaddr != 0，即 __PAGEZERO 为 4GB）:
   plain rebase 的 33 位 target 是「从地址 0 起算的全量偏移」（带 bit32），
   ld64 956 与 Apple 工具链一致，dyld 同样解读 —— 不要改。
   auth-rebase 的 target 字段只有 32 位，Apple 按相对 Mach 头编码
   （本脚本转换时用 raw & 0xFFFFFFFF 自然得到）。

用法: python3 patch_arm64e.py <macho> [more...]
"""
import struct
import sys

CHAINED = 0x80000034
SEGMENT64 = 0x19

ISA_DIV = 0x6AE1
SUPER_DIV = 0xB5AB
RO_DIV = 0x61F8
AUTH_KEY = 2  # IA

BLOCK_GLOBAL_FLAGS = 0x50000000


def u16(d, o):
    return struct.unpack_from("<H", d, o)[0]


def u32(d, o):
    return struct.unpack_from("<I", d, o)[0]


def u64(d, o):
    return struct.unpack_from("<Q", d, o)[0]


def encode_auth_bind24(ordinal, diversity, next_delta):
    return ((ordinal & 0xFFFFFF)
            | (0 << 24)
            | ((diversity & 0xFFFF) << 32)
            | (1 << 48)          # addrDiv
            | (AUTH_KEY << 49)
            | ((next_delta & 0x7FF) << 51)
            | (1 << 62)          # bind
            | (1 << 63))         # auth


def encode_auth_rebase24(target, diversity, next_delta):
    return ((target & 0xFFFFFFFF)
            | ((diversity & 0xFFFF) << 32)
            | (1 << 48)
            | (AUTH_KEY << 49)
            | ((next_delta & 0x7FF) << 51)
            | (0 << 62)
            | (1 << 63))


def collect_segments(d, off):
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
    return segs, fixups


def section_of(segs, fo):
    for name, _vmaddr, _vmsize, _fo, secs in segs:
        for sname, sstart, size in secs:
            if sstart <= fo < sstart + size:
                return "%s,%s" % (name, sname), sstart
    return None, None


def patch_slice(d, off):
    segs, fixups = collect_segments(d, off)
    if fixups is None:
        print("  [warn] 无 chained fixups，跳过")
        return {}

    text_vmaddr = next((vmaddr for name, vmaddr, _v, _f, _s in segs
                        if name == "__TEXT"), 0)
    is_main_exec = text_vmaddr != 0

    base = off + fixups
    starts_off = u32(d, base + 4)
    seg_count = u32(d, base + starts_off)

    def vm_to_file(vm_offset):
        for name, vmaddr, vmsize, fo, _secs in segs:
            if vmaddr <= vm_offset < vmaddr + vmsize:
                return fo + (vm_offset - vmaddr)
        return None

    # 第一遍：收集 fixup 指针 (kind, target)
    ptrs = {}
    for si in range(seg_count):
        so = u32(d, base + starts_off + 4 + si * 4)
        if so == 0:
            continue
        sb = base + starts_off + so
        _size, page_size, pf, seg_vmoff, _mv, page_count = \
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
                kind = ("auth-" if auth else "plain-") + \
                    ("bind" if bind else "rebase")
                if not bind:
                    # auth-rebase 的 target 字段是 32 位，plain rebase 是 33 位
                    target = (raw & 0xFFFFFFFF) if auth \
                        else (raw & 0x1FFFFFFFF)
                else:
                    target = None
                ptrs[cur] = (kind, target)
                if nxt == 0:
                    break
                cur += 8 * nxt

    stats = {"cf": 0, "isa": 0, "super": 0, "ro": 0, "blockisa": 0}

    # 第二遍：按位置改写。
    # 注意：plain rebase 的 33 位全量 target（含 bit32）是 ld64 956 与 Apple
    # 工具链一致的约定，dyld 按「从地址 0」解读，不要动它。
    # auth-rebase 的 target 字段只有 32 位，按「相对 Mach 头」编码
    # （即 raw & 0xFFFFFFFF），与上游一致。
    for cur in sorted(ptrs):
        raw = u64(d, cur)
        bind = (raw >> 62) & 1
        auth = (raw >> 63) & 1
        nxt = (raw >> 51) & 0x7FF
        sec, sec_start = section_of(segs, cur)

        if sec and sec.endswith("__cfstring"):
            if bind and not auth and (cur - sec_start) % 0x20 == 0:
                d[cur:cur + 8] = struct.pack(
                    "<Q", encode_auth_bind24(raw & 0xFFFFFF, ISA_DIV, nxt))
                stats["cf"] += 1
            continue

        if sec and sec.endswith("__objc_data"):
            rel = cur - sec_start
            slot = rel % 0x28
            if slot not in (0x00, 0x08, 0x20):
                continue
            if slot == 0x00:
                div = ISA_DIV
            elif slot == 0x08:
                div = SUPER_DIV
            else:
                div = RO_DIV
            if not auth:
                if bind:
                    d[cur:cur + 8] = struct.pack(
                        "<Q", encode_auth_bind24(raw & 0xFFFFFF, div, nxt))
                else:
                    d[cur:cur + 8] = struct.pack(
                        "<Q", encode_auth_rebase24(raw & 0xFFFFFFFF, div, nxt))
                stats["isa" if slot == 0 else
                      "super" if slot == 8 else "ro"] += 1
            continue

        if sec == "__DATA_CONST,__const" and bind and not auth:
            flags = u32(d, cur + 8)
            if flags != BLOCK_GLOBAL_FLAGS:
                continue
            k1, t1 = ptrs.get(cur + 0x10, (None, None))
            k2, t2 = ptrs.get(cur + 0x18, (None, None))
            invoke_ok = False
            if k1 in ("plain-rebase", "auth-rebase") and t1 is not None:
                f1 = vm_to_file(t1 if not is_main_exec
                                else (t1 & 0xFFFFFFFF) | text_vmaddr)
                if f1 is not None:
                    s1, _ = section_of(segs, f1)
                    invoke_ok = s1 == "__TEXT,__text"
            desc_ok = False
            if k2 in ("plain-rebase", "auth-rebase", "plain-bind", "auth-bind"):
                if t2 is not None:
                    f2 = vm_to_file(t2 if not is_main_exec
                                    else (t2 & 0xFFFFFFFF) | text_vmaddr)
                    if f2 is not None:
                        s2, _ = section_of(segs, f2)
                        desc_ok = s2 == "__DATA_CONST,__const"
                else:
                    desc_ok = True
            if invoke_ok and desc_ok:
                d[cur:cur + 8] = struct.pack(
                    "<Q", encode_auth_bind24(raw & 0xFFFF, ISA_DIV, nxt))
                stats["blockisa"] += 1

    return stats


def main(path):
    d = bytearray(open(path, "rb").read())
    if struct.unpack_from(">I", d, 0)[0] != 0xCAFEBABE:
        print("  跳过（不是 FAT）:", path)
        return 0

    total = {"cf": 0, "isa": 0, "super": 0, "ro": 0, "blockisa": 0}
    nfat = struct.unpack_from(">I", d, 4)[0]
    for i in range(nfat):
        ct, sub, off, _sz, _al = struct.unpack_from(">IIIII", d, 8 + i * 20)
        if ct != 0x0100000C or sub != 0x80000002:
            continue
        st = patch_slice(d, off)
        for k in total:
            total[k] += st.get(k, 0)

    open(path, "wb").write(bytes(d))
    print("  %s: cfstring=%d isa=%d super=%d ro=%d blockisa=%d"
          % (path.split("/")[-1], total["cf"], total["isa"], total["super"],
             total["ro"], total["blockisa"]))
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("usage: patch_arm64e.py <macho> [more...]")
        sys.exit(2)
    rc = 0
    for p in sys.argv[1:]:
        rc |= main(p)
    sys.exit(rc)
