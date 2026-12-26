# How to connect to the board

## Step 1: Prepare the board
- Connect UART, power
- put in SD card (NO ADAPTER), not set to read only
- JP6 Cap on
- JP7, 8, 11 GND
- JP9, 10 3V3

## Step 2: Prepare the PC (Windows)
- Connect the Micro USB to the PC
- use ```[System.IO.Ports.SerialPort]::GetPortNames()``` to find out the port
- Open putty, select *Serial*, the port and baud *115200*
- Connect the Board and PC with an ethernet cable and run 
```ps
New-NetIPAddress -InterfaceAlias "Ethernet" -IPAddress 192.168.1.1 -PrefixLength 24
```
- (reset it later with ```Remove-NetIPAddress -InterfaceAlias "Ethernet" -IPAddress 192.168.1.1```)

## Step 2: Prepare the PC (Ubuntu)
Tested on 2026-11-04, used again on 2026-12-26 for the v3 run (same laptop, a different ZedBoard; what changed is marked with that date). Connect the Micro USB and the ethernet cable, then run these on the PC.

One-time setup:
```bash
sudo usermod -aG dialout $USER
sudo nmcli connection add type ethernet ifname enp7s0 con-name zedboard autoconnect no ipv4.method manual ipv4.addresses 192.168.1.1/24 ipv4.never-default yes ipv6.method disabled
```
- `enp7s0` is the ethernet adapter on the laptop used here; check yours with `ip -br addr`
- WiFi stays the default route, so the internet keeps working
- `dialout` takes effect at the next login. Until then, keep the `sg dialout -c` in the command below
- (remove the profile later with `sudo nmcli connection delete zedboard`)

Find the port and open the console:
```bash
ls -l /dev/serial/by-id/
sg dialout -c 'screen -L -Logfile ~/board-session.log /dev/serial/by-id/usb-2012_Cypress_Semiconductor_Cypress-USB2UART-Ver1.0G_846405032008-if00 115200'
```
- Use the `by-id` name. The port is a `/dev/ttyACM*` device and its number can change
- The name ends in the serial number of the board's USB-UART bridge, so **each board has its own name**: `..._846405032008-if00` on 2026-11-04, `..._846404D82B1F-if00` on 2026-12-26. Copy it from `ls -l /dev/serial/by-id/`
- If `/dev/serial/by-id/` does not exist, the PC does not see the board at all (`lsusb` shows no Cypress device): the board is off, or the cable is not in the port labeled UART (seen 2026-12-26)
- Once `dialout` is active (`groups` lists it), `sg dialout -c` is not needed
- To drive the console from a script instead of `screen`, see [v3-build-and-board-ubuntu.md section 6](v3-build-and-board-ubuntu.md#L158) and [tools/board_send.sh](../tools/board_send.sh#L1)
- Quit `screen` with `Ctrl+A`, then `k`, then `y`
- `~/board-session.log` keeps the console output on the PC
- Only one program can use the port at a time; a second one takes part of the output

## Step 3: Boot on the board
- ensure the SD card is in
- power on
- connect on the pc via putty
- hit the *Reset* button on the board
- Boot text should appear in the console
- Wait for a bit
- Hit *Reset* again and press any key on the pc
- You land in U-Boot. Run 
```sh
setenv bootargs console=ttyPS0,115200 rdinit=/bin/sh init=/bin/sh
boot
```
- The countdown is only 3 seconds, so start pressing Enter right after *Reset*. The prompt must read `zynq-uboot>` before you type `setenv`
- Use *Reset*, not the power switch, to get to U-Boot. On Ubuntu the power switch also disconnects the USB port for a few seconds, so you miss the countdown and have to reopen `screen`
- When `sh-4.3#` appears, run:
```sh
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs devtmpfs /dev
```
- `Ctrl+C` does not work in this shell. A stuck command can only be ended with *Reset*

## Step 4: Copy files to the board
- run this on the board: 
```
ifconfig eth0 192.168.1.10 netmask 255.255.255.0 up
```
- run a python server on the project root:
```python -m http.server 8000 --directory build```
- use wget to copy files, e.g.:
```wget http://192.168.1.1:8000/board.tar.gz
tar xzf board.tar.gz```

### On Ubuntu
1. On the board, run the `ifconfig` line above. This takes the ethernet link down for up to about 15 seconds.
2. Then on the PC, bring the profile up. Do this after every `ifconfig` or power cycle, because the profile drops when the link goes down (on 2026-12-26 `nmcli connection up zedboard` worked without `sudo` from the desktop session):
```bash
sudo nmcli connection up zedboard
ip -br addr show enp7s0 # must show 192.168.1.1/24
```
3. On the board, test the link before using `wget`, because a stuck `wget` cannot be interrupted:
```sh
ping -c 3 192.168.1.1
```
4. On the PC, build the package if `build/board.tar.gz` is missing. From the project root (Docker here needs `sudo`; the file should be about 2.1 MB). Docker creates `build/` as root, so files cannot be added to it afterwards (`mkdir build/bitstream` fails with `Permission denied`); run `sudo chown -R $USER build` once:
```bash
sudo docker run --rm -v "$PWD:/work" -w /work/c radl-tf1 make package
```
5. On the PC, start the server. Binding to `192.168.1.1` keeps it off WiFi. Stop it with `Ctrl+C` when you are done:
```bash
python3 -m http.server 8000 --bind 192.168.1.1 --directory build
```
6. On the board:
```sh
cd /tmp; wget http://192.168.1.1:8000/board.tar.gz; tar xzf board.tar.gz; cd c; ls armhf
```
`/tmp` is in RAM, so repeat this after every reset.

## Step 4a: Run the accelerator programs
**The complete command sequence, start to finish, is in [run-accelerator-on-board.md](run-accelerator-on-board.md).** It worked on the board on 2026-11-18 (at 10 MHz). The notes below are the background of the three changes to the steps above:
- In Step 3, reserve memory by adding `mem=496M` to the boot arguments, **and** tell U-Boot not to move the ramdisk and device tree to the top of RAM (worked on 2026-11-18):
  ```sh
  setenv initrd_high 0xffffffff
  setenv fdt_high 0xffffffff
  setenv bootargs console=ttyPS0,115200 rdinit=/bin/sh init=/bin/sh mem=496M
  boot
  ```
  Without the first two lines the boot ends in `Kernel panic - not syncing: VFS: Unable to mount root fs` (`Please append a correct "root=" boot option`): U-Boot relocates the ramdisk to just below 512 MB, which is above the 496 MB the kernel is allowed to use with `mem=496M`, so the kernel drops it (likely cause, the kernel's `initrd extends beyond end of memory` line was not looked at). The programs then use `--mem 0x1F000000:0x1000000`. **Check that it took effect before using that range:** `cat /proc/cmdline` must contain `mem=496M` and `grep MemTotal /proc/meminfo` must be below 507904 kB (a full 512 MB board shows about 513000 kB, seen on 2026-11-18 when the line was typed without `mem=`). The root file system and `/tmp` are in RAM, so memory the kernel still owns can hold your files, and the accelerator writing there would corrupt them.
- In Step 4 (PC): build the package with `make package-accel` in `c/` (Docker) and copy `board-accel.tar.gz` and the bitstream (`.bit.bin`) the same way as `board.tar.gz`, from the same `build/` folder.
- On the board, after copying: load the bitstream, set the PL clock, then run `accel_probe` first. The commands and what to check are in [run-accelerator-on-board.md](run-accelerator-on-board.md) sections 5 to 7.
- **v3 (weights in ROM) from Ubuntu:** the Vivado build, its traps and what differs on the board are in [v3-build-and-board-ubuntu.md](v3-build-and-board-ubuntu.md). The probe then needs the export folder (`./armhf/accel_probe ../build/export $OPT`) and must print `VERSION 2` ([section 6](v3-build-and-board-ubuntu.md#L158)).

## Step 5: Stop the board
Linux runs from RAM, so the board can be switched off once the SD card is safe.

Print anything you want to keep first: `/tmp` is erased at power off, including `results_*`. The `screen` log (or PuTTY session log) keeps what was printed.

On the board:
```sh
mount | grep mmcblk # if this lists anything, run umount on its mount point, e.g. umount /mnt
sync
```
- Do not use `exit` or `poweroff`. This shell is the system's init process: exiting it crashes the kernel, and `poweroff` may not work without a normal init

On the PC:
- Ubuntu: quit `screen` (`Ctrl+A`, then `k`, then `y`), stop the server with `Ctrl+C`, then run `sudo nmcli connection down zedboard`
- Windows: close PuTTY, stop the server with `Ctrl+C`, and remove the IP address (see Step 2)

Then switch the board off with the power switch and unplug the cables.

## Problems on Ubuntu
| What you see | Cause | Fix |
|---|---|---|
| `Permission denied` on the serial port | Not in `dialout` yet | Use `sg dialout -c '...'` or log in again |
| `/dev/serial/by-id/` is missing, or `error -71` in `journalctl -k` | USB port not connected or not responding | Plug the cable in firmly, or try another USB port or cable |
| `setenv: command not found` | You are in Linux, not U-Boot | If the prompt is `sh-4.3#`, skip `setenv`. Otherwise press *Reset* and try again |
| `sudo: command not found` on the board | A PC command was typed into the board console | Run it in a PC terminal |
| `ip -br addr` shows no `192.168.1.1/24` | The `zedboard` profile dropped and the PC is trying DHCP | `sudo nmcli connection up zedboard` |
| `wget: ... Connection refused` | The link works, but the server is not running | Start the server (Step 4, On Ubuntu) |
| `ping` or `wget` gets no answer, and `cat /sys/class/net/eth0/speed` on the board shows `1000` | Not confirmed, see below | See below |
| A `board_run.sh` run shows no results and no prompt | The console output stopped; the run itself can still finish. Cause not confirmed | Press Enter, then read the results with `cat results_*` |
| `make: *** No rule to make target 'package'` | Not run from the project root | `cd` to the project root |
| `arm-linux-gnueabihf-gcc: Command not found` | The Docker image is older than the Dockerfile | `sudo docker build -t radl-tf1 python` from the project root |
| `mkdir: Permission denied` or `cp: Permission denied` in `build/` | Docker created `build/` as root | `sudo chown -R $USER build` once |
| `accel_probe` prints `VERSION 0` with a bitstream built for v3 (seen 2026-12-26) | Vivado linked an old v1 netlist into the build | Rebuild as in [v3-build-and-board-ubuntu.md section 4](v3-build-and-board-ubuntu.md#L107) and check the netlist first ([section 2](v3-build-and-board-ubuntu.md#L15)) |

**No traffic at 1 Gb/s.** On 2026-12-26 the board's link came up at 1 Gb/s (`link up (1000/Full)`) and `ping` and `wget` worked at once with the profile up, on the same laptop and adapter, with a different ZedBoard; so the problem below did not come back. On 2026-11-04, traffic failed twice at 1 Gb/s with the profile up. It worked once the link came up at 100 Mb/s by itself, and the cause is not confirmed. If this happens again, try limiting the PC to 100 Mb/s, which has not been tested yet:
```bash
sudo ethtool -s enp7s0 speed 100 duplex full autoneg on
sudo nmcli connection up zedboard
```
(undo with `sudo ethtool -s enp7s0 speed 1000 duplex full autoneg on`)
