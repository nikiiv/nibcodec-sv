"""
Apple II DOS 3.3 16-sector GCR nibble/denibble codec (golden reference).

Pure-Python, no third-party deps. The encode/decode here is the source of truth
that the SystemVerilog modules in rtl/ are checked against.

Frame layout (one full RWTS-visible sector):

  [ leading sync   ] FF * LEAD_SYNC
  [ addr prologue  ] D5 AA 96
  [ vol  (4-and-4) ] 2 bytes
  [ trk  (4-and-4) ] 2 bytes
  [ sec  (4-and-4) ] 2 bytes
  [ chk  (4-and-4) ] 2 bytes   chk = vol ^ trk ^ sec
  [ addr epilogue  ] DE AA EB
  [ inter sync     ] FF * INTER_SYNC
  [ data prologue  ] D5 AA AD
  [ 343 GCR bytes  ] 342 chained 6-and-2 values + 1 checksum, all via xlate table
  [ data epilogue  ] DE AA EB
  [ trailing sync  ] FF * TAIL_SYNC

CLI:
  python3 nib_codec.py --selftest [N]       run round-trip on N random tuples
  python3 nib_codec.py --dump               dump one example frame as hex
"""

from __future__ import annotations

import argparse
import random
import sys
from dataclasses import dataclass


# -----------------------------------------------------------------------------
# Constants
# -----------------------------------------------------------------------------

ADDR_PROLOGUE = b"\xD5\xAA\x96"
ADDR_EPILOGUE = b"\xDE\xAA\xEB"
DATA_PROLOGUE = b"\xD5\xAA\xAD"
DATA_EPILOGUE = b"\xDE\xAA\xEB"

ADDR_FIELD_SIZE = 14   # 3 + 8 + 3
DATA_FIELD_SIZE = 349  # 3 + 343 + 3

# 64-entry "disk byte" translation table. Each entry has the high bit set and
# no two consecutive zero bits. Indexed by 6-bit value (0..63).
GCR_TABLE = bytes([
    0x96, 0x97, 0x9A, 0x9B, 0x9D, 0x9E, 0x9F, 0xA6,
    0xA7, 0xAB, 0xAC, 0xAD, 0xAE, 0xAF, 0xB2, 0xB3,
    0xB4, 0xB5, 0xB6, 0xB7, 0xB9, 0xBA, 0xBB, 0xBC,
    0xBD, 0xBE, 0xBF, 0xCB, 0xCD, 0xCE, 0xCF, 0xD3,
    0xD6, 0xD7, 0xD9, 0xDA, 0xDB, 0xDC, 0xDD, 0xDE,
    0xDF, 0xE5, 0xE6, 0xE7, 0xE9, 0xEA, 0xEB, 0xEC,
    0xED, 0xEE, 0xEF, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6,
    0xF7, 0xF9, 0xFA, 0xFB, 0xFC, 0xFD, 0xFE, 0xFF,
])

# 256-entry inverse table. GCR_INVERSE[disk_byte] = 6-bit value, or None if the
# byte is not a valid disk byte.
GCR_INVERSE: list[int | None] = [None] * 256
for _i, _b in enumerate(GCR_TABLE):
    GCR_INVERSE[_b] = _i


class NibError(Exception):
    """Raised when a nibblized frame is malformed."""


# -----------------------------------------------------------------------------
# 4-and-4 (used for the address field)
# -----------------------------------------------------------------------------

def encode_4and4(x: int) -> bytes:
    """Encode one byte as two 'self-sync masked' bytes."""
    if not 0 <= x <= 0xFF:
        raise ValueError(f"4-and-4 input out of range: {x}")
    return bytes([((x >> 1) | 0xAA) & 0xFF, (x | 0xAA) & 0xFF])


def decode_4and4(b0: int, b1: int) -> int:
    """Decode two 4-and-4 bytes back to one. Raises if self-sync mask broken."""
    if (b0 & 0xAA) != 0xAA or (b1 & 0xAA) != 0xAA:
        raise NibError(f"4-and-4 mask violation: {b0:02X} {b1:02X}")
    return (((b0 << 1) | 1) & b1) & 0xFF


# -----------------------------------------------------------------------------
# 6-and-2 data field
# -----------------------------------------------------------------------------

def _split_6and2(payload: bytes) -> tuple[list[int], list[int]]:
    """Return (secondary[86], primary[256]) per Apple II GCR layout."""
    if len(payload) != 256:
        raise ValueError(f"payload must be 256 bytes, got {len(payload)}")

    primary = [b >> 2 for b in payload]  # high 6 bits

    secondary = [0] * 86
    for i in range(256):
        idx = i % 86
        shift = (i // 86) * 2  # 0, 2, or 4
        lo2 = payload[i] & 0x03
        # Bit-reverse the 2-bit field: 00->00 01->10 10->01 11->11
        rev = ((lo2 & 1) << 1) | ((lo2 & 2) >> 1)
        secondary[idx] |= rev << shift

    return secondary, primary


def _merge_6and2(secondary: list[int], primary: list[int]) -> bytes:
    """Inverse of _split_6and2."""
    out = bytearray(256)
    for i in range(256):
        idx = i % 86
        shift = (i // 86) * 2
        rev = (secondary[idx] >> shift) & 0x03
        lo2 = ((rev & 1) << 1) | ((rev & 2) >> 1)
        out[i] = ((primary[i] & 0x3F) << 2) | lo2
    return bytes(out)


def _raw_stream(secondary: list[int], primary: list[int]) -> list[int]:
    """Build the 342 pre-checksum 6-bit values in disk write order.

    Order: secondary[85..0] then primary[255..0] (descending index in both).
    """
    raw = []
    for i in range(85, -1, -1):
        raw.append(secondary[i] & 0x3F)
    for i in range(255, -1, -1):
        raw.append(primary[i] & 0x3F)
    return raw


def _xor_chain_encode(raw: list[int]) -> list[int]:
    """Apply the consecutive-delta XOR chain used by DOS 3.3 WRITE16.

    Returns 343 6-bit values: 342 chained deltas + 1 checksum (= last raw value).
    """
    chained = []
    prev = 0
    for v in raw:
        chained.append((v ^ prev) & 0x3F)
        prev = v  # NB: prev tracks the raw value, not the emitted delta
    chained.append(prev & 0x3F)  # checksum byte
    return chained


def _xor_chain_decode(chained: list[int]) -> list[int]:
    """Inverse of _xor_chain_encode. Raises on checksum mismatch."""
    if len(chained) != 343:
        raise NibError(f"chained stream must be 343 values, got {len(chained)}")
    raw = []
    prev = 0
    for c in chained[:-1]:
        v = (c ^ prev) & 0x3F
        raw.append(v)
        prev = v
    checksum = chained[-1]
    if checksum != prev:
        raise NibError(
            f"data checksum mismatch: stored 0x{checksum:02X} "
            f"vs computed 0x{prev:02X}"
        )
    return raw


def encode_data_field(payload: bytes) -> bytes:
    """Encode 256 logical bytes to a 349-byte data field (with prologue+epilogue)."""
    secondary, primary = _split_6and2(payload)
    raw = _raw_stream(secondary, primary)
    chained = _xor_chain_encode(raw)
    body = bytes(GCR_TABLE[c] for c in chained)
    return DATA_PROLOGUE + body + DATA_EPILOGUE


def decode_data_field(field: bytes) -> bytes:
    """Decode a 349-byte data field back to 256 logical bytes. Raises on error."""
    if len(field) != DATA_FIELD_SIZE:
        raise NibError(f"data field must be {DATA_FIELD_SIZE} bytes, got {len(field)}")
    if field[:3] != DATA_PROLOGUE:
        raise NibError(f"bad data prologue: {field[:3].hex()}")
    if field[-3:] != DATA_EPILOGUE:
        raise NibError(f"bad data epilogue: {field[-3:].hex()}")

    chained = []
    for b in field[3:3 + 343]:
        v = GCR_INVERSE[b]
        if v is None:
            raise NibError(f"invalid disk byte 0x{b:02X}")
        chained.append(v)

    raw = _xor_chain_decode(chained)

    secondary = [0] * 86
    primary = [0] * 256
    idx = 0
    for i in range(85, -1, -1):
        secondary[i] = raw[idx]
        idx += 1
    for i in range(255, -1, -1):
        primary[i] = raw[idx]
        idx += 1

    return _merge_6and2(secondary, primary)


# -----------------------------------------------------------------------------
# Address field
# -----------------------------------------------------------------------------

def encode_addr_field(volume: int, track: int, sector: int) -> bytes:
    """Build the 14-byte address field including prologue and epilogue."""
    for name, val in (("volume", volume), ("track", track), ("sector", sector)):
        if not 0 <= val <= 0xFF:
            raise ValueError(f"{name} out of range: {val}")
    chk = volume ^ track ^ sector
    return (
        ADDR_PROLOGUE
        + encode_4and4(volume)
        + encode_4and4(track)
        + encode_4and4(sector)
        + encode_4and4(chk)
        + ADDR_EPILOGUE
    )


def decode_addr_field(field: bytes) -> tuple[int, int, int]:
    """Decode a 14-byte address field. Returns (volume, track, sector). Raises on error."""
    if len(field) != ADDR_FIELD_SIZE:
        raise NibError(f"addr field must be {ADDR_FIELD_SIZE} bytes, got {len(field)}")
    if field[:3] != ADDR_PROLOGUE:
        raise NibError(f"bad addr prologue: {field[:3].hex()}")
    if field[-3:] != ADDR_EPILOGUE:
        raise NibError(f"bad addr epilogue: {field[-3:].hex()}")

    vol = decode_4and4(field[3], field[4])
    trk = decode_4and4(field[5], field[6])
    sec = decode_4and4(field[7], field[8])
    chk = decode_4and4(field[9], field[10])
    if (vol ^ trk ^ sec) != chk:
        raise NibError(
            f"addr checksum mismatch: stored 0x{chk:02X} "
            f"vs computed 0x{vol ^ trk ^ sec:02X}"
        )
    return vol, trk, sec


# -----------------------------------------------------------------------------
# Full sector frame
# -----------------------------------------------------------------------------

@dataclass(frozen=True)
class FrameLayout:
    lead_sync: int = 5
    inter_sync: int = 5
    tail_sync: int = 5

    @property
    def nib_size(self) -> int:
        return (
            self.lead_sync
            + ADDR_FIELD_SIZE
            + self.inter_sync
            + DATA_FIELD_SIZE
            + self.tail_sync
        )


DEFAULT_LAYOUT = FrameLayout()


def encode_sector(
    payload: bytes,
    volume: int,
    track: int,
    sector: int,
    layout: FrameLayout = DEFAULT_LAYOUT,
) -> bytes:
    """Build the full RWTS-visible nibblized sector frame."""
    out = bytearray()
    out.extend(b"\xFF" * layout.lead_sync)
    out.extend(encode_addr_field(volume, track, sector))
    out.extend(b"\xFF" * layout.inter_sync)
    out.extend(encode_data_field(payload))
    out.extend(b"\xFF" * layout.tail_sync)
    assert len(out) == layout.nib_size
    return bytes(out)


def decode_sector(frame: bytes) -> tuple[bytes, int, int, int]:
    """Scan a nibblized frame, return (payload, volume, track, sector).

    Tolerates leading sync bytes and inter-field sync of any length, mirroring
    real RWTS behavior. Raises NibError on any malformation.
    """
    # Locate address prologue.
    i = 0
    end = len(frame) - ADDR_FIELD_SIZE
    while i <= end and frame[i:i + 3] != ADDR_PROLOGUE:
        i += 1
    if i > end:
        raise NibError("addr prologue not found")

    addr_field = frame[i:i + ADDR_FIELD_SIZE]
    volume, track, sector = decode_addr_field(addr_field)
    j = i + ADDR_FIELD_SIZE

    # Locate data prologue.
    end = len(frame) - DATA_FIELD_SIZE
    while j <= end and frame[j:j + 3] != DATA_PROLOGUE:
        j += 1
    if j > end:
        raise NibError("data prologue not found")

    data_field = frame[j:j + DATA_FIELD_SIZE]
    payload = decode_data_field(data_field)
    return payload, volume, track, sector


# -----------------------------------------------------------------------------
# Hex helpers (for $readmemh)
# -----------------------------------------------------------------------------

def to_readmemh(buf: bytes) -> str:
    """Format as one hex byte per line, suitable for Verilog $readmemh."""
    return "\n".join(f"{b:02X}" for b in buf) + "\n"


def dump_hex(buf: bytes, width: int = 16) -> str:
    """xxd-style dump for human inspection."""
    lines = []
    for off in range(0, len(buf), width):
        chunk = buf[off:off + width]
        hex_part = " ".join(f"{b:02X}" for b in chunk)
        lines.append(f"{off:04X}  {hex_part}")
    return "\n".join(lines)


# -----------------------------------------------------------------------------
# Self-test
# -----------------------------------------------------------------------------

def _selftest(n: int = 1000, seed: int = 0xA2DEAD) -> None:
    rng = random.Random(seed)

    # Edge cases first.
    edge_payloads = [
        bytes(256),
        bytes([0xFF]) * 256,
        bytes(range(256)),
        bytes([(0x55, 0xAA)[i & 1] for i in range(256)]),
        bytes([(0xAA, 0x55)[i & 1] for i in range(256)]),
    ]
    for payload in edge_payloads:
        for vts in [(0, 0, 0), (0xFE, 0x22, 0x0F), (0xFF, 0xFF, 0xFF)]:
            frame = encode_sector(payload, *vts)
            got_payload, *got_vts = decode_sector(frame)
            assert got_payload == payload
            assert tuple(got_vts) == vts

    # Random tuples.
    for _ in range(n):
        payload = bytes(rng.randrange(256) for _ in range(256))
        volume = rng.randrange(256)
        track = rng.randrange(256)
        sector = rng.randrange(256)
        frame = encode_sector(payload, volume, track, sector)
        got_payload, got_vol, got_trk, got_sec = decode_sector(frame)
        assert got_payload == payload, "payload mismatch"
        assert (got_vol, got_trk, got_sec) == (volume, track, sector), "meta mismatch"

    # Frame length must be deterministic for default layout.
    fl = FrameLayout()
    assert len(encode_sector(bytes(256), 0, 0, 0, fl)) == fl.nib_size == 378

    # 4-and-4 round trip on full byte range.
    for x in range(256):
        b0, b1 = encode_4and4(x)
        assert decode_4and4(b0, b1) == x

    # GCR table sanity: 64 distinct disk bytes, all with high bit set, at most
    # two consecutive zero bits (Apple GCR constraint).
    assert len(GCR_TABLE) == 64
    assert len(set(GCR_TABLE)) == 64, "GCR table has duplicates"
    for b in GCR_TABLE:
        assert b & 0x80, f"disk byte 0x{b:02X} lacks high bit"
        # check no THREE consecutive zero bits
        for k in range(6):
            assert ((b >> k) & 7) != 0, f"disk byte 0x{b:02X} has 3 consecutive zeros"

    print(f"selftest OK: {n} random tuples + edge cases + 4-and-4 + GCR sanity")


# -----------------------------------------------------------------------------
# CLI
# -----------------------------------------------------------------------------

def _main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="nib_codec")
    sub = ap.add_subparsers(dest="cmd")

    p_st = sub.add_parser("selftest", help="round-trip random tuples")
    p_st.add_argument("-n", type=int, default=1000)

    p_dump = sub.add_parser("dump", help="dump one example frame as hex")
    p_dump.add_argument("--volume", type=lambda s: int(s, 0), default=0xFE)
    p_dump.add_argument("--track", type=lambda s: int(s, 0), default=0x11)
    p_dump.add_argument("--sector", type=lambda s: int(s, 0), default=0x0F)
    p_dump.add_argument("--pattern", choices=["zero", "ff", "ramp"], default="ramp")

    # Allow legacy '--selftest' form.
    if argv and argv[0] in ("--selftest", "--dump"):
        argv = [argv[0].lstrip("-")] + argv[1:]

    args = ap.parse_args(argv)

    if args.cmd == "selftest" or args.cmd is None:
        _selftest(getattr(args, "n", 1000))
        return 0

    if args.cmd == "dump":
        if args.pattern == "zero":
            payload = bytes(256)
        elif args.pattern == "ff":
            payload = bytes([0xFF] * 256)
        else:
            payload = bytes(range(256))
        frame = encode_sector(payload, args.volume, args.track, args.sector)
        print(f"# nib frame, {len(frame)} bytes, vol=0x{args.volume:02X} "
              f"trk=0x{args.track:02X} sec=0x{args.sector:02X}")
        print(dump_hex(frame))
        return 0

    ap.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))
