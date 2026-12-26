# v3 on the ZedBoard from Ubuntu: Vivado build, export and board run

Written for the team. It records the first Vivado build of v3 (task 9 of [window-unroll.md](plans/window-unroll.md#L186)) on 2026-12-26, the traps hit on the way and how each was fixed, so that the next build avoids them. Vivado 2023.2 ran on a separate Linux PC. The board was driven from an Ubuntu laptop as in [connect-to-board.md](connect-to-board.md#L20). The general checklist is [vivado-block-design.md](plans/vivado-block-design.md); this file adds what the v3 build needs and what went wrong.

**State on 2026-12-26:** the v3 netlist is synthesized and passes the check of [section 2](#L15) (96 RAMB36). The first bitstream that reached the board was **v1 by mistake** ([section 4](#L107)). **Timing:** the second routed build meets 10 ns, WNS +0.431 ns, after the RTL fix of the first one's −4.451 ns ([section 11](#L346)). The v3 bitstream has not run on the board yet.

## 1. In short

1. *Save As* on an old project also copies its synthesis results and settings. On 2026-12-26 that built a v1 bitstream with a new date from correct v3 sources.
2. Check the **synthesized netlist** before implementation ([section 2](#L15)), and the **VERSION** line of `accel_probe` on the board: 2 for v3.
3. The checkout that Vivado reads has two lines that differ from the repo and are never committed: `BOARD := ZEDBOARD` and absolute ROM paths in the wrapper ([section 3.2](#L44)).
4. Synthesize the block design **Global**, with incremental synthesis **off**, and check that the synthesis top is **`design_1_wrapper`** ([section 3.4](#L87)).
5. Type console commands one per line, and check that no `$` or `*` got lost on the way ([section 8](#L187)).

## 2. The check: is it v3?

Run it in the Vivado Tcl console with the synthesized or the implemented design open. It has no `$` and no `*` on purpose ([section 8](#L187)):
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
| VERSION from `accel_probe` | 2 (board, 2026-12-26, [section 10](#L218)) | 0 |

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

One command per line, because the console loses `\` continuations ([section 8](#L187)). Replace `<checkout>` with the folder of the repo on the Vivado PC:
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
| Incremental synthesis off | `set_property AUTO_INCREMENTAL_CHECKPOINT 0 [get_runs synth_1]` | *Settings > Synthesis > Incremental synthesis*, disable | The copied project took its reference checkpoint from the old project's folder (`zync-7000-radl.srcs/utils_1/imports/synth_1/design_1_wrapper.dcp`), and Vivado overwrote that file there. `AUTO_INCREMENTAL_CHECKPOINT 0` alone does not remove that reference; also run `set_property INCREMENTAL_CHECKPOINT {} [get_runs synth_1]` ([section 11.3](#L389)). |
| `.bin` next to the `.bit` | `set_property STEPS.WRITE_BITSTREAM.ARGS.BIN_FILE true [get_runs impl_1]` | *Settings > Bitstream > -bin_file* | The board loads the `.bin` ([run-accelerator-on-board.md section 5](run-accelerator-on-board.md#L66)). Check it again after resetting the runs: the rebuild of 2026-12-26 wrote no `.bin` ([section 11.3](#L389)). |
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

**What happened.** The project was copied from the v1 project with *Save As*, the v3 sources were added, the module refreshed, the wrapper regenerated, and *Generate Bitstream* clicked. `synth_1` finished at 16:34:49, the bitstream at 16:36:58. On the board (Ubuntu laptop, 100 MHz) `accel_probe` printed `VERSION 0 (weights in DDR)` and passed all checks, so the bitstream was v1 ([section 10](#L214) has its numbers).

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
- That first export came from the **v1 bitstream** of [section 4](#L107). Export again after the v3 build. The first version also made `conv_accel_bd_zed` the synthesis top, because its RTL step used `-top`. The repo version elaborates the project top, puts the top back if Vivado changes it, and prints the top at the end. After an export with the old version, set the top back to `design_1_wrapper` before the next synthesis. Do not reuse an export folder: on 2026-12-26 a fixed folder name kept the `.bin` of an older build next to the new `.bit` ([section 11.3](#L389)).
- The schematics skip instances with `[...]` in the name (for-generate), because `get_cells` reads the brackets as a pattern.

## 6. Board run from Ubuntu: what differs for v3

The steps are those of [connect-to-board.md](connect-to-board.md#L20) (Step 2 Ubuntu, Step 3, Step 4 *On Ubuntu*), then [run-accelerator-on-board.md sections 2 to 7](run-accelerator-on-board.md#L25). Its section 1 is for Windows; the Ubuntu side of it is in connect-to-board.md. Differences for v3:

- **Package**, from the repo root: `sudo docker run --rm -v "$PWD:/work" -w /work/c radl-tf1 make package-accel` writes `build/board-accel.tar.gz` (3,471,903 bytes on 2026-12-26, built before the rebase of that day; rebuild after any change in `c/`).
- **Bitstream**: put the `.bin` and `.bit` into `build/bitstream/`, which is git-ignored and served by the file server. Not into the repo root (on 2026-12-26 `v3_zedboard.bit` was left there, untracked). Check its header ([section 2](#L15)), and that the `.bin` is not older than the `.bit` of the build whose timing you checked ([section 11.3](#L389)). **Load a byte-swapped `.bin`** (sync word `66 55 99 aa`): Vivado's `-bin_file` keeps the `.bit` byte order (`aa 99 55 66`), and only the swapped form has been loaded on this board. Make it from the `.bit` with `python3 tools/bit2bin.py <file>.bit build/bitstream/<file>.bin` ([bit2bin.py](../tools/bit2bin.py#L1), no Vivado needed); it also prints the header. Check the result with `xxd <file>.bin | sed -n 4p`: the line must start with `6655 99aa`.
- **Clock**: `echo 100000000 > /sys/class/fclk/fclk0/set_rate` only if the build has WNS ≥ 0 at 10 ns ([section 7](#L171)). Read it back: `99999999` on 2026-12-26.
- `MemTotal` on 2026-12-26 with `mem=496M`: 496,944 kB, below the 507,904 kB limit of [run-accelerator-on-board.md section 3](run-accelerator-on-board.md#L53).
- **Probe with the export folder**: `./armhf/accel_probe ../build/export $OPT`. Only with it does the probe read the ROM images and check the results of the ROM layers ([accel_probe.c:203](../c/accel_probe.c#L203)). The first lines must say `VERSION 2 (weights in ROM)`. **`VERSION 0` means a v1 bitstream: stop**, and see [section 4](#L107).
- **Golden layers**: `./armhf/accel_golden ../build/export <layer> $OPT` prints `(VERSION 2)` and CYCLES. Compare with the simulated cycles of [window-unroll.md section 5](plans/window-unroll.md#L119), for example `stem` 453,190 and the frame 5,306,501 on the ZedBoard (about 53 ms at 100 MHz), simulated after the timing changes of 2026-12-26 (group-sum stage in `pe_lane`, write stage of `input_buf`). The board adds about 40 to 55 clocks per layer for the real DDR ([section 10](#L214)).
- **Scripted console (optional):** instead of typing into `screen`, the run of 2026-12-26 was driven from a PC terminal with [board_send.sh](../tools/board_send.sh#L1). Set the port once (`stty -F $PORT 115200 raw -echo -echoe -echok -ixon cs8 -cstopb -parenb`), keep one reader on it (`cat $PORT >> board.log &`), then send each line with `tools/board_send.sh "<command>; echo DONE" DONE`. It sends one character every 4 ms, because lines written at once lost characters in the board's UART input. Only *Reset* still needs a hand: a loop that sends Enter every 0.2 s catches U-Boot's 3 s countdown.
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
| `ERROR: [Common 17-162] Invalid option value specified for 'design'` | a `$` was lost on the way into the console | [section 8](#L187) |
| `invalid command name "<path>"` | a `\` line continuation was lost | [section 8](#L187) |
| Unsure which `.bin` the board takes; the `.bin` from Vivado starts `aa99 5566` at byte 0x30 | `write_bitstream -bin_file` keeps the `.bit` byte order | `tools/bit2bin.py` on the `.bit`; the swapped `.bin` loaded with `prog_done` 1 ([section 6](#L158)) |
| A scripted command arrives with letters missing (`mount-t devtmpfs devt mpfs`, `ech IF_OK`) | the whole line written at once overruns the board's UART input | send one character every 4 ms, as [board_send.sh](../tools/board_send.sh#L1) does |
| `sh: echo: write error: Invalid argument` at `echo fclk0 > $D/fclk_export` | `fclk0` is already exported (a second bitstream loaded without a Reset) | nothing; read `set_rate` back as usual |

## 10. Results of 2026-12-26

**Build:** Vivado 2023.2, `xc7z020clg484-1`, project copied from the v1 project, `FCLK_CLK0` 100 MHz. v3 synthesized: the check of [section 2](#L15) passed with 96 RAMB36 and `PS7 1`. First routed build: WNS −4.451 ns. After the RTL fix the second routed build (commit `cdfd7c6`, bitstream 20:04:06) meets 10 ns: WNS +0.431 ns, TNS 0, WHS +0.023 ns, DSP 20, RAMB36 96, RAMB18 1, 7,526 LUT cells, 8,972 FF ([section 11.4](#L403)).

**Board, v3 (*measured*, 2026-12-26 evening):** bitstream `design_1_wrapper_v3_100mhz.bit`, header 20:24:48. It was written with `write_bitstream -force -bin_file` from the routed run of the table in [section 11.4](#L403); Vivado with that run open printed `WNS 0.431  run 0.431291`. The `.bin` that Vivado wrote is not byte-swapped (`aa 99 55 66`), so the board got a swapped `.bin` made from the `.bit` (sync word `66 55 99 aa`, the format that loaded earlier that day). Package `build/board-accel.tar.gz` of 15:06 (no change in `c/` since, and the ROM images in it have the same md5 as the ones the bitstream was built from). Same boot as above: `mem=496M`, `MemTotal` 496,944 kB, `prog_done` 1, `set_rate` 100000000 read back 99,999,999. Full console log: [results/v3-board-2026-12-26.out](results/v3-board-2026-12-26.out#L1).

- `accel_probe ../build/export $OPT`: **`VERSION 2 (weights in ROM)`**, `ROM offset errors checked`, `all checks pass`. CYCLES `tiny_a` 5,764, `tiny_b` 4,358, `tiny_c` 865, `tiny_d` 366, `tiny_e` 391 (v1 at the same clock: 355,768 to 10,161, table below).
- **All nine golden layers bit-exact** (frame f000). CYCLES against the simulation of [window-unroll.md section 5](plans/window-unroll.md#L119), which was made before the timing fix of [section 11.2](#L375):

| Layer | Board, run 1 | Board, run 2 | Simulated before the fix (2026-12-15) | Simulated after the fix (2026-12-26) | Board − simulated after the fix (run 1 / run 2) |
|---|---|---|---|---|---|
| `stem` | 453,230 | 453,233 | 453,188 | 453,190 | +40 / +43 |
| `b1c1` | 809,174 | 809,173 | 809,132 | 809,134 | +40 / +39 |
| `b1c2` | 809,173 | 809,190 | 809,132 | 809,134 | +39 / +56 |
| `b2c1` | 407,765 | 407,765 | 407,723 | 407,727 | +38 / +38 |
| `b2c2` | 806,040 | 806,039 | 805,993 | 805,997 | +43 / +42 |
| `b2sc` | 407,766 | 407,757 | 407,716 | 407,717 | +49 / +40 |
| `b3c1` | 404,631 | 404,630 | 404,587 | 404,589 | +42 / +41 |
| `b3c2` | 804,478 | 804,479 | 804,427 | 804,429 | +49 / +50 |
| `b3sc` | 404,629 | 404,622 | 404,579 | 404,584 | +45 / +38 |
| **Sum, one frame** | **5,306,886** | **5,306,888** | **5,306,477** | **5,306,501** | **+385 / +387 (0.007 %)** |

  **The +409 against the old simulation splits into +24 from the RTL and +385 from the DDR** (run 1; +387 in run 2). The two pipeline stages of the timing fix cost 1 to 5 clocks per layer, 24 per frame (estimated before the run: about 2 per layer, 18): the new `--golden-win` run of 2026-12-26 (`CYCLES v3: ... frame 5306501`, all nine bit-exact, same RTL as the bitstream). The rest, 38 to 56 clocks per layer, about 43 on average, is the real DDR, slower than the simulated memory in the fill and the writes. That is 0.007 % of the frame.
- **`camus_accel ../build/export 200 $OPT`, the whole test set:** accuracy **0.9550**, `bit-exact vs test_logits.bin: yes (0 of 200 frames differ)`, latency per frame mean **175.612 ms** (min 175.473, max 175.824, whole frame with the ARM steps), 200 of 200 frames over the 33 ms deadline, 9 accelerator calls and **5,306,863 CYCLES per frame**. Wall time 35.2 s. A first run with 10 frames gave mean 175.586 ms, bit-exact.
- **Repeat (about 21:00, the same bitstream):** the `.bit` was copied again at 20:54, but its header still says 20:24:48 and the converted `.bin` has the same md5 (`7b5c0884…`), so it is the same build. Loaded again without a Reset, then the same programs: `accel_probe` all checks pass (`tiny_c` 864, `tiny_d` 365, `tiny_e` 390, one clock less than the first run), all nine golden layers bit-exact with a sum of **5,306,888** CYCLES (first run 5,306,886; single layers moved between −9 and +17 clocks), `camus_accel` 200 frames: accuracy 0.9550, bit-exact, mean **175.617 ms** (min 175.502, max 175.848), 5,306,862 CYCLES per frame. The two runs differ by 0.003 % in frame time and 0.0004 % in clocks: the result is repeatable, and the few clocks of spread per layer are the DDR's.
- **Where the frame time goes** (*arithmetic*): accelerator 5,306,863 clocks / 99,999,999 Hz = **53.07 ms**, the ARM part the remaining **122.5 ms (70 %)**. The accelerator part matches the 53.1 ms of [section 7](#L171).
- **Against earlier results** (*arithmetic*): v1 took 33.8 s per frame at a 70 MHz request ([run-accelerator-on-board.md section 6](run-accelerator-on-board.md#L92)), so v3 is about 190 times faster per frame. The CPU-only `camus_naive_O2` took about 1,376 ms per frame ([board-session.md section 2b](board-session.md#L89)), so v3 is about 7.8 times faster.
- **Consequence for the clock ([section 7](#L171), "Order"):** the ARM part, not the accelerator, sets the frame time now. At 166.7 MHz the accelerator part would drop to about 32 ms, but the frame would still take about 154 ms (*arithmetic*, ARM time held fixed). The next gain is in the ARM steps (uncached `/dev/mem` buffer, [board_platform.c:66](../c/board_platform.c#L66)), not a faster PL clock.

**Board, the v1 bitstream of [section 4](#L107)** (old v1 netlist, sources unknown), `accel_probe` at `set_rate` 99,999,999 Hz, `prog_done` 1, `MemTotal` 496,944 kB, all checks pass:

| Layer | MACs | CYCLES at 100 MHz | Clocks per MAC at 100 MHz | Clocks per MAC at 10 MHz (2026-11-18) |
|---|---|---|---|---|
| `tiny_a` | 5,670 | 355,768 | 62.7 | 44 |
| `tiny_b` | 29,160 | 1,697,153 | 58.2 | 41 |
| `tiny_c` | 612 | 42,787 | 69.9 | 49 |
| `tiny_d` | 288 | 17,726 | 61.5 | 44 |
| `tiny_e` | 100 | 10,161 | 101.6 | 72 |

The MACs and the 10 MHz column are from [vivado-block-design.md:105](plans/vivado-block-design.md#L105); the clocks per MAC at 100 MHz are arithmetic. More clocks per MAC at the faster clock fit a DDR wait that is fixed in time ([run-accelerator-on-board.md:93](run-accelerator-on-board.md#L93)). Which commit this netlist was built from is not known, so it is not a result for any recorded v1 build.

### 10.1 What the v3 board run showed

Confirmed:
1. **v3 is correct on the hardware.** All nine golden layers bit-exact, all 200 test frames bit-exact against `test_logits.bin`, accuracy 0.9550 as the software model. Twice.
2. **100 MHz holds on the board, not only in Vivado.** WNS +0.431 ns on paper, and no error in two full runs at 99,999,999 Hz.
3. **The hypothesis held.** Calculated from 4.1 and the v1 board run only, the frame should take 175.60 ms (52.83 ms accelerator, 122.77 ms ARM); it took 175.61 ms ([section 10.2](#L274)). The accelerator part came out 0.46 % slower than calculated, because the fixed part of each layer (fill, last writes) does not shrink with 9 MACs. Earlier predictions of this project were often far off (v1's address-generation rewrite, [addr-gen-rewrite.md](plans/addr-gen-rewrite.md#L81)).
4. **DDR no longer matters for the accelerator.** The real DDR adds about 40 to 50 clocks per layer to the fill and the writes. In v1 the DDR wait was almost all of the time (about 60 clocks per MAC at 66.7 MHz).

New:

5. **The bottleneck has moved to the ARM.** Of 175.6 ms per frame the accelerator takes 53.1 ms; the other **122.5 ms (70 %)** is the ARM's part: preparing the layer inputs, reading the results and the steps that still run on the CPU, all through the uncached `/dev/mem` buffer ([board_platform.c:66](../c/board_platform.c#L66)). It was already in the v1 numbers (122.77 ms of 33.8 s), but nobody had calculated it before the run; [section 7](#L171) only said it *may* be large.
6. **A faster PL clock gains little now.** At 166.7 MHz the accelerator part would be about 32 ms, the frame still about 154 ms (*arithmetic*, ARM time held fixed). The next gain is on the ARM side: cached buffers, fewer copies, or the remaining steps moved into the PL.
7. **33 ms is still out of reach:** 175.6 ms is 5.3 times the deadline. The accelerator part alone (53.1 ms) is 1.6 times.

Two build traps it caught:

8. **A bitstream with today's date can hold an old build.** The first `.bit` of the day read `VERSION 0` on the board: a v1 netlist ([section 4](#L107)). The VERSION line of `accel_probe` caught it before any layer ran.
9. **Vivado's `.bin` has the other byte order.** The board loaded a byte-swapped `.bin` made with [bit2bin.py](../tools/bit2bin.py#L1); Vivado's `-bin_file` output was not tried ([section 6](#L158)).

### 10.2 Hypothesis and measurement

**How the expected numbers are made.** Every expected number below is *calculated* from the version before the optimization and the optimization's claim, with no number of the optimized design in it: no v3 simulation, no v3 board result. The calculation was done on 2026-12-26 after the run, from data that existed before it.

Inputs, all from before the v3 run:
- **4.1, the code before the window unroll** (input buffer, one MAC per clock): its clocks per layer from the `--golden-xbuf` simulation of 2026-12-16 ([full-burst-plan.md, End result](full-burst-plan.md#L217); 4.1 never ran on a board, so its simulation is the only measurement of it).
- **v1 on the board, 2026-11-25, the last version measured on the board:** 33,802.861 ms per frame, 2,245,339,410 accelerator clocks at about 66.7 MHz ([run-accelerator-on-board.md section 6](run-accelerator-on-board.md#L92)). That gives the ARM part of a frame: 33,802.86 − 2,245,339,410 / 66.667 MHz = 33,802.86 − 33,680.09 = **122.77 ms**. *Assumption:* 66.667 MHz (1000 MHz / 15) is what the kernel set; it was not read back in that run.

The hypotheses of v3:
- **H1, 9 MACs per clock:** a 3×3 layer with more than one input channel takes 1/9 of its 4.1 clocks. The stem (one input channel, 9 reads per output element, U7) and the 1×1 layers (`b2sc`, `b3sc`, one tap) keep their 4.1 clocks. The plan's "4.2 compute" column in [window-unroll.md section 5](plans/window-unroll.md#L119) is the same claim applied to the MACs.
- **H2, 100 MHz:** the routed build meets 10 ns (WNS +0.431 ns, [section 11.4](#L403)), so it runs at 100 MHz.
- **H3, the ARM part does not change:** v3 changes only the PL. The ARM steps per frame are the same code as in the v1 run; the two changes to `c/` since then (`eb5bf98`, `5d51ef7`) concern the weight upload, which runs once before the timed loop ([camus_accel.c:247-248](../c/camus_accel.c#L247-L248), timed from [line 269](../c/camus_accel.c#L269)).

**Clocks per layer, H1 against the board** (first board run):

| Layer | 4.1, before (simulated) | H1 | Expected | Board | Board − expected |
|---|---|---|---|---|---|
| `stem` | 453,181 | unchanged | 453,181 | 453,230 | +49 (+0.01 %) |
| `b1c1` | 7,231,646 | ÷ 9 | 803,516 | 809,174 | +5,658 (+0.70 %) |
| `b1c2` | 7,231,646 | ÷ 9 | 803,516 | 809,173 | +5,657 (+0.70 %) |
| `b2c1` | 3,618,973 | ÷ 9 | 402,108 | 407,765 | +5,657 (+1.41 %) |
| `b2c2` | 7,228,510 | ÷ 9 | 803,168 | 806,040 | +2,872 (+0.36 %) |
| `b2sc` | 407,712 | unchanged | 407,712 | 407,766 | +54 (+0.01 %) |
| `b3c1` | 3,615,838 | ÷ 9 | 401,760 | 404,631 | +2,871 (+0.71 %) |
| `b3c2` | 7,226,941 | ÷ 9 | 802,993 | 804,478 | +1,485 (+0.18 %) |
| `b3sc` | 404,574 | unchanged | 404,574 | 404,629 | +55 (+0.01 %) |
| **Frame** | **37,419,021** | | **5,282,529** | **5,306,886** | **+24,357 (+0.46 %)** |

**Where H1 was off.** H1 divides the whole 4.1 time by 9, also the fixed part of each layer: the fill of the input buffer and the last writes, 1,597 to 6,302 clocks per layer in 4.1 (its clocks minus its MACs). That part does not get faster with 9 MACs. Keeping it whole instead of a ninth gives 23,852 of the 24,357 clocks. The rest, 505 clocks, is the real DDR (385, against the v3 simulation of [section 10](#L214)), the two pipeline stages of the timing fix (24) and about 96 clocks of start-up of the window pipeline (*not separated*). A better H1: (4.1 clocks − fixed part) ÷ 9 + fixed part.

**The frame, all hypotheses against the board:**

| Quantity | Calculation | Expected | Measured | Error |
|---|---|---|---|---|
| Accelerator clocks per frame | H1 over the nine layers | 5,282,529 | 5,306,886 (golden layers), 5,306,863 (`camus_accel` mean) | +0.46 %, the fixed part above |
| Accelerator time per frame | H1 and H2: 5,282,529 / 100 MHz | 52.83 ms | 53.07 ms | +0.46 % |
| ARM part per frame | H3: v1's frame minus v1's accelerator time | 122.77 ms | 122.54 ms (175.612 − 53.07) | −0.2 % |
| **Frame time** | 52.83 + 122.77 ms | **175.60 ms** | **175.61 ms** (175.612 and 175.617) | **+0.01 %** |
| Fewer clocks than 4.1 | 37,419,021 / 5,282,529 | 7.08 times | 7.05 times | the fixed part |
| Faster than v1 per frame | 33,802.86 / 175.60 | 192.5 times | 192.5 times | — |
| Faster than the CPU (`camus_naive_O2`, 1,376 ms, [board-session.md section 2b](board-session.md#L89)) | 1,376 / 175.60 | 7.84 times | 7.84 times | — |
| Against the 33 ms deadline | 175.60 / 33 | 5.32 times over | 5.32 times over | — |
| Share of the ARM part | 122.77 / 175.60 | 70 % | 70 % | — |

- **H3 alone says what the v3 run showed as its main result:** the ARM part was in the v1 numbers all along, at 0.4 % of v1's frame. Once the accelerator got fast, the same 123 ms became 70 % of the frame. Nobody had calculated it before the run; [section 7](#L171) only said it *may* be large.
- The frame time comes out almost exact although the accelerator part is 0.46 % high, because the ARM part came out 0.2 % low. Both errors are small; the agreement to 0.01 % is partly luck.

**Checks, not hypotheses** (pass or fail, nothing to calculate):

| Check | Result |
|---|---|
| The bitstream is v3 (`VERSION 2`) | `VERSION 2 (weights in ROM)`, both runs |
| Bit-exact | all nine golden layers and all 200 frames, both runs; accuracy 0.9550 |
| 100 MHz without errors (H2) | 99,999,999 Hz read back, no error in two full runs |
| Repeatable | frame time 175.612 and 175.617 ms (0.003 %), clocks per frame 5,306,863 and 5,306,862 |
| Board against the v3 simulation (not a hypothesis: the simulation is of the optimized design) | +38 to +56 clocks per layer, +385 and +387 per frame, 0.007 %: the real DDR ([section 10](#L214)) |

### 10.3 All versions compared

Each version's expected numbers are calculated from the version before it and its claim, as in [section 10.2](#L274). Measured only where a board run is recorded. The ARM part is the 122.77 ms of [section 10.2](#L274) in every accelerator row (H3).

| Version | Claim against the version before | Expected (calculated) | Measured on the board | v3 faster by |
|---|---|---|---|---|
| CPU only, `camus_naive_O2` | — (the baseline) | — | 1,376 ms per frame ([board-session.md section 2b](board-session.md#L89)) | **7.8 times** (measured) |
| v1, everything from DDR | — (first accelerator, no version before it to calculate from; the plan's 0.8 G clocks came from v1's own simulation, [vivado-block-design.md:109](plans/vivado-block-design.md#L109)) | — | 2,245,339,410 clocks, **33.8 s** per frame at about 66.7 MHz ([run-accelerator-on-board.md section 6](run-accelerator-on-board.md#L92)) | **192 times** (measured) |
| v2, weights in ROM | From v1's board runs: 45 clocks plus 230 ns of DDR wait per MAC ([run-accelerator-on-board.md:93](run-accelerator-on-board.md#L93), two-point fit) for two DDR reads per MAC, x and w. The ROM removes the w read, so both parts halve: 22.5 clocks + 115 ns per MAC | 34.0 clocks per MAC at 100 MHz, 1.27 G clocks, 12.7 s + 0.12 s = **12.8 s** per frame (16.9 s at 66.7 MHz, as [weights-in-bram.md:304](plans/weights-in-bram.md#L304)) | not built for the board, not run ([input-buffers.md:28](plans/input-buffers.md#L28)) | about 73 times (against expected) |
| 4.1, input buffer | From v2: the buffer removes the x read, the last DDR read per MAC, so one clock per MAC | 37,381,120 clocks, 373.8 ms + 122.8 ms = **497 ms** per frame at 100 MHz | not built for the board, not run (simulated: 37,419,021 clocks, [input-buffers.md:411](plans/input-buffers.md#L411)) | about 2.8 times (against expected) |
| **v3**, 9 MACs per clock | From 4.1: H1, H2, H3 of [section 10.2](#L274) | 5,282,529 clocks, 52.83 ms + 122.77 ms = **175.60 ms** per frame | **5,306,863 clocks, 53.07 ms + 122.54 ms = 175.61 ms** per frame at 100 MHz, accuracy 0.9550 | — |

- v1 and v3 ran at different clocks (about 66.7 and 100 MHz). The clock ratio of 423 does not remove that: v1 needs more clocks the faster it runs, because its DDR wait is fixed in time ([run-accelerator-on-board.md:93](run-accelerator-on-board.md#L93)).
- The v2 and 4.1 rows need their own Vivado builds (`G_XBUF => false, G_WIN => false` and `G_XBUF => true, G_WIN => false` in [conv_accel_bd_zed.vhd:92-93](../vhdl/src/conv_accel_bd_zed.vhd#L92-L93)) and board runs, open as task 9 of [window-unroll.md](plans/window-unroll.md#L186). Their measured cells will show whether the v2 and 4.1 claims hold.

## 11. Timing closure at 100 MHz (2026-12-26)

The first routed v3 build missed 10 ns by 4.451 ns. The RTL was changed for it (commit `08a1593`), the project rebuilt on the lab PC, and the second routed build meets 10 ns. This section records what failed, what was changed and why, how the rebuild went, and what it gave.

### 11.1 First routed build: WNS −4.451 ns

Export of the bitstream of 17:35 (*measured*, Vivado 2023.2, period 10.000 ns, `FCLK_CLK0` 100 MHz):

| | |
|---|---|
| Setup | WNS −4.451 ns, TNS −434.5 ns, 508 of 29,678 endpoints failing |
| Hold | WHS +0.031 ns, met |
| Resources | DSP 20 (`pe_lane` 9, `layer_setup` 8), RAMB36 96 (`input_buf` 64, `weight_rom` 32), RAMB18 1 |

Two causes, neither of them the arithmetic of v3 itself:

1. **The adder tree of `pe_lane` became one chain of DSPs.** Vivado put each of the 9 products and the add behind it into one DSP48E1 and chained the DSPs through their cascade port (PCIN), with no register in between. The tree written as 3 + 3 + 3 became one chain: the worst path ran through 8 DSPs in one clock, 12.703 ns, of which 12.689 ns DSP logic and 0.014 ns wiring. It fails only the 48 bits of `s_sum_reg`, but it sets the clock of the whole design. Yosys had estimated 4.8 ns because it puts these adds into the fabric ([window-unroll.md:207](plans/window-unroll.md#L207)).
2. **A few control signals with very high fanout** (the other ~460 failing endpoints, down to −1.8 ns):

| Net | Loads | Worst slack | What it is |
|---|---|---|---|
| `u_setup/s_setup_done` | 1,076 | −1.814 ns, 11.1 ns of wiring | the one-clock start pulse of `loop_nest`, `addr_gen` and `window_gen` |
| `s_wr_idx[13]_i_1_n_0`, `s_wr_idx` | 544 each | −1.483 ns, −0.608 ns | enable and clear of the fill index of `input_buf`; Vivado had copied the index once per BRAM (64) and every copy carried them |
| `u_setup/s_cfg_reg[fx][2]_1` | 593 | −0.336 ns | the compare of `fx` that feeds the `s_p` copies in `window_gen` |
| `u_regs/SR[0]` | 718 | −0.276 ns | the inverter of `aresetn` |
| `u_setup/s_done_reg_7` | 589 | −0.095 ns | the enable of the `s_p` copies |

At that point the bitstream could have run at about 66.7 MHz (1 / 14.45 ns ≈ 69.2 MHz, *arithmetic*); this was not done.

### 11.2 The fix (commit `08a1593`)

| Change | Where | Effect | Cost |
|---|---|---|---|
| A register after each group of 3 products | [pe_lane.vhd:8-10](../vhdl/src/compute-engine/pe_lane.vhd#L8-L10), decision U12 revised ([window-unroll.md:155](plans/window-unroll.md#L155)) | every DSP chain ends after 3 DSPs, with the group sum in the P register of the last one | one more enabled edge from the last term to the result, 5 instead of 4 |
| `LANE_EDGES = 5`, one constant for that count | `camus_pkg`, used by `conv_core_v3` (`C_PIPE = 1 + LANE_EDGES`) and checked by `tb_pe_lane` | the next change of the lane cannot leave the core or the testbench behind | none |
| `max_fanout` 64 on the done register of `layer_setup` | [layer_setup.vhd](../vhdl/src/compute-engine/layer_setup.vhd) | Vivado copies the register, at most 64 loads per copy | none, same behaviour |
| A registered reset per block (`axi_lite_regs`, engine, `axi_ddr_master`), each with `max_fanout` 64 | [conv_accel_top.vhd](../vhdl/src/conv_accel_top.vhd) | no inverter with 718 loads; a register is the reliable case of `max_fanout` | reset asserts and releases one clock later than `aresetn`; safe because the SmartConnects are in reset in that clock |
| A write stage in front of `input_buf` | [conv_engine_v2.vhd](../vhdl/src/compute-engine/conv_engine_v2.vhd) | write enable, index and word come from plain registers, so Vivado copies the index without the enable logic | the fill ends one clock later; every reader waits for `s_fill_done`, which also comes one clock later, so no read meets the last write |
| Implementation strategy `Performance_ExplorePostRoutePhysOpt` | Vivado setting of `impl_1` | physical optimization after routing, for the two LUT nets left unchanged | longer implementation |

- **Not changed in the RTL:** the two LUT nets of `window_gen` (`fx` compare and the enable of the `s_p` copies). Synthesis makes them; there is no signal in the VHDL to put an attribute on. A real fix would be a register between `s_p` and the read address of `input_buf`, one clock of read latency in `window_gen`.
- **Verified before the rebuild:** `run_axi_regression.sh --quick`, 254 of 254 runs on the ZedBoard and on the Ultra96 (GHDL). The simulated cycles per layer were not re-run (`--golden-win`); they grow by about 2 clocks per layer with a fill (*estimate*).

### 11.3 The rebuild on the lab PC, and what went wrong

1. **`git pull` brought back the repo values.** `BOARD := ULTRA96` and the relative ROM paths replaced the two local edits of [section 3.2](#L44). Make both edits again after every pull. If the pull refuses because of them: `git checkout -- vhdl/src/camus_pkg.vhd vhdl/src/conv_accel_bd_zed.vhd`, pull, edit again.
2. **One console line** closed the open designs, refreshed the module, regenerated the block design, set the top and the strategy, turned incremental synthesis off, reset `synth_1` and synthesized. `update_compile_order ... is not intended for use in the GUI` is only an INFO. The synthesis log confirmed the fix before implementation:
   - `synth_design -top design_1_wrapper`, the v3 path built from the checkout, no `cannot open`;
   - the DSP report of `pe_lane` shows three groups of `(A'*B')'`, `PCIN+(A'*B')'`, `(PCIN+(A'*B')')'`, the last one with PREG = 1: each chain ends after 3 DSPs;
   - DSP 20, RAMB36 96, RAMB18 1, PS7 1; 0 errors, 0 critical warnings.
3. **Incremental synthesis was still on.** The log still showed `read_checkpoint -incremental .../zync-7000-radl.srcs/utils_1/imports/synth_1/design_1_wrapper.dcp`: `AUTO_INCREMENTAL_CHECKPOINT 0` does not remove a reference checkpoint that the run has as a fixed setting. `set_property INCREMENTAL_CHECKPOINT {} [get_runs synth_1]` removes it. This build was not affected: Vivado ran a full synthesis anyway (`No compile time benefit to using incremental synthesis`).
4. **The console hung after synthesis.** The `open_run synth_1` at the end of the line never finished: every later command answered "cannot be run because another command is running", with no dialog open and a finished tick on the run. Two windows "invalid argument" came up as well; their cause was not found. Free memory had dropped to 2.6 GB (Vivado's peak was 17.7 GB). **Fix: restart Vivado** (*File > Exit*, or `pkill -f vivado`); the runs and settings are on disk. After the restart the check of [section 2](#L15) passed: `gen_v1.u_engine 0`, the four v3 instances 1, strategy `Performance_ExplorePostRoutePhysOpt`. With little memory, close the synthesized design (`close_design`) before `launch_runs impl_1`; implementation runs in its own process.
5. **Implementation** with that strategy wrote `design_1_wrapper.bit` at 20:04:06.
6. **The export hid two traps.** It was run with the first, pasted version of the script, into a fixed folder name (`export_v3_ts`) instead of the time-stamped default:
   - **The `.bin` in the export was the old one.** This build wrote no `.bin`: the `-bin_file` setting of `impl_1` was gone after the runs were reset (*likely cause*), so only the `.bit` of 20:04 was new. The `design_1_wrapper.bin` in the reused folder was left from the first export (17:35), the build with WNS −4.451 ns. Loaded on the board, it would have run the failing build. Fix: with `impl_1` open, `write_bitstream -force -bin_file [get_property DIRECTORY [get_runs impl_1]]/design_1_wrapper_v3_100mhz.bit`, and compare the time of the `.bin` with the `.bit`.
   - **The old script made `conv_accel_bd_zed` the synthesis top again** (its RTL step used `-top`, [section 4](#L107)). Before the next synthesis: `set_property top design_1_wrapper [current_fileset]`. The repo version of the script ([tools/vivado_export_all.tcl](../tools/vivado_export_all.tcl)) does not change the top and writes into a new time-stamped folder each run; it is not committed yet, so the lab PC does not have it.

### 11.4 Result: WNS +0.431 ns

Second routed build (*measured*, export of 20:06):

| | First build (17:35) | Second build (20:04) |
|---|---|---|
| Setup | WNS −4.451 ns, TNS −434.5 ns | **WNS +0.431 ns, TNS 0** |
| Hold | WHS +0.031 ns | WHS +0.023 ns |
| Period, FCLK | 10.000 ns, 100 MHz requested and actual | same |
| DSP48E1, RAMB36, RAMB18 | 20, 96, 1 | 20, 96, 1 |
| LUT cells, FF | 7,481, 9,233 | 7,526, 8,972 |
| Sources | commit `2652c00` plus the two local edits | commit `cdfd7c6` plus the two local edits |
| Implementation strategy | default | `Performance_ExplorePostRoutePhysOpt` |

The worst paths now, both met:

| Slack | From | To | Path |
|---|---|---|---|
| +0.431 ns | `u_regs/s_regs_reg[9][14]` (a layer register) | `FSM_sequential_s_xstate_reg[0]` of `conv_engine_v2` | 9.338 ns, 14 logic levels (6 CARRY4): the input-size sum of `G_XBUF` at layer start |
| +0.438 ns | `u_setup/s_const_reg[x_org]` | `u_win/s_p_reg[12]_rep__15` | 9.367 ns, 1 LUT, 94 % wiring: into the `s_p` copies of `window_gen` |

- The DSP chain and the high-fanout nets of [section 11.1](#L350) are gone from the worst paths and from the top of the fanout report.
- **The margin is small.** The next board clock, 111.1 MHz, needs 9 ns; with these paths that is about −0.57 ns (*arithmetic*). It would need at least the two paths above fixed: the size sum split over two clocks, and a register between `s_p` and the read address of `input_buf`.
- This is a Vivado result, not a board result ([glossary: Vivado timing vs. board result](glossary.md)).

### 11.5 Problems of the rebuild

| What you see | Cause | Fix |
|---|---|---|
| After `git pull` the build is for the Ultra96 or cannot open the ROM files | the pull restored `BOARD := ULTRA96` and the relative ROM paths | make the two local edits again ([section 3.2](#L44)) |
| `read_checkpoint -incremental ... zync-7000-radl.srcs/...` although `AUTO_INCREMENTAL_CHECKPOINT` is 0 | a fixed reference checkpoint on the run | `set_property INCREMENTAL_CHECKPOINT {} [get_runs synth_1]` |
| "cannot be run because another command is running", no dialog, run finished | the previous console line hangs (here `open_run`, with little free memory) | restart Vivado; close designs before `launch_runs` |
| Window "invalid argument" (twice) | not found | note the console line before it; it did not affect the build |
| The `.bin` is older than the `.bit` | `-bin_file` was not set for this build; the `.bin` is left from an earlier export in the same folder | `write_bitstream -force -bin_file <impl_1>/design_1_wrapper_v3_100mhz.bit`; use a new export folder per build |
| The synthesis top is `conv_accel_bd_zed` after an export | the first, pasted export script | `set_property top design_1_wrapper [current_fileset]`; use the repo script |

### 11.6 Still open

1. ~~Write the `.bin` of this build and copy it to `build/bitstream/`, then the board run of [section 6](#L158)~~ **Done 2026-12-26** ([section 10](#L214)): `VERSION 2`, all nine golden layers bit-exact, `camus_accel` bit-exact on 200 frames with accuracy 0.9550, 5,306,863 CYCLES and 175.6 ms per frame at 100 MHz (53.1 ms of it the accelerator).
2. ~~The simulated cycles after the fix (`--golden-win`)~~ **Done 2026-12-26:** frame 5,306,501 on the ZedBoard, all nine golden layers bit-exact, in [window-unroll.md section 5](plans/window-unroll.md#L119) and against the board in [section 10](#L214).
3. Commit the repo version of the export script, so the lab PC can use it.
