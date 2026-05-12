// nibbler.sv
//
// Apple II DOS 3.3 sector encoder. Reads a 256-byte logical sector from a
// source SPRAM and writes the full RWTS-visible sector frame
// (sync gaps + address field + inter-field sync + data field + trailing sync)
// into a destination SPRAM.
//
// SPRAM model assumed for both buffers:
//   write: posted, takes effect on the rising edge after dst_we=1
//   read:  one-cycle latency. Present src_addr / src_re on cycle N,
//          src_dout is valid on cycle N+1.
//
// The module pre-reads the source twice:
//   Pass 1 (S_PASS1):  builds the 86-byte secondary nibble array.
//   Pass 2 (S_EMIT):   re-reads the source bytes (descending) during the
//                      primary-nibble portion of the data field.
// This keeps the internal storage at 86 6-bit registers and avoids a full
// shadow copy of the source.

`include "nib_pkg.sv"

module nibbler #(
  parameter int LEAD_SYNC  = nib_pkg::DEFAULT_LEAD_SYNC,
  parameter int INTER_SYNC = nib_pkg::DEFAULT_INTER_SYNC,
  parameter int TAIL_SYNC  = nib_pkg::DEFAULT_TAIL_SYNC
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        start,
  input  logic [7:0]  i_volume,
  input  logic [7:0]  i_track,
  input  logic [7:0]  i_sector,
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

  // Note: package references are fully qualified (no `import`) so that
  // synthesis tools with limited SystemVerilog support (e.g. yosys 0.65's
  // built-in parser) accept this file alongside `nib_pkg.sv`.

  // Region offsets within the destination buffer.
  localparam int OFF_LEAD     = 0;
  localparam int OFF_ADDR_PRO = OFF_LEAD     + LEAD_SYNC;
  localparam int OFF_VOL      = OFF_ADDR_PRO + 3;
  localparam int OFF_TRK      = OFF_VOL      + 2;
  localparam int OFF_SEC      = OFF_TRK      + 2;
  localparam int OFF_CHK      = OFF_SEC      + 2;
  localparam int OFF_ADDR_EPI = OFF_CHK      + 2;
  localparam int OFF_INTER    = OFF_ADDR_EPI + 3;
  localparam int OFF_DATA_PRO = OFF_INTER    + INTER_SYNC;
  localparam int OFF_SEC_NIBS = OFF_DATA_PRO + 3;
  localparam int OFF_PRI_NIBS = OFF_SEC_NIBS + 86;
  localparam int OFF_DATA_CHK = OFF_PRI_NIBS + 256;
  localparam int OFF_DATA_EPI = OFF_DATA_CHK + 1;
  localparam int OFF_TAIL     = OFF_DATA_EPI + 3;
  localparam int NIB_SIZE     = OFF_TAIL     + TAIL_SYNC;

  // ---------------------------------------------------------------------------
  // State machine
  // ---------------------------------------------------------------------------

  typedef enum logic [1:0] {
    S_IDLE  = 2'd0,
    S_PASS1 = 2'd1,    // read 256 source bytes, build secondary[]
    S_EMIT  = 2'd2,    // walk frame_idx 0..NIB_SIZE-1, write dst
    S_DONE  = 2'd3
  } state_t;

  state_t state, state_next;

  // Pass 1 read counter.
  //   p1_cnt=0:      present src_addr=0, no data yet
  //   p1_cnt=1..255: present src_addr=k,  src_dout = src[k-1] (process)
  //   p1_cnt=256:    no read, src_dout = src[255] (process last)
  //   p1_cnt=257:    pass 1 fully done
  logic [8:0] p1_cnt;

  // Secondary nibble storage (86 x 6 bits).
  logic [5:0] secondary [0:85];

  // Emit phase state.
  logic [9:0] frame_idx;
  logic [5:0] xor_prev;

  // Address field values (latched at start).
  logic [7:0] vol_r, trk_r, sec_r, chk_r;

  // Bit-reverse a 2-bit value (matches Python's _split_6and2).
  function automatic logic [1:0] bitrev2(input logic [1:0] x);
    bitrev2 = {x[0], x[1]};
  endfunction

  // ---------------------------------------------------------------------------
  // Pass-1 combinational decode of (p1_cnt - 1) -> (sec_idx, sec_shift)
  // ---------------------------------------------------------------------------

  wire        p1_consume = (state == S_PASS1) && (p1_cnt != 9'd0);
  wire [7:0]  p1_i       = 8'(p1_cnt - 9'd1);

  logic [6:0] sec_idx;
  logic [2:0] sec_shift;
  always_comb begin
    if (p1_i < 8'd86) begin
      sec_idx   = p1_i[6:0];
      sec_shift = 3'd0;
    end else if (p1_i < 8'd172) begin
      sec_idx   = 7'(p1_i - 8'd86);
      sec_shift = 3'd2;
    end else begin
      sec_idx   = 7'(p1_i - 8'd172);
      sec_shift = 3'd4;
    end
  end

  wire [5:0] contrib = {4'b0, bitrev2(src_dout[1:0])} << sec_shift;

  // ---------------------------------------------------------------------------
  // Emit combinational byte computation for the current frame_idx
  // ---------------------------------------------------------------------------

  // Secondary nibble index (only valid when in that region):
  //   sec_off = frame_idx - OFF_SEC_NIBS;  raw = secondary[85 - sec_off]
  wire [6:0] sec_off7 = 7'(frame_idx - 10'(OFF_SEC_NIBS));

  logic [7:0] emit_byte;
  logic [5:0] emit_raw;
  logic       emit_is_data;

  always_comb begin
    emit_byte    = nib_pkg::SYNC_BYTE;
    emit_raw     = 6'd0;
    emit_is_data = 1'b0;

    if (frame_idx < 10'(LEAD_SYNC)) begin
      emit_byte = nib_pkg::SYNC_BYTE;
    end else if (frame_idx == 10'(OFF_ADDR_PRO + 0)) emit_byte = nib_pkg::ADDR_P0;
    else if    (frame_idx == 10'(OFF_ADDR_PRO + 1)) emit_byte = nib_pkg::ADDR_P1;
    else if    (frame_idx == 10'(OFF_ADDR_PRO + 2)) emit_byte = nib_pkg::ADDR_P2;
    else if    (frame_idx == 10'(OFF_VOL + 0))      emit_byte = nib_pkg::enc4and4_lo(vol_r);
    else if    (frame_idx == 10'(OFF_VOL + 1))      emit_byte = nib_pkg::enc4and4_hi(vol_r);
    else if    (frame_idx == 10'(OFF_TRK + 0))      emit_byte = nib_pkg::enc4and4_lo(trk_r);
    else if    (frame_idx == 10'(OFF_TRK + 1))      emit_byte = nib_pkg::enc4and4_hi(trk_r);
    else if    (frame_idx == 10'(OFF_SEC + 0))      emit_byte = nib_pkg::enc4and4_lo(sec_r);
    else if    (frame_idx == 10'(OFF_SEC + 1))      emit_byte = nib_pkg::enc4and4_hi(sec_r);
    else if    (frame_idx == 10'(OFF_CHK + 0))      emit_byte = nib_pkg::enc4and4_lo(chk_r);
    else if    (frame_idx == 10'(OFF_CHK + 1))      emit_byte = nib_pkg::enc4and4_hi(chk_r);
    else if    (frame_idx == 10'(OFF_ADDR_EPI + 0)) emit_byte = nib_pkg::EPI_E0;
    else if    (frame_idx == 10'(OFF_ADDR_EPI + 1)) emit_byte = nib_pkg::EPI_E1;
    else if    (frame_idx == 10'(OFF_ADDR_EPI + 2)) emit_byte = nib_pkg::EPI_E2;
    else if    (frame_idx < 10'(OFF_DATA_PRO))      emit_byte = nib_pkg::SYNC_BYTE;
    else if    (frame_idx == 10'(OFF_DATA_PRO + 0)) emit_byte = nib_pkg::DATA_P0;
    else if    (frame_idx == 10'(OFF_DATA_PRO + 1)) emit_byte = nib_pkg::DATA_P1;
    else if    (frame_idx == 10'(OFF_DATA_PRO + 2)) emit_byte = nib_pkg::DATA_P2;
    else if    (frame_idx < 10'(OFF_PRI_NIBS)) begin
      // secondary nibble emit
      emit_raw     = secondary[7'd85 - sec_off7];
      emit_is_data = 1'b1;
      emit_byte    = nib_pkg::gcr_encode(emit_raw ^ xor_prev);
    end else if (frame_idx < 10'(OFF_DATA_CHK)) begin
      // primary nibble emit; src_dout was pre-fetched last cycle
      emit_raw     = src_dout[7:2];
      emit_is_data = 1'b1;
      emit_byte    = nib_pkg::gcr_encode(emit_raw ^ xor_prev);
    end else if (frame_idx == 10'(OFF_DATA_CHK)) begin
      emit_byte = nib_pkg::gcr_encode(xor_prev);
    end else if (frame_idx == 10'(OFF_DATA_EPI + 0)) emit_byte = nib_pkg::EPI_E0;
    else if    (frame_idx == 10'(OFF_DATA_EPI + 1)) emit_byte = nib_pkg::EPI_E1;
    else if    (frame_idx == 10'(OFF_DATA_EPI + 2)) emit_byte = nib_pkg::EPI_E2;
    else                                              emit_byte = nib_pkg::SYNC_BYTE;
  end

  // ---------------------------------------------------------------------------
  // Pre-fetch the source byte we'll need 2 cycles from now for the primary
  // nibble emit. The SPRAM has 1-cycle synchronous-read latency AND src_addr
  // itself is registered (NBA), so end-to-end the data we schedule in cycle K
  // is usable in cycle K+2. To emit primary[k] = mem[255-k] at frame_idx =
  // OFF_PRI_NIBS+k, schedule src_addr=255-k at frame_idx = OFF_PRI_NIBS+k-2.
  // ---------------------------------------------------------------------------

  wire [9:0] next2_frame_idx = frame_idx + 10'd2;
  wire       pre_pri_active  = (state == S_EMIT)
                               && (next2_frame_idx >= 10'(OFF_PRI_NIBS))
                               && (next2_frame_idx <  10'(OFF_PRI_NIBS + 256));
  wire [7:0] pre_pri_addr    = 8'd255 - 8'(next2_frame_idx - 10'(OFF_PRI_NIBS));

  // ---------------------------------------------------------------------------
  // State register
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (!rst_n) state <= S_IDLE;
    else        state <= state_next;
  end

  always_comb begin
    state_next = state;
    case (state)
      S_IDLE:  if (start)                                state_next = S_PASS1;
      S_PASS1: if (p1_cnt == 9'd256)                     state_next = S_EMIT;
      S_EMIT:  if (frame_idx == 10'(NIB_SIZE - 1))       state_next = S_DONE;
      S_DONE:  if (!start)                               state_next = S_IDLE;
      default:                                           state_next = S_IDLE;
    endcase
  end

  // ---------------------------------------------------------------------------
  // Main sequential block (single driver for all data-path registers)
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      p1_cnt    <= 9'd0;
      frame_idx <= 10'd0;
      xor_prev  <= 6'd0;
      vol_r     <= 8'd0;
      trk_r     <= 8'd0;
      sec_r     <= 8'd0;
      chk_r     <= 8'd0;
      src_addr  <= 8'd0;
      src_re    <= 1'b0;
      dst_addr  <= 10'd0;
      dst_din   <= 8'd0;
      dst_we    <= 1'b0;
      done      <= 1'b0;
      for (int i = 0; i < 86; i++) secondary[i] <= 6'd0;
    end else begin
      // Default outputs (overridden below as needed)
      dst_we <= 1'b0;
      src_re <= 1'b0;

      case (state)
        S_IDLE: begin
          done <= 1'b0;
          if (start) begin
            vol_r <= i_volume;
            trk_r <= i_track;
            sec_r <= i_sector;
            chk_r <= i_volume ^ i_track ^ i_sector;
            for (int i = 0; i < 86; i++) secondary[i] <= 6'd0;
            p1_cnt    <= 9'd0;
            frame_idx <= 10'd0;
            xor_prev  <= 6'd0;
            src_addr  <= 8'd0;
            src_re    <= 1'b1;
          end
        end

        S_PASS1: begin
          // Drive next src_addr for k = 0..255 (we already issued addr 0).
          if (p1_cnt < 9'd255) begin
            src_addr <= 8'(p1_cnt + 9'd1);
            src_re   <= 1'b1;
          end
          // Process src_dout = src[p1_cnt - 1] when p1_consume.
          if (p1_consume) begin
            secondary[sec_idx] <= secondary[sec_idx] | contrib;
          end
          p1_cnt <= p1_cnt + 9'd1;
        end

        S_EMIT: begin
          // Drive the destination write for the current frame_idx.
          dst_addr <= frame_idx;
          dst_din  <= emit_byte;
          dst_we   <= 1'b1;

          if (emit_is_data) begin
            xor_prev <= emit_raw;
          end

          // Pre-fetch source for next primary-nib byte.
          if (pre_pri_active) begin
            src_addr <= pre_pri_addr;
            src_re   <= 1'b1;
          end

          frame_idx <= frame_idx + 10'd1;
        end

        S_DONE: begin
          done <= 1'b1;
        end

        default: ;
      endcase
    end
  end

endmodule
