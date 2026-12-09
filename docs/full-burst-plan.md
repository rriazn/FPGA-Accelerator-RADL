# Full-burst plan

Status 2026-12-08: **current stand documented, end result open.** [Current stand point](#L5): the RTL as it is (commit `81eb59a`), where v1's 47 clocks per MAC go. [End result](#L217): the burst design and its measurements, documented later against these numbers.

## Current stand point

Sources:
- the ZedBoard run of 2026-11-18 ([v1-bringup-2026-11-18.md:17](v1-bringup-2026-11-18.md#L17));
- a GHDL waveform of `tb_conv_engine_axi` ([section 8](#L193)).

### 1. Result

| | |
|---|---|
| Clocks per MAC, board | **47.2** ([v1-bringup-2026-11-18.md:20](v1-bringup-2026-11-18.md#L20)) |
| Reads per MAC | **1.96**: w on every term, x unless at padding, the bias once per output element |
| Clocks per read round trip, board | **23** = 7 in the PL + 16 on the PS side (from CYCLES); in simulation 8, the ideal memory takes 1 clock instead of 16 |
| Clocks per term outside the reads | **2**: the MAC clock (`R_GO`) and the address latch (`R_IDLE`) |
| Model | **clocks = 23 × reads + 2 × MACs** |
| Check, whole frame | 1,763,217,264 predicted against 1,764,192,598 measured (−0.06 %) |
| Check, `tiny_a` | 251,460 predicted against 251,608 measured (−0.06 %) |
| MAC busy | 1 clock in 48 (2 %) |

Why the reads are serial: [`conv_engine_v1`](../vhdl/src/compute-engine/conv_engine_v1.vhd) asks for one beat per read (`len = 0`, [L149](../vhdl/src/compute-engine/conv_engine_v1.vhd#L149)) and keeps one read in flight, so every read is a full **round trip** (command → AR → DDR → R → response) before the next one starts. It holds the core with `i_ce = 0` ([L142](../vhdl/src/compute-engine/conv_engine_v1.vhd#L142)) until every round trip of the term is back. Nothing overlaps: a typical term (x + w) is **two serial round trips per MAC** ([section 3](#L43)), one round trip is [section 4](#L92).

### 2. The whole circuit

![v1 data flow on the ZedBoard, one term animated](img/v1-circuit-flow.svg)

The SVG is animated and loops every 10.6 s. It plays on GitHub and in the VS Code preview; a viewer without SVG animation shows the first clock.
- It shows one term with an x and a w read.
- The green token is the result write. A write happens once per output element and overlaps the reads.

| Path | Blocks | How often |
|---|---|---|
| Control | ARM → `M_AXI_GP0` → SmartConnect → [`axi_lite_regs`](../vhdl/src/interface/axi_lite_regs.vhd) → `cfg`, `start` | once per layer; the ARM then polls STATUS and reads CYCLES |
| Read | [`addr_gen`](../vhdl/src/compute-engine/addr_gen.vhd) → read FSM → [`axi_master_rd`](../vhdl/src/interface/axi_master_rd.vhd) → SmartConnect (AXI4 → AXI3) → `S_AXI_HP0` → DDR controller → DDR3, and back | 1.96 times per MAC, one at a time |
| Compute | read FSM → [`mac_int8`](../vhdl/src/compute-engine/mac_int8.vhd), `i_ce = 1` | 1 clock per term |
| Write | `mac_int8` → result FIFO → write FSM → [`axi_master_wr`](../vhdl/src/interface/axi_master_wr.vhd) → SmartConnect → `S_AXI_HP0` → DDR, B back | once per output element (every C·FY·FX terms) |

The block design is the one from [v1-bringup-2026-11-18.md:83](v1-bringup-2026-11-18.md#L83): one clock net, `FCLK_CLK0` = 10 MHz.

### 3. One term: two serial round trips

The read FSM ([conv_engine_v1.vhd:186-241](../vhdl/src/compute-engine/conv_engine_v1.vhd#L186-L241)):

```mermaid
stateDiagram-v2
    direction LR
    [*] --> R_IDLE
    R_IDLE --> R_X_CMD: term valid, x inside the map
    R_IDLE --> R_W_CMD: term valid, x at padding
    R_X_CMD --> R_X_RSP: cmd ready
    R_X_RSP --> R_W_CMD: rsp valid
    R_W_CMD --> R_W_RSP: cmd ready
    R_W_RSP --> R_B_CMD: rsp valid, first term of the output
    R_W_RSP --> R_GO: rsp valid, other terms
    R_B_CMD --> R_B_RSP: cmd ready
    R_B_RSP --> R_GO: rsp valid
    R_GO --> R_IDLE: i_ce = 1, the result FIFO has room
```

A term with an x and a w read, in board clocks:

```mermaid
sequenceDiagram
    participant C as conv_core_v1
    participant F as read FSM
    participant M as axi_master_rd
    participant P as PS: SmartConnect, HP0, DDR
    C->>F: term addresses x, w (b); i_ce = 0
    F->>M: cmd x, len 0 (clock 1)
    M->>P: AR, 1 beat (clock 4)
    P-->>M: R, 8 B (clock 21)
    M-->>F: rsp x (clock 23)
    F->>M: cmd w, len 0 (clock 24)
    M->>P: AR, 1 beat (clock 27)
    P-->>M: R, 8 B (clock 44)
    M-->>F: rsp w (clock 46)
    F->>C: R_GO: x, w, i_ce = 1 (clock 47)
    Note over C: one MAC
    F->>C: R_IDLE: latch the next term (clock 48)
```

| Term kind | Reads | Clocks |
|---|---|---|
| x + w (most terms) | 2 | 2 × 23 + 2 = 48 |
| x + w + bias (first term of each output element) | 3 | 3 × 23 + 2 = 71 |
| w only (x at padding) | 1 | 23 + 2 = 25 |
| w + bias, x at padding | 2 | 48 |

### 4. One round trip, clock by clock

![one 1-beat read, 23 clocks on the board, 8 in simulation, animated](img/v1-round-trip.svg)

**In simulation:** with an ideal memory (always ready, no latency) a read takes **8 clocks**. Measured from the waveform of `tb_conv_engine_axi`, `tiny_a`, first read after start. Clock k ends at the edge where its handshake happens.

| Clock | Stage | Signal | Code |
|---|---|---|---|
| 1 | engine: command handshake | `o_rd_cmd_valid` = `i_rd_cmd_ready` = 1 | [conv_engine_v1.vhd:145](../vhdl/src/compute-engine/conv_engine_v1.vhd#L145) |
| 2 | master: slot loaded | `s_slot_v` = 1 | [axi_master_rd.vhd:277-291](../vhdl/src/interface/axi_master_rd.vhd#L277-L291) |
| 3 | master: burst size registered, AR into the skid | `s_n_ok` = `s_issue` = 1 | [:293](../vhdl/src/interface/axi_master_rd.vhd#L293), [:171](../vhdl/src/interface/axi_master_rd.vhd#L171) |
| 4 | AR handshake | `m_axi_arvalid` = `m_axi_arready` = 1 | [:141](../vhdl/src/interface/axi_master_rd.vhd#L141) (`u_ar`) |
| 5 | memory | latency clock of `axi_mem_model` | |
| 6 | R handshake | `m_axi_rvalid` = `m_axi_rready` = 1 | [:302](../vhdl/src/interface/axi_master_rd.vhd#L302) |
| 7 | master: R capture, write into the stream FIFO | `s_r_v` = 1 | [:303](../vhdl/src/interface/axi_master_rd.vhd#L303) |
| 8 | master → engine: response handshake | `o_rsp_valid` = `i_rsp_ready` = 1 | [:197](../vhdl/src/interface/axi_master_rd.vhd#L197) |

The engine changes state on the response edge, so the next command handshake is clock 1 of the next read.

**On the board:** stage 5 takes 16 clocks instead of 1, so a read takes **23 clocks**. This comes from CYCLES, not from a probe:
- `tiny_a`: (251,608 − 2 × 5,670) / 10,440 reads = 23.01 clocks per read;
- whole frame: (1,764,192,598 − 2 × 37,381,120) / 73,411,088 reads = 23.01 clocks per read.

The 15 extra clocks sit between the AR and R handshakes, in the SmartConnect, `S_AXI_HP0`, the DDR controller and the DRAM. How they split between those is not measured; that needs an ILA, step 1 of [TD-1](plans/axi-ddr-master.md#L458).

**TD-1 by the same arithmetic:** ARVALID to the R beat is about 17 clocks, 1.7 µs at 10 MHz. That is with one read in flight and almost no write traffic. TD-1's placeholder was 30 clocks.

### 5. Where the 47.2 clocks per MAC go

| Part | Clocks per read | Clocks per MAC | Share |
|---|---|---|---|
| PS side: SmartConnect, HP0, DDR (stage 5) | 16 | 31.4 | 67 % |
| `axi_master_rd` pipeline and the AXI handshakes (stages 2–4, 6–8) | 6 | 11.8 | 25 % |
| Engine read FSM: the command clock, plus `R_IDLE` once per term | 1 | 3.0 | 6 % |
| MAC (`R_GO`) | – | 1.0 | 2 % |
| **Total** | **23** | **47.2** | |

```mermaid
pie showData title Clocks per MAC on the board (47.2)
    "PS side: SmartConnect, HP0, DDR" : 31.4
    "axi_master_rd pipeline, AXI handshakes" : 11.8
    "engine read FSM" : 3.0
    "MAC" : 1.0
```

**Bus use:**
- Each read moves one 8 B beat; the engine keeps 1 B of it (x or w) or 4 B (bias).
- That is 15.7 B per MAC in 47.2 clocks: 0.33 B per clock, 4 % of the port's 8 B per clock.
- Only about 2 of those bytes per MAC are used.

**Per layer.** The board's per-layer CYCLES were not recorded ([v1-bringup-2026-11-18.md:131](v1-bringup-2026-11-18.md#L131)), so these are predicted with the model:

| Layer | MACs | x reads | w reads | bias reads | Reads per MAC | Predicted clocks | Clocks per MAC | s at 10 MHz |
|---|---|---|---|---|---|---|---|---|
| `stem` | 451,584 | 446,224 | 451,584 | 50,176 | 2.10 | 22,706,800 | 50.3 | 2.3 |
| `b1c1` | 7,225,344 | 7,054,336 | 7,225,344 | 50,176 | 1.98 | 344,037,376 | 47.6 | 34.4 |
| `b1c2` | 7,225,344 | 7,054,336 | 7,225,344 | 50,176 | 1.98 | 344,037,376 | 47.6 | 34.4 |
| `b2c1` | 3,612,672 | 3,527,168 | 3,612,672 | 25,088 | 1.98 | 172,018,688 | 47.6 | 17.2 |
| `b2c2` | 7,225,344 | 6,885,376 | 7,225,344 | 25,088 | 1.96 | 339,574,272 | 47.0 | 34.0 |
| `b2sc` | 401,408 | 401,408 | 401,408 | 25,088 | 2.06 | 19,844,608 | 49.4 | 2.0 |
| `b3c1` | 3,612,672 | 3,442,688 | 3,612,672 | 12,544 | 1.96 | 169,787,136 | 47.0 | 17.0 |
| `b3c2` | 7,225,344 | 6,553,600 | 7,225,344 | 12,544 | 1.91 | 331,654,912 | 45.9 | 33.2 |
| `b3sc` | 401,408 | 401,408 | 401,408 | 12,544 | 2.03 | 19,556,096 | 48.7 | 2.0 |
| **Frame** | **37,381,120** | 35,766,544 | 37,381,120 | 263,424 | **1.96** | **1,763,217,264** | **47.2** | **176.3** |

The board measured 176.5 s of wall time per frame; about 0.12 s of that is the ARM's own work.

### 6. Writes

**In simulation:** the first result, same waveform, ideal memory. **12 clocks**:

| Clock | Event | Code |
|---|---|---|
| 1 | `o_out_we`: the result goes into the result FIFO | [conv_engine_v1.vhd:276](../vhdl/src/compute-engine/conv_engine_v1.vhd#L276) |
| 2 | the write FSM pops it (`W_IDLE`) | [:249](../vhdl/src/compute-engine/conv_engine_v1.vhd#L249) |
| 3 | command and data handshakes with `axi_master_wr` (`W_SEND`) | [:258](../vhdl/src/compute-engine/conv_engine_v1.vhd#L258) |
| 6 | AW handshake; the master issues AW only once the burst's beats are in its W FIFO | [axi_master_wr.vhd:8](../vhdl/src/interface/axi_master_wr.vhd#L8) |
| 8 | W handshake: 1 beat, 4 of 8 strobes | |
| 10 | B handshake | |
| 12 | `o_wr_done`, the write FSM is back in `W_IDLE` (`W_RSP`) | [:268](../vhdl/src/compute-engine/conv_engine_v1.vhd#L268) |

**On the board:** not measured. With the same 15 PS clocks it would be about 27.

**Why writes are not in the 47.2:**
- Writes do not show in CYCLES. An output element takes at least 9 terms, about 450 clocks (`stem`).
- The 8-entry result FIFO lets the write run while the next output element's reads go on.

### 7. What the master offers and what v1 uses

| | `axi_ddr_master` offers | v1 uses |
|---|---|---|
| Beats per read command | 1 to 256 ([axi_ddr_master.vhd:7](../vhdl/src/interface/axi_ddr_master.vhd#L7)) | 1 |
| Beats per AXI burst | up to 16 (ZedBoard, AXI3) | 1 |
| Read bursts in flight | 8, `G_RD_MAX_OUTST` ([:23](../vhdl/src/interface/axi_ddr_master.vhd#L23)) | 1 |
| Read FIFO credits | 64 beats, `G_RD_FIFO_BEATS` ([:24](../vhdl/src/interface/axi_ddr_master.vhd#L24)) | 1 |
| Write bursts waiting for B | 8, `G_WR_MAX_OUTST` ([:25](../vhdl/src/interface/axi_ddr_master.vhd#L25)) | 1 |
| Read streams (ARIDs) | 4 with `G_ID_W = 2` ([conv_accel_top.vhd:17](../vhdl/src/conv_accel_top.vhd#L17)) | 1 |
| Bytes used per read beat | 8 | 1 (x, w) or 4 (bias) |

The PS side's 16 clocks per read are fixed. What v1 controls is how many reads it needs and how many it keeps in flight.

### 8. Reproduce

From `vhdl/`, with GHDL 7:

```sh
W=/tmp/v1rt; mkdir -p $W
ghdl -a --std=08 --workdir=$W src/camus_pkg.vhd src/axi_pkg.vhd \
  src/compute-engine/{layer_setup,loop_nest,addr_gen,mac_int8,conv_core_v1,conv_engine_v1}.vhd \
  src/interface/{sync_fifo,axi_skid,axi_master_rd,axi_master_wr,axi_ddr_master}.vhd \
  tests/models/{axi_mem_model_pkg,axi_mem_model_shared,axi_mem_model}.vhd \
  tests/integration/tb_conv_engine_axi.vhd
# elaborate and run inside the workdir, as run_axi_regression.sh does, so the binary stays out of vhdl/
# ideal memory: always ready, latency 0; --vcd dumps the waveform used in sections 4 and 6
(cd $W && ghdl -e --std=08 --workdir=$W tb_conv_engine_axi && \
  ghdl -r --std=08 --workdir=$W tb_conv_engine_axi -gG_LAYER=tiny_a -gG_RUNS=1 \
    -gG_READY_PCT=100 -gG_RD_LAT_MAX=0 -gG_WR_LAT_MAX=0 --vcd=$W/ideal.vcd)
```

**What to expect:**
- **Ideal memory:** `94886 cycles for 5670 MACs`, `AR 10440`. That is 8 × 10,440 + 2 × 5,670 + 26 (start and drain).
- **Default model** (ready 70 %, latency 0 to 3): 114,830 cycles, about 20 clocks per MAC. This is the low simulation figure in [v1-bringup-2026-11-18.md:37](v1-bringup-2026-11-18.md#L37).

**Regenerating the diagrams:** `python3 tools/v1_flow_svgs.py docs/img` from the repo root. Add `--frame CLOCK` to get a still at one clock.

## End result

To be documented once the burst design is built and measured on the same layers and board, against the numbers in [Current stand point](#L5).
