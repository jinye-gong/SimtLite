; JMP test from tb_gpu_core.sv: PC sequence 0 -> 2 -> 1 -> HALT.

        JMP   second
halt:
        HALT
second:
        JMP   halt
