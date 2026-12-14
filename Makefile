VERILATOR ?= /usr/bin/verilator
PYTHON ?= python3
LANES ?= 4

TOP := tb_gpu_core
RTL := rtl/gpu_isa_pkg.sv rtl/gpu_perf_pkg.sv rtl/lane_alu.sv rtl/lane_regfile.sv rtl/perf_counters.sv rtl/gpu_core.sv
SOURCES := $(RTL) sim/$(TOP).sv
BUILD := build/lanes-$(LANES)
SIM := $(BUILD)/V$(TOP)
FLAGS := --timing --timescale 1ns/1ps -Wall --top-module $(TOP) -GLANES=$(LANES)

.DEFAULT_GOAL := sim
.PHONY: sim lint wave asm test-asm clean

sim: $(SIM)
	$(SIM)

lint:
	$(VERILATOR) --lint-only $(FLAGS) $(SOURCES)

wave: $(SIM)
	cd $(BUILD) && ./V$(TOP) +trace

asm:
	mkdir -p build/asm
	$(PYTHON) tools/asm.py programs/diverge.asm -o build/asm/diverge.hex -l build/asm/diverge.lst
	$(PYTHON) tools/asm.py programs/jmp.asm -o build/asm/jmp.hex -l build/asm/jmp.lst

test-asm:
	$(PYTHON) tools/test_asm.py

$(SIM): $(SOURCES) Makefile
	mkdir -p $(BUILD)
	$(VERILATOR) --binary --trace-fst $(FLAGS) --Mdir $(BUILD) $(SOURCES)

clean:
	rm -rf build
