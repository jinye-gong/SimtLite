module gpu_core #(
    parameter int unsigned LANES = 4
) (
    input  logic               clk_i,
    input  logic               rst_i,
    input  logic [LANES-1:0]   active_mask_i,

    output gpu_isa_pkg::word_t imem_addr_o,
    input  gpu_isa_pkg::word_t imem_rdata_i,

    output logic               dmem_valid_o,
    input  logic               dmem_ready_i,
    output logic               dmem_write_o,
    output gpu_isa_pkg::word_t dmem_addr_o,
    output gpu_isa_pkg::word_t dmem_wdata_o,
    input  gpu_isa_pkg::word_t dmem_rdata_i,

    output logic               halted_o,
    output logic               fault_o,
    output gpu_perf_pkg::perf_counters_t perf_o
);
    import gpu_isa_pkg::*;

    localparam int LANE_BITS = (LANES > 1) ? $clog2(LANES) : 1;
    localparam logic [LANE_BITS-1:0] LAST_LANE = LANE_BITS'(LANES - 1);

    typedef enum logic [1:0] {RUN, MEMORY, STOP} state_t;
    state_t state;
    instruction_t instruction;
    logic [LANE_BITS-1:0] memory_lane;
    logic [LANES-1:0] write_en;
    logic [LANES-1:0] current_mask;
    logic [LANES-1:0] else_mask;
    logic [LANES-1:0] join_mask;
    logic [LANES-1:0] cond_mask;
    word_t rs1_data [LANES];
    word_t rs2_data [LANES];
    word_t add_result [LANES];
    word_t write_data [LANES];
    word_t mem_offset;
    logic lane_active;
    logic retire;
    logic data_retire;

    assign instruction = instruction_t'(imem_rdata_i);
    assign mem_offset = word_t'(instruction.imm);
    assign lane_active = current_mask[memory_lane];
    assign halted_o = (state == STOP) && !fault_o;
    assign dmem_valid_o = (state == MEMORY) && !rst_i && lane_active;
    assign dmem_write_o = dmem_valid_o && (instruction.op == OP_ST);
    assign dmem_addr_o = rs1_data[memory_lane] + mem_offset;
    assign dmem_wdata_o = rs2_data[memory_lane];

    always_comb begin
        for (int lane = 0; lane < LANES; lane++) begin
            cond_mask[lane] = (rs1_data[lane] != '0);
        end
    end

    for (genvar lane = 0; lane < LANES; lane++) begin : g_lane
        lane_regfile regfile (
            .clk_i,
            .rst_i,
            .rs1_i(instruction.rs1),
            .rs2_i(instruction.rs2),
            .rs1_data_o(rs1_data[lane]),
            .rs2_data_o(rs2_data[lane]),
            .write_en_i(write_en[lane]),
            .rd_i(instruction.rd),
            .rd_data_i(write_data[lane])
        );

        lane_alu alu (
            .a_i(rs1_data[lane]),
            .b_i(rs2_data[lane]),
            .sum_o(add_result[lane])
        );
    end

    always_comb begin
        write_en = '0;
        write_data = add_result;
        if (state == RUN && instruction.op == OP_TID) begin
            write_en = current_mask;
            for (int lane = 0; lane < LANES; lane++) begin
                write_data[lane] = word_t'(lane);
            end
        end else if (state == RUN && instruction.op == OP_ADD) begin
            write_en = current_mask;
        end else if (dmem_valid_o && dmem_ready_i && instruction.op == OP_LD) begin
            write_en[memory_lane] = 1'b1;
            write_data[memory_lane] = dmem_rdata_i;
        end
    end

    // Retirement accounting: TID/ADD and the branch control instructions retire
    // in the RUN cycle; LD/ST retire when the last lane finishes scanning.
    // An illegal opcode faults without retiring.
    always_comb begin
        retire = 1'b0;
        data_retire = 1'b0;
        if (state == RUN) begin
            case (instruction.op)
                OP_TID, OP_ADD, OP_IFNZ, OP_ELSE, OP_JOIN, OP_JMP, OP_HALT: begin
                    retire = 1'b1;
                    data_retire = (instruction.op == OP_TID) ||
                                  (instruction.op == OP_ADD);
                end
                default: begin
                    retire = 1'b0;
                end
            endcase
        end else if (state == MEMORY) begin
            retire = (memory_lane == LAST_LANE) &&
                     (!lane_active || (dmem_valid_o && dmem_ready_i));
            data_retire = retire;
        end
    end

    perf_counters #(.LANES(LANES)) u_perf_counters (
        .clk_i,
        .rst_i,
        .run_i(state == RUN),
        .memory_i(state == MEMORY),
        .stop_i(state == STOP),
        .mask_i(current_mask),
        .retire_i(retire),
        .data_retire_i(data_retire),
        .mem_valid_i(dmem_valid_o),
        .mem_ready_i(dmem_ready_i),
        .mem_write_i(dmem_write_o),
        .perf_o(perf_o)
    );

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            state <= RUN;
            memory_lane <= '0;
            imem_addr_o <= '0;
            fault_o <= 1'b0;
            current_mask <= active_mask_i;
            else_mask <= '0;
            join_mask <= '0;
        end else begin
            case (state)
                RUN: begin
                    case (instruction.op)
                        OP_TID, OP_ADD: imem_addr_o <= imem_addr_o + 1;
                        OP_IFNZ: begin
                            join_mask <= current_mask;
                            else_mask <= current_mask & ~cond_mask;
                            current_mask <= current_mask & cond_mask;
                            if ((current_mask & cond_mask) == '0) begin
                                imem_addr_o <= imem_addr_o + 1 + mem_offset;
                            end else begin
                                imem_addr_o <= imem_addr_o + 1;
                            end
                        end
                        OP_ELSE: begin
                            current_mask <= else_mask;
                            if (else_mask == '0) begin
                                imem_addr_o <= imem_addr_o + 1 + mem_offset;
                            end else begin
                                imem_addr_o <= imem_addr_o + 1;
                            end
                        end
                        OP_JOIN: begin
                            current_mask <= join_mask;
                            imem_addr_o <= imem_addr_o + 1;
                        end
                        OP_JMP: begin
                            imem_addr_o <= imem_addr_o + 1 + mem_offset;
                        end
                        OP_LD, OP_ST: begin
                            state <= MEMORY;
                            memory_lane <= '0;
                        end
                        OP_HALT: state <= STOP;
                        default: begin
                            state <= STOP;
                            fault_o <= 1'b1;
                        end
                    endcase
                end
                MEMORY: begin
                    // Inactive lanes never assert valid; advance without waiting
                    // for a handshake that cannot happen.
                    if (!lane_active || (dmem_valid_o && dmem_ready_i)) begin
                        if (memory_lane == LAST_LANE) begin
                            state <= RUN;
                            imem_addr_o <= imem_addr_o + 1;
                        end else begin
                            memory_lane <= memory_lane + 1'b1;
                        end
                    end
                end
                STOP: begin
                    // Keep the last PC and status visible until reset.
                end
                default: begin
                    state <= STOP;
                    fault_o <= 1'b1;
                end
            endcase
        end
    end
endmodule
