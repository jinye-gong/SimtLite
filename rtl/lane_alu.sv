module lane_alu (
    input  gpu_isa_pkg::word_t a_i,
    input  gpu_isa_pkg::word_t b_i,
    output gpu_isa_pkg::word_t sum_o
);
    assign sum_o = a_i + b_i;
endmodule
