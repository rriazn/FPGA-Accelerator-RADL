-- Author: Roman Riazanov
library ieee;
use ieee.numeric_std.all;

package camus_pkg is
    -- Author: Olimjon Mirzayusupov (platform switch: board_t, BOARD and AXI_DATA_W derived from the board)
    -- BOARD is the only board-specific line in the RTL, see docs/plans/axi-ddr-master.md section 3.2
    -- ZEDBOARD: 64-bit HP port, a 16 channel int8 pixel is 2 beats; ULTRA96: 128-bit HP port, a pixel is 1 beat
    -- BOARD is ULTRA96 for the Ultra96 synthesis, conv_accel_bd must match it; use ZEDBOARD with conv_accel_bd_zed
    type board_t is (ZEDBOARD, ULTRA96);
    constant BOARD : board_t := ULTRA96;
    type board_nat_t is array (board_t) of natural;
    constant AXI_DATA_W_BY_BOARD : board_nat_t := (ZEDBOARD => 64, ULTRA96 => 128);

    constant AXI_ADDR_W : natural := 32; -- width of AXI addresses
    constant AXI_DATA_W : natural := AXI_DATA_W_BY_BOARD(BOARD); -- width of the AXI data port (HP port), set by BOARD
    -- Widths shared by all modules
    constant LANES : natural := 16; -- channels per block in the [C/16][H][W][16] layout, one output channel per PE lane
    -- Author: Olimjon Mirzayusupov (TAPS, task 4.2)
    constant TAPS : natural := 9; -- MACs per lane and clock, one 3x3 window; a smaller kernel uses the first fy * fx
    -- Author: Olimjon Mirzayusupov (LANE_EDGES, timing 2026-12-26): enabled edges of pe_lane from taking the last term to
    -- o_acc_valid, the edge that takes it is the 1st (operands, products, group sums, tree sum, accumulator); must match
    -- the stages of pe_lane, tb_pe_lane checks it; conv_core_v3 carries the output address 1 + LANE_EDGES stages
    constant LANE_EDGES : positive := 5;
    constant ACT_W : natural := 8; -- activation and weight width, int8 with zero point 0
    constant ACC_W : natural := 32; -- accumulator width, int32 as in quantize.py (observed |acc| < 2^17)
    constant MULT_W : natural := 16; -- requant multiplier m0 width
    subtype act_t is signed(ACT_W-1 downto 0); -- one int8 activation or weight
    subtype acc_t is signed(ACC_W-1 downto 0); -- one int32 accumulator, bias included

    -- Shape and addresses of one conv layer, written by the ARM through axi_lite_regs
    type layer_cfg_t is record
        c, k, h, w : natural; -- input channels, output channels, input height and width
        fy, fx : natural range 1 to 7; -- kernel height and width
        stride : natural range 1 to 7; -- stride (1 or 2 in resnet-8)
        pad : natural range 0 to 7; -- symmetric zero padding (1 for 3x3, 0 for 1x1)
        in_lanes, out_lanes : natural range 1 to LANES; -- L of the input and output layout: 16, or 1 for the raw frame
        in_base, w_base, b_base, out_base : unsigned(AXI_ADDR_W-1 downto 0); -- DDR byte addresses of input, weights, bias, output
    end record;

    -- Per-layer constants of the running address pointers, computed by layer_setup at start (byte units)
    -- the steps are added when the named loop advances, see docs/plans/addr-gen-rewrite.md
    type addr_const_t is record
        oh, ow : natural; -- output height and width
        x_org : unsigned(AXI_ADDR_W-1 downto 0); -- address of x[0][-pad][-pad], may wrap below in_base
        x_fx : unsigned(AXI_ADDR_W-1 downto 0); -- in_lanes
        x_fy : unsigned(AXI_ADDR_W-1 downto 0); -- w * in_lanes
        x_cblk : unsigned(AXI_ADDR_W-1 downto 0); -- h * w * in_lanes - (in_lanes - 1), c enters the next block
        x_ox : unsigned(AXI_ADDR_W-1 downto 0); -- stride * in_lanes
        x_oy : unsigned(AXI_ADDR_W-1 downto 0); -- stride * w * in_lanes
        w_k : unsigned(AXI_ADDR_W-1 downto 0); -- c * fy * fx
        out_px : unsigned(AXI_ADDR_W-1 downto 0); -- 4 * out_lanes, next output pixel
        out_kblk : unsigned(AXI_ADDR_W-1 downto 0); -- 4 * (oh * ow * out_lanes - (out_lanes - 1)), k enters the next block
    end record;

    -- Output size of a conv along one axis: (i + 2p - f) / s + 1, i input size, f kernel, s stride, p pad
    function out_dim(i, f, s, p : natural) return natural;
    -- Element index of channel c at (y, x) in an h x w map: (((c / l) * h + y) * w + x) * l + c mod l, l = 16 or 1
    function elem_addr(c, y, x, h, w, l : natural) return natural;
    -- Author: Olimjon Mirzayusupov: a layer without input or output: a size of 0, or a kernel larger than the padded input
    -- the counters of layer_setup and loop_nest wrap on it, so the engines refuse it at start, as the stand-in c/accel_sim.c does
    function layer_empty(cfg : layer_cfg_t) return boolean;
end package camus_pkg;

package body camus_pkg is

    function out_dim(i, f, s, p : natural) return natural is
    begin
        return (i + 2 * p - f) / s + 1;
    end function out_dim;

    function elem_addr(c, y, x, h, w, l : natural) return natural is
    begin
        return (((c / l) * h + y) * w + x) * l + c mod l;
    end function elem_addr;

    function layer_empty(cfg : layer_cfg_t) return boolean is
    begin
        return cfg.c = 0 or cfg.k = 0 or cfg.h = 0 or cfg.w = 0
            or cfg.h + 2 * cfg.pad < cfg.fy or cfg.w + 2 * cfg.pad < cfg.fx;
    end function layer_empty;

end package body camus_pkg;
