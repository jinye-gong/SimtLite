package gpu_perf_pkg;
    // Read-only performance counters. All counters are 32-bit and wrap.
    typedef struct packed {
        logic [31:0] cycles_total;
        logic [31:0] cycles_run;
        logic [31:0] cycles_memory;
        logic [31:0] cycles_stop;
        logic [31:0] instr_retired;
        logic [31:0] lane_slots_active;
        logic [31:0] lane_slots_masked;
        logic [31:0] mem_reads;
        logic [31:0] mem_writes;
        logic [31:0] mem_stall_cycles;
    } perf_counters_t;
endpackage
