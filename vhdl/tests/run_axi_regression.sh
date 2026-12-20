#!/bin/bash
# Author: Olimjon Mirzayusupov
# regression of the AXI DDR master feature (docs/plans/axi-ddr-master.md) plus every existing testbench that uses
# camus_pkg, for one board; GHDL 7 with the LLVM/GCC backend (analysis, elaboration, run)
# usage, from vhdl/: tests/run_axi_regression.sh <zedboard|ultra96> [workdir] [--quick] [--golden] [--golden-xbuf] [--golden-win]
# [--golden-array]
# zedboard / ultra96 the board to test; if it is not the BOARD in src/camus_pkg.vhd, a copy of camus_pkg with the
# other BOARD is compiled from the workdir, src/camus_pkg.vhd itself is never changed
# workdir GHDL work directory and logs (default: /tmp/axi_regression_<board>), recreated on every run
# --quick one seed per configuration instead of three
# --golden also run the golden layer b3sc through the AXI integration testbench (slow, minutes)
# --golden-xbuf also run all nine golden layers with the input buffer (G_XBUF) through the AXI integration testbench,
# about one clock per MAC, about 25 minutes
# --golden-win the same nine golden layers with v3 (G_WIN, task 4.2), about 5.3 M cycles, about 10 minutes, then all nine one
# after the other on one engine with a 32 KB buffer, so that four of them read their input from DDR
# (about 7.1 M cycles, about 17 minutes)
# --golden-array the nine golden layers with v4 (G_ARRAY, task 4.3, 16 output lanes), then all nine one after the other on one
# engine with a 32 KB buffer
# the three sets print the cycles per layer and their sum, one frame
# the block design wrapper of the board (conv_accel_bd_zed or conv_accel_bd) is compiled and started for 0 ns
# prints one line per run and exits with 1 if anything failed; the full output of a failing run is in <workdir>/logs
# the GHDL mcode build cannot run this script as written (no ghdl -e executables, see .claude/handover.md section 7):
# analyse the SRC list below with ghdl -a and run every "run" line below with ghdl -r --std=08 --workdir=<dir> <tb> <generics>
# needs build/export from python/export.py (quant_pkg.vhd, w_rom.mem, b_rom.mem, w16_rom.mem, rom_map.txt) for the v2 runs
# EXPORT=<dir> in the environment replaces ../build/export, for analysis and as G_EXPORT of the testbenches that read it
set -u
EXPORT=${EXPORT:-../build/export}
BOARD=${1:-}
case "$BOARD" in
    zedboard) BOARD_ID=ZEDBOARD; WRAPPER=conv_accel_bd_zed ;;
    ultra96) BOARD_ID=ULTRA96; WRAPPER=conv_accel_bd ;;
    *) echo "usage: tests/run_axi_regression.sh <zedboard|ultra96> [workdir] [--quick] [--golden] [--golden-xbuf] [--golden-win] [--golden-array]"; exit 2 ;;
esac
shift
W=/tmp/axi_regression_$BOARD
SEEDS="1 2 3"
GOLDEN=0
GOLDEN_XBUF=0
GOLDEN_WIN=0
GOLDEN_ARRAY=0
for a in "$@"; do
    case "$a" in
        --quick) SEEDS="1" ;;
        --golden) GOLDEN=1 ;;
        --golden-xbuf) GOLDEN_XBUF=1 ;;
        --golden-win) GOLDEN_WIN=1 ;;
        --golden-array) GOLDEN_ARRAY=1 ;;
        *) W=$a ;;
    esac
done
[ -f src/camus_pkg.vhd ] || { echo "run from vhdl/"; exit 2; }
rm -rf "$W"; mkdir -p "$W/logs"
W=$(cd "$W" && pwd)

PKG=src/camus_pkg.vhd
if ! grep -q "constant BOARD : board_t := $BOARD_ID;" src/camus_pkg.vhd; then
    sed -E "s/constant BOARD : board_t := [A-Z0-9_]+;/constant BOARD : board_t := $BOARD_ID;/" src/camus_pkg.vhd > "$W/camus_pkg.vhd"
    PKG=$W/camus_pkg.vhd
fi
grep -q "constant BOARD : board_t := $BOARD_ID;" "$PKG" || { echo "could not select $BOARD_ID in camus_pkg"; exit 2; }
echo "board $BOARD_ID, camus_pkg from $PKG, workdir $W"
# the v2 and v4 runs need the ROM images, quant_pkg and rom_map.txt of python/export.py
for f in quant_pkg.vhd w_rom.mem b_rom.mem w16_rom.mem rom_map.txt; do
    [ -f "$EXPORT/$f" ] || { echo "$EXPORT/$f is missing, run python/export.py first (docker, see docs/software.md)"; exit 2; }
done

SRC="$EXPORT/quant_pkg.vhd $PKG tests/models/rom_image_pkg.vhd src/axi_pkg.vhd
     src/compute-engine/layer_setup.vhd src/compute-engine/loop_nest.vhd src/compute-engine/addr_gen.vhd src/compute-engine/mac_int8.vhd
     src/compute-engine/pe_lane.vhd src/compute-engine/pe_array.vhd src/compute-engine/window_gen.vhd src/compute-engine/conv_core_v3.vhd
     src/compute-engine/conv_core_v4.vhd src/compute-engine/pixel_writer.vhd
     src/compute-engine/requant.vhd src/compute-engine/conv_core_v1.vhd src/compute-engine/weight_rom.vhd src/compute-engine/weight_rom16.vhd src/compute-engine/input_buf.vhd
     src/compute-engine/conv_engine_v1.vhd src/compute-engine/conv_engine_v2.vhd
     src/interface/axi_lite_regs.vhd src/interface/sync_fifo.vhd src/interface/axi_skid.vhd
     src/interface/axi_master_rd.vhd src/interface/axi_master_wr.vhd src/interface/axi_ddr_master.vhd
     src/conv_accel_top.vhd src/$WRAPPER.vhd
     tests/models/axi_mem_model_pkg.vhd tests/models/axi_mem_model_shared.vhd tests/models/axi_mem_model.vhd
     tests/unit/tb_camus_pkg.vhd tests/unit/tb_axi_pkg.vhd
     tests/unit/compute-engine/tb_layer_setup.vhd tests/unit/compute-engine/tb_loop_nest.vhd tests/unit/compute-engine/tb_addr_gen.vhd
     tests/unit/compute-engine/tb_mac_int8.vhd tests/unit/compute-engine/tb_requant.vhd tests/unit/compute-engine/tb_weight_rom.vhd
     tests/unit/compute-engine/tb_weight_rom16.vhd
     tests/unit/compute-engine/tb_input_buf.vhd tests/unit/compute-engine/tb_pe_lane.vhd tests/unit/compute-engine/tb_pe_array.vhd
     tests/unit/compute-engine/tb_window_gen.vhd
     tests/unit/interface/tb_axi_lite_regs.vhd tests/unit/interface/tb_sync_fifo.vhd tests/unit/interface/tb_axi_skid.vhd
     tests/unit/interface/tb_axi_mem_model.vhd tests/unit/interface/tb_axi_master_rd.vhd tests/unit/interface/tb_axi_master_wr.vhd
     tests/unit/compute-engine/tb_pixel_writer.vhd
     tests/integration/tb_conv_core_v1.vhd tests/integration/tb_conv_core_v3.vhd tests/integration/tb_conv_core_v4.vhd tests/integration/tb_conv_engine_v1.vhd tests/integration/tb_conv_engine_axi.vhd
     tests/integration/tb_conv_accel_top.vhd tests/integration/tb_layer_sequence.vhd"
ghdl -a --std=08 --workdir="$W" $SRC > "$W/logs/analysis.log" 2>&1 || { echo "ANALYSIS FAILED, see $W/logs/analysis.log"; exit 1; }

TBS="tb_camus_pkg tb_axi_pkg tb_layer_setup tb_loop_nest tb_addr_gen tb_mac_int8 tb_requant tb_weight_rom tb_weight_rom16 tb_input_buf tb_pe_lane tb_pe_array tb_window_gen tb_axi_lite_regs tb_sync_fifo tb_axi_skid
     tb_axi_mem_model tb_axi_master_rd tb_axi_master_wr tb_pixel_writer tb_conv_core_v1 tb_conv_core_v3 tb_conv_core_v4 tb_conv_engine_v1 tb_conv_engine_axi tb_conv_accel_top tb_layer_sequence $WRAPPER"
for t in $TBS; do
    (cd "$W" && ghdl -e --std=08 --workdir="$W" "$t") > "$W/logs/elab_$t.log" 2>&1 || { echo "ELABORATION FAILED: $t"; exit 1; }
done

FAILS=0
N=0
run() {
    local t=$1; shift
    local log="$W/logs/${t}_$(echo "$*" | tr -c 'A-Za-z0-9=_' '_').log"
    LOG=$log
    # the weight ROM init needs a 600 kB stack object, more than the 128 kB default of the GHDL LLVM build
    local extra=(--max-stack-alloc=0)
    case $t in tb_weight_rom|tb_weight_rom16|tb_conv_core_v1|tb_conv_core_v3|tb_conv_core_v4|tb_conv_engine_v1|tb_conv_engine_axi|tb_conv_accel_top|tb_layer_sequence) extra+=("-gG_EXPORT=$EXPORT") ;; esac
    N=$((N + 1))
    if timeout 3600 "$W/$t" "$@" "${extra[@]}" > "$log" 2>&1 && grep -qE "\(report note\): PASS$" "$log"; then
        printf "PASS  %-20s %s\n" "$t" "$*"
    else
        printf "FAIL  %-20s %s   (log: %s)\n" "$t" "$*" "$log"
        FAILS=$((FAILS + 1))
    fi
}

# the nine golden layers of one frame through the AXI integration testbench, then their cycles: golden_frame <name> <generics>
golden_frame() {
    local name=$1 sum=0 list="" l c; shift
    for l in stem b1c1 b1c2 b2c1 b2c2 b2sc b3c1 b3c2 b3sc; do
        run tb_conv_engine_axi "$@" -gG_LAYER=$l -gG_FRAME=f000 -gG_RUNS=1
        c=$(grep -oE "[0-9]+ cycles for" "$LOG" | cut -d' ' -f1)
        list="$list $l ${c:-none},"
        sum=$((sum + ${c:-0}))
    done
    echo "CYCLES $name:$list frame $sum"
}

# the block design wrapper: 0 ns from the folder with the ROM images, which it opens by name; the asserts on its generics run there
N=$((N + 1))
if (cd "$EXPORT" && "$W/$WRAPPER" --max-stack-alloc=0 --stop-time=0ns) > "$W/logs/$WRAPPER.log" 2>&1; then
    printf "PASS  %-20s %s\n" "$WRAPPER" "0 ns"
else
    printf "FAIL  %-20s %s   (log: %s)\n" "$WRAPPER" "0 ns" "$W/logs/$WRAPPER.log"
    FAILS=$((FAILS + 1))
fi

# existing testbenches that use camus_pkg
for t in tb_camus_pkg tb_layer_setup tb_loop_nest tb_addr_gen tb_mac_int8 tb_requant tb_axi_lite_regs tb_conv_core_v1; do run $t; done
for l in tiny_a tiny_b tiny_c tiny_d tiny_e; do run tb_conv_engine_v1 -gG_LAYER=$l; done
# a read error in the same clock as a clean write response must not be lost (these reads did meet one)
for e in 55 58 62 70; do run tb_conv_engine_v1 -gG_LAYER=tiny_e -gG_ERR_RD=$e; done

# v2 (weights and bias in ROM, docs/plans/weights-in-bram.md): the ROM, the VERSION register, the engine
run tb_weight_rom
run tb_weight_rom16
run tb_axi_lite_regs -gG_VERSION=2
run tb_axi_lite_regs -gG_VERSION=3
for l in tiny_a tiny_b tiny_c tiny_d tiny_e; do run tb_conv_engine_v1 -gG_ENGINE=2 -gG_LAYER=$l; done
for e in 1 2 3; do run tb_conv_engine_v1 -gG_ENGINE=2 -gG_LAYER=tiny_b -gG_ROM_ERR=$e; done
run tb_conv_engine_v1 -gG_ENGINE=2 -gG_LAYER=tiny_d -gG_ROM_ERR=4

# input buffer (task 4.1 option A, docs/plans/input-buffers.md): the RAM, then conv_engine_v2 with G_XBUF
for s in $SEEDS; do
    run tb_input_buf -gG_BYTES=1024 -gG_SEED=$s
    run tb_input_buf -gG_BYTES=64 -gG_DATA_W=64 -gG_SEED=$s
    run tb_input_buf -gG_BYTES=1024 -gG_DATA_W=128 -gG_SEED=$s
done
run tb_input_buf -gG_BYTES=16 -gG_DATA_W=128
run tb_input_buf -gG_BYTES=262144
for l in tiny_a tiny_b tiny_c tiny_d tiny_e; do run tb_conv_engine_v1 -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=$l; done
run tb_conv_engine_v1 -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_b -gG_ROM_ERR=1
run tb_conv_engine_v1 -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_b -gG_ERR_RD=1
run tb_conv_engine_v1 -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_e -gG_MAX_WLAT=40 -gG_FIFO=4
# a read error in the same clock as a clean write response must not be lost (these reads did meet one)
for e in 20 29 30 42; do run tb_conv_engine_v1 -gG_ENGINE=2 -gG_LAYER=tiny_e -gG_ERR_RD=$e; done
# an error on the first and on the very last write response must reach o_error (the layer has 100 results)
for e in 1 100; do run tb_conv_engine_v1 -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_e -gG_ERR_WR=$e; done
# DDR fallback: input larger than the buffer, input base not beat aligned
run tb_conv_engine_v1 -gG_ENGINE=2 -gG_XBUF=true -gG_XBUF_BYTES=64 -gG_LAYER=tiny_b
run tb_conv_engine_v1 -gG_ENGINE=2 -gG_XBUF=true -gG_IN_OFF=3 -gG_LAYER=tiny_a

# 3x3 window (task 4.2, docs/plans/window-unroll.md): the 9 tap lane without and with stalls and bubbles
run tb_pe_lane -gG_STALL=0 -gG_BUBBLE=0
for s in $SEEDS; do run tb_pe_lane -gG_STALL=50 -gG_BUBBLE=30 -gG_SEED=$s; done
run tb_pe_array -gG_STALL=0 -gG_BUBBLE=0
for s in $SEEDS; do run tb_pe_array -gG_STALL=50 -gG_BUBBLE=30 -gG_SEED=$s; done
# the window loader: from a 1 clock memory (with the speed check) and from one that answers late
run tb_window_gen
for s in $SEEDS; do
    run tb_window_gen -gG_STEP=60 -gG_SEED=$s
    run tb_window_gen -gG_DDR=true -gG_STEP=70 -gG_SEED=$s
    run tb_window_gen -gG_DDR=true -gG_LAT=63 -gG_SEED=$s
done
# the addresses with all taps in one term, then the whole core: small layers and kernel shapes, then stalls and late memory
run tb_addr_gen -gG_WIN=true
for l in tiny_a tiny_b tiny_c tiny_d tiny_e k13 k31 k22 k17 s3p2; do run tb_conv_core_v3 -gG_LAYER=$l; done
for s in $SEEDS; do
    for l in tiny_a tiny_b tiny_e k13; do run tb_conv_core_v3 -gG_LAYER=$l -gG_STALL=40 -gG_DDR=true -gG_SEED=$s; done
done

# 16 output lanes (task 4.3): the whole core with k blocks, the bias load between them and the lane mask; stalls, late memory
for l in tiny_a tiny_b k13 k31 k22 k17 s3p2 k32 c1k20; do run tb_conv_core_v4 -gG_LAYER=$l; done
for s in $SEEDS; do
    for l in tiny_a tiny_b c1k20 k13; do run tb_conv_core_v4 -gG_LAYER=$l -gG_STALL=40 -gG_DDR=true -gG_SEED=$s; done
done
if [ $GOLDEN -eq 1 ]; then for l in stem b2sc b3c2; do run tb_conv_core_v4 -gG_LAYER=$l -gG_RUNS=1; done; fi

# v3: conv_engine_v2 with the window core (G_WIN); tiny_f, tiny_g and an input base that is not beat aligned must be refused
V3="-gG_ENGINE=2 -gG_XBUF=true -gG_WIN=true"
for l in tiny_a tiny_b tiny_c tiny_d tiny_e tiny_f tiny_g tiny_h; do run tb_conv_engine_v1 $V3 -gG_LAYER=$l; done
run tb_conv_engine_v1 $V3 -gG_IN_OFF=3 -gG_LAYER=tiny_a
run tb_conv_engine_v1 $V3 -gG_IN_OFF=16 -gG_LAYER=tiny_b
# 8 bytes are a beat on the ZedBoard, but half a 128-bit word; the Ultra96 must refuse them
run tb_conv_engine_v1 $V3 -gG_IN_OFF=8 -gG_LAYER=tiny_b
run tb_conv_engine_v1 $V3 -gG_IN_OFF=8 -gG_XBUF_BYTES=16 -gG_LAYER=tiny_b
for e in 1 2 3; do run tb_conv_engine_v1 $V3 -gG_LAYER=tiny_b -gG_ROM_ERR=$e; done
# W_BASE 0xFFFFFFFF, as accel_probe writes it: the last weight of the term must not wrap to a valid offset
run tb_conv_engine_v1 $V3 -gG_LAYER=tiny_d -gG_ROM_ERR=4
for e in 1 100; do run tb_conv_engine_v1 $V3 -gG_LAYER=tiny_e -gG_ERR_WR=$e; done
# a layer too big for the buffer reads its words from DDR, also with an error on a read
for l in tiny_a tiny_b tiny_e; do run tb_conv_engine_v1 $V3 -gG_XBUF_BYTES=16 -gG_LAYER=$l; done
run tb_conv_engine_v1 $V3 -gG_XBUF_BYTES=16 -gG_LAYER=tiny_e -gG_ERR_RD=7
# the new layers on the older versions, which can run them
for l in tiny_f tiny_g tiny_h; do
    run tb_conv_engine_v1 -gG_LAYER=$l
    run tb_conv_engine_v1 -gG_ENGINE=2 -gG_LAYER=$l
    run tb_conv_engine_v1 -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=$l
done

# v4 (task 4.3, 16 output lanes, G_ARRAY): the weights are words of w16_rom.mem; layers with out_lanes 1 (tiny_c, tiny_d, tiny_e),
# tiny_f, tiny_g, an output base that is not 64 B aligned and every ROM error must be refused, c1k20 has two k blocks, one channel
V4="$V3 -gG_ARRAY=true"
for l in tiny_a tiny_b tiny_c tiny_d tiny_e tiny_f tiny_g tiny_h c1k20 one_px; do run tb_conv_engine_v1 $V4 -gG_LAYER=$l; done
run tb_conv_engine_v1 $V4 -gG_IN_OFF=3 -gG_LAYER=tiny_a
run tb_conv_engine_v1 $V4 -gG_IN_OFF=16 -gG_LAYER=tiny_b
run tb_conv_engine_v1 $V4 -gG_IN_OFF=8 -gG_LAYER=tiny_b
run tb_conv_engine_v1 $V4 -gG_OUT_OFF=16 -gG_LAYER=tiny_b
run tb_conv_engine_v1 $V4 -gG_OUT_OFF=64 -gG_LAYER=tiny_a
# tiny_b ends on the last weight word and the last bias: one word more, a misaligned bias, W_BASE 0xFFFFFFFF (a sum that wraps)
for e in 1 2 3 4; do run tb_conv_engine_v1 $V4 -gG_LAYER=tiny_b -gG_ROM_ERR=$e; done
# an error on the first and on the very last write response (tiny_b has 18 pixels)
for e in 1 18; do run tb_conv_engine_v1 $V4 -gG_LAYER=tiny_b -gG_ERR_WR=$e; done
# a layer too big for the buffer reads its words from DDR, also with an error on a read
for l in tiny_a tiny_b c1k20; do run tb_conv_engine_v1 $V4 -gG_XBUF_BYTES=16 -gG_LAYER=$l; done
run tb_conv_engine_v1 $V4 -gG_XBUF_BYTES=16 -gG_LAYER=c1k20 -gG_ERR_RD=7
# a pixel every term and slow write responses: the 4 pixel fifo must hold the core back and lose nothing
run tb_conv_engine_v1 $V4 -gG_LAYER=c1k20 -gG_MAX_WLAT=40 -gG_FIFO=4

# AXI-P1: helpers, FIFO, register slice
run tb_axi_pkg
for d in 1 2 3 64; do for s in $SEEDS; do run tb_sync_fifo -gG_DEPTH=$d -gG_SEED=$s; done; done
for s in $SEEDS; do run tb_axi_skid -gG_SEED=$s; done

# AXI-P2: the memory model (both widths)
for dw in 64 128; do for s in $SEEDS; do run tb_axi_mem_model -gG_DATA_W=$dw -gG_SEED=$s; done; done

# AXI-P3: read master, configurations r1..r5 of the plan
for s in $SEEDS; do
    run tb_axi_master_rd -gG_N_RD=1 -gG_DATA_W=64 -gG_READY_PCT=100 -gG_RD_LAT_MAX=30 -gG_REORDER=false -gG_SEED=$s
    run tb_axi_master_rd -gG_N_RD=4 -gG_DATA_W=64 -gG_READY_PCT=70 -gG_RD_LAT_MAX=12 -gG_REORDER=true -gG_SEED=$s
    run tb_axi_master_rd -gG_N_RD=4 -gG_DATA_W=64 -gG_READY_PCT=30 -gG_RD_LAT_MAX=40 -gG_REORDER=true -gG_SEED=$s
    run tb_axi_master_rd -gG_N_RD=4 -gG_DATA_W=64 -gG_READY_PCT=70 -gG_RD_LAT_MAX=12 -gG_REORDER=true -gG_RSP_READY_PCT=30 -gG_SEED=$s
    run tb_axi_master_rd -gG_N_RD=4 -gG_DATA_W=128 -gG_READY_PCT=70 -gG_RD_LAT_MAX=12 -gG_REORDER=true -gG_SEED=$s
done

# AXI-P4: write master, configurations w1..w5 of the plan
for c in 1 2 3 4 5; do for s in $SEEDS; do run tb_axi_master_wr -gG_CFG=$c -gG_SEED=$s; done; done
# 16 lanes (task 4.3): the pixel burst writer on the real write master
run tb_pixel_writer -gG_READY_PCT=100 -gG_WR_LAT_MAX=0
for s in $SEEDS; do run tb_pixel_writer -gG_READY_PCT=50 -gG_WR_LAT_MAX=40 -gG_DEPTH=4 -gG_SEED=$s; done

# AXI-P5: conv_engine_v1 through axi_ddr_master and the AXI model (data width from BOARD)
for l in tiny_a tiny_b tiny_c tiny_d tiny_e; do run tb_conv_engine_axi -gG_LAYER=$l; done
run tb_conv_engine_axi -gG_LAYER=tiny_e -gG_WR_LAT_MAX=20 -gG_FIFO=4
run tb_conv_engine_axi -gG_LAYER=tiny_b -gG_ERR=1
run tb_conv_engine_axi -gG_LAYER=tiny_b -gG_ERR=2
run tb_conv_engine_axi -gG_LAYER=tiny_a -gG_READY_PCT=100 -gG_RD_LAT_MAX=0 -gG_WR_LAT_MAX=0
if [ $GOLDEN -eq 1 ]; then run tb_conv_engine_axi -gG_LAYER=b3sc -gG_FRAME=f000; fi
# the same with conv_engine_v2, G_ERR = 1 then hits the first input beat
for l in tiny_a tiny_b tiny_c tiny_d tiny_e; do run tb_conv_engine_axi -gG_ENGINE=2 -gG_LAYER=$l; done
run tb_conv_engine_axi -gG_ENGINE=2 -gG_LAYER=tiny_e -gG_WR_LAT_MAX=20 -gG_FIFO=4
run tb_conv_engine_axi -gG_ENGINE=2 -gG_LAYER=tiny_b -gG_ERR=1
run tb_conv_engine_axi -gG_ENGINE=2 -gG_LAYER=tiny_b -gG_ERR=2
for e in 1 2 3; do run tb_conv_engine_axi -gG_ENGINE=2 -gG_LAYER=tiny_b -gG_ROM_ERR=$e; done
run tb_conv_engine_axi -gG_ENGINE=2 -gG_LAYER=tiny_a -gG_READY_PCT=100 -gG_RD_LAT_MAX=0 -gG_WR_LAT_MAX=0
if [ $GOLDEN -eq 1 ]; then run tb_conv_engine_axi -gG_ENGINE=2 -gG_LAYER=b3sc -gG_FRAME=f000; fi
# the same with the input buffer: one fill in bursts, then one term per clock; G_ERR = 1 hits the first fill beat
for l in tiny_a tiny_b tiny_c tiny_d tiny_e; do run tb_conv_engine_axi -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=$l; done
run tb_conv_engine_axi -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_e -gG_WR_LAT_MAX=20 -gG_FIFO=4
run tb_conv_engine_axi -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_b -gG_ERR=1
run tb_conv_engine_axi -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_b -gG_ERR=2
run tb_conv_engine_axi -gG_ENGINE=2 -gG_XBUF=true -gG_XBUF_BYTES=64 -gG_LAYER=tiny_b
run tb_conv_engine_axi -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_a -gG_READY_PCT=100 -gG_RD_LAT_MAX=0 -gG_WR_LAT_MAX=0
if [ $GOLDEN -eq 1 ]; then run tb_conv_engine_axi -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=b3sc -gG_FRAME=f000; fi
if [ $GOLDEN_XBUF -eq 1 ]; then golden_frame 4.1 -gG_ENGINE=2 -gG_XBUF=true; fi

# the same with v3 (G_WIN)
for l in tiny_a tiny_b tiny_c tiny_d tiny_e tiny_f tiny_g tiny_h; do run tb_conv_engine_axi $V3 -gG_LAYER=$l; done
run tb_conv_engine_axi $V3 -gG_LAYER=tiny_e -gG_WR_LAT_MAX=20 -gG_FIFO=4
for e in 1 2; do run tb_conv_engine_axi $V3 -gG_LAYER=tiny_b -gG_ERR=$e; done
run tb_conv_engine_axi $V3 -gG_LAYER=tiny_b -gG_ROM_ERR=3
run tb_conv_engine_axi $V3 -gG_XBUF_BYTES=64 -gG_LAYER=tiny_b -gG_RD_LAT_MAX=60
run tb_conv_engine_axi $V3 -gG_XBUF_BYTES=64 -gG_LAYER=tiny_b -gG_ERR=1
if [ $GOLDEN -eq 1 ]; then run tb_conv_engine_axi $V3 -gG_LAYER=b3sc -gG_FRAME=f000; fi
if [ $GOLDEN_WIN -eq 1 ]; then golden_frame v3 $V3; fi

# the same with v4 (G_ARRAY): a pixel is one write burst of 64 bytes, the padding lanes keep their fill byte
for l in tiny_a tiny_b tiny_c tiny_d tiny_e tiny_f tiny_g tiny_h c1k20; do run tb_conv_engine_axi $V4 -gG_LAYER=$l; done
run tb_conv_engine_axi $V4 -gG_LAYER=c1k20 -gG_WR_LAT_MAX=20 -gG_FIFO=4
run tb_conv_engine_axi $V4 -gG_LAYER=tiny_b -gG_WR_LAT_MAX=40 -gG_FIFO=4 -gG_READY_PCT=40
for e in 1 2; do run tb_conv_engine_axi $V4 -gG_LAYER=tiny_b -gG_ERR=$e; done
for e in 1 2 3 4; do run tb_conv_engine_axi $V4 -gG_LAYER=tiny_b -gG_ROM_ERR=$e; done
run tb_conv_engine_axi $V4 -gG_LAYER=tiny_b -gG_OUT_OFF=16
run tb_conv_engine_axi $V4 -gG_XBUF_BYTES=64 -gG_LAYER=tiny_b -gG_RD_LAT_MAX=60
run tb_conv_engine_axi $V4 -gG_LAYER=tiny_a -gG_READY_PCT=100 -gG_RD_LAT_MAX=0 -gG_WR_LAT_MAX=0
if [ $GOLDEN -eq 1 ]; then run tb_conv_engine_axi $V4 -gG_LAYER=b3sc -gG_FRAME=f000; fi
if [ $GOLDEN_ARRAY -eq 1 ]; then golden_frame v4 $V4; fi

# different layers one after the other on one engine: v2, 4.1 and v3, then with a buffer that only some of them fit
run tb_layer_sequence
run tb_layer_sequence -gG_XBUF=true
run tb_layer_sequence -gG_XBUF=true -gG_XBUF_BYTES=128
for s in $SEEDS; do
    run tb_layer_sequence -gG_XBUF=true -gG_WIN=true -gG_SEED=$s
    run tb_layer_sequence -gG_XBUF=true -gG_WIN=true -gG_XBUF_BYTES=128 -gG_SEED=$s
done
if [ $GOLDEN_WIN -eq 1 ]; then run tb_layer_sequence -gG_GOLDEN=true -gG_XBUF=true -gG_WIN=true -gG_XBUF_BYTES=32768; fi
for s in $SEEDS; do
    run tb_layer_sequence -gG_XBUF=true -gG_WIN=true -gG_ARRAY=true -gG_SEED=$s
    run tb_layer_sequence -gG_XBUF=true -gG_WIN=true -gG_ARRAY=true -gG_XBUF_BYTES=128 -gG_SEED=$s
done
if [ $GOLDEN_ARRAY -eq 1 ]; then run tb_layer_sequence -gG_GOLDEN=true -gG_XBUF=true -gG_WIN=true -gG_ARRAY=true -gG_XBUF_BYTES=32768; fi

# top level (task 2.3): the same layers driven through the AXI-Lite registers of conv_accel_top
for l in tiny_a tiny_b tiny_c tiny_d tiny_e; do run tb_conv_accel_top -gG_LAYER=$l; done
run tb_conv_accel_top -gG_LAYER=tiny_e -gG_WR_LAT_MAX=20 -gG_FIFO=4
run tb_conv_accel_top -gG_LAYER=tiny_b -gG_ERR=1
run tb_conv_accel_top -gG_LAYER=tiny_b -gG_ERR=2
run tb_conv_accel_top -gG_LAYER=tiny_a -gG_READY_PCT=100 -gG_RD_LAT_MAX=0 -gG_WR_LAT_MAX=0
if [ $GOLDEN -eq 1 ]; then run tb_conv_accel_top -gG_LAYER=b3sc -gG_FRAME=f000; fi
# the same with conv_engine_v2 (VERSION reads 2)
for l in tiny_a tiny_b tiny_c tiny_d tiny_e; do run tb_conv_accel_top -gG_ENGINE=2 -gG_LAYER=$l; done
run tb_conv_accel_top -gG_ENGINE=2 -gG_LAYER=tiny_e -gG_WR_LAT_MAX=20 -gG_FIFO=4
run tb_conv_accel_top -gG_ENGINE=2 -gG_LAYER=tiny_b -gG_ERR=1
run tb_conv_accel_top -gG_ENGINE=2 -gG_LAYER=tiny_b -gG_ERR=2
for e in 1 2 3; do run tb_conv_accel_top -gG_ENGINE=2 -gG_LAYER=tiny_b -gG_ROM_ERR=$e; done
run tb_conv_accel_top -gG_ENGINE=2 -gG_LAYER=tiny_a -gG_READY_PCT=100 -gG_RD_LAT_MAX=0 -gG_WR_LAT_MAX=0
if [ $GOLDEN -eq 1 ]; then run tb_conv_accel_top -gG_ENGINE=2 -gG_LAYER=b3sc -gG_FRAME=f000; fi
# the same with the input buffer (AR count of the fill after the 4 KB and burst split)
for l in tiny_a tiny_b tiny_c tiny_d tiny_e; do run tb_conv_accel_top -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=$l; done
run tb_conv_accel_top -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_e -gG_WR_LAT_MAX=20 -gG_FIFO=4
run tb_conv_accel_top -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_b -gG_ERR=1
run tb_conv_accel_top -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_b -gG_ERR=2
run tb_conv_accel_top -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_b -gG_ROM_ERR=3
run tb_conv_accel_top -gG_ENGINE=2 -gG_XBUF=true -gG_XBUF_BYTES=64 -gG_LAYER=tiny_b
run tb_conv_accel_top -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_a -gG_READY_PCT=100 -gG_RD_LAT_MAX=0 -gG_WR_LAT_MAX=0
if [ $GOLDEN -eq 1 ]; then run tb_conv_accel_top -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=b3sc -gG_FRAME=f000; fi

# the same with v3 (G_WIN)
for l in tiny_a tiny_b tiny_c tiny_d tiny_e tiny_f tiny_g tiny_h; do run tb_conv_accel_top $V3 -gG_LAYER=$l; done
run tb_conv_accel_top $V3 -gG_LAYER=tiny_e -gG_WR_LAT_MAX=20 -gG_FIFO=4
for e in 1 2; do run tb_conv_accel_top $V3 -gG_LAYER=tiny_b -gG_ERR=$e; done
run tb_conv_accel_top $V3 -gG_LAYER=tiny_b -gG_ROM_ERR=3
run tb_conv_accel_top $V3 -gG_LAYER=tiny_d -gG_ROM_ERR=4
run tb_conv_accel_top $V3 -gG_XBUF_BYTES=64 -gG_LAYER=tiny_b -gG_RD_LAT_MAX=60
run tb_conv_accel_top $V3 -gG_XBUF_BYTES=64 -gG_LAYER=tiny_b -gG_ERR=1
if [ $GOLDEN -eq 1 ]; then run tb_conv_accel_top $V3 -gG_LAYER=b3sc -gG_FRAME=f000; fi

# the same with v4 (G_ARRAY, VERSION reads 3)
for l in tiny_a tiny_b tiny_c tiny_d tiny_e tiny_f tiny_g tiny_h c1k20; do run tb_conv_accel_top $V4 -gG_LAYER=$l; done
run tb_conv_accel_top $V4 -gG_LAYER=c1k20 -gG_WR_LAT_MAX=20 -gG_FIFO=4
for e in 1 2; do run tb_conv_accel_top $V4 -gG_LAYER=tiny_b -gG_ERR=$e; done
for e in 1 2 3 4; do run tb_conv_accel_top $V4 -gG_LAYER=tiny_b -gG_ROM_ERR=$e; done
run tb_conv_accel_top $V4 -gG_XBUF_BYTES=64 -gG_LAYER=tiny_b -gG_RD_LAT_MAX=60
if [ $GOLDEN -eq 1 ]; then run tb_conv_accel_top $V4 -gG_LAYER=b3sc -gG_FRAME=f000; fi

# a layer without input or output (a size of 0, or a kernel larger than the padded input): v1, v2, 4.1 and v3 must refuse it
# one_px has a kernel exactly as large as the padded input and must run
for e in "-gG_ENGINE=1" "-gG_ENGINE=2" "-gG_ENGINE=2 -gG_XBUF=true" "$V3" "$V4"; do
    for l in zero_c zero_k zero_h zero_w flat_y flat_x one_px; do run tb_conv_engine_v1 $e -gG_LAYER=$l; done
    for l in zero_k flat_y; do run tb_conv_accel_top $e -gG_LAYER=$l; done
done

echo "board $BOARD_ID: $((N - FAILS)) of $N runs passed"
[ $FAILS -eq 0 ]
