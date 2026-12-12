# Ultra96-V2: run the naive C baseline and the v1 accelerator

Written 2026-12-02 for the first sessions on the **Ultra96-V2** (Zynq UltraScale+ ZU3EG, 4 x Cortex-A53, 2 GB LPDDR4), running **PetaLinux 2020.1**, reached over **SSH only** (no UART pod, so U-Boot cannot be reached). Step A1 was done on 2026-12-02; its findings are in the table below and its raw output in section E. The rest has not been run on this board yet. Facts marked *(check)* are from memory: confirm them on the board or in UG1085/UG1087, and correct this file. The ZedBoard versions of these steps are in [board-session.md](../board-session.md), [run-accelerator-on-board.md](../run-accelerator-on-board.md) and [vivado-block-design.md](../plans/vivado-block-design.md) (section 9 has the Ultra96 notes).

Order: part A (naive C) needs only the PC and the board. Part B needs an Ultra96 bitstream, which does not exist yet (`build/bitstream/` holds the ZedBoard one).

Replace `<user>@<ip>` with your SSH login. Commands marked `sudo` need root; drop `sudo` if you log in as root.

| | Ultra96-V2 |
|---|---|
| CPU | 4 x Cortex-A53, 64 bit, so `aarch64` binaries (the `armhf` ones will not run) |
| DDR | 2 GB, `0x0000_0000` to `0x7FFF_FFFF` |
| Vivado part | `xczu3eg-sbva484-1-i` *(check, the V1 board is `-1-e`)* |
| Control port | `M_AXI_HPM0_LPD`, `s_axi` was at `0x8000_0000` in the Ultra96 block design of 2026-11-18 |
| Data port | `S_AXI_HP0_FPD`, 128 bit, AXI4 |
| `BOARD` in `camus_pkg.vhd` | `ULTRA96` (main has `ZEDBOARD` today) |
| DMA memory needed | about 0.6 MB for `camus_accel` (sum of its `alloc` calls), less for the others; 1 MB is enough |

## A1. Findings on the board (done 2026-12-02)

| Item | Found | Consequence |
|---|---|---|
| OS | PetaLinux 2020.1, kernel `5.4.0-xilinx-v2020.1`, host `ultra96v2-2020-1`, no `/etc/os-release` | |
| Model string | `Avnet Ultra96 Rev1` in the device tree, the board is a V2 | probably the BSP reuses the string *(check the label on the board)* |
| Root file system | ext4 on the SD card (`/dev/mmcblk0p2`); FAT boot partition at `/media/sd-mmcblk0p1` | copied files survive a reboot |
| Tools | `gcc`, `make`, `devmem`, `fpgautil`, `taskset`, `sudo` present | build on the board (A2), runs can be pinned |
| cpufreq | `/sys/devices/system/cpu/cpufreq/` missing | the CPU clock is fixed at boot, there is no governor to set; read the clock in A4 |
| Kernel RAM | System RAM `0x0000_0000` to `0x3ECF_FFFF` and `0x3EE4_8000` to `0x7FEF_FFFF`; the hole between them is the RPU's `reserved-memory` (rproc, vrings) | **the top 1 MB, `0x7FF0_0000` to `0x7FFF_FFFF`, is not Linux RAM**: `--mem 0x7FF00000:0x100000` (B1) |
| pl0 clock | 99,999,999 Hz = IOPLL 1500 MHz / 15 / 1; `PL0_REF_CTRL` = `0x01010F00` (source IOPLL, divisor 0 = 15, divisor 1 = 1, enabled), which confirms the field layout below | build for 100 MHz (B2) |
| `clk_ignore_unused` in the boot arguments | yes | the kernel does not switch off pl0 even if no driver uses it |
| HPM0_LPD PS width | `0xFF419000` = `0x200`, bits 9:8 = 2, so 128 bit *(encoding check)*; probably the reset value, the boot design uses HPM0_FPD | set `M_AXI_HPM0_LPD` to **128 bit** in the block design |
| HP0 PS width | `0xFD380000` and `0xFD380014` = `0x3B0`, bits 1:0 = 0, so 128 bit | matches, nothing to do |
| PL in use | yes, `fpga0` is `operating` and the device tree has `amba_pl@0`: BRAM controller `a0000000`, serial `a0010000` and `a0020000`, GPIO `a0030000` to `a0050000`, PWM `a0060000` and `a0070000`, system management wizard `a0080000` (all in the HPM0_FPD window) | Linux drivers are bound to that design; detach them before loading ours (B4) |
| Load | load average 1.00 with 97 % idle | a task probably sits in `D` state; find it before benchmarking (A4) |
| Date | `top` showed 01:12 after 22 min uptime | the board date is probably wrong; write the real date in the sheet |

## A2. Copy the sources and build on the board

The board has gcc, so the programs are built there; no Docker step is needed. From the project root on the PC (PowerShell, the `tar` built into Windows; tested 2026-12-02, about 2.7 MB):
```powershell
tar -czf build\u96.tar.gz --exclude=build/export/golden/f016 c/Makefile c/board_run.sh c/camus_naive.c c/camus_accel.c c/accel_probe.c c/accel_golden.c c/accel.c c/accel.h c/accel_regs.h c/accel_sim.c c/accel_sim.h c/board_platform.c c/board_platform.h c/platform_cli.c c/platform_cli.h build/export
scp build\u96.tar.gz <user>@<ip>:
```
On the board:
```sh
mkdir -p ~/camus && cd ~/camus && tar xzf ~/u96.tar.gz && cd c
gcc --version | head -n 1
make 2>&1 | tee make.log
make accel_probe accel_golden camus_accel 2>&1 | tee -a make.log
md5sum ../build/export/test_logits.bin ../build/export/layers.txt
```
- [ ] `make.log` has no errors (warnings: note them). This gives native `camus_naive_O0`, `camus_naive_O2`, `accel_probe`, `accel_golden`, `camus_accel` in `~/camus/c`.
- [ ] The md5 sums match the PC (`Get-FileHash -Algorithm MD5 build\export\test_logits.bin, build\export\layers.txt`). For the export of 2026-12-02: `test_logits.bin` `06e325162f156f24ac6c0f3be51e4e1b`, `layers.txt` `708873e7d56fa31487d482c6b63be492`.
- [ ] Note the gcc version in the sheet. The ZedBoard numbers came from a different compiler (cross gcc 7.5, static), so name both when comparing.
- Done 2026-12-02: gcc 9.2.0, both naive binaries built, md5 sums match. `make` warned `Makefile has modification time 181473544 s in the future` and `Clock skew detected`: the board clock is about 5.75 years behind (A3). Harmless for a fresh build; `make` just rebuilds every time because the sources look newer.
- [ ] Optional, only if a static cross-compiled build is wanted for comparison: `make package64` in Docker after `apt-get install -y gcc-aarch64-linux-gnu` (see [software.md](../software.md)); it does not include `camus_naive`.
- `build/export` also holds `w_rom.mem`, `b_rom.mem` and `rom_map.txt` from the BRAM weights branch. The programs on `main` do not read them, and `layers.txt` has the same format on both branches.

## A3. Before measuring

- [ ] CPU clock (fixed, no cpufreq). debugfs was mounted in A1; after a reboot mount it again:
  ```sh
  sudo mount -t debugfs none /sys/kernel/debug 2>/dev/null
  sudo grep -E 'acpu|apll' /sys/kernel/debug/clk/clk_summary
  ```
  Found 2026-12-02: `acpu` 1,199,999,988 Hz (APLL 2.4 GHz / 2), so 1.2 GHz.
- [x] The load of 1.00 at idle: `ps -eo stat,pid,comm | grep '^D'` showed `D 783 K_TXQ_TASK`, most likely the TX queue thread of the WILC Wi-Fi driver *(check)*. It sleeps and costs no CPU time; it is a known condition, not a load.
- [ ] Background load: `top -bn1 | head -15` shows nothing busy.
- [ ] **Set the date** (the board has no network time and starts about 5.75 years behind), so the log name and `date` in the log are right. Repeat after every reboot:
  ```sh
  sudo date -s "2026-12-02 12:45:00" # the real local time
  ```

## A4. Naive C baseline (task 3.4)

- [ ] **Quick check** (first 10 frames, `-O2` only, pinned to core 3):
  ```sh
  cd ~/camus/c
  FRAMES=10 LEVELS=O2 sh board_run.sh . 1
  ```
  Expect `bit-exact vs test_logits.bin: yes` and `exit code 0`.
- [ ] **Full run**, 200 frames, `-O0` and `-O2`. Use `nohup`, so a dropped SSH connection does not kill the run:
  ```sh
  nohup sh board_run.sh . 1 > run.out 2>&1 &
  tail -f run.out # Ctrl+C stops only tail, not the run
  ```
  Expect `accuracy 0.9550`, `bit-exact ... yes`, `exit code 0` for both levels. No A53 number exists yet; for scale, the ZedBoard A9 needed about 1376 ms per frame at `-O2`.
- [ ] Copy the log to the PC: `mkdir docs\results` (if missing), then `scp "<user>@<ip>:camus/c/results_*.log" docs\results\`.
- [ ] Fill in section C, with the real date.

## B1. DDR range for the accelerator

The accelerator reads and writes a DDR range that the programs map through `/dev/mem` (`--mem <addr>:<size>`). Linux must not use that range. A1 showed that Linux's RAM ends at `0x7FEF_FFFF`, so the top 1 MB is outside it and no boot change is needed: **`--mem 0x7FF00000:0x100000`**.

- [x] Device tree memory node (2026-12-02): `hexdump -C /proc/device-tree/memory/reg` gives base `0x0`, size `0x7FF00000`, so Linux gets exactly 2047 MB.
- [x] Nothing else claims the top 1 MB (2026-12-02): `dmesg | grep -i -E 'reserved|7ff0'` shows only the CMA area (`cma: Reserved 512 MiB at 0x000000005fc00000`, ends at `0x7FBF_FFFF`) and the usual memory summary. Why the device tree leaves out the top 1 MB is still not known. TF-A and the PMU firmware normally run from on-chip memory on the ZynqMP, not from DDR *(check)*. If something there does use it, the first accelerator run writes over it, and the board may crash, so watch the first `accel_probe` run.
- [ ] Fallback if this range turns out to be in use: add `mem=2032M` to the boot arguments by editing `boot.scr` on `/media/sd-mmcblk0p1` (keep a copy as `boot.scr.orig`; on the PC `tail -c +73 boot.scr > boot.cmd` *(check)*, add `setenv bootargs "earlycon console=ttyPS0,115200 clk_ignore_unused root=/dev/mmcblk0p2 rw rootwait mem=2032M"` as the first line, `mkimage -A arm64 -O linux -T script -C none -d boot.cmd boot.scr`, copy back, `sync`, reboot), then use `--mem 0x7F000000:0x1000000`. If the board does not boot, restore `boot.scr.orig` from a PC.

## B2. Vivado: Ultra96-V2 bitstream of v1

The v1 accelerator is on `main` (with the rewritten `addr_gen` and `layer_setup`). The branch `feature/bram-weights-biases` holds the next engine; do not build from it for this.

- [ ] In `vhdl/src/camus_pkg.vhd` set `constant BOARD : board_t := ULTRA96;` (128-bit data port). This is a local change for this build; a ZedBoard build needs `ZEDBOARD` again, so tell the team.
- [ ] Simulate at that setting: `vhdl/tests/run_axi_regression.sh ultra96` (needs the GHDL LLVM or GCC backend; with the mcode build on Windows run the testbenches with `ghdl -r --std=08 --workdir=<dir> <tb>`, see `.claude/handover.md` section 7). At least `tb_conv_accel_top` on the tiny layers must pass.
- [ ] New project, part `xczu3eg-sbva484-1-i`, or the Ultra96-V2 board file from Avnet's board files if installed *(check the name)*. The Vivado version does not have to match PetaLinux 2020.1 for a bitstream loaded with `fpgautil` *(check)*.
- [ ] Sources (section 1 of [vivado-block-design.md](../plans/vivado-block-design.md)): `camus_pkg`, `axi_pkg`, `compute-engine/{layer_setup,loop_nest,addr_gen,mac_int8,conv_core_v1,conv_engine_v1}`, `interface/{axi_lite_regs,sync_fifo,axi_skid,axi_master_rd,axi_master_wr,axi_ddr_master}`, `conv_accel_top`, and the wrapper **`conv_accel_bd`** (128 bit), not `conv_accel_bd_zed`. All VHDL 2008 **except the wrapper**, which stays plain VHDL. If you reuse the Ultra96 project of 2026-11-18, add `layer_setup.vhd` (new since then) and re-read the changed files.
- [ ] Block design: **Zynq UltraScale+ MPSoC**, *Run Block Automation* (board preset). In the PS configuration:
  - [ ] enable `M_AXI_HPM0_LPD`, data width **128 bit** (the PS side has 128, A1); the SmartConnect converts it to the 32-bit AXI-Lite of `s_axi`
  - [ ] disable `M_AXI_HPM0_FPD` and `M_AXI_HPM1_FPD` (the preset enables them, and their unconnected clocks fail validation)
  - [ ] enable `S_AXI_HP0_FPD`, **128 bit**
  - [ ] `pl_clk0` **100 MHz**, the clock the board already gives (A1)
- [ ] Add the module reference `conv_accel_bd`, a Processor System Reset and two AXI SmartConnects (1 slave, 1 master each). `M_AXI_HPM0_LPD` to SmartConnect 0 to `s_axi`; `m_axi` to SmartConnect 1 to `S_AXI_HP0_FPD`.
- [ ] **One clock net** `pl_clk0` to `maxihpm0_lpd_aclk`, `saxihp0_fpd_aclk`, `aclk`, both SmartConnects and `slowest_sync_clk`. `pl_resetn0` to `ext_reset_in`; `peripheral_aresetn` to `aresetn` and both SmartConnects.
- [ ] Address Editor, *Auto Assign*: write down the `s_axi` base (expected `0x8000_0000`, the `--regs` value, confirmed true) and check that `m_axi` sees `HP0_DDR_LOW` at `0x0000_0000`, yes (2 GB).
- [ ] *Validate Design* without errors (read the warnings about clock association, `FREQ_HZ`, ID width, and the 32-bit master address on the 49-bit port), *Create HDL Wrapper*, synthesis, implementation, bitstream.
- [ ] **Timing Summary** (the report file under *Reports*, not an open window): the period of `clk_pl_0` is 10 ns and WNS >= 0. On the ZedBoard the PS block once generated a 100 ns constraint whatever was requested ([vivado-block-design.md section 5](../plans/vivado-block-design.md)), so check the period, not only WNS.
- [ ] **If it does not close at 100 MHz (open decision, proposal):** the ZedBoard build ran at about 66.7 MHz without a timing check, and the ZU3EG fabric is faster, so 100 MHz may close, but this is not known. If it does not:
  - a) rebuild for a lower clock and lower pl0 on the board before loading by writing divisor 0 in `PL0_REF_CTRL` (B4). With IOPLL at 1500 MHz and divisor 1 = 1: divisor 0 = 20 gives 75 MHz (`0x01011400`), 25 gives 60 MHz (`0x01011900`), 30 gives 50 MHz (`0x01011E00`). Whether Linux may write this register is not known *(check: read it back)*.
  - b) add a Clocking Wizard in the PL that makes a slower clock from the 100 MHz `pl_clk0`, so the board setting does not matter (a block design change, decide with the team).
- [ ] Utilization: DSP, BRAM, LUT for the sheet.
- [ ] Make the file the board loads. Next to the `.bit`, write `full.bif` containing `all:{ design_1_wrapper.bit }`, then `bootgen -image full.bif -arch zynqmp -process_bitstream bin` *(check)*. This writes `design_1_wrapper.bit.bin`. Put it in `build\bitstream\ultra96\`.

## B3. Copy the bitstream

```powershell
scp build\bitstream\ultra96\design_1_wrapper.bit.bin <user>@<ip>:camus/
```

## B4. Board: load the bitstream

**Warning:** an access to a PL address with nothing behind it hangs the whole SoC. SSH then freezes, and only a power cycle helps. This happens with a register read before our design is loaded and clocked, and also **when a Linux driver of the boot image's PL design touches its old addresses (`0xA000_0000` to `0xA008_FFFF`) after our design has replaced it**. Do the steps below in order and stop at the first that fails. A reboot brings back the boot image's design (it is in `BOOT.BIN`).

- [ ] **Detach the drivers of the old PL design** (proposal, not tried). First list who uses them:
  ```sh
  for d in /sys/bus/platform/devices/a00*; do echo "$d -> $(readlink $d/driver)"; done
  ls /dev/ttyUL* /dev/ttyS* 2>/dev/null; ps | grep -i -E 'hci|blue|fan|getty' | grep -v grep
  ```
  The two serial ports may carry Bluetooth *(check)*; stop any program that has them open. Then unbind every device that has a driver:
  ```sh
  for d in /sys/bus/platform/devices/a00*; do [ -e $d/driver ] && echo $(basename $d) | sudo tee $d/driver/unbind; done
  ```
  Check: the first loop now shows no driver for any `a00...` device.
- [ ] If you chose clock option a) in B2: write `PL0_REF_CTRL` now and read it back, for example `sudo devmem 0xFF5E00C0 32 0x01011E00; sudo devmem 0xFF5E00C0` for 50 MHz.
- [ ] Load:
  ```sh
  cd ~/camus
  sudo fpgautil -b design_1_wrapper.bit.bin
  cat /sys/class/fpga_manager/fpga0/state # must print: operating
  dmesg | tail -5
  ```
- [ ] Check that the fan still runs. The old PL design may have driven it *(check)*; if it stops, watch the temperature or reboot.
- [ ] HP0 and HPM0_LPD need no change (128 bit, A1). If the boot image is ever changed, read the three width registers again (section E).

## B5. Board: run v1

```sh
cd ~/camus/c
OPT="--regs 0x80000000 --mem 0x7FF00000:0x100000" # --regs from the Address Editor (B2)
sudo ./accel_probe $OPT
sudo ./accel_golden ../build/export b3sc $OPT
sudo ./accel_golden ../build/export b2sc $OPT
sudo ./accel_golden ../build/export stem $OPT
for L in b1c1 b1c2 b2c1 b2c2 b3c1 b3c2; do sudo ./accel_golden ../build/export $L $OPT; done
sudo nohup ./camus_accel ../build/export 2 $OPT > accel.out 2>&1 &
```
- [ ] `accel_probe` ends with `all checks pass`. Note the CYCLES of tiny_a to tiny_e (the ZedBoard needed 41 to 44 clocks per MAC at 10 MHz).
- [ ] Every `accel_golden` says `bit-exact`.
- [ ] `camus_accel` (in `accel.out`) says `bit-exact vs test_logits.bin: yes`. Use 1 or 2 frames: the ZedBoard needed 33.8 s per frame at about 66.7 MHz.
- [ ] Write sizes as `0x...` (a leading `0` is octal) and use `--mem` with two dashes and a `:`.
- [ ] Copy the outputs back: `scp "<user>@<ip>:camus/c/*.out" docs\results\`.

## B6. Stop

- [ ] `sudo reboot` brings back the boot image's PL design and its drivers. PetaLinux runs a normal init, so `sudo poweroff` is fine too (unlike the bare shell on the ZedBoard).
- [ ] If you used the `boot.scr` fallback of B1 and want the old boot back: restore `boot.scr.orig` on `/media/sd-mmcblk0p1`.
- [ ] Set `BOARD` in `camus_pkg.vhd` back to `ZEDBOARD` if the ZedBoard is built next, and record the results in `docs/plans/vivado-block-design.md` (section 9) and `docs/software.md`.

## C. Results sheet

```
date / who : naive 2026-12-02, v1 2026-12-09 / who not recorded
board : Ultra96-V2 rev ... (device tree says "Avnet Ultra96 Rev1")
OS image / kernel : PetaLinux 2020.1, 5.4.0-xilinx-v2020.1
root fs : SD card, ext4 (/dev/mmcblk0p2)
gcc on board : yes, gcc 9.2.0
CPU clock : fixed (no cpufreq), acpu 1,199,999,988 Hz
known load : load average 1.00 at idle from D-state task K_TXQ_TASK (Wi-Fi driver, no CPU time)
DDR: System RAM ends at : 0x7FEFFFFF
pl0 clock (boot image) : 99,999,999 Hz (IOPLL 1500 MHz / 15 / 1)
HPM0_LPD / HP0 PS widths : 0xFF419000 = 0x200 (128), 0xFD380000 = 0x3B0 (128), 0xFD380014 = 0x3B0 (128)
DMA range (--mem), method : 0x7FF00000:0x100000, outside Linux RAM, no boot change
-- naive --
binary : native gcc 9.2.0, -O0 / -O2, dynamic
log file :
O0: accuracy / bit-exact / latency mean,min,max (ms) / frames over 33 ms :
O2: accuracy / bit-exact / latency mean,min,max (ms) / frames over 33 ms :
O2 quick check, 10 frames, core 3 (2026-12-02, results_ultra96v2-2020-1_20261202_122914.log): bit-exact (0 of 10 differ), mean 644.438, min 643.868, max 645.306 ms, 10 of 10 over 33 ms, wall 6.4 s
O2 single frame (2026-12-02): bit-exact, 645.004 ms
open: -O0 not measured, 200-frame runs not done (SSH over the board's Wi-Fi kept disconnecting)
-- v1 --
date / who of the v1 run : 2026-12-09 / who not recorded
Vivado version, part : not recorded
pl_clk0 requested / WNS : not recorded (100 MHz presumably, no -3 error on any layer)
DSP / BRAM / LUT : not recorded
s_axi base (--regs) : 0x80000000 (as passed in OPT, not compared with the Address Editor again)
load method : fpgautil
old PL drivers unbound : yes, a0010000.serial, a0020000.serial, a0030000.gpio, a0040000.gpio, a0050000.gpio; a0000000.axi_bram_ctrl, a0060000 and a0070000 (PWM_w_Int) and a0080000 (system management wizard) had no driver; no SSH freeze after the load
pl0 clock while running : not read back; about 99.5 MHz derived from clocks per frame / s per frame
accel_probe CYCLES a..e : all checks pass; CYCLES not recorded
accel_golden : bit-exact on b3sc, b2sc, stem, b1c1, b1c2, b2c1, b2c2, b3c1, b3c2
camus_accel : 2 frames, accuracy 1.0000, bit-exact (0 of 2 differ), 47.272 s per frame (min 47.268, max 47.277), 4,702,241,997 clocks per frame, 18 accelerator calls (9 per frame), 2 of 2 over 33 ms
derived : 37,381,120 MACs per frame, so about 125.8 clocks per MAC (whole frame, ARM steps included, about 0.25 s of 47.27 s); the ZedBoard needed 33.8 s at about 66.7 MHz, so about 60 clocks per MAC
notes : the first camus_accel run had an empty OPT and ran the software stand-in (accelerator: stand-in, 1010 ms per frame), so it is not a board result; the board result needs "accelerator: board" in accel.out. Why v1 needs about twice the clocks per MAC of the ZedBoard is not measured (guess: DDR latency through HP0 costs more clocks at 100 MHz). Fan check, dmesg after the load and the outputs copied to docs/results are not recorded.
```

## D. Quick fixes

| What you see | Likely cause | Fix |
|---|---|---|
| `Exec format error` | armhf binary on the A53 | build on the board (A2) |
| `open /dev/mem: Permission denied` | not root | `sudo` |
| `mmap DMA range: Operation not permitted` | the `--mem` range is RAM that Linux owns | use `0x7FF00000:0x100000` (B1) |
| SSH freezes right after loading, before any program ran | a driver of the old PL design touched `0xA00...` | power cycle; unbind the drivers first (B4) |
| SSH freezes at `accel_probe` | register read without a loaded PL, clock or released reset | power cycle; check `fpga0/state`, pl0 clock, reload (B4) |
| probe register values wrong, but no hang | HPM0_LPD width in the block design is not 128 bit | rebuild with 128 bit (B2) |
| `accel_golden` mismatches in a regular pattern | HP0 PS width not 128 bit (it was 128 in A1) | read the width registers again (section E) |
| `accel_run returned -3` on every layer | PL clock faster than the design can do | lower the clock or rebuild with a timing-closed clock (B2) |
| `DMA range ... is full` | size written with a leading zero (octal), or larger than the 1 MB range | `0x100000` |
| `state` is not `operating` | wrong file format | use the bootgen `.bit.bin` (B2), read `dmesg` |
| SSH keeps disconnecting (seen 2026-12-02) | probably the board's Wi-Fi (WILC driver, `K_TXQ_TASK` stuck in `D`), cause not confirmed | start runs with `nohup ... &` and read `run.out` and `results_*.log` after reconnecting; check `ip -br addr` for a wired or USB network interface *(check)* |

## E. Raw output of A1 (2026-12-02)

The commands, for a re-check after a change of the boot image:
```sh
cat /etc/os-release; uname -a; cat /proc/device-tree/model; echo
grep -c ^processor /proc/cpuinfo; cat /proc/cmdline
which gcc make devmem fpgautil taskset sudo
ls /sys/devices/system/cpu/cpufreq/
df -h / ~; mount | grep -E ' / |mmcblk'; free -m
top -bn1 | head -15
sudo cat /proc/iomem | grep -i -E 'system ram|reserved'
ls /proc/device-tree/reserved-memory/
sudo mount -t debugfs none /sys/kernel/debug 2>/dev/null
sudo grep -E 'pl0|iopll|rpll|dpll' /sys/kernel/debug/clk/clk_summary
sudo devmem 0xFF5E00C0 # PL0_REF_CTRL: bits 2:0 source (0 IOPLL), 13:8 divisor 0, 21:16 divisor 1, 24 enable
sudo devmem 0xFF419000 # LPD_SLCR AFI_FS, bits 9:8 = HPM0_LPD width: 0 = 32, 1 = 64, 2 = 128 bit (check)
sudo devmem 0xFD380000 # AFIFM HP0 RDCTRL, bits 1:0: 0 = 128, 1 = 64, 2 = 32 bit (check)
sudo devmem 0xFD380014 # AFIFM HP0 WRCTRL, same encoding
ls /proc/device-tree/ | grep -i amba_pl; cat /sys/class/fpga_manager/fpga0/state; ls /proc/device-tree/amba_pl*/
```

Output as recorded (the `udo` typos fixed, otherwise unchanged):
```
cat /etc/os-release; uname -a; cat /proc/device-tree/model; echo
cat: /etc/os-release: No such file or directory
Linux ultra96v2-2020-1 5.4.0-xilinx-v2020.1 #1 SMP Mon Mar 1 21:23:49 UTC 2021 aarch64 aarch64 aarch64 GNU/Linux
Avnet Ultra96 Rev1

 grep -c ^processor /proc/cpuinfo; cat /proc/cmdline
4
 earlycon console=ttyPS0,115200 clk_ignore_unused root=/dev/mmcblk0p2 rw rootwait

which gcc make devmem fpgautil taskset sudo
/usr/bin/gcc
/usr/bin/make
/sbin/devmem
/usr/bin/fpgautil
/usr/bin/taskset
/usr/bin/sudo

ls /sys/devices/system/cpu/cpufreq/
ls: cannot access '/sys/devices/system/cpu/cpufreq/': No such file or directory

 cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor /sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors /sys/devices/system/cpu/cpufreq/policy0/scaling_available_frequencies
cat: /sys/devices/system/cpu/cpufreq/policy0/scaling_governor: No such file or directory
cat: /sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors: No such file or directory
cat: /sys/devices/system/cpu/cpufreq/policy0/scaling_available_frequencies: No such file or directory

df -h / ~; mount | grep -E ' / |mmcblk'; free -m
Filesystem      Size  Used Avail Use% Mounted on
/dev/root       7.0G  1.7G  5.0G  26% /
/dev/root       7.0G  1.7G  5.0G  26% /
/dev/mmcblk0p2 on / type ext4 (rw,relatime)
/dev/mmcblk0p2 on /media/sd-mmcblk0p2 type ext4 (rw,relatime)
/dev/mmcblk0p1 on /media/sd-mmcblk0p1 type vfat (rw,relatime,gid=100,fmask=0002,dmask=0002,allow_utime=0020,codepage=437,iocharset=iso8859-1,shortname=mixed,utf8,errors=remount-ro)
              total        used        free      shared  buff/cache   available
Mem:           1989         160        1519          20         309        1738
Swap:             0           0           0

top -bn1 | head -15
top - 01:12:57 up 22 min,  1 user,  load average: 1.00, 1.00, 0.83
Tasks: 128 total,   1 running, 127 sleeping,   0 stopped,   0 zombie
%Cpu(s):  0.0 us,  2.9 sy,  0.0 ni, 97.1 id,  0.0 wa,  0.0 hi,  0.0 si,  0.0 st
MiB Mem :   1989.7 total,   1518.8 free,    161.0 used,    309.9 buff/cache
MiB Swap:      0.0 total,      0.0 free,      0.0 used.   1737.9 avail Mem

  PID USER      PR  NI    VIRT    RES    SHR S  %CPU  %MEM     TIME+ COMMAND
 1371 root      20   0    3180   1956   1636 R   6.2   0.1   0:00.02 top
    1 root      20   0    1916    700    636 S   0.0   0.0   0:02.31 init
    2 root      20   0       0      0      0 S   0.0   0.0   0:00.00 kthreadd
    3 root       0 -20       0      0      0 I   0.0   0.0   0:00.00 rcu_gp
    4 root       0 -20       0      0      0 I   0.0   0.0   0:00.00 rcu_par_gp
    8 root       0 -20       0      0      0 I   0.0   0.0   0:00.00 mm_percpu_wq
    9 root      20   0       0      0      0 S   0.0   0.0   0:00.03 ksoftirqd/0
   10 root      20   0       0      0      0 I   0.0   0.0   0:00.09 rcu_sched

sudo cat /proc/iomem | grep -i -E 'system ram|reserved'
00000000-3ecfffff : System RAM
  00fb0000-0105ffff : reserved
  0ffed000-0fffbfff : reserved
3ee48000-7fefffff : System RAM
  5d600000-5d9fffff : reserved
  5daff000-5f9fffff : reserved
  5fa6b000-5fa6bfff : reserved
  5fa6c000-5fabffff : reserved
  5fac2000-5fac2fff : reserved
  5fac3000-5fac5fff : reserved
  5fac6000-7fefffff : reserved

  ls /proc/device-tree/reserved-memory/ 2>/dev/null
#address-cells  name    rproc@3ed00000            rpu0vdev0vring0@3ed40000
#size-cells     ranges  rpu0vdev0buffer@3ed48000  rpu0vdev0vring1@3ed44000

sudo grep -E 'pl0|iopll|rpll|dpll' /sys/kernel/debug/clk/clk_summary
    dpll_post_src                     0        0        0    33333333          0     0  50000
    dpll_pre_src                      0        0        0    33333333          0     0  50000
       dpll_int                       0        0        0  2133333312          0     0  50000
          dpll_half                   0        0        0  1066666656          0     0  50000
             dpll_int_mux             0        0        0  1066666656          0     0  50000
                dpll                  0        0        0  1066666656          0     0  50000
                   dpll_to_lpd        0        0        0   355555552          0     0  50000
    rpll_post_src                     0        0        0    33333333          0     0  50000
    rpll_pre_src                      1        1        1    33333333          0     0  50000
       rpll_int                       1        1        1  2310143511          0     0  50000
          rpll_half                   1        1        1  1155071755          0     0  50000
             rpll_int_mux             1        1        1  1155071755          0     0  50000
                rpll                  1        1        1  1155071755          0     0  50000
                   rpll_to_fpd        1        1        1    24575995          0     0  50000
    iopll_post_src                    0        0        0    33333333          0     0  50000
    iopll_pre_src                     1        1        1    33333333          0     0  50000
       iopll_int                      1        1        1  1499999985          0     0  50000
          iopll_int_mux               1        1        1  1499999985          0     0  50000
             iopll                   13       15        9  1499999985          0     0  50000
                pl0_ref_mux           1        1        0  1499999985          0     0  50000
                   pl0_ref_div1       1        1        0    99999999          0     0  50000
                      pl0_ref_div2       1        1        0    99999999          0     0  50000
                         pl0_ref       1        4        0    99999999          0     0  50000
                iopll_to_fpd          1        1        0   499999995          0     0  50000
          iopll_half                  0        0        0   749999992          0     0  50000

sudo devmem 0xFF5E00C0
0x01010F00

sudo devmem 0xFF419000
0x00000200

sudo devmem 0xFD380000
0x000003B0

sudo devmem 0xFD380014
0x000003B0

 ls /proc/device-tree/ | grep -i amba_pl
amba_pl@0

cat /sys/class/fpga_manager/fpga0/state
operating

ls /proc/device-tree/amba_pl*/
#address-cells      PWM_w_Int@a0070000      gpio@a0030000  name     serial@a0010000
#size-cells         axi_bram_ctrl@a0000000  gpio@a0040000  phandle  serial@a0020000
PWM_w_Int@a0060000  compatible              gpio@a0050000  ranges   system_management_wiz@a0080000
```
