// denibbler.sv
//
// Apple II DOS 3.3 sector decoder. Reads a full RWTS-visible sector frame
// from a source SPRAM, decodes the address field and the 6-and-2 data field,
// and writes the recovered 256-byte logical sector to a destination SPRAM
// (plus outputs vol/trk/sec from the address field).
//
// SPRAM timing model (both ports):
//   read:  one-cycle latency. src_addr at cycle N -> src_dout at cycle N+1.
//   write: posted; takes effect on the clock edge after dst_we=1.
//
// The denibbler scans the source forward from address 0 looking for
//   D5 AA 96   (address prologue)
// then reads vol/trk/sec/chk in 4-and-4 form and the address epilogue, then
// scans for
//   D5 AA AD   (data prologue)
// and reads 343 disk bytes + 3 epilogue bytes. Raises `error` (sticky until
// next `start`) on any malformation. `done` only asserts on clean decode.
//
// Important: at the cycle a prologue is matched, `src_dout` already holds
// the byte immediately following the prologue (because src reads pipeline
// 1-ahead). That byte must be captured on the match cycle, not the next.

`include "nib_pkg.sv"

module denibbler #(
  parameter int LEAD_SYNC  = nib_pkg::DEFAULT_LEAD_SYNC,
  parameter int INTER_SYNC = nib_pkg::DEFAULT_INTER_SYNC,
  parameter int TAIL_SYNC  = nib_pkg::DEFAULT_TAIL_SYNC
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        start,
  output logic        done,
  output logic        error,
  output logic [7:0]  o_volume,
  output logic [7:0]  o_track,
  output logic [7:0]  o_sector,

  // source SPRAM (NIB_SIZE x 8): RWTS frame
  output logic [9:0]  src_addr,
  input  logic [7:0]  src_dout,
  output logic        src_re,

  // dest SPRAM (256 x 8): logical sector
  output logic [9:0]  dst_addr,
  output logic [7:0]  dst_din,
  output logic        dst_we
);

  // Package references are fully qualified (no `import`) so that synthesis
  // tools with limited SystemVerilog support (e.g. yosys 0.65's built-in
  // parser) accept this file alongside `nib_pkg.sv`.

  localparam int NIB_SIZE   = LEAD_SYNC + nib_pkg::ADDR_FIELD_SIZE + INTER_SYNC
                              + nib_pkg::DATA_FIELD_SIZE + TAIL_SYNC;
  localparam int SCAN_LIMIT = 1024;  // give up after this many bytes scanned

  typedef enum logic [3:0] {
    S_IDLE       = 4'd0,
    S_SCAN_ADDR  = 4'd1,
    S_RD_AF      = 4'd2,
    S_SCAN_DATA  = 4'd3,
    S_RD_DF      = 4'd4,
    S_RD_DF_EPI  = 4'd5,
    S_EMIT       = 4'd6,
    S_DONE       = 4'd7,
    S_ERROR      = 4'd8
  } state_t;

  state_t state, state_next;

  // ---------------------------------------------------------------------------
  // Source-side rolling state
  // ---------------------------------------------------------------------------
  logic [9:0] rd_idx;        // address the FSM most recently presented
  logic [7:0] hist [0:2];    // hist[2]=oldest, hist[0]=newest (= src_dout at previous cycle)
  logic [1:0] rd_valid_count;// 0..3 (saturated)
  wire        rd_valid = (rd_valid_count == 2'd3);

  // ---------------------------------------------------------------------------
  // Address-field decode
  // ---------------------------------------------------------------------------
  logic [3:0] af_cnt;        // 0..9 (10 bytes after vol_lo capture)
  logic [7:0] vol_lo_r, trk_lo_r, sec_lo_r, chk_lo_r;
  logic [7:0] vol_r,    trk_r,    sec_r;

  // ---------------------------------------------------------------------------
  // Data-field decode
  // ---------------------------------------------------------------------------
  logic [9:0] df_cnt;        // 1..342 (raw value index; 0 captured at match cycle)
  logic [1:0] de_cnt;        // 0..2 epilogue
  logic [5:0] xor_prev;

  // `secondary` is 86 deep with two distinct write sites (prologue match
  // and the running data-field decode); we leave it as flops because both
  // factors make BRAM mapping awkward. `primary` is the big win (256 × 6).
  logic [5:0] secondary [0:85];
  (* ramstyle = "block_ram" *) (* syn_ramstyle = "block_ram" *)
  logic [5:0] primary   [0:255];

  // ---------------------------------------------------------------------------
  // Emit
  //
  // The emit phase reads `primary` and `secondary` synchronously so they can
  // be inferred as iCE40 BRAM (`SB_RAM40_4K`) instead of large flop arrays.
  // Each cycle we issue one read (combinational address driven from
  // `emit_cnt`) and write the byte computed from the PREVIOUS cycle's
  // registered read outputs.
  // ---------------------------------------------------------------------------
  logic [8:0] emit_cnt;      // 0..256 (read-issue counter; write trails by 1)
  logic [5:0] pri_dout_r;    // registered read of primary  [em_i_comb]
  logic [5:0] sec_dout_r;    // registered read of secondary[em_si_comb]
  logic [2:0] em_sh_r;       // latched sec_shift_for(em_i) for the cycle's write
  logic [7:0] em_i_r;        // latched em_i for the cycle's write (dst_addr)

  // Recombine helpers (mirror Python).
  function automatic logic [1:0] bitrev2(input logic [1:0] x);
    bitrev2 = {x[0], x[1]};
  endfunction

  function automatic logic [6:0] sec_idx_for(input logic [7:0] i);
    if      (i < 8'd86)  sec_idx_for = i[6:0];
    else if (i < 8'd172) sec_idx_for = 7'(i - 8'd86);
    else                 sec_idx_for = 7'(i - 8'd172);
  endfunction

  function automatic logic [2:0] sec_shift_for(input logic [7:0] i);
    if      (i < 8'd86)  sec_shift_for = 3'd0;
    else if (i < 8'd172) sec_shift_for = 3'd2;
    else                 sec_shift_for = 3'd4;
  endfunction

  // Scan-window match (combinational on hist).
  wire match_addr_pro = rd_valid
                       && (hist[2] == nib_pkg::ADDR_P0)
                       && (hist[1] == nib_pkg::ADDR_P1)
                       && (hist[0] == nib_pkg::ADDR_P2);
  wire match_data_pro = rd_valid
                       && (hist[2] == nib_pkg::DATA_P0)
                       && (hist[1] == nib_pkg::DATA_P1)
                       && (hist[0] == nib_pkg::DATA_P2);

  // Inverse-GCR lookup of the current src_dout.
  wire [6:0] inv       = nib_pkg::gcr_decode(src_dout);
  wire       inv_valid = inv[6];
  wire [5:0] inv_value = inv[5:0];

  // ---------------------------------------------------------------------------
  // Hoisted combinational helpers (avoid `automatic` inside always_ff bodies
  // for synthesis tools with a strict block-nesting model, e.g. yosys 0.65).
  // ---------------------------------------------------------------------------

  // S_RD_DF: data-field decode helpers (valid only while in that state).
  wire [5:0] df_raw_v  = inv_value ^ xor_prev;
  wire [7:0] df_pi     = 8'd255 - 8'(df_cnt - 10'd86);

  // S_EMIT read-issue side (combinational, drives the synchronous RAM reads).
  wire [7:0] em_i_comb  = emit_cnt[7:0];
  wire [6:0] em_si_comb = sec_idx_for (em_i_comb);
  wire [2:0] em_sh_comb = sec_shift_for(em_i_comb);

  // S_EMIT write side (uses the previous cycle's REGISTERED reads).
  wire [1:0] em_rev_r   = 2'((sec_dout_r >> em_sh_r) & 6'd3);
  wire [1:0] em_lo2_r   = bitrev2(em_rev_r);

  // S_RD_AF: pre-computed 4-and-4 decode wires for each (lo_r, src_dout) pair.
  // Only one of these is "the right one" in any given cycle (selected by
  // af_cnt), but elevating the function calls out of the case body avoids
  // yosys "no driver in dead branch" warnings on the inlined function nets.
  wire [7:0] af_vol_dec   = nib_pkg::dec4and4      (vol_lo_r, src_dout);
  wire       af_vol_valid = nib_pkg::dec4and4_valid(vol_lo_r, src_dout);
  wire [7:0] af_trk_dec   = nib_pkg::dec4and4      (trk_lo_r, src_dout);
  wire       af_trk_valid = nib_pkg::dec4and4_valid(trk_lo_r, src_dout);
  wire [7:0] af_sec_dec   = nib_pkg::dec4and4      (sec_lo_r, src_dout);
  wire       af_sec_valid = nib_pkg::dec4and4_valid(sec_lo_r, src_dout);
  wire [7:0] af_chk_dec   = nib_pkg::dec4and4      (chk_lo_r, src_dout);
  wire       af_chk_valid = nib_pkg::dec4and4_valid(chk_lo_r, src_dout);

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
      S_IDLE:       if (start)                                state_next = S_SCAN_ADDR;
      S_SCAN_ADDR:  begin
                     if (match_addr_pro)                     state_next = S_RD_AF;
                     else if (rd_idx == 10'(SCAN_LIMIT - 1)) state_next = S_ERROR;
                   end
      S_RD_AF:      if (af_cnt == 4'd9)                      state_next = S_SCAN_DATA;
      S_SCAN_DATA:  begin
                     if (match_data_pro)                     state_next = S_RD_DF;
                     else if (rd_idx == 10'(SCAN_LIMIT - 1)) state_next = S_ERROR;
                   end
      S_RD_DF:      if (df_cnt == 10'(nib_pkg::GCR_BYTE_COUNT - 1))   state_next = S_RD_DF_EPI;
      S_RD_DF_EPI:  if (de_cnt == 2'd2)                      state_next = S_EMIT;
      S_EMIT:       if (emit_cnt == 9'd256)                  state_next = S_DONE;
      S_DONE:       if (!start)                              state_next = S_IDLE;
      S_ERROR:      if (!start)                              state_next = S_IDLE;
      default:                                               state_next = S_IDLE;
    endcase
  end

  // ---------------------------------------------------------------------------
  // Main sequential block
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_idx         <= 10'd0;
      rd_valid_count <= 2'd0;
      af_cnt         <= 4'd0;
      df_cnt         <= 10'd0;
      de_cnt         <= 2'd0;
      emit_cnt       <= 9'd0;
      pri_dout_r     <= 6'd0;
      sec_dout_r     <= 6'd0;
      em_sh_r        <= 3'd0;
      em_i_r         <= 8'd0;
      xor_prev       <= 6'd0;
      vol_lo_r       <= 8'd0; trk_lo_r <= 8'd0; sec_lo_r <= 8'd0; chk_lo_r <= 8'd0;
      vol_r          <= 8'd0; trk_r    <= 8'd0; sec_r    <= 8'd0;
      o_volume       <= 8'd0; o_track  <= 8'd0; o_sector <= 8'd0;
      src_addr       <= 10'd0;
      src_re         <= 1'b0;
      dst_addr       <= 10'd0;
      dst_din        <= 8'd0;
      dst_we         <= 1'b0;
      done           <= 1'b0;
      error          <= 1'b0;
      for (int i = 0; i < 3; i++) hist[i] <= 8'd0;
      // `secondary` and `primary` deliberately not reset: every entry is
      // written during S_RD_DF before being read in S_EMIT, and avoiding
      // the per-entry reset assignment is what lets yosys map `primary`
      // (and potentially `secondary`) to an `SB_RAM40_4K` block rather
      // than to flops.
    end else begin
      dst_we <= 1'b0;
      src_re <= 1'b0;

      case (state)
        // ----------------------------- IDLE -------------------------------
        S_IDLE: begin
          done  <= 1'b0;
          error <= 1'b0;
          if (start) begin
            rd_idx          <= 10'd0;
            rd_valid_count  <= 2'd0;
            af_cnt          <= 4'd0;
            df_cnt          <= 10'd0;
            de_cnt          <= 2'd0;
            emit_cnt        <= 9'd0;
            xor_prev        <= 6'd0;
            src_addr        <= 10'd0;
            src_re          <= 1'b1;
            for (int i = 0; i < 3; i++) hist[i] <= 8'd0;
          end
        end

        // ----------------------------- SCAN_ADDR --------------------------
        S_SCAN_ADDR: begin
          // Pre-fetch next byte.
          src_addr <= rd_idx + 10'd1;
          src_re   <= 1'b1;
          rd_idx   <= rd_idx + 10'd1;

          // Shift hist with this cycle's src_dout.
          hist[2] <= hist[1];
          hist[1] <= hist[0];
          hist[0] <= src_dout;
          if (rd_valid_count < 2'd3) rd_valid_count <= rd_valid_count + 2'd1;

          // On match, the CURRENT src_dout is vol_lo (the byte just after
          // the prologue). Capture it now.
          if (match_addr_pro) begin
            vol_lo_r <= src_dout;
            af_cnt   <= 4'd0;
          end
        end

        // ----------------------------- RD_AF ------------------------------
        // af_cnt order (consuming src_dout each cycle):
        //   0: vol_hi  -> vol_r = nib_pkg::dec4and4(vol_lo_r, src_dout); validate
        //   1: trk_lo  -> trk_lo_r
        //   2: trk_hi  -> trk_r; validate
        //   3: sec_lo
        //   4: sec_r;   validate
        //   5: chk_lo
        //   6: chk_hi  -> verify chk and (vol^trk^sec); validate
        //   7: epi[0]  -> must be DE
        //   8: epi[1]  -> must be AA
        //   9: epi[2]  -> must be EB; latch outputs; reset hist for next scan
        S_RD_AF: begin
          src_addr <= rd_idx + 10'd1;
          src_re   <= 1'b1;
          rd_idx   <= rd_idx + 10'd1;

          case (af_cnt)
            4'd0: begin
              if (!af_vol_valid) error <= 1'b1;
              vol_r <= af_vol_dec;
            end
            4'd1: trk_lo_r <= src_dout;
            4'd2: begin
              if (!af_trk_valid) error <= 1'b1;
              trk_r <= af_trk_dec;
            end
            4'd3: sec_lo_r <= src_dout;
            4'd4: begin
              if (!af_sec_valid) error <= 1'b1;
              sec_r <= af_sec_dec;
            end
            4'd5: chk_lo_r <= src_dout;
            4'd6: begin
              if (!af_chk_valid) error <= 1'b1;
              if (af_chk_dec != (vol_r ^ trk_r ^ sec_r))
                error <= 1'b1;
            end
            4'd7: if (src_dout != nib_pkg::EPI_E0) error <= 1'b1;
            4'd8: if (src_dout != nib_pkg::EPI_E1) error <= 1'b1;
            4'd9: begin
              if (src_dout != nib_pkg::EPI_E2) error <= 1'b1;
              o_volume <= vol_r;
              o_track  <= trk_r;
              o_sector <= sec_r;
              for (int i = 0; i < 3; i++) hist[i] <= 8'd0;
              rd_valid_count <= 2'd0;
            end
            default: ;
          endcase

          af_cnt <= af_cnt + 4'd1;
        end

        // ----------------------------- SCAN_DATA --------------------------
        S_SCAN_DATA: begin
          src_addr <= rd_idx + 10'd1;
          src_re   <= 1'b1;
          rd_idx   <= rd_idx + 10'd1;

          hist[2] <= hist[1];
          hist[1] <= hist[0];
          hist[0] <= src_dout;
          if (rd_valid_count < 2'd3) rd_valid_count <= rd_valid_count + 2'd1;

          // On match, src_dout holds the first body byte (raw[0]).
          if (match_data_pro) begin
            if (!inv_valid) begin
              error <= 1'b1;
            end else begin
              // raw[0] = inv_value (chain[0] = raw[0] XOR 0 = raw[0])
              // secondary[85] = raw[0]
              secondary[85] <= inv_value;
              xor_prev      <= inv_value;
              df_cnt        <= 10'd1;   // next cycle processes raw[1]
            end
          end
        end

        // ----------------------------- RD_DF ------------------------------
        // df_cnt enters S_RD_DF at value 1 (raw[0] was captured on match).
        // For df_cnt in [1, 341]: process raw[df_cnt] = inv_value XOR xor_prev
        //   df_cnt in [1,  85]: secondary[85 - df_cnt]
        //   df_cnt in [86,341]: primary[255 - (df_cnt - 86)]
        // For df_cnt == 342: the checksum byte; inv_value must equal xor_prev.
        S_RD_DF: begin
          src_addr <= rd_idx + 10'd1;
          src_re   <= 1'b1;
          rd_idx   <= rd_idx + 10'd1;

          if (!inv_valid) error <= 1'b1;

          if (df_cnt < 10'd342) begin
            if (df_cnt < 10'd86) begin
              secondary[7'd85 - df_cnt[6:0]] <= df_raw_v;
            end else begin
              primary[df_pi] <= df_raw_v;
            end
            xor_prev <= df_raw_v;
          end else begin
            // df_cnt == 342: checksum
            if (inv_value != xor_prev) error <= 1'b1;
          end

          df_cnt <= df_cnt + 10'd1;
        end

        // ----------------------------- RD_DF_EPI --------------------------
        S_RD_DF_EPI: begin
          src_addr <= rd_idx + 10'd1;
          src_re   <= 1'b1;
          rd_idx   <= rd_idx + 10'd1;

          case (de_cnt)
            2'd0: if (src_dout != nib_pkg::EPI_E0) error <= 1'b1;
            2'd1: if (src_dout != nib_pkg::EPI_E1) error <= 1'b1;
            2'd2: if (src_dout != nib_pkg::EPI_E2) error <= 1'b1;
            default: ;
          endcase
          de_cnt <= de_cnt + 2'd1;
        end

        // ----------------------------- EMIT -------------------------------
        // Two pipeline stages folded into one always_ff body:
        //   READ  (issued every cycle while emit_cnt < 256):
        //     pri_dout_r <= primary  [em_i_comb]
        //     sec_dout_r <= secondary[em_si_comb]
        //     em_sh_r    <= em_sh_comb
        //     em_i_r     <= em_i_comb
        //   WRITE (fires every cycle for emit_cnt in [1, 256]):
        //     dst[em_i_r] <= {pri_dout_r, em_lo2_r}    // 1-cycle-delayed
        //
        // At emit_cnt==0 we issue the read for byte 0 but skip the write
        // (the registered reads still hold stale values). At emit_cnt==256
        // we stop issuing reads but the final write (byte 255) still fires
        // from the previously-latched em_i_r/pri_dout_r/etc.
        S_EMIT: begin
          if (emit_cnt < 9'd256) begin
            pri_dout_r <= primary  [em_i_comb];
            sec_dout_r <= secondary[em_si_comb];
            em_sh_r    <= em_sh_comb;
            em_i_r     <= em_i_comb;
          end

          if ((emit_cnt >= 9'd1) && (emit_cnt <= 9'd256)) begin
            dst_addr <= 10'(em_i_r);
            dst_din  <= {pri_dout_r, em_lo2_r};
            dst_we   <= 1'b1;
          end

          emit_cnt <= emit_cnt + 9'd1;
        end

        // ----------------------------- DONE / ERROR -----------------------
        S_DONE: begin
          if (error == 1'b0) done <= 1'b1;
        end

        S_ERROR: begin
          error <= 1'b1;
          done  <= 1'b0;
        end

        default: ;
      endcase
    end
  end

endmodule
