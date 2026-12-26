# 3×3 window unroll (task 4.2)

Status 2026-12-16: **in progress, tasks 1 to 8 of 10 are done (simulation), audited and corrected ([section 8](#8-tasks)).** Decisions U1 to U13 are in [section 6](#6-decisions), the starting point in [section 7](#7-starting-point), the tasks in [section 8](#8-tasks).

Task: [4.2](vhdl-accelerator-tasks.md#L94), "Unroll the 3x3 window: 9 MACs plus adder tree", version v3. Owner: Olim, all of 4.2 (U4).

**Basis of the estimates:** the Ultra96 at about 100 MHz (run of 2026-12-09), 63 clocks per DDR round trip ([input-buffers.md:11](input-buffers.md#L11)). A write is assumed to cost the same as a read.

## 1. Where 4.2 sits

| Step | Adds | One frame | Limited by | State |
|---|---|---|---|---|
| v1 | 1 MAC, everything from DDR | 47.3 s, measured | DDR reads | runs on both boards |
| v2 | weights in ROM | about 23 s | DDR reads of x | simulation |
| 4.1 | input map in BRAM, filled with bursts | 0.42 s, 0.37 s with the writes of task 6 | 1 MAC per clock | simulation |
| **4.2** | **9 MACs per clock, 8 writes in flight** | **53 ms** | 9 MACs per clock | this plan, simulation |
| 4.3 | 16 lanes, write bursts | 3.3 ms | compute, and writes on the stem | next |

- **The deadline is 33 ms.** 4.2 misses it by 1.6×, 4.3 meets it.
- **What 4.2 is for:** it builds the window and the 9-tap lane and proves them bit-exact with one lane. 4.3 then copies the lane 16 times.
- **Reads are done.** The fill takes 0.05 % of the frame ([input-buffers.md:76](input-buffers.md#L76)). 4.2 changes compute and writes.

## 2. Today and the change

| Part | Today | 4.2 | Task |
|---|---|---|---|
| `input_buf` | gives 1 byte per clock ([input_buf.vhd:89](../../vhdl/src/compute-engine/input_buf.vhd#L89)); a word is one AXI beat, 64 or 128 bit | also gives the whole word; always 128 bit | 1 |
| `weight_rom` | array of bytes, 1 weight per clock | two banks of 8-byte words, 9 weights per clock ([weight_rom.vhd:37](../../vhdl/src/compute-engine/weight_rom.vhd#L37)) | 2 |
| MAC | `mac_int8`, one product and the accumulator | new [pe_lane.vhd](../../vhdl/src/compute-engine/pe_lane.vhd): 9 products, adder tree, accumulator | 3 |
| Window | none, the core asks for one x per term | new [window_gen.vhd](../../vhdl/src/compute-engine/window_gen.vhd): 9 taps per clock | 4 |
| `addr_gen` | weight pointer + 1 per term | generic `G_WIN`: + FY·FX per input channel ([addr_gen.vhd:107](../../vhdl/src/compute-engine/addr_gen.vhd#L107)) | 5 |
| Core | `conv_core_v1`, six loops, a term is 1 MAC | new [conv_core_v3.vhd](../../vhdl/src/compute-engine/conv_core_v3.vhd), four loops, a term is FY·FX MACs | 5 |
| Writes | 1 in flight, the FSM waits for B | 8 in flight, no wait ([conv_engine_v2.vhd:505](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L505)) | 6 |
| Layer over 256 KB | one DDR read per term | `window_gen` reads tap words from DDR ([conv_engine_v2.vhd:214](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L214)) | 7 |
| Layer checks | none: sizes of 0, kernels up to 7×7 and 1 to 16 lanes get through ([axi_lite_regs.vhd:129-133](../../vhdl/src/interface/axi_lite_regs.vhd#L129-L133)) | three checks in v3 (U1, U2, U11) and one in every version (U13), STATUS.error at once ([conv_engine_v2.vhd:246](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L246)) | 7 |
| Wrappers | build v2, `G_XBUF` is not set | build v3, `G_XBUF` and `G_WIN` set to true ([conv_accel_bd.vhd:93](../../vhdl/src/conv_accel_bd.vhd#L93)) | 7 |
| Testbenches | expect at least 1 clock per MAC ([tb_conv_accel_top.vhd:772](../../vhdl/tests/integration/tb_conv_accel_top.vhd#L772), [tb_conv_engine_v1.vhd:752](../../vhdl/tests/integration/tb_conv_engine_v1.vhd#L752)) | at least 1 clock per 9 MACs | 7 |

**Does not change:** the C code, the register map, the ROM image and `export.py`, both AXI masters, `loop_nest`, `layer_setup`, `mac_int8`, `conv_core_v1`. `conv_engine_v1` got a bug fix (it lost a read error that came with a clean write response) and the check of U13.

## 3. Design

```mermaid
flowchart LR
    DDR[(DDR)] --> RD[axi_master_rd]
    RD --> PK[beat packer<br/>128-bit words]
    PK -->|fill| XB[input_buf]
    XB -->|tap words| WG
    PK -->|tap words, layer over 256 KB| WG
    subgraph CORE[conv_core_v3]
        LN[loop_nest + addr_gen<br/>k → oy → ox → c]
        WG[window_gen<br/>2 × 9 words of 128 bit]
        PE[pe_lane<br/>9 MACs + adder tree + acc]
    end
    WG -->|9 × int8| PE
    LN -->|w, bias addresses| ROM[weight_rom<br/>9-byte read]
    ROM -->|9 × int8 + bias| PE
    PE -->|int32| RF[result FIFO]
    RF -->|8 single beats in flight| WR[axi_master_wr]
    WR --> DDR
```

**Terms.** A term is one input channel of one window: FY·FX MACs in one clock. L, the lanes of the input layout, is 1 or 16. A word is one pixel of 16 channels (L = 16), or 16 pixels of a row (L = 1).

**`window_gen`**
- **Registers:** two, 9 × 128 bit each, used in turn. One is loaded with the tap words of the next (pixel, channel block) while the MACs use the other. One bit per tap says whether it was loaded; padding taps and taps at FY·FX and above are not, and read 0. Refilling a register takes at least 2 clocks, so a 1×1 window with a single channel (C mod 16 = 1) loses up to one clock. The network has no such layer.
- **Iterator (U10):** its own counters walk k → oy → ox → channel block → fy → fx, one tap per clock, with the address steps of `layer_setup`. The step to the next channel block is `x_cblk + x_fx − 1`.
- **Read port:** a command (offset from `in_base`, valid/ready) and a response (one word, in order, no ready). At most 18 reads are open.
- **Source per layer:** `input_buf`, or DDR through `axi_master_rd`. With `input_buf` **the loader waits for the end of the fill**, otherwise it loads old words.
- **Output:** a window serves min(L, C − cblk · L) clocks. The MACs get byte (c mod L) of the 9 words, tap t = fy · FX + fx in byte t. With L = 1 the loader puts the tap's byte in byte 0.
- **Lockstep assert (U10), simulation only:** the window's (k, oy, ox, c) must equal the core's at every term.

**`weight_rom`**
- Two banks of 8-byte words: bytes 0 to 7 of every 16 in the even bank, 8 to 15 in the odd one. Bytes [a, a + 9) touch at most one word of each bank, so one port per bank and a byte rotation give them. Bytes past the image read 0.
- The byte output is byte 0 of the same read, so builds with `conv_core_v1` keep working.
- Bytes after the kernel belong to the next kernel. They meet taps that are 0.

**Pipeline of `conv_core_v3`** (U12). Every stage moves only with `ce`:

| Stage | Holds |
|---|---|
| 0 | the term: weight and bias address, window lane |
| 1 | 9 weights and the bias from the ROM, 9 taps from the window |
| 2 | the 9 operand pairs, in the DSP input registers |
| 3 | 9 products |
| 4, 5 | 4: 3 group sums of 3 products each (since 2026-12-26, U12); 5: the sum of the 9 products |
| 6 | the accumulator; the first term adds the bias |

- First, last, bias and output address travel with the term, and so does a valid bit. A stage without a term is a bubble and changes nothing.
- `conv_core_v1` has no stages 2 to 5. They cost 4 clocks per layer, none per term. `o_acc_valid` of `pe_lane` comes after the 5th enabled edge, the edge that takes the last term is the 1st ([pe_lane.vhd:12](../../vhdl/src/compute-engine/pe_lane.vhd#L12)); `conv_core_v3` carries the output address and the last flag through `C_PIPE` = 6 stages to match ([conv_core_v3.vhd:72](../../vhdl/src/compute-engine/conv_core_v3.vhd#L72)).

**`conv_engine_v2`** with `G_WIN : boolean := false`, which needs `G_XBUF`
- **One core per build (U5):** false = `conv_core_v1` with the `R_X_*` path, true = `conv_core_v3`. Sizing, fill, result FIFO and write FSM are shared.
- **Checks in the sizing:** FY·FX > 9 (U1), `in_base` not beat aligned (U2), L not 1 or 16 (U11). Each sets the error flag and goes straight to the end-of-layer logic: no core start, no read, no write.
- **Check at start, every build and `conv_engine_v1`:** an empty layer (U13) ends the same way, before the sizing.
- **`ce`:** the result FIFO has room. If the window is not loaded, the core keeps its term and sends a bubble down the pipeline. So the last result always drains, also when no window follows.
- **Beat packer (U6), ZedBoard only:** joins two 64-bit beats into one word, for the fill and for the DDR path. The fill therefore asks for an even number of beats.
- **Weight range:** w_addr + FY·FX > `G_W_BYTES` sets the error flag. The sum has one bit more than the address, so a W_BASE of 0xFFFFFFFF cannot wrap to a valid offset.

**Write FSM** (U9), in every build
- After the AW and W handshakes it takes the next result. A counter holds the writes that wait for `o_done`.
- The layer is done when the core is done, the FIFO is empty and the counter is 0.
- The master issues no burst while 8 wait for B ([axi_master_wr.vhd:145](../../vhdl/src/interface/axi_master_wr.vhd#L145)), and one more command can wait in its slot. So the counter runs 0 to 15, and at 15 no further write starts.

**Resources** (*estimate*): 9 DSP48 instead of 1, about the same BRAM as 4.1. `window_gen` takes about 1,900 LUTs and 2,900 FF in Yosys, 2,304 of them the window registers. Yosys counts 60 RAMB36 for `input_buf` (64 before) and 18 for `weight_rom` (17 before). The 9-byte read adds about 750 LUTs. The whole v3 accelerator for the ZedBoard (`conv_accel_bd_zed`) in Yosys: 78 RAMB36 of 140, 27 DSP48 of 220, about 24,000 LUTs of 53,200.

## 4. Writes: overlap now, bursts in 4.3

- A burst needs results at consecutive addresses. 4.2 still computes one output channel at a time (k outermost), so consecutive results are 64 B apart. **No write bursts in 4.2.**
- In 4.3 the 16 lanes finish one pixel's 64 B together. That is one burst ([I7](input-buffers.md#L363)).
- An output element now takes C clocks instead of C · 9, so writes come 9× as often. They have to overlap:

| Step | Compute, clocks | 1 write in flight | 8 writes in flight | 64 B bursts, 8 in flight | 256-beat stream |
|---|---|---|---|---|---|
| 4.1 | 37.4 M | 0.42 s | 0.37 s | not possible | only with [O2](input-buffers.md#L287) |
| 4.2 | 5.27 M | 166 ms | **53 ms** | not possible | only with O2 |
| 4.3 | 0.30 M | 166 ms | 21 ms | 3.3 ms | 3.1 ms |

## 5. Expected result

A layer takes the larger of compute and writes. Writes cost 63/8 clocks each.

| Layer | MACs | 4.2 compute | Writes | Clocks per MAC | Simulated, ZedBoard | Simulated, ZedBoard, after the fix (2026-12-26) | Board, ZedBoard, 100 MHz (2026-12-26) | Simulated, Ultra96 |
|---|---|---|---|---|---|---|---|---|
| `stem` | 451,584 | 451,584 | 395,136 | 1.00 | 453,188 | 453,190 | 453,230 | 452,407 |
| `b1c1`, `b1c2` | 7,225,344 each | 802,816 each | 395,136 each | 0.111 | 809,132 each | 809,134 each | 809,174 and 809,173 | 805,994 each |
| `b2c1` | 3,612,672 | 401,408 | 197,568 | 0.111 | 407,723 | 407,727 | 407,765 | 404,588 |
| `b2c2` | 7,225,344 | 802,816 | 197,568 | 0.111 | 805,993 | 805,997 | 806,040 | 804,431 |
| `b2sc` | 401,408 | 401,408 | 197,568 | 1.00 | 407,716 | 407,717 | 407,766 | 404,579 |
| `b3c1` | 3,612,672 | 401,408 | 98,784 | 0.111 | 404,587 | 404,589 | 404,631 | 403,019 |
| `b3c2` | 7,225,344 | 802,816 | 98,784 | 0.111 | 804,427 | 804,429 | 804,478 | 803,644 |
| `b3sc` | 401,408 | 401,408 | 98,784 | 1.00 | 404,579 | 404,584 | 404,629 | 403,010 |
| **Frame** | **37,381,120** | **5,268,480** | 2,074,464 | **0.141** | **5,306,477** | **5,306,501** | **5,306,886** | **5,287,666** |

- **Frame:** 5.29 M clocks with the fill, 52.9 ms. Every layer is compute-bound. **Simulated** (2026-12-15, whole engine with fill and writes, `--golden-win`): all nine golden layers bit-exact on both boards. The ZedBoard takes 0.02 M more, because its fill has twice as many beats. With DDR as slow as on the Ultra96 (fixed 60 clocks per answer) the stem is still compute-bound: 452,723 clocks, 8 writes in flight. **After the timing fix (2026-12-26):** the group-sum stage of `pe_lane` (U12) and the write stage of `input_buf` add 1 to 5 clocks per layer, 24 per frame (estimate before: about 2 per layer); new `--golden-win` run, all nine bit-exact, column *after the fix*. **On the board** (2026-12-26, 100 MHz, first of two runs) every layer takes 38 to 56 clocks more than that, 385 per frame (0.007 %), from the real DDR; the frame takes 53.07 ms on the accelerator ([v3-build-and-board-ubuntu.md section 10](../v3-build-and-board-ubuntu.md#L214)). The Ultra96 column was not re-simulated.
- **No gain on the stem and the 1×1 layers.** A 1×1 kernel has one tap. The stem (L = 1) needs 9 reads for every output element (U7).
- **The perf model says 4.87 M** ([performance-model.md:39](performance-model.md#L39)), because it runs the stem at one clock per output element.
- **A layer over 256 KB** (L = 16) takes 71 clocks per 3×3 window (0.5 per MAC) and 40 per 1×1 window (2.5 per MAC). 4.1 needs about 65 per MAC. No layer of this network is that big.

## 6. Decisions

| # | Question | Decision |
|---|---|---|
| U1 | A kernel with more than 9 taps? (2026-12-14) | **STATUS.error**, no result. The supported range is FY·FX ≤ 9 from v3 on. |
| U2 | An input over 256 KB, or `in_base` not beat aligned? (2026-12-14, revised 2026-12-15) | **Over 256 KB: DDR fallback through `window_gen`.** **Not beat aligned: STATUS.error.** The C side aligns its buffers to 64 B ([board_platform.c:38](../../c/board_platform.c#L38)), so only a testbench produces it. 4.1 keeps [I6](input-buffers.md#L362). |
| U3 | How do 9 weights per clock come out of the ROM? (2026-12-14) | **Unaligned 9-byte read** from the existing image, through an even and an odd bank (2026-12-15; first planned as one ROM read through two ports, which relies on the tool sharing it). No new image layout in 4.2; it changes once, in 4.3. |
| U4 | Who builds 4.2? (2026-12-14) | **Olim, all of it**, the `weight_rom` port included. |
| U5 | Where does 4.2 go in the RTL? (2026-12-15) | A generic **`G_WIN` on `conv_engine_v2`**, as [I1](input-buffers.md#L357), with one core per build. |
| U6 | Word width of `input_buf`? (2026-12-15) | **128 bit on both boards** with `G_WIN`, so a tap costs one read on the ZedBoard too. One beat packer serves the fill and the DDR path. Without `G_WIN` a word stays one beat, so v2 and 4.1 do not change. |
| U7 | A separate path for the stem (L = 1)? (2026-12-14) | **No.** 9 reads per output element cost 0.45 M clocks, against the 0.40 M its writes need anyway. In 4.3 it is 28 k against 25 k, a loss of about 1 % of the frame. |
| U8 | VERSION register? (2026-12-14) | **Stays 2.** It tells the C code where the weights are, not which engine runs. |
| U9 | Writes in 4.2? (2026-12-15) | **8 single beats in flight, in every build**, no generic. v2 never ran on a board ([I3](input-buffers.md#L359)), so no measured row needs the old write FSM. |
| U10 | How does `window_gen` walk the windows? (2026-12-15) | **Its own iterator plus a lockstep assert.** Reusing `addr_gen` would need a faked config that depends on its internals. |
| U11 | Input lanes other than 1 or 16? (2026-12-15) | **STATUS.error** with `G_WIN`. The spec allows only 1 and 16 ([architecture-spec.md:52](architecture-spec.md#L52)), but the registers let 1 to 16 through, and `window_gen` would compute wrong sums. |
| U12 | Pipeline depth? (2026-12-15, revised 2026-12-26) | **Registers at the DSP inputs, after the products, after each group of 3 products and after the tree.** The input registers keep the ROM output and its 16:1 byte shift out of the multiplier's path. **Revised 2026-12-26, the group registers:** the first routed v3 build (Vivado 2023.2, 10 ns) put the 9 products and the adds of the tree into the post-adders of the 9 DSP48E1 and chained them through PCIN, so the written 3 + 3 + 3 tree became one chain. Its worst path ran through 8 DSPs in one clock: 12.7 ns, almost all of it DSP logic (2.4 ns out of the first DSP, then 1.7 ns per DSP), WNS −4.451 ns (*measured*, `export_v3_ts/timing/worst_setup_paths.rpt`). A register after each group ends every chain after 3 DSPs: about 5.5 ns by the same delays (*estimate*). The group sums are added in the fabric in the next stage ([pe_lane.vhd:85](../../vhdl/src/compute-engine/pe_lane.vhd#L85)). Cost: one clock per layer, none per term. |
| U13 | A layer without input or output? (2026-12-16) | **STATUS.error in every version, v1 included.** Such an *empty layer* has C, K, H or W = 0, or a kernel larger than the padded input (H + 2·PAD < FY, W + 2·PAD < FX). The stand-in refuses the same layers ([accel_sim.c:54](../../c/accel_sim.c#L54)). |

## 7. Starting point

Checked on 2026-12-15, code at `2f8d083`:

- **Baseline:** `tests/run_axi_regression.sh --quick` passes 119 of 119 runs on each board, about 12 minutes with both in parallel. The 4.1 stem takes 651,225 cycles (ZedBoard), the reference for task 6.
- **ROM images:** the regression needs `w_rom.mem`, `b_rom.mem` and `rom_map.txt` in `build/export`. `python/export.py` writes them ([software.md:79](../software.md#L79)); the folder on Olim's machine is older and has none. A fresh run of the script gave 76,432 weights and 336 biases, the sizes in `quant_pkg`, and the same layer weights as the old folder.
- **Never synthesized:** v2 and 4.1. Olim runs Vivado later, so 4.2 is built in simulation first. The first Vivado run has to answer two questions before any timing work on 4.2:
  - Do `input_buf` and `weight_rom` land in block RAM (64 + about 20 BRAM36)? Yosys 0.64 says yes for both, on both chips: 60 RAMB36 for `input_buf`, 18 RAMB36 and one RAMB18 for `weight_rom`. It also puts the 9 multipliers of `pe_lane` into 9 DSPs.
  - Does 4.1 meet 10 ns?
- **Other branches:** nothing to merge. `full-burst` holds the same commits.

## 8. Tasks

**Rules:**
- One commit per task. Before it, `tests/run_axi_regression.sh --quick` passes on both boards.
- New files go into `SRC` and `TBS` of that script in the same commit.
- Tasks 1 to 4 and 6 are independent. 5 needs 3 and 4. 7 needs 1, 2, 5 and 6.

| # | Build | Files | Done when |
|---|---|---|---|
| 1 | Word output. **Done 2026-12-15.** | `input_buf`, `tb_input_buf` | word reads match at `G_DATA_W` = 128, byte reads as before. The word is raw RAM data, defined only for an address inside the buffer |
| 2 | 9-byte read. **Done 2026-12-15.** | `weight_rom`, `tb_weight_rom`, `TAPS` in `camus_pkg` | every byte address of the image, the last kernel and reads past the end match the image |
| 3 | 9-tap lane. **Done 2026-12-15.** | new `pe_lane`, `tb_pe_lane` | random windows match a reference sum, with `ce` stalls, bubbles and the int8 extremes |
| 4 | Window loader. **Done 2026-12-15.** | new `window_gen`, `tb_window_gen` | windows match the layout formula, for the cases below; 16 clocks per window like `b1c1`, 9 like the stem |
| 5 | Core. **Done 2026-12-15.** | `addr_gen` (generic), new `conv_core_v3`, `tb_conv_core_v3` | bit-exact on the tiny and the golden layers with random stalls and late memory, no lockstep assert, no hang on the last result |
| 6 | Write FSM. **Done 2026-12-15.** | `conv_engine_v2`, `tb_conv_engine_axi` | all existing runs bit-exact; the 4.1 stem drops from 651,225 to 453,181 cycles (ZedBoard). Also fixed: a read error in the same clock as a clean write response was lost |
| 7 | Engine. **Done 2026-12-15.** | `conv_engine_v2`, `conv_accel_top`, both wrappers, the three engine testbenches | the runs below pass on both boards |
| 8 | Golden layers. **Done 2026-12-15.** | `run_axi_regression.sh` (`--golden-win`) | nine golden layers bit-exact on both boards, 5,306,477 cycles per frame (ZedBoard) and 5,287,666 (Ultra96) |
| 9 | Vivado and board. **In progress 2026-12-26:** v3 synthesized in Vivado, the netlist check passes with 96 RAMB36 (Yosys: about 78, [line 165](#L165)). The first routed build had WNS −4.451 ns at 10 ns; after the RTL change ([audit](#L211)) the second routed build meets 10 ns: WNS +0.431 ns, TNS 0, WHS +0.023 ns, DSP 20, RAMB36 96 (commit `cdfd7c6`, *measured*, [v3-build-and-board-ubuntu.md section 11](../v3-build-and-board-ubuntu.md#L346)). **Board, 2026-12-26, 100 MHz (*measured*):** `VERSION 2`, all nine golden layers bit-exact, 5,306,886 CYCLES for their sum (+409, 0.008 % over the simulation of [section 5](#L119)), `camus_accel` bit-exact on 200 frames, accuracy 0.9550, 175.6 ms per frame of which 53.1 ms accelerator ([v3-build-and-board-ubuntu.md section 10](../v3-build-and-board-ubuntu.md#L218)). Open: the rows for v2 and 4.1. | all three rows from one commit | DSP, BRAM and WNS at 10 ns; `accel_probe` passes, `accel_golden` and `camus_accel` bit-exact; CYCLES against [section 5](#5-expected-result) |
| 10 | Docs | [vhdl-modules.md](vhdl-modules.md), the [4.2 row](vhdl-accelerator-tasks.md#L94), the [glossary](../glossary.md), results table | "planned" is gone from all of them |

**Task 4, cases:** kernels 1×1, 3×3, 1×3 and 2×2; stride 1 and 2; padding; L = 1 and 16; C not a multiple of 16; a 1-clock memory, and one with random latency and random ready.

**Task 7, runs with `G_WIN`:**
- the tiny layers, read and write errors, ROM range errors;
- `G_XBUF_BYTES=64`: bit-exact through the DDR path;
- a 5×5 kernel (`tiny_f`), `in_lanes` = 4 (`tiny_g`) and `G_IN_OFF=3`: STATUS.error, no read, no write; `tiny_h`, a fill that ends in the middle of a word.

**Task 7, what the testbenches must learn:**
- **Cycle checks:** at least MACs / 9, not MACs.
- **x reads on the DDR path:** K · ceil(C/L) · (taps inside the input) words. On the ZedBoard each is a 2-beat read, which two checks rejected before ([tb_conv_engine_v1.vhd:399](../../vhdl/tests/integration/tb_conv_engine_v1.vhd#L399), [tb_conv_engine_axi.vhd:425](../../vhdl/tests/integration/tb_conv_engine_axi.vhd#L425)).
- **Write overlap (task 6):** `tb_conv_engine_v1` answers one write at a time, so it cannot show it. `tb_conv_engine_axi` uses the real master; it checks that more than one write was in flight (done).

**Rows in the results table:** v2, 4.1 (`G_XBUF`) and v3 (`G_XBUF` + `G_WIN`), all from one commit. The new write FSM is in each of them, so each row adds one thing.

**Audit after task 8 (2026-12-16):**
- **Fixed: v3 accepted a W_BASE in the last 8 bytes of the address range.** The 32-bit sum of the weight range check wrapped. `accel_probe` writes 0xFFFFFFFF ([accel_probe.c:179](../../c/accel_probe.c#L179)) and would have failed on the board. v2 and 4.1 were right.
- **Fixed:** the lockstep assert is hidden from synthesis, like the one in `axi_master_wr`.
- **Added to the regression:** W_BASE 0xFFFFFFFF, an input base at 8 bytes, an input that exactly fills the buffer, the block design wrapper, and `tb_layer_sequence`: different layers one after the other on one engine, refused and DDR layers in between. The other testbenches only repeat one layer.
- **Watch in task 9:** 4.1 has the longest path, ROM → byte select → multiplier, which has no input register: 6.9 ns in Yosys without wiring, v3 has 4.8 ns. If v2 or 4.1 miss 10 ns, run them at a lower clock.
- **Fixed, all versions: an empty layer (U13) ran without an end.** In the synthesized netlist of v1, 300,000 clocks with ideal memory: with C = 0 it only reads. With K, H or W = 0, or a kernel larger than the padded input, it writes past the output buffer, up to 284 KB in that time. On a board that can overwrite memory of Linux. Now the engine refuses the layer after one clock, without a read or a write. The check costs 28 to 86 cells in Yosys and does not touch the longest path.
- **Bitstreams built before this fix have the same code,** the v1 bitstreams on the boards too (not tried there). `camus_accel` never sends such a layer.

**Timing after the first routed build (2026-12-26):** WNS −4.451 ns, TNS −434.5 ns, 508 of 29,678 endpoints failing at 10 ns, hold met (+0.031 ns) (*measured*, export `export_v3_ts`). Two causes, both changed in the RTL:
- **The DSP chain of `pe_lane`** (WNS): see the revision of [U12](#L155). One more stage, 6 instead of 5 after the term.
- **High-fanout control nets** (the other paths, down to −1.8 ns). Vivado synthesis copies the registers that drive the address pins of the 64 BRAMs of `input_buf` (the read address `s_p` of `window_gen`, the write index `s_wr_idx` of `conv_engine_v2`), and with every copy also its control logic. So those control nets got hundreds of loads:
  - `o_done` of `layer_setup`, the start pulse of `loop_nest`, `addr_gen` and `window_gen`: 1,076 loads, 11 ns of wiring, −1.8 ns. Now a `max_fanout` of 64 on its register ([layer_setup.vhd:34](../../vhdl/src/compute-engine/layer_setup.vhd#L34)), which Vivado synthesis honours by copying the register; same behaviour.
  - Enable and clear of `s_wr_idx`: 544 loads each (64 copies of its bits 5 to 12, one per BRAM, plus the 32 bits), −1.5 and −0.6 ns. The fill state, `s_use_buf` and the read valid also fed one write-enable LUT per BRAM, 64 of the 150 to 203 loads of each (−1.45 to −0.68 ns). Now `input_buf` writes one clock later from plain registers, and the fill is done one clock later to match ([conv_engine_v2.vhd:310](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L310)). One clock more per layer with a fill, in 4.1 and v3.
  - The reset inverter, 718 loads, 8.45 ns, −0.28 ns: also a `max_fanout` of 64 ([conv_accel_top.vhd:109](../../vhdl/src/conv_accel_top.vhd#L109)). Vivado synthesis honours it on a signal driven by logic too and copies the driver, here the inverter; same behaviour. Whether the build really copies it shows in `timing/high_fanout_nets.rpt` (net `u_regs/SR[0]`). If not: a registered reset per block, one clock later than `aresetn`.
  - Not changed: two LUT nets of the `s_p` copies in `window_gen`, 593 and 589 loads, −0.34 and −0.10 ns (`u_setup/s_cfg_reg[fx][2]_1`, the compare of `fx`, and `u_setup/s_done_reg_7`, the enable of the copies). They are logic that synthesis makes, with no signal in the VHDL to put an attribute on. They are left to Vivado. A real fix is a register between `s_p` and the read address of `input_buf`, which costs one clock of read latency in `window_gen`.
- **Proven in Vivado (2026-12-26, second routed build, *measured*):** the synthesis log shows three chains of 3 DSPs in `pe_lane`, the group sum in the P register of the last one, and the routed design meets 10 ns: WNS +0.431 ns, TNS 0, WHS +0.023 ns, with the implementation strategy `Performance_ExplorePostRoutePhysOpt` for the two LUT nets above. The worst paths now: the input-size sum of `G_XBUF` into the fill state of `conv_engine_v2` (+0.431 ns, 14 levels) and `x_org` of `layer_setup` into the `s_p` copies of `window_gen` (+0.438 ns, mostly wiring). Details and the rebuild: [v3-build-and-board-ubuntu.md section 11](../v3-build-and-board-ubuntu.md#L346).

## 9. What carries into 4.3

- `pe_array` is 16 `pe_lane`s on the same `window_gen` output.
- **The 9-byte reader of U3 does not carry over.** 16 byte rotations would cost about 5 k LUTs (*estimate*). 4.3 needs a new image layout with one bank per lane anyway ([weights-in-bram.md:310](weights-in-bram.md#L310)).
- Writes become one 64 B burst per output pixel ([I7](input-buffers.md#L363)). The loop order is decided there ([spec open point 3](architecture-spec.md#L113)).
