# Apple II DOS 3.3 nibbler / denibbler — top-level Makefile
#
# Targets:
#   make vectors    Generate test vectors (vectors/*.hex + manifest.json).
#   make lint       Run verilator --lint-only -Wall on all RTL.
#   make selftest   Run the Python golden codec self-test.
#   make sim        Build + run nibbler and denibbler testbenches over every vector.
#   make roundtrip  Build + run the nibbler->denibbler round-trip TB over every good vector.
#   make test       sim + roundtrip + selftest.
#   make synth      Synthesize both modules for iCE40 via yosys; report area.
#   make clean      Remove obj_dir/, vectors/, out/.
#
# All Verilator/Python invocations are quiet by default; pass V=1 to see them.

SHELL          := /bin/bash
VERILATOR      ?= verilator
PYTHON         ?= python3

ROOT           := $(CURDIR)
RTL_DIR        := $(ROOT)/rtl
SIM_DIR        := $(ROOT)/sim
PY_DIR         := $(ROOT)/py
VEC_DIR        := $(ROOT)/vectors
OUT_DIR        := $(ROOT)/out
OBJ_DIR        := $(ROOT)/obj_dir

RTL_SRCS       := $(RTL_DIR)/nibbler.sv $(RTL_DIR)/denibbler.sv
PKG            := $(RTL_DIR)/nib_pkg.sv

VLT_FLAGS_COMMON := -Wall -Wno-UNUSEDPARAM -Wno-DECLFILENAME -I$(RTL_DIR) -I$(SIM_DIR)
VLT_BIN_FLAGS    := --binary --timing $(VLT_FLAGS_COMMON)

V ?= 0
ifeq ($(V),1)
  Q :=
else
  Q := @
endif

# -----------------------------------------------------------------------------
# Help / default
# -----------------------------------------------------------------------------

.PHONY: help
help:
	@echo "Targets:"
	@echo "  vectors    - generate vectors/*.hex + manifest"
	@echo "  selftest   - python golden round-trip self-test"
	@echo "  lint       - verilator --lint-only on rtl/"
	@echo "  sim        - build + run nibbler & denibbler TBs over all vectors"
	@echo "  roundtrip  - build + run round-trip TB over all good vectors"
	@echo "  test       - selftest + lint + sim + roundtrip"
	@echo "  clean      - remove generated dirs"
	@echo "Pass V=1 to see commands."

# -----------------------------------------------------------------------------
# Python: vectors and self-test
# -----------------------------------------------------------------------------

.PHONY: vectors
vectors:
	$(Q)$(PYTHON) $(PY_DIR)/gen_vectors.py --out $(VEC_DIR)

.PHONY: selftest
selftest:
	$(Q)$(PYTHON) $(PY_DIR)/nib_codec.py selftest -n 1000

# -----------------------------------------------------------------------------
# Lint
# -----------------------------------------------------------------------------

.PHONY: lint
lint:
	$(Q)$(VERILATOR) --lint-only $(VLT_FLAGS_COMMON) --top-module nibbler   $(PKG) $(RTL_DIR)/nibbler.sv
	$(Q)$(VERILATOR) --lint-only $(VLT_FLAGS_COMMON) --top-module denibbler $(PKG) $(RTL_DIR)/denibbler.sv
	@echo "lint: clean"

# -----------------------------------------------------------------------------
# Build TBs (lazy: only rebuild when sources change)
# -----------------------------------------------------------------------------

$(OBJ_DIR)/tb_nibbler:   $(PKG) $(RTL_DIR)/nibbler.sv $(SIM_DIR)/tb_nibbler.sv
	$(Q)$(VERILATOR) $(VLT_BIN_FLAGS) --top-module tb_nibbler \
	    $(SIM_DIR)/tb_nibbler.sv $(RTL_DIR)/nibbler.sv \
	    -o tb_nibbler >/dev/null
	@echo "built tb_nibbler"

$(OBJ_DIR)/tb_denibbler: $(PKG) $(RTL_DIR)/denibbler.sv $(SIM_DIR)/tb_denibbler.sv
	$(Q)$(VERILATOR) $(VLT_BIN_FLAGS) --top-module tb_denibbler \
	    $(SIM_DIR)/tb_denibbler.sv $(RTL_DIR)/denibbler.sv \
	    -o tb_denibbler >/dev/null
	@echo "built tb_denibbler"

$(OBJ_DIR)/tb_roundtrip: $(PKG) $(RTL_DIR)/nibbler.sv $(RTL_DIR)/denibbler.sv $(SIM_DIR)/tb_roundtrip.sv
	$(Q)$(VERILATOR) $(VLT_BIN_FLAGS) --top-module tb_roundtrip \
	    $(SIM_DIR)/tb_roundtrip.sv $(RTL_DIR)/nibbler.sv $(RTL_DIR)/denibbler.sv \
	    -o tb_roundtrip >/dev/null
	@echo "built tb_roundtrip"

# -----------------------------------------------------------------------------
# Sim targets
# -----------------------------------------------------------------------------

# Marker files for ordering only — actual vector files are produced en masse.
$(VEC_DIR)/manifest.json:
	$(Q)$(PYTHON) $(PY_DIR)/gen_vectors.py --out $(VEC_DIR)

.PHONY: sim_nibbler
sim_nibbler: $(OBJ_DIR)/tb_nibbler $(VEC_DIR)/manifest.json
	$(Q)mkdir -p $(OUT_DIR)
	$(Q)pass=0; fail=0; \
	for lsec in $(VEC_DIR)/good_*.lsec.hex; do \
	  base=$${lsec%.lsec.hex}; meta=$${base}.meta.hex; expnib=$${base}.nib.hex; \
	  label=$$(basename $${base}); \
	  out=$(OUT_DIR)/nibbler.$${label}.actual.hex; \
	  res=$$($(OBJ_DIR)/tb_nibbler +LSEC=$$lsec +META=$$meta +EXPECTED=$$expnib +OUT=$$out +LABEL=$$label 2>&1); \
	  if echo "$$res" | grep -q '^PASS'; then pass=$$((pass+1)); else fail=$$((fail+1)); echo "$$res" | head -3; fi; \
	done; \
	echo "sim_nibbler: pass=$$pass fail=$$fail"; \
	[ $$fail -eq 0 ]

.PHONY: sim_denibbler_good
sim_denibbler_good: $(OBJ_DIR)/tb_denibbler $(VEC_DIR)/manifest.json
	$(Q)pass=0; fail=0; \
	for nib in $(VEC_DIR)/good_*.nib.hex; do \
	  base=$${nib%.nib.hex}; lsec=$${base}.lsec.hex; meta=$${base}.meta.hex; \
	  label=$$(basename $${base}); \
	  res=$$($(OBJ_DIR)/tb_denibbler +NIB=$$nib +LSEC=$$lsec +META=$$meta +LABEL=$$label 2>&1); \
	  if echo "$$res" | grep -q '^PASS'; then pass=$$((pass+1)); else fail=$$((fail+1)); echo "$$res" | head -3; fi; \
	done; \
	echo "sim_denibbler_good: pass=$$pass fail=$$fail"; \
	[ $$fail -eq 0 ]

.PHONY: sim_denibbler_bad
sim_denibbler_bad: $(OBJ_DIR)/tb_denibbler $(VEC_DIR)/manifest.json
	$(Q)pass=0; fail=0; \
	for nib in $(VEC_DIR)/bad_*.nib.hex; do \
	  label=$$(basename $${nib%.nib.hex}); \
	  res=$$($(OBJ_DIR)/tb_denibbler +NIB=$$nib +EXPECT_ERROR=1 +LABEL=$$label 2>&1); \
	  if echo "$$res" | grep -q '^PASS'; then pass=$$((pass+1)); else fail=$$((fail+1)); echo "$$res" | head -3; fi; \
	done; \
	echo "sim_denibbler_bad: pass=$$pass fail=$$fail"; \
	[ $$fail -eq 0 ]

.PHONY: sim
sim: sim_nibbler sim_denibbler_good sim_denibbler_bad

.PHONY: roundtrip
roundtrip: $(OBJ_DIR)/tb_roundtrip $(VEC_DIR)/manifest.json
	$(Q)pass=0; fail=0; \
	for lsec in $(VEC_DIR)/good_*.lsec.hex; do \
	  base=$${lsec%.lsec.hex}; meta=$${base}.meta.hex; \
	  label=$$(basename $${base}); \
	  res=$$($(OBJ_DIR)/tb_roundtrip +LSEC=$$lsec +META=$$meta +LABEL=$$label 2>&1); \
	  if echo "$$res" | grep -q '^PASS'; then pass=$$((pass+1)); else fail=$$((fail+1)); echo "$$res" | head -3; fi; \
	done; \
	echo "roundtrip: pass=$$pass fail=$$fail"; \
	[ $$fail -eq 0 ]

.PHONY: test
test: selftest lint sim roundtrip
	@echo "test: ALL CLEAN"

# -----------------------------------------------------------------------------
# Synthesis sanity (yosys / iCE40)
# -----------------------------------------------------------------------------

YOSYS ?= yosys

.PHONY: synth_nibbler
synth_nibbler:
	@$(YOSYS) -p "read_verilog -sv -I$(RTL_DIR) $(PKG) $(RTL_DIR)/nibbler.sv; \
	                 hierarchy -check -top nibbler; \
	                 synth_ice40 -top nibbler" 2>&1 \
	| sed -n '/^=== nibbler ===/,/^=== design hierarchy ===/p' | sed '$$d'

.PHONY: synth_denibbler
synth_denibbler:
	@$(YOSYS) -p "read_verilog -sv -I$(RTL_DIR) $(PKG) $(RTL_DIR)/denibbler.sv; \
	                 hierarchy -check -top denibbler; \
	                 synth_ice40 -top denibbler" 2>&1 \
	| sed -n '/^=== denibbler ===/,/^=== design hierarchy ===/p' | sed '$$d'

.PHONY: synth
synth: synth_nibbler synth_denibbler

# -----------------------------------------------------------------------------
# Clean
# -----------------------------------------------------------------------------

.PHONY: clean
clean:
	$(Q)rm -rf $(OBJ_DIR) $(OUT_DIR) $(VEC_DIR)
	@echo "clean: done"
