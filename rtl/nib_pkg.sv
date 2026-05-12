// nib_pkg.sv
//
// Shared constants and helper functions for the Apple II DOS 3.3
// nibbler / denibbler module pair.
//
// All sizes and tables match py/nib_codec.py byte-for-byte. The Python file
// is the authoritative source of the spec; this is its Verilog mirror.

`ifndef NIB_PKG_SV
`define NIB_PKG_SV

package nib_pkg;

  // ---------------------------------------------------------------------------
  // Sizes
  // ---------------------------------------------------------------------------

  localparam int LSEC_SIZE       = 256;  // logical sector size
  localparam int ADDR_FIELD_SIZE = 14;   // 3 prologue + 8 (4&4) + 3 epilogue
  localparam int DATA_FIELD_SIZE = 349;  // 3 prologue + 343 GCR + 3 epilogue
  localparam int RAW_NIB_COUNT   = 342;  // 86 secondary + 256 primary
  localparam int GCR_BYTE_COUNT  = 343;  // 342 chained deltas + 1 checksum

  // Default sync-gap sizes (overridable from the top-level parameter).
  localparam int DEFAULT_LEAD_SYNC  = 5;
  localparam int DEFAULT_INTER_SYNC = 5;
  localparam int DEFAULT_TAIL_SYNC  = 5;

  // ---------------------------------------------------------------------------
  // Sentinel byte constants
  // ---------------------------------------------------------------------------

  localparam logic [7:0] ADDR_P0 = 8'hD5;
  localparam logic [7:0] ADDR_P1 = 8'hAA;
  localparam logic [7:0] ADDR_P2 = 8'h96;

  localparam logic [7:0] DATA_P0 = 8'hD5;
  localparam logic [7:0] DATA_P1 = 8'hAA;
  localparam logic [7:0] DATA_P2 = 8'hAD;

  localparam logic [7:0] EPI_E0  = 8'hDE;
  localparam logic [7:0] EPI_E1  = 8'hAA;
  localparam logic [7:0] EPI_E2  = 8'hEB;

  localparam logic [7:0] SYNC_BYTE = 8'hFF;

  // ---------------------------------------------------------------------------
  // 6-and-2 GCR translation table (6-bit value -> disk byte).
  // ---------------------------------------------------------------------------

  function automatic logic [7:0] gcr_encode(input logic [5:0] v);
    case (v)
      6'd00: gcr_encode = 8'h96; 6'd01: gcr_encode = 8'h97;
      6'd02: gcr_encode = 8'h9A; 6'd03: gcr_encode = 8'h9B;
      6'd04: gcr_encode = 8'h9D; 6'd05: gcr_encode = 8'h9E;
      6'd06: gcr_encode = 8'h9F; 6'd07: gcr_encode = 8'hA6;
      6'd08: gcr_encode = 8'hA7; 6'd09: gcr_encode = 8'hAB;
      6'd10: gcr_encode = 8'hAC; 6'd11: gcr_encode = 8'hAD;
      6'd12: gcr_encode = 8'hAE; 6'd13: gcr_encode = 8'hAF;
      6'd14: gcr_encode = 8'hB2; 6'd15: gcr_encode = 8'hB3;
      6'd16: gcr_encode = 8'hB4; 6'd17: gcr_encode = 8'hB5;
      6'd18: gcr_encode = 8'hB6; 6'd19: gcr_encode = 8'hB7;
      6'd20: gcr_encode = 8'hB9; 6'd21: gcr_encode = 8'hBA;
      6'd22: gcr_encode = 8'hBB; 6'd23: gcr_encode = 8'hBC;
      6'd24: gcr_encode = 8'hBD; 6'd25: gcr_encode = 8'hBE;
      6'd26: gcr_encode = 8'hBF; 6'd27: gcr_encode = 8'hCB;
      6'd28: gcr_encode = 8'hCD; 6'd29: gcr_encode = 8'hCE;
      6'd30: gcr_encode = 8'hCF; 6'd31: gcr_encode = 8'hD3;
      6'd32: gcr_encode = 8'hD6; 6'd33: gcr_encode = 8'hD7;
      6'd34: gcr_encode = 8'hD9; 6'd35: gcr_encode = 8'hDA;
      6'd36: gcr_encode = 8'hDB; 6'd37: gcr_encode = 8'hDC;
      6'd38: gcr_encode = 8'hDD; 6'd39: gcr_encode = 8'hDE;
      6'd40: gcr_encode = 8'hDF; 6'd41: gcr_encode = 8'hE5;
      6'd42: gcr_encode = 8'hE6; 6'd43: gcr_encode = 8'hE7;
      6'd44: gcr_encode = 8'hE9; 6'd45: gcr_encode = 8'hEA;
      6'd46: gcr_encode = 8'hEB; 6'd47: gcr_encode = 8'hEC;
      6'd48: gcr_encode = 8'hED; 6'd49: gcr_encode = 8'hEE;
      6'd50: gcr_encode = 8'hEF; 6'd51: gcr_encode = 8'hF2;
      6'd52: gcr_encode = 8'hF3; 6'd53: gcr_encode = 8'hF4;
      6'd54: gcr_encode = 8'hF5; 6'd55: gcr_encode = 8'hF6;
      6'd56: gcr_encode = 8'hF7; 6'd57: gcr_encode = 8'hF9;
      6'd58: gcr_encode = 8'hFA; 6'd59: gcr_encode = 8'hFB;
      6'd60: gcr_encode = 8'hFC; 6'd61: gcr_encode = 8'hFD;
      6'd62: gcr_encode = 8'hFE; 6'd63: gcr_encode = 8'hFF;
      default: gcr_encode = 8'h00;
    endcase
  endfunction

  // ---------------------------------------------------------------------------
  // Inverse table: disk byte -> {valid, 6bit}.
  //
  // The MSB ([6]) is the validity flag: 1 = valid, 0 = not a disk byte.
  // Bits [5:0] hold the 6-bit value when valid.
  // ---------------------------------------------------------------------------

  function automatic logic [6:0] gcr_decode(input logic [7:0] b);
    case (b)
      8'h96: gcr_decode = {1'b1, 6'd00}; 8'h97: gcr_decode = {1'b1, 6'd01};
      8'h9A: gcr_decode = {1'b1, 6'd02}; 8'h9B: gcr_decode = {1'b1, 6'd03};
      8'h9D: gcr_decode = {1'b1, 6'd04}; 8'h9E: gcr_decode = {1'b1, 6'd05};
      8'h9F: gcr_decode = {1'b1, 6'd06}; 8'hA6: gcr_decode = {1'b1, 6'd07};
      8'hA7: gcr_decode = {1'b1, 6'd08}; 8'hAB: gcr_decode = {1'b1, 6'd09};
      8'hAC: gcr_decode = {1'b1, 6'd10}; 8'hAD: gcr_decode = {1'b1, 6'd11};
      8'hAE: gcr_decode = {1'b1, 6'd12}; 8'hAF: gcr_decode = {1'b1, 6'd13};
      8'hB2: gcr_decode = {1'b1, 6'd14}; 8'hB3: gcr_decode = {1'b1, 6'd15};
      8'hB4: gcr_decode = {1'b1, 6'd16}; 8'hB5: gcr_decode = {1'b1, 6'd17};
      8'hB6: gcr_decode = {1'b1, 6'd18}; 8'hB7: gcr_decode = {1'b1, 6'd19};
      8'hB9: gcr_decode = {1'b1, 6'd20}; 8'hBA: gcr_decode = {1'b1, 6'd21};
      8'hBB: gcr_decode = {1'b1, 6'd22}; 8'hBC: gcr_decode = {1'b1, 6'd23};
      8'hBD: gcr_decode = {1'b1, 6'd24}; 8'hBE: gcr_decode = {1'b1, 6'd25};
      8'hBF: gcr_decode = {1'b1, 6'd26}; 8'hCB: gcr_decode = {1'b1, 6'd27};
      8'hCD: gcr_decode = {1'b1, 6'd28}; 8'hCE: gcr_decode = {1'b1, 6'd29};
      8'hCF: gcr_decode = {1'b1, 6'd30}; 8'hD3: gcr_decode = {1'b1, 6'd31};
      8'hD6: gcr_decode = {1'b1, 6'd32}; 8'hD7: gcr_decode = {1'b1, 6'd33};
      8'hD9: gcr_decode = {1'b1, 6'd34}; 8'hDA: gcr_decode = {1'b1, 6'd35};
      8'hDB: gcr_decode = {1'b1, 6'd36}; 8'hDC: gcr_decode = {1'b1, 6'd37};
      8'hDD: gcr_decode = {1'b1, 6'd38}; 8'hDE: gcr_decode = {1'b1, 6'd39};
      8'hDF: gcr_decode = {1'b1, 6'd40}; 8'hE5: gcr_decode = {1'b1, 6'd41};
      8'hE6: gcr_decode = {1'b1, 6'd42}; 8'hE7: gcr_decode = {1'b1, 6'd43};
      8'hE9: gcr_decode = {1'b1, 6'd44}; 8'hEA: gcr_decode = {1'b1, 6'd45};
      8'hEB: gcr_decode = {1'b1, 6'd46}; 8'hEC: gcr_decode = {1'b1, 6'd47};
      8'hED: gcr_decode = {1'b1, 6'd48}; 8'hEE: gcr_decode = {1'b1, 6'd49};
      8'hEF: gcr_decode = {1'b1, 6'd50}; 8'hF2: gcr_decode = {1'b1, 6'd51};
      8'hF3: gcr_decode = {1'b1, 6'd52}; 8'hF4: gcr_decode = {1'b1, 6'd53};
      8'hF5: gcr_decode = {1'b1, 6'd54}; 8'hF6: gcr_decode = {1'b1, 6'd55};
      8'hF7: gcr_decode = {1'b1, 6'd56}; 8'hF9: gcr_decode = {1'b1, 6'd57};
      8'hFA: gcr_decode = {1'b1, 6'd58}; 8'hFB: gcr_decode = {1'b1, 6'd59};
      8'hFC: gcr_decode = {1'b1, 6'd60}; 8'hFD: gcr_decode = {1'b1, 6'd61};
      8'hFE: gcr_decode = {1'b1, 6'd62}; 8'hFF: gcr_decode = {1'b1, 6'd63};
      default: gcr_decode = 7'b0;        // invalid
    endcase
  endfunction

  // ---------------------------------------------------------------------------
  // 4-and-4 helpers
  // ---------------------------------------------------------------------------

  function automatic logic [7:0] enc4and4_lo(input logic [7:0] x);
    enc4and4_lo = (x >> 1) | 8'hAA;
  endfunction

  function automatic logic [7:0] enc4and4_hi(input logic [7:0] x);
    enc4and4_hi = x | 8'hAA;
  endfunction

  function automatic logic [7:0] dec4and4(input logic [7:0] b0, input logic [7:0] b1);
    dec4and4 = ((b0 << 1) | 8'h01) & b1;
  endfunction

  function automatic logic dec4and4_valid(input logic [7:0] b0, input logic [7:0] b1);
    dec4and4_valid = ((b0 & 8'hAA) == 8'hAA) && ((b1 & 8'hAA) == 8'hAA);
  endfunction

endpackage : nib_pkg

`endif // NIB_PKG_SV
