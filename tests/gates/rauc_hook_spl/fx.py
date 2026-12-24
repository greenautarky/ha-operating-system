#!/usr/bin/env python3
"""Fixture helper of tests/gates/rauc_hook_spl (stdlib only; run with python3 -I).

  mkimg <file> <size> <seed>        spl.img stand-in: random boot code [0,440), zeros
                                    [440,512), random [512,32768) and a 1.5 MiB blob at
                                    32768, zeros after it, a non-zero LAST byte
  flip <file> <offset>              xor one byte with 0xff
  cut <file> <label> <img>          the bytes the hook is allowed to write, zeroed:
                                    prints sha256 of everything ELSE on <file>
  region <file> <label> <img>       "equal" when the hook's ranges on <file> equal <img>
  mtime <file>                      st_mtime_ns
  put <disk> <img> <off> [<len>]    copy img[off:off+len] (to the end without len) to disk at off
"""
import hashlib, os, random, sys


def ranges(label, size):
    return [(32768, size)] if label == "gpt" else [(0, 440), (512, size)]


def main():
    c = sys.argv[1]
    if c == "mkimg":
        path, size, seed = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
        r = random.Random(seed)
        b = bytearray(size)
        b[0:440] = r.randbytes(440)
        b[512:32768] = r.randbytes(32768 - 512)
        blob = min(1536 * 1024, size - 32768 - 4096)
        b[32768:32768 + blob] = r.randbytes(blob)
        b[size - 1] = 0xA5
        open(path, "wb").write(b)
    elif c == "flip":
        with open(sys.argv[2], "r+b") as f:
            o = int(sys.argv[3]); f.seek(o); v = f.read(1); f.seek(o); f.write(bytes([v[0] ^ 0xFF]))
            f.flush(); os.fsync(f.fileno())
    elif c in ("cut", "region"):
        disk, label, img = sys.argv[2], sys.argv[3], sys.argv[4]
        im = open(img, "rb").read()
        d = open(disk, "rb").read()
        rg = ranges(label, len(im))
        if c == "cut":
            d = bytearray(d)
            for a, z in rg:
                d[a:z] = b"\0" * (min(z, len(d)) - a)
            print(hashlib.sha256(bytes(d)).hexdigest())
        else:
            print("equal" if all(d[a:z] == im[a:z] for a, z in rg) else "differ")
    elif c == "put":
        disk, img, off = sys.argv[2], sys.argv[3], int(sys.argv[4])
        im = open(img, "rb").read()
        end = off + int(sys.argv[5]) if len(sys.argv) > 5 else len(im)
        with open(disk, "r+b") as f:
            f.seek(off); f.write(im[off:end]); f.flush(); os.fsync(f.fileno())
    elif c == "mtime":
        print(os.stat(sys.argv[2]).st_mtime_ns)


main()
