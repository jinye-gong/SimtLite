# SimtLite 架构演进学习笔记

本文记录 SimtLite 从最小 SIMT 核心到可做架构仿真的 GPGPU 的演进路径，说明每一代要解决的问题和对应的硬件改动。

## 最终目标

从小模块开始，用 SystemVerilog 写出 SimtLite——能在本地运行计算 kernel 的 GPGPU，并让 **GPGPU-Sim 能模拟这套 GPU 架构**。

- 用 Verilator 运行 RTL，验证指令执行、寄存器写回和访存握手。
- 在 GPGPU-Sim 中扩展对应的功能和时序模型，接入 SimtLite 的指令和程序输入，并建模 warp 调度与访存时序。现有 GPGPU-Sim 提供面向 CUDA/OpenCL 工作负载的周期级软件模型，这一步需要为 SimtLite 适配程序输入和架构模型。 [GPGPU-Sim 项目文档](https://github.com/gpgpu-sim/gpgpu-sim_distribution)
- 用同一份程序和输入数据在两边跑向量加法、warp 内分支和多 warp 访存用例，核对输出。对齐 warp 数、lane 数和内存延迟等配置后，再比较执行周期、访存次数和等待周期。

```
V1 最小 SIMT 核心  ──▶  V2 静态活跃掩码  ──▶  V3 Warp 内分支分歧与汇合  ──▶  V4 跳转与空路径跳过
(全员齐步走)            (按位屏蔽 lane)        (掩码随数据动态切换)           (共享 PC 与偏移跳转)
```

---

## 第一代（V1）：最小 SIMT 核心 —— 用空间并行替代循环

### 设计目的
搭建 GPGPU 最核心的抽象：**SIMT（单指令多线程）**。  
用标量循环计算 `C[i] = A[i] + B[i]` 时，每轮处理一个元素。SimtLite 的 SIMT 核心每次只取一条加法指令，由多个 lane 同时计算各自的元素。

### 核心设计
- **共享控制流**：整个 warp 只有 1 个 PC、1 份取指与译码逻辑。
- **独立数据通路**：实例化 `LANES`（默认 4）份 `lane_regfile` 和 `lane_alu`。所有 lane 看到的是同一条指令的 `op/rd/rs1/rs2`，但读写的是各自的私有寄存器。
- **最小 ISA（5 条指令）**：
  - `TID rd`：给每个 lane 写入自己的编号（0, 1, 2, 3），这是区分“我负责哪个元素”的唯一依据。
  - `ADD rd, rs1, rs2`：所有 lane 在同一拍并行完成加法并写回。
  - `LD` / `ST`：通过共享的数据端口，按 lane 编号 `0 → N-1` 串行发起 `valid/ready` 握手，全部完成后 PC 才前进。
  - `HALT`：停机（遇到未定义 opcode 则置位 `fault_o`）。

### 为什么需要继续更新（V1 的局限）
V1 里所有 lane 永远“同生共死”：
- `TID` 和 `ADD` 写回时直接 `write_en = '1`，全体强制写寄存器。
- `LD` 和 `ST` 强制每个 lane 都发访存请求。

如果 4-lane 核心要算一个只有 **3 个元素** 的向量，lane 3 也会跟着读内存、算加法、把结果写到越界地址。**GPU 必须有办法“关掉”部分 lane。**

---

## 第二代（V2）：静态活跃掩码（Active Mask）—— 学会按位屏蔽

### 为什么要更新
为了解决“有效线程数小于硬件 lane 数”的问题，同时建立 SIMT 最基础的硬件能力：**同一条指令依然广播给所有人，但由掩码决定谁的副作用真正生效**。

### 设计目的
引入一位对应一个 lane 的 `active_mask_i`（例如 `4'b0111` 表示 lane 0–2 活跃、lane 3 关闭）。V2 的核心直接读取这个输入。testbench 在复位前设好掩码，并在整个 kernel 期间保持它稳定。

### 核心改动（`gpu_core.sv`）
1. **写回受掩码控制**：
   - `OP_TID` 与 `OP_ADD` 从 `write_en = '1` 改为 `write_en = active_mask_i`。
   - 被屏蔽的 lane 虽然 ALU 仍在算，但结果不会写入寄存器堆。
2. **访存受掩码控制**：
   - `lane_active = active_mask_i[memory_lane]`。
   - `dmem_valid_o` 只有在 `lane_active == 1` 时才拉高，被屏蔽的 lane 不会触碰内存。
3. **防止状态机死锁**：
   - `MEMORY` 状态的推进条件改为：`!lane_active || (dmem_valid_o && dmem_ready_i)`。

### 关键设计思考
> **为什么这里最容易写出死锁？**  
> 被屏蔽的 lane 的 `valid` 为 0，这一拍的 `valid && ready` 恒为 0。如果状态机推进 lane 的唯一条件是握手，就会一直停在第一个被屏蔽的 lane 上。因此状态机遇到屏蔽 lane 时直接推进。

### 为什么需要继续更新（V2 的局限）
V2 靠外部输入决定哪些 lane 参与整个 kernel。执行 `if (cond[i]) ... else ...` 时，每个 lane 需要根据自己的数据选择路径。例如 lane 1 和 lane 3 的条件为真，lane 0 和 lane 2 的条件为假。V3 因此在核心内部保存掩码，并允许指令更新它。

---

## 第三代（V3）：Warp 内分支分歧与汇合 —— 动态掩码控制

### 为什么要更新
SimtLite 的 warp 共享一个 PC，每次发射时各 lane 接收同一条指令。本版本把 **分歧后的两条路径串行执行**。先用 `if` 掩码执行第一条路径，再切换到 `else` 掩码执行第二条路径。两条路径执行完后恢复原掩码，warp 在同一个 PC 上汇合。

### 设计目的
支持 warp 内一层 `if/else` 分支。V3 保持 PC 顺序递增（不做跳转），把重点放在掩码的拆分、切换与恢复逻辑上。

### 核心改动
1. **ISA 扩展（`gpu_isa_pkg.sv`）**：新增三条分支控制指令：
   - `IFNZ rs1`：进入分支
   - `ELSE`：切换到另一条路径
   - `JOIN`：路径汇合
2. **内部掩码状态（`gpu_core.sv`）**：
   - `current_mask`：当前活跃掩码，复位时从 `active_mask_i` 加载；写回与访存全部改看它。
   - `join_mask`：保存进入 `IFNZ` 前的掩码，用于 `JOIN` 时恢复。
   - `else_mask`：保存条件为假的活跃 lane，用于 `ELSE` 时切换。
   - `cond_mask`：组合逻辑逐 lane 计算 `rs1_data[lane] != 0`。
3. **执行流程**：
   - **`IFNZ rs1`**：`join_mask <= current_mask`，`else_mask <= current_mask & ~cond_mask`，`current_mask <= current_mask & cond_mask`。
   - **`ELSE`**：`current_mask <= else_mask`。
   - **`JOIN`**：`current_mask <= join_mask`。

以启动掩码 `1111`、条件 `[0, 1, 0, 1]` 为例，`current_mask` 的完整轨迹是：

```
进入前: 1111  ──(IFNZ)──▶  if 块: 1010  ──(ELSE)──▶  else 块: 0101  ──(JOIN)──▶  汇合: 1111
```

### 关键设计思考
1. **为什么 `current_mask` 全 0 时，`ELSE` 和 `JOIN` 也要照常执行？**  
   如果所有 lane 都走 `else`（导致 `if` 块的 `current_mask == 0000`），`IFNZ/ELSE/JOIN` 是 warp 级的控制指令，不是单 lane 的数据指令。如果因为全 0 就忽略 `ELSE`，掩码就永远切不到 `else_mask`，整个 warp 会彻底“哑火”。
2. **为什么 `JOIN` 恢复的是 `join_mask`，而不是直接置 `'1`？**  
   如果启动时外部给的 `active_mask_i` 是 `0111`（lane 3 本来就被屏蔽），`JOIN` 必须恢复成 `0111`。如果粗暴恢复成 `1111`，原本关闭的 lane 3 就会在汇合后“复活”并破坏内存。

---

## 第四代（V4）：跳转与空路径跳过 —— 让共享 PC 动起来

### 为什么要更新
V3 的 PC 只会 `+1`，`IFNZ` 和 `ELSE` 两侧的代码无论是否为空都会被取指。除了浪费周期，也没有验证过 warp 共享 PC 的跳转能力。V4 增加 `JMP`，并让 `IFNZ`/`ELSE` 用立即数跳过空路径。

### 核心改动
1. **ISA 扩展（`gpu_isa_pkg.sv`）**：新增 `JMP imm`，目标为 `PC + 1 + sign_extend(imm)`，`imm` 按指令字计数。
2. **空路径跳过（`gpu_core.sv`）**：
   - `IFNZ` 计算出的 if 掩码为 0 时，`PC <= PC + 1 + imm`，直接落到 `ELSE`。
   - `ELSE` 发现 `else_mask` 为 0 时，`PC <= PC + 1 + imm`，直接落到 `JOIN`。
   - `JOIN` 仍只恢复 `join_mask`，PC 只 `+1`。
3. **Testbench**：分支程序给 `IFNZ` 和 `ELSE` 编码 `imm=1`，新增全真/全假两个用例验证空路径跳过；另加 `JMP` 测试，检查 PC 序列 `0 → 2 → 1 → HALT`。

### 执行示例
条件 `[0, 1, 0, 1]`、启动掩码 `1111` 时两条路径都非空，PC 仍顺序经过所有指令。条件全 1 时 `else_mask=0000`，`ELSE` 跳过 else 块；条件全 0 时 if 掩码为 0，`IFNZ` 直接跳到 `ELSE`，`ELSE` 再把 `current_mask` 从 `0000` 恢复为 `else_mask=1111`。

### 关键设计思考
1. **为什么跳过的是空路径的代码，而不是 `ELSE`/`JOIN` 本身？**
   `ELSE` 和 `JOIN` 是 warp 级的掩码控制指令，必须执行才能切换或恢复掩码。偏移只负责跳过数据指令，不能越过这些控制点。
2. **为什么 `IFNZ` 用新的 `current_mask` 判断空路径？**
   `current_mask & cond_mask` 就是 if 路径的活跃集合；它为 0 意味着 if 块内没有任何 lane 会产生副作用，可以整段跳过。else 路径是否为空则由 `else_mask` 判断。
3. **为什么偏移按指令字而不是字节？**
   PC 本身按字寻址，testbench 的 ROM 也是字数组；这样 `PC + 1 + imm` 不需要移位，汇编和手工编码都更直接。代价是跳转范围受 16 位有符号立即数限制（-32768 到 32767 条指令）。

### 为什么需要继续更新（V4 的局限）
- 只有一层分支：嵌套 `IFNZ` 仍会覆盖 `join_mask` / `else_mask`。
- PC 仍是 warp 级共享：非空的分歧路径串行执行，没有每 lane PC，也没有重汇聚机制。
- `tools/asm.py` 已接入 `make sim`：testbench 通过 `$readmemh` 加载按当前 `LANES` 生成的 hex（`C_BASE` 由 `-D C_BASE=LANES` 传入）；`JMP` 也没有条件码。

### V4.1：性能计数器（可观测性）

在进入 V5/V6 之前先加一组最小计数器：总周期与状态驻留、退休指令数、数据指令的活跃/被屏蔽 lane slot、访存读写握手和等待周期。它们只采样已有的状态、掩码、退休和握手信号，是纯 sink，不参与 PC、状态机、掩码或写回决策，因此不改变时序。

- **交叉验证**：testbench 已在软件里统计 `reads/writes/stalls`，硬件计数器和它们逐项比对；指令数和 lane slot 则按程序路径计算期望值。
- **决策依据**：后续可以量化访存串行化和分支串行化各占多少周期、lane 利用率有多低，再决定 V5/V6 的优先级。
- **对齐 GPGPU-Sim**：先固化指标定义，之后比较两边的周期数、指令数和访存次数才有共同口径。

这一版不提供 MMIO/CSR 读口，也不做 per-warp 计数；等 V6 多 warp 再扩展。

---

## 下一阶段要解决什么（当前局限与演进方向）

当前 V4 已经具备 SIMT 的“并行 + 掩码 + 分支 + 跳转”骨架，但还有几个经典 GPU 架构问题留待后续演进：

1. **嵌套分支（SIMT Stack）**  
   - **现状**：只有一组 `join_mask` / `else_mask` 寄存器，内层 `IFNZ` 会覆盖外层保存的掩码。
   - **演进**：把单组寄存器升级为硬件栈（掩码栈），每次 `IFNZ` 压栈、`JOIN` 出栈。
2. **每 lane PC 与通用控制流**  
   - **现状**：`JMP` 和分支偏移都是 warp 级统一跳转；非空的 if/else 路径串行执行，没有每 lane PC。
   - **演进**：让不同 lane 的 PC 独立分叉，在汇合点重新对齐；这通常需要每 warp 的 SIMT Stack 或重汇聚机制。
3. **多 Warp 调度（延迟隐藏）**  
   - 当前只有一个 warp，访存等待时它停在 `MEMORY` 状态。
   - 为每个 warp 保存 PC、掩码和寄存器上下文。warp 0 等待内存时，调度器可以发射 warp 1 的计算指令。共享数据端口要在等待 `ready` 时保持请求的地址、读写类型和写数据稳定。读请求还要记录发起请求的 warp、lane 和目的寄存器，以便完成时写回。
