"""
Test vector generator for the nibbler/denibbler verification suite.

Writes $readmemh-friendly hex files into vectors/. Three kinds of vectors:

  - good:      logical sector + metadata + expected nib frame (round-trippable)
  - corrupt:   a deliberately-broken nib frame, paired with the failure mode it
               tests (used to verify the denibbler's error path)

A manifest JSON lists everything so testbenches can iterate without hard-coding
filenames.

CLI:
  python3 gen_vectors.py [--out DIR]      # default DIR = vectors/
"""

from __future__ import annotations

import argparse
import json
import os
import random
import sys

# Make this script runnable both as `python3 py/gen_vectors.py` and as a module.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nib_codec as nc  # noqa: E402


# -----------------------------------------------------------------------------
# Good-case payload patterns
# -----------------------------------------------------------------------------

def _good_payloads() -> list[tuple[str, bytes]]:
    out: list[tuple[str, bytes]] = []
    out.append(("zeros", bytes(256)))
    out.append(("ffs", bytes([0xFF] * 256)))
    out.append(("ramp", bytes(range(256))))
    out.append(("stripes_55aa", bytes([(0x55, 0xAA)[i & 1] for i in range(256)])))
    out.append(("stripes_aa55", bytes([(0xAA, 0x55)[i & 1] for i in range(256)])))

    seed_base = 0xA2DEAD
    for k in range(8):
        rng = random.Random(seed_base + k)
        payload = bytes(rng.randrange(256) for _ in range(256))
        out.append((f"rand{k}", payload))
    return out


_META_TUPLES = [
    # (volume, track, sector)
    (0xFE, 0x00, 0x00),
    (0xFE, 0x11, 0x0F),
    (0x01, 0x22, 0x05),
    (0x00, 0x00, 0x00),
    (0xFF, 0xFF, 0xFF),
]


# -----------------------------------------------------------------------------
# Corruption helpers
# -----------------------------------------------------------------------------

def _corrupt_addr_chk(frame: bytes, layout: nc.FrameLayout) -> bytes:
    """Flip the address checksum byte (chk_b1) to break vol^trk^sec verification."""
    off = layout.lead_sync + 3 + 6 + 1  # checksum is at b9..b10 in addr field
    out = bytearray(frame)
    out[off] ^= 0x10
    return bytes(out)


def _corrupt_addr_prologue(frame: bytes, layout: nc.FrameLayout) -> bytes:
    out = bytearray(frame)
    out[layout.lead_sync] = 0xD4  # was D5
    return bytes(out)


def _corrupt_addr_epilogue(frame: bytes, layout: nc.FrameLayout) -> bytes:
    out = bytearray(frame)
    epi_off = layout.lead_sync + nc.ADDR_FIELD_SIZE - 3
    out[epi_off] = 0xDF  # was DE
    return bytes(out)


def _data_field_offset(layout: nc.FrameLayout) -> int:
    return layout.lead_sync + nc.ADDR_FIELD_SIZE + layout.inter_sync


def _corrupt_data_prologue(frame: bytes, layout: nc.FrameLayout) -> bytes:
    out = bytearray(frame)
    out[_data_field_offset(layout)] = 0xD4  # was D5
    return bytes(out)


def _corrupt_data_epilogue(frame: bytes, layout: nc.FrameLayout) -> bytes:
    out = bytearray(frame)
    epi_off = _data_field_offset(layout) + nc.DATA_FIELD_SIZE - 3
    out[epi_off] = 0xDF  # was DE
    return bytes(out)


def _corrupt_data_byte(frame: bytes, layout: nc.FrameLayout) -> bytes:
    """Replace one disk byte in the data field with a non-disk byte (0x88)."""
    out = bytearray(frame)
    out[_data_field_offset(layout) + 3 + 100] = 0x88  # not a valid disk byte
    return bytes(out)


def _corrupt_data_checksum(frame: bytes, layout: nc.FrameLayout) -> bytes:
    """Flip the trailing GCR checksum byte (last byte before data epilogue)."""
    out = bytearray(frame)
    chk_off = _data_field_offset(layout) + 3 + 342  # 3=prologue, 342=data deltas
    # Swap it to a different valid disk byte so the inverse-table lookup
    # succeeds but the value mismatches the recomputed checksum.
    cur = out[chk_off]
    table = list(nc.GCR_TABLE)
    idx = table.index(cur)
    out[chk_off] = table[(idx + 1) % 64]
    return bytes(out)


CORRUPTIONS = [
    ("addr_prologue", _corrupt_addr_prologue),
    ("addr_epilogue", _corrupt_addr_epilogue),
    ("addr_checksum", _corrupt_addr_chk),
    ("data_prologue", _corrupt_data_prologue),
    ("data_epilogue", _corrupt_data_epilogue),
    ("disk_byte",     _corrupt_data_byte),
    ("data_checksum", _corrupt_data_checksum),
]


# -----------------------------------------------------------------------------
# Writer
# -----------------------------------------------------------------------------

def _write_hex(path: str, buf: bytes) -> None:
    with open(path, "w") as f:
        f.write(nc.to_readmemh(buf))


def _write_meta(path: str, vol: int, trk: int, sec: int) -> None:
    _write_hex(path, bytes([vol, trk, sec]))


def generate(out_dir: str) -> dict:
    os.makedirs(out_dir, exist_ok=True)
    layout = nc.DEFAULT_LAYOUT

    payloads = _good_payloads()

    good_cases = []
    for pname, payload in payloads:
        for vol, trk, sec in _META_TUPLES:
            case_id = f"good_{pname}_v{vol:02X}t{trk:02X}s{sec:02X}".lower()
            frame = nc.encode_sector(payload, vol, trk, sec, layout)

            lsec_path = os.path.join(out_dir, f"{case_id}.lsec.hex")
            meta_path = os.path.join(out_dir, f"{case_id}.meta.hex")
            nib_path = os.path.join(out_dir, f"{case_id}.nib.hex")

            _write_hex(lsec_path, payload)
            _write_meta(meta_path, vol, trk, sec)
            _write_hex(nib_path, frame)

            # Sanity: golden frame must round-trip.
            got_payload, got_vol, got_trk, got_sec = nc.decode_sector(frame)
            assert got_payload == payload
            assert (got_vol, got_trk, got_sec) == (vol, trk, sec)

            good_cases.append({
                "id": case_id,
                "lsec": os.path.basename(lsec_path),
                "meta": os.path.basename(meta_path),
                "nib": os.path.basename(nib_path),
                "volume": vol,
                "track": trk,
                "sector": sec,
                "lead_sync": layout.lead_sync,
                "inter_sync": layout.inter_sync,
                "tail_sync": layout.tail_sync,
                "nib_size": layout.nib_size,
            })

    # Corrupt cases: take one payload + one (vol/trk/sec) tuple, apply each corruption.
    base_payload = bytes(range(256))
    base_vol, base_trk, base_sec = 0xFE, 0x11, 0x0F
    base_frame = nc.encode_sector(base_payload, base_vol, base_trk, base_sec, layout)

    corrupt_cases = []
    for tag, fn in CORRUPTIONS:
        bad_frame = fn(base_frame, layout)
        case_id = f"bad_{tag}".lower()
        path = os.path.join(out_dir, f"{case_id}.nib.hex")
        _write_hex(path, bad_frame)

        # Confirm Python decoder also rejects this frame.
        try:
            nc.decode_sector(bad_frame)
            raised = False
        except nc.NibError:
            raised = True
        assert raised, f"corruption '{tag}' did not break the Python decoder"

        corrupt_cases.append({
            "id": case_id,
            "nib": os.path.basename(path),
            "failure": tag,
            "lead_sync": layout.lead_sync,
            "inter_sync": layout.inter_sync,
            "tail_sync": layout.tail_sync,
            "nib_size": layout.nib_size,
        })

    manifest = {
        "layout": {
            "lead_sync": layout.lead_sync,
            "inter_sync": layout.inter_sync,
            "tail_sync": layout.tail_sync,
            "nib_size": layout.nib_size,
            "addr_field_size": nc.ADDR_FIELD_SIZE,
            "data_field_size": nc.DATA_FIELD_SIZE,
        },
        "good": good_cases,
        "corrupt": corrupt_cases,
    }

    manifest_path = os.path.join(out_dir, "manifest.json")
    with open(manifest_path, "w") as f:
        json.dump(manifest, f, indent=2)

    return manifest


def _main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="gen_vectors")
    ap.add_argument(
        "--out",
        default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "vectors"),
        help="output directory (default: ../vectors)",
    )
    args = ap.parse_args(argv)
    out_dir = os.path.abspath(args.out)
    manifest = generate(out_dir)
    print(
        f"wrote {len(manifest['good'])} good + {len(manifest['corrupt'])} corrupt "
        f"vectors to {out_dir} (nib_size={manifest['layout']['nib_size']})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))
