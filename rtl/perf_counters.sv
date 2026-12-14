// Minimum observability block. Counters are sinks only: they never feed the
// PC, state machine, masks or writeback logic, so measurement cannot alter
// execution timing.
module perf_counters #(
    parameter int unsigned LANES = 4
) (
    input  logic                              clk_i,
    input  logic                              rst_i,
    input  logic                              run_i,
    input  logic                              memory_i,
    input  logic                              stop_i,
    input  logic [LANES-1:0]                  mask_i,
    input  logic                              retire_i,
    input  logic                              data_retire_i,
    input  logic                              mem_valid_i,
    input  logic                              mem_ready_i,
    input  logic                              mem_write_i,
    output gpu_perf_pkg::perf_counters_t      perf_o
);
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
    logic [31:0] active_lanes;
    logic [31:0] masked_lanes;

    always_comb begin
        active_lanes = '0;
        for (int lane = 0; lane < LANES; lane++) begin
            active_lanes += 32'(mask_i[lane]);
        end
    end

    assign masked_lanes = 32'(LANES) - active_lanes;

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            cycles_total <= '0;
            cycles_run <= '0;
            cycles_memory <= '0;
            cycles_stop <= '0;
            instr_retired <= '0;
            lane_slots_active <= '0;
            lane_slots_masked <= '0;
            mem_reads <= '0;
            mem_writes <= '0;
            mem_stall_cycles <= '0;
        end else begin
            cycles_total <= cycles_total + 32'd1;

            if (run_i) begin
                cycles_run <= cycles_run + 32'd1;
            end
            if (memory_i) begin
                cycles_memory <= cycles_memory + 32'd1;
            end
            if (stop_i) begin
                cycles_stop <= cycles_stop + 32'd1;
            end

            if (retire_i) begin
                instr_retired <= instr_retired + 32'd1;
            end
            if (data_retire_i) begin
                lane_slots_active <= lane_slots_active + active_lanes;
                lane_slots_masked <= lane_slots_masked + masked_lanes;
            end

            if (mem_valid_i && mem_ready_i) begin
                if (mem_write_i) begin
                    mem_writes <= mem_writes + 32'd1;
                end else begin
                    mem_reads <= mem_reads + 32'd1;
                end
            end
            if (mem_valid_i && !mem_ready_i) begin
                mem_stall_cycles <= mem_stall_cycles + 32'd1;
            end
        end
    end

    assign perf_o = '{
        cycles_total: cycles_total,
        cycles_run: cycles_run,
        cycles_memory: cycles_memory,
        cycles_stop: cycles_stop,
        instr_retired: instr_retired,
        lane_slots_active: lane_slots_active,
        lane_slots_masked: lane_slots_masked,
        mem_reads: mem_reads,
        mem_writes: mem_writes,
        mem_stall_cycles: mem_stall_cycles
    };
endmodule
