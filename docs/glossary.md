# Glossary

Terms used in the VHDL sources and plans. Each entry links to the place it is defined or used. When code or a plan
introduces or renames a term, update this file in the same change.

Files covered so far: [axi_master_rd.vhd](../vhdl/src/interface/axi_master_rd.vhd),
[axi_master_wr.vhd](../vhdl/src/interface/axi_master_wr.vhd),
[axi_ddr_master.vhd](../vhdl/src/interface/axi_ddr_master.vhd),
[axi_skid.vhd](../vhdl/src/interface/axi_skid.vhd),
[sync_fifo.vhd](../vhdl/src/interface/sync_fifo.vhd), [full-burst-plan.md](full-burst-plan.md),
[timing-100mhz-2026-12-08.md](timing-100mhz-2026-12-08.md), [input-buffers.md](plans/input-buffers.md), [input_buf.vhd](../vhdl/src/compute-engine/input_buf.vhd), [window-unroll.md](plans/window-unroll.md),
[v3-build-and-board-ubuntu.md](v3-build-and-board-ubuntu.md), [vivado_export_all.tcl](../tools/vivado_export_all.tcl); compute and network terms from
[architecture-spec.md](plans/architecture-spec.md), [vhdl-modules.md](plans/vhdl-modules.md) and
[quantize.py](../python/quantize.py).

## Big picture

Requesters talk simple valid/ready to the masters. The masters talk full AXI4 to one slave, the DDR controller behind
the PS HP port. "The masters" are the two halves of one AXI master port: `axi_master_rd` (AR, R) and `axi_master_wr`
(AW, W, B), joined into one `m_axi` bundle by [axi_ddr_master.vhd](../vhdl/src/interface/axi_ddr_master.vhd#L3).
The bus sees one master.

```mermaid
flowchart LR
    subgraph REQ["Requesters (valid/ready)"]
        ENG["stream 0: conv_engine_v1"]
        WL["stream 1: weight_loader"]
        LB["stream 2: line-buffer fill"]
        SK["stream 3: skip_reader"]
        RES["result path"]
    end
    ENG & WL & LB & SK -->|"cmd: addr, len"| RD["axi_master_rd<br/>slot + FIFO + credit per stream<br/>arbiter"]
    RD -->|"AR"| S[("AXI slave<br/>PS HP port, DDR")]
    S -->|"R (RID)"| RD
    RD -->|"rsp beats"| ENG & WL & LB & SK
    RES -->|"cmd + data"| WR["axi_master_wr<br/>1 slot, W FIFO"]
    WR -->|"AW, W"| S
    S -->|"B"| WR
    WR -->|"done, error"| RES
```

## Command and splitting

A command enters the slot, then leaves as bursts. Each issued burst advances the address and reduces the beats left.

**Who splits:** only the master, never the requesters (decided 2026-11-09, [axi-ddr-master.md:16](plans/axi-ddr-master.md#L16)).
A requester sends a whole command of 1 to 256 beats at any beat-aligned address and does not need to know the AXI rules.
Each half of the master splits its own commands with the same `burst_beats()`: the read half has one splitter per
stream, the write half has one. A transfer longer than 256 beats is a plain loop of commands in the requester, with no
rule to follow ([axi-ddr-master.md:504](plans/axi-ddr-master.md#L504)). Example: the 36,864 weight bytes of `b3c2` are
4,608 beats at 8 bytes on the ZedBoard, so 18 commands, each cut by the master into 16 bursts of 16 beats (17 bursts if a 4 KB boundary falls mid-burst).
`conv_engine_v1` sends only single-beat, aligned reads, so nothing is ever split for it
([axi-ddr-master.md:386](plans/axi-ddr-master.md#L386)).

```mermaid
flowchart TD
    C["command: addr, len+1 beats"] -->|"o_cmd_ready = 1"| SL["SLOT<br/>addr, beats left"]
    SL --> N["burst_beats():<br/>min of beats left,<br/>G_MAX_BURST,<br/>beats to next 4 KB"]
    N -->|"s_n, valid next clock (s_n_ok)"| I{"issue?"}
    I -->|"yes: burst out"| SL2["addr += n, left -= n"]
    SL2 -->|"left > 0"| SL
    SL2 -->|"left = 0: final burst"| F["slot freed,<br/>o_cmd_ready = 1"]
```

Example, 200 beats at 8-byte beats starting 64 bytes before a 4 KB page end, `G_MAX_BURST` = 64:

| Burst | Start | Beats | Why this size |
|---|---|---|---|
| 1 | page end - 64 B | 8 | stops at the 4 KB boundary |
| 2 | next page start | 64 | burst limit |
| 3 | +512 B | 64 | burst limit |
| 4 | +512 B | 64 | burst limit; 8 + 64 + 64 + 64 = 200, so this is the **final** burst |

| Term | Meaning |
|---|---|
| **Command** | One whole transfer from a requester: `i_cmd_addr` plus `i_cmd_len`, 1 to 256 beats. |
| **Command slot** | A register that holds one command, `(addr, beats left)`, while it is cut into bursts. Each burst issued advances `addr` and reduces `beats left`. The slot is freed after the final burst, and only then is `o_cmd_ready` high again, so a requester cannot send command k+1 until command k's last burst is issued. Read master: one slot per stream ([signals](../vhdl/src/interface/axi_master_rd.vhd#L85-L86), [update](../vhdl/src/interface/axi_master_rd.vhd#L262-L291)). Write master: a single slot ([L82](../vhdl/src/interface/axi_master_wr.vhd#L82)). Plan: [axi-ddr-master.md](plans/axi-ddr-master.md#L260). |
| **Splitter** | The logic that cuts a command into legal bursts, working with the slot. Inside the master: one per stream in `axi_master_rd`, one in `axi_master_wr`, all using `burst_beats()` ([axi-ddr-master.md section 9](plans/axi-ddr-master.md#L366)). |
| **Legal burst** | A burst that crosses no 4 KB boundary and is at most `G_MAX_BURST` beats long: 16 on the ZedBoard (AXI3 limit), up to 256 on the Ultra96 (AXI4). A 256-beat command is therefore never one burst on the ZedBoard. |
| **`i_cmd_len`** | Beats minus 1, as in AXI `ARLEN` / `AWLEN`. Range 0 to 255 for a command of 1 to 256 beats. |
| **Beat** | One data transfer of `G_DATA_W` bits (64 on ZedBoard, 128 on Ultra96). |
| **Burst** | A group of beats sent under one AR (or AW) request. A command becomes one or more bursts. |
| **`burst_beats(...)`** | Function in `axi_pkg`. Returns the next burst size: the smallest of beats left, `G_MAX_BURST`, and the beats to the next 4 KB boundary. |
| **4 KB page rule** | AXI forbids a burst from crossing a 4 KB boundary, so the splitter cuts there. |
| **`s_slot_v`** | The slot is valid (full). |
| **`s_cmd_rdy`** | The slot is empty, so a new command is accepted. Flip-flop that drives `o_cmd_ready`. |
| **`s_addr` / `s_left`** | Slot contents: the next byte address, and the beats of the command not yet issued. |
| **`s_n`** | Beats in the next burst. Registered, so it is computed one clock after the slot changes. |
| **`s_n_ok`** | `s_n` matches the current slot contents. Cleared on accept or issue, set a clock later. Until then the stream cannot issue, so a stream issues at most one AR per two clocks. |
| **`s_final`** | This burst is the command's last one (`s_left = s_n`). |
| **Final-burst tag** | A 1-bit flag pushed per burst into the tag queue (`u_tq` in the read master, `u_dq` in the write master). It marks the last burst, so `o_rsp_last` (read) or `o_done` (write) fires only at the end of the command. |

## Flow control and arbitration (read master)

| Term | Meaning |
|---|---|
| **Stream** | One of `G_N_RD` independent read requesters, i.e. one consumer of DDR data, with its own command slot, response FIFO, tag queue and credit. Stream `s` uses bit `s` or slice `s` of the flattened ports. Planned assignment ([axi-ddr-master.md:191](plans/axi-ddr-master.md#L191), [L295](plans/axi-ddr-master.md#L295)): stream 0 `conv_engine_v1` (later `layer_sequencer`), stream 1 `weight_loader`, stream 2 line-buffer fill, stream 3 `skip_reader`. |
| **Requester** | A module that uses the master: it sends commands and takes response beats. Each read requester is one stream. |
| **Transaction ID (ARID / RID / AWID / BID)** | A tag on each AXI request, copied by the slave onto its response. AXI rule: responses with the same ID come back in request order; responses with different IDs may come back in any order. Read master: ARID = stream number, so bursts of one stream return in order, different streams may return out of order, and `RID` routes each R beat to its stream's FIFO. This needs no reorder buffer. Chosen over one ID for all reads (a slow stream would block the rest) and one ID per transaction (every consumer would need a reorder buffer); see [axi-ddr-master.md:286](plans/axi-ddr-master.md#L286). Write master: one stream, so `AWID` is 0 and `BID` is checked to be 0. |
| **Credit (`s_credit`)** | Per-stream counter of free space in the stream's response FIFO. It starts at `G_FIFO_BEATS`. A burst of `s_n` beats may issue only if `s_credit >= s_n` ([L165](../vhdl/src/interface/axi_master_rd.vhd#L165)); issuing subtracts `s_n`, and each beat the requester pops adds 1 ([L259-L276](../vhdl/src/interface/axi_master_rd.vhd#L259-L276)). The space is reserved before the data exists. |
| **Why credits** | The FIFO always has room for data in flight, so `RREADY` is held at 1 ([L302](../vhdl/src/interface/axi_master_rd.vhd#L302)) and R is never back-pressured. A slow requester only stalls its own stream. |
| **`G_MAX_OUTST`** | Maximum bursts in flight (`s_outst`). Read: across all streams, +1 at issue, -1 at `RLAST`. Write: AW bursts waiting for B. |
| **Arbiter** | The process that picks which stream's burst goes onto the single AR channel this cycle ([L156-L188](../vhdl/src/interface/axi_master_rd.vhd#L156-L188)). Several streams may be ready at once but AR carries one request per cycle. It scans the streams starting at `s_rr_ptr`, takes the first eligible one (`s_grant`), and asserts `s_issue` if the AR skid can accept. After a grant the pointer moves to the stream after the winner ([L251](../vhdl/src/interface/axi_master_rd.vhd#L251)), so no stream can starve another. Combinational from flip-flops only. The write master has no arbiter (one stream). |
| **Eligible stream** | A stream with slot valid, `s_n_ok` set, enough credit, outstanding count below the maximum, and tag-queue space. |
| **Round robin (`s_rr_ptr`)** | Arbitration pointer; the search starts at the stream after the last grant. |
| **`s_grant`** | The stream granted this cycle. |
| **`s_issue`** | A burst is issued this cycle. Combinational from flip-flops only. |

### Read path: arbiter, ID and credit together

```mermaid
flowchart LR
    S0["stream 0<br/>slot + credit"] --> ARB
    S1["stream 1<br/>slot + credit"] --> ARB
    S2["stream 2<br/>slot + credit"] --> ARB
    ARB{{"round-robin arbiter<br/>(eligible streams only)"}} -->|"ARID = stream"| SK["AR skid"] --> AXI[("AXI slave")]
    AXI -->|"R beat + RID"| CAP["R capture<br/>RREADY = 1"]
    CAP -->|"RID = 0"| F0["FIFO 0"]
    CAP -->|"RID = 1"| F1["FIFO 1"]
    CAP -->|"RID = 2"| F2["FIFO 2"]
    F0 -->|"pop: credit + 1"| S0
    F1 -->|"pop: credit + 1"| S1
    F2 -->|"pop: credit + 1"| S2
```

Credit example for one stream, FIFO depth 64, bursts of 32 beats:

| Event | Credit |
|---|---|
| start | 64 |
| burst A issued | 32 |
| burst B issued | 0 |
| burst C wants 32 | **blocked** until the requester pops 32 beats |
| requester pops 1 beat | 1 |

## AXI plumbing

| Term | Meaning |
|---|---|
| **Master / slave (AXI)** | The master starts transfers (sends addresses, commands); the slave answers them. `axi_master_rd` and `axi_master_wr` are masters on the DDR side (`m_axi_*` ports). Their slave is the DDR controller behind the PS HP port (in simulation, `axi_mem_model`). The master is not a router to several slaves; it turns the requesters' commands into AXI bursts on one port. Requester-side ports are plain valid/ready, not AXI. |
| **AR / R** | AXI read-address and read-data channels. |
| **AW / W / B** | AXI write-address, write-data and write-response channels. |
| **Pipeline skid buffer (`axi_skid`, register slice, "the skid")** | Two-entry register stage for one valid/ready channel (`u_ar`, `u_aw`, `u_w`). `o_valid` and `o_ready` both come from flip-flops, and it still moves one transfer per clock. Details: [Pipeline skid buffer](#pipeline-skid-buffer-axi_skid). |
| **FIFO** | First-in-first-out buffer: data is written at one end and read at the other, in the same order, with valid/ready handshakes on both sides. Used to hold data between two parts that run at different moments. Here: the read master's per-stream response FIFO (`u_rf`, [L202](../vhdl/src/interface/axi_master_rd.vhd#L202)), the write master's W data FIFO (`u_wf`, [L158](../vhdl/src/interface/axi_master_wr.vhd#L158)), and the small tag and length queues. |
| **Synchronous FIFO (`sync_fifo`)** | Our one-clock FIFO with registered outputs, used for the response FIFO (`u_rf`), tag queues (`u_tq`, `u_dq`), W data FIFO (`u_wf`) and burst length queue (`u_lenq`). Depths and details: [Synchronous FIFO](#synchronous-fifo-sync_fifo). |
| **`C_RF_W`** | Width of a read response FIFO word: data, error bit, last bit. |
| **R capture (`s_r_*`)** | The R beat is registered once, then routed by `RID` into that stream's FIFO. |
| **RRESP(1) / BRESP(1)** | The error bit. `SLVERR` and `DECERR` set it. Read: `o_rsp_error` per beat, the burst is not aborted. Write: `o_error` with `o_done`. |
| **EXOKAY** | Response `01`. Not expected here; an assert fires if it appears. |

### Pipeline skid buffer (`axi_skid`)

```text
Input                         Output
-----                         ------
            -------------
o_ready <--|             |<-- i_ready
i_valid -->| Skid Buffer |--> o_valid
i_data  -->|             |--> o_data
            -------------
```

**Consists of** ([axi_skid.vhd:30-34](../vhdl/src/interface/axi_skid.vhd#L30-L34)), in total `2 * G_WIDTH + 3` flip-flops:

1. Two data registers. The data buffer (`s_out_d`) drives `o_data`. The spare buffer (`s_skid_d`) takes the one extra word
   accepted in the clock where the receiver becomes not ready.
2. Flip-flops for the handshake: `s_out_v` (is `o_valid`), `s_rdy` (is `o_ready`) and `s_skid_v` (spare buffer occupied).
   Outside reset `s_rdy = not s_skid_v` ([L67](../vhdl/src/interface/axi_skid.vhd#L67)).

**Why the handshake is registered.** AXI forbids combinational paths between a port's inputs and outputs; it does not
literally require flip-flops. Our own rule R2 does, for the `m_axi_*` valid and ready outputs
([axi-ddr-master.md:64](plans/axi-ddr-master.md#L64)). `s_out_v` meets R2. `s_rdy` is not an AXI output: it cuts the path from
`m_axi_*ready` back into the arbiter and the W emitter.

**What it does**

- Decouples the ready/valid handshakes of sender and receiver, by at most two words.
- Pipelines the path between them in both directions: valid/data forward, ready backward. This gives the better timing.
- Allows back-to-back transfers: a new word on every clock, with no idle clocks (**bubbles**) in between.
- Prevents data loss. With a registered ready the sender sees the receiver's stall one clock late, so one more word arrives.
  It goes to the spare buffer instead of overwriting the data buffer.
- Keeps order, and holds `o_data` stable while `o_valid = 1` and `i_ready = 0`, as AXI requires.
- Adds one clock of latency and gives full throughput. "Better throughput" is relative to a plain register with a registered
  ready (half rate, [axi-ddr-master.md:399](plans/axi-ddr-master.md#L399)), not to a direct wire.

**What it is not**

- Not a rate smoother: it absorbs one word of stall. Longer or repeated mismatches need a FIFO (`sync_fifo`).
- Not a simple shift register: a word normally goes straight to the data buffer, and the spare buffer is used only on a stall.
- Not a clock-domain crossing: one clock, one synchronous reset.

| Stage between sender and receiver | Combinational path left | Transfers per clock | Words held |
|---|---|---|---|
| wire | valid, data and ready | 1 | 0 |
| one register, `ready = not valid or i_ready` | ready | 1 | 1 |
| one register, registered ready | none | 1/2 | 1 |
| **skid buffer** | **none** | **1** | **2** |
| `sync_fifo`, depth N >= 2 | none | 1 | N |

**States** ([axi_skid.vhd:8](../vhdl/src/interface/axi_skid.vhd#L8))

| State | `o_ready` | `o_valid` | Holds |
|---|---|---|---|
| EMPTY | 1 | 0 | nothing |
| ONE | 1 | 1 | data buffer |
| TWO | 0 | 1 | data and spare buffer |

When the data buffer frees up, the spare word goes first, then a new word ([L49-L60](../vhdl/src/interface/axi_skid.vhd#L49-L60)).
In reset both handshake outputs are 0; `o_ready` rises at the first clock edge after it. Data registers are not reset.

**Stall example** (simulated; the sender always has data, the receiver stalls in clocks 4 and 5; values are those just before
the clock edge):

| Clock | `i_data` | `o_ready` | `o_data` | `i_ready` | State | At the edge |
|---|---|---|---|---|---|---|
| 1 | D0 | 1 | - | 1 | EMPTY | D0 in |
| 2 | D1 | 1 | D0 | 1 | ONE | D0 out, D1 in |
| 3 | D2 | 1 | D1 | 1 | ONE | D1 out, D2 in |
| 4 | D3 | 1 | D2 | 0 | ONE | stall: **D3 in, to the spare buffer** |
| 5 | D4 | 0 | D2 | 0 | TWO | D4 waits at the sender |
| 6 | D4 | 0 | D2 | 1 | TWO | D2 out, D3 moves to the data buffer |
| 7 | D4 | 1 | D3 | 1 | ONE | D3 out, D4 in |
| 8 | D5 | 1 | D4 | 1 | ONE | D4 out, D5 in |

The receiver stalls in clock 4, the sender sees it in clock 5. After the release D2, D3, D4 leave in consecutive clocks.

**Where it is used.** On both address channels (AR, AW) and on write data (W), not on read data (R) or write responses (B).
What decides it is not address or data but who sends: the master has a skid on every channel where it drives `valid`. Valid
and ready of one channel always point in opposite directions, so on R and B the master's output is `ready`.

| Channel | Carries | Master drives | Master receives | Skid | Skid word |
|---|---|---|---|---|---|
| AR | read address | `arvalid` | `arready` | `u_ar` ([axi_master_rd.vhd:141](../vhdl/src/interface/axi_master_rd.vhd#L141)) | id, address, len |
| AW | write address | `awvalid` | `awready` | `u_aw` ([axi_master_wr.vhd:209](../vhdl/src/interface/axi_master_wr.vhd#L209)) | address, len |
| W | write data | `wvalid` | `wready` | `u_w` ([axi_master_wr.vhd:224](../vhdl/src/interface/axi_master_wr.vhd#L224)) | data, strobes, last |
| R | read data | `rready` | `rvalid` | none, `s_rready` held at 1 ([axi_master_rd.vhd:302](../vhdl/src/interface/axi_master_rd.vhd#L302)) | - |
| B | write response | `bready` | `bvalid` | none, `s_bready` held at 1 ([axi_master_wr.vhd:335](../vhdl/src/interface/axi_master_wr.vhd#L335)) | - |

Connection on AR (AW and W work the same way):

```text
arbiter          skid u_ar             AXI
s_issue  ------> i_valid   o_valid --> m_axi_arvalid
s_ar_in  ------> i_data    o_data  --> m_axi_arid/araddr/arlen
s_ar_rdy <------ o_ready   i_ready <-- m_axi_arready
```

**Why R and B have none.** A skid catches the word that is already coming when the receiver says "not ready". On R and B our
master is the receiver, and outside reset it never says that (R7, [axi-ddr-master.md:69](plans/axi-ddr-master.md#L69)):

- R: a read burst is issued only if its stream FIFO has room for all its beats (see **Credit** above). Each beat is registered
  once ([L303](../vhdl/src/interface/axi_master_rd.vhd#L303)), then goes to its FIFO.
- B: a response only updates counters and flags, so it can always be taken. It is registered once
  ([L336](../vhdl/src/interface/axi_master_wr.vhd#L336)).

All three skids have the spare buffer, but W gains the most from it: it sends a beat per clock, while one AR or AW covers a
whole burst.

Constant AXI fields (size, burst, cache) bypass it. Inside the masters `i_valid` is gated with `o_ready`
([rd L171](../vhdl/src/interface/axi_master_rd.vhd#L171), [wr L145](../vhdl/src/interface/axi_master_wr.vhd#L145),
[wr L151](../vhdl/src/interface/axi_master_wr.vhd#L151)). This does not break the AXI rule that valid must not wait for ready:
that rule applies to `m_axi_*valid`, which comes from `s_out_v`. Tested by
[tb_axi_skid.vhd](../vhdl/tests/unit/interface/tb_axi_skid.vhd#L2).

### Synchronous FIFO (`sync_fifo`)

```text
Input                              Output
-----                              ------
               --------------
o_wr_ready <--|              |<-- i_rd_ready
i_wr_valid -->|  sync_fifo   |--> o_rd_valid
i_wr_data  -->|              |--> o_rd_data
               --------------
                     |--> o_count (words held)
```

**Consists of** ([sync_fifo.vhd:41-52](../vhdl/src/interface/sync_fifo.vhd#L41-L52)):

1. An output register (`s_out_d`, `s_out_v`) that drives `o_rd_data` and `o_rd_valid`. It holds the oldest word.
2. An array (`s_mem`, LUTRAM) for the other `G_DEPTH - 1` words, with a write pointer `s_wp` and a read pointer `s_rp`.
   `G_DEPTH` includes the output register.
3. Flip-flops for the write ready (`s_wr_rdy`) and the word count (`s_count`).

**What it does**

- No combinational path between input and output: ready, valid, data and count all come from flip-flops.
- Stores a variable number of words, 0 to `G_DEPTH`, and keeps their order.
- Smooths out **temporary** rate mismatches between sender and receiver, up to `G_DEPTH` words. If the sender is faster on
  average, the FIFO fills up and stalls it, whatever the depth.
- Can be read as soon as it holds one word. It does not have to fill up first. The oldest word is shown without being asked
  for (**first word fall through**).
- Can be written until it is full. When full, it completes no input handshake until a word has been read out. Because
  `o_wr_ready` is a flip-flop, the write side resumes one clock after that read. Nothing is lost: the sender just waits.
- One word per clock for `G_DEPTH >= 2`, one per two clocks for `G_DEPTH = 1`.

**Latency: 1 clock here, not 2.** A word written into an empty FIFO is readable in the next clock, because it is bypassed
straight into the output register ([L78-L80](../vhdl/src/interface/sync_fifo.vhd#L78-L80), contract:
[sync_fifo.vhd:4](../vhdl/src/interface/sync_fifo.vhd#L4)). 2 clocks is usual for a FIFO **without** a bypass: one edge writes the
memory, the next edge moves the word from memory to the output register. It does not come from storing a variable amount of
data. That adds waiting time on top: a word behind `k` others also waits until those `k` are read.

**Relation to the skid buffer.** `axi_skid` behaves like `sync_fifo` with `G_DEPTH = 2`: same ready, valid and data in every
clock (both simulated on the same random traffic). It has no `o_count` and needs no memory or pointers, so it is the smaller
choice for one register stage.

**Difference from a shift register**

| | Shift register, N stages | `sync_fifo`, depth N |
|---|---|---|
| Movement | every stage moves on every shift | words stay in the array, the pointers move (a word moves once more, to the output register) |
| Nothing written in a clock | shifts an empty slot (bubble) along | nothing happens |
| Latency | always N shifts | 1 clock if empty, else depends on the fill |
| Words held | fixed by the stages; bubbles use space | 0 to N, no bubbles |
| Full / empty | not known | `o_wr_ready`, `o_rd_valid`, `o_count` |

**Full and empty example** (simulated, depth 4; the sender always has data, the receiver is ready from clock 7; values are
those just before the clock edge):

| Clock | `i_wr_data` | `o_wr_ready` | `o_rd_valid` | `o_rd_data` | `i_rd_ready` | `o_count` | At the edge |
|---|---|---|---|---|---|---|---|
| 1 | D0 | 1 | 0 | - | 0 | 0 | D0 in |
| 2 | D1 | 1 | 1 | D0 | 0 | 1 | D1 in; D0 is already readable (latency 1) |
| 3 | D2 | 1 | 1 | D0 | 0 | 2 | D2 in |
| 4 | D3 | 1 | 1 | D0 | 0 | 3 | D3 in |
| 5 | D4 | 0 | 1 | D0 | 0 | 4 | full, D4 waits |
| 6 | D4 | 0 | 1 | D0 | 0 | 4 | full, D4 waits |
| 7 | D4 | 0 | 1 | D0 | 1 | 4 | D0 out; D4 still waits |
| 8 | D4 | 1 | 1 | D1 | 1 | 3 | D1 out, D4 in |
| 9 | D5 | 1 | 1 | D2 | 1 | 3 | D2 out, D5 in |

From clock 7 the receiver gets a word on every clock, with no bubble.

**Depths in this design** (ZedBoard, 64 bit, `G_N_RD = 1`; depths are the [axi_ddr_master.vhd:23-26](../vhdl/src/interface/axi_ddr_master.vhd#L23-L26)
defaults, except `G_RD_FIFO_BEATS`, which [conv_accel_top.vhd:183-188](../vhdl/src/conv_accel_top.vhd#L183-L188) sets to 128 for the
input-buffer fill; `tb_conv_engine_axi` keeps the default 64):

| FIFO | Holds | Width | Depth | Set by | When full |
|---|---|---|---|---|---|
| `u_rf`, one per read stream ([rd L202](../vhdl/src/interface/axi_master_rd.vhd#L202)) | R beats: data, error, last | 66 | **128** (64 in `tb_conv_engine_axi`) | `G_RD_FIFO_BEATS` | cannot overflow: credits reserve the space |
| `u_tq`, one per read stream ([rd L219](../vhdl/src/interface/axi_master_rd.vhd#L219)) | final-burst tag | 1 | 8 | `G_RD_MAX_OUTST` | the stream is not eligible |
| `u_wf` ([wr L158](../vhdl/src/interface/axi_master_wr.vhd#L158)) | W beats: data, strobes | 72 | **32** | `G_WR_FIFO_BEATS` | `o_wdata_ready = 0`, the requester waits |
| `u_lenq` ([wr L175](../vhdl/src/interface/axi_master_wr.vhd#L175)) | burst lengths | 8 | 8 | `G_WR_MAX_OUTST` | no AW is issued |
| `u_dq` ([wr L192](../vhdl/src/interface/axi_master_wr.vhd#L192)) | final-burst tag for `o_done` | 1 | 8 | `G_WR_MAX_OUTST` | no AW is issued |

- **Why 64:** beats in flight must cover the read latency plus one burst: about 30 + 16 = 46
  ([axi-ddr-master.md:307](plans/axi-ddr-master.md#L307)). 30 is a placeholder until the latency is measured on the board
  ([TD-1](plans/axi-ddr-master.md#L458)).
- **Lower limit:** both data FIFOs must hold at least one burst, `G_MAX_BURST` = 16 beats on the ZedBoard
  ([rd L124](../vhdl/src/interface/axi_master_rd.vhd#L124), [wr L133](../vhdl/src/interface/axi_master_wr.vhd#L133)).
  Otherwise no burst could ever be issued.

**What it is not:** a clock-domain crossing (one clock, one synchronous reset). In reset both handshake outputs are 0 and the
FIFO is emptied; the data itself is not cleared. Meant for depths up to about 64; deeper ones should use BRAM
([sync_fifo.vhd:10](../vhdl/src/interface/sync_fifo.vhd#L10)). Tested by
[tb_sync_fifo.vhd](../vhdl/tests/unit/interface/tb_sync_fifo.vhd#L2).

## Write master only

```mermaid
flowchart LR
    RQ["requester"] -->|"data, strobes"| WF["W FIFO<br/>s_wf_count"]
    RQ -->|"cmd"| SL["slot + splitter"]
    SL --> ISS{"issue AW when<br/>s_wf_count - s_claimed >= s_n<br/>and s_outst < G_MAX_OUTST"}
    WF --> ISS
    ISS -->|"AW"| AW["AW skid"] --> AXI[("AXI slave")]
    ISS -->|"len"| LQ["u_lenq"]
    ISS -->|"final bit"| DQ["u_dq"]
    LQ --> WE["W emitter<br/>makes WLAST"]
    WF --> WE
    WE --> WS["W skid"] --> AXI
    AXI -->|"B"| BR["B register"]
    DQ --> BR
    BR -->|"final burst: o_done, o_error"| RQ
```

| Term | Meaning |
|---|---|
| **Issue condition** | AW is issued only when all of the burst's beats are already in the W FIFO and not claimed by an earlier AW (`s_wf_count - s_claimed >= s_n`, [L144](../vhdl/src/interface/axi_master_wr.vhd#L144)). The PS write path is never held open waiting for PL data. |
| **`s_claimed`** | W FIFO beats owned by issued AWs: +n at issue, -1 per beat sent. |
| **W emitter** | The state machine (`W_IDLE`, `W_BURST`) that sends burst after burst from the W FIFO, taking lengths from `u_lenq`. The master makes `WLAST` itself. |
| **`o_done`** | One-clock pulse per command, after the B of its final burst. |
| **`o_error`** | With `o_done`: any burst of the command answered `SLVERR` or `DECERR`. |
| **`i_wlast`** | Requester's last-beat flag. Only checked in simulation (A11). |

## Generics

| Term | Meaning |
|---|---|
| **`G_MAX_BURST`** | Maximum beats per burst, at most 256. |
| **`G_FIFO_BEATS`** | FIFO depth (read: per stream, also the credit pool; write: W data FIFO). Must be at least `G_MAX_BURST`. |
| **`G_AXCACHE`** | Constant `ARCACHE` / `AWCACHE` value. |
| **`G_RD_FIFO_BEATS`** | `G_FIFO_BEATS` of the read master as set by `conv_accel_top`: 128 beats, so the fill keeps enough bursts in flight against the HP port latency ([conv_accel_top.vhd](../vhdl/src/conv_accel_top.vhd)). |

## Compute array and dataflow

All of these are in the FPGA fabric (PL), not on the ARM CPU (PS).

```
PE array (pe_array) = 16 lanes, 144 MACs
  lane 0  (pe_lane): 9 PEs -> adder tree -> accumulator   output channel k+0
  lane 1  (pe_lane): 9 PEs -> adder tree -> accumulator   output channel k+1
  ...
  lane 15 (pe_lane): 9 PEs -> adder tree -> accumulator   output channel k+15
  shared input: one 3x3 window of one input channel per clock; weights: own 9 per lane
```

| Term | Meaning |
|---|---|
| **MAC** | Multiply-accumulate, `acc += x * w`. One int8 x int8 MAC fits one DSP48 slice, two with packing ([step 4.5](plans/vhdl-accelerator-tasks.md#L97)). v1 has a single MAC (`mac_int8`). |
| **PE (processing element)** | One MAC unit in the FPGA fabric, a DSP48 slice. Not the ARM CPU: that is the PS side of the chip. The plan speaks of a "PE array of DSP MACs" ([vhdl-accelerator-tasks.md:3](plans/vhdl-accelerator-tasks.md#L3)). |
| **Lane (`pe_lane`)** | One output channel of the array: 9 PEs (one per tap), an adder tree over their 9 products, and one int32 accumulator ([vhdl-modules.md:517](plans/vhdl-modules.md#L517)). `LANES` = 16. v3 has one lane, inside `conv_core_v3`; v4 (planned) has 16. Built and passing in simulation: [pe_lane.vhd](../vhdl/src/compute-engine/pe_lane.vhd). |
| **PE array (`pe_array`)** | 16 lanes x 9 PEs = 144 MACs (144 DSP48, 72 with packing). All lanes share one 3x3 input window; each lane has its own weights, bias and accumulator. Per clock: one input channel, for 16 output channels of one output pixel; after C clocks those 16 outputs are complete. Planned in [step 4.3](plans/vhdl-accelerator-tasks.md#L95); [spec section 6.2](plans/architecture-spec.md#L75), entity in [vhdl-modules.md:537](plans/vhdl-modules.md#L537). |
| **Tap** | One kernel position, FY x FX of them (9 for 3x3). 1x1 layers use 1 of the 9 taps, so 16 of 144 MACs ([spec](plans/architecture-spec.md#L87)). `TAPS` = 9 in [camus_pkg.vhd](../vhdl/src/camus_pkg.vhd) is the number per lane and clock. |
| **Window** | The FY x FX input pixels of one input channel that one output pixel needs. In v3 [window_gen.vhd](../vhdl/src/compute-engine/window_gen.vhd) builds it from `input_buf`, or from DDR for a layer that does not fit, with zeros at padding taps ([window-unroll.md:65](plans/window-unroll.md#L65), [vhdl-modules.md:488](plans/vhdl-modules.md#L488)). |
| **Window register** | One of the two 9 x 128-bit registers in `window_gen`. Each holds the tap words of one (pixel, channel block). One is filled while the MACs use the other. A bit per tap says whether it was loaded; the others read 0 ([window-unroll.md:65](plans/window-unroll.md#L65)). |
| **Loader** | The half of `window_gen` that fills the window registers ahead of use. Its own counters walk the layer, one tap per clock, and send a read for every tap inside the input ([window-unroll.md:65](plans/window-unroll.md#L65)). |
| **Tap word** | The 128-bit word, from `input_buf` or DDR, that holds one tap's pixel for one channel block (16 channels). A window serves min(L, C − cblk·L) clocks, byte (c mod L) of each tap word ([window-unroll.md:65](plans/window-unroll.md#L65)). |
| **9-byte weight read (`o_w9_data`)** | Output of `weight_rom` for v3 (U3), built: the weights at a to a + 8 of the existing image in one clock, at any byte offset. v4 (planned) replaces it with lane banks ([weight_rom.vhd](../vhdl/src/compute-engine/weight_rom.vhd), [window-unroll.md:73](plans/window-unroll.md#L73)). |
| **Even bank, odd bank** | The two halves of the weights in `weight_rom`, as 8-byte words: of every 16 bytes, 0 to 7 are in the even bank and 8 to 15 in the odd one. Any 9 consecutive bytes touch at most one word of each, so each bank needs only one read port. |
| **`conv_core_v3`** | Core of v3, built and passing in simulation, in the engine with `G_WIN` ([conv_core_v3.vhd](../vhdl/src/compute-engine/conv_core_v3.vhd)): `conv_core_v1` with 9 taps per clock. Its `loop_nest` counts k → oy → ox → c, and a term is one input channel of a window. It computes a frame in 5.27 M clocks, 0.141 per MAC; the whole v3 engine with fill and writes takes 5.31 M on the ZedBoard and 5.29 M on the Ultra96 (simulation) ([window-unroll.md:78](plans/window-unroll.md#L78)). |
| **`G_WIN`** | Boolean generic for v3. In `addr_gen`: the weight pointer moves by FY·FX per input channel instead of 1. In `conv_engine_v2` and `conv_accel_top` (U5), where it needs `G_XBUF`: it picks the one core of the build, false = `conv_core_v1`, true = `conv_core_v3`, also for layers that do not fit the input buffer ([window-unroll.md:92](plans/window-unroll.md#L92)). |
| **Lockstep assert** | Simulation check in `conv_core_v3` (v3, U10): the (k, oy, ox, c) of the window from `window_gen` must equal the core's indices at every term, because the two walk the layer separately ([window-unroll.md:65](plans/window-unroll.md#L65)). |
| **Beat packer** | v3 on the ZedBoard only, in `conv_engine_v2` (U6): joins two 64-bit read beats into one 128-bit word, for the fill and for the tap words from DDR ([window-unroll.md:97](plans/window-unroll.md#L97)). |
| **Adder tree** | Adds the 9 products of one term, in v3, in [pe_lane.vhd](../vhdl/src/compute-engine/pe_lane.vhd): three products each, then the three groups. The sum then goes into the accumulator ([window-unroll.md:78](plans/window-unroll.md#L78)). Since 2026-12-26 in two clocks: the group sums have their own register (U12 revised). |
| **Group sums (v3)** | The three sums of three products each in `pe_lane`, registered since 2026-12-26 so that Vivado's DSP cascade ends after the 3 DSPs of a group; without the register one path ran through 8 DSPs in one clock, 12.7 ns ([pe_lane.vhd:8](../vhdl/src/compute-engine/pe_lane.vhd#L8)). |
| **`LANE_EDGES` (v3)** | Enabled edges of `pe_lane` from taking the last term to `o_acc_valid`, 5 since the group sums (4 before), in [camus_pkg.vhd](../vhdl/src/camus_pkg.vhd). `conv_core_v3` carries the output address `1 + LANE_EDGES` stages, `tb_pe_lane` checks the count. |
| **Operand registers** | Registers at the DSP inputs of `pe_lane` (U12). They keep the ROM output and its byte shift out of the multiplier's path ([window-unroll.md:78](plans/window-unroll.md#L78)). |
| **Bubble** | A pipeline stage without a term (`i_valid = 0` in `pe_lane`). It moves along and changes nothing. A stall is different: `i_en = 0` freezes every stage. |
| **Result FIFO** | The 8 results between the core and the write FSM. The core stops when fewer than 3 places are free ([conv_engine_v2.vhd:316](../vhdl/src/compute-engine/conv_engine_v2.vhd#L316)). |
| **Writes in flight** | Writes issued and still waiting for their B. v1 has one. `conv_engine_v2` (v2, 4.1 and v3) also had one until 2026-12-15; since then it does not wait for B, and the master caps them at 8 (U9, built, passing in simulation). Write bursts arrive only with v4 (planned) ([window-unroll.md:107](plans/window-unroll.md#L107)). |
| **Line buffer** | Not built: 4.1 took the whole input map instead (I4). It would be BRAM holding FY input rows, so each input pixel is read from DDR once and reused by every window that covers it ([vhdl-modules.md:453](plans/vhdl-modules.md#L453)). It saves reads only when the pixel loops are outside k; v1 to v3 have k outermost ([input-buffers.md:115](plans/input-buffers.md#L115), [L144](plans/input-buffers.md#L144)). |
| **Input buffer (`input_buf`)** | Option A of [4.1](plans/vhdl-accelerator-tasks.md#L93), built in simulation ([input_buf.vhd](../vhdl/src/compute-engine/input_buf.vhd)): BRAM holding one layer's whole input map, filled from DDR with bursts before the core runs, read by the core with the same read contract as `weight_rom` ([input-buffers.md:82](plans/input-buffers.md#L82)). For v3 it also gives the whole word, `o_rd_word`, for `window_gen`. |
| **Fill** | Loading the input buffer (4.1 and v3) from DDR with multi-beat read commands ([input-buffers.md:95](plans/input-buffers.md#L95)). |
| **Cache size (`G_XBUF_BYTES`)** | Capacity of the input buffer, so the largest layer input that runs at one term per clock. 256 KB, decided in I5 ([input-buffers.md:226](plans/input-buffers.md#L226)). |
| **`G_XBUF`** | Boolean generic of `conv_engine_v2` and `conv_accel_top` ([conv_engine_v2.vhd:39](../vhdl/src/compute-engine/conv_engine_v2.vhd#L39)): false = weights in ROM only (v2), true = with the input buffer (4.1) ([decision I1](plans/input-buffers.md#L357)). |
| **`X_IDLE` .. `X_RUN`** | States of the input-buffer control in `conv_engine_v2` ([conv_engine_v2.vhd:104](../vhdl/src/compute-engine/conv_engine_v2.vhd#L104)): `X_HW`, `X_HWL`, `X_SUM` size the input (one channel block per clock), `X_GO` starts the core, `X_RUN` runs the fill and the layer. |
| **DDR fallback** | In 4.1 (I6): a layer too big for the input buffer runs with v2's per-term x reads, about 65 clocks per MAC on the Ultra96 ([input-buffers.md:249](plans/input-buffers.md#L249)). In v3 (U2) `window_gen` reads tap words from DDR instead, about 0.5 clocks per MAC for 3×3 ([window-unroll.md:145](plans/window-unroll.md#L145)). |
| **Row-band tiling** | Alternative to the fallback: load bands of input rows plus halo and run all k per band ([input-buffers.md:250](plans/input-buffers.md#L250)). |
| **Fill share** | Fill clocks over compute clocks of a layer, stride² / (beat bytes · K · FY · FX) ([input-buffers.md:316](plans/input-buffers.md#L316)). |
| **Staging FIFO** | Option O2: a 4 KB FIFO that packs the int32 results of the sequential output stream into beats and the beats into 256-beat write bursts ([input-buffers.md:287](plans/input-buffers.md#L287)). |
| **Accumulator** | The int32 register that sums the products of one output. Starts at the bias ([D2](plans/vhdl-accelerator-tasks.md#L37)). |
| **Term** | One iteration of the six loops `k, oy, ox, c, fy, fx` of `loop_nest`: one MAC. `conv_core_v1` shows the term's x, w and bias addresses and waits for `i_ce` ([conv_core_v1.vhd:26](../vhdl/src/compute-engine/conv_core_v1.vhd#L26)). In v1 a term takes 48 clocks on the board with an x and a w read ([full-burst-plan.md](full-burst-plan.md#L87)). In `conv_core_v3` (v3) a term is one input channel of a window: FY·FX MACs in one clock ([window-unroll.md:63](plans/window-unroll.md#L63)). |
| **`i_ce`** | Clock enable of `conv_core_v1`; 0 freezes the core like a BRAM with its enable low ([conv_core_v1.vhd:6](../vhdl/src/compute-engine/conv_core_v1.vhd#L6)). `conv_engine_v1` raises it only in `R_GO`, once all reads of the term are back ([conv_engine_v1.vhd:148](../vhdl/src/compute-engine/conv_engine_v1.vhd#L148)). |
| **Read round trip** | One read of `conv_engine_v1`, from its command handshake to its next command: 8 clocks in simulation with an ideal memory, 23 on the ZedBoard at 10 MHz (16 of them on the PS side). v1 needs 1.96 per MAC, one at a time, which gives its 47.2 clocks per MAC ([full-burst-plan.md](full-burst-plan.md#L11)). |

### Parallelism and stationarity

Definitions from the RADL lecture 01 notes (`01-radl-note.pdf`, not in the repo): sections 1.5 to 1.7 (deck 02,
slides 7 to 11) and the FPGA example in section 4.6 (deck 05, slide 9). The lecture wants projects to state their
classification in these terms explicitly.

Two separate aspects classify any layer implementation, on a CPU, GPU, FPGA or ASIC:

- **Parallelism:** which data is used in parallel and which serially, i.e. what is calculated first.
- **Stationarity:** where the inputs, weights and outputs are stored, i.e. which data is kept in the fastest memory
  and reused while the rest is streamed. Faster memory is smaller, so not everything fits.

Both follow from the loop order: changing the order of the nested loops changes which data is stationary and what
runs in parallel.

| Term | Meaning (lecture) |
|---|---|
| **Input parallel** | Each input value is used only once: take all weights that must be multiplied with it and compute all partial results of all outputs that need it. Goal: reduce input bandwidth. |
| **Weight parallel** | The same for weights: one weight value is used for as many partial results as possible. Goal: reduce weight bandwidth. |
| **Output parallel** | One output value is computed completely, using as many inputs and weights as needed; only then do you move on to the next output. No partial values are left over. Goal: reduce output bandwidth (storing results). It does not mean "several outputs at the same time". |
| **Input stationary** | Keep all inputs (e.g. the whole image) in the fastest memory possible (a cache on a CPU or GPU, SRAM or flip-flops on an FPGA or ASIC; BRAM for data as large as an input) and cycle through the weights and outputs as needed. Keeping the block input for the residual add (**Skip tensor**) is a separate matter. |
| **Weight stationary** | Keep the weights as close as possible to the processing elements, in the fastest memory, and cycle through all other data as needed. |
| **Output stationary** | Keep the outputs or partial results in fast memory, update them as fast as possible, and cycle through inputs and weights as needed. |
| **Output stationary + output parallel** | One output element is kept in a register (the fastest memory); everything needed for it is computed around it until it is complete; then it is written back. The lecture's FPGA example (deck 05, slide 9) is this: DSP multipliers, an adder tree and one flip-flop accumulator, with weights and inputs streamed in. |
| **Output parallel + input and output stationary** | Outputs are computed one after another and are not needed afterwards, so one register holds the current output. That leaves the fast memory free for all inputs; the rest is streamed around them. |

This design in these terms:

| Version | Classification | Why |
|---|---|---|
| v1 (`conv_engine_v1`, one `mac_int8`) | output stationary + output parallel | The current output sits in one int32 register (`s_acc`, [mac_int8.vhd:33-36](../vhdl/src/compute-engine/mac_int8.vhd#L33-L36)), starting at the bias. The loop order `k, oy, ox, c, fy, fx` ([loop_nest.vhd:55-75](../vhdl/src/compute-engine/loop_nest.vhd#L55-L75)) keeps it fixed while all C x FY x FX terms stream through; then it is written to DDR once, complete. Nothing else is stationary: every term reads its input and its weight from DDR again. |
| v2 (weights in ROM, simulation) | as v1, plus weight stationary | All weights sit in BRAM next to the MAC ([weight_rom.vhd](../vhdl/src/compute-engine/weight_rom.vhd)). Inputs still come from DDR, one per term. |
| 4.1 (plus `input_buf`, simulation) | output parallel + input and output stationary, plus weight stationary | The whole input map of a layer sits in BRAM ([input_buf.vhd](../vhdl/src/compute-engine/input_buf.vhd)), which the lecture calls an input-stationary design. It holds for layers up to 256 KB; a bigger one reads its inputs from DDR. Line buffers were planned but not built ([I4](plans/input-buffers.md#L360)). |
| v3 (4.2, simulation) | as 4.1 | One output element is still computed at a time, now with 9 products per clock: the lecture's FPGA example with DSPs, an adder tree and one accumulator ([pe_lane.vhd](../vhdl/src/compute-engine/pe_lane.vhd)). |
| v4 (4.3, planned) | as v3 in each of the 16 lanes | The 16 lanes share one window, so each input value feeds 16 outputs in the same clock: an input-parallel element, a mixed form in the lecture's terms ([spec](plans/architecture-spec.md#L85)). |

## Versions, layout and tests

| Term | Meaning |
|---|---|
| **v1, v2, 4.1, v3, v4** | The steps of the accelerator. v1: 1 MAC, everything from DDR. v2: weights in ROM (Roman). 4.1: v2 plus the input buffer (`G_XBUF`). v3: 4.2, 9 MACs (`G_WIN`). v4: 4.3, 16 lanes. **"v2" has two meanings:** the [task list](plans/vhdl-accelerator-tasks.md#L93) and the [perf model](plans/performance-model.md#L38) use it for all of 4.1, the code and the plans only for weights in ROM. The overview with frame times is in [window-unroll.md:9](plans/window-unroll.md#L9). |
| **Accelerator part, ARM part (of a frame)** | The two shares of the frame time `camus_accel` reports ([camus_accel.c:282-284](../c/camus_accel.c#L282-L284)). Accelerator part: CYCLES per frame divided by the PL clock. ARM part: the rest, the ARM's steps around the nine layer runs through the uncached DMA buffer. v3 on the ZedBoard at 100 MHz (2026-12-26): 53.1 ms and 122.5 ms of 175.6 ms, so the ARM part sets the frame time from v3 on ([v3-build-and-board-ubuntu.md section 10.1](v3-build-and-board-ubuntu.md#L255)). |
| **k, oy, ox, c, fy, fx** | The six loops of a conv: output channel, output row and column, input channel, kernel row and column. K, OH, OW, C, FY, FX are their sizes ([loop_nest.vhd:17](../vhdl/src/compute-engine/loop_nest.vhd#L17)). |
| **L, lanes of a layout (`in_lanes`, `out_lanes`)** | How many channels of one pixel lie next to each other in memory: 16, or 1 for the raw frame ([architecture-spec.md:31](plans/architecture-spec.md#L31)). Not the 16 compute lanes (`pe_lane`) of 4.3, although both are 16. |
| **Channel block (`cblk`, `kblk`)** | 16 channels stored together. `cblk` = c / L counts them on the input side, `kblk` = k / 16 on the output side. |
| **Output element** | One int32 result (k, oy, ox): the bias plus the sum over c, fy and fx. One frame has 263,424. |
| **Beat aligned** | An address that is a multiple of one AXI beat: 8 B on the ZedBoard, 16 B on the Ultra96. The fill needs it for `in_base`. |
| **Stem** | The first conv layer: 1 input channel (L = 1), 112 x 112, stride 2. It has 9 MACs per output element, so its writes cost about as much as its compute ([window-unroll.md:119](plans/window-unroll.md#L119)). |
| **Bit-exact** | Every int32 result equals the one of `quantize.py`. Each step has to be ([vhdl-accelerator-tasks.md:88](plans/vhdl-accelerator-tasks.md#L88)). |
| **Golden layers** | The nine conv layers of the network with exported inputs and results of a real frame (`build/export/golden/`, [software.md:107](software.md#L107)). |
| **Tiny layers** | `tiny_a` to `tiny_h`: small made-up shapes with random inputs, checked against a reference conv in the testbench ([tb_conv_engine_v1.vhd:87](../vhdl/tests/integration/tb_conv_engine_v1.vhd#L87)). They cover what the network lacks, for example C not a multiple of 16. `tiny_f` (5x5 kernel) and `tiny_g` (4 input lanes) run on v1 to 4.1 and must be refused by v3. `zero_c`, `zero_k`, `zero_h`, `zero_w`, `flat_y` and `flat_x` are empty layers, which every version must refuse; in `one_px` the kernel is exactly as large as the padded input, and it must run. |
| **Layer sequence (`tb_layer_sequence`)** | Test of v2, 4.1 and v3: different layers one after the other on one engine without a reset, with refused layers, misaligned input bases and layers from DDR in between ([tb_layer_sequence.vhd](../vhdl/tests/integration/tb_layer_sequence.vhd)). It finds state that one layer leaves behind for the next; the other testbenches repeat one layer. |
| **Regression, baseline** | Regression: all testbenches for one board, [run_axi_regression.sh](../vhdl/tests/run_axi_regression.sh). `--golden-xbuf` adds the nine golden layers on 4.1, `--golden-win` on v3; both print the cycles per frame, and `--golden-win` also runs the nine as a layer sequence. Every run compiles the block design wrapper of the board too. Baseline: its result before 4.2 starts ([window-unroll.md:158](plans/window-unroll.md#L158)). |
| **ROM images** | `w_rom.mem` and `b_rom.mem`, all conv weights and biases of the network in one file each, and `rom_map.txt` with every layer's offsets. Written by `python/export.py`, read at synthesis and in simulation ([weights-in-bram.md:57](plans/weights-in-bram.md#L57)). |
| **`weight_rom`** | The on-chip ROMs for weights (int8) and biases (int32), initialized from the ROM images ([weight_rom.vhd](../vhdl/src/compute-engine/weight_rom.vhd)). |
| **VERSION register** | Offset 0x44, read only: 0 = weights in DDR, 2 = weights in ROM ([accel_regs.h:25](../c/accel_regs.h#L25)). It does not tell v2, 4.1 and v3 apart (U8). |
| **STATUS.error** | Bit 2 of STATUS: the last layer had a bus error, a ROM offset out of range, no input or output (empty layer), or, in v3, a shape it does not support ([axi_lite_regs.vhd:8](../vhdl/src/interface/axi_lite_regs.vhd#L8)). |
| **Empty layer** | A layer without input or output: C, K, H or W = 0, or a kernel larger than the padded input. Every version (v1, v2, 4.1, v3) ends it at once with STATUS.error, without a read or a write (U13, since 2026-12-16, simulation only; `layer_empty` in [camus_pkg.vhd:58](../vhdl/src/camus_pkg.vhd#L58)). Older bitstreams do not check it and can write past the output buffer. |
| **Layer checks** | In every version: the empty layer. In v3 also: FY·FX > 9 (U1), `in_base` not beat aligned (U2) or L not 1 or 16 (U11) ends the layer at once with STATUS.error, without a read or a write ([window-unroll.md:92](plans/window-unroll.md#L92)). |
| **Perf model** | [perf_model.py](../tools/perf_model.py): computes clocks, DSP and BRAM per step from the layer shapes ([performance-model.md](plans/performance-model.md)). An estimate, not a measurement. |

## Network terms

| Term | Meaning |
|---|---|
| **Layer** | One convolution of the network, with its BN folded in: the unit the accelerator runs. One layer = one run: the ARM writes the layer registers, sets start and polls done ([axi-interfaces.md section 4](plans/axi-interfaces.md#L44)). ResNet-8 has 9 per frame: `stem`, `b1c1`, `b1c2`, `b2c1`, `b2c2`, `b2sc`, `b3c1`, `b3c2`, `b3sc` ([resnet8-diagram.md:65](resnet8-diagram.md#L65)). Each has its own line in `layers.txt` and its own `<name>_w.mem` and `<name>_b.mem`. **Not layers in this sense:** BN (folded offline), `b1skip` (only requant constants for the identity shortcut), global pool and `fc` (always on the ARM). Requant, ReLU and the residual add run on the ARM between layers until [step 4.6](plans/vhdl-accelerator-tasks.md#L98). From then on they are part of the conv layer's write-back, so a layer still has one start but also writes int8 instead of int32. "Per layer" in the plans (register writes, `CYCLES`, cache flush and invalidate, `S_w`, cycle estimate) means per such run. |
| **BN folding** | BatchNorm after a conv is, at inference, a fixed per-channel scale `s = gamma / sqrt(var + eps)` and offset. It is merged into the conv offline: `w' = w * s`, `b' = beta - mean * s` (`fold()`, [quantize.py:22](../python/quantize.py#L22)). The hardware only sees a conv with bias; there is no BN unit. |
| **Scale** | The real value one int8 step stands for: real = q x S. Every tensor has its own scale, chosen offline so its largest value maps to 127: weights `S_w = max|w| / 127` per layer ([quantize.py:66](../python/quantize.py#L66)), activations from calibration ([quantize.py:116](../python/quantize.py#L116)), the input frame `1/127` ([L117](../python/quantize.py#L117)), bias `S_in x S_w` so it adds straight into the accumulator ([L67](../python/quantize.py#L67)). Integers of different scales cannot be added or passed on directly. The hardware never sees a scale, only the ratios as m0 / shift. |
| **Calibration** | Running the float model on 256 training frames (`N_CALIB`) and recording the largest \|value\| of every activation tensor (`PCT` = 100, i.e. the maximum), which sets that tensor's scale ([quantize.py:113-L116](../python/quantize.py#L113-L116)). Done once, offline, after training (post-training quantization). |
| **Requant** | Moving an integer to another scale: `y = round(acc x M)`, with `M = S_in x S_w / S_out` after a conv, or `M = S_in / S_out` for the identity shortcut. In integers: `(acc * m0 + 2^(shift-1)) >> shift`, then clipped to 0..127 (ReLU) where the network has a ReLU. Python [quantize.py:74](../python/quantize.py#L74), VHDL [requant.vhd](../vhdl/src/compute-engine/requant.vhd#L2). On the ARM until [step 4.6](plans/vhdl-accelerator-tasks.md#L98). |
| **m0 / shift** | Integer form of the requant factor: `M ~ m0 / 2^shift`, `m0` 16 bit ([D6](plans/vhdl-accelerator-tasks.md#L41)), `shift` 16 to 26. One pair per conv plus `b1skip`, in `layers.txt` and `quant_pkg.vhd`; made by `multiplier()` ([quantize.py:55](../python/quantize.py#L55)). |
| **Shortcut (skip, residual connection)** | The second branch of a residual block, added to the main branch (`c1`, `c2`) before the final ReLU: `out = ReLU(c2(c1(x)) + S(x))` ([resnet8-diagram.md](resnet8-diagram.md#L63)). |
| **Identity shortcut** | `S(x) = x`, block 1 only, where input and output shapes match. No weights and no MACs, but x has a different scale, so it still needs its own requant (`b1skip`, [quantize.py:120](../python/quantize.py#L120)). |
| **1x1 conv shortcut (projection)** | `b2sc`, `b3sc`: a 1x1 stride-2 conv that brings the block input to the output's channel count and size. A full conv layer on the PE array, with weights and bias. |
| **Skip tensor** | The shortcut value used at the block output: the block input (block 1) or the shortcut-conv result (blocks 2, 3). It must stay in memory until `c2` of the block is done. Read by `skip_reader` from [step 4.6](plans/vhdl-accelerator-tasks.md#L98) ([vhdl-modules.md:625](plans/vhdl-modules.md#L625)). |

## Timing (Vivado)

| Term | Meaning |
|---|---|
| **Clock constraint (period)** | The clock period Vivado checks the design against, for example 10.000 ns for 100 MHz ([timing-100mhz-2026-12-08.md:15](timing-100mhz-2026-12-08.md#L15)). In the block design the PS7 block creates it for `clk_fpga_0` from the `FCLK_CLK0` setting. Timing is met only for that period: a build checked against 100 ns says nothing about 100 MHz. The clock the board really runs comes from the boot image or `set_rate`, not from the constraint ([vivado-block-design.md:115](plans/vivado-block-design.md#L115)). |
| **Slack** | Time to spare on one path: required time minus arrival time. Positive means the path is fast enough, negative means it is too slow. |
| **WNS / TNS** | Worst negative slack: the smallest setup slack over all paths; positive means every path meets the clock. Total negative slack: the sum of all negative setup slacks, 0 when nothing fails. Rough top clock = 1 / (period − WNS) ([timing-100mhz-2026-12-08.md:16](timing-100mhz-2026-12-08.md#L16), [L21](timing-100mhz-2026-12-08.md#L21)). |
| **WHS / THS (hold)** | The same for hold: a signal must not change too soon after the clock edge. Hold does not depend on the clock period, so a slower clock does not fix a hold failure ([timing-100mhz-2026-12-08.md:17](timing-100mhz-2026-12-08.md#L17)). |
| **Routed** | Design state after place and route: the wire delays are real. The timing of a synthesized design (before routing) only estimates them and is too optimistic ([timing-100mhz-2026-12-08.md:14](timing-100mhz-2026-12-08.md#L14)). |
| **Vivado timing vs. board result** | Met timing in Vivado says the PL logic is fast enough on paper. It is not a board result: the board clock, the PS side and the loaded bitstream are not part of it ([timing-100mhz-2026-12-08.md:5](timing-100mhz-2026-12-08.md#L5), [section 3](timing-100mhz-2026-12-08.md#L31)). |

## Vivado build

Terms of the first v3 build in Vivado (2026-12-26, [v3-build-and-board-ubuntu.md](v3-build-and-board-ubuntu.md)). They hold for every version's block design build unless the entry names one.

| Term | Meaning |
|---|---|
| **Module reference** | An RTL module placed directly in the block design, here the wrapper `conv_accel_bd_zed` ([vivado-block-design.md:49](plans/vivado-block-design.md#L49)). Vivado reads its ports without the packages, so the wrappers have literal port widths. In the netlist it sits under `design_1_i/conv_accel_bd_zed_0/U0`. |
| **Global / out of context (OOC) synthesis** | How Vivado synthesizes the blocks of a block design, set by `synth_checkpoint_mode` of `design_1.bd`. `None` (Global): everything in `synth_1`. `Hierarchical` (out of context per IP): each block in a run of its own, its netlist linked into `synth_1`. The v3 build uses Global ([v3-build-and-board-ubuntu.md:87](v3-build-and-board-ubuntu.md#L87)). |
| **Stub** | An empty module with only the ports of a block, read by `synth_1` when the block's netlist comes from elsewhere (`..._stub.vhdl` in the log). A stub of the accelerator in the `synth_1` log means its sources were not synthesized there ([v3-build-and-board-ubuntu.md:107](v3-build-and-board-ubuntu.md#L107)). |
| **Stale netlist** | A netlist of older sources that Vivado links instead of synthesizing the current ones. On 2026-12-26 it turned v3 sources into a v1 bitstream with a new date; the engine check catches it ([v3-build-and-board-ubuntu.md:107](v3-build-and-board-ubuntu.md#L107)). |
| **Incremental synthesis** | Vivado reuses the parts of an earlier synthesis (the reference checkpoint) whose sources did not change. Off for the v3 build: the copied project's reference lay in the old project's folder ([v3-build-and-board-ubuntu.md:87](v3-build-and-board-ubuntu.md#L87)). `AUTO_INCREMENTAL_CHECKPOINT 0` does not remove a fixed reference on the run; `INCREMENTAL_CHECKPOINT {}` does ([v3-build-and-board-ubuntu.md:271](v3-build-and-board-ubuntu.md#L349)). |
| **Implementation strategy** | The set of options Vivado's implementation runs with, a property of `impl_1`. The v3 build uses `Performance_ExplorePostRoutePhysOpt`, which adds physical optimization after routing, for the LUT nets of `window_gen` that the RTL fix left unchanged ([v3-build-and-board-ubuntu.md:257](v3-build-and-board-ubuntu.md#L335)). |
| **Stale `.bin`** | A `.bin` from an earlier build lying next to a new `.bit`. The board loads the `.bin`, so it runs the old build although the timing report is the new one. Seen on 2026-12-26: the rebuild wrote no `.bin`, and the export folder still held the one of the failing first build. Compare the times of `.bin` and `.bit` ([v3-build-and-board-ubuntu.md:271](v3-build-and-board-ubuntu.md#L349)). |
| **Synthesis top** | The top of `sources_1`: `design_1_wrapper` for the block design. With `conv_accel_bd_zed` as top Vivado synthesizes the accelerator alone, without the PS (`PS7 0` in the engine check). In project mode `synth_design -rtl -top X` also makes X the top; the first export script changed it that way on 2026-12-26 ([v3-build-and-board-ubuntu.md:125](v3-build-and-board-ubuntu.md#L125)). |
| **Engine check** | A Tcl line that counts `gen_v1.u_engine`, `gen_v2.u_engine`, `gen_core_v3.u_core`, `gen_xbuf.u_xbuf`, `u_rom`, RAMB36 and PS7 in the netlist, run before implementation. v3, synthesized 2026-12-26: 0, 1, 1, 1, 1, 96, 1 ([v3-build-and-board-ubuntu.md:15](v3-build-and-board-ubuntu.md#L15)). |
| **Bitstream header** | The first bytes of a `.bit`: design, Vivado version, part, build date and time, readable with `head -c 160` and `strings`. It tells which build a file is, not what the build contains. |
| **Byte-swapped `.bin`** | The format `/dev/xdevcfg` on the lab image loads (v3 board run, 2026-12-26): the raw bitstream of the `.bit` without its header, every 32-bit word byte-reversed, so the sync word reads `66 55 99 aa`. `bootgen -process_bitstream bin` writes it. Vivado's `write_bitstream -bin_file` does not: its `.bin` keeps the `.bit` order (`aa 99 55 66`). The v3 run used a swapped `.bin` made from the `.bit` with [tools/bit2bin.py](../tools/bit2bin.py#L1); whether the driver would also take Vivado's order was not tried ([v3-build-and-board-ubuntu.md section 10](v3-build-and-board-ubuntu.md#L218)). |
| **Export (`export_all`)** | [vivado_export_all.tcl](../tools/vivado_export_all.tcl): writes every report, netlist, the block design and the sources of a finished build to `exports/` next to the project folder ([v3-build-and-board-ubuntu.md:132](v3-build-and-board-ubuntu.md#L132)). |

## Plan references and codes

| Term | Meaning |
|---|---|
| **TD-1** | Marker on `G_MAX_OUTST` and `G_FIFO_BEATS`, read as "tunable". Not defined in the VHDL; confirm in the plan. |
| **A7, A11, A12** | Check IDs of run-time asserts in the AXI masters. A7: no write into a full FIFO. A11: the requester's `i_wlast` agrees with the command length ([axi_master_wr.vhd:371](../vhdl/src/interface/axi_master_wr.vhd#L371), simulation only). A12: a final-burst tag is there at every RLAST and every B, RID and BID are valid, no EXOKAY ([axi_master_rd.vhd:309](../vhdl/src/interface/axi_master_rd.vhd#L309)). |
| **F4, F5, F6** | Sections of the implementation plan of the AXI masters: FIFO contract, read master, write master. That plan is a local file, not in the repository. |
| **Options A, B, C (4.1 input side)** | A (chosen, I4): whole input map in BRAM. B: line buffer with the loop order oy → k → ox → c → fy → fx. C: line buffer with the loop order unchanged ([input-buffers.md:82](plans/input-buffers.md#L82), [L115](plans/input-buffers.md#L115), [L144](plans/input-buffers.md#L144)). |
| **I1 to I7** | Decisions of the input-buffer plan: I4 option A, I5 256 KB cache, I6 DDR fallback, I7 write bursts built together with 4.3 (4.2 brings 8 single-beat writes in flight, U9), all 2026-12-14 ([input-buffers.md:353](plans/input-buffers.md#L353)). |
| **U1 to U13** | Decisions of the 4.2 plan, 2026-12-14 to 2026-12-16 ([window-unroll.md:140](plans/window-unroll.md#L140)). U1: FY·FX > 9 ends with STATUS.error. U2: a layer over 256 KB reads tap words from DDR, a misaligned `in_base` is an error. U3: 9-byte weight read. U4: Olim owns 4.2. U5: `G_WIN` on `conv_engine_v2`, one core per build. U6: 128-bit `input_buf` words, one beat packer. U7: no separate stem path. U8: VERSION stays 2. U9: 8 writes in flight in every build. U10: `window_gen` has its own iterator and a lockstep assert. U11: `in_lanes` other than 1 and 16 is an error. U12: registers at the DSP inputs, after the products and after the tree. U13: an empty layer is an error in every version. U is used because W1 to W4 are already the weight plan's codes ([weights-in-bram.md:15](plans/weights-in-bram.md#L15)). |
| **S1, S2, S3** | Sweeps over layer sizes: map size, channels, fill share ([input-buffers.md:316](plans/input-buffers.md#L316)). |
| **O1, O2, O3** | Output-side options of 4.1, built together with 4.3 (I7): O1 an output buffer of one k-block, O2 the 4.3 loop order kblk → oy → ox → lane → c → fy → fx with a sequential write stream and a 4 KB staging FIFO, O3 single-beat writes with 8 in flight, the path 4.2 takes (U9) ([input-buffers.md:252](plans/input-buffers.md#L252)). |
