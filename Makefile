VERILATOR ?= /usr/bin/verilator
PYTHON ?= python3
LANES ?= 4

TOP := tb_gpu_core
RTL := rtl/gpu_isa_pkg.sv rtl/gpu_perf_pkg.sv rtl/lane_alu.sv rtl/lane_regfile.sv rtl/perf_counters.sv rtl/gpu_core.sv
SOURCES := $(RTL) sim/$(TOP).sv
BUILD := build/lanes-$(LANES)
SIM := $(BUILD)/V$(TOP)
DIVERGE_HEX := $(BUILD)/diverge.hex
JMP_HEX := $(BUILD)/jmp.hex
FLAGS := --timing --timescale 1ns/1ps -Wall --top-module $(TOP) -GLANES=$(LANES)
SIM_ARGS := +diverge_hex="$(abspath $(DIVERGE_HEX))" +jmp_hex="$(abspath $(JMP_HEX))"

.DEFAULT_GOAL := sim
.PHONY: sim lint wave asm test-asm clean

sim: $(SIM) $(DIVERGE_HEX) $(JMP_HEX)
	$(SIM) $(SIM_ARGS)

lint:
	$(VERILATOR) --lint-only $(FLAGS) $(SOURCES)

wave: $(SIM) $(DIVERGE_HEX) $(JMP_HEX)
	cd $(BUILD) && ./V$(TOP) +trace $(SIM_ARGS)

asm:
	mkdir -p build/asm
	$(PYTHON) tools/asm.py -D C_BASE=$(LANES) programs/diverge.asm -o build/asm/diverge.hex -l build/asm/diverge.lst
	$(PYTHON) tools/asm.py programs/jmp.asm -o build/asm/jmp.hex -l build/asm/jmp.lst

test-asm:
	$(PYTHON) tools/test_asm.py

$(SIM): $(SOURCES) Makefile
	mkdir -p $(BUILD)
	$(VERILATOR) --binary --trace-fst $(FLAGS) --Mdir $(BUILD) $(SOURCES)

$(DIVERGE_HEX): programs/diverge.asm tools/asm.py Makefile
	mkdir -p $(BUILD)
	$(PYTHON) tools/asm.py -D C_BASE=$(LANES) programs/diverge.asm -o $@ -l $(BUILD)/diverge.lst

$(JMP_HEX): programs/jmp.asm tools/asm.py Makefile
	mkdir -p $(BUILD)
	$(PYTHON) tools/asm.py programs/jmp.asm -o $@ -l $(BUILD)/jmp.lst

clean:
	rm -rf build
