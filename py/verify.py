"""
Diff a DUT-produced $writememh hex file against an expected hex file.

Usage:
  python3 verify.py EXPECTED.hex ACTUAL.hex [--label LABEL]

Exit status:
  0  byte-for-byte match
  1  mismatch (diff is printed; first 16 differing offsets shown)
  2  argument / file error
"""

from __future__ import annotations

import argparse
import sys


def _read_hex(path: str) -> bytes:
    out = bytearray()
    with open(path) as f:
        for lineno, line in enumerate(f, 1):
            s = line.strip()
            if not s or s.startswith("//") or s.startswith("#"):
                continue
            # $writememh sometimes emits @ADDR address markers; skip them.
            if s.startswith("@"):
                continue
            # Accept either single-byte or whitespace-separated tokens.
            for tok in s.split():
                try:
                    out.append(int(tok, 16))
                except ValueError as e:
                    raise ValueError(f"{path}:{lineno}: bad hex token {tok!r}") from e
    return bytes(out)


def _main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="verify")
    ap.add_argument("expected")
    ap.add_argument("actual")
    ap.add_argument("--label", default="diff")
    args = ap.parse_args(argv)

    try:
        exp = _read_hex(args.expected)
        act = _read_hex(args.actual)
    except (OSError, ValueError) as e:
        print(f"[{args.label}] error: {e}", file=sys.stderr)
        return 2

    if exp == act:
        print(f"[{args.label}] OK ({len(exp)} bytes match)")
        return 0

    n = max(len(exp), len(act))
    diffs = []
    for i in range(n):
        e = exp[i] if i < len(exp) else None
        a = act[i] if i < len(act) else None
        if e != a:
            diffs.append((i, e, a))

    print(f"[{args.label}] MISMATCH: {len(diffs)} differing byte(s) "
          f"(expected len={len(exp)}, actual len={len(act)})", file=sys.stderr)
    for i, e, a in diffs[:16]:
        es = "--" if e is None else f"{e:02X}"
        as_ = "--" if a is None else f"{a:02X}"
        print(f"  offset 0x{i:04X}: expected {es}, actual {as_}", file=sys.stderr)
    if len(diffs) > 16:
        print(f"  ... and {len(diffs) - 16} more", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))
