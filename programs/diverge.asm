; Diverge/join test loaded by tb_gpu_core.sv through $readmemh.
; cond[0..LANES-1] live at addresses 0..LANES-1 and results C[0..LANES-1]
; at addresses LANES..2*LANES-1. The result base is passed at assembly time:
;   tools/asm.py -D C_BASE=LANES ...
;
; C[lane] = cond[lane] ? 2 * lane : lane, with masked lanes untouched.

        TID   r0                ; r0 = lane id
        LD    r1, [r0 + 0]      ; r1 = cond[lane]
        IFNZ  r1, else_path     ; if path: lanes with cond != 0
        ADD   r2, r0, r0        ; r2 = 2 * lane
else_path:
        ELSE  join_point
        TID   r2                ; else path: r2 = lane
join_point:
        JOIN
        ST    r2, [r0 + C_BASE] ; C[lane] = r2
        HALT
