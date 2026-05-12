# Apple II DOS 3.3 Nibbler / Denibbler — Project Plan

A pair of reusable SystemVerilog modules that convert between a 256-byte logical
Apple II DOS 3.3 sector and the full RWTS-visible nibblized byte stream that
appears on disk for that sector. Designed to drop into other FPGA projects.

This document is the **living source of truth** for what to build, how to verify
it, and what is done vs. pending. Update the checklist at the bottom as each
phase lands.

---

## 1. Goal

Build two SystemVerilog modules — `nibbler` and `denibbler` — that operate on
generic 8-bit single-port RAM buffers and implement the Apple II DOS 3.3
16-sector GCR sector format end-to-end.

- **`nibbler`** — reads a 256-byte logical sector from a source SPRAM, takes
  volume/track/sector metadata as inputs, and writes the **full RWTS sector
  frame** (sync gaps + address field + inter-field sync + data field + trailing
  sync) into a destination SPRAM.
- **`denibbler`** — reads that same RWTS sector frame from a source SPRAM, scans
  for the prologues like a real disk controller, validates checksums and
  epilogues, and writes the recovered 256-byte sector plus vol/trk/sec to its
  destinations. Raises an `error` flag on any malformation.

Companion artifacts:

- A **Python golden reference** of the same algorithms — used to generate
  expected test outputs and to verify the Verilog byte-for-byte.
- A **test-vector generator** producing `$readmemh`-friendly hex files for both
  inputs and expected outputs (including corrupted frames for error-path
  testing).
- A **Verilator testbench suite** covering nibbler, denibbler, and the hardware
  round-trip.

Non-goals (out of scope unless explicitly added later):

- 13-sector DOS 3.2 / 5-and-3 encoding.
- Full track layout (multiple sectors + index gap).
- Bit-level disk-controller modelling (we work at the byte level — `0xFF` here
  is the byte the disk controller's shift register produces from a self-sync
  10-bit `0xFF + 2 zero bits` group; this module does not model the bit stream).
- Disk image file format I/O (`.dsk`, `.nib`, `.woz`).

---

## 2. Nib format

The destination buffer the nibbler writes (and the source the denibbler reads)
is one **complete RWTS-visible sector frame**:

```
[ leading self-sync     ] FF FF FF FF FF ...     // gap 1
[ addr prologue         ] D5 AA 96
[ vol  (4-and-4)        ] XX XX
[ trk  (4-and-4)        ] YY YY
[ sec  (4-and-4)        ] ZZ ZZ
[ chk  (4-and-4)        ] WW WW                  // chk = vol XOR trk XOR sec
[ addr epilogue         ] DE AA EB
[ inter-field self-sync ] FF FF FF FF FF
[ data prologue         ] D5 AA AD
[ 342 GCR-encoded bytes ] ...
[ 1 checksum byte (GCR) ] ..
[ data epilogue         ] DE AA EB
[ trailing self-sync    ] FF FF FF ...
```

### Sizing

| Region            | Default size | Configurable |
|-------------------|-------------:|--------------|
| `LEAD_SYNC`       | 5 bytes      | parameter    |
| Address field     | 14 bytes     | fixed by format (3 + 8 + 3) |
| `INTER_SYNC`      | 5 bytes      | parameter    |
| Data field        | 349 bytes    | fixed by format (3 + 343 + 3) |
| `TAIL_SYNC`       | 5 bytes      | parameter    |
| **`NIB_SIZE`**    | **378 bytes**| derived      |

The 343-byte data payload is fixed by the 6-and-2 algorithm (342 GCR + 1
checksum). The 8-byte 4-and-4 address payload is fixed by DOS 3.3.

---

## 3. Encoding spec

### 3.1 Address field

- **Prologue**: `D5 AA 96`
- **4-and-4** encoding of `vol`, `trk`, `sec`, and `chk = vol XOR trk XOR sec`.
  For each byte `X`:
  - `b0 = (X >> 1) | 0xAA`
  - `b1 =  X       | 0xAA`
  - Decode: `X = ((b0 << 1) | 1) & b1`
  This guarantees every encoded byte has the self-sync mask (`0xAA` bits set)
  and contains no two consecutive zero bits.
- **Epilogue**: `DE AA EB`

### 3.2 Data field — 6-and-2 GCR

1. **6-and-2 split** of 256 logical-sector bytes:
   - For `i ∈ [0, 84)`: `sec_nib[i]` packs the low-2 bits of `data[i]`,
     `data[i+86]`, `data[i+172]`. Each 2-bit pair is **bit-reversed** and placed
     at bit positions `[1:0]`, `[3:2]`, `[5:4]`.
   - For `i ∈ [84, 86)`: third source is treated as 0 (only 256 input bytes
     available; `i+172 ∈ {256, 257}` are not real bytes).
   - For `i ∈ [0, 256)`: `pri_nib[i] = data[i] >> 2`.
2. **Pre-checksum stream** of 342 six-bit values, written in descending
   index order:
   ```
   raw = sec_nib[85], sec_nib[84], ..., sec_nib[0],
         pri_nib[255], pri_nib[254], ..., pri_nib[0]
   ```
   (Exact ordering will be confirmed against the Python golden + a known-good
   `.nib` sector dump in Phase 2 before Phase 5 RTL.)
3. **XOR chain** (consecutive delta — matches DOS 3.3 RWTS):
   - `prev = 0`
   - For each `raw[i]`: emit `chain[i] = raw[i] XOR prev`; **then** update
     `prev = raw[i]` (the un-XORed raw value, not the chain output).
   - After all 342 deltas are emitted, emit one more byte = `prev` (which is
     `raw[341]`) as the **checksum**.
   - Equivalently: `chain[0] = raw[0]`, `chain[i] = raw[i] XOR raw[i-1]`,
     `checksum = raw[341]`. Total 343 six-bit values.
4. **Disk-byte translation**: each 6-bit value indexes the standard 64-entry
   table of "disk bytes" (`0x96..0xFF`, each with the high bit set and no two
   consecutive zero bits).
5. **Wrap**: `D5 AA AD` + 343 disk bytes + `DE AA EB`.

### 3.3 Denibbler error semantics

The denibbler raises `error` (sticky until next `start`) and does not assert
`done` with valid data on any of:

- Address prologue `D5 AA 96` not located before end of source buffer.
- Any 4-and-4 byte pair lacks the `0xAA` self-sync mask bits.
- Address checksum mismatch: `vol XOR trk XOR sec XOR chk != 0`.
- Address epilogue `DE AA EB` mismatch.
- Data prologue `D5 AA AD` not located before end of source buffer.
- Disk byte not in the 64-entry translation table.
- Data checksum byte does not match the final XOR-chain value.
- Data epilogue `DE AA EB` mismatch.

---

## 4. Module interfaces

Both modules use generic 8-bit synchronous single-port RAM ports for both
buffers. The caller wires those to whatever SPRAM primitive their FPGA
provides (iCE40 `SB_SPRAM256KA`, Xilinx BRAM, etc.). The two modules share
`rtl/nib_pkg.sv` (translation tables, prologue/epilogue constants, default
gap parameters).

```systemverilog
nibbler #(
  parameter int LEAD_SYNC  = 5,
  parameter int INTER_SYNC = 5,
  parameter int TAIL_SYNC  = 5
) (
  input  logic       clk, rst_n, start,
  input  logic [7:0] i_volume, i_track, i_sector,
  output logic       done,

  // source SPRAM (256 x 8): logical sector
  output logic [7:0] src_addr,
  input  logic [7:0] src_dout,
  output logic       src_re,

  // dest SPRAM (NIB_SIZE x 8): RWTS frame
  output logic [9:0] dst_addr,
  output logic [7:0] dst_din,
  output logic       dst_we
);

denibbler #(
  parameter int LEAD_SYNC  = 5,
  parameter int INTER_SYNC = 5,
  parameter int TAIL_SYNC  = 5
) (
  input  logic       clk, rst_n, start,
  output logic       done, error,
  output logic [7:0] o_volume, o_track, o_sector,

  // source SPRAM (NIB_SIZE x 8): RWTS frame
  output logic [9:0] src_addr,
  input  logic [7:0] src_dout,
  output logic       src_re,

  // dest SPRAM (256 x 8): logical sector
  output logic [9:0] dst_addr,
  output logic [7:0] dst_din,
  output logic       dst_we
);
```

The denibbler scans from `src_addr = 0` forward looking for `D5 AA 96`, exactly
like real RWTS. That makes it tolerant of varying leading gap sizes in the input.

---

## 5. File layout

```
nibbler_denibbler/
├── PROJECT.md                  # this document
├── Makefile                    # make vectors | sim | roundtrip | lint
├── rtl/
│   ├── nib_pkg.sv              # GCR xlate tables, prologues, defaults
│   ├── nibbler.sv              # logical sector + meta -> RWTS frame
│   └── denibbler.sv            # RWTS frame -> logical sector + meta (+error)
├── sim/
│   ├── tb_nibbler.sv
│   ├── tb_denibbler.sv
│   └── tb_roundtrip.sv
├── py/
│   ├── nib_codec.py            # golden 6-and-2 + 4-and-4 + framing
│   ├── gen_vectors.py          # builds input + expected .hex files
│   └── verify.py               # diffs DUT output vs golden
└── vectors/                    # generated .hex files (gitignored after P3)
```

---

## 6. Toolchain

Already available on this machine:

- **Verilator** at `/opt/homebrew/bin/verilator` — primary simulator + lint.
- **Python 3** at `/opt/homebrew/bin/python3` — golden codec + vector gen + verifier.

Optional, installable via Homebrew on Apple Silicon when needed:

- `brew install icarus-verilog` — cross-sim sanity check.
- `brew install yosys` — synthesis sanity (e.g., `synth_ice40`) for LUT/FF count
  reports.

---

## 7. Implementation plan (phased)

Each phase is a single deliverable that can be reviewed independently. The
checkbox at the end of this document is the authoritative progress record;
update it as each phase lands.

### P1. `PROJECT.md`

This document. Goal, encoding spec, module interfaces, file layout, phased
implementation plan, verification strategy, progress checklist.

### P2. Python golden codec — `py/nib_codec.py`

Pure-Python implementation of the full algorithm:

- `encode_sector(payload, volume, track, sector, lead=5, inter=5, tail=5) -> bytes`
- `decode_sector(frame) -> (payload, volume, track, sector)` (raises on error)
- 4-and-4 encode / decode helpers.
- 6-and-2 split / merge helpers.
- XOR-chain helpers.
- 64-entry GCR translation table + inverse.
- Self-test entry point: `python3 -m py.nib_codec --selftest` runs the
  decode∘encode round trip on N random `(vol, trk, sec, 256-byte payload)`
  tuples and asserts identity.

Exit criteria: self-test passes 1000 random tuples. Also dump one canonical
sector frame to stdout in `xxd`-style for human eyeballing against documented
DOS 3.3 sector dumps.

### P3. Test vector generator — `py/gen_vectors.py`

Emits files under `vectors/` for both `$readmemh` and binary consumption:

- **Logical sectors** (`*.lsec.hex`, 256 entries):
  - all-zeros
  - all-0xFF
  - sequential `00..FF` ramp
  - alternating `55/AA` stripes
  - alternating `AA/55` stripes
  - 8 random sectors seeded with `seed = 0xA2DEAD..0xA2DEAD+7`
- **Per-sector metadata** (`*.meta.hex`, 3 bytes: vol/trk/sec).
- **Expected RWTS frames** (`*.nib.hex`, 378 entries each).
- **Corrupted frames** for denibbler error tests:
  - bad address checksum
  - bad data checksum
  - garbled address prologue
  - garbled data prologue
  - disk byte outside translation table
  - bad address epilogue
  - bad data epilogue

Each vector listed in a manifest file `vectors/manifest.json` so the testbench
harness can iterate without hard-coded paths.

Exit criteria: every emitted vector file round-trips through `py/nib_codec.py`
(except the deliberately corrupted ones, which must raise).

### P4. `rtl/nib_pkg.sv`

- 64-entry GCR translation table (`6bit -> disk byte`).
- Inverse table (`disk byte -> 6bit`, with a "not valid" sentinel for non-disk
  bytes).
- 4-and-4 encode helper function and decode helper function.
- Address/data prologue + epilogue byte constants.
- Default `LEAD_SYNC` / `INTER_SYNC` / `TAIL_SYNC` values.

### P5. `rtl/nibbler.sv`

FSM that, on `start`:

1. Emits `LEAD_SYNC` × `0xFF` to dest.
2. Emits address field: `D5 AA 96`, 4-and-4 of vol/trk/sec/chk, `DE AA EB`.
3. Emits `INTER_SYNC` × `0xFF`.
4. Streams 256 source bytes, building the secondary/primary nibble arrays in
   internal registers, then walks them in the documented order through the
   XOR chain and GCR translation, emitting 343 bytes wrapped by `D5 AA AD`
   and `DE AA EB`.
5. Emits `TAIL_SYNC` × `0xFF`.
6. Asserts `done`.

Single-port-friendly: one source read per cycle, one dest write per cycle, on
two different RAM blocks. Internal scratch storage holds the 86-byte secondary
nibble array (since each input byte contributes to one of these and we visit
the input only once).

### P6. Verilator testbench — `sim/tb_nibbler.sv`

- `$readmemh` preloads source SPRAM and drives vol/trk/sec.
- Runs FSM to `done`.
- `$writememh` dumps dest SPRAM.
- Makefile target invokes `py/verify.py` to diff dump vs expected vector.
- Iterates over every `(lsec, meta, nib)` triple in `vectors/manifest.json`.

### P7. `rtl/denibbler.sv`

FSM that, on `start`:

1. Scans source from address 0 forward looking for `D5 AA 96` (state machine
   tracks the last 3 bytes seen).
2. Reads 8 4-and-4 bytes, decodes to vol/trk/sec/chk, verifies checksum.
3. Verifies address epilogue `DE AA EB` (skipping intervening FFs).
4. Scans forward for `D5 AA AD`.
5. Reads 343 disk bytes, runs each through the inverse GCR table; on miss,
   raises `error`.
6. Undoes the XOR chain to recover the 342 6-bit pre-checksum values and the
   checksum byte; verifies checksum.
7. Recombines secondary + primary nibbles into the 256-byte payload and
   writes it to dest SPRAM.
8. Verifies data epilogue `DE AA EB`.
9. Asserts `done`. If any check failed, `error` is sticky and `done` does not
   assert on this run; the FSM returns to idle to await another `start`.

### P8. Verilator testbench — `sim/tb_denibbler.sv`

- Same harness style as P6.
- Tests the golden vectors (must `done`, must reconstruct exact payload and
  metadata).
- Tests every corrupted-frame variant from P3 (must `error`, must not
  spuriously assert `done`).

### P9. Round-trip testbench — `sim/tb_roundtrip.sv`

Instantiates the nibbler and denibbler back-to-back, with a shared
`nib_buffer` SPRAM between them. For each input vector:

1. Drive `nibbler.start`, wait for `done`.
2. Drive `denibbler.start`, wait for `done`.
3. Assert recovered `(vol, trk, sec, payload)` equals input.

### P10. `Makefile` + lint

Targets:

- `make vectors` — runs `py/gen_vectors.py`.
- `make lint` — `verilator --lint-only -Wall -Irtl rtl/*.sv`.
- `make sim` — builds + runs `tb_nibbler` and `tb_denibbler`, diffs outputs.
- `make roundtrip` — builds + runs `tb_roundtrip`.
- `make clean` — removes `vectors/` and Verilator build artifacts.

### P11. Synthesis sanity (optional, on user request)

`brew install yosys` and run `yosys -p "read_verilog rtl/*.sv; synth_ice40
-top nibbler"` (and `denibbler`) to confirm the modules synthesize cleanly,
report LUT/FF/BRAM usage, and have no inferred latches.

---

## 8. Verification strategy

| Layer                  | What it proves                                           | Mechanism                                                                                       |
|------------------------|----------------------------------------------------------|-------------------------------------------------------------------------------------------------|
| Python self round-trip | The spec implementation is internally consistent.        | `decode(encode(x)) == x` for 1000 random `(vol, trk, sec, payload)` tuples.                     |
| Spec vs reality        | Format matches what real DOS 3.3 produces.               | Compare one Python-generated sector frame against a sector extracted from a known-good `.nib`.  |
| Nibbler RTL vs golden  | RTL encoder matches Python byte-for-byte.                | `tb_nibbler` dumps dest SPRAM → `py/verify.py` diffs against expected `*.nib.hex`.              |
| Denibbler RTL vs golden| RTL decoder matches Python byte-for-byte.                | `tb_denibbler` dumps dest SPRAM → `py/verify.py` diffs against expected `*.lsec.hex` + meta.    |
| Hardware round-trip    | The two modules compose end-to-end.                      | `tb_roundtrip` checks recovered tuple equals input across the full vector set.                  |
| Error paths            | Denibbler flags every failure mode without false `done`. | Corrupted vectors must drive `error=1`; `done` must not assert with wrong data.                 |
| Lint                   | No latches, width mismatches, unused signals.            | `verilator --lint-only -Wall`.                                                                  |
| Synthesis (P11, opt.)  | Modules synthesize cleanly with reasonable area.         | `yosys -p "synth_ice40 -top <module>"`; review report.                                          |

---

## 9. Open items (not blocking P1; revisit when reached)

- Confirm exact secondary/primary stream ordering (descending index across
  both, as documented above) against a known-good `.nib` sector dump in P2
  before committing P5 RTL.
- Source a known-good `.nib` sector to use as the external spec-vs-reality
  cross-check.
- Sticky vs transient `error` semantics — current plan is sticky-until-`start`;
  final call when writing `denibbler.sv`.
- iCE40 SPRAM wrapper: if/when the user targets iCE40 specifically, add a thin
  `SB_SPRAM256KA` wrapper around the generic 8-bit ports.

---

## 10. Implementation findings

Two non-obvious timing/protocol bugs surfaced during P5–P8 bring-up. Both are
worth re-reading before extending this codebase or writing similar SPRAM-backed
streaming FSMs.

### Finding 1 — Synchronous SPRAM behind a registered address is 2 cycles, not 1

**File:** `rtl/nibbler.sv` (primary-nibble pre-fetch)

**Symptom.** First run of `tb_nibbler` on the ramp vector (`src[i] = i`)
produced 126 byte mismatches in the data field. The diff against the Python
golden showed adjacent-byte swaps starting at frame offset `0x75` (the
primary-nibble region):

```
expected 97 96 96 96 9B 96 96 96 97 ...
actual   96 97 96 96 96 9B 96 96 96 ...
```

Every "transition" byte (where consecutive `src[i] >> 2` values differ) was
emitted one frame slot LATE — the encode was processing source byte
`src[k+1]` instead of `src[k]`.

**Root cause.** I assumed the SPRAM had 1-cycle latency from "address
presented" to "data readable" — i.e., schedule `src_addr <= A` in cycle K,
read `src_dout = mem[A]` in cycle K+1. That model is correct only if the
DUT drives `src_addr` *combinationally*. The nibbler drives `src_addr` via
NBA (`src_addr <= …`), which inserts an extra register on the address path:

```
cycle K   : DUT comb computes the address, NBA schedules src_addr<=A
posedge   : src_addr latches to A (register holds A from now on)
cycle K+1 : src_addr = A; SPRAM still sees previous addr at posedge edge
posedge   : src_dout <= mem[src_addr_before_edge] = mem[A]
cycle K+2 : src_dout = mem[A]                        ← first cycle it can be used
```

So the round-trip from "DUT schedules address" to "DUT can consume data" is
**2 cycles**, not 1. My pre-fetch logic used `frame_idx + 1` to compute the
pre-fetch address, which was off by one. With ramp input, three out of
every four consecutive primary values produce `chain = 0` (GCR `0x96`) and
the one transition value produces `0x97`, so the off-by-one walked the `0x97`
one byte forward, exactly matching the observed shift pattern.

**Fix.** Pre-fetch 2 cycles ahead instead of 1. In `rtl/nibbler.sv`:

```systemverilog
wire [9:0] next2_frame_idx = frame_idx + 10'd2;
wire       pre_pri_active  = (state == S_EMIT)
                             && (next2_frame_idx >= 10'(OFF_PRI_NIBS))
                             && (next2_frame_idx <  10'(OFF_PRI_NIBS + 256));
wire [7:0] pre_pri_addr    = 8'd255 - 8'(next2_frame_idx - 10'(OFF_PRI_NIBS));
```

Pass 1 (the secondary-array build) was already correct because the indexing
counter `p1_cnt` was consistent with the same 2-cycle latency by accident.

**Generalization.** Anytime you wire a registered (NBA) address into a
synchronous-read SPRAM, the schedule-to-consume latency is 2 cycles. Either
pre-fetch 2 ahead, or drive the SPRAM address combinationally (pay a longer
combinational path through the FSM next-state logic instead).

### Finding 2 — Scan-window match captures the post-prologue byte on the SAME cycle

**File:** `rtl/denibbler.sv` (S_SCAN_ADDR → S_RD_AF, and S_SCAN_DATA → S_RD_DF)

**Symptom.** First run of `tb_denibbler` on the ramp vector hit the testbench
timeout: `done` never asserted, `o_volume = 0x00` instead of `0xFE`, the
recovered payload was all zeros, and the error flag was raised some unknown
distance in (most likely on the address checksum). The state machine was
clearly running but consuming the wrong bytes for the address field.

**Root cause.** The scan FSM maintains a 3-byte rolling history `hist[2..0]`
of recently-read source bytes, and matches `{hist[2], hist[1], hist[0]} ==
{D5, AA, 96}`. Crucially, `hist` is filled from `src_dout` of the *previous*
cycle, and reads are pipelined one ahead (the FSM is already pre-fetching the
next byte). So on the cycle the match condition is true:

```
hist     = {src[K-2], src[K-1], src[K]}    ← the prologue
src_dout = src[K+1]                         ← the FIRST byte after the prologue
```

I had initially designed S_RD_AF to consume `src_dout` starting on the cycle
*after* the match — but by then `src_dout` is already `src[K+2]`. The
"vol_lo" byte was being silently dropped, every byte was shifted by one, and
the address checksum failed downstream. Same off-by-one for the data
prologue: the first 6-bit raw value was being dropped instead of captured.

**Fix.** On the match cycle, capture the post-prologue byte directly. For the
address field, store it into `vol_lo_r` from the scan state; for the data
field, look it up through the inverse GCR table and seed
`secondary[85]` and `xor_prev`:

```systemverilog
// In S_SCAN_ADDR
if (match_addr_pro) begin
  vol_lo_r <= src_dout;   // src_dout this cycle = first byte after prologue
  af_cnt   <= 4'd0;
end

// In S_SCAN_DATA
if (match_data_pro) begin
  if (!inv_valid) error <= 1'b1;
  else begin
    secondary[85] <= inv_value;   // raw[0]
    xor_prev      <= inv_value;
    df_cnt        <= 10'd1;        // S_RD_DF will resume at raw[1]
  end
end
```

This compressed `S_RD_AF` from 11 cycles (af_cnt 0..10) to 10 cycles
(af_cnt 0..9), since the first of those 11 bytes (vol_lo) is now consumed in
the scan state. Likewise `S_RD_DF` effectively runs df_cnt 1..342 (raw[0]
captured at match, raw[341]'s checksum verified at df_cnt=342).

**Generalization.** When transitioning from a scan-and-match FSM to a
sequential-read FSM on the same SPRAM, account for the fact that `src_dout`
*at* the match cycle is already the byte immediately following the matched
window — not the byte you were matching against. If you don't consume it on
the match cycle, you drop it.

### Cross-cutting takeaway

Both bugs were timing-pipeline bugs around a synchronous-read SPRAM. The
mental shortcut "1-cycle latency" is technically true *from the SPRAM's
perspective* but misleading from a DUT-state-machine perspective once you
register the address. The cleanest mental model is:

```
DUT cycle K     : schedule  src_addr <= A
DUT cycle K+1   : address effective at SPRAM; nothing to consume yet
DUT cycle K+2   : src_dout = mem[A]   ← consume now
```

Designing the FSM around this 2-cycle window — rather than the 1-cycle one
suggested by an asynchronous-read mental model — fixed both modules and is
how `rtl/nibbler.sv` and `rtl/denibbler.sv` are currently structured.

### Finding 3 — Yosys 0.65 SV portability: drop `import`, hoist `automatic`

**Files:** `rtl/nibbler.sv`, `rtl/denibbler.sv`

The Verilog frontends in commercial / advanced open-source simulators
(Verilator, Slang) accept a large subset of SystemVerilog; yosys 0.65's
built-in Verilog frontend supports a smaller subset. Two specific
constructs that worked under Verilator broke under `yosys -p "read_verilog
-sv …"`:

1. **`import nib_pkg::*;` inside a module body** — produced
   `ERROR: syntax error, unexpected TOK_IMPORT`. Fully-qualified package
   references (`nib_pkg::gcr_encode(…)`, `nib_pkg::ADDR_P0`, etc.) parse
   without trouble, so the fix was a bulk `perl -pi -e` rename and removal
   of the import statements. The package itself (`rtl/nib_pkg.sv`) parses
   fine; only the `import` consumer broke.
2. **`automatic logic [W:0] x = expr;` inside `if`/`case` blocks of an
   `always_ff`** — produced
   `ERROR: Invalid nesting of always blocks and/or initializations`. Yosys's
   AST has a strict process-nesting model and won't accept procedural-block
   -local automatic variables in nested control flow. The fix was to hoist
   those temporaries to module-scope `wire` declarations (e.g. `df_raw_v`,
   `em_i`/`em_si`/`em_sh`/`em_lo2`, the `af_*_dec`/`af_*_valid` set). They
   are combinational of always-valid signals, so the hoist is a pure
   refactor.

A secondary side benefit of the address-field decode hoist: the
`No driver` warnings yosys emitted (165 in the unhoisted form, for nets
inside the inlined function instances of branches not taken) dropped to 2.
The remaining two are benign — one is yosys reporting that the tiny 3-byte
`hist` array was implemented as flops rather than BRAM, the other is ABC's
"network is combinational" info message.

**Generalization.** When writing SystemVerilog intended to be portable to
yosys (and likely other lighter-weight tools): do not rely on `import`,
do not declare `automatic` locals inside `if`/`case` blocks of an always
process, and prefer module-scope `wire` for combinational temporaries.
Both patterns are also clearer for code review — every signal name
resolves at module scope.

### Finding 4 — Three independent things had to be true for yosys to map an array to `SB_RAM40_4K`

**File:** `rtl/denibbler.sv` (`primary[256][6]` and `secondary[86][6]`).

Default `synth_ice40` left both arrays as flop fans (2900+ LUT4, 2200+ FFs).
Bringing them down to **374 LUT4 + 187 FFs + 2 BRAMs** (a 92% FF cut and a
87% LUT cut on the denibbler) required *three* changes in combination —
any one alone fails:

1. **Synchronous-read shape.** The original `dst_din <= {primary[em_i],
   em_lo2}` reads the array combinationally inside an NBA RHS. Yosys's
   `memory_libmap` pass refuses BRAM unless the canonical pattern
   `rdata <= mem[raddr]` (a dedicated registered read) is present. The
   `S_EMIT` FSM was re-shaped into a 1-cycle read-then-write pipeline:
   each cycle issues a sync read of `primary[em_i_comb]` /
   `secondary[em_si_comb]`, and uses the *previous* cycle's registered
   `pri_dout_r` / `sec_dout_r` / `em_sh_r` / `em_i_r` to drive the write.
   Costs +1 cycle of latency at the start of `S_EMIT` and gains a clean
   sync-read RAM port.

2. **`(* ramstyle = "block_ram" *) (* syn_ramstyle = "block_ram" *)`
   attribute.** Without the attribute, yosys's heuristic preferred flops
   even with the sync-read pattern (the arrays are small enough that
   yosys's cost model didn't *force* BRAM). The attribute upgrades the
   preference to a hard requirement.

3. **No per-entry reset loop.** The reset block initially contained
   `for (int i = 0; i < 256; i++) primary[i] <= 6'd0;`. Yosys sees that
   loop as 256 separate write ports for memory-init purposes; with
   `ramstyle = block_ram` *forcing* BRAM mapping, the libmap pass then
   reports `ERROR: no valid mapping found for memory denibbler.primary`
   because no real BRAM has 256 init ports. The fix: drop the reset
   assignment for `primary` and `secondary` entirely. iCE40 BRAM is
   power-up-zeroed by default, and the state machine writes every entry
   before reading it, so software reset is unnecessary.

`secondary` was an interesting bonus: it has *two* write sites (the
prologue-match capture in `S_SCAN_DATA` and the running fill in
`S_RD_DF`), and an earlier attempt to force BRAM on it failed
("`ERROR: no valid mapping found for memory denibbler.secondary`").
After dropping its reset loop (step 3), yosys was able to map it too,
even without the `ramstyle` attribute — the cost model evidently shifted
once the init-write-port count collapsed.

**Generalization.** For yosys + iCE40, BRAM inference needs all three:
sync-read pattern, an explicit `ramstyle` hint when the array is
borderline, and absence of per-entry reset assignments. The reset-loop
gotcha in particular is silent — Verilator and lint don't flag it, but
it quietly blocks BRAM mapping no matter what else you do.

---

## 11. Progress

Update the checkbox the moment a phase lands. One source of truth.

- [x] **P1.** `PROJECT.md` (this document).
- [x] **P2.** Python golden codec — `py/nib_codec.py`. `selftest` passes 1000 random tuples + edge cases + 4-and-4 + GCR sanity.
- [x] **P3.** Test vector generator — `py/gen_vectors.py`. Produces 65 good + 7 corrupt vectors and a `manifest.json`.
- [x] **P4.** `rtl/nib_pkg.sv` — GCR encode/decode functions, 4-and-4 helpers, prologue/epilogue + default gap constants.
- [x] **P5.** `rtl/nibbler.sv` — full FSM; lint clean (`verilator --lint-only -Wall`).
- [x] **P6.** Verilator testbench `sim/tb_nibbler.sv` — 65/65 good vectors PASS byte-for-byte against Python golden.
- [x] **P7.** `rtl/denibbler.sv` — scan + decode + verify FSM; lint clean.
- [x] **P8.** Verilator testbench `sim/tb_denibbler.sv` — 65/65 good vectors PASS (recovered payload + meta match) and 7/7 corrupt vectors PASS (`error` raised as expected).
- [x] **P9.** Round-trip testbench `sim/tb_roundtrip.sv` — 65/65 good vectors PASS (nibbler→denibbler reconstructs input exactly).
- [x] **P10.** `Makefile` + lint clean. Targets: `make selftest | lint | vectors | sim | roundtrip | test | clean`.
- [x] **P11.** Synthesis sanity (yosys 0.65, `synth_ice40`). Both modules synthesize cleanly (0 problems reported). Area:
  - `nibbler`:   **1752 SB_LUT4** + **865 FFs** + 101 SB_CARRY + 0 BRAMs
  - `denibbler`: **374 SB_LUT4** + **187 FFs** + 65 SB_CARRY + **2 SB_RAM40_4K**
    (after the BRAM-mapping refactor — see § 10, "Finding 4")

  Denibbler now fits in iCE40 LP1K (1280 LUTs / 16 BRAMs). Pre-refactor
  baseline was 2903 LUT4 + 2224 FFs + 0 BRAMs; the BRAM mapping reduced
  the LUT count by 87% and FFs by 92%.

  Required source-level adjustments to be yosys-compatible:
  1. Replace `import nib_pkg::*;` with fully-qualified `nib_pkg::` references at every use site (yosys 0.65's built-in Verilog frontend rejects wildcard `import` inside module bodies).
  2. Hoist `automatic` temporaries out of `if`/`case` bodies inside `always_ff` to module-scope `wire` declarations (yosys's "block nesting" model does not accept procedural-block-local `automatic` decls).

  Both adjustments are pure refactors with no behavioral change; the full Verilator regression (selftest + 65×3 sim + 7 corrupt + 65 roundtrip) still passes after them.
