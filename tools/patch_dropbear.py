# Patches a bcm53xx (ARM) dropbear binary so its SSH ident string reads
# SSH-2.0-OpenSSH_8.2p1 instead of SSH-2.0-dropbear. Offsets are valid ONLY
# for the exact dropbear build shipped with coolsnowwolf/lede master at the
# time of writing (size 197111 bytes); every step asserts before writing,
# so the script fails safely on any other build. Re-run against the new
# dropbear.orig after lede updates the dropbear package.
import struct, hashlib

src = 'C:/Users/yqlxp/Desktop/K3/kylin-mode/dropbear.orig'
dst = 'C:/Users/yqlxp/Desktop/K3/kylin-mode/dropbear.patched'
f = bytearray(open(src, 'rb').read())

IDENT = b'SSH-2.0-OpenSSH_8.2p1'          # 21 chars, replaces old 16-char "SSH-2.0-dropbear"
WIRE = IDENT + b'\r\n'                    # 23 bytes on the wire
BANNER = WIRE + b'\x00'                   # 24 bytes incl. NUL
NEW_ADDR = 0x2ea00                        # zero padding right after the RX segment (same page)
assert len(IDENT) == 21 and len(WIRE) == 23 and len(BANNER) == 24
assert f[NEW_ADDR:NEW_ADDR + len(BANNER)] == b'\x00' * len(BANNER)
f[NEW_ADDR:NEW_ADDR + len(BANNER)] = BANNER
NEW_END = NEW_ADDR + len(BANNER)

# (literal word file offset, address of the "add r1, pc, r1" that consumes it)
LITS = (
    (0xb42c, 0xb2ec),   # ref to "SSH-2.0-dropbear" (hash, client branch)
    (0xb438, 0xb3c8),   # ref to "SSH-2.0-dropbear" (hash, server branch)
    (0xc244, 0xc230),   # ref to "SSH-2.0-dropbear\r\n" (server ident on wire)
)
for lit_off, add_addr in LITS:
    old = struct.unpack_from('<I', f, lit_off)[0]
    assert (add_addr + 8 + old) & 0xffffffff in (0x2909d, 0x292c5), (hex(lit_off), hex(old))
    new = (NEW_ADDR - (add_addr + 8)) & 0xffffffff
    struct.pack_into('<I', f, lit_off, new)
    print('patched lit @%s: %#x -> %#x' % (hex(lit_off), old, new))

# hardcoded lengths: hash calls mov r2,#0x10 (16) -> 21 (0x15);
# wire send call mov r2,#0x12 (18) -> 23 (0x17)
for ins_off, old_w, new_w in (
        (0xb2e4, 0xE3A02010, 0xE3A02015),
        (0xb3c0, 0xE3A02010, 0xE3A02015),
        (0xc224, 0xE3A02012, 0xE3A02017)):
    w = struct.unpack_from('<I', f, ins_off)[0]
    assert w == old_w, (hex(ins_off), hex(w))
    struct.pack_into('<I', f, ins_off, new_w)
    print('patched len instr @%s: %#x -> %#x' % (hex(ins_off), w, new_w))

# allocate room for the longer ident buffer: mov r0, #0x13 (19) -> #0x18 (24)
w = struct.unpack_from('<I', f, 0xc21c)[0]
assert w == 0xE3A00013, hex(w)
struct.pack_into('<I', f, 0xc21c, 0xE3A00018)
print('patched alloc size @0xc21c: %#x -> 0xe3a00018' % w)

# kexhashbuf_len includes local_ident_len (16) folded into constant 0xb80 + 9;
# bump the +9 to +14 so the buffer grows by 5 bytes for the 21-byte ident.
w = struct.unpack_from('<I', f, 0xb2c0)[0]
assert w == 0xE2833009, hex(w)
struct.pack_into('<I', f, 0xb2c0, 0xE283300E)
print('patched kexhashbuf alloc @0xb2c0: %#x -> 0xe283300e' % w)

# extend PT_LOAD[2] (RX) filesz/memsz so the string is inside the segment
phoff = 0x34
assert struct.unpack_from('<H', f, 0x2c)[0] == 7
p2 = phoff + 2 * 32
p_filesz, p_memsz = struct.unpack_from('<II', f, p2 + 16)
assert p_filesz == p_memsz == 0x2e990
struct.pack_into('<II', f, p2 + 16, NEW_END, NEW_END)
print('PT_LOAD[2] filesz/memsz: 0x2e990 -> %#x' % NEW_END)

assert len(f) == 197111
open(dst, 'wb').write(f)
print('written', dst, 'sha256', hashlib.sha256(f).hexdigest())
