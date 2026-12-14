module tb_gpu_core #(
    parameter int unsigned LANES = 4
);
    import gpu_isa_pkg::*;
    import gpu_perf_pkg::*;

    localparam int COND_BASE = 0;
    localparam int C_BASE = LANES;
    localparam int DATA_WORDS = 2 * LANES;
    localparam int PROGRAM_WORDS = 9;
    localparam int MAX_CYCLES = 16 * LANES + 40;
    localparam word_t ILLEGAL_INSTRUCTION = 32'he000_0000;
    localparam word_t POISON = 32'hdead_beef;

    logic clk;
    logic rst;
    logic send_illegal_instruction;
    logic [LANES-1:0] active_mask;
    word_t pc;
    word_t instruction;
    logic mem_valid;
    logic mem_ready;
    logic mem_write;
    word_t mem_addr;
    word_t mem_wdata;
    word_t mem_rdata;
    logic halted;
    logic fault;
    perf_counters_t perf;

    word_t rom [PROGRAM_WORDS];
    word_t ram [DATA_WORDS];
    word_t expected [LANES];
    int unsigned delay_cycles;
    int unsigned reads;
    int unsigned writes;
    int unsigned stalls;
    logic was_stalled;
    logic [64:0] stalled_request;

    gpu_core #(.LANES(LANES)) dut (
        .clk_i(clk),
        .rst_i(rst),
        .active_mask_i(active_mask),
        .imem_addr_o(pc),
        .imem_rdata_i(instruction),
        .dmem_valid_o(mem_valid),
        .dmem_ready_i(mem_ready),
        .dmem_write_o(mem_write),
        .dmem_addr_o(mem_addr),
        .dmem_wdata_o(mem_wdata),
        .dmem_rdata_i(mem_rdata),
        .halted_o(halted),
        .fault_o(fault),
        .perf_o(perf)
    );

    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    assign instruction = (!send_illegal_instruction && pc < PROGRAM_WORDS)
                         ? rom[pc] : ILLEGAL_INSTRUCTION;
    assign mem_ready = !rst && (delay_cycles == 0);
    assign mem_rdata = (mem_addr < DATA_WORDS) ? ram[mem_addr] : '0;

    always @(posedge clk) begin
        if (rst) begin
            delay_cycles <= 4;
            reads <= 0;
            writes <= 0;
            stalls <= 0;
            was_stalled <= 1'b0;
            stalled_request <= '0;
        end else begin
            if (was_stalled && (!mem_valid ||
                {mem_write, mem_addr, mem_wdata} !== stalled_request)) begin
                $fatal(1, "Data memory request changed while stalled");
            end
            was_stalled <= mem_valid && !mem_ready;
            if (mem_valid && !mem_ready) begin
                stalled_request <= {mem_write, mem_addr, mem_wdata};
                stalls <= stalls + 1;
            end

            if (!mem_ready) begin
                delay_cycles <= delay_cycles - 1;
            end else if (mem_valid) begin
                if (mem_addr >= DATA_WORDS) begin
                    $fatal(1, "Out-of-bounds word address %0d", mem_addr);
                end
                delay_cycles <= 2;
                if (mem_write) begin
                    if (mem_addr < C_BASE) begin
                        $fatal(1, "Store outside result region at address %0d", mem_addr);
                    end
                    ram[mem_addr] <= mem_wdata;
                    writes <= writes + 1;
                end else begin
                    reads <= reads + 1;
                end
            end
        end
    end

    task automatic init_ram(input logic [LANES-1:0] mask, input logic [LANES-1:0] cond);
        for (int lane = 0; lane < LANES; lane++) begin
            ram[COND_BASE + lane] = word_t'(cond[lane]);
            ram[C_BASE + lane] = POISON;
            expected[lane] = mask[lane]
                             ? (cond[lane] ? word_t'(2 * lane) : word_t'(lane))
                             : POISON;
        end
    endtask

    task automatic run_diverge(input int unsigned mask_bits, input int unsigned cond_bits);
        logic [LANES-1:0] mask;
        logic [LANES-1:0] cond;
        int unsigned active_lanes;
        int unsigned expect_reads;
        int unsigned expect_writes;
        int unsigned expect_instr;
        int unsigned expect_active_slots;
        int unsigned expect_masked_slots;
        int unsigned pop_if;
        int unsigned pop_else;
        logic expect_if;
        logic expect_else;
        logic saw_if_pc;
        logic saw_else_pc;

        mask = '0;
        cond = '0;
        for (int lane = 0; lane < LANES; lane++) begin
            mask[lane] = mask_bits[lane];
            cond[lane] = cond_bits[lane];
        end

        active_lanes = $countones(mask);
        expect_reads = active_lanes;
        expect_writes = active_lanes;
        expect_if = ((mask & cond) != '0);
        expect_else = ((mask & ~cond) != '0);
        pop_if = $countones(mask & cond);
        pop_else = $countones(mask & ~cond);
        // Executed words: TID, LD, IFNZ, ELSE, JOIN, ST, HALT, plus ADD and
        // the else-path TID when those paths are non-empty.
        expect_instr = 7 + (expect_if ? 1 : 0) + (expect_else ? 1 : 0);
        expect_active_slots = 3 * active_lanes
                              + (expect_if ? pop_if : 0)
                              + (expect_else ? pop_else : 0);
        expect_masked_slots = 3 * (LANES - active_lanes)
                              + (expect_if ? (LANES - pop_if) : 0)
                              + (expect_else ? (LANES - pop_else) : 0);
        saw_if_pc = 1'b0;
        saw_else_pc = 1'b0;

        active_mask = mask;
        send_illegal_instruction = 1'b0;
        init_ram(mask, cond);

        rst = 1'b1;
        repeat (2) @(negedge clk);
        rst = 1'b0;
        for (int cycle = 0; cycle < MAX_CYCLES && !halted && !fault; cycle++) begin
            if (pc == 32'd3) saw_if_pc = 1'b1;
            if (pc == 32'd5) saw_else_pc = 1'b1;
            @(negedge clk);
        end

        if (fault || !halted || pc != PROGRAM_WORDS - 1) begin
            $fatal(1, "mask=%0b cond=%0b: expected HALT at PC=%0d, got PC=%0d halted=%b fault=%b",
                   mask, cond, PROGRAM_WORDS - 1, pc, halted, fault);
        end
        if (dut.current_mask !== mask) begin
            $fatal(1, "mask=%0b cond=%0b: JOIN should restore %0b, got %0b",
                   mask, cond, mask, dut.current_mask);
        end
        if (saw_if_pc !== expect_if || saw_else_pc !== expect_else) begin
            $fatal(1, "mask=%0b cond=%0b: branch skip mismatch (saw_if=%b/%b saw_else=%b/%b)",
                   mask, cond, saw_if_pc, expect_if, saw_else_pc, expect_else);
        end
        if (reads != expect_reads || writes != expect_writes || mem_valid) begin
            $fatal(1, "mask=%0b cond=%0b: unexpected memory activity: reads=%0d/%0d writes=%0d/%0d valid=%b",
                   mask, cond, reads, expect_reads, writes, expect_writes, mem_valid);
        end
        if (active_lanes != 0 && stalls == 0) begin
            $fatal(1, "mask=%0b cond=%0b: expected memory stalls with active lanes", mask, cond);
        end

        for (int lane = 0; lane < LANES; lane++) begin
            if (ram[C_BASE + lane] !== expected[lane]) begin
                $fatal(1, "mask=%0b cond=%0b C[%0d]: expected %08x, got %08x",
                       mask, cond, lane, expected[lane], ram[C_BASE + lane]);
            end
            if (mask[lane]) begin
                $display("C[%0d] = %0d", lane, ram[C_BASE + lane]);
            end else begin
                $display("C[%0d] = %08x (masked)", lane, ram[C_BASE + lane]);
            end
        end
        if (perf.instr_retired !== 32'(expect_instr)) begin
            $fatal(1, "mask=%0b cond=%0b: instr_retired=%0d, expected %0d",
                   mask, cond, perf.instr_retired, expect_instr);
        end
        if (perf.lane_slots_active !== 32'(expect_active_slots) ||
            perf.lane_slots_masked !== 32'(expect_masked_slots)) begin
            $fatal(1, "mask=%0b cond=%0b: lane slots active=%0d/%0d masked=%0d/%0d",
                   mask, cond, perf.lane_slots_active, expect_active_slots,
                   perf.lane_slots_masked, expect_masked_slots);
        end
        if (perf.mem_reads !== 32'(reads) ||
            perf.mem_writes !== 32'(writes) ||
            perf.mem_stall_cycles !== 32'(stalls)) begin
            $fatal(1, "mask=%0b cond=%0b: mem counters %0dR/%0dW/%0dS, expected %0d/%0d/%0d",
                   mask, cond, perf.mem_reads, perf.mem_writes, perf.mem_stall_cycles,
                   reads, writes, stalls);
        end
        if (perf.cycles_run == 32'd0 || perf.cycles_memory == 32'd0 ||
            perf.cycles_total !== perf.cycles_run + perf.cycles_memory + perf.cycles_stop) begin
            $fatal(1, "mask=%0b cond=%0b: bad cycle counters total=%0d run=%0d memory=%0d stop=%0d",
                   mask, cond, perf.cycles_total, perf.cycles_run,
                   perf.cycles_memory, perf.cycles_stop);
        end

        // One extra cycle in STOP validates that state residency keeps counting.
        @(negedge clk);
        if (perf.cycles_stop !== 32'd1 ||
            perf.cycles_total !== perf.cycles_run + perf.cycles_memory + perf.cycles_stop) begin
            $fatal(1, "mask=%0b cond=%0b: STOP counter mismatch total=%0d run=%0d memory=%0d stop=%0d",
                   mask, cond, perf.cycles_total, perf.cycles_run,
                   perf.cycles_memory, perf.cycles_stop);
        end

        $display("PERF: mask=%0b cycles=%0d (run=%0d memory=%0d stop=%0d) instr=%0d slots=%0d active/%0d masked mem=%0dR/%0dW/%0d stall",
                 mask, perf.cycles_total, perf.cycles_run, perf.cycles_memory,
                 perf.cycles_stop, perf.instr_retired, perf.lane_slots_active,
                 perf.lane_slots_masked, perf.mem_reads, perf.mem_writes,
                 perf.mem_stall_cycles);
        $display("PASS: diverge mask=%0b cond=%0b (if=%b else=%b, %0d active, %0d reads, %0d writes, %0d stall cycles)",
                 mask, cond, saw_if_pc, saw_else_pc, active_lanes, reads, writes, stalls);
    endtask

    task automatic run_jmp_test();
        rom[0] = instruction_t'{OP_JMP,  4'd0, 4'd0, 4'd0, 16'sd1};
        rom[1] = instruction_t'{OP_HALT, 4'd0, 4'd0, 4'd0, 16'sd0};
        rom[2] = instruction_t'{OP_JMP,  4'd0, 4'd0, 4'd0, -16'sd2};

        active_mask = '1;
        send_illegal_instruction = 1'b0;
        rst = 1'b1;
        repeat (2) @(negedge clk);
        rst = 1'b0;

        if (pc !== 32'd0) begin
            $fatal(1, "JMP test: expected initial PC=0, got %0d", pc);
        end
        @(negedge clk);
        if (pc !== 32'd2 || halted || fault) begin
            $fatal(1, "JMP test: expected PC=2 after JMP +1, got PC=%0d halted=%b fault=%b",
                   pc, halted, fault);
        end
        @(negedge clk);
        if (pc !== 32'd1 || halted || fault) begin
            $fatal(1, "JMP test: expected PC=1 after JMP -2, got PC=%0d halted=%b fault=%b",
                   pc, halted, fault);
        end
        @(negedge clk);
        if (pc !== 32'd1 || !halted || fault || mem_valid) begin
            $fatal(1, "JMP test: expected HALT at PC=1, got PC=%0d halted=%b fault=%b valid=%b",
                   pc, halted, fault, mem_valid);
        end
        if (perf.instr_retired !== 32'd3 || perf.lane_slots_active !== 32'd0 ||
            perf.lane_slots_masked !== 32'd0 || perf.cycles_run !== 32'd3 ||
            perf.cycles_memory !== 32'd0 || perf.mem_reads !== 32'd0 ||
            perf.mem_writes !== 32'd0 || perf.mem_stall_cycles !== 32'd0) begin
            $fatal(1, "JMP test: unexpected performance counters instr=%0d slots=%0d/%0d cycles=%0d/%0d mem=%0d/%0d/%0d",
                   perf.instr_retired, perf.lane_slots_active, perf.lane_slots_masked,
                   perf.cycles_run, perf.cycles_memory, perf.mem_reads,
                   perf.mem_writes, perf.mem_stall_cycles);
        end
        @(negedge clk);
        if (perf.cycles_stop !== 32'd1 ||
            perf.cycles_total !== perf.cycles_run + perf.cycles_memory + perf.cycles_stop) begin
            $fatal(1, "JMP test: bad STOP counter total=%0d run=%0d memory=%0d stop=%0d",
                   perf.cycles_total, perf.cycles_run, perf.cycles_memory, perf.cycles_stop);
        end
        $display("PERF: jmp instr=%0d cycles=%0d (run=%0d stop=%0d)",
                 perf.instr_retired, perf.cycles_total, perf.cycles_run,
                 perf.cycles_stop);
        $display("PASS: jmp (PC 0 -> 2 -> 1 -> HALT)");
    endtask

    initial begin
        rst = 1'b1;
        send_illegal_instruction = 1'b0;
        active_mask = '1;

        if ($test$plusargs("trace")) begin
            $dumpfile("gpu.fst");
            $dumpvars(0, tb_gpu_core);
        end

        // if (cond[lane]) r2 = 2 * tid; else r2 = tid; then ST r2.
        rom[0] = instruction_t'{OP_TID,  4'd0, 4'd0, 4'd0, 16'sd0};
        rom[1] = instruction_t'{OP_LD,   4'd1, 4'd0, 4'd0, 16'(COND_BASE)};
        rom[2] = instruction_t'{OP_IFNZ, 4'd0, 4'd1, 4'd0, 16'sd1}; // skip to ELSE (PC=4) if all false
        rom[3] = instruction_t'{OP_ADD,  4'd2, 4'd0, 4'd0, 16'sd0};
        rom[4] = instruction_t'{OP_ELSE, 4'd0, 4'd0, 4'd0, 16'sd1}; // skip to JOIN (PC=6) if all true
        rom[5] = instruction_t'{OP_TID,  4'd2, 4'd0, 4'd0, 16'sd0};
        rom[6] = instruction_t'{OP_JOIN, 4'd0, 4'd0, 4'd0, 16'sd0};
        rom[7] = instruction_t'{OP_ST,   4'd0, 4'd0, 4'd2, 16'(C_BASE)};
        rom[8] = instruction_t'{OP_HALT, 4'd0, 4'd0, 4'd0, 16'sd0};

        if (LANES == 4) begin
            run_diverge(15, 10); // mask=1111, cond=1010 -> both paths, [0, 2, 2, 6]
            run_diverge(7,  10); // mask=0111, cond=1010 -> JOIN restores 0111, C[3] stays poison
            run_diverge(15, 15); // mask=1111, cond=1111 -> skip else, [0, 2, 4, 6]
            run_diverge(15,  0); // mask=1111, cond=0000 -> skip if,   [0, 1, 2, 3]
        end else begin
            run_diverge((1 << LANES) - 1, 32'haaaa_aaaa);
        end

        run_jmp_test();

        active_mask = '1;
        send_illegal_instruction = 1'b1;
        rst = 1'b1;
        @(negedge clk);
        rst = 1'b0;
        repeat (2) @(negedge clk);
        if (!fault || halted || pc != 0 || mem_valid) begin
            $fatal(1, "Expected illegal opcode to stop at PC=0 and raise fault");
        end
        if (perf.instr_retired !== 32'd0 || perf.lane_slots_active !== 32'd0 ||
            perf.lane_slots_masked !== 32'd0 || perf.cycles_memory !== 32'd0 ||
            perf.mem_reads !== 32'd0 || perf.mem_writes !== 32'd0 ||
            perf.mem_stall_cycles !== 32'd0) begin
            $fatal(1, "Illegal opcode: unexpected performance counters instr=%0d slots=%0d/%0d mem=%0d/%0d/%0d",
                   perf.instr_retired, perf.lane_slots_active, perf.lane_slots_masked,
                   perf.mem_reads, perf.mem_writes, perf.mem_stall_cycles);
        end
        if (perf.cycles_total !== perf.cycles_run + perf.cycles_memory + perf.cycles_stop) begin
            $fatal(1, "Illegal opcode: bad cycle counters total=%0d run=%0d memory=%0d stop=%0d",
                   perf.cycles_total, perf.cycles_run, perf.cycles_memory, perf.cycles_stop);
        end
        $display("PASS: illegal opcode");
        $finish;
    end
endmodule
