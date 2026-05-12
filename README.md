# nibcodec-sv

Apple II DOS 3.3 6-and-2 GCR sector codec in SystemVerilog. A reusable
encoder/decoder module pair designed to drop into other FPGA projects that
need to read or write nibblized Apple II floppy data.

- **`nibbler`** — takes a 256-byte logical sector + (volume, track, sector)
  metadata from single-port RAMs and writes the full RWTS-visible sector
  frame (sync gaps + address field + inter-field sync + data field +
  trailing sync) to a destination SPRAM.
- **`denibbler`** — reads that same frame back, scans for the prologues like
  a real Apple //e RWTS, validates checksums and epilogues, and writes the
  recovered 256-byte sector plus vol/trk/sec to its outputs. Raises a sticky
  `error` flag on any malformation (bad prologue/epilogue, address checksum,
  non-disk byte, data checksum).

```
[ leading self-sync     ] FF FF FF FF FF ...     ← gap 1
[ addr prologue         ] D5 AA 96
[ vol  (4-and-4)        ] XX XX
[ trk  (4-and-4)        ] YY YY
[ sec  (4-and-4)        ] ZZ ZZ
[ chk  (4-and-4)        ] WW WW                  ← chk = vol XOR trk XOR sec
[ addr epilogue         ] DE AA EB
[ inter-field self-sync ] FF FF FF FF FF
[ data prologue         ] D5 AA AD
[ 342 GCR-encoded bytes ] ...
[ 1 GCR checksum byte   ] ..
[ data epilogue         ] DE AA EB
[ trailing self-sync    ] FF FF FF ...
```

Default sizes: leading/inter/trailing sync = 5 bytes each → total frame
**378 bytes**. All three gap sizes are module parameters.

## Quickstart

Requires **Verilator** (simulation + lint) and **Python 3**. iCE40 synthesis
sanity is via **yosys**, optional.

```bash
brew install verilator python3
# optional, for synthesis sanity:
brew install yosys

make test         # Python self-test + lint + sim + roundtrip
make synth        # iCE40 LUT/FF report (needs yosys)
```

Individual targets:

| target           | what it runs                                        |
|------------------|-----------------------------------------------------|
| `make selftest`  | Python golden round-trip on 1000 random sectors     |
| `make lint`      | `verilator --lint-only -Wall` on both modules       |
| `make vectors`   | Generate `vectors/*.hex` + `manifest.json`          |
| `make sim`       | Run `tb_nibbler` and `tb_denibbler` over all vectors|
| `make roundtrip` | Nibbler → denibbler equivalence over all good vectors|
| `make synth`     | yosys `synth_ice40` area report for both modules    |
| `make clean`     | Remove `obj_dir/`, `vectors/`, `out/`               |

Expected output of `make test`:

```
selftest OK: 1000 random tuples + edge cases + 4-and-4 + GCR sanity
lint: clean
sim_nibbler: pass=65 fail=0
sim_denibbler_good: pass=65 fail=0
sim_denibbler_bad: pass=7 fail=0
roundtrip: pass=65 fail=0
test: ALL CLEAN
```

## Module interfaces

Both modules use generic 8-bit synchronous single-port RAM ports for both
buffers. Wire those to whatever SPRAM primitive your FPGA provides
(iCE40 `SB_SPRAM256KA`, Xilinx BRAM, etc.).

```systemverilog
nibbler #(
  parameter int LEAD_SYNC  = 5,
  parameter int INTER_SYNC = 5,
  parameter int TAIL_SYNC  = 5
) (
  input  logic        clk, rst_n, start,
  input  logic [7:0]  i_volume, i_track, i_sector,
  output logic        done,

  // source SPRAM (256 x 8): logical sector
  output logic [7:0]  src_addr,
  input  logic [7:0]  src_dout,
  output logic        src_re,

  // dest SPRAM (NIB_SIZE x 8): RWTS frame
  output logic [9:0]  dst_addr,
  output logic [7:0]  dst_din,
  output logic        dst_we
);

denibbler #(
  parameter int LEAD_SYNC  = 5,
  parameter int INTER_SYNC = 5,
  parameter int TAIL_SYNC  = 5
) (
  input  logic        clk, rst_n, start,
  output logic        done, error,
  output logic [7:0]  o_volume, o_track, o_sector,
  output logic [9:0]  src_addr,
  input  logic [7:0]  src_dout,
  output logic        src_re,
  output logic [9:0]  dst_addr,
  output logic [7:0]  dst_din,
  output logic        dst_we
);
```

The denibbler scans the source from address 0 forward looking for
`D5 AA 96`, exactly like real RWTS — so it tolerates variable leading-gap
sizes.

SPRAM timing assumed: synchronous-read, 1-cycle latency. Combined with the
modules' registered address outputs, the effective schedule-to-consume
round-trip is **2 cycles** (write down: schedule addr in cycle K, data
usable in cycle K+2). The internal FSMs are designed around this.

## Synthesis (iCE40, yosys 0.65)

| module     | LUT4 | FFs  | carry | BRAMs (SB_RAM40_4K) | fits LP1K (1280 LUT / 16 BRAM) | fits UP5K (5280 LUT / 30 BRAM) |
|-----------|-----:|-----:|------:|:-------------------:|:------------------------------:|:------------------------------:|
| nibbler   | 1752 |  865 |   101 |          0          |                —               |                 ✓              |
| denibbler |  374 |  187 |    65 |          2          |                ✓               |                 ✓              |

The denibbler now maps its `primary[256][6]` and `secondary[86][6]` arrays
into two iCE40 BRAMs via a synchronous-read emit pipeline (see
`PROJECT.md` § 10 for the refactor details). The nibbler still uses flops
for its 86-byte `secondary` scratch — small enough that BRAM is unwarranted.

## Repository layout

```
rtl/
  nib_pkg.sv         GCR translation tables, 4-and-4 helpers, constants
  nibbler.sv         Encoder FSM
  denibbler.sv       Decoder FSM (scan + 4-and-4 + 6-and-2 + verify)

sim/
  tb_nibbler.sv      Loads vector, runs encoder, diffs vs golden
  tb_denibbler.sv    Loads vector, runs decoder, diffs vs golden / expects error
  tb_roundtrip.sv    Wires nibbler → denibbler, asserts identity

py/
  nib_codec.py       Golden Python implementation; `--selftest` round-trips
  gen_vectors.py     Builds vectors/ + manifest.json (zeros, FFs, ramp,
                     stripes, 8 seeded random sectors × 5 vol/trk/sec tuples,
                     plus 7 deliberately corrupted frames for error tests)
  verify.py          Standalone hex-file diff (used by Makefile)

PROJECT.md           Full design spec, encoding details, implementation
                     findings (incl. the SPRAM-latency and prologue-match
                     bugs found and fixed during bring-up), open items.
Makefile             Top-level entry points described above.
```

For the complete encoding spec (4-and-4, 6-and-2 bit packing, XOR-chain
recurrence, error semantics, etc.), and the bring-up findings, see
**`PROJECT.md`**.

## Status

**What is verified:**

- Python golden round-trip: 1000 random `(vol, trk, sec, payload)` tuples
  + edge cases + 4-and-4 byte coverage + GCR table sanity.
- RTL nibbler matches Python byte-for-byte across the full vector set.
- RTL denibbler recovers the input + meta byte-for-byte across the same set,
  and raises `error` on all 7 corrupted-frame variants.
- Nibbler → denibbler in hardware round-trips identically over the full set.
- Both modules synthesize for iCE40 with 0 `CHECK` problems.

**What is *not* verified (honest caveats):**

- **Cross-check against a real Apple //e disk image.** The whole
  verification chain is internally consistent (Python ↔ RTL byte-for-byte,
  round-trip identity), but it is *not* yet cross-checked against a sector
  extracted from a known-good `.nib` track dump. If you wire this to real
  Apple media, run that comparison first — see `PROJECT.md` § 9.
- **Place-and-route timing.** `make synth` runs `synth_ice40` only; it does
  not run `nextpnr-ice40`, so `fmax` on a real chip is unknown.
- **Edge-of-protocol stress.** `start` held high for multiple cycles,
  re-asserted while busy, or asserted on a buffer with stray prologue-
  looking bytes in the data field — none of those are explicitly exercised.

## License

Not specified — add one before others can use this in their projects.

## Acknowledgments

The 6-and-2 GCR specification, the disk-byte translation table, and the
sector-frame layout follow *Beneath Apple DOS* (Worth & Lechner, Quality
Software, 1981) and the documented Apple //e RWTS algorithm.
