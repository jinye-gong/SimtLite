# SimtLite

From-scratch minimal SIMT core in SystemVerilog (Verilator).

用 SystemVerilog 从零实现的极简 SIMT 核心。默认只有一个 warp、4 个 lane 和一个共享的 PC。每个 lane 都有自己的 16 个 32 位寄存器和整数 ALU，同一条指令同时发给整个 warp。目前支持活跃掩码（active mask）、一层 if/else 分支分歧与汇合，以及共享 PC 上的 JMP 和空路径跳过。

架构演进路线见 [EVOLUTION.md](EVOLUTION.md)。

**当前能力**

- 单 warp、共享 PC；`LANES` 可配（默认 4，也支持 1、3 等）
- 每 lane 私有 16×32-bit 寄存器堆 + 整数 ALU
- 静态活跃掩码；一层 `IFNZ` / `ELSE` / `JOIN`（含空路径跳过）与 `JMP`
- 共享数据端口上的串行访存握手（`valid`/`ready`）
- 最小只读性能计数器（周期/状态驻留、退休指令、lane slot、访存握手与等待）
- 自带汇编器 `tools/asm.py`（标签、相对分支偏移）

## 运行仿真

需要 Verilator、GNU Make 和支持 C++20 的编译器。SimtLite 用 Verilator 5.020 在 Linux 上验证。Makefile 默认使用 `/usr/bin/verilator`，因此不受 PATH 或 conda 环境影响；也可以用 `make VERILATOR=<path>` 指定其他版本。打开波形需要 GTKWave 或其他支持 FST 的查看器。

```sh
make sim                       # 编译、运行并检查输出
make sim LANES=1               # 单 lane
make sim LANES=3               # 非 2 的幂的 lane 数
make lint                      # 检查 RTL 和 testbench
make wave                      # 运行仿真并生成 FST
gtkwave build/lanes-4/gpu.fst  # 打开波形
make clean                     # 删除 build/
```

各配置的产物放在独立的 `build/lanes-<数量>/` 目录下。

默认 4 lane 的仿真会依次运行六组测试：

- `mask=1111, cond=1010`：两条路径都非空，`C = [0, 2, 2, 6]`，结束后 `current_mask` 回到 `1111`
- `mask=0111, cond=1010`：lane 3 被屏蔽，`C[3]` 保持初始值 `deadbeef`，JOIN 后恢复为 `0111`
- `mask=1111, cond=1111`：else 路径为空，`ELSE` 直接跳到 JOIN，`C = [0, 2, 4, 6]`
- `mask=1111, cond=0000`：if 路径为空，`IFNZ` 直接跳到 ELSE，`C = [0, 1, 2, 3]`
- `JMP`：PC 依次为 `0 → 2 → 1`，最后停机
- 最后打印 `PASS: illegal opcode`

分支和 JMP 用例还会打印一行 `PERF:`，给出总周期、三个状态的驻留周期、退休指令数、lane slot 和访存计数。

波形中可以观察 `tb_gpu_core` 的 `pc`、`mem_valid`、`mem_ready`、`mem_addr`、`mem_write` 和 `halted`，并展开 `dut` 查看 `current_mask`。在第一组用例中，分支执行时它会依次变为 `1111 → 1010 → 0101 → 1111`；空路径用例会跳过一整段 if 或 else 代码。

## 汇编器

`tools/asm.py` 把带标签的汇编程序翻译成 32 位指令字，自动打包字段并计算分支偏移。只需要 Python 3，无第三方依赖。

```sh
python3 tools/asm.py -D C_BASE=4 programs/diverge.asm -o build/asm/diverge.hex -l build/asm/diverge.lst
make asm        # 按当前 LANES 汇编 programs/*.asm 到 build/asm/
make test-asm   # 运行汇编器测试
```

输出每行一个 8 位十六进制指令字，可以直接交给 `$readmemh`；`-l` 生成 listing，列出每条指令的地址、编码和源码。省略 `-o` 时写到 stdout。

语法规则：

- 每行一条指令，`;` 之后是注释；标签写成 `name:`，可以独占一行或与指令同行。
- 寄存器写成 `r0`–`r15`；助记符和寄存器不区分大小写，标签区分大小写。
- 访存操作数写成 `[rN]`、`[rN + imm]` 或 `[rN - imm]`；`imm` 是十进制、`0x` 十六进制或 `-D NAME=VALUE` 定义的整数常量（如 `-D C_BASE=4` 后写 `[r0 + C_BASE]`），范围 -32768..32767。
- `IFNZ`、`ELSE`、`JMP` 的操作数写标签名或绝对字地址，汇编器按 `imm = target - (PC + 1)` 计算偏移；不支持 `+1` 这种相对写法。

`programs/diverge.asm` 就是 testbench 加载的分支程序（`ST` 的偏移用 `C_BASE` 参数化）：

```asm
        TID   r0                ; r0 = lane id
        LD    r1, [r0 + 0]      ; r1 = cond[lane]
        IFNZ  r1, else_path
        ADD   r2, r0, r0        ; r2 = 2 * lane
else_path:
        ELSE  join_point
        TID   r2                ; r2 = lane
join_point:
        JOIN
        ST    r2, [r0 + C_BASE] ; C[lane] = r2
        HALT
```

testbench 不再内嵌指令字：`make sim` 会先按当前 `LANES` 用汇编器生成 `build/lanes-<N>/diverge.hex`（带 `-D C_BASE=LANES`）和 `jmp.hex`，再通过 `+diverge_hex=<path> +jmp_hex=<path>` 传给仿真，testbench 用 `$readmemh` 加载；同目录下的 `.lst` 可用于核对编码。直接运行 `Vtb_gpu_core` 时需要自己带上这两个 plusarg。

## 目录

| 路径 | 内容 |
|------|------|
| `rtl/` | ISA/性能包、lane ALU/寄存器堆、`gpu_core`、`perf_counters` |
| `sim/` | Verilator testbench（ROM/RAM、自检、计数器校验；从 hex 加载程序） |
| `programs/` | 示例汇编（`diverge.asm`、`jmp.asm`） |
| `tools/` | 汇编器与测试 |
| `EVOLUTION.md` | 从 V1 到多 warp 的演进笔记 |

## 模块

- [gpu_isa_pkg.sv](rtl/gpu_isa_pkg.sv) 定义指令格式、操作码和公共类型。
- [lane_alu.sv](rtl/lane_alu.sv) 实现单个 lane 的 32 位整数加法。
- [lane_regfile.sv](rtl/lane_regfile.sv) 实现单个 lane 的寄存器堆，两个组合读端口和一个时钟上升沿写端口。
- [gpu_core.sv](rtl/gpu_core.sv) 组织各 lane，维护共享 PC、活跃掩码和分支状态，实现 JMP 与空路径跳过，并通过共享的数据端口逐个处理各 lane 的访存。
- [gpu_perf_pkg.sv](rtl/gpu_perf_pkg.sv) 定义性能计数器的打包结构 `perf_counters_t`。
- [perf_counters.sv](rtl/perf_counters.sv) 实现周期、状态驻留、退休指令、lane slot 和访存计数器，只观测不反馈。
- [tb_gpu_core.sv](sim/tb_gpu_core.sv) 通过 `$readmemh` 从汇编器生成的 hex 加载指令 ROM，提供数据 RAM、带固定延迟的存储模型、结果检查，以及性能计数器交叉校验。

## 指令

每条指令为 32 位，从高位到低位依次是 `op[31:28]`、`rd[27:24]`、`rs1[23:20]`、`rs2[19:16]` 和有符号立即数 `imm[15:0]`。`imm` 在访存指令中作为地址偏移，在 `IFNZ`、`ELSE` 和 `JMP` 中作为跳转偏移，单位均为指令字。

| 指令 | 作用 |
|------|------|
| `TID rd` | 把当前 lane 编号写入 `rd`，编号从 0 开始 |
| `ADD rd, rs1, rs2` | 计算 32 位和 |
| `LD rd, [rs1 + imm]` | 从数据内存读一个字 |
| `ST rs2, [rs1 + imm]` | 向数据内存写一个字 |
| `IFNZ rs1, imm` | 开始一段分支：`rs1 != 0` 的活跃 lane 执行 if 路径，其余保存到 else 掩码；if 路径为空时跳到 `PC + 1 + imm` |
| `ELSE imm` | 切换到保存的 else 掩码，执行 else 路径；else 路径为空时跳到 `PC + 1 + imm` |
| `JOIN` | 恢复进入 `IFNZ` 之前的掩码，两条路径汇合 |
| `JMP imm` | 无条件跳转：`PC = PC + 1 + imm` |
| `HALT` | 停止执行并置位 `halted_o` |

遇到未定义的操作码时，核心停在当前 PC 并置位 `fault_o`。

## 活跃掩码与分支

`active_mask_i` 每一位对应一个 lane，决定复位后哪些 lane 参与执行。核心内部用 `current_mask` 表示当前参与执行的 lane：

- `TID`、`ADD` 只写回 `current_mask` 为 1 的 lane 的寄存器。
- `LD`、`ST` 只对 `current_mask` 为 1 的 lane 发起访存。被屏蔽的 lane 不拉高 `dmem_valid_o`，状态机直接跳到下一个 lane，不等握手。

分支流程（`IFNZ` → `ELSE` → `JOIN`）：

1. `IFNZ rs1, imm`：保存当前掩码到 `join_mask`；计算 `cond_mask[lane] = (rs1_data[lane] != 0)`；`current_mask &= cond_mask`，`else_mask = 原掩码 & ~cond_mask`。如果新的 `current_mask` 为 0，PC 跳到 `PC + 1 + imm`，通常正好是 `ELSE`。
2. `ELSE imm`：`current_mask <= else_mask`。如果 `else_mask` 为 0，PC 跳到 `PC + 1 + imm`，通常正好是 `JOIN`。
3. `JOIN`：`current_mask <= join_mask`。

`JMP imm` 无条件执行 `PC <= PC + 1 + imm`。`imm` 是有符号 16 位偏移，按指令字计数，所以汇编时需要手工算出空路径的长度：`IFNZ` 的 `imm` 指向 `ELSE`，`ELSE` 的 `imm` 指向 `JOIN`。`imm=0` 时跳转退化为顺序执行，此时即使 `current_mask` 全为 0，`ELSE` 和 `JOIN` 也会照常执行，保证掩码能切换和恢复。

非空的两条路径仍会被顺序取指、串行执行，只是由掩码决定哪些 lane 真正生效。目前只支持一层分支，不支持嵌套，也没有分支栈。

## 访存

数据端口是共享的，一条 `LD` 或 `ST` 按 lane 编号顺序发送请求，每个活跃 lane 完成一次 `valid && ready` 握手后才轮到下一个。被屏蔽的 lane 会被跳过，但仍然占用一个扫描周期。所有 lane 扫描完成后 PC 才前进。

指令和数据端口都按 32 位字寻址。指令端口是组合读取。数据请求在 `dmem_valid_o` 和 `dmem_ready_i` 同时为高的上升沿完成。在 `dmem_valid_o` 为高但 `dmem_ready_i` 为低的期间，核心保持地址、读写类型和写数据不变；接入有延迟的内存时，要等读数据有效再拉高 `ready`。

## 性能计数器

`gpu_core` 增加了一组只读性能计数器，由 [perf_counters.sv](rtl/perf_counters.sv) 维护，通过 `perf_o`（类型 `gpu_perf_pkg::perf_counters_t`）输出给 testbench。计数器是纯观测 sink：只采样已有的状态、掩码、退休和握手信号，不参与 PC、状态机、掩码或写回逻辑，因此不会改变执行时序。

| 字段 | 含义 |
|------|------|
| `cycles_total` | 复位释放后的总时钟周期数 |
| `cycles_run/memory/stop` | 三个状态各自驻留的周期数，满足 `cycles_total = run + memory + stop` |
| `instr_retired` | 完成执行的指令数；`LD/ST` 在最后一个 lane 扫描结束时退休，`HALT` 退休，非法 opcode 不退休 |
| `lane_slots_active` | 数据指令（`TID/ADD/LD/ST`）按 `current_mask` 累加的活跃 lane 数 |
| `lane_slots_masked` | 同一批数据指令中 `LANES - popcount(current_mask)` 的累加，衡量 SIMD 宽度浪费 |
| `mem_reads/writes` | `valid && ready` 的读/写握手次数 |
| `mem_stall_cycles` | `MEMORY` 状态中 `valid && !ready` 的等待周期 |

计数器为 32 位、复位清零、溢出回绕；目前只通过 testbench 观察，没有 MMIO/CSR 读口。testbench 会把这些值与自己的软件统计（`reads/writes/stalls`）以及按程序路径算出的指令数、lane slot 数比对。

## 示例程序：条件赋值

testbench 加载的 `programs/diverge.asm` 实现条件赋值，条件数组为 `[0, 1, 0, 1]`：

```asm
TID   r0                 ; r0 = lane id
LD    r1, [r0 + 0]       ; r1 = cond[lane]
IFNZ  r1, else_path      ; if 路径为空时汇编器把 imm 指向 ELSE
ADD   r2, r0, r0         ; if:   r2 = 2 * lane
else_path:
ELSE  join_point         ; else 路径为空时汇编器把 imm 指向 JOIN
TID   r2                 ; else: r2 = lane
join_point:
JOIN
ST    r2, [r0 + C_BASE]  ; C[lane] = r2，C_BASE 由 -D 传入
HALT
```

汇编器按 `imm = target - (PC + 1)` 把标签换算成偏移：`IFNZ` 在 PC=2、目标 `ELSE` 在 PC=4 时编码出 `imm=1`，正好跳过紧随其后的一条指令。

## 继续扩展

目前的限制和后续方向：

- 分支只支持一层。要支持嵌套，需要为 `IFNZ` 维护掩码栈，而不是只保存一组 `join_mask` 和 `else_mask`。
- PC 仍是 warp 级共享，`JMP` 和空路径跳过只改变整个 warp 的统一控制流；非空的分支两侧仍按顺序串行执行。之后可以让不同 lane 的 PC 分叉，并在汇合点重新对齐。
- 只有一个 warp。之后可以给每个 warp 独立的 PC、掩码和寄存器上下文，验证一个 warp 等待内存时，另一个 warp 能执行。

SimtLite 使用 Verilator 仿真 RTL。做架构实验时，可以把同一个算法分别写成 CUDA kernel 和这里的自定义指令，在 GPGPU-Sim 和 Verilator 中各跑一遍并核对输出。要比较周期数，还需要让两边的硬件参数和访存模型对应起来。详见 [EVOLUTION.md](EVOLUTION.md) 与 [GPGPU-Sim](https://github.com/gpgpu-sim/gpgpu-sim_distribution)。
