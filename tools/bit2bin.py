#!/usr/bin/env python3
"""Convert a Vivado .bit into the .bin that /dev/xdevcfg of the lab image loads (docs/v3-build-and-board-ubuntu.md section 6).

author: Olimjon Mirzayusupov

Does what bootgen -process_bitstream bin does, without Vivado: drops the .bit header and byte-reverses every 32-bit
word, so the sync word reads 66 55 99 aa. Vivado's write_bitstream -bin_file keeps the .bit order (aa 99 55 66);
the swapped form is the one that loaded on 2026-12-26 (prog_done 1).

usage: tools/bit2bin.py <in.bit> <out.bin>   prints the header fields (design, part, date, time) and the size
"""
import struct
import sys


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    d = open(sys.argv[1], 'rb').read()
    n = struct.unpack('>H', d[0:2])[0]
    i = 2 + n + 2  # first field, then the 16-bit 0x0001
    names = {'a': 'design', 'b': 'part', 'c': 'date', 'd': 'time'}
    while True:
        key = chr(d[i])
        i += 1
        if key == 'e':  # the bitstream itself, 32-bit length
            ln = struct.unpack('>I', d[i:i + 4])[0]
            i += 4
            break
        ln = struct.unpack('>H', d[i:i + 2])[0]
        i += 2
        value = d[i:i + ln].rstrip(b'\0').decode().strip()  # outside the f-string: a backslash there needs Python 3.12
        print(f"{names.get(key, key)}: {value}")
        i += ln
    raw = d[i:i + ln]
    if len(raw) != ln or ln % 4:
        sys.exit(f"truncated or odd bitstream: {len(raw)} of {ln} bytes")
    if b'\xaa\x99\x55\x66' not in raw[:256]:
        sys.exit("no sync word aa995566 near the start: not a .bit, or already swapped")
    out = b''.join(raw[j:j + 4][::-1] for j in range(0, ln, 4))
    open(sys.argv[2], 'wb').write(out)
    print(f"wrote {ln} bytes, sync word now 66 55 99 aa")


if __name__ == '__main__':
    main()
