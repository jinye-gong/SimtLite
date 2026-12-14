# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目概览

**SimtLite**：用 SystemVerilog 从零实现的极简 SIMT 核心。单 warp、共享 PC，`LANES` 个 lane 各自拥有 16×32-bit 私有寄存器堆和整数 ALU。支持静态活跃掩码、一层 `if/else` 分歧与汇合（含空路径跳过）以及 `JMP`。目标最终是演进到可被 GPGPU-Sim 建模的架构（见 `EVOLUTION.md`）。

工具链固定为 Verilator（Makefile 默认 `/usr/bin/verilator`，可通过 `make VERILATOR=<path>` 覆盖），当前验证版本 5.020。汇编器 `tools/asm.py` 使用 Python 3，无第三方依赖。远程仓库：`git@github.com:jinye-gong/SimtLite.git`（`main` 分支）。

## 常用命令

```sh
make sim                 # 编译 + 运行默认 4-lane 仿真并自检
make sim LANES=1         # 单 lane（覆盖 Makefile 中的 LANES）
make sim LANES=3         # 非 2 的幂 lane 数
make lint                # Verilator --lint-only，-Wall
make wave                # 生成 build/lanes-<N>/gpu.fst
gtkwave build/lanes-4/gpu.fst
make asm                 # 按当前 LANES 汇编 programs/*.asm 到 build/asm/
make test-asm            # 运行汇编器测试
make clean               # 删除 build/
```

- 每个 `LANES` 配置使用独立目录 `build/lanes-<N>/`，切换 lane 数不会互相覆盖。
- 没有"单测选择器"：所有测试按顺序写在 `sim/tb_gpu_core.sv` 的 `initial` 块里（diverge 系列、JMP、illegal opcode）。要单独跑某一项，需临时注释其他调用或加 plusarg；plusarg 有 `+trace`（生成 FST）、`+diverge_hex=<path>` 和 `+jmp_hex=<path>`（加载汇编器生成的 hex，`make sim`/`make wave` 自动生成并传入）。
- 仿真以 `$fatal` 报错、以打印 `PASS:` 行表示通过；没有独立的退出码检查脚本。修改后至少跑默认 4-lane 以及 `LANES=1`/`LANES=3`。
- 禁止编造仿真/lint/时序结果，结论必须来自实际运行。

## 架构

### 数据通路
- `rtl/gpu_isa_pkg.sv`：ISA 定义。32-bit 指令打包为 `{op[31:28], rd[27:24], rs1[23:20], rs2[19:16], imm[15:0]}`，`imm` 为有符号 16 位，用作访存偏移或分支偏移（单位为指令字）。`REG_COUNT=16`，寄存器索引 4 位。
- `rtl/lane_regfile.sv`：每 lane 一个，两个组合读端口 + 时钟上升沿写端口，同步复位清零。
- `rtl/lane_alu.sv`：纯组合 32-bit 加法。
- `rtl/gpu_core.sv`：实例化 `LANES` 份 regfile/ALU；指令字段广播给所有 lane，`write_en` 按 `current_mask` 逐 lane 门控。取指为组合读取（`imem_rdata_i` 直接译码），PC 为字地址，在时钟沿更新。

### 控制流与掩码
- `gpu_core` 状态机：`RUN`（取指/执行）、`MEMORY`（逐 lane 访存扫描）、`STOP`（HALT 或非法 opcode 后保持）。
- 掩码寄存器：`current_mask`（复位时载入 `active_mask_i`，之后完全由核心内部维护）、`else_mask`、`join_mask`；`cond_mask` 为组合逐 lane `rs1_data != 0`。
- `IFNZ`：保存 `join_mask <= current_mask`，拆分 if/else 掩码；若 if 路径为空，PC 跳到 `PC + 1 + imm`（跳过 if 块）。
- `ELSE`：`current_mask <= else_mask`；若 else 路径为空，PC 跳到 `PC + 1 + imm`。
- `JOIN`：`current_mask <= join_mask`，恢复进入分支前的掩码（不是恢复全 1）。
- `JMP`：`PC <= PC + 1 + imm`。
- 当前只支持一层分支，无掩码栈；嵌套 `IFNZ` 会覆盖外层的 save 寄存器。PC 分叉/汇合靠立即数偏移，不靠每-lane PC。

### 访存协议
- 单一共享数据端口。`LD`/`ST` 进入 `MEMORY` 后按 lane 编号 0→N-1 串行扫描；只有 `current_mask[memory_lane]==1` 才拉高 `dmem_valid_o`，被屏蔽的 lane 直接跳过、不等待握手（否则会死锁）。
- 请求地址 = `rs1_data[memory_lane] + sign_extend(imm)`，写数据 = `rs2_data[memory_lane]`，`dmem_write_o = dmem_valid_o && op==ST`。
- 在 `!dmem_ready_i` 期间地址/写数据/读写类型必须保持稳定；testbench 会检查这一点。读数据在 `valid && ready` 同一拍写回目标寄存器。
- 所有 lane 扫描完（`memory_lane == LAST_LANE` 且最后一拍完成或被跳过）PC 才 +1。`memory_lane` 位宽用 `$clog2(LANES)`，因此 `LANES=1/3` 也可正常工作。
- 复位为同步高有效；`halted_o = (state == STOP) && !fault_o`；非法 opcode 进入 STOP 并置 `fault_o`。

### 性能计数器
- `rtl/gpu_perf_pkg.sv` 定义 `perf_counters_t`；`rtl/perf_counters.sv` 实现只读计数器；`gpu_core` 通过 `perf_o` 输出到 testbench。
- 计数器只采样 state、`current_mask`、`retire`/`data_retire` 和 `dmem` 握手，是纯观测 sink，不参与任何控制或写回路径。
- `retire`/`data_retire` 在 `gpu_core` 内组合产生：RUN 周期的 `TID`/`ADD`/分支控制指令和 `HALT` 退休；`LD/ST` 在 MEMORY 最后一个 lane 完成或跳过时退休；非法 opcode 不退休；lane slot 只统计 `TID/ADD/LD/ST`。
- 计数器 32-bit、复位清零、溢出回绕；暂无 MMIO/CSR。testbench 在 HALT 时与软件 `reads/writes/stalls` 及按程序路径算出的期望值交叉检查。

## Testbench 模型（sim/tb_gpu_core.sv）

- 9 词 ROM 程序来自 `programs/diverge.asm`：`TID; LD cond; IFNZ; ADD; ELSE; TID; JOIN; ST C; HALT`；启动时通过 `$readmemh` 从 `+diverge_hex` 加载。
- RAM 布局：`cond[0..LANES-1]` 在前，结果区 `C[LANES..2*LANES-1]` 在后；`C` 初始化为 `deadbeef` 毒值。
- 存储模型带固定延迟：复位后 `delay_cycles=4`，每次握手后重置为 2，用于制造 `valid && !ready` 停顿并验证请求稳定性。
- 检查项：HALT 时的 PC、`JOIN` 后 `current_mask` 恢复、if/else 路径是否被跳过（观察 PC==3 / PC==5）、读写次数、被屏蔽 lane 的毒值保持、越界地址、非法写区域、`mem_valid` 最终归零。
- 4 个 diverge 场景仅在 `LANES==4` 时全部运行；其他 lane 数只跑一个通用场景。
- `MAX_CYCLES = 16*LANES + 40`；若新增测试或改变访存时序导致周期变长，需要同步调整。
- JMP 测试用 `$readmemh` 把 `+jmp_hex` 加载到 `rom[0..2]`，检查 PC 序列 `0 → 2 → 1 → HALT`；最后用 `ILLEGAL_INSTRUCTION = 32'he000_0000` 验证 fault。
- 性能计数器检查：`instr_retired`、lane slot、`mem_reads/writes/stall_cycles` 与按程序路径算出的期望值/软件计数比对；额外等一拍验证 `cycles_stop` 和 `cycles_total = run + memory + stop`。

## 修改注意事项

- 新增指令需同步四处：`gpu_isa_pkg.sv` 的 `opcode_t`、`gpu_core.sv` 的 `RUN` 译码（以及 `write_en`/`write_data`/`retire`/`data_retire` 组合逻辑）、testbench/程序（`programs/*.asm`）与自检、`tools/asm.py` 的助记符解码与 `tools/test_asm.py` 的期望编码。注意 `-Wall` lint 不能有未使用信号。
- `tools/asm.py` 已接入 `make sim`：Makefile 按 `LANES` 生成 `build/lanes-<N>/diverge.hex`（`-D C_BASE=$(LANES)`）和 `jmp.hex`，运行时用 `+diverge_hex/+jmp_hex` 传入；`programs/diverge.asm` 用 `C_BASE` 常量参数化。程序词数变化时同步 `PROGRAM_WORDS`（9）和 JMP 加载范围（`rom[0..2]`）。
- `instruction` 在 `MEMORY` 状态期间必须保持稳定（PC 不前进，指令组合来自 `imem_addr_o`），逐 lane 扫描依赖这一点。
- 分支/跳转偏移以指令字为单位，有符号 16 位；`mem_offset` 复用同一字段，不要按字节寻址理解。
- 保持"被屏蔽 lane 不发请求也不等握手"的约定，这是 V2 起就明确防死锁的设计。
- 复位行为：同步、高有效，`STOP` 状态保持 PC 与状态直到再次复位。
- `README.md` 和 `EVOLUTION.md` 是学习笔记，描述演进过程；修改 ISA、分支/访存行为或 testbench 用例后，同步更新这两份文档，保持与 RTL 和仿真一致。
- 编码风格：SystemVerilog，信号 `_i`/`_o` 后缀、snake_case，类型集中在 `gpu_isa_pkg`，4 空格缩进，组合逻辑用 `always_comb`、时序用 `always_ff`。
