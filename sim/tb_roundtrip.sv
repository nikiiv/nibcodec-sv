// tb_roundtrip.sv
//
// Wires the nibbler and denibbler back-to-back through a shared NIB SPRAM.
// Loads a logical sector + metadata, runs the nibbler, then the denibbler,
// and asserts that the recovered (payload, vol, trk, sec) tuple matches the
// input. This exercises the two modules as a complete pair.
//
// Invocation:
//   ./obj_dir/tb_roundtrip +LSEC=path/x.lsec.hex +META=path/x.meta.hex \
//                          [+LABEL=case_id]

`include "nib_pkg.sv"

module tb_roundtrip;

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

  // ----------- input SPRAM (logical sector, 256 x 8)
  logic [7:0] in_mem [0:255];
  logic [7:0] in_addr;
  logic [7:0] in_dout;
  /* verilator lint_off UNUSEDSIGNAL */
  logic       in_re;
  /* verilator lint_on  UNUSEDSIGNAL */
  always_ff @(posedge clk) in_dout <= in_mem[in_addr];

  // ----------- nib SPRAM (RWTS frame, sized 1024 x 8 for safety)
  logic [7:0] nib_mem [0:1023];
  // Nibbler drives:
  logic [9:0] nib_w_addr;
  logic [7:0] nib_w_din;
  logic       nib_w_we;
  // Denibbler drives:
  logic [9:0] nib_r_addr;
  logic [7:0] nib_r_dout;
  /* verilator lint_off UNUSEDSIGNAL */
  logic       nib_r_re;
  /* verilator lint_on  UNUSEDSIGNAL */
  // Multiplex address between nibbler-write and denibbler-read so the single
  // memory can serve both. (Their phases never overlap.)
  logic       nib_in_phase;     // 0 = nibble writing; 1 = denibble reading
  wire [9:0]  nib_addr_mux = nib_in_phase ? nib_r_addr : nib_w_addr;
  always_ff @(posedge clk) begin
    if (!nib_in_phase && nib_w_we) nib_mem[nib_w_addr] <= nib_w_din;
    nib_r_dout <= nib_mem[nib_addr_mux];
  end

  // ----------- output SPRAM (recovered logical sector, 256 x 8)
  logic [7:0] out_mem [0:255];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [9:0] out_addr;
  /* verilator lint_on  UNUSEDSIGNAL */
  logic [7:0] out_din;
  logic       out_we;
  always_ff @(posedge clk) begin
    if (out_we) out_mem[out_addr[7:0]] <= out_din;
  end

  // ----------- control + metadata
  logic [7:0] meta_mem [0:2];
  logic       nib_start, nib_done;
  logic       de_start,  de_done, de_error;
  logic [7:0] o_volume, o_track, o_sector;

  // ----------- DUTs
  nibbler #(
    .LEAD_SYNC (LEAD_SYNC),
    .INTER_SYNC(INTER_SYNC),
    .TAIL_SYNC (TAIL_SYNC)
  ) nib (
    .clk     (clk),
    .rst_n   (rst_n),
    .start   (nib_start),
    .i_volume(meta_mem[0]),
    .i_track (meta_mem[1]),
    .i_sector(meta_mem[2]),
    .done    (nib_done),
    .src_addr(in_addr),
    .src_dout(in_dout),
    .src_re  (in_re),
    .dst_addr(nib_w_addr),
    .dst_din (nib_w_din),
    .dst_we  (nib_w_we)
  );

  denibbler #(
    .LEAD_SYNC (LEAD_SYNC),
    .INTER_SYNC(INTER_SYNC),
    .TAIL_SYNC (TAIL_SYNC)
  ) denib (
    .clk     (clk),
    .rst_n   (rst_n),
    .start   (de_start),
    .done    (de_done),
    .error   (de_error),
    .o_volume(o_volume),
    .o_track (o_track),
    .o_sector(o_sector),
    .src_addr(nib_r_addr),
    .src_dout(nib_r_dout),
    .src_re  (nib_r_re),
    .dst_addr(out_addr),
    .dst_din (out_din),
    .dst_we  (out_we)
  );

  string lsec_path;
  string meta_path;
  string label;

  initial begin
    if (!$value$plusargs("LSEC=%s", lsec_path)) begin
      $display("FAIL: missing +LSEC=path");
      $finish;
    end
    if (!$value$plusargs("META=%s", meta_path)) begin
      $display("FAIL: missing +META=path");
      $finish;
    end
    if (!$value$plusargs("LABEL=%s", label)) label = "tb_roundtrip";

    for (int i = 0; i < 256;  i++) in_mem[i] = 8'h00;
    for (int i = 0; i < 1024; i++) nib_mem[i] = 8'h00;
    for (int i = 0; i < 256;  i++) out_mem[i] = 8'h00;
    for (int i = 0; i < 3;    i++) meta_mem[i] = 8'h00;

    $readmemh(lsec_path, in_mem);
    $readmemh(meta_path, meta_mem);

    rst_n        = 1'b0;
    nib_start    = 1'b0;
    de_start     = 1'b0;
    nib_in_phase = 1'b0;
    @(posedge clk); @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    // ----- nibble phase
    nib_in_phase = 1'b0;
    nib_start = 1'b1;
    @(posedge clk);
    nib_start = 1'b0;

    fork
      begin : wait_nib
        wait (nib_done == 1'b1);
      end
      begin : nib_timeout
        repeat (4000) @(posedge clk);
        $display("FAIL [%s]: nibbler timeout", label);
        $finish;
      end
    join_any
    disable fork;
    @(posedge clk);

    // ----- denibble phase
    nib_in_phase = 1'b1;
    de_start = 1'b1;
    @(posedge clk);
    de_start = 1'b0;

    fork
      begin : wait_de
        wait (de_done == 1'b1 || de_error == 1'b1);
      end
      begin : de_timeout
        repeat (6000) @(posedge clk);
        $display("FAIL [%s]: denibbler timeout", label);
        $finish;
      end
    join_any
    disable fork;
    @(posedge clk);

    // ----- compare
    if (de_error == 1'b1) begin
      $display("FAIL [%s]: denibbler raised error", label);
    end else if (de_done == 1'b0) begin
      $display("FAIL [%s]: denibbler never asserted done", label);
    end else begin
      automatic int mismatches = 0;
      if (o_volume !== meta_mem[0]) begin
        $display("  [%s] volume mismatch: expected %02X got %02X",
                 label, meta_mem[0], o_volume);
        mismatches++;
      end
      if (o_track !== meta_mem[1]) begin
        $display("  [%s] track mismatch: expected %02X got %02X",
                 label, meta_mem[1], o_track);
        mismatches++;
      end
      if (o_sector !== meta_mem[2]) begin
        $display("  [%s] sector mismatch: expected %02X got %02X",
                 label, meta_mem[2], o_sector);
        mismatches++;
      end
      for (int i = 0; i < 256; i++) begin
        if (out_mem[i] !== in_mem[i]) begin
          if (mismatches < 8) begin
            $display("  [%s] payload mismatch @ 0x%02X: expected %02X got %02X",
                     label, i, in_mem[i], out_mem[i]);
          end
          mismatches++;
        end
      end
      if (mismatches == 0)
        $display("PASS [%s] (round-trip identity: 256 payload + 3 meta)", label);
      else
        $display("FAIL [%s]: %0d mismatch(es)", label, mismatches);
    end

    $finish;
  end

endmodule
