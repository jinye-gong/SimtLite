package gpu_isa_pkg;
    typedef logic [31:0] word_t;
    typedef logic [3:0] reg_index_t;

    localparam int unsigned REG_COUNT = 16;

    typedef enum logic [3:0] {
        OP_TID  = 4'h0,
        OP_ADD  = 4'h1,
        OP_LD   = 4'h2,
        OP_ST   = 4'h3,
        OP_IFNZ = 4'h4,
        OP_ELSE = 4'h5,
        OP_JOIN = 4'h6,
        OP_JMP  = 4'h7,
        OP_HALT = 4'hf
    } opcode_t;

    typedef struct packed {
        opcode_t op;
        reg_index_t rd;
        reg_index_t rs1;
        reg_index_t rs2;
        logic signed [15:0] imm;
    } instruction_t;
endpackage
