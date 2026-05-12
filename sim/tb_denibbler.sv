// tb_denibbler.sv
//
// Testbench for the denibbler (Verilator-friendly). Two modes:
//
//   GOOD case (default):
//     +NIB=path     nibblized source frame to feed in
//     +LSEC=path    expected logical sector (256 bytes)
//     +META=path    expected vol/trk/sec (3 bytes)
//     [+OUT=path]   optional dump of recovered payload
//     [+LABEL=id]
//     Asserts done, error=0, payload matches +LSEC, meta matches +META.
//
//   ERROR case:
//     +NIB=path
//     +EXPECT_ERROR=1
//     Asserts error=1 (done need not assert, and contents are ignored).

`include "nib_pkg.sv"

module tb_denibbler;

  import nib_pkg::*;

  localparam int LEAD_SYNC  = nib_pkg::DEFAULT_LEAD_SYNC;
  localparam int INTER_SYNC = nib_pkg::DEFAULT_INTER_SYNC;
  localparam int TAIL_SYNC  = nib_pkg::DEFAULT_TAIL_SYNC;
  localparam int NIB_SIZE   = LEAD_SYNC + ADDR_FIELD_SIZE + INTER_SYNC
                              + DATA_FIELD_SIZE + TAIL_SYNC;

  logic clk;
  initial clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n;
  logic start;
  logic done, error;
  logic [7:0] o_volume, o_track, o_sector;

  logic [9:0] src_addr;
  logic [7:0] src_dout;
  /* verilator lint_off UNUSEDSIGNAL */
  logic       src_re;
  /* verilator lint_on  UNUSEDSIGNAL */

  /* verilator lint_off UNUSEDSIGNAL */
  logic [9:0] dst_addr;
  /* verilator lint_on  UNUSEDSIGNAL */
  logic [7:0] dst_din;
  logic       dst_we;

  // Source SPRAM (NIB buffer, 1024 deep for safety)
  logic [7:0] src_mem [0:1023];
  always_ff @(posedge clk) begin
    src_dout <= src_mem[src_addr];
  end

  // Dest SPRAM (256 deep for the recovered logical sector)
  logic [7:0] dst_mem [0:255];
  always_ff @(posedge clk) begin
    if (dst_we) dst_mem[dst_addr[7:0]] <= dst_din;
  end

  logic [7:0] exp_lsec [0:255];
  logic [7:0] exp_meta [0:2];

  denibbler #(
    .LEAD_SYNC (LEAD_SYNC),
    .INTER_SYNC(INTER_SYNC),
    .TAIL_SYNC (TAIL_SYNC)
  ) dut (
    .clk      (clk),
    .rst_n    (rst_n),
    .start    (start),
    .done     (done),
    .error    (error),
    .o_volume (o_volume),
    .o_track  (o_track),
    .o_sector (o_sector),
    .src_addr (src_addr),
    .src_dout (src_dout),
    .src_re   (src_re),
    .dst_addr (dst_addr),
    .dst_din  (dst_din),
    .dst_we   (dst_we)
  );

  string nib_path;
  string lsec_path;
  string meta_path;
  string out_path;
  string label;
  /* verilator lint_off UNUSEDSIGNAL */
  string ex_err_s;
  /* verilator lint_on  UNUSEDSIGNAL */
  bit    expect_error;
  bit    have_out;
  bit    have_lsec;
  bit    have_meta;

  initial begin
    if (!$value$plusargs("NIB=%s", nib_path)) begin
      $display("FAIL: missing +NIB=path");
      $finish;
    end
    have_lsec = $value$plusargs("LSEC=%s", lsec_path);
    have_meta = $value$plusargs("META=%s", meta_path);
    have_out  = $value$plusargs("OUT=%s",  out_path);
    if (!$value$plusargs("LABEL=%s", label)) label = "tb_denibbler";
    expect_error = $value$plusargs("EXPECT_ERROR=%s", ex_err_s);

    // Init mems
    for (int i = 0; i < 1024; i++) src_mem[i] = 8'h00;
    for (int i = 0; i < 256;  i++) dst_mem[i] = 8'h00;
    for (int i = 0; i < 256;  i++) exp_lsec[i] = 8'h00;
    for (int i = 0; i < 3;    i++) exp_meta[i] = 8'h00;

    $readmemh(nib_path, src_mem);
    if (have_lsec) $readmemh(lsec_path, exp_lsec);
    if (have_meta) $readmemh(meta_path, exp_meta);

    rst_n = 1'b0;
    start = 1'b0;
    @(posedge clk); @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    start = 1'b1;
    @(posedge clk);
    start = 1'b0;

    // Wait for done or error, with timeout.
    fork
      begin : wait_finish
        wait (done == 1'b1 || error == 1'b1);
      end
      begin : timeout
        repeat (6000) @(posedge clk);
        $display("FAIL [%s]: timeout waiting for done/error", label);
        $finish;
      end
    join_any
    disable fork;

    // Allow one more cycle for trailing writes / sticky error to settle.
    @(posedge clk);

    if (expect_error) begin
      if (error == 1'b1)
        $display("PASS [%s] (error raised as expected)", label);
      else
        $display("FAIL [%s]: expected error=1, got error=%b done=%b",
                 label, error, done);
    end else begin
      automatic int mismatches = 0;
      if (error == 1'b1) begin
        $display("FAIL [%s]: unexpected error=1", label);
        $finish;
      end
      if (done != 1'b1) begin
        $display("FAIL [%s]: done never asserted", label);
        $finish;
      end
      if (have_meta) begin
        if (o_volume !== exp_meta[0]) begin
          $display("  [%s] volume mismatch: expected %02X, got %02X",
                   label, exp_meta[0], o_volume);
          mismatches++;
        end
        if (o_track !== exp_meta[1]) begin
          $display("  [%s] track mismatch: expected %02X, got %02X",
                   label, exp_meta[1], o_track);
          mismatches++;
        end
        if (o_sector !== exp_meta[2]) begin
          $display("  [%s] sector mismatch: expected %02X, got %02X",
                   label, exp_meta[2], o_sector);
          mismatches++;
        end
      end
      if (have_lsec) begin
        for (int i = 0; i < 256; i++) begin
          if (dst_mem[i] !== exp_lsec[i]) begin
            if (mismatches < 8) begin
              $display("  [%s] payload mismatch @ 0x%02X: expected %02X, got %02X",
                       label, i, exp_lsec[i], dst_mem[i]);
            end
            mismatches++;
          end
        end
      end
      if (have_out) $writememh(out_path, dst_mem);

      if (mismatches == 0)
        $display("PASS [%s] (256 payload bytes + 3 meta bytes match)", label);
      else
        $display("FAIL [%s]: %0d mismatch(es)", label, mismatches);
    end

    $finish;
  end

endmodule
