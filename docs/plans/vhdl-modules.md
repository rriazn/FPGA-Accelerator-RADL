# VHDL modules: purpose and interfaces

Companion to `architecture-spec.md` (behavior, layout, registers), `architecture-diagram.md` (block diagrams) and `vhdl-accelerator-tasks.md` (task IDs). All module names, port names and widths here are **proposals** to be fixed in task 0.3 and then kept stable, because testbenches and the other owner's code depend on them.

## Conventions

- **Naming (decided):** every port starts with `i_` (input) or `o_` (output), for example `i_clk`, `o_acc`. Every signal inside an architecture starts with `s_`, for example `s_acc`. Record fields (`cfg.c`) are not prefixed.
- `ieee.numeric_std` (`signed`/`unsigned`), no `std_logic_arith`. Synchronous logic, one clock `i_clk` (200 MHz, D5).
- **Reset (decided):** one port `i_rst`, **synchronous** and **active-high** (reset while `i_rst = '1'`), used by every module. Control state (valid flags, FSM states, counters) must always be reset. Datapath registers need not be, because the next valid input overwrites them; `mac_int8` resets its accumulator anyway, which is harmless and maps to the synchronous reset of the DSP48E2. AXI resets are active-low (`aresetn`), so `conv_accel_top` inverts the AXI reset once before it reaches the internal modules.
- **AXI bus ports (decided 2026-11-09):** the AXI4-Lite and AXI4 ports keep their standard lowercase names (`s_axi_*`, `m_axi_*`) without `i_`/`o_` prefixes, so Vivado recognizes the bundles (as in `axi_lite_regs` and `axi_ddr_master`).
- Between internal blocks: **valid/ready handshake** (a transfer happens in a cycle where `valid` and `ready` are both 1). Blocks that cannot stall (the PE pipeline) say so and use only `valid`.
- Common generics, defined once in `camus_pkg.vhd`: `LANES = 16`, `ACT_W = 8`, `ACC_W = 32`, `AXI_DATA_W` (64 on the ZedBoard, 128 on the Ultra96, derived from `BOARD`), `AXI_ADDR_W = 32`. Bus widths depend on the block design (D4); keep them as generics, not literals.
- Addresses to the AXI master are **byte addresses**. Element addresses (from the layout formula in the spec) are converted to byte addresses in `addr_gen`.
- Each module gets a testbench against the golden vectors (task 0.5) as noted per module.

## Module overview

**Decided:** synthesizable modules related to the compute engine go in `vhdl/src/compute-engine/` (file names below are relative to it). Simulation-only files and testbenches go in `vhdl/tests/`, packages go in `vhdl/src/`.

| Module | File | Used in | Task | Owner area |
|---|---|---|---|---|
| `camus_pkg` | `camus_pkg.vhd` | all | 0.3 | Core, Sys |
| `axi_lite_regs` | `../interface/axi_lite_regs.vhd` | v1, target | 1.4 | Sys |
| `layer_setup` | `layer_setup.vhd` | v1, target | 1.3 | Core |
| `loop_nest` | `loop_nest.vhd` | v1 | 1.3 | Core |
| `addr_gen` | `addr_gen.vhd` | v1, target | 1.3 | Core |
| `axi_master_rd` | `../interface/axi_master_rd.vhd` | v1, target | 2.3 | Core, Sys |
| `axi_master_wr` | `../interface/axi_master_wr.vhd` | v1, target | 2.3 | Core, Sys |
| `axi_ddr_master` (both masters, one `m_axi` bundle) | `../interface/axi_ddr_master.vhd` | v1, target | 2.3 | Sys |
| `axi_skid`, `sync_fifo` (inside the masters) | `../interface/axi_skid.vhd`, `../interface/sync_fifo.vhd` | v1, target | 2.3 | Sys |
| `axi_pkg` (AXI constants, per-board limits, burst split rule) | `../axi_pkg.vhd` | v1, target | 2.3 | Sys |
| `mac_int8` | `mac_int8.vhd` | v1 | 1.1 | Core |
| `conv_engine_v1` | `conv_engine_v1.vhd` | v1 | 2.1 | Core |
| `conv_engine_v2` | `conv_engine_v2.vhd` | v2, v3 with `G_WIN` | 4.1, 4.2 | Core |
| `conv_core_v3` | `conv_core_v3.vhd` | v3 (`G_WIN`) | 4.2 | Core |
| `conv_accel_top` | `../conv_accel_top.vhd` | v1, target | 2.3 | Core, Sys |
| `weight_rom` | `weight_rom.vhd` | v2, v3 (9-byte read) | 4.1, 4.2 | Core |
| `input_buf` | `input_buf.vhd` | v2 with `G_XBUF`, v3 | 4.1 | Core |
| `weight_store` | `weight_store.vhd` | target (4.3) | 4.1 | Core |
| `weight_loader` | `weight_loader.vhd` | target (4.3) | 4.1 | Core |
| `line_buffer` | `line_buffer.vhd` | not built (4.1 took option A) | 4.1 | Core |
| `window_gen` | `window_gen.vhd` | v3, target | 4.2 | Core |
| `pe_lane` | `pe_lane.vhd` | v3, target | 4.2 | Core |
| `pe_array` | `pe_array.vhd` | target | 4.3, 4.4 | Core |
| `layer_sequencer` | `layer_seq.vhd` | target | 4.1 to 4.3 | Core |
| `requant` | `requant.vhd` | 4.6 | 1.2 | Core |
| `writeback` | `writeback.vhd` | target, 4.6 | 1.5 | Core |
| `skip_reader` | `skip_reader.vhd` | 4.6 | 1.5 | Core |
| simulation only: `axi_mem_model`, `golden_io`, testbenches | `vhdl/tests/` | all | 0.5, 2.2 | Core, Pipe |

"v1" = hardware baseline (Phase 2). "target" = steps 4.1 to 4.4. "4.6" = Fusion. A module used in v1 is reused by the later versions unless a row says otherwise (`conv_engine_v1` is replaced by `layer_sequencer` + `pe_array`).

---

## Shared

### `camus_pkg`

Constants, types and helper functions shared by all modules. The current version is `vhdl/src/camus_pkg.vhd`.

```vhdl
constant LANES : natural := 16;
constant TAPS : natural := 9; -- MACs per lane and clock (4.2)
constant ACT_W : natural := 8;
constant ACC_W : natural := 32;
constant MULT_W : natural := 16; -- D6
subtype act_t is signed(ACT_W-1 downto 0);
subtype acc_t is signed(ACC_W-1 downto 0);

type layer_cfg_t is record -- written by the ARM through axi_lite_regs
  c, k, h, w : natural; -- input channels, output channels, input size
  fy, fx : natural range 1 to 7;
  stride, pad : natural range 0 to 7;
  in_lanes, out_lanes : natural range 1 to LANES; -- L of the layout (1 or 16)
  in_base, w_base, b_base, out_base : unsigned(AXI_ADDR_W-1 downto 0);
  -- 4.6 only: m0, shift, relu_en, skip_en, skip_base, skip_m0, skip_shift
end record;

function out_dim(i, f, s, p : natural) return natural; -- (i + 2p - f) / s + 1
function elem_addr(c, y, x, h, w, l : natural) return natural; -- the layout formula, l = lanes (VHDL is case-insensitive, so not "lanes")
function layer_empty(cfg : layer_cfg_t) return boolean; -- a size of 0, or a kernel larger than the padded input; the engines refuse it
```

Ranges (kernel and stride limits) are open; 3x3 and 1x1 with stride 1 and 2 are the minimum.

---

## Control and interface

### `axi_lite_regs` (task 1.4)

AXI4-Lite slave. Holds the layer registers of the spec (section 4), decodes writes into `o_cfg`, pulses `o_start`, and exposes status and the cycle count.

```vhdl
entity axi_lite_regs is
  generic (
    G_ADDR_W : natural := 8; -- byte address bits of the register space, at least 7
    G_VERSION : natural range 0 to 255 := 0 -- value of the read only VERSION register at 0x44
  );
  port (
    i_clk, i_rst : in std_logic;
    -- AXI4-Lite slave: s_axi_awaddr/awvalid/awready, wdata/wstrb/wvalid/wready,
    -- bresp/bvalid/bready, araddr/arvalid/arready, rdata/rresp/rvalid/rready
    -- to the accelerator
    o_cfg : out layer_cfg_t;
    o_start : out std_logic; -- one-cycle pulse when CTRL.start is written
    o_soft_rst : out std_logic;
    i_busy, i_done, i_error : in std_logic; -- shown in STATUS; done sticky until next start
    i_cycles : in unsigned(31 downto 0) -- shown in CYCLES
  );
end entity;
```

Writing `start` while `busy` sets `error` and is not forwarded. `done` is cleared on `start`. Layer registers are locked while `i_busy` is 1. Register map in `axi-interfaces.md` section 6. `VERSION` (0x44, read only, writes answered OKAY and ignored) is 0 for the DDR engine and 2 for the ROM engine, so one driver can tell the bitstreams apart. Implemented as `vhdl/src/interface/axi_lite_regs.vhd` (generics `G_ADDR_W`, default 8, and `G_VERSION`, default 0) with the testbench `vhdl/tests/unit/interface/tb_axi_lite_regs.vhd`. No `o_irq` in this version, polling only.

### `conv_accel_top` (task 2.3)

Top level of the IP: clock, reset, the AXI-Lite slave and the AXI master port. Instantiates the modules of the active version. Implemented as `vhdl/src/conv_accel_top.vhd` with the end to end testbench `vhdl/tests/integration/tb_conv_accel_top.vhd` (simulation only, not yet synthesized).

```vhdl
entity conv_accel_top is
  generic (
    G_LITE_ADDR_W : natural := 8; -- byte address bits of the register space, at least 7
    G_ID_W : positive := 2; -- AXI ID bits of the master port
    G_FIFO_DEPTH : natural := 8; -- result fifo of the engine
    G_ENGINE : natural range 1 to 2 := 1; -- 1 = conv_engine_v1 (weights in DDR), 2 = conv_engine_v2 (weights in ROM)
    G_W_INIT, G_B_INIT : string := ""; -- v2: paths of w_rom.mem and b_rom.mem
    G_W_BYTES, G_B_WORDS : positive := 1; -- v2: W_ROM_BYTES and B_ROM_WORDS of quant_pkg
    G_XBUF : boolean := false; -- v2: input buffer (input_buf), see conv_engine_v2
    G_XBUF_BYTES : positive := 262144; -- v2: input buffer capacity, a power of two
    G_WIN : boolean := false; -- v3: 9 MACs per clock, see conv_engine_v2; needs G_XBUF
    G_RD_FIFO_BEATS : positive := 128 -- read response fifo and credit pool of axi_ddr_master
  );
  port (
    aclk, aresetn : in std_logic; -- AXI names, the active-low reset is inverted once inside
    -- s_axi_* : AXI4-Lite slave, G_LITE_ADDR_W address bits, 32 bit data (ARM control)
    -- m_axi_* : AXI4 master, AXI_ADDR_W / AXI_DATA_W wide (DDR access, one bundle with read and write channels)
  );
end entity;
```

Instances: `axi_lite_regs` (`o_cfg`, `o_start`, status and cycles in and out; its `G_VERSION` is 0 for `G_ENGINE = 1` and 2 for `G_ENGINE = 2`), `conv_engine_v1` or `conv_engine_v2` picked by an if-generate on `G_ENGINE`, and `axi_ddr_master` with one read stream. The ROM generics are ignored for v1. The two block design wrappers (`conv_accel_bd_zed`, `conv_accel_bd`) pass `G_ENGINE => 2` with the sizes of `quant_pkg` and the bare file names `w_rom.mem` and `b_rom.mem` (whether Vivado finds them is task 7 of [weights-in-bram.md](weights-in-bram.md)). There is no `o_irq`, the ARM polls STATUS. The ports have no `i_`/`o_` prefix and the clock and reset are `aclk` and `aresetn`, following the AXI naming rule above.

**Soft reset is not wired.** `axi_lite_regs` produces an `o_soft_rst` pulse, but the top leaves it open: the masters have no drain logic yet ([axi-ddr-master.md TD-3](axi-ddr-master.md#td-3-soft-reset-while-a-burst-is-in-flight)), so resetting the engine with bursts in flight could hand stale data to its next command. A soft reset write therefore only clears done and error in the registers. A hung layer is recovered by resetting the whole PL until TD-3 is paid.

The testbench plays the ARM through the AXI-Lite port only, with the `axi_mem_model` behind the master port. It runs the tiny layers (and the golden layers with `-gG_LAYER=<name>`), twice on one instance, with optional SLVERR injection (`-gG_ERR`), for either engine (`-gG_ENGINE=2`, with `-gG_ROM_ERR=1..4` for ROM offset errors). It checks the reset values, the VERSION register, start clearing done and error, the lock of the layer registers while busy, sticky done and error, CYCLES, every result word, and the number of reads and writes on the bus. It is part of `tests/run_axi_regression.sh`.

### `loop_nest` (task 1.3, v1)

Runtime-bounded nested counters that step through the iteration space of a layer. Generic "odometer" with a handshake.

```vhdl
entity loop_nest is
  port (
    i_clk, i_rst : in std_logic;
    i_cfg : in layer_cfg_t;
    i_oh, i_ow : in natural; -- output size from layer_setup
    i_start : in std_logic;
    i_step : in std_logic; -- advance to the next iteration
    o_k, o_oy, o_ox, o_c, o_fy, o_fx : out natural; -- current indices, innermost loop is fx
    o_at_max : out std_logic_vector(5 downto 0); -- index at its last value: 0 fx, 1 fy, 2 c, 3 ox, 4 oy, 5 k
    o_first_mac, o_last_mac : out std_logic; -- first / last iteration of the current output element
    o_last_output : out std_logic; -- last output element of the layer
    o_running : out std_logic
  );
end entity;
```

Order for v1: `k, oy, ox, c, fy, fx` (output element outermost, so the accumulator completes before the next). The target design replaces this with `layer_sequencer`.

Behavior (implemented in `loop_nest.vhd`, tested by `tb_loop_nest.vhd`): `i_start` is ignored while running. The loop limits (`OH`, `OW` from `i_oh`/`i_ow`, and `k`, `c`, `fy`, `fx`) are latched at start, so the inputs may change during the run. `loop_nest` does not divide: `OH` and `OW` come from `layer_setup` (changed 2026-11-20, [addr-gen-rewrite.md](addr-gen-rewrite.md)). `o_at_max` shows which indices are at their last value; the lowest 0 bit is the loop that advances on the next step, and `addr_gen` follows it. The outputs show the term that has not been accepted yet; with `i_step = 1` the nest advances at the next clock edge, with `i_step = 0` it waits. `o_first_mac`, `o_last_mac` and `o_last_output` are 0 while `o_running = 0`. The config must be valid (all sizes at least 1, `h + 2*pad >= fy`), otherwise the natural subtraction fails.

### `layer_setup` (task 1.3)

Per-layer setup at the start of a layer (`layer_setup.vhd`, added 2026-11-20, see [addr-gen-rewrite.md](addr-gen-rewrite.md)). Latches `i_cfg`, computes `OH` and `OW` by repeated subtraction, then the step constants of `addr_gen` (`addr_const_t` in `camus_pkg`), one registered multiplication per clock.

```vhdl
entity layer_setup is
  port (
    i_clk, i_rst : in std_logic;
    i_cfg : in layer_cfg_t;
    i_start : in std_logic; -- ignored while busy
    o_busy : out std_logic;
    o_done : out std_logic; -- one clock, o_cfg and o_const hold until the next start
    o_cfg : out layer_cfg_t; -- i_cfg as latched at start
    o_const : out addr_const_t -- oh, ow and the address steps
  );
end entity;
```

`o_done` comes `max(OH, OW) + 4` clocks after the edge that takes `i_start` (at most 60 for ResNet-8). The config must be valid (all sizes at least 1, `h + 2*pad >= fy`, `w + 2*pad >= fx`); the engines check this at start with `layer_empty`. The unit testbench is `vhdl/tests/unit/compute-engine/tb_layer_setup.vhd`: the ResNet-8 shapes, corner cases and 500 random configs (lanes 1 to 16, strides and pad up to 7, random bases), the exact setup length, the latched config, a start while busy and a reset in the middle.

### `addr_gen` (task 1.3)

Address generation with running pointers (rewritten 2026-11-20, [addr-gen-rewrite.md](addr-gen-rewrite.md); the first version computed every address from the indices in one clock and limited v1 to 10 MHz). Each step adds a per-layer constant from `layer_setup` to the pointer of the loop that advances, and the pointers of the inner loops take the same value. No division and no multiplication per clock. Implements the layout formula with any L from 1 to 16, symmetric zero padding and stride.

```vhdl
entity addr_gen is
  generic ( G_WIN : boolean := false ); -- v3: one term per kernel, the c step of o_w_addr is fy*fx
  port (
    i_clk, i_rst : in std_logic;
    i_cfg : in layer_cfg_t; -- latched config from layer_setup
    i_const : in addr_const_t; -- steps from layer_setup
    i_start : in std_logic; -- the i_start of loop_nest, only while it is idle
    i_step : in std_logic; -- the i_step of loop_nest, only while it runs
    i_at_max : in std_logic_vector(5 downto 0); -- o_at_max of loop_nest
    o_x_addr : out unsigned(AXI_ADDR_W-1 downto 0); -- byte address of x[c][iy][ix]
    o_x_valid : out std_logic; -- 0 if (iy, ix) is outside the input: use 0, no read
    o_w_addr : out unsigned(AXI_ADDR_W-1 downto 0); -- byte address of w[k][c][fy][fx]
    o_b_addr : out unsigned(AXI_ADDR_W-1 downto 0); -- byte address of bias[k]
    o_out_addr : out unsigned(AXI_ADDR_W-1 downto 0) -- byte address of acc[k][oy][ox] (int32, layout with out_lanes)
  );
end entity;
```

The pointers are registers that move on the same edges as `loop_nest`, so the outputs belong to the term `loop_nest` shows and `conv_core_v1` keeps its pipeline. Padding is found from running `iy = oy*stride - pad + fy` and `ix` (compares only). When `o_x_valid = 0` (padding) `o_x_addr` is not meaningful and must not be used. Weights are the plain `[K][C][FY][FX]` array and the bias and output are int32 (4 bytes). The unit testbench `vhdl/tests/unit/compute-engine/tb_addr_gen.vhd` drives the real `layer_setup` and `loop_nest` and compares every term, stalled cycles included, with the old formulas (`elem_addr`, `out_dim`): the stem and the two shortcut layers in full, reduced versions of the other layers with partial channel blocks, 400 random layers (lanes 1 to 16, strides up to 4, random bases, `in_base = 0` so the start pointer wraps), hand computed offsets, every output slot written once, and a reset in the middle of a layer.

### `axi_master_rd` and `axi_master_wr` (task 2.3)

Read and write channels of the AXI master, with a simple command interface so the engine does not deal with AXI details. v1 uses single-beat commands. Bursts (`len > 1`) are added with the line buffers in 4.1.

**Implemented (2026-11-09)** in `vhdl/src/interface/` as `axi_master_rd`, `axi_master_wr` and the wrapper `axi_ddr_master`. The entities below are the original proposal; the implemented ones differ: several read streams with one ARID each, flattened per-stream buses, beat-aligned addresses, `i_cmd_len` is the whole transfer (up to 256 beats) and the master splits it into bursts, several commands in flight. Specification: [axi-ddr-master.md](axi-ddr-master.md).

```vhdl
entity axi_master_rd is
  port (
    i_clk, i_rst : in std_logic;
    i_cmd_valid : in std_logic; o_cmd_ready : out std_logic;
    i_cmd_addr : in unsigned(AXI_ADDR_W-1 downto 0); -- byte address, beat aligned
    i_cmd_len : in unsigned(7 downto 0); -- beats minus 1 (0 in v1)
    o_rsp_valid : out std_logic; i_rsp_ready : in std_logic;
    o_rsp_data : out std_logic_vector(AXI_DATA_W-1 downto 0);
    o_rsp_last : out std_logic;
    o_rsp_error : out std_logic -- AXI RRESP /= OKAY
    -- m_axi_ar* and m_axi_r* signals
  );
end entity;

entity axi_master_wr is
  port (
    i_clk, i_rst : in std_logic;
    i_cmd_valid : in std_logic; o_cmd_ready : out std_logic;
    i_cmd_addr : in unsigned(AXI_ADDR_W-1 downto 0);
    i_cmd_len : in unsigned(7 downto 0);
    i_wdata_valid : in std_logic; o_wdata_ready : out std_logic;
    i_wdata : in std_logic_vector(AXI_DATA_W-1 downto 0);
    i_wstrb : in std_logic_vector(AXI_DATA_W/8-1 downto 0); -- byte enables: v1 writes 4 bytes inside a wide beat
    i_wlast : in std_logic;
    o_done : out std_logic; -- write response received
    o_error : out std_logic -- AXI BRESP /= OKAY
    -- m_axi_aw*, m_axi_w* and m_axi_b* signals
  );
end entity;
```

The two entities share the `m_axi` port bundle at the top level. No burst may cross a 4 KB boundary (AXI rule); the master splits every command at 4 KB boundaries and at the board's burst limit (decided 2026-11-09), so requesters never need the rule.

---

## v1 compute

### `mac_int8` (task 1.1)

Signed int8 x int8 multiply-accumulate into an int32 accumulator, written so the synthesizer infers a DSP48E2 (multiplier, adder and accumulator register in one block). `i_rst` clears the accumulator and `o_acc_valid`. The accumulator is cleared although `i_first` would overwrite it anyway, which is harmless and maps to the DSP's synchronous reset.

```vhdl
entity mac_int8 is
  generic ( PIPE : natural := 1 ); -- extra pipeline registers (4.4), optional for v1
  port (
    i_clk, i_rst : in std_logic;
    i_en : in std_logic; -- consume a, b this cycle
    i_first : in std_logic; -- start a new sum: acc <= bias + a*b
    i_last : in std_logic; -- this term completes the sum
    i_bias : in acc_t;
    i_a, i_b : in act_t; -- x and w, signed
    o_acc : out acc_t; -- running sum
    o_acc_valid : out std_logic -- one cycle, o_acc holds a completed sum
  );
end entity;
```

Latency is one clock: `o_acc` and `o_acc_valid` change on the edge that consumes the inputs. `o_acc_valid` is registered `i_en and i_last`, so it is 1 for exactly one cycle after the last term, and 0 when `i_en = 0`. The unit testbench is `vhdl/tests/unit/compute-engine/tb_mac_int8.vhd`. Bit-exact: int32 wrap-around must not occur for valid layers (observed |acc| < 2^17, see spec section 5).

### `conv_core_v1` (task 2.1, first part)

The engine core with plain synchronous memory ports instead of AXI: `loop_nest`, `addr_gen` and `mac_int8` wired together (`conv_core_v1.vhd`). The memories sample the addresses at a clock edge and return the data in the next cycle. The flags of each term (`first`, `last`, padding, last output, output address) travel through the same pipeline stages as its data, so they reach the MAC together with it. A layer starts with `layer_setup` (`max(OH, OW) + 5` clocks without terms, `i_cfg` is latched at start), then the result appears two cycles after the last term (cycles = setup + MACs + 2) and is written as int32 together with its address. `o_x_rd` is 0 for padding positions, where the input must not be read and the MAC gets 0; the testbench memory returns poison data in that case. `o_b_rd` is 1 only on the first term of an output element, the one term where the MAC uses the bias, so the wrapper reads the bias once per output element (the testbench returns poison otherwise). **Stalling (proposal, to be agreed with the system owner):** `i_ce` is a clock enable for the whole core. With `i_ce = 0` nothing moves (loop counters, pipeline stages and MAC all hold), so the wrapper can wait for slow memory. The read ports behave like a BRAM with an enable: with `i_ce = 1` the address is sampled and the data appears in the next cycle; with `i_ce = 0` the data inputs must keep the value of the last enabled cycle. For a slow memory the wrapper fetches the data for the addresses on the ports (they are stable while `i_ce = 0`), latches it, then raises `i_ce` for one cycle. `o_term_valid` says the addresses belong to a real term; it is 0 while idle and during the two flush cycles after the last term, where the wrapper can keep `i_ce = 1`. `o_out_we` is a one-cycle strobe that cannot be stalled, at most one per enabled cycle, so the write side needs a small FIFO and drops `i_ce` before it is full. `o_cycles` counts all clocks while busy, stalled ones included. The testbench stalls randomly (`G_STALL`, `G_MAX_STALL`) and the results stay bit-exact.

`conv_engine_v1` below wraps this core with the AXI master. The integration test is `vhdl/tests/integration/tb_conv_core_v1.vhd`, which runs a layer from the golden vectors and compares every accumulator.

### `conv_engine_v1` (task 2.1)

Adapter between `conv_core_v1` (BRAM-like ports, `i_ce` stall) and the command interface of `axi_master_rd` and `axi_master_wr`. File `conv_engine_v1.vhd`, testbench `vhdl/tests/integration/tb_conv_engine_v1.vhd`.

```vhdl
entity conv_engine_v1 is
  generic ( G_FIFO_DEPTH : natural := 8 ); -- result fifo, at least 4
  port (
    i_clk, i_rst : in std_logic;
    i_cfg : in layer_cfg_t;
    i_start : in std_logic;
    o_busy, o_done, o_error : out std_logic; -- done and error are one clock pulses, error together with done
    o_cycles : out unsigned(31 downto 0); -- start to done, write drain included
    -- axi_master_rd: o_rd_cmd_valid/addr/len, i_rd_cmd_ready, i_rd_rsp_valid/data/last/error, o_rd_rsp_ready
    -- axi_master_wr: o_wr_cmd_valid/addr/len, i_wr_cmd_ready, o_wr_data_valid/data/strb/last, i_wr_data_ready, i_wr_done, i_wr_error
  );
end entity;
```

**Read side.** A state machine per MAC term: it latches the addresses on the core ports, then reads `x` (not at padding positions), `w` and the bias (only when `o_b_rd`), one command at a time, and waits for each response. It picks the byte (or the 32 bit word) out of the beat with the low address bits, latches the three values, and gives the core one `i_ce` pulse; at that edge the latched values move to the core's data inputs. While the core has no term (idle, flush) `i_ce` stays 1.

**Write side.** The core's result strobes go into a fifo of address and data. A second state machine takes one entry at a time: command and data are presented together (each drops when accepted), then it waits for `i_wr_done`. The int32 is placed in its lane of the beat, `wstrb` marks those 4 bytes, `len` is 0 and `wlast` is 1. `i_ce` is held back while the fifo has fewer than 3 free places (one strobe is visible, one more can follow from the current `i_ce`).

**Done and error.** `o_done` comes after the core is done, the fifo is empty and the last write response has arrived, so the ARM never reads stale DDR. A response with an error sets a flag that is reported as an `o_error` pulse together with `o_done`; v1 does not abort, the layer runs to the end. The flag is cleared at the next start. `o_busy` rises one clock after `i_start`, which is what `axi_lite_regs` assumes.

**Empty layer** (2026-12-16, U13 in [window-unroll.md](window-unroll.md)). If `layer_empty(i_cfg)` is true at `i_start`, the core does not start: `o_done` and `o_error` come one clock after `o_busy`, without a read or a write. `conv_engine_v2` does the same in every build.

**Assumptions about the masters (proposal, to agree with the master owner).**
- One command at a time on each channel, responses in order (so there is no tag or ordering question). The masters themselves allow several commands in flight; `conv_engine_v1` still issues one at a time.
- `i_cmd_addr` is beat aligned; the engine aligns it itself, so a master that aligns again is fine.
- `o_rd_rsp_ready` is 1 only while the engine waits for a response, a response is held until it is accepted.
- `i_wr_error` is only looked at together with `i_wr_done`, and `i_rd_rsp_error` together with `i_rd_rsp_valid`.
- Command and write data may be presented at the same time and accepted in any order.

**Speed.** A MAC takes about 8 clocks with a master that answers in the cycle after the command, and about 12 with a few clocks of latency (all reads are sequential and there is one term at a time). That is the baseline, the later steps remove it with line buffers, bursts and the PE array.

### `conv_engine_v2` (4.1, weights in ROM)

`conv_engine_v1` with the weight and bias reads replaced by `weight_rom` (plan: [weights-in-bram.md](weights-in-bram.md)). File `conv_engine_v2.vhd`, same testbench as v1 (`tb_conv_engine_v1 -gG_ENGINE=2`). Ports as `conv_engine_v1`, plus generics `G_W_INIT`, `G_B_INIT`, `G_W_BYTES`, `G_B_WORDS` that go to `weight_rom` (no defaults, the wrappers pass `quant_pkg` values). `i_cfg.w_base` and `i_cfg.b_base` are **byte offsets into the ROMs** (`rom_map.txt`), not DDR addresses; `in_base` and `out_base` stay DDR addresses.

- **Read side:** states `R_IDLE`, `R_X_CMD`, `R_X_RSP`, `R_GO`, one DDR read per term and none at padding positions. `weight_rom` gets the core's `o_w_addr`, `o_b_addr` and `i_en => s_ce`, its outputs go straight to the core's `i_w_data` and `i_b_data`: the core's port contract is the BRAM contract, so nothing is latched.
- **Padding fast path:** in `R_IDLE` a term with `o_term_valid = 1` and `o_x_rd = 0` gets `i_ce` at once (if the result fifo allows). That term can be the bias term of an output element, the ROM is enabled by the same `i_ce`, so the bias is still read.
- **Range error (proposal):** at a clock with `i_ce = 1` and `o_term_valid = 1`, `s_err` is set if `o_w_addr >= G_W_BYTES`, or if `o_b_rd = 1` and the bias address is not word aligned or `>= 4 * G_B_WORDS`. The ROM reads 0 there, the layer runs to the end and `o_error` comes with `o_done`, as for a bus error in v1.
- **Result fifo, done, cycle count:** unchanged. The write side overlaps since 2026-12-15, see *Writes in flight* below.
- **Input buffer, `G_XBUF = true`** (option A of 4.1, plan: [input-buffers.md](input-buffers.md)). Generics `G_XBUF : boolean := false` and `G_XBUF_BYTES : positive := 262144`; with `G_XBUF = false` the engine is the one above.
  - At start the engine latches `i_cfg` and sizes the input in states `X_HW`, `X_HWL`, `X_SUM`: ceil(c / in_lanes) · in_lanes · h · w bytes, one channel block per clock, no division.
  - If the input fits `G_XBUF_BYTES` and `in_base` is beat aligned, the layer runs from `input_buf`:
    - in `X_GO` the core starts with the latched config and `in_base = 0`, so its x addresses are buffer offsets;
    - in `X_RUN` the fill reads ceil(bytes / beat) beats from `in_base` in commands of up to 256 beats, written in order into the buffer;
    - the core gets `i_ce = 1` whenever the result fifo has room, once the last beat is in. `input_buf` takes the core's `o_x_addr` with the same `i_ce` as `weight_rom`, so x, w and bias of a term arrive together.
  - Otherwise (**DDR fallback**) the layer runs with the per-term x reads above. The core start is still delayed by the sizing clocks.
  - A read error during the fill sets the error flag like any bus error.
  - Tested by `tb_conv_engine_v1`, `tb_conv_engine_axi` and `tb_conv_accel_top` with `-gG_ENGINE=2 -gG_XBUF=true`: the fill beats and bursts are counted, and the fallback is forced with `-gG_XBUF_BYTES=64` or `-gG_IN_OFF=3`.
- **3×3 window, `G_WIN = true`** (v3, built: [window-unroll.md](window-unroll.md)). It needs `G_XBUF = true`.
  - The build has one core, `conv_core_v3`, 9 taps per clock. `conv_core_v1` and the `R_X_*` path are only in builds without `G_WIN` (U5).
  - A layer over `G_XBUF_BYTES` runs on the same core: `window_gen` reads its tap words from DDR (U2).
  - FY·FX > 9 (U1), a misaligned `in_base` (U2) or `in_lanes` other than 1 and 16 (U11) ends at once with STATUS.error, no reads and no writes.
  - On the ZedBoard a beat packer joins two read beats into one 128-bit word, for the fill and for the DDR path (U6).
- **Writes in flight** (4.2, U9, built), in every build: the write FSM (`W_IDLE`, `W_SEND`) sends the next result without waiting for B, and `s_open` counts the writes without a response. The master issues at most 8 bursts that wait for B.

---

## Target design (steps 4.1 to 4.4)

### `weight_rom` (4.1, v2)

Plain on-chip ROMs for all conv weights (int8, byte addressed) and biases (int32, word addressed), initialized at synthesis from `w_rom.mem` and `b_rom.mem` of `export.py` (plan: [weights-in-bram.md](weights-in-bram.md)). The ports follow the BRAM contract of `conv_core_v1`, so the core's `o_w_addr`, `o_b_addr` and `i_ce` connect directly and the outputs go straight to `i_w_data` and `i_b_data`. File `weight_rom.vhd`, testbench `vhdl/tests/unit/compute-engine/tb_weight_rom.vhd`, which reads the reference image with `vhdl/tests/models/rom_image_pkg.vhd`.

```vhdl
entity weight_rom is
  generic (
    G_W_INIT : string; -- path of w_rom.mem
    G_B_INIT : string; -- path of b_rom.mem
    G_W_BYTES : positive; -- W_ROM_BYTES from quant_pkg
    G_B_WORDS : positive -- B_ROM_WORDS from quant_pkg
  );
  port (
    i_clk : in std_logic;
    i_en : in std_logic; -- 1 samples both addresses, 0 holds both outputs
    i_w_addr : in unsigned(AXI_ADDR_W-1 downto 0); -- byte offset
    i_b_addr : in unsigned(AXI_ADDR_W-1 downto 0); -- byte offset, bits 1:0 ignored
    o_w_data : out act_t; -- clock after i_en, 0 if i_w_addr >= G_W_BYTES
    o_w9_data : out std_logic_vector(TAPS*ACT_W-1 downto 0); -- same clock, byte t is the weight at i_w_addr + t, 0 past the image
    o_b_data : out acc_t -- clock after i_en, 0 if i_b_addr/4 >= G_B_WORDS
  );
end entity;
```

One clock read latency, no reset. The full 32 bit address is compared with the size before any `to_integer`, so addresses near 2^32 read 0 and do not abort the simulation. The init functions read exactly `G_W_BYTES` and `G_B_WORDS` non-empty lines with `hread` and fail at elaboration on a missing file or a different line count, so a wrong path never gives a ROM of zeros. Both arrays carry `rom_style = "block"`; whether Vivado finds a bare file name and keeps `hread` is checked in task 7 of the plan. The address of a layer is its offset from `rom_map.txt` (W_BASE and B_BASE of v2). The ROM is byte wide for v2.
- **4.2 ([window-unroll.md](window-unroll.md) U3), built:** `o_w9_data` gives bytes [a, a + 9) of the same image in one clock.
  - The weights sit in an even and an odd bank of 8-byte words, followed by a byte rotation. `o_w_data` is byte 0 of the result.
- **4.3:** needs the lane banks of `weight_store` below. The 9-byte read is not reused there.

### `input_buf` (4.1, option A)

On-chip copy of one layer's whole input map (plan: [input-buffers.md](input-buffers.md)). It is a simple dual-port RAM of beats: the fill writes one beat per clock, and the core reads one byte with the same contract as `weight_rom`. File `input_buf.vhd`, testbench `vhdl/tests/unit/compute-engine/tb_input_buf.vhd`.

```vhdl
entity input_buf is
  generic (
    G_BYTES : positive; -- capacity, a power of two of at least one beat
    G_DATA_W : positive := AXI_DATA_W -- one beat
  );
  port (
    i_clk : in std_logic;
    i_wr_en : in std_logic;
    i_wr_idx : in unsigned(AXI_ADDR_W-1 downto 0); -- beat index
    i_wr_data : in std_logic_vector(G_DATA_W-1 downto 0);
    i_rd_en : in std_logic; -- 1 samples the address, 0 holds the output
    i_rd_addr : in unsigned(AXI_ADDR_W-1 downto 0); -- byte offset
    o_rd_data : out act_t; -- clock after i_rd_en, 0 if i_rd_addr >= G_BYTES
    o_rd_word : out std_logic_vector(G_DATA_W-1 downto 0) -- the whole beat, same timing, only defined if i_rd_addr < G_BYTES
  );
end entity;
```

- **Timing:** one clock read latency, no reset.
- **Out-of-range reads:** the beat index uses only the low address bits, so the array is never indexed out of range. The full address is compared with `G_BYTES` before any `to_integer`, and padding addresses, which wrap high, read 0.
- **Byte select:** a loop with constant slice bounds, as in `conv_engine_v1`.
- **Inference:** `ram_style = "block"`. At 256 KB it needs 64 BRAM36 (*estimate*: 16,384 × 128 bit on the Ultra96, 32,768 × 64 bit on the ZedBoard). Not synthesized yet.
- **4.2 ([window-unroll.md](window-unroll.md) U6):** `o_rd_word` is built, for `window_gen`.
  - Planned: the engine instantiates the buffer with `G_DATA_W` = 128 on both boards and packs the ZedBoard's beats into words.

### `weight_store` (4.1, target design 4.3, not used by v2)

Banked on-chip memory for weights and bias: one bank per output lane, so all weights of a given input channel for 16 output channels are read in a single cycle (16 x 9 x 8 = 1,152 bit).

```vhdl
entity weight_store is
  port (
    i_clk : in std_logic;
    -- load side (from weight_loader)
    i_wr_en : in std_logic;
    i_wr_addr : in unsigned(...); -- word address, width from the capacity (76,432 B + bias)
    i_wr_data : in std_logic_vector(AXI_DATA_W-1 downto 0);
    -- compute side
    i_rd_kblk : in unsigned(...); -- output-channel block (K/16)
    i_rd_c : in unsigned(...); -- input channel
    o_rd_w : out std_logic_vector(LANES*9*ACT_W-1 downto 0); -- w[k..k+15][c][fy][fx]
    o_rd_bias : out std_logic_vector(LANES*ACC_W-1 downto 0) -- bias[k..k+15]
  );
end entity;
```

Read latency is fixed (one or two clocks, a generic). Kernels smaller than 3x3 use the first taps and leave the rest zero. Open: the exact word layout in the banks follows from the BRAM port widths (D4, datasheet).

### `weight_loader` (4.1, target design 4.3, not used by v2)

Reads the weight and bias image from DDR with `axi_master_rd` bursts and writes it into `weight_store`. Triggered by a layer or network start (open point 2 in the spec).

```vhdl
entity weight_loader is
  port (
    i_clk, i_rst : in std_logic;
    i_cfg : in layer_cfg_t;
    i_load : in std_logic;
    o_loaded : out std_logic;
    -- read command and response ports of axi_master_rd
    -- write port of weight_store
  );
end entity;
```

### `line_buffer` (4.1)

Holds `FY` rows of the input, all channel blocks, in BRAM. Written from the AXI read stream, read in parallel for the rows of one column.

```vhdl
entity line_buffer is
  port (
    i_clk : in std_logic;
    i_wr_en : in std_logic;
    i_wr_row : in unsigned(...); i_wr_col : in unsigned(...); i_wr_cblk : in unsigned(...);
    i_wr_data : in std_logic_vector(LANES*ACT_W-1 downto 0); -- 16 channels of one pixel
    i_rd_col : in unsigned(...); i_rd_cblk : in unsigned(...);
    o_rd_rows : out std_logic_vector(3*LANES*ACT_W-1 downto 0) -- the FY rows (3 here) at that column
  );
end entity;
```

Capacity C x W x FY: at most 2,688 B for our network (spec, section 6.2). Generic maximum capacity for the runtime-sized layers.

The line buffer is not built: 4.1 took option A, the whole input map in `input_buf` ([input-buffers.md](input-buffers.md), I4).

### `conv_core_v3` (4.2, built)

Plan: [window-unroll.md](window-unroll.md). It is `conv_core_v1` with 9 taps per clock.
- **Loop:** `loop_nest` gets the config with fy = fx = 1, so a term is one input channel of a window, FY·FX MACs in one clock (k → oy → ox → c).
- **`addr_gen`:** with `G_WIN` the c step of the weight pointer is FY·FX.
- **Inside:** `layer_setup`, `loop_nest`, `addr_gen`, `window_gen` and `pe_lane`.
- **Ports:** as `conv_core_v1`, except:
  - the read port of `window_gen`, with byte offsets inside the input map: the core ignores `in_base`, the engine adds it for DDR;
  - a 72-bit weight input from the 9-byte read of `weight_rom`;
  - `o_term_valid` is 1 only if the window of the term is loaded.
- **Window not loaded:** the core keeps its term and sends a bubble, `i_ce` stays 1.
- **Pipeline:** six stages after the term: ROM and window output, operands, products, group sums, tree sum, accumulator (U12; the group sums since 2026-12-26, they end the DSP chains for the timing). All move only with `i_ce`.
- **Engine:** used by `conv_engine_v2` with `G_WIN = true`. Testbench `tb_conv_core_v3.vhd`.

### `window_gen` (4.2, built)

Feeds the 9 taps of **one input channel** per clock (plan: [window-unroll.md](window-unroll.md)). The tap words come from `input_buf`, or from DDR for a layer that does not fit.
- **Registers:** two window registers of 9 × 128 bit, used in turn. One is filled with the tap words of the next (pixel, channel block) while the MACs use the other.
- **Zeros:** one bit per tap says whether it was loaded. Padding taps and taps at FY·FX and above are not, and read 0.
- **Iterator:** its own counters walk k → oy → ox → channel block → fy → fx, one tap per clock, with the steps from `layer_setup` (U10). A simulation assert in `conv_core_v3` compares the window's indices with the core's at every term.
- **Output:** a window serves min(L, C − cblk · L) clocks, byte (c mod L) of each tap word. Limits: FY·FX ≤ 9, L = 1 or 16. Testbench `tb_window_gen.vhd`.

```vhdl
entity window_gen is
  port (
    i_clk, i_rst : in std_logic;
    i_cfg : in layer_cfg_t; -- as latched by the core, in_base = 0
    i_const : in addr_const_t; -- from the core's layer_setup
    i_start : in std_logic; -- with o_done of layer_setup
    i_src_ok : in std_logic; -- 1 once the source holds the layer: after the fill, or at once for DDR
    o_rd_valid : out std_logic; -- read command for one 128-bit word
    i_rd_ready : in std_logic; -- always 1 from input_buf
    o_rd_addr : out unsigned(AXI_ADDR_W-1 downto 0); -- byte offset of the word from in_base
    i_rsp_valid : in std_logic; -- words come in command order, there is no ready
    i_rsp_word : in std_logic_vector(LANES*ACT_W-1 downto 0);
    o_ready : out std_logic; -- current window loaded
    i_step : in std_logic; -- only with o_ready: take the current input channel
    o_x9 : out std_logic_vector(TAPS*ACT_W-1 downto 0); -- clock after i_step and held, tap t = fy*FX + fx in byte t
    o_k, o_oy, o_ox, o_c : out natural -- indices of the current term, only for the lockstep assert
  );
end entity;
```

### `pe_lane` (4.2, built)

One output channel: 9 MACs, an adder tree over the 9 products, and an accumulator (int32) that sums over the input channels. In 4.2 it is the one lane of `conv_core_v3`. It registers the operands, the products, the three group sums of 3 products and the tree sum (U12; the group registers since 2026-12-26: without them Vivado chained all 9 DSPs through PCIN, worst path 12.7 ns in one clock). `i_en = 0` freezes every stage; `i_valid = 0` sends a bubble that changes nothing. Testbench `tb_pe_lane.vhd`.

```vhdl
entity pe_lane is
  port (
    i_clk, i_rst : in std_logic;
    i_en : in std_logic; -- the core's ce
    i_valid : in std_logic; -- 1 = the inputs are a term
    i_first, i_last : in std_logic; -- first / last input channel of this output pixel
    i_bias : in acc_t; -- taken with the first term
    i_win : in std_logic_vector(TAPS*ACT_W-1 downto 0); -- unused taps must be 0
    i_wgt : in std_logic_vector(TAPS*ACT_W-1 downto 0);
    o_acc : out acc_t;
    o_acc_valid : out std_logic -- one clock pulse after the 5th enabled edge, the one that takes i_last is the 1st
  );
end entity;
```

### `pe_array` (4.3, pipelined in 4.4)

16 `pe_lane`s sharing one window and with individual weights, bias and accumulators.

```vhdl
entity pe_array is
  generic ( PIPE : natural := 2 );
  port (
    i_clk, i_rst : in std_logic;
    i_en, i_first, i_last : in std_logic;
    i_win : in std_logic_vector(9*ACT_W-1 downto 0); -- shared by all lanes
    i_wgt : in std_logic_vector(LANES*9*ACT_W-1 downto 0);
    i_bias : in std_logic_vector(LANES*ACC_W-1 downto 0);
    o_acc : out std_logic_vector(LANES*ACC_W-1 downto 0);
    o_acc_valid : out std_logic
  );
end entity;
```

Fixed latency, no back-pressure: the sequencer must only issue when the write-back can take the result (or the write-back has a small FIFO).

### `layer_sequencer` (4.1 to 4.3)

Replaces `conv_engine_v1`: runs the layer, drives the loader, line buffers, window generator and array, and tracks the cycle count.

```vhdl
entity layer_sequencer is
  port (
    i_clk, i_rst : in std_logic;
    i_cfg : in layer_cfg_t;
    i_start : in std_logic;
    o_busy, o_done, o_error : out std_logic;
    o_cycles : out unsigned(31 downto 0);
    -- control signals to weight_loader, line_buffer fill (axi_master_rd commands),
    -- window_gen, pe_array (en, first, last, weight and bias addresses), writeback
  );
end entity;
```

Loop order (open point 3 in the spec): proposal `oy, ox, kblk, c`, so each input pixel column is read from DDR once.

---

## Write-back and Fusion (1.2, 1.5, 4.6)

### `writeback` (1.5)

Packs the 16 accumulators of one output pixel into a write stream for `axi_master_wr`. In v1 and the target design this is int32 x 16 = 64 B. With Fusion it contains requant, ReLU/clip and the residual add and writes int8 x 16 = 16 B.

```vhdl
entity writeback is
  generic ( FUSED : boolean := false ); -- true from step 4.6
  port (
    i_clk, i_rst : in std_logic;
    i_cfg : in layer_cfg_t;
    i_pix_valid : in std_logic; o_pix_ready : out std_logic;
    i_pix_acc : in std_logic_vector(LANES*ACC_W-1 downto 0);
    i_pix_oy, i_pix_ox, i_pix_kblk : in unsigned(...);
    -- FUSED only: skip_valid/skip_data from skip_reader
    -- write command and data ports of axi_master_wr
    o_pix_done : out std_logic
  );
end entity;
```

### `requant` (1.2)

`y = (acc * m0 + 2^(shift-1)) >> shift`, round half up, arithmetic shift. Two outputs: the **wide** result (needed for the residual add, see below) and the result clipped to 0..127.

```vhdl
entity requant is
  port (
    i_clk, i_rst : in std_logic;
    i_valid : in std_logic;
    i_acc : in acc_t;
    i_m0 : in unsigned(MULT_W-1 downto 0);
    i_shift : in unsigned(5 downto 0); -- 16 to 26 in the current export
    o_valid : out std_logic;
    o_y_wide : out signed(ACC_W-1 downto 0); -- unclipped
    o_y_relu8 : out act_t -- clipped to 0..127
  );
end entity;
```

Bit-exact to `requant()` in `quantize.py` (tested against the golden int32 and int8 vectors). One multiplier infers one DSP48E2 with the rounding constant on the C port.

Implemented in `requant.vhd`, tested by `vhdl/tests/unit/compute-engine/tb_requant.vhd`. The latency is fixed at 2 clocks: a product register, then an output register with the rounding add, shift and clip in between (no `PIPE` generic; add a stage if synthesis shows the shift and clip does not close at 200 MHz). The product is 48 bit (32 bit acc times 16 bit unsigned m0), the shift is arithmetic, `i_shift` must be at least 1 (`multiplier()` guarantees it) and `m0 / 2^shift` must be below 1 so the result fits 32 bit. `i_rst` clears only the valid flags. The testbench checks the hand computed cases (ties, clipping, extremes), a random sweep against a floor-division reference, a reset in flight, and every conv layer plus `b1skip` of both golden frames. **Open:** the input is the full 32 bit `acc_t`, which does not fit one 27x18 DSP; synthesis will use several DSPs unless the input is limited to 27 bits (open point 7 of the spec, observed |acc| < 2^17).

### `skip_reader` (1.5, 4.6)

Reads the skip tensor from DDR in step with the output pixels: the block input for the identity shortcut of block 1, or the requantized shortcut-convolution result for blocks 2 and 3. Provides it to `writeback`.

```vhdl
entity skip_reader is
  port (
    i_clk, i_rst : in std_logic;
    i_cfg : in layer_cfg_t;
    i_req_valid : in std_logic; o_req_ready : out std_logic;
    i_req_oy, i_req_ox, i_req_kblk : in unsigned(...);
    o_skip_valid : out std_logic; i_skip_ready : in std_logic;
    o_skip_data : out std_logic_vector(LANES*ACT_W-1 downto 0) -- or wider, see open point 6
    -- read command and response ports of axi_master_rd
  );
end entity;
```

The width of `o_skip_data` depends on open point 6: if the requantized shortcut must stay wider than int8, this becomes 16-bit or 32-bit lanes.

---

## Simulation only

- **`axi_mem_model`**: AXI4 slave memory behind the AXI master port, preloaded from the exported files, with configurable latency and back-pressure, and a dump of its contents at the end. Implemented in `vhdl/tests/models/`: `axi_mem_model_pkg.vhd` (types), `axi_mem_model_shared.vhd` (the memory and the statistics) and `axi_mem_model.vhd` (the entity); the testbench preloads and reads back through the backdoor procedures `mem_write` and `mem_read`.
- **`rom_image_pkg`** (`vhdl/tests/models/rom_image_pkg.vhd`): reads `w_rom.mem`, `b_rom.mem` (`read_i8_mem`, `read_i32_mem`, both fail on a wrong line count) and `rom_map.txt` (`rom_map_lookup`) for the testbenches of `weight_rom` and `conv_engine_v2`.
- **`golden_io`**: reads the golden vectors of task 0.5 with `std.textio` (activations, weights, bias, expected accumulators and outputs) and compares them against the design's results, reporting the first mismatch.
- **Testbenches**: one per module above (`tb_<module>.vhd`), then a layer-level testbench driving the full top level through its AXI-Lite port (task 2.2).

## Build order

```
camus_pkg ─┬─ layer_setup ─ loop_nest ─ addr_gen ─┐
           ├─ axi_lite_regs                       ├─ conv_engine_v1 ─ conv_accel_top   (v1, tasks 1.x, 2.x)
           ├─ axi_master_rd/wr ───────────────────┤
           └─ mac_int8 ───────────────────────────┘

v1 working ─ weight_rom + input_buf in conv_engine_v2 (4.1, built)
           ─ window_gen + pe_lane in conv_core_v3, conv_engine_v2 with G_WIN (4.2, built: window-unroll.md)
           ─ pe_array + layer_sequencer (4.3) ─ pipelining (4.4)
           ─ requant + skip_reader + writeback FUSED (4.6)
```
