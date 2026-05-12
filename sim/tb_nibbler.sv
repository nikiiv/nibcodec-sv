// tb_nibbler.sv
//
// Testbench for the nibbler module (Verilator-friendly).
// Loads a logical sector and vol/trk/sec metadata, runs the DUT, dumps the
// resulting nib buffer. If +EXPECTED is given, also compares the result in-sim
// and reports PASS / FAIL.
//
// Invocation:
//   ./obj_dir/Vtb_nibbler +LSEC=path/x.lsec.hex +META=path/x.meta.hex \
//                         +OUT=path/x.nib.actual.hex \
//                         [+EXPECTED=path/x.nib.hex] \
//                         [+LABEL=case_id]

`include "nib_pkg.sv"

module tb_nibbler;

  import nib_pkg::*;

  localparam int LEAD_SYNC  = nib_pkg::DEFAULT_LEAD_SYNC;
  localparam int INTER_SYNC = nib_pkg::DEFAULT_INTER_SYNC;
  localparam int TAIL_SYNC  = nib_pkg::DEFAULT_TAIL_SYNC;
  localparam int NIB_SIZE   = LEAD_SYNC + ADDR_FIELD_SIZE + INTER_SYNC
                              + DATA_FIELD_SIZE + TAIL_SYNC;

  // --------------- clock / reset
  logic clk;
  initial clk = 1'b0;
  always #5 clk = ~clk;     // 100 MHz

  logic rst_n;

  // --------------- DUT IO
  logic        start;
  logic [7:0]  i_volume, i_track, i_sector;
  logic        done;

  logic [7:0]  src_addr;
  logic [7:0]  src_dout;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        src_re;   // SPRAM model has no enable; signal is observed-only here
  /* verilator lint_on  UNUSEDSIGNAL */

  logic [9:0]  dst_addr;
  logic [7:0]  dst_din;
  logic        dst_we;

  // --------------- source SPRAM model (256 x 8)
  logic [7:0] src_mem [0:255];
  always_ff @(posedge clk) begin
    // Single-port: this TB only reads (writes happen via $readmemh).
    src_dout <= src_mem[src_addr];
  end

  // --------------- dest SPRAM model (NIB_SIZE x 8)
  // Allocate generous (1024) to cover plausible parameter sweeps.
  logic [7:0] dst_mem [0:1023];
  always_ff @(posedge clk) begin
    if (dst_we) dst_mem[dst_addr] <= dst_din;
  end

  // --------------- metadata loaded from a 3-byte hex file
  logic [7:0] meta_mem [0:2];

  // --------------- DUT
  nibbler #(
    .LEAD_SYNC (LEAD_SYNC),
    .INTER_SYNC(INTER_SYNC),
    .TAIL_SYNC (TAIL_SYNC)
  ) dut (
    .clk      (clk),
    .rst_n    (rst_n),
    .start    (start),
    .i_volume (i_volume),
    .i_track  (i_track),
    .i_sector (i_sector),
    .done     (done),
    .src_addr (src_addr),
    .src_dout (src_dout),
    .src_re   (src_re),
    .dst_addr (dst_addr),
    .dst_din  (dst_din),
    .dst_we   (dst_we)
  );

  // --------------- expected-result memory (for in-sim compare)
  logic [7:0] exp_mem [0:1023];

  // --------------- string plusargs
  string lsec_path;
  string meta_path;
  string out_path;
  string exp_path;
  string label;
  bit    have_exp;

  initial begin
    if (!$value$plusargs("LSEC=%s",  lsec_path)) begin
      $display("FAIL: missing +LSEC=path");
      $finish;
    end
    if (!$value$plusargs("META=%s",  meta_path)) begin
      $display("FAIL: missing +META=path");
      $finish;
    end
    if (!$value$plusargs("OUT=%s",   out_path)) begin
      $display("FAIL: missing +OUT=path");
      $finish;
    end
    have_exp = $value$plusargs("EXPECTED=%s", exp_path);
    if (!$value$plusargs("LABEL=%s", label)) label = "tb_nibbler";

    // Init mems
    for (int i = 0; i < 256;  i++) src_mem[i] = 8'h00;
    for (int i = 0; i < 1024; i++) dst_mem[i] = 8'h00;
    for (int i = 0; i < 1024; i++) exp_mem[i] = 8'h00;
    for (int i = 0; i < 3;    i++) meta_mem[i] = 8'h00;

    $readmemh(lsec_path, src_mem);
    $readmemh(meta_path, meta_mem);
    if (have_exp) $readmemh(exp_path, exp_mem);

    i_volume = meta_mem[0];
    i_track  = meta_mem[1];
    i_sector = meta_mem[2];

    rst_n = 1'b0;
    start = 1'b0;
    @(posedge clk); @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    start = 1'b1;
    @(posedge clk);
    start = 1'b0;

    // Wait for done; cap to a generous bound.
    fork
      begin : wait_done
        wait (done == 1'b1);
      end
      begin : timeout
        repeat (4000) @(posedge clk);
        $display("FAIL [%s]: timeout waiting for done", label);
        $finish;
      end
    join_any
    disable fork;

    // Give one more cycle for any final write to settle (dst_we is registered).
    @(posedge clk);

    // Dump and compare
    $writememh(out_path, dst_mem, 0, NIB_SIZE - 1);

    if (have_exp) begin
      automatic int mismatches = 0;
      for (int i = 0; i < NIB_SIZE; i++) begin
        if (dst_mem[i] !== exp_mem[i]) begin
          if (mismatches < 8) begin
            $display("  [%s] mismatch @ 0x%03X: expected %02X, got %02X",
                     label, i, exp_mem[i], dst_mem[i]);
          end
          mismatches++;
        end
      end
      if (mismatches == 0)
        $display("PASS [%s] (%0d bytes)", label, NIB_SIZE);
      else
        $display("FAIL [%s]: %0d byte mismatch(es) out of %0d",
                 label, mismatches, NIB_SIZE);
    end else begin
      $display("DONE [%s]: %0d bytes written to %s", label, NIB_SIZE, out_path);
    end

    $finish;
  end

endmodule
