module lane_regfile (
    input  logic                    clk_i,
    input  logic                    rst_i,
    input  gpu_isa_pkg::reg_index_t  rs1_i,
    input  gpu_isa_pkg::reg_index_t  rs2_i,
    output gpu_isa_pkg::word_t       rs1_data_o,
    output gpu_isa_pkg::word_t       rs2_data_o,
    input  logic                    write_en_i,
    input  gpu_isa_pkg::reg_index_t  rd_i,
    input  gpu_isa_pkg::word_t       rd_data_i
);
    import gpu_isa_pkg::*;

    word_t regs [REG_COUNT];

    assign rs1_data_o = regs[rs1_i];
    assign rs2_data_o = regs[rs2_i];

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            for (int index = 0; index < REG_COUNT; index++) begin
                regs[index] <= '0;
            end
        end else if (write_en_i) begin
            regs[rd_i] <= rd_data_i;
        end
    end
endmodule
