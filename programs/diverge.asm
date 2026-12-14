; Diverge/join test, equivalent to the program embedded in tb_gpu_core.sv.
; Written for LANES=4: cond[0..3] live at addresses 0..3 and results C[0..3]
; at addresses 4..7, so the store offset is 4.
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
        ST    r2, [r0 + 4]      ; C[lane] = r2
        HALT
