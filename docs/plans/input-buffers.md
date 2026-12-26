# Input buffers (task 4.1, Olim's part)

Status 2026-12-14:
- **Decided:** option A (the whole input map in BRAM), a 256 KB cache, and the DDR fallback for layers that don't fit. On the output side, 4.2 brings 8 writes in flight ([U9](window-unroll.md#L152)) and 4.3 brings bursts ([I7](#9-decisions)).
- **Built in simulation:** tasks 1 to 3 ([section 12](#12-result-of-tasks-1-to-3-simulation)). Not synthesized, not run on a board.

Owner: Olim. Roman's weight part of [task 4.1](vhdl-accelerator-tasks.md#L93) is in [weights-in-bram.md](weights-in-bram.md).

**Basis of the estimates:**
- The Ultra96 v1 run of 2026-12-09, at about 100 MHz: 4,702,241,997 clocks per frame ([ultra96-naive-and-v1.md:211](../checklists/ultra96-naive-and-v1.md#L211)).
- The model clocks = R × reads + 2 × MACs ([full-burst-plan.md:19](../full-burst-plan.md#L19), where R = 23 is the ZedBoard simulation), with 73.4 M reads per frame. On the Ultra96 this gives R ≈ 63 clocks per DDR round trip.
- No number in this file is measured unless it says so.

## 1. Current state of 4.1 after Roman's part

**In the code:**

| Part | Where | Commit |
|---|---|---|
| ROM images `w_rom.mem`, `b_rom.mem`, `rom_map.txt` | `python/export.py` | `fc803ae` |
| `weight_rom`: byte-wide weight ROM and int32 bias ROM, loaded from the `.mem` files at synthesis | [weight_rom.vhd](../../vhdl/src/compute-engine/weight_rom.vhd) | `57788ab`; `834a92f` changed the init loops for Vivado's limit of 65,536 loop iterations |
| `conv_engine_v2`: v1 without the weight and bias reads | [conv_engine_v2.vhd](../../vhdl/src/compute-engine/conv_engine_v2.vhd) | `735f6e8` |
| VERSION register (0x44); `G_ENGINE` on the top level; both wrappers set to `G_ENGINE => 2` | `axi_lite_regs`, `conv_accel_top`, `conv_accel_bd*.vhd` | `eb5bf98` |
| ROM sizes `W_ROM_BYTES`, `B_ROM_WORDS` | [quant_pkg.vhd](../../vhdl/src/quant_pkg.vhd) | `274610c` |
| C driver, stand-in (`--sim-rom`), programs that read VERSION and `rom_map.txt` | `c/` | `5d51ef7` |

**Not done yet:**
- [Task 7 of Roman's plan](weights-in-bram.md#L279), synthesis and board run. v2 has not run on a board (confirmed 2026-12-13), and no synthesis result is written down.
- The status in [weights-in-bram.md:5](weights-in-bram.md#L5), its [Result section](weights-in-bram.md#L315) and the [4.1 row](vhdl-accelerator-tasks.md#L93) was out of date. All three say "built in simulation" since 2026-12-15.
- The v2 testbenches have since run with ROM images rebuilt from the per-layer `.mem` files, because `build/export` on this machine has none ([section 12](#12-result-of-tasks-1-to-3-simulation)).

**The x side of v2, which is Olim's part:**
- **x reads:** each x is a 1-beat DDR read with one read in flight (`len = 0`, [conv_engine_v2.vhd:353](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L353)). The core waits in `R_X_CMD` and `R_X_RSP` ([L392-416](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L392-L416)) and gets `i_ce` only in `R_GO` ([L343-345](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L343-L345)). That is 35,766,544 x reads per frame ([full-burst-plan.md:155](../full-burst-plan.md#L155)).
- **Writes** (until 2026-12-15, changed by [task 6 of 4.2](window-unroll.md#L183)): also 1 beat with one in flight (`len = 0`, [L360](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L360)); the state `W_RSP` waited for B.
- **Loop order:** k → oy → ox → c → fy → fx ([addr_gen.vhd:85](../../vhdl/src/compute-engine/addr_gen.vhd#L85), [loop_nest.vhd:18](../../vhdl/src/compute-engine/loop_nest.vhd#L18)). k is the outermost loop, so the whole input map is read once for every output channel.
- **Expected v2 on the Ultra96:** 35.8 M x terms × 65 clocks + 1.6 M padding terms ≈ 2.33 G clocks, about 23 s per frame.
- **Lower limit once every x is on chip:** 37.4 M terms at one per clock ≈ 0.37 s per frame. That is still 11× over the 33 ms deadline. 4.1 removes the wait for DDR; meeting the deadline needs 4.2 and 4.3.

## 2. What the plans assumed for Olim's part

| Source | Assumption |
|---|---|
| [vhdl-accelerator-tasks.md:93](vhdl-accelerator-tasks.md#L93) | "input line buffers (Olim), so fewer DDR accesses" |
| [vhdl-modules.md:453](vhdl-modules.md#L453) | `line_buffer`: FY rows of all channel blocks in BRAM. Written from the AXI read stream, read as the FY rows of one column (3 × 16 channels). Capacity C × W × FY, 2,688 B for this network ([L470](vhdl-modules.md#L470)) |
| [architecture-spec.md](architecture-spec.md), L77 up to commit `f2a2add` | The line buffers feed a 3×3 window register. Since 2026-12-14 the spec says instead that they are not built ([L79](architecture-spec.md#L79)) |
| [vhdl-modules.md:558](vhdl-modules.md#L558), [L576](vhdl-modules.md#L576) | A new `layer_sequencer` drives them with the loop order `oy, ox, kblk, c`, so each input pixel is read once ([spec open point 3](architecture-spec.md#L113)) |
| [axi-ddr-master.md:297](axi-ddr-master.md#L297), [axi-interfaces.md:58](axi-interfaces.md#L58), [vhdl-modules.md:220](vhdl-modules.md#L220) | The fill uses read stream 2 with multi-beat commands; bursts arrive with 4.1 |
| [weights-in-bram.md:304](weights-in-bram.md#L304), [L309](weights-in-bram.md#L309) | The line buffers remove the remaining x reads and replace the `R_X_*` path of `conv_engine_v2`. The weight side touches only the w and b ports and the error flag |
| [perf_model.py:39](../../tools/perf_model.py#L39) | v2 = weights + line buffers: 37.4 M cycles, 20 BRAM36 |

**The gap.**
- The line buffer was planned for the target design: `layer_sequencer`, with the pixel loops outside k.
- The code went another way. `conv_engine_v2` keeps `conv_core_v1` and its loop order with k outermost.
- The core's x address is a DDR byte address, and with k outermost every input row is needed K times.
- So a buffer of FY rows fits neither without changes (options B and C).

**Where `weight_rom` and the input buffer meet.**
- Not in `weight_rom` itself, but in the read-port contract of `conv_core_v1` ([conv_core_v1.vhd:6-8](../../vhdl/src/compute-engine/conv_core_v1.vhd#L6-L8)): the core shows an address, `i_ce = 1` samples it, and the data arrives the next clock and holds while `i_ce = 0`.
- `weight_rom` serves w and b that way.
- The input buffer has to serve x the same way. Then `s_ce` no longer waits for `R_X_*`.

**What a buffer does for bursts.** It separates the order of DDR reads from the order of computation:
- On the DDR side it reads whole contiguous runs as long bursts. In the blocked layout one row of one channel block is W × 16 B: 896 B, or 56 beats on the Ultra96.
- On the compute side the core reads one byte per clock from BRAM.
- Without a buffer, consecutive x addresses jump (+16 B per fx step, +W·16 B per fy step, +1 per c step inside a block), and each one is needed for a single term. So every read is a 1-beat round trip.

## 3. Bursts: today and at the maximum

The master offers:
- up to 256 beats per command, split into 16-beat bursts ([axi_pkg.vhd:17](../../vhdl/src/axi_pkg.vhd#L17));
- 8 bursts in flight;
- a burst goes out only if the stream's 64-beat response FIFO has room for all its beats ([axi_master_rd.vhd:14](../../vhdl/src/interface/axi_master_rd.vhd#L14), [L165](../../vhdl/src/interface/axi_master_rd.vhd#L165)).

| | Today | At the maximum | Limit | Effect on the frame |
|---|---|---|---|---|
| Input fill (A) | 1 beat per round trip | 256-beat commands back to back, 1 beat per clock (the port limit) | 64 beats in flight against about 60 clocks of latency on the Ultra96 is barely enough; raise `G_RD_FIFO_BEATS` to 128 | fill = 19 k clocks per frame, 0.05 % |
| Writes | 1 beat, 4 of 16 B used, waits for B | full 256-beat bursts, once the results come out in address order | with k outermost, consecutive results are 64 B apart (`out_px`, [layer_setup.vhd:99](../../vhdl/src/compute-engine/layer_setup.vhd#L99)) | [section 7](#7-output-side) |
| `AXI_MAX_BURST` on the Ultra96 | 16 | 256 (the HP port is AXI4) | – | fewer address handshakes, no extra throughput once the port is saturated |

## 4. Options for the input side

### A. Whole input map in BRAM (chosen, I4)

**Expected result:**
- Every x comes from BRAM, so the core runs one term per clock.
- The input is read from DDR once per layer: 0.30 MB per frame, which takes about 19 k clocks on the Ultra96 (18.8 k beats of 16 B).
- Frame: about 37.4 M clocks, 0.37 s.

**What changes:**
- New `input_buf.vhd`, a simple dual-port RAM of `G_XBUF_BYTES`:
  - the fill writes one beat at a time;
  - the core reads one byte (beat word plus a registered byte select), with the same read contract as `weight_rom`;
  - an address outside the buffer reads 0. The address is compared before `to_integer`, so the simulation does not abort.
- `conv_engine_v2` with `G_XBUF = true`:
  - a fill FSM sends read commands of up to 256 beats from `in_base`, for ceil(C/L)·L·H·W bytes;
  - `in_base` must be beat-aligned, otherwise the layer takes the DDR fallback;
  - the core starts at `i_start`, so its setup overlaps the fill, and gets `s_ce = s_fifo_ok` once the fill is done.
- The core gets a copy of `i_cfg` with `in_base = 0`, so `addr_gen` already produces buffer offsets.
  - The core never uses the x of a padding term ([conv_core_v1.vhd:28](../../vhdl/src/compute-engine/conv_core_v1.vhd#L28)), so its address does not matter.
  - Top and left padding addresses wrap to high values and read 0. Right and bottom padding addresses can fall inside the buffer and read bytes of the next row or channel block.
- A layer too big for the buffer runs with v2's per-term DDR reads ([I6](#9-decisions)).
- `G_RD_FIFO_BEATS` goes to 128 in `conv_accel_top`.
- Unchanged: `loop_nest`, `addr_gen`, `layer_setup`, `conv_core_v1`, the register map and the driver.

**Pros:**
- Least RTL of the three, and the tested address path stays as it is.
- Reads the input only once.
- Works with any loop order, so it does not block 4.2/4.3. It is also the input half of [4.8](vhdl-accelerator-tasks.md#L101).

**Cons:**
- Uses 64 BRAM36 at 256 KB.
- A layer's input must fit in the buffer to run at one term per clock.
- It is not the "line buffer" the plan and spec describe; the report has to say why.

### B. Line buffer with the loop order oy → k → ox → c → fy → fx

**Expected result:**
- The buffered rows are shared by all k, so each input row is read once: 0.30 MB per frame.
- Loading `stride` rows at the start of each output row stalls about 35 k clocks per frame in total (294 output rows).
- Frame: about 37.4 M clocks, 0.37 s, the same as A.

**What changes:**
- `loop_nest`: swap the oy and k loop levels.
- `addr_gen`:
  - a new x pointer into the line buffer that wraps over 4 rows (channel block, iy mod 4, ix, lane);
  - new step rules for the weight, bias and output pointers;
  - new constants in `layer_setup`.
- `conv_core_v1`: a new output flag, "an output row starts here", so the engine can stall the core.
- New `line_buffer.vhd`: 4 rows × C × W, 3.6 KB for this network.
- A row-fill FSM in the engine: for each output row it loads `stride` rows of every channel block while the core is held.
- v1 and v2 use the same `loop_nest` and `addr_gen`. So either those modules get generics, or they are copied, or v1 and v2 change too.

**Pros:**
- Uses 1–2 BRAM36.
- Matches the plan and spec wording.
- Map height is unlimited (the limit is 4·C·W bytes).
- Puts the pixel loops outside k, as [spec open point 3](architecture-spec.md#L113) and [vhdl-modules.md:576](vhdl-modules.md#L576) want.

**Cons:**
- Rewrites three tested modules and their testbenches for no speed gain over A.
- The handshake between the row fill and the core is a new place for bugs.
- Most work of the three.

### C. Line buffer, loop order unchanged

**Expected result:**
- The rows are refilled for every k, so DDR input traffic is 8.2 MB per frame, 27× A.
- The fill blocks the core on every (k, oy): 1.0 M clocks per frame (2.7 %). Per layer that is up to 27 % on b2sc and b3sc, and 15 % on the stem.
- Frame: about 38.4 M clocks, 0.38 s. Fetching rows ahead would hide the stall, at the cost of more logic.

**What changes:**
- `addr_gen`: a second x pointer into the line buffer, with row wrap.
- `conv_core_v1`: outputs for that pointer, plus a "new row or new k" flag.
- New `line_buffer.vhd` and a row-fill FSM, triggered at every oy and k step.
- `loop_nest` stays unchanged.

**Pros:**
- No loop-order change.
- Uses 1–2 BRAM36.
- Keeps the "line buffer" wording, and map height is unlimited.

**Cons:**
- Reads the input K times, so the reported energy per frame goes up.
- Still changes `addr_gen` and the core.
- Slowest of the three.
- Does not fit the pixel-outer order planned for 4.2/4.3, so it would be redone there.

### Side by side

| | v2 (est.) | A | B | C |
|---|---|---|---|---|
| DDR input per frame | 35.8 M single-beat reads | 0.30 MB | 0.30 MB | 8.2 MB |
| Clocks per frame | 2.33 G | 37.4 M | 37.4 M | 38.4 M |
| s per frame at 100 MHz | 23 | 0.37 | 0.37 | 0.38 |
| BRAM36 for the input | 0 | 64 (256 KB) | 1–2 | 1–2 |
| Modules changed | – | engine, new RAM | `loop_nest`, `addr_gen`, `layer_setup`, core, engine, new RAM | `addr_gen`, core, engine, new RAM |

## 5. A compared with `weight_rom`

| | `weight_rom` | `input_buf` (A) |
|---|---|---|
| Kind | ROM | RAM |
| Contents | fixed at synthesis (`w_rom.mem`, `b_rom.mem`) | rewritten from DDR for every layer |
| Write port | none | one, a full beat wide (64/128 bit), from the fill FSM |
| Read port | 8 bit (weight), 32 bit (bias) | 8 bit now (beat word + byte select); a full beat for 4.2/4.3 |
| Size | 77,776 B, set by the model | `G_XBUF_BYTES` = 256 KB ([I5](#9-decisions)) |
| Control | none, always valid | fill FSM; the core is held until the fill ends |
| Read timing | enable samples the address, data comes the next clock, held while enable is 0 | same |
| Out of range | reads 0; `conv_engine_v2` sets the error flag ([L553-555](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L553-L555)) | reads 0 (top and left padding addresses wrap there); a layer that is too big runs with the DDR fallback ([I6](#9-decisions)) |

**What is new in A.** As an idea, nothing: A is `weight_rom`'s approach applied to x. The whole tensor sits on chip and `addr_gen` addresses it as an offset from a base. Only these parts are new:
- a write port;
- a fill FSM that uses the bursts at their maximum;
- the core's copy of the config with `in_base = 0`;
- the size check.

**Why it is the better choice for 4.1:**
- It fits the code as built, with k outermost and the read-port contract of `conv_core_v1`.
- It is as fast as B, and it reads the input once where C reads it K times.
- It costs 64 BRAM36 and puts an upper limit on the layer's input size.

**A builds on Roman's v2; it is an addition, not a fork.**
- **Same engine:** A is the `G_XBUF = true` branch of `conv_engine_v2` ([I1](#9-decisions)). With `G_XBUF = false` the engine is Roman's v2, unchanged.
- **`weight_rom` is untouched:** the same instance keeps serving w and b ([conv_engine_v2.vhd:250-255](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L250-L255)).
- **`input_buf` is a new entity next to it, not a copy of its code:** it is a RAM with a write port and no loading from files.
- **Same enable:** both memories take the core's addresses with the same `s_ce`, so x, w and b of a term arrive in the same clock.
- **What A takes from `weight_rom`:** the idea (the whole tensor on chip, addressed by `addr_gen` as an offset) and the read contract.
- **What A replaces:** only the `R_X_*` path of v2, which stays for `G_XBUF = false` and for the DDR fallback ([I6](#9-decisions)).

**Size of the change.** Both columns are counted from the commits: Roman's from his, A's from `5042fb4`.

| | `weight_rom` (Roman) | A |
|---|---|---|
| New RTL | `weight_rom` 130 lines, ROM sizes in `quant_pkg` | `input_buf` 111 lines (no file init) |
| Engine | `conv_engine_v2` = copy of v1, 114 lines differ (read states removed, ROM instance, error check) | `conv_engine_v2` +139 / −11 (sizing, fill FSM, fallback mux) |
| Tests | `rom_image_pkg` 128, `tb_weight_rom` 208, `tb_conv_engine_v1` +184 | `tb_input_buf` 354; `tb_conv_engine_v1` +61, `tb_conv_engine_axi` +28, `tb_conv_accel_top` +41; `run_axi_regression.sh` +54 |
| Top level, registers | `G_ENGINE` + 4 ROM generics, VERSION register | 3 generics: `G_XBUF` and `G_XBUF_BYTES` passed through, `G_RD_FIFO_BEATS` = 128; no register change |
| Python | `export.py` +22 | none |
| C | 12 files, +289 | none: `in_base` stays a DDR address |

Summary:
- The RTL is about as large as `weight_rom`'s (111 lines against 130), and nothing changes outside the RTL and its tests.
- The engine change is larger than Roman's, because he only removed read states and A adds a fill FSM.
- The tests are larger too: `tb_input_buf` alone has 354 lines, against 208 for `tb_weight_rom`.

## 6. Cache size (256 KB, I5)

The cache holds one layer's whole input map: ceil(C/L)·L·H·W bytes. Largest layer input per model, int8:

| Model | Largest input | 64 KB | 128 KB | 256 KB (chosen) |
|---|---|---|---|---|
| ResNet-8 (this project) | 16×56×56 = 49 KB | ✓ | ✓ | ✓ |
| ResNet-20, CIFAR, 32×32 | 16×32×32 = 16 KB | ✓ | ✓ | ✓ |
| ResNet-18, 224×224 | 64×56×56 = 196 KB | ✗ | ✗ | ✓ |
| VGG-16, 224×224 | 64×224×224 = 3.1 MB | ✗ | ✗ | ✗ |
| BRAM36 used | | 16 | 32 | 64 |

- 256 KB covers every layer input of ResNet-8, ResNet-20 and ResNet-18.
  - ResNet-18's first layer, 3×224×224, is the one exception to the table above. It fits only as plain planes, with `in_lanes = 1` (147 KB, [camus_pkg.vhd:33](../../vhdl/src/camus_pkg.vhd#L33)).
  - In the 16-lane layout that layer needs 784 KB and runs with the DDR fallback.
- With the ROM's 20 BRAM36 the total is 84 BRAM36: it fits the ZedBoard (140) and the Ultra96 (216).
- Only the layer shapes of the other models matter here. Their weights do not fit the 76 KB ROM ([W3](weights-in-bram.md#L21)), so they cannot run end to end.

**A layer whose input doesn't fit** runs with v2's per-term DDR reads ([I6](#9-decisions)): about 65 clocks per MAC on the Ultra96 instead of about 1. The alternatives considered:

| | Behaviour | Curve | Cost |
|---|---|---|---|
| Error | STATUS.error, no result | ends at the cache size | none |
| DDR fallback (chosen) | v2's per-term x reads | step from about 1 to about 65 clocks per MAC | keep the `R_X_*` path, plus one mux |
| Row-band tiling | load bands of rows plus halo; run all k per band | smooth, only the halo rows are read twice | separate top and bottom padding and an output row stride in the config; `addr_gen` and `layer_setup` change (as much work as B) |

## 7. Output side

**Write bursts are built together with 4.3** ([I7](#9-decisions)). Until then the writes stay single beats:
- one in flight up to 2026-12-15;
- 8 in flight since then, with the 4.2 engine change ([U9](window-unroll.md#L152)). It applies to every build of `conv_engine_v2`, so 4.1 gains from it too.

**Which step brings write bursts.** A burst needs consecutive results at consecutive addresses. In the output layout `[K/16][OH][OW][16]` int32, result (k, oy, ox) is at byte ((k/16 · OH + oy) · OW + ox) · 64 + (k mod 16) · 4.
- **4.1 and 4.2:** one output channel at a time (k outermost). Consecutive results are 64 B apart: k = 0 writes bytes 0, 64, 128, ..., and bytes 4 to 63 of each pixel come in the 15 later passes.
  - 4.2 runs fy and fx in parallel, so this order does not change and there are still no bursts.
  - An output element then takes C clocks instead of C · 9, so writes come 9× more often per clock of compute.
- **4.3:** the 16 lanes finish the 16 channels of a pixel together, which is 64 B at consecutive addresses: one burst of 4 beats on the Ultra96, 8 on the ZedBoard.
  - With kblk outermost (kblk → oy → ox → c), consecutive pixels are also contiguous. The layer's output is then one stream, and a 4 KB staging FIFO turns it into 256-beat bursts.
  - With pixels outermost (oy → ox → kblk → c), the stream changes region every 64 B when K > 16, so bursts stay at 64 B.
- **Before 4.3:** the only way to get bursts is O2 below, which is 4.3's loop order with the lanes run one after another.

**Frame time per step and write path** (Ultra96, 100 MHz, *estimate*: a write costs a read round trip of 63 clocks, so 8 writes in flight give about 8 clocks per write):

| Step | Compute | Writes as now: 1 single beat in flight | 8 single beats in flight | 64 B bursts (one pixel), 8 in flight | 256-beat stream |
|---|---|---|---|---|---|
| 4.1, 1 MAC | 37.4 M | 41.7 M, 0.42 s | 37.4 M, 0.37 s | no burst possible (order) | only with O2 |
| 4.2, 9 MACs | 4.87 M | 16.6 M, 166 ms | 5.2 M, 52 ms | no burst possible (order) | only with O2 |
| 4.3, 144 MACs | 0.30 M | 16.6 M, 166 ms | 2.1 M, 21 ms | 0.33 M, 3.3 ms | 0.31 M, 3.1 ms |

- **4.2** needs several writes in flight, not bursts. Single beats, 8 in flight, take it from 166 ms to 52 ms. They are part of the 4.2 plan ([U9](window-unroll.md#L152)).
- **4.3** needs bursts. Bursts of one pixel take it to 3.3 ms; the 256-beat stream gains another 0.2 ms.
- **The stem** stays write-bound in 4.3 (12.5 k beats against 3.1 k compute cycles) until Fusion ([4.6](vhdl-accelerator-tasks.md#L98)) makes the output int8.

The analysis below was written before this; it is kept for the choice among O1 to O3.

**The problem.** With k outermost, a pass over all pixels writes one output channel. Consecutive results land 64 B apart (one lane of each pixel). A pixel's 64 B are complete only after 16 passes. So with today's loop order, no two consecutive writes are contiguous.

**Options:**
- **O1, output buffer of one k-block.**
  - Holds the results of 16 output channels, L·OH·OW·4 B (196 KB for the stem and block 1).
  - When the block is complete, the core stops and the block is drained to DDR in 256-beat bursts.
- **O2, the 4.3 loop order now, plus a small staging FIFO.**
  - Loop order kblk → oy → ox → lane → c → fy → fx, where k = kblk·16 + lane.
  - The 16 lanes of a pixel are computed one after another, so the results come out in address order: +4 B each. The whole layer output is one sequential stream from `out_base`, as long as K is a multiple of `out_lanes`.
  - A 4 KB FIFO packs the results into beats and the beats into 256-beat bursts.
- **O3, single-beat writes with 8 in flight.** No bursts. 4.2 takes this path ([U9](window-unroll.md#L152)).

**Expected result** (Ultra96, 100 MHz, 4.1 at 37.4 M compute clocks per frame):

| | O3 | O1 | O2 |
|---|---|---|---|
| Extra clocks per frame | ≈ 0 (writes overlap compute) | +68 k (+0.18 %): the core waits for each drain | ≈ 0 (the stream overlaps compute) |
| Write beats per frame | 263 k (4 of 16 B used) | 65.9 k | 65.9 k |
| Write bursts per frame | 263 k | 4.1 k at 16 beats, 258 at 256 | 4.1 k at 16 beats, 258 at 256 |
| BRAM36 | 0 | 64 at 256 KB; with the input buffer and ROM 148, more than the ZedBoard's 140 | 1 |
| RTL changed | write FSM | engine, new RAM | `loop_nest`, `addr_gen`, `layer_setup` (with a generic, so v1 and v2 keep their order), engine, FIFO |
| In 4.3 | write path redone | not needed with kblk outermost (writes are already sequential); with pixels outermost a whole-map buffer is needed instead | kept: 4.3 runs the lane loop in parallel and writes 64 B per pixel into the same stream |

**What 4.3 looks like with O2** (16 lanes × 9 taps; 304 k compute cycles per frame, [spec 6.3](architecture-spec.md#L90)):
- The writes overlap compute on every layer except the stem.
- The stem has C = 1, so a pixel's 64 B are ready every cycle against 16 B per beat. It is write-bound: 12.5 k beats against 3.1 k compute cycles.
- Frame: about 314 k cycles, 3.1 ms at 100 MHz. This is the perf model's v4 figure ([performance-model.md:40](performance-model.md#L40)).
- The stem stays write-bound until Fusion ([4.6](vhdl-accelerator-tasks.md#L98)) makes the output int8.

**Assessment:**
- **O1 is not ready for 4.3 under either loop order.** With kblk outermost the writes are already sequential, so the buffer has no job. With pixels outermost the k-block shape doesn't fit, and a whole-map buffer is needed instead.
- **O2 gives the same 4.1 speed as O3 and 4× fewer write beats.** It also builds 4.3's loop order and write path now, and tests them at one MAC per clock against the golden vectors, before the PE array exists.
- **O2's cost is a change to the tested address path,** the part that A kept unchanged on the input side. Here the change is not wasted: 4.3 needs it.
- **Recommendation: O2.**

## 8. Sweep across layer sizes

The cache size has to be shown across layer sizes, not only on this network.
- "Matrix size" here means layer shape. In matrix terms, M = OH·OW, N = K, and the inner dimension is C·FY·FX.
- The cache holds the input side: C·H·W bytes.

**Expected result, stated before measuring:**
- When the layer fits, clocks per MAC ≈ 1 + fill share, where fill share = stride² / (beat bytes · K · FY · FX).
- On the Ultra96 (16 B beats) the fill share is 0.04 % for K = 16, 3×3, stride 1, and 25 % for K = 1, 1×1, stride 2.
- When the layer is too big, with the fallback: about 65 clocks per MAC, as in v2.

| Sweep | Fixed | Varied | Leaves the 256 KB cache at |
|---|---|---|---|
| S1 map size | C = 64, K = 16, 3×3, stride 1, pad 1 | H = W: 16, 32, 48, 56, 64, 72, 80 | between 64 (exactly 256 KB) and 72 |
| S2 channels | H = W = 32, K = 16, 3×3, stride 1, pad 1 | C: 16, 64, 128, 192, 256, 320, 384, 512 | between 256 (exactly 256 KB) and 320 |
| S3 fill share | C = 16, H = W = 56 (fits) | K: 1, 4, 16, 64; kernel 1×1 and 3×3; stride 1 and 2 | – |
| Reference | – | the 9 ResNet-8 layers | – |

**Measured at each point:**
- CYCLES on the board, giving clocks per MAC;
- bit-exact or not against the C reference;
- computed from the shape: DDR bytes read and written;
- each point runs on two bitstreams: v2 (`G_XBUF = false`) and 4.1. Both read VERSION 2, because VERSION says where the weights are, not which engine runs ([U8](window-unroll.md#L151), [conv_accel_top.vhd:132](../../vhdl/src/conv_accel_top.vhd#L132)). So the CSV gets the bitstream name from the command line, not from the hardware;
- the model curve from `tools/perf_model.py` is plotted next to the measured points, once the model is extended (task 6).

**Limits:**
- Weights come from the ROM image ([W3](weights-in-bram.md#L21)), so K·C·FY·FX ≤ 76,432 B. The largest grid point, S2 at C = 512, needs 73,728 B.
- The Ultra96 DMA range is 1 MB ([ultra96-naive-and-v1.md:93](../checklists/ultra96-naive-and-v1.md#L93)), so input + output ≤ 1 MB. The largest point, S1 at H = W = 80, needs 0.78 MB.
- The slowest point (S2 at C = 512 on the fallback, 75.5 M MACs) takes about 49 s at 100 MHz.

**Tools:**
- new `c/accel_sweep.c`: reads a list of shapes, makes a random int8 input, uses ROM offset 0 for the weights, checks against the stand-in's reference conv, writes CSV. It takes the bitstream name as an argument and writes it into every row;
- `tools/perf_model.py`, extended:
  - today it knows only the nine ResNet-8 layers and models v2 as line buffers with 20 BRAM36 ([perf_model.py:39](../../tools/perf_model.py#L39));
  - it needs a list of shapes, the cache size `G_XBUF_BYTES`, the step to the fallback, and the 64 BRAM36 of the input buffer;
- `tools/plot_sweep.py` for the plots.

## 9. Decisions

| # | Question | Decision |
|---|---|---|
| I1 | Where does the input buffer go in the RTL? (2026-12-13) | A generic `G_XBUF : boolean` on `conv_engine_v2`: false is Roman's weights-only v2, true is the full 4.1. Both can be measured as separate rows. |
| I2 | Is the write side in this plan? (2026-12-13) | Replaced by I7. |
| I3 | Has v2 run on a board? (2026-12-13) | No. The weights-only data point comes from the `G_XBUF = false` build. |
| I4 | A, B or C? (2026-12-14) | **A**, the whole input map in BRAM ([section 4](#a-whole-input-map-in-bram-chosen-i4)). |
| I5 | Cache size? (2026-12-14) | **256 KB**, `G_XBUF_BYTES = 262144`, 64 BRAM36. Covers every layer input of ResNet-8, ResNet-20 and ResNet-18; ResNet-18's first layer fits only with `in_lanes = 1` ([section 6](#6-cache-size-256-kb-i5)). |
| I6 | A layer whose input does not fit? (2026-12-14) | **DDR fallback:** the layer runs with v2's per-term x reads. A misaligned `in_base` takes the same path. v3 handles both cases differently ([U2](window-unroll.md#L145)). |
| I7 | Output side, O1 to O3? (2026-12-14) | **Built together with 4.3.** First decided "after 4.3" and revised the same day: with 4.3's compute of 0.30 M clocks per frame, today's writes would cost about 16.6 M clocks, so 4.3 is not complete without the write path ([section 7](#7-output-side)). Until then the writes stay single beats: one in flight as in v2, and 8 in flight from 4.2 ([U9](window-unroll.md#L152)). |

## 10. Open questions

None. The write side changes with 4.2 ([U9](window-unroll.md#L152)) and 4.3 ([I7](#9-decisions)).

## 11. Tasks

1. **Done (simulation).** `input_buf.vhd` and `tb_input_buf`: beat-wide write, byte read, out-of-range addresses read 0, contents held while the enable is 0.
2. **Done (simulation).** `conv_engine_v2`:
   - generics `G_XBUF` and `G_XBUF_BYTES`;
   - fill FSM, the core's config copy with `in_base = 0`;
   - size and alignment check, and the DDR fallback (I6);
   - `G_RD_FIFO_BEATS` = 128 in `conv_accel_top`.
3. **Done (simulation).** `tb_conv_engine_v1`, `tb_conv_engine_axi` and `tb_conv_accel_top` with `G_XBUF`, plus the regression script. At about one clock per MAC, simulating all golden layers becomes practical.
4. Output side: 8 writes in flight with 4.2 ([U9](window-unroll.md#L152)), bursts with 4.3 ([I7](#9-decisions)). The frame times per write path are in [section 7](#7-output-side).
5. Synthesis: BRAM count, WNS at 10 ns. Board: `G_XBUF = false` and `true`, `accel_golden` on all nine layers, `camus_accel` bit-exact, CYCLES per layer. Both bitstreams read VERSION 2, so every result names its bitstream. Build both from the same commit, because the write change of 4.2 ([U9](window-unroll.md#L152)) applies to both.
6. Sweep ([section 8](#8-sweep-across-layer-sizes)) on both bitstreams. First:
   - extend `tools/perf_model.py` for the sweep shapes, the cache size and the fallback;
   - write `c/accel_sweep.c`, with the bitstream name as an argument.
7. Update [vhdl-modules.md](vhdl-modules.md), the [4.1 row](vhdl-accelerator-tasks.md#L93) and the [glossary](../glossary.md).

## 12. Result of tasks 1 to 3 (simulation)

Status 2026-12-14: built and passing in GHDL; not synthesized, not run on a board.

**Files:**
- New: [input_buf.vhd](../../vhdl/src/compute-engine/input_buf.vhd), [tb_input_buf.vhd](../../vhdl/tests/unit/compute-engine/tb_input_buf.vhd).
- Changed:
  - [conv_engine_v2.vhd](../../vhdl/src/compute-engine/conv_engine_v2.vhd): `G_XBUF`, `G_XBUF_BYTES`, sizing, fill, DDR fallback;
  - [conv_accel_top.vhd](../../vhdl/src/conv_accel_top.vhd): the two generics passed through, `G_RD_FIFO_BEATS = 128`;
  - the testbenches `tb_conv_engine_v1`, `tb_conv_engine_axi` and `tb_conv_accel_top`, and [run_axi_regression.sh](../../vhdl/tests/run_axi_regression.sh).
- The block design wrappers were not changed by this task and built Roman's v2 (`G_XBUF = false`) until 2026-12-15; since then they build v3. One thing differed from his commit:
  - `G_RD_FIFO_BEATS` now defaults to 128 for every build, v1 included; it was 64.
  - Single-beat reads run the same, but synthesis results of task 5 are not directly comparable with a build from before `5042fb4`.

**Differences from the plan above:**
- **Read stream:** the fill uses the engine's only read stream ([conv_accel_top.vhd:189](../../vhdl/src/conv_accel_top.vhd#L189), `G_N_RD => 1`), not a second stream as the plans assumed ([section 2](#2-what-the-plans-assumed-for-olims-part)). One layer runs either the fill or the fallback's x reads, never both, so one stream is enough.
- **Fill length:** the core start waits about 5 + ceil(C / in_lanes) clocks while the engine sizes the input. The fill length comes from that sizing, not from a register.
- **Write stage (2026-12-26, for the timing of the v3 build):** `input_buf` writes each word one clock after its beat, from registers, and the fill is done one clock after its last beat ([conv_engine_v2.vhd:310](../../vhdl/src/compute-engine/conv_engine_v2.vhd#L310), [window-unroll.md:215](window-unroll.md#L215)). One clock more per layer with a fill, in 4.1 and v3; the cycle numbers below are from before it.

**Regression** (`tests/run_axi_regression.sh --quick --golden --golden-xbuf`):

| | ZedBoard (64 bit) | Ultra96 (128 bit) |
|---|---|---|
| Baseline: the tree before this change, with the stack fix below | 83 of 83 | not run |
| With this change: all earlier runs, plus `tb_input_buf`, the engine with `G_XBUF`, both fallbacks, error injection, and all nine golden layers through the buffer | 134 of 134 | 134 of 134 |

**Golden layers:** every layer is bit-exact. Over the frame: 37,419,021 cycles for 37,381,120 MACs on the ZedBoard, 1.001 clocks per MAC (2026-12-16; 37,617,065 on 2026-12-14, with one write in flight). The table per layer is in [full-burst-plan.md, End result](../full-burst-plan.md#L217). The stem took 1.44 clocks per MAC with the single write in flight and takes 1.004 since [task 6 of 4.2](window-unroll.md#L183).

**`tiny_a`, same setup as the full-burst plan:** 5,714 cycles with the buffer, 46,736 for v2 and 94,886 for v1, all for 5,670 MACs.

**`tb_input_buf`:**
- It was written from the interface spec alone, not from the RTL, so it checks the design independently.
- It passes at 16 B to 256 KB, 64 and 128 bit.
- Five deliberately broken copies of the RAM were all caught: no range check, select taken while not enabled, byte order reversed, write enable ignored, write index off by one.

**Found on the way:**
- **GHDL stack limit:** with the LLVM backend, `weight_rom`'s init array (about 600 kB) exceeds GHDL's default stack of 128 kB, so every v2 run stopped at elaboration. The tree before this change passed only 50 of 83 runs for that reason. The regression script now passes `--max-stack-alloc=0`.
- **Export folder:** `build/export` is owned by root and has no ROM images. The script takes `EXPORT=<dir>`. The images used here were rebuilt from the per-layer `.mem` files in the same order as `write_rom()`.
- **Startup warnings:** `input_buf` samples undefined addresses before the first layer, like `weight_rom` already does. This gives `metavalue` warnings at startup, which are harmless. Enabling the buffer's read port only when the layer runs from the buffer would remove them (not done).
