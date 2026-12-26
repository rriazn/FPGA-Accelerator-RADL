# v3 on the ZedBoard from Ubuntu: Vivado build, export and board run

Written for the team. It records the first Vivado build of v3 (task 9 of [window-unroll.md](plans/window-unroll.md#L186)) on 2026-12-26, the traps hit on the way and how each was fixed, so that the next build avoids them. Vivado 2023.2 ran on a separate Linux PC. The board was driven from an Ubuntu laptop as in [connect-to-board.md](connect-to-board.md#L20). The general checklist is [vivado-block-design.md](plans/vivado-block-design.md); this file adds what the v3 build needs and what went wrong.

**State on 2026-12-26:** the v3 netlist is synthesized and passes the check of [section 2](#L15) (96 RAMB36). The first bitstream that reached the board was **v1 by mistake** ([section 4](#L107)). The v3 bitstream has not run on the board yet, and its WNS is not recorded here yet.

## 1. In short

1. *Save As* on an old project also copies its synthesis results and settings. On 2026-12-26 that built a v1 bitstream with a new date from correct v3 sources.
2. Check the **synthesized netlist** before implementation ([section 2](#L15)), and the **VERSION** line of `accel_probe` on the board: 2 for v3.
3. The checkout that Vivado reads has two lines that differ from the repo and are never committed: `BOARD := ZEDBOARD` and absolute ROM paths in the wrapper ([section 3.2](#L44)).
4. Synthesize the block design **Global**, with incremental synthesis **off**, and check that the synthesis top is **`design_1_wrapper`** ([section 3.4](#L87)).
5. Type console commands one per line, and check that no `$` or `*` got lost on the way ([section 8](#L186)).

## 2. The check: is it v3?

Run it in the Vivado Tcl console with the synthesized or the implemented design open. It has no `$` and no `*` on purpose ([section 8](#L186)):
```tcl
puts "top: [get_property top [current_fileset]]"; foreach p {gen_v1.u_engine gen_v2.u_engine gen_core_v3.u_core gen_xbuf.u_xbuf u_rom} { puts "[set p]  [llength [get_cells -hier -quiet [set p]]]" }; puts "RAMB36 [llength [get_cells -hier -quiet -filter {REF_NAME == RAMB36E1}]]"; puts "PS7 [llength [get_cells -hier -quiet -filter {REF_NAME == PS7}]]"
```

| | v3, synthesized 2026-12-26 | v1 bitstream of 2026-12-26 16:36:58 (the mistake) |
|---|---|---|
| `top` | `design_1_wrapper` | `design_1_wrapper` |
| `gen_v1.u_engine` | 0 | 0: this old netlist has no `gen_` label at all, `u_engine` (`conv_engine_v1`) sits directly under `u_top` |
| `gen_v2.u_engine`, `gen_core_v3.u_core`, `gen_xbuf.u_xbuf`, `u_rom` | 1 each | 0 each |
| `RAMB36` | **96** | 0 |
| `PS7` | 1 | not checked |
| VERSION from `accel_probe` | 2 expected, not run yet | 0 |

- The names come from the generate labels in [conv_accel_top.vhd:141](../vhdl/src/conv_accel_top.vhd#L141) (`gen_v1`, `gen_v2`) and [conv_engine_v2.vhd:211](../vhdl/src/compute-engine/conv_engine_v2.vhd#L211) (`gen_core_v3`). `u_rom` is the `weight_rom`, which only v2, 4.1 and v3 have.
- `PS7 0` means Vivado synthesized the accelerator alone instead of the block design: the top is wrong ([section 4](#L107)).
- **96 RAMB36 is more than the Yosys estimate:** 60 for `input_buf`, 18 and one RAMB18 for `weight_rom` ([window-unroll.md:165](plans/window-unroll.md#L165)). Where the other 17 come from is not known yet; the split per module is in `util/utilization_hierarchical.rpt` of the export ([section 5](#L132)). The XC7Z020 has 140.
- VERSION is `2 * (G_ENGINE - 1)` ([conv_accel_top.vhd:127](../vhdl/src/conv_accel_top.vhd#L127)): 0 is v1, 2 is v2, 4.1 or v3. It does not tell those three apart (U8).
- **The date of a bitstream says nothing about its content.** The header holds the build time. On Ubuntu, `head -c 160 build/bitstream/<file>.bit | strings` prints design, Vivado version, part, date and time (the mistake: `design_1_wrapper;UserID=0XFFFFFFFF;Version=2023.2`, `7z020clg484`, `2026/12/26`, `16:36:58`). The time must be later than the synthesis that passed the check.

## 3. Vivado project, step by step

### 3.1 Copy an old project

- *File > Project > Save As* keeps the block design (PS7, two SmartConnects, Processor System Reset, address map), which is the same for v1 and v3. **It also keeps the old synthesis results and settings.** [Section 3.4](#L87) removes them.
- `Top module 'tb_conv_accel_top' is currently invalid in sim_1`: this concerns only the simulation fileset. Let Vivado choose the top, or remove the testbench (*Simulation Sources*, right click, *Remove File from Project*, without deleting it from disk). The testbenches run in GHDL.

### 3.2 Sources

All files of `vhdl/src` except `conv_accel_bd.vhd` (the Ultra96 wrapper) and `requant.vhd`, 23 in total, and the two ROM images in `vhdl/src/compute-engine/bram/`. Reference them in the checkout, do not copy them into the project, and remove copies of the old project under `<project>.srcs/.../imports/`. On 2026-12-26 only the files new since v1 were added at first. Vivado then showed `conv_engine_v2` as a second top and could not find `layer_setup`, `loop_nest`, `addr_gen` and `conv_core_v1`.

One command per line, because the console loses `\` continuations ([section 8](#L186)). Replace `<checkout>` with the folder of the repo on the Vivado PC:
```tcl
set R <checkout>/vhdl/src
add_files [list [set R]/quant_pkg.vhd [set R]/camus_pkg.vhd [set R]/axi_pkg.vhd [set R]/conv_accel_top.vhd [set R]/conv_accel_bd_zed.vhd]
add_files [list [set R]/compute-engine/layer_setup.vhd [set R]/compute-engine/loop_nest.vhd [set R]/compute-engine/addr_gen.vhd [set R]/compute-engine/mac_int8.vhd]
add_files [list [set R]/compute-engine/pe_lane.vhd [set R]/compute-engine/window_gen.vhd [set R]/compute-engine/conv_core_v1.vhd [set R]/compute-engine/conv_core_v3.vhd]
add_files [list [set R]/compute-engine/weight_rom.vhd [set R]/compute-engine/input_buf.vhd [set R]/compute-engine/conv_engine_v1.vhd [set R]/compute-engine/conv_engine_v2.vhd]
add_files [list [set R]/interface/axi_lite_regs.vhd [set R]/interface/sync_fifo.vhd [set R]/interface/axi_skid.vhd]
add_files [list [set R]/interface/axi_master_rd.vhd [set R]/interface/axi_master_wr.vhd [set R]/interface/axi_ddr_master.vhd]
add_files [list [set R]/compute-engine/bram/w_rom.mem [set R]/compute-engine/bram/b_rom.mem]
set_property file_type {VHDL 2008} [get_files [set R]/*.vhd]
set_property file_type VHDL [get_files [set R]/conv_accel_bd_zed.vhd]
```
- `WARNING: [filemgmt 56-12] ... already exists in the project` for a file added before: harmless.
- The wrapper stays plain `VHDL`, all other files `VHDL 2008` ([vivado-block-design.md:42](plans/vivado-block-design.md#L42)).

Check: the 23 repo files, each `VHDL 2008` except the wrapper, all in `xil_defaultlib`, and exactly one `design_1_wrapper.vhd`, in the `.gen` folder of this project:
```tcl
foreach f [get_files -of_objects [get_filesets sources_1] *.vhd] { puts "[get_property LIBRARY [set f]] | [get_property FILE_TYPE [set f]] | [set f]" }
```

**Two local edits in the checkout that Vivado reads. Never commit them:**

| File | Repo | ZedBoard build | Why |
|---|---|---|---|
| [camus_pkg.vhd:11](../vhdl/src/camus_pkg.vhd#L11) | `ULTRA96` (since 2026-12-22) | `constant BOARD : board_t := ZEDBOARD;` | The ZedBoard wrapper has 64-bit ports and does not elaborate against the 128-bit `ULTRA96` setting ([vivado-block-design.md:7](plans/vivado-block-design.md#L7)). |
| [conv_accel_bd_zed.vhd:87-88](../vhdl/src/conv_accel_bd_zed.vhd#L87-L88) | `"compute-engine/bram/w_rom.mem"`, `"compute-engine/bram/b_rom.mem"` | `"<checkout>/vhdl/src/compute-engine/bram/w_rom.mem"`, the same for `b_rom.mem`, as absolute paths | The relative paths work in the GHDL regression, which starts the wrapper from `vhdl/src` ([run_axi_regression.sh](../vhdl/tests/run_axi_regression.sh)). Vivado synthesis runs in `<project>.runs/synth_1` and stopped with `ERROR: [Synth 8-3302] unable to open file 'compute-engine/bram/w_rom.mem'` (2026-12-26). The absolute paths worked. |

### 3.3 Block design

1. After the sources change, *Refresh Changed Modules* on the banner of the block design (or right click on the accelerator block, *Refresh Module*).
2. After *Save As*, `design_1_wrapper.vhd` still pointed into the `.gen` folder of the old project. Remove it from the project (*Remove File from Project*), then right click `design_1`, *Create HDL Wrapper* (let Vivado manage it), *Set as Top*.
3. PS7, *Clock Configuration > PL Fabric Clocks*: `FCLK_CLK0` ticked, *Requested Frequency* `100`, *Actual Frequency* must show `100.000000`. In Tcl: `get_property CONFIG.PCW_ACT_FPGA0_PERIPHERAL_FREQMHZ [get_bd_cells processing_system7_0]`.
4. *Validate Design* (F6). Seen on 2026-12-26 and harmless:
   - `smartconnect_1 ... is configured in Low-area mode ... WRAP bursts are not supported`: the register path. The driver reads and writes one 32-bit word at a time, never a WRAP burst; the v1 build had the same setting and worked on the board.
   - `No Compatible Board Interface found. Board Tab not created`.
   - `Clock interface 'aclk' has no FREQ_HZ parameter` during the module refresh; *Validate Design* passed afterwards.
5. Address map seen on 2026-12-26: `s_axi` at `0x4000_0000`, 4K, through `smartconnect_1`, so `--regs 0x40000000` stays. The DDR at `0x0000_0000`, 512M, through `smartconnect_0` (high-performance mode).

### 3.4 Synthesis settings, then the build

| Setting | Tcl | GUI | Why |
|---|---|---|---|
| Global synthesis of the block design | `set_property synth_checkpoint_mode None [get_files design_1.bd]`, then `generate_target all [get_files design_1.bd]` | right click `design_1.bd`, *Generate Output Products*, *Global* | With out of context per IP (`Hierarchical`, what the copied project had), `synth_1` saw only a stub of the accelerator and linked an old netlist ([section 4](#L107)). |
| Incremental synthesis off | `set_property AUTO_INCREMENTAL_CHECKPOINT 0 [get_runs synth_1]` | *Settings > Synthesis > Incremental synthesis*, disable | The copied project took its reference checkpoint from the old project's folder (`zync-7000-radl.srcs/utils_1/imports/synth_1/design_1_wrapper.dcp`), and Vivado overwrote that file there. |
| `.bin` next to the `.bit` | `set_property STEPS.WRITE_BITSTREAM.ARGS.BIN_FILE true [get_runs impl_1]` | *Settings > Bitstream > -bin_file* | The board loads the `.bin` ([run-accelerator-on-board.md section 5](run-accelerator-on-board.md#L66)). |
| Synthesis top `design_1_wrapper` | `set_property top design_1_wrapper [current_fileset]` | right click `design_1_wrapper`, *Set as Top* | The RTL step of the first export script (`synth_design -rtl -top conv_accel_bd_zed`) made the accelerator the top, and the next synthesis built it alone ([section 4](#L107)). Check the top before every synthesis. |

Then, in this order:
1. *Design Runs*, right click `synth_1`, *Reset Runs*, with *delete the generated files* ticked (resets `impl_1` too).
2. *Run Synthesis* only. *Open Synthesized Design*, run the check of [section 2](#L15).
3. Only if it shows v3: set an implementation strategy with physical optimization after routing, `set_property strategy Performance_ExplorePostRoutePhysOpt [get_runs impl_1]` (or *Settings > Implementation > Strategy*), because two LUT nets of `window_gen` with about 590 loads each were left to Vivado ([window-unroll.md audit](plans/window-unroll.md#L211)); then `launch_runs impl_1 -to_step write_bitstream -jobs 4` (or *Generate Bitstream*). *(strategy name from memory, check it in the list)*
4. *Report Timing Summary* of the routed design: the period of `clk_fpga_0` must be **10.000 ns**, and WNS and WHS at least 0. Then the export of [section 5](#L132).

The two lines that were run on 2026-12-26 for steps 3.3 to 3.4, merged into one *(not run in this form)*. It closes the open designs, refreshes the module, deletes the generated files of the block design, clears the IP cache, sets Global, regenerates, sets the top, turns incremental synthesis off, synthesizes and runs the check:
```tcl
foreach d [get_designs -quiet] { current_design [set d]; close_design }; catch {update_module_reference design_1_conv_accel_bd_zed_0_0}; reset_target all [get_files design_1.bd]; catch {config_ip_cache -clear_output_repo}; set_property synth_checkpoint_mode None [get_files design_1.bd]; generate_target all [get_files design_1.bd]; set_property top design_1_wrapper [current_fileset]; update_compile_order -fileset sources_1; catch {set_property AUTO_INCREMENTAL_CHECKPOINT 0 [get_runs synth_1]}; reset_run synth_1; launch_runs synth_1 -jobs 4; wait_on_run synth_1; open_run synth_1 -name synth_1; puts "top: [get_property top [current_fileset]]"; foreach p {gen_v1.u_engine gen_v2.u_engine gen_core_v3.u_core gen_xbuf.u_xbuf u_rom} { puts "[set p]  [llength [get_cells -hier -quiet [set p]]]" }; puts "RAMB36 [llength [get_cells -hier -quiet -filter {REF_NAME == RAMB36E1}]]"; puts "PS7 [llength [get_cells -hier -quiet -filter {REF_NAME == PS7}]]"
```

## 4. The trap of 2026-12-26: a v1 bitstream with a new date

**What happened.** The project was copied from the v1 project with *Save As*, the v3 sources were added, the module refreshed, the wrapper regenerated, and *Generate Bitstream* clicked. `synth_1` finished at 16:34:49, the bitstream at 16:36:58. On the board (Ubuntu laptop, 100 MHz) `accel_probe` printed `VERSION 0 (weights in DDR)` and passed all checks, so the bitstream was v1 ([section 10](#L210) has its numbers).

**What was found** (in this order, in the Vivado Tcl console):

| Looked at | Found | Meaning |
|---|---|---|
| Generic map of the wrapper in the checkout | `G_ENGINE => 2`, `G_XBUF => true`, `G_WIN => true` | The sources were right. |
| Hierarchy of the implemented netlist | `u_top/u_engine` is `conv_engine_v1`, `u_core` is `conv_core_v1`, all with the prefix `design_1_conv_accel_bd_zed_0_0_`; no `gen_` label; 0 RAMB36 | An old netlist from before `G_ENGINE` existed. The prefix is the one a block's own (out of context) netlist gets. |
| Runs | `synth_1`, `impl_1`, `design_1_processing_system7_0_0_synth_1`; none for the accelerator | Nothing synthesized the accelerator in this project. |
| `synth_1` log (`runme.log`) | `synthesizing module 'design_1_conv_accel_bd_zed_0_0' [.../realtime/design_1_conv_accel_bd_zed_0_0_stub.vhdl:68]`, no line with `conv_core_v3` | `synth_1` read the accelerator as an empty stub and linked an existing netlist of it. |
| `synth_checkpoint_mode` of `design_1.bd` | `Hierarchical` | Out of context per IP. |

Where the old netlist came from, the copied project or the IP cache, was not found out. The fix removes both: refresh the module, `reset_target all` on the block design, `config_ip_cache -clear_output_repo`, Global, regenerate, reset `synth_1`.

**Second round.** That synthesis compiled v3 from the checkout for the first time (the log shows `G_ENGINE` bound to 2 and `conv_core_v3`, `window_gen` and `pe_lane` being synthesized) and stopped with three problems:
1. `ERROR: [Synth 8-3302] unable to open file 'compute-engine/bram/w_rom.mem'` at [weight_rom.vhd:65](../vhdl/src/compute-engine/weight_rom.vhd#L65), followed by `ERROR: [Synth 8-421] mismatched array sizes` at [weight_rom.vhd:110](../vhdl/src/compute-engine/weight_rom.vhd#L110), which is only a consequence. Fix: absolute paths ([section 3.2](#L44)).
2. `Command: synth_design -top conv_accel_bd_zed` and the log file `conv_accel_bd_zed.vds`: the top had changed from `design_1_wrapper` to the accelerator. The cause was the export run before it: its RTL step, `synth_design -rtl -top conv_accel_bd_zed`, also makes that module the synthesis top in project mode (seen again on a later export the same day). The script in the repo no longer does this ([section 5](#L132)). Fix: set the top again.
3. `Command: read_checkpoint -auto_incremental -incremental .../zync-7000-radl.srcs/utils_1/imports/synth_1/design_1_wrapper.dcp` and `Replacing file .../zync-7000-radl.srcs/... with file .../v1.runs/synth_1/design_1_wrapper.dcp`: incremental synthesis used, and overwrote, a file in the old project. It ran a full synthesis anyway (`synth_design options have changed ... A full resynthesis will be run`). Fix: incremental synthesis off.

After these three, the check of [section 2](#L15) passed: `top: design_1_wrapper`, the v3 instances present, 96 RAMB36, `PS7 1`.

**Lessons.** A copied project carries its old results and settings. Check the synthesized netlist before implementation, and the VERSION line on the board before any golden layer.

## 5. Export every report

With the implemented design open, in the Vivado Tcl console:
```tcl
source <checkout>/tools/vivado_export_all.tcl
```
[vivado_export_all.tcl](../tools/vivado_export_all.tcl) finds the repo from its own path, so source it rather than pasting it. It writes `<folder of the project>/exports/export_v3_<date>_<time>/` and a `.tar.gz` of it, to copy to the laptop. For another folder change [line 25](../tools/vivado_export_all.tcl#L25). Run it again later in the same session with `export_all`.

| In the export | Content |
|---|---|
| `SUMMARY.txt` | WNS, TNS, WHS, THS, clock period, synthesis top, the check of [section 2](#L15), PS7, DSP, BRAM, LUT and FF counts, bitstream date, the `BOARD` line, the wrapper generics, git commit and status, ROM and stub messages of the run logs, FCLK requested and actual |
| `timing/` | timing summary, 50 worst setup and hold paths, clocks, logic levels, congestion, high-fanout nets |
| `util/` | utilization overall, per module, RAM, control sets |
| `power/` | Vivado's power estimate, without switching activity, so not a measurement |
| `checks/` | DRC, methodology, route status, QoR assessment, IP status |
| `netlist/` | routed checkpoint, Verilog and VHDL netlists, SDF, EDIF, all constraints |
| `bitstream/` | `.bin`, `.bit`, `.xsa` |
| `runs/` | the reports and logs of every run |
| `bd/` | block design as Tcl and as PDF/SVG, address map, PS7 settings |
| `rtl/` | the VHDL and ROM files used, the file list, `git diff` of the checkout, a Tcl script that recreates the project |
| `schematic/` | one RTL schematic PDF per module of the accelerator |

- A step that fails is listed in `errors.txt`, the rest still runs. The Vivado option names were not all run in Vivado when the script was written; a first version, pasted into the console, ran through on 2026-12-26.
- That first export came from the **v1 bitstream** of [section 4](#L107). Export again after the v3 build. The first version also made `conv_accel_bd_zed` the synthesis top, because its RTL step used `-top`. The repo version elaborates the project top, puts the top back if Vivado changes it, and prints the top at the end. After an export with the old version, set the top back to `design_1_wrapper` before the next synthesis.
- The schematics skip instances with `[...]` in the name (for-generate), because `get_cells` reads the brackets as a pattern.

## 6. Board run from Ubuntu: what differs for v3

The steps are those of [connect-to-board.md](connect-to-board.md#L20) (Step 2 Ubuntu, Step 3, Step 4 *On Ubuntu*), then [run-accelerator-on-board.md sections 2 to 7](run-accelerator-on-board.md#L25). Its section 1 is for Windows; the Ubuntu side of it is in connect-to-board.md. Differences for v3:

- **Package**, from the repo root: `sudo docker run --rm -v "$PWD:/work" -w /work/c radl-tf1 make package-accel` writes `build/board-accel.tar.gz` (3,471,903 bytes on 2026-12-26, built before the rebase of that day; rebuild after any change in `c/`).
- **Bitstream**: put the `.bin` and `.bit` into `build/bitstream/`, which is git-ignored and served by the file server. Not into the repo root (on 2026-12-26 `v3_zedboard.bit` was left there, untracked). Check its header ([section 2](#L15)).
- **Clock**: `echo 100000000 > /sys/class/fclk/fclk0/set_rate` only if the build has WNS ≥ 0 at 10 ns ([section 7](#L170)). Read it back: `99999999` on 2026-12-26.
- `MemTotal` on 2026-12-26 with `mem=496M`: 496,944 kB, below the 507,904 kB limit of [run-accelerator-on-board.md section 3](run-accelerator-on-board.md#L53).
- **Probe with the export folder**: `./armhf/accel_probe ../build/export $OPT`. Only with it does the probe read the ROM images and check the results of the ROM layers ([accel_probe.c:203](../c/accel_probe.c#L203)). The first lines must say `VERSION 2 (weights in ROM)`. **`VERSION 0` means a v1 bitstream: stop**, and see [section 4](#L107).
- **Golden layers**: `./armhf/accel_golden ../build/export <layer> $OPT` prints `(VERSION 2)` and CYCLES. Compare with the simulated cycles of [window-unroll.md section 5](plans/window-unroll.md#L119), for example `stem` 453,188 and the frame 5,306,477 on the ZedBoard (about 53 ms at 100 MHz). These were simulated before the timing changes of 2026-12-26 (group-sum stage in `pe_lane`, write stage of `input_buf`): every layer with a fill now takes about 2 clocks more, and the exact numbers wait for a new `--golden-win` run.
- **`camus_accel`**: start with 10 frames. Its latency covers the whole frame with the ARM steps ([camus_accel.c:282](../c/camus_accel.c#L282)); the accelerator part is CYCLES per frame divided by the clock ([camus_accel.c:284](../c/camus_accel.c#L284)), the rest is ARM time.

## 7. Which clock for v3

- v3 does not raise the top clock: it does 9 MACs per clock, not faster clocks. The longest path decides the clock, and v3 adds BRAM, DSP and adder-tree paths (pipelined, U12).
- **But v3 gains from a faster clock, unlike v1.** v1 waits for DDR, a wait fixed in time, so a faster clock gave little ([run-accelerator-on-board.md:93](run-accelerator-on-board.md#L93)). v3 is limited by compute ([window-unroll.md:135](plans/window-unroll.md#L135)): about 5.3 M clocks per frame at any clock, so the time falls with 1/f.

Accelerator time per frame (arithmetic from the simulated clocks; the writes are held fixed in time with the plan's 63/8 clocks each at 100 MHz, [window-unroll.md:121](plans/window-unroll.md#L121), which makes the stem limited by writes above about 114 MHz):

| PL clock (MHz) | 100 | 111.1 | 125 | 142.9 | 166.7 |
|---|---|---|---|---|---|
| Accelerator time per frame (ms) | 53.1 | 47.8 | 42.8 | 37.9 | 33.1 |

- The clocks are what the board probably can set: 1000 MHz divided by an integer ([run-accelerator-on-board.md:92](run-accelerator-on-board.md#L92), not confirmed).
- The 33 ms deadline needs about 166.7 MHz (6 ns), which would first need the reset path that limits v1 at about 110 MHz to be fixed ([timing-100mhz-2026-12-08.md](timing-100mhz-2026-12-08.md#L28)). The planned way to 33 ms is 4.3.
- The ARM part of the frame does not scale with the PL clock. The ARM works on the DMA buffer through an uncached `/dev/mem` mapping ([board_platform.c:66](../c/board_platform.c#L66)), which may be a large part of the frame at v3 speeds *(not measured)*.
- **Order:** build and run at 100 MHz first. Compare ARM and accelerator time from `camus_accel`. Build for a faster clock only if the accelerator part dominates and WNS leaves room: pick the next board clock below 1 / (10 ns − WNS), request it for `FCLK_CLK0`, read *Actual Frequency*, reset and rebuild as in [section 3.4](#L87), and check that the period in the timing summary matches. Keep each bitstream with its clock in the name, for example `v3_100mhz.bin`.

## 8. Typing commands into the Vivado Tcl console

| What happened on 2026-12-26 | Error | Rule |
|---|---|---|
| A command split over lines with `\` lost the backslashes on the way into the console | `invalid command name "<path>/layer_setup.vhd"`; nothing was added | One complete command per line. |
| Copied from the chat window, two `$` signs vanished together (`current_design $d` became `current_design d`, `"$p` became `"p`), and two `*` signs vanished together (`/*.dcp` became `/.dcp`): the text between them was taken as a formula or as italics | `ERROR: [Common 17-162] Invalid option value specified for 'design'` | Write `[set d]` instead of `$d`, and cell names instead of wildcards (`get_cells -hier gen_v2.u_engine`). Look at the line in the console before Enter. A file run with `source` is not affected. |
| An error in the first command of a line | | Tcl stops there: nothing after it ran. |

## 9. Problems

| What you see | Cause | Fix |
|---|---|---|
| `Top module 'tb_conv_accel_top' is currently invalid in sim_1` after *Save As* | simulation fileset only | let Vivado choose, or remove the testbench from *Simulation Sources* ([section 3.1](#L39)) |
| `conv_engine_v2` is a second top; `layer_setup`, `loop_nest`, `addr_gen`, `conv_core_v1` missing | only the files new since v1 were added | add all 23 files ([section 3.2](#L44)) |
| `design_1_wrapper.vhd` lies in the `.gen` folder of the old project | left over from *Save As* | remove it, *Create HDL Wrapper*, *Set as Top* ([section 3.3](#L76)) |
| `accel_probe` prints `VERSION 0` with a bitstream built for v3 | `synth_1` linked an old v1 netlist of the accelerator | [section 4](#L107), then the check of [section 2](#L15) |
| `synth_1` log: `synthesizing module 'design_1_conv_accel_bd_zed_0_0' [.../design_1_conv_accel_bd_zed_0_0_stub.vhdl]`, no `conv_core_v3` | out of context per IP, accelerator not synthesized from the sources | Global, reset ([section 3.4](#L87)) |
| `ERROR: [Synth 8-3302] unable to open file 'compute-engine/bram/w_rom.mem'`, then `[Synth 8-421] mismatched array sizes` | relative ROM path, synthesis runs in `<project>.runs/synth_1` | absolute paths in the checkout's wrapper ([section 3.2](#L44)) |
| `synth_design -top conv_accel_bd_zed`, log `conv_accel_bd_zed.vds`, `PS7 0`, or the top is `conv_accel_bd_zed` after an export | an export with the first version of the script (`synth_design -rtl -top`) made the accelerator the top | `set_property top design_1_wrapper [current_fileset]` |
| `read_checkpoint -auto_incremental ... zync-7000-radl.srcs/...`, `Replacing file .../zync-7000-radl.srcs/...` | incremental synthesis with the old project's reference | `AUTO_INCREMENTAL_CHECKPOINT 0` ([section 3.4](#L87)) |
| `smartconnect_1 ... Low-area mode ... WRAP bursts are not supported` | register path, single accesses only | nothing |
| `ERROR: [Common 17-162] Invalid option value specified for 'design'` | a `$` was lost on the way into the console | [section 8](#L186) |
| `invalid command name "<path>"` | a `\` line continuation was lost | [section 8](#L186) |

## 10. Results of 2026-12-26

**Build:** Vivado 2023.2, `xc7z020clg484-1`, project copied from the v1 project, `FCLK_CLK0` 100 MHz. v3 synthesized: the check of [section 2](#L15) passed with 96 RAMB36 and `PS7 1`. **Not recorded here yet:** WNS, TNS and WHS at 10 ns, DSP and LUT counts and the commit of the checkout; they are in `SUMMARY.txt` of the export of the v3 build ([section 5](#L132)).

**Board, v3:** not run yet.

**Board, the v1 bitstream of [section 4](#L107)** (old v1 netlist, sources unknown), `accel_probe` at `set_rate` 99,999,999 Hz, `prog_done` 1, `MemTotal` 496,944 kB, all checks pass:

| Layer | MACs | CYCLES at 100 MHz | Clocks per MAC at 100 MHz | Clocks per MAC at 10 MHz (2026-11-18) |
|---|---|---|---|---|
| `tiny_a` | 5,670 | 355,768 | 62.7 | 44 |
| `tiny_b` | 29,160 | 1,697,153 | 58.2 | 41 |
| `tiny_c` | 612 | 42,787 | 69.9 | 49 |
| `tiny_d` | 288 | 17,726 | 61.5 | 44 |
| `tiny_e` | 100 | 10,161 | 101.6 | 72 |

The MACs and the 10 MHz column are from [vivado-block-design.md:105](plans/vivado-block-design.md#L105); the clocks per MAC at 100 MHz are arithmetic. More clocks per MAC at the faster clock fit a DDR wait that is fixed in time ([run-accelerator-on-board.md:93](run-accelerator-on-board.md#L93)). Which commit this netlist was built from is not known, so it is not a result for any recorded v1 build.
