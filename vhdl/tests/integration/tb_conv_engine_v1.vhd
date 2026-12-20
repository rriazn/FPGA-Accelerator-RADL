-- integration test: conv_engine_v1 (layer_setup + loop_nest + addr_gen + mac_int8 + conv_core_v1) with a command level DDR model
-- the model stands in for axi_master_rd and axi_master_wr, with random ready delays and response latencies
-- G_ENGINE = 2 tests conv_engine_v2 instead: weights and bias come from the ROM image of export.py (weight_rom),
-- W_BASE and B_BASE are ROM byte offsets, the model fails on any read outside the x region (no w or bias reads)
-- G_ROM_ERR (v2 only): 1 = W_BASE one byte too high, 2 = B_BASE + 2, 3 = B_BASE one word too high, expects o_error with o_done,
-- every result written once, values not compared (use with a layer at the end of the image, tiny_b)
-- Author: Olimjon Mirzayusupov: G_ROM_ERR 4 = W_BASE 0xFFFFFFFF, as c/accel_probe.c writes it: base + 8 must not wrap to a valid
-- offset (use with tiny_d, its only other weights then start at byte 8)
-- G_LAYER is a golden layer (stem, b1c1, b1c2, b2c1, b2c2, b2sc, b3c1, b3c2, b3sc) compared with <layer>_acc.mem,
-- or a small layer with random data and a reference convolution in this file (tiny_a to tiny_e)
-- tiny_e with a large G_MAX_WLAT and a small G_FIFO checks that i_ce is held back before the result fifo overflows
-- checks: every result word written once with the right bytes, nothing else written, read counts (x only at
-- non-padding positions, bias once per output element), protocol rules, o_done after the last write, o_error, second run
-- Author: Olimjon Mirzayusupov (input buffer): G_XBUF = true builds conv_engine_v2 with input_buf of G_XBUF_BYTES; when the
-- input fits and its base is beat aligned the model must see one sequential fill of ceil(bytes / beat) beats in commands
-- of up to 256 beats and no other x read, otherwise (G_XBUF_BYTES too small, or G_IN_OFF not beat aligned) the per-term
-- x reads of v2 (DDR fallback); G_IN_OFF moves the input base by that many bytes
-- Author: Olimjon Mirzayusupov (G_WIN, task 4.2, docs/plans/window-unroll.md): G_WIN = true (with G_ENGINE = 2 and G_XBUF)
-- tests v3: the fill comes in whole 128-bit words, a layer too big for the buffer reads one word per tap inside the input
-- and channel block, and a layer that v3 cannot run (tiny_f, tiny_g, or G_IN_OFF not beat aligned) must end with the error
-- flag and without any read or write
-- Author: Olimjon Mirzayusupov: zero_c, zero_k, zero_h, zero_w, flat_y and flat_x (a size of 0, or a kernel larger than the
-- padded input) must end like that in every version; one_px, where the kernel is exactly as large, must run
-- Author: Roman Riazanov (G_ARRAY, task 4.3): G_ARRAY = true (with G_ENGINE = 2, G_XBUF and G_WIN) tests v4: W_BASE is a word
-- index into w16_rom.mem, the reference takes its weights from there (lane k mod 16 of word W_BASE + k / 16 * C + c), a pixel
-- of 16 results is one write command of 64 bytes, and the layers that v4 refuses must end with the error flag and without a
-- read or a write: out_lanes not 16 (tiny_c, tiny_d, tiny_e), tiny_f, tiny_g, G_OUT_OFF not a multiple of 64, any G_ROM_ERR
-- G_ROM_ERR under G_ARRAY (use with tiny_b, which ends on the last weight word and the last bias): 1 = W_BASE one word too
-- high, 2 = B_BASE one word too high, 3 = B_BASE + 2, 4 = W_BASE 0xFFFFFFFF
-- c1k20 (K = 20, C = 1, 3x3) is a layer with two k blocks in which every term is a whole pixel
-- run from vhdl/ (GHDL, VHDL-2008):
-- ghdl -a --std=08 --workdir=<dir> ../build/export/quant_pkg.vhd src/camus_pkg.vhd tests/models/rom_image_pkg.vhd src/compute-engine/{layer_setup,loop_nest,addr_gen,mac_int8,pe_lane,window_gen,conv_core_v1,conv_core_v3,weight_rom,input_buf,conv_engine_v1,conv_engine_v2}.vhd tests/integration/tb_conv_engine_v1.vhd
-- ghdl -r --std=08 --workdir=<dir> tb_conv_engine_v1 -gG_LAYER=tiny_b
-- ghdl -r --std=08 --workdir=<dir> tb_conv_engine_v1 -gG_ENGINE=2 -gG_LAYER=tiny_b -gG_ROM_ERR=1
-- ghdl -r --std=08 --workdir=<dir> tb_conv_engine_v1 -gG_LAYER=b3sc -gG_FRAME=f000 -gG_RUNS=1
-- ghdl -r --std=08 --workdir=<dir> tb_conv_engine_v1 -gG_ENGINE=2 -gG_XBUF=true -gG_LAYER=tiny_b
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use std.textio.all;

use work.camus_pkg.all;
use work.quant_pkg.all;
use work.rom_image_pkg.all;

entity tb_conv_engine_v1 is
    generic (
        G_ENGINE : natural range 1 to 2 := 1;
        G_ROM_ERR : natural range 0 to 4 := 0;
        G_LAYER : string := "tiny_a";
        G_FRAME : string := "f000";
        G_EXPORT : string := "../build/export";
        G_RUNS : positive := 2; -- runs on the same instance, error injection only in the first
        G_MAX_LAT : natural := 3; -- read response latency, 0 to this many clocks
        G_MAX_WLAT : natural := 3; -- write response latency, a slow one fills the result fifo
        G_READY : natural := 70; -- chance in percent that a ready is high in a clock
        G_ERR_RD : natural := 0; -- this read response has an error in run 1 (0 = none)
        G_ERR_WR : natural := 0; -- this write response has an error in run 1 (0 = none)
        G_FIFO : positive := 8;
        G_XBUF : boolean := false; -- v2 with the input buffer
        G_XBUF_BYTES : positive := 262144; -- its capacity, a power of two
        G_WIN : boolean := false; -- v3: the 3x3 window core
        G_ARRAY : boolean := false; -- v4: 16 output lanes
        G_IN_OFF : natural := 0; -- input base offset in bytes, not beat aligned means DDR fallback
        G_OUT_OFF : natural := 0 -- output base offset in bytes, v4 refuses what is not a multiple of 64
    );
end entity tb_conv_engine_v1;

architecture sim of tb_conv_engine_v1 is
    constant C_PERIOD : time := 5 ns; -- 200 MHz
    constant C_IN_BASE : natural := 16#10000000#;
    constant C_IN_ADDR : natural := C_IN_BASE + G_IN_OFF; -- in_base of the layer
    constant C_W_BASE : natural := 16#20000000#;
    constant C_B_BASE : natural := 16#30000000#;
    constant C_OUT_BASE : natural := 16#40000000#;
    constant C_MEM_SIZE : natural := 65536;
    constant C_BEAT : natural := AXI_DATA_W / 8;

    type t_shape is record
        k, c, h, w, fy, fx, stride, pad, inl, outl : natural;
        golden : boolean;
    end record;

    function get_shape(name : string) return t_shape is
    begin
        if name = "stem" then return (16, 1, 112, 112, 3, 3, 2, 1, 1, 16, true);
        elsif name = "b1c1" then return (16, 16, 56, 56, 3, 3, 1, 1, 16, 16, true);
        elsif name = "b1c2" then return (16, 16, 56, 56, 3, 3, 1, 1, 16, 16, true);
        elsif name = "b2c1" then return (32, 16, 56, 56, 3, 3, 2, 1, 16, 16, true);
        elsif name = "b2c2" then return (32, 32, 28, 28, 3, 3, 1, 1, 16, 16, true);
        elsif name = "b2sc" then return (32, 16, 56, 56, 1, 1, 2, 0, 16, 16, true);
        elsif name = "b3c1" then return (64, 32, 28, 28, 3, 3, 2, 1, 16, 16, true);
        elsif name = "b3c2" then return (64, 64, 14, 14, 3, 3, 1, 1, 16, 16, true);
        elsif name = "b3sc" then return (64, 32, 28, 28, 1, 1, 2, 0, 16, 16, true);
        elsif name = "tiny_a" then return (5, 3, 7, 6, 3, 3, 1, 1, 1, 16, false); -- raw layout in, 5 of 16 lanes out
        elsif name = "tiny_b" then return (18, 20, 6, 5, 3, 3, 2, 1, 16, 16, false); -- two channel blocks in and out, stride 2
        elsif name = "tiny_c" then return (3, 17, 5, 7, 1, 1, 2, 0, 16, 1, false); -- 1x1, raw layout out
        elsif name = "tiny_d" then return (2, 1, 4, 4, 3, 3, 1, 1, 1, 1, false);
        elsif name = "tiny_e" then return (4, 1, 5, 5, 1, 1, 1, 0, 1, 1, false); -- one result per MAC, stresses the result fifo
        elsif name = "tiny_f" then return (2, 3, 7, 7, 5, 5, 1, 2, 16, 16, false); -- 5x5 kernel, v3 refuses it
        elsif name = "tiny_g" then return (2, 6, 5, 5, 3, 3, 1, 1, 4, 16, false); -- 4 input lanes, v3 refuses them
        elsif name = "tiny_h" then return (2, 1, 4, 5, 3, 3, 1, 1, 1, 16, false); -- 20 input bytes, 3 beats of 64 bit: half a word is left
        elsif name = "zero_c" then return (2, 0, 4, 4, 3, 3, 1, 1, 1, 16, false); -- no input channel: every version refuses this and the next five
        elsif name = "zero_k" then return (0, 2, 4, 4, 3, 3, 1, 1, 1, 16, false); -- no output channel
        elsif name = "zero_h" then return (2, 1, 0, 4, 3, 3, 1, 2, 1, 16, false); -- no input row, only padding
        elsif name = "zero_w" then return (2, 1, 4, 0, 3, 3, 1, 2, 1, 16, false); -- no input column, only padding
        elsif name = "flat_y" then return (2, 1, 1, 5, 3, 3, 1, 0, 1, 16, false); -- kernel higher than the padded input
        elsif name = "flat_x" then return (2, 1, 5, 1, 3, 3, 1, 0, 1, 16, false); -- kernel wider than the padded input
        elsif name = "one_px" then return (2, 1, 1, 1, 3, 3, 1, 1, 1, 16, false); -- kernel exactly as large as the padded input, must run
        elsif name = "c1k20" then return (20, 1, 6, 6, 3, 3, 1, 1, 1, 16, false); -- two k blocks, one channel: a pixel per term
        end if;
        report "unknown layer " & name severity failure;
        return (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, false);
    end function get_shape;

    constant C_SHAPE : t_shape := get_shape(G_LAYER);
    -- Author: Olimjon Mirzayusupov: a size of 0 or a kernel larger than the padded input, every version refuses the layer
    constant C_EMPTY : boolean := C_SHAPE.c = 0 or C_SHAPE.k = 0 or C_SHAPE.h = 0 or C_SHAPE.w = 0
        or C_SHAPE.h + 2 * C_SHAPE.pad < C_SHAPE.fy or C_SHAPE.w + 2 * C_SHAPE.pad < C_SHAPE.fx;

    function out_size(i, f, s, p : natural) return natural is
    begin
        if C_EMPTY then
            return 0;
        end if;
        return out_dim(i, f, s, p);
    end function out_size;

    -- v2: ROM byte offsets (W_BASE, B_BASE) of the small layers, inside the network image on purpose
    type t_off is record
        w, b : natural;
    end record;

    function tiny_rom_off(name : string) return t_off is
    begin
        if name = "tiny_a" then return (0, 0);
        elsif name = "tiny_b" then return (W_ROM_BYTES - 18 * 20 * 9, 4 * (B_ROM_WORDS - 18)); -- ends on the last byte and word
        elsif name = "tiny_c" then return (12345, 4 * 77);
        elsif name = "tiny_d" then return (1, 4);
        elsif name = "tiny_e" then return (40000, 4 * 300);
        elsif name = "tiny_f" then return (20000, 4 * 10);
        elsif name = "tiny_g" then return (30001, 4 * 20);
        elsif name = "tiny_h" then return (35003, 4 * 40);
        elsif name = "one_px" then return (50001, 4 * 50);
        elsif name = "c1k20" then return (60001, 4 * 60);
        elsif C_EMPTY then return (0, 0); -- refused, the offsets do not matter
        end if;
        report "no ROM offset for " & name severity failure;
        return (0, 0);
    end function tiny_rom_off;

    -- Author: Roman Riazanov (G_ARRAY): v4 word indices into w16_rom.mem of the small layers, tiny_b ends on the last word
    function tiny_rom16_off(name : string) return natural is
    begin
        if name = "tiny_a" then return 0;
        elsif name = "tiny_b" then return W16_ROM_WORDS - 40;
        elsif name = "tiny_f" then return 100;
        elsif name = "tiny_g" then return 200;
        elsif name = "tiny_h" then return 300;
        elsif name = "c1k20" then return 400;
        elsif name = "one_px" then return 500;
        elsif name = "tiny_c" or name = "tiny_d" or name = "tiny_e" or C_EMPTY then return 0; -- refused, the offsets do not matter
        end if;
        report "no word offset for " & name severity failure;
        return 0;
    end function tiny_rom16_off;

    constant C_OH : natural := out_size(C_SHAPE.h, C_SHAPE.fy, C_SHAPE.stride, C_SHAPE.pad);
    constant C_OW : natural := out_size(C_SHAPE.w, C_SHAPE.fx, C_SHAPE.stride, C_SHAPE.pad);
    constant C_TERMS : natural := C_SHAPE.k * C_OH * C_OW * C_SHAPE.c * C_SHAPE.fy * C_SHAPE.fx;
    constant C_OUTS : natural := C_SHAPE.k * C_OH * C_OW;
    -- Author: Roman Riazanov (G_ARRAY): k blocks, write commands (a pixel each), beats of a pixel
    constant C_NBLK : natural := (C_SHAPE.k + LANES - 1) / LANES;
    constant C_PX_BEATS : positive := LANES * ACC_W / AXI_DATA_W;

    -- window positions that fall inside the input, the input is read once per channel, output channel and position
    function count_inside return natural is
        variable n : natural := 0;
        variable iy, ix : integer;
    begin
        for oy in 0 to C_OH - 1 loop
            for ox in 0 to C_OW - 1 loop
                for fy in 0 to C_SHAPE.fy - 1 loop
                    for fx in 0 to C_SHAPE.fx - 1 loop
                        iy := oy * C_SHAPE.stride - C_SHAPE.pad + fy;
                        ix := ox * C_SHAPE.stride - C_SHAPE.pad + fx;
                        if iy >= 0 and iy < C_SHAPE.h and ix >= 0 and ix < C_SHAPE.w then
                            n := n + 1;
                        end if;
                    end loop;
                end loop;
            end loop;
        end loop;
        return n;
    end function count_inside;
    constant C_X_READS : natural := C_SHAPE.k * C_SHAPE.c * count_inside;

    -- input buffer: bytes of the input layout, whether this layer runs from the buffer, the x beats the model must see
    constant C_X_BYTES : natural := ((C_SHAPE.c + C_SHAPE.inl - 1) / C_SHAPE.inl) * C_SHAPE.inl * C_SHAPE.h * C_SHAPE.w;
    constant C_USE_BUF : boolean := G_ENGINE = 2 and G_XBUF and C_X_BYTES <= G_XBUF_BYTES and C_IN_ADDR mod C_BEAT = 0;
    -- the engine refuses the layer: every version an empty one, v3 also because of kernel, lanes or alignment
    -- Author: Roman Riazanov (G_ARRAY): v4 also refuses out_lanes /= 16, an output base that is not 64 B aligned and a ROM error
    constant C_BAD : boolean := C_EMPTY or (G_WIN and (C_SHAPE.fy * C_SHAPE.fx > TAPS or (C_SHAPE.inl /= 1 and C_SHAPE.inl /= LANES)
                                                       or C_IN_ADDR mod C_BEAT /= 0))
                                or (G_ARRAY and (C_SHAPE.outl /= LANES or G_OUT_OFF mod 64 /= 0 or G_ROM_ERR > 0));
    constant C_WORD_BEATS : positive := LANES / C_BEAT; -- beats of a 128-bit word

    -- Author: Roman Riazanov (G_ARRAY): window_gen counts k blocks in v4, write commands per layer, their length field
    function k_win return natural is
    begin
        if G_ARRAY then
            return C_NBLK;
        end if;
        return C_SHAPE.k;
    end function k_win;
    function wr_exp return natural is
    begin
        if G_ARRAY then
            return C_NBLK * C_OH * C_OW;
        end if;
        return C_OUTS;
    end function wr_exp;
    function wr_len return natural is
    begin
        if G_ARRAY then
            return C_PX_BEATS - 1;
        end if;
        return 0;
    end function wr_len;
    constant C_WR_EXP : natural := wr_exp;

    function x_beats_exp return natural is
    begin
        if C_BAD then
            return 0;
        elsif C_USE_BUF and G_WIN then
            return (C_X_BYTES + LANES - 1) / LANES * C_WORD_BEATS;
        elsif C_USE_BUF then
            return (C_X_BYTES + C_BEAT - 1) / C_BEAT;
        elsif G_WIN then
            return k_win * ((C_SHAPE.c + C_SHAPE.inl - 1) / C_SHAPE.inl) * count_inside * C_WORD_BEATS;
        end if;
        return C_X_READS;
    end function x_beats_exp;
    constant C_X_EXP : natural := x_beats_exp;

    signal s_clk, s_rst, s_start : std_logic := '0';
    signal s_cfg : layer_cfg_t := (
        c => 1, k => 1, h => 1, w => 1, fy => 1, fx => 1, stride => 1, pad => 0,
        in_lanes => 16, out_lanes => 16,
        in_base => to_unsigned(C_IN_ADDR, AXI_ADDR_W), w_base => to_unsigned(C_W_BASE, AXI_ADDR_W),
        b_base => to_unsigned(C_B_BASE, AXI_ADDR_W), out_base => to_unsigned(C_OUT_BASE + G_OUT_OFF, AXI_ADDR_W));
    signal s_busy, s_done, s_error : std_logic;
    signal s_cycles : unsigned(31 downto 0);

    signal s_rd_cmd_valid, s_rd_cmd_ready : std_logic;
    signal s_rd_cmd_addr : unsigned(AXI_ADDR_W-1 downto 0);
    signal s_rd_cmd_len : unsigned(7 downto 0);
    signal s_rd_rsp_valid, s_rd_rsp_ready, s_rd_rsp_last, s_rd_rsp_error : std_logic := '0';
    signal s_rd_rsp_data : std_logic_vector(AXI_DATA_W-1 downto 0) := (others => '0');

    signal s_wr_cmd_valid, s_wr_data_valid, s_wr_last : std_logic;
    signal s_wr_cmd_ready, s_wr_data_ready : std_logic := '0';
    signal s_wr_cmd_addr : unsigned(AXI_ADDR_W-1 downto 0);
    signal s_wr_cmd_len : unsigned(7 downto 0);
    signal s_wr_data : std_logic_vector(AXI_DATA_W-1 downto 0);
    signal s_wr_strb : std_logic_vector(C_BEAT-1 downto 0);
    signal s_wr_done, s_wr_error : std_logic := '0';

    signal s_finished : boolean := false;
begin

    clk_gen : process
    begin
        while not s_finished loop
            s_clk <= '0';
            wait for C_PERIOD / 2;
            s_clk <= '1';
            wait for C_PERIOD / 2;
        end loop;
        wait;
    end process clk_gen;

    gen_v1 : if G_ENGINE = 1 generate
        dut : entity work.conv_engine_v1
            generic map (G_FIFO_DEPTH => G_FIFO)
            port map (
                i_clk => s_clk, i_rst => s_rst, i_cfg => s_cfg, i_start => s_start,
                o_busy => s_busy, o_done => s_done, o_error => s_error, o_cycles => s_cycles,
                o_rd_cmd_valid => s_rd_cmd_valid, i_rd_cmd_ready => s_rd_cmd_ready, o_rd_cmd_addr => s_rd_cmd_addr,
                o_rd_cmd_len => s_rd_cmd_len,
                i_rd_rsp_valid => s_rd_rsp_valid, o_rd_rsp_ready => s_rd_rsp_ready, i_rd_rsp_data => s_rd_rsp_data,
                i_rd_rsp_last => s_rd_rsp_last, i_rd_rsp_error => s_rd_rsp_error,
                o_wr_cmd_valid => s_wr_cmd_valid, i_wr_cmd_ready => s_wr_cmd_ready, o_wr_cmd_addr => s_wr_cmd_addr,
                o_wr_cmd_len => s_wr_cmd_len,
                o_wr_data_valid => s_wr_data_valid, i_wr_data_ready => s_wr_data_ready, o_wr_data => s_wr_data,
                o_wr_strb => s_wr_strb, o_wr_last => s_wr_last,
                i_wr_done => s_wr_done, i_wr_error => s_wr_error
            );
    end generate gen_v1;

    gen_v2 : if G_ENGINE = 2 generate
        dut : entity work.conv_engine_v2
            generic map (
                G_FIFO_DEPTH => G_FIFO,
                G_W_INIT => G_EXPORT & "/w_rom.mem", G_B_INIT => G_EXPORT & "/b_rom.mem",
                G_W_BYTES => W_ROM_BYTES, G_B_WORDS => B_ROM_WORDS,
                G_XBUF => G_XBUF, G_XBUF_BYTES => G_XBUF_BYTES, G_WIN => G_WIN,
                G_ARRAY => G_ARRAY, G_W16_INIT => G_EXPORT & "/w16_rom.mem", G_W16_WORDS => W16_ROM_WORDS
            )
            port map (
                i_clk => s_clk, i_rst => s_rst, i_cfg => s_cfg, i_start => s_start,
                o_busy => s_busy, o_done => s_done, o_error => s_error, o_cycles => s_cycles,
                o_rd_cmd_valid => s_rd_cmd_valid, i_rd_cmd_ready => s_rd_cmd_ready, o_rd_cmd_addr => s_rd_cmd_addr,
                o_rd_cmd_len => s_rd_cmd_len,
                i_rd_rsp_valid => s_rd_rsp_valid, o_rd_rsp_ready => s_rd_rsp_ready, i_rd_rsp_data => s_rd_rsp_data,
                i_rd_rsp_last => s_rd_rsp_last, i_rd_rsp_error => s_rd_rsp_error,
                o_wr_cmd_valid => s_wr_cmd_valid, i_wr_cmd_ready => s_wr_cmd_ready, o_wr_cmd_addr => s_wr_cmd_addr,
                o_wr_cmd_len => s_wr_cmd_len,
                o_wr_data_valid => s_wr_data_valid, i_wr_data_ready => s_wr_data_ready, o_wr_data => s_wr_data,
                o_wr_strb => s_wr_strb, o_wr_last => s_wr_last,
                i_wr_done => s_wr_done, i_wr_error => s_wr_error
            );
    end generate gen_v2;

    -- DDR model, test control and checks in one process, so the model state needs no sharing
    ddr : process
        type t_i8_mem is array (0 to C_MEM_SIZE - 1) of act_t;
        type t_i32_mem is array (0 to C_MEM_SIZE - 1) of acc_t;
        type t_bool_mem is array (0 to C_MEM_SIZE - 1) of boolean;
        type t_mask_mem is array (0 to C_MEM_SIZE - 1) of std_logic_vector(3 downto 0);
        variable v_x_mem, v_w_mem : t_i8_mem := (others => (others => '0'));
        variable v_b_mem, v_exp_mem, v_out_mem : t_i32_mem := (others => (others => '0'));
        variable v_exp_valid : t_bool_mem := (others => false);
        variable v_wmask : t_mask_mem := (others => "0000");
        variable v_n_x, v_n_w, v_n_b, v_n_exp : natural := 0;

        variable v_seed1, v_seed2 : positive := 5;
        variable v_errors : natural := 0;
        variable v_cyc : natural;

        -- read model
        variable v_rphase, v_rwait : natural := 0;
        variable v_rd_addr : natural := 0;
        variable v_rd_count, v_rd_x, v_rd_w, v_rd_b : natural := 0;
        variable v_rd_nb, v_rd_i : natural := 0; -- beats of the current command, beat being answered
        variable v_fill_next : natural := 0; -- address the next fill command must start at
        variable v_rd_inject : boolean := false;
        variable v_beat : std_logic_vector(AXI_DATA_W-1 downto 0);
        -- write model
        variable v_wphase, v_wwait : natural := 0;
        variable v_have_cmd, v_have_data : boolean := false;
        variable v_wr_addr : natural := 0;
        variable v_wr_data : std_logic_vector(AXI_DATA_W-1 downto 0);
        variable v_wr_strb : std_logic_vector(C_BEAT-1 downto 0);
        -- Author: Roman Riazanov (G_ARRAY): the beats of a write command, they may come before the command
        type t_beat_data is array (0 to 15) of std_logic_vector(AXI_DATA_W-1 downto 0);
        type t_beat_strb is array (0 to 15) of std_logic_vector(C_BEAT-1 downto 0);
        variable v_wb_data : t_beat_data;
        variable v_wb_strb : t_beat_strb;
        variable v_wb_n, v_wr_nb : natural := 0;
        variable v_wr_count : natural := 0;
        variable v_wr_inject : boolean := false;
        -- previous clock, for the rule that valid and the payload stay until the handshake
        variable v_p_rd_v, v_p_rd_r, v_p_wc_v, v_p_wc_r, v_p_wd_v, v_p_wd_r, v_p_rsp_v, v_p_rsp_r : std_logic := '0';
        variable v_p_rd_a, v_p_wc_a : unsigned(AXI_ADDR_W-1 downto 0) := (others => '0');
        variable v_p_wd : std_logic_vector(AXI_DATA_W-1 downto 0) := (others => '0');
        variable v_p_wstrb : std_logic_vector(C_BEAT-1 downto 0) := (others => '0');
        variable v_run : natural := 0;
        variable v_exp_err : boolean;
        -- v2: ROM offsets of the layer, and the W_BASE and B_BASE written to the engine (differ with G_ROM_ERR)
        variable v_w_off, v_b_off, v_b_cfg : natural := 0;
        variable v_w_cfg : unsigned(31 downto 0) := (others => '0');

        -- the ROM image of export.py, the reference of v2 reads its weights and bias from here, not from the .mem of the layer
        impure function img_w return i8_vec is
        begin
            if G_ENGINE = 2 then
                return read_i8_mem(G_EXPORT & "/w_rom.mem", W_ROM_BYTES);
            end if;
            return (0 => (others => '0'));
        end function img_w;

        impure function img_b return i32_vec is
        begin
            if G_ENGINE = 2 then
                return read_i32_mem(G_EXPORT & "/b_rom.mem", B_ROM_WORDS);
            end if;
            return (0 => (others => '0'));
        end function img_b;

        constant C_W_IMG : i8_vec := img_w;
        constant C_B_IMG : i32_vec := img_b;

        -- Author: Roman Riazanov (G_ARRAY): the 16 lane image of v4
        impure function img_w16 return w16_vec is
        begin
            if G_ARRAY then
                return read_w16_mem(G_EXPORT & "/w16_rom.mem", W16_ROM_WORDS);
            end if;
            return (0 => (others => '0'));
        end function img_w16;

        constant C_W16_IMG : w16_vec := img_w16;

        procedure fail(msg : string) is
        begin
            report msg severity failure;
        end procedure fail;

        procedure check(cond : boolean; msg : string) is
        begin
            if not cond then
                v_errors := v_errors + 1;
                if v_errors <= 10 then
                    report msg severity error;
                end if;
            end if;
        end procedure check;

        impure function rnd(lo, hi : integer) return integer is
            variable r : real;
        begin
            uniform(v_seed1, v_seed2, r);
            return integer(floor(real(lo) + r * (real(hi) - real(lo) + 1.0)));
        end function rnd;

        impure function chance return std_logic is
        begin
            if rnd(0, 99) < G_READY then
                return '1';
            end if;
            return '0';
        end function chance;

        -- one byte of the DDR image, anything outside the three input regions reads as A5
        impure function rd_byte(a : natural) return std_logic_vector is
            variable v_lane : natural;
            variable v_w : acc_t;
        begin
            if a >= C_IN_ADDR and a - C_IN_ADDR < v_n_x then
                return std_logic_vector(v_x_mem(a - C_IN_ADDR));
            elsif a >= C_W_BASE and a - C_W_BASE < v_n_w then
                return std_logic_vector(v_w_mem(a - C_W_BASE));
            elsif a >= C_B_BASE and a - C_B_BASE < 4 * v_n_b then
                v_w := v_b_mem((a - C_B_BASE) / 4);
                v_lane := (a - C_B_BASE) mod 4;
                return std_logic_vector(v_w(8 * v_lane + 7 downto 8 * v_lane));
            end if;
            return x"A5";
        end function rd_byte;

        procedure tick is
            variable v_lane, v_idx : natural;
        begin
            wait until rising_edge(s_clk);

            -- protocol rules: a request that was not accepted stays unchanged
            if v_p_rd_v = '1' and v_p_rd_r = '0' then
                assert s_rd_cmd_valid = '1' and s_rd_cmd_addr = v_p_rd_a report "read command changed before it was accepted" severity failure;
            end if;
            if v_p_wc_v = '1' and v_p_wc_r = '0' then
                assert s_wr_cmd_valid = '1' and s_wr_cmd_addr = v_p_wc_a report "write command changed before it was accepted" severity failure;
            end if;
            if v_p_wd_v = '1' and v_p_wd_r = '0' then
                assert s_wr_data_valid = '1' and s_wr_data = v_p_wd and s_wr_strb = v_p_wstrb
                    report "write data changed before it was accepted" severity failure;
            end if;
            v_p_rd_v := s_rd_cmd_valid; v_p_rd_r := s_rd_cmd_ready; v_p_rd_a := s_rd_cmd_addr;
            v_p_wc_v := s_wr_cmd_valid; v_p_wc_r := s_wr_cmd_ready; v_p_wc_a := s_wr_cmd_addr;
            v_p_wd_v := s_wr_data_valid; v_p_wd_r := s_wr_data_ready; v_p_wd := s_wr_data; v_p_wstrb := s_wr_strb;
            assert (s_rd_cmd_valid = '0' or s_rd_cmd_len = 0 or C_USE_BUF or (G_WIN and s_rd_cmd_len = C_WORD_BEATS - 1))
                   and (s_wr_cmd_len = wr_len or (G_ARRAY and s_wr_cmd_valid = '0'))
                report "only the fill of the input buffer and the words of v3 are multi beat commands, v4 writes a pixel per command" severity failure;
            assert G_ARRAY or s_wr_last = '1' or s_wr_data_valid = '0' report "wlast is not set on a single beat" severity failure;

            -- read channel: one command at a time, its beats one by one after a random latency each
            case v_rphase is
                when 0 =>
                    if s_rd_cmd_valid = '1' and s_rd_cmd_ready = '1' then
                        v_rd_addr := to_integer(s_rd_cmd_addr);
                        v_rd_nb := to_integer(s_rd_cmd_len) + 1;
                        v_rd_i := 0;
                        assert v_rd_addr mod C_BEAT = 0 report "read address is not beat aligned" severity failure;
                        v_rd_count := v_rd_count + 1;
                        if v_rd_addr >= C_OUT_BASE then
                            fail("read from the result region");
                        elsif v_rd_addr >= C_B_BASE then
                            if G_ENGINE = 2 then
                                fail("v2 read from the bias region");
                            end if;
                            v_rd_b := v_rd_b + 1;
                        elsif v_rd_addr >= C_W_BASE then
                            if G_ENGINE = 2 then
                                fail("v2 read from the weight region");
                            end if;
                            v_rd_w := v_rd_w + 1;
                        elsif v_rd_addr >= C_IN_BASE then
                            v_rd_x := v_rd_x + v_rd_nb;
                            if C_USE_BUF then
                                check(v_rd_addr = v_fill_next, "fill command at " & integer'image(v_rd_addr)
                                      & ", expected " & integer'image(v_fill_next));
                                v_fill_next := v_rd_addr + v_rd_nb * C_BEAT;
                            end if;
                        else
                            fail("read below the input region");
                        end if;
                        v_rd_inject := v_run = 1 and G_ERR_RD > 0 and v_rd_count = G_ERR_RD;
                        v_rphase := 1;
                        v_rwait := rnd(0, G_MAX_LAT);
                        s_rd_cmd_ready <= '0';
                    else
                        s_rd_cmd_ready <= chance;
                    end if;
                when 1 =>
                    if v_rwait = 0 then
                        for i in 0 to C_BEAT - 1 loop
                            v_beat(8 * i + 7 downto 8 * i) := rd_byte(v_rd_addr + v_rd_i * C_BEAT + i);
                        end loop;
                        s_rd_rsp_valid <= '1';
                        s_rd_rsp_data <= v_beat;
                        if v_rd_i = v_rd_nb - 1 then
                            s_rd_rsp_last <= '1';
                        else
                            s_rd_rsp_last <= '0';
                        end if;
                        if v_rd_inject then
                            s_rd_rsp_error <= '1';
                        end if;
                        v_rphase := 2;
                    else
                        v_rwait := v_rwait - 1;
                    end if;
                when others =>
                    if s_rd_rsp_valid = '1' and s_rd_rsp_ready = '1' then
                        s_rd_rsp_valid <= '0';
                        s_rd_rsp_error <= '0';
                        s_rd_rsp_data <= (others => 'X');
                        v_rd_i := v_rd_i + 1;
                        if v_rd_i = v_rd_nb then
                            v_rphase := 0;
                        else
                            v_rphase := 1;
                            v_rwait := rnd(0, G_MAX_LAT);
                        end if;
                    end if;
            end case;

            -- write channels: command and data in any order, one write at a time
            case v_wphase is
                when 0 =>
                    if s_wr_cmd_valid = '1' and s_wr_cmd_ready = '1' then
                        v_wr_addr := to_integer(s_wr_cmd_addr);
                        v_wr_nb := to_integer(s_wr_cmd_len) + 1;
                        assert v_wr_addr mod C_BEAT = 0 report "write address is not beat aligned" severity failure;
                        assert not G_ARRAY or v_wr_addr mod 64 = 0 report "pixel address is not 64 B aligned" severity failure;
                        v_have_cmd := true;
                    end if;
                    if s_wr_data_valid = '1' and s_wr_data_ready = '1' then
                        assert v_wb_n < 16 report "more than 16 beats without wlast" severity failure;
                        v_wb_data(v_wb_n) := s_wr_data;
                        v_wb_strb(v_wb_n) := s_wr_strb;
                        v_wb_n := v_wb_n + 1;
                        if s_wr_last = '1' then
                            v_have_data := true;
                        end if;
                    end if;
                    if v_have_cmd then s_wr_cmd_ready <= '0'; else s_wr_cmd_ready <= chance; end if;
                    if v_have_data then s_wr_data_ready <= '0'; else s_wr_data_ready <= chance; end if;
                    if v_have_cmd and v_have_data then
                        v_wr_count := v_wr_count + 1;
                        assert v_wr_addr >= C_OUT_BASE + G_OUT_OFF report "write below the result region" severity failure;
                        check(v_wb_n = v_wr_nb, integer'image(v_wb_n) & " beats for a command of length " & integer'image(v_wr_nb - 1));
                        for b in 0 to minimum(v_wb_n, v_wr_nb) - 1 loop
                            for i in 0 to C_BEAT - 1 loop
                                if v_wb_strb(b)(i) = '1' then
                                    v_idx := (v_wr_addr - C_OUT_BASE - G_OUT_OFF + b * C_BEAT + i) / 4;
                                    v_lane := (v_wr_addr - C_OUT_BASE - G_OUT_OFF + b * C_BEAT + i) mod 4;
                                    assert v_idx < C_MEM_SIZE report "write beyond the model" severity failure;
                                    check(v_wmask(v_idx)(v_lane) = '0', "byte " & integer'image(v_wr_addr - C_OUT_BASE - G_OUT_OFF + b * C_BEAT + i) & " written twice");
                                    v_wmask(v_idx)(v_lane) := '1';
                                    v_out_mem(v_idx)(8 * v_lane + 7 downto 8 * v_lane) := signed(v_wb_data(b)(8 * i + 7 downto 8 * i));
                                end if;
                            end loop;
                        end loop;
                        v_wr_inject := v_run = 1 and G_ERR_WR > 0 and v_wr_count = G_ERR_WR;
                        v_wphase := 1;
                        v_wwait := rnd(0, G_MAX_WLAT);
                    end if;
                when 1 =>
                    if v_wwait = 0 then
                        s_wr_done <= '1';
                        if v_wr_inject then
                            s_wr_error <= '1';
                        end if;
                        v_wphase := 2;
                    else
                        v_wwait := v_wwait - 1;
                    end if;
                when others =>
                    s_wr_done <= '0';
                    s_wr_error <= '0';
                    v_have_cmd := false;
                    v_have_data := false;
                    v_wb_n := 0;
                    v_wphase := 0;
            end case;
        end procedure tick;

        procedure load_i8(path : string; mem : inout t_i8_mem; n : out natural) is
            file f : text;
            variable st : file_open_status;
            variable l : line;
            variable v : std_logic_vector(7 downto 0);
            variable i : natural := 0;
        begin
            file_open(st, f, path, read_mode);
            assert st = open_ok report "cannot open " & path severity failure;
            while not endfile(f) loop
                readline(f, l);
                hread(l, v);
                mem(i) := signed(v);
                i := i + 1;
            end loop;
            file_close(f);
            n := i;
        end procedure load_i8;

        procedure load_i32(path : string; mem : inout t_i32_mem; n : out natural) is
            file f : text;
            variable st : file_open_status;
            variable l : line;
            variable v : std_logic_vector(31 downto 0);
            variable i : natural := 0;
        begin
            file_open(st, f, path, read_mode);
            assert st = open_ok report "cannot open " & path severity failure;
            while not endfile(f) loop
                readline(f, l);
                hread(l, v);
                mem(i) := signed(v);
                i := i + 1;
            end loop;
            file_close(f);
            n := i;
        end procedure load_i32;

        -- Author: Roman Riazanov (G_ARRAY): the weights of the layer from the 16 lane image: lane k mod 16, byte 9 lane + tap of the
        -- word w_off + k / 16 * C + c, in the order of the kernel [k][c][fy][fx]
        procedure fetch_w16 is
            variable v_word : std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0);
            variable v_lane : natural;
        begin
            assert v_w_off + C_NBLK * C_SHAPE.c <= W16_ROM_WORDS report "layer does not fit in the 16 lane image" severity failure;
            for k in 0 to C_SHAPE.k - 1 loop
                for c in 0 to C_SHAPE.c - 1 loop
                    v_word := C_W16_IMG(v_w_off + (k / LANES) * C_SHAPE.c + c);
                    v_lane := k mod LANES;
                    for t in 0 to C_SHAPE.fy * C_SHAPE.fx - 1 loop
                        v_w_mem((k * C_SHAPE.c + c) * C_SHAPE.fy * C_SHAPE.fx + t) :=
                            signed(v_word(8 * (TAPS * v_lane + t) + 7 downto 8 * (TAPS * v_lane + t)));
                    end loop;
                end loop;
            end loop;
        end procedure fetch_w16;

        -- random data and a reference convolution for the small layers
        procedure make_data is
            variable v_acc : integer;
            variable v_iy, v_ix, v_nblk_in, v_nblk_out : natural;
        begin
            v_nblk_in := (C_SHAPE.c + C_SHAPE.inl - 1) / C_SHAPE.inl;
            v_nblk_out := (C_SHAPE.k + C_SHAPE.outl - 1) / C_SHAPE.outl;
            v_n_x := v_nblk_in * C_SHAPE.h * C_SHAPE.w * C_SHAPE.inl;
            v_n_w := C_SHAPE.k * C_SHAPE.c * C_SHAPE.fy * C_SHAPE.fx;
            v_n_b := C_SHAPE.k;
            v_n_exp := C_OUTS;
            for c in 0 to C_SHAPE.c - 1 loop
                for y in 0 to C_SHAPE.h - 1 loop
                    for x in 0 to C_SHAPE.w - 1 loop
                        v_x_mem(elem_addr(c, y, x, C_SHAPE.h, C_SHAPE.w, C_SHAPE.inl)) := to_signed(rnd(-128, 127), ACT_W);
                    end loop;
                end loop;
            end loop;
            if G_ENGINE = 2 then
                -- the layer uses the bytes of the network image at its offsets as its weights
                assert (G_ARRAY or v_w_off + v_n_w <= W_ROM_BYTES) and v_b_off / 4 + v_n_b <= B_ROM_WORDS
                    report "layer does not fit in the ROM image" severity failure;
                if G_ARRAY then
                    fetch_w16;
                else
                    for i in 0 to v_n_w - 1 loop
                        v_w_mem(i) := C_W_IMG(v_w_off + i);
                    end loop;
                end if;
                for i in 0 to v_n_b - 1 loop
                    v_b_mem(i) := C_B_IMG(v_b_off / 4 + i);
                end loop;
            else
                for i in 0 to v_n_w - 1 loop
                    v_w_mem(i) := to_signed(rnd(-128, 127), ACT_W);
                end loop;
                for i in 0 to v_n_b - 1 loop
                    v_b_mem(i) := to_signed(rnd(-100000, 100000), ACC_W);
                end loop;
            end if;
            for k in 0 to C_SHAPE.k - 1 loop
                for oy in 0 to C_OH - 1 loop
                    for ox in 0 to C_OW - 1 loop
                        v_acc := to_integer(v_b_mem(k));
                        for c in 0 to C_SHAPE.c - 1 loop
                            for fy in 0 to C_SHAPE.fy - 1 loop
                                for fx in 0 to C_SHAPE.fx - 1 loop
                                    v_iy := oy * C_SHAPE.stride + fy; -- offset by pad, checked below
                                    v_ix := ox * C_SHAPE.stride + fx;
                                    if v_iy >= C_SHAPE.pad and v_iy - C_SHAPE.pad < C_SHAPE.h
                                       and v_ix >= C_SHAPE.pad and v_ix - C_SHAPE.pad < C_SHAPE.w then
                                        v_acc := v_acc
                                            + to_integer(v_x_mem(elem_addr(c, v_iy - C_SHAPE.pad, v_ix - C_SHAPE.pad,
                                                                           C_SHAPE.h, C_SHAPE.w, C_SHAPE.inl)))
                                            * to_integer(v_w_mem(((k * C_SHAPE.c + c) * C_SHAPE.fy + fy) * C_SHAPE.fx + fx));
                                    end if;
                                end loop;
                            end loop;
                        end loop;
                        v_exp_mem(elem_addr(k, oy, ox, C_OH, C_OW, C_SHAPE.outl)) := to_signed(v_acc, ACC_W);
                        v_exp_valid(elem_addr(k, oy, ox, C_OH, C_OW, C_SHAPE.outl)) := true;
                    end loop;
                end loop;
            end loop;
            assert v_nblk_out * C_OH * C_OW * C_SHAPE.outl < C_MEM_SIZE report "result array too small" severity failure;
        end procedure make_data;

        procedure compare is
            variable v_bad : natural := 0;
        begin
            for i in 0 to C_MEM_SIZE - 1 loop
                if v_exp_valid(i) then
                    if v_wmask(i) /= "1111" then
                        check(false, "result " & integer'image(i) & " was not fully written, mask " & to_string(v_wmask(i)));
                    elsif G_ROM_ERR = 0 and v_out_mem(i) /= v_exp_mem(i) then
                        check(false, "result " & integer'image(i) & ": got " & integer'image(to_integer(v_out_mem(i)))
                              & ", expected " & integer'image(to_integer(v_exp_mem(i))));
                    end if;
                else
                    check(v_wmask(i) = "0000", "word " & integer'image(i) & " was written but is not a result");
                end if;
            end loop;
        end procedure compare;
    begin
        assert G_ENGINE = 2 or G_ROM_ERR = 0 report "G_ROM_ERR needs G_ENGINE = 2" severity failure;
        assert G_ENGINE = 2 or not G_ARRAY report "G_ARRAY needs G_ENGINE = 2" severity failure;
        -- ROM offsets of the layer (v2)
        if G_ENGINE = 2 then
            if C_SHAPE.golden then
                rom_map_lookup(G_EXPORT & "/rom_map.txt", G_LAYER, v_w_off, v_b_off);
                if G_ARRAY then
                    rom_map_lookup16(G_EXPORT & "/rom_map.txt", G_LAYER, v_w_off);
                end if;
            else
                v_w_off := tiny_rom_off(G_LAYER).w;
                v_b_off := tiny_rom_off(G_LAYER).b;
                if G_ARRAY then
                    v_w_off := tiny_rom16_off(G_LAYER);
                end if;
            end if;
            v_w_cfg := to_unsigned(v_w_off, 32);
            v_b_cfg := v_b_off;
            case G_ROM_ERR is
                when 1 => v_w_cfg := v_w_cfg + 1;
                when 2 =>
                    if G_ARRAY then
                        v_b_cfg := v_b_off + 4;
                    else
                        v_b_cfg := v_b_off + 2;
                    end if;
                when 3 =>
                    if G_ARRAY then
                        v_b_cfg := v_b_off + 2;
                    else
                        v_b_cfg := v_b_off + 4;
                    end if;
                when 4 => v_w_cfg := (others => '1');
                when others => null;
            end case;
        end if;
        -- data
        if C_SHAPE.golden then
            load_i8(G_EXPORT & "/golden/" & G_FRAME & "/" & G_LAYER & "_in.mem", v_x_mem, v_n_x);
            if G_ENGINE = 2 then
                v_n_w := C_SHAPE.k * C_SHAPE.c * C_SHAPE.fy * C_SHAPE.fx;
                v_n_b := C_SHAPE.k;
                if G_ARRAY then
                    fetch_w16;
                else
                    for i in 0 to v_n_w - 1 loop
                        v_w_mem(i) := C_W_IMG(v_w_off + i);
                    end loop;
                end if;
                for i in 0 to v_n_b - 1 loop
                    v_b_mem(i) := C_B_IMG(v_b_off / 4 + i);
                end loop;
            else
                load_i8(G_EXPORT & "/" & G_LAYER & "_w.mem", v_w_mem, v_n_w);
                load_i32(G_EXPORT & "/" & G_LAYER & "_b.mem", v_b_mem, v_n_b);
            end if;
            load_i32(G_EXPORT & "/golden/" & G_FRAME & "/" & G_LAYER & "_acc.mem", v_exp_mem, v_n_exp);
            assert v_n_x = C_SHAPE.c * C_SHAPE.h * C_SHAPE.w report "input size " & integer'image(v_n_x) severity failure;
            assert v_n_w = C_SHAPE.k * C_SHAPE.c * C_SHAPE.fy * C_SHAPE.fx report "weight count " & integer'image(v_n_w) severity failure;
            assert v_n_b = C_SHAPE.k report "bias count " & integer'image(v_n_b) severity failure;
            assert v_n_exp = C_OUTS report "expected count " & integer'image(v_n_exp) severity failure;
            for i in 0 to v_n_exp - 1 loop
                v_exp_valid(i) := true;
            end loop;
        else
            make_data;
        end if;

        s_rst <= '1';
        for i in 1 to 3 loop
            tick;
        end loop;
        s_rst <= '0';
        tick;

        if C_BAD then
            v_exp_valid := (others => false); -- nothing may be written
        end if;

        for run in 1 to G_RUNS loop
            v_run := run;
            v_rd_count := 0; v_rd_x := 0; v_rd_w := 0; v_rd_b := 0; v_wr_count := 0;
            v_fill_next := C_IN_ADDR;
            v_wmask := (others => "0000");
            v_out_mem := (others => to_signed(-1, ACC_W));
            s_cfg.k <= C_SHAPE.k;
            s_cfg.c <= C_SHAPE.c;
            s_cfg.h <= C_SHAPE.h;
            s_cfg.w <= C_SHAPE.w;
            s_cfg.fy <= C_SHAPE.fy;
            s_cfg.fx <= C_SHAPE.fx;
            s_cfg.stride <= C_SHAPE.stride;
            s_cfg.pad <= C_SHAPE.pad;
            s_cfg.in_lanes <= C_SHAPE.inl;
            s_cfg.out_lanes <= C_SHAPE.outl;
            if G_ENGINE = 2 then
                s_cfg.w_base <= v_w_cfg;
                s_cfg.b_base <= to_unsigned(v_b_cfg, AXI_ADDR_W);
            end if;
            tick;
            s_start <= '1';
            tick;
            s_start <= '0';
            tick;
            check(s_busy = '1', "busy is not high one clock after start");

            v_cyc := 0;
            while s_done /= '1' loop
                tick;
                v_cyc := v_cyc + 1;
                if v_cyc > C_TERMS * 60 + 100000 then
                    fail("timeout, the engine did not finish");
                end if;
            end loop;
            -- the values read now are those of the clock in which o_done was high
            check(s_busy = '0', "busy is still high with done");
            check(v_rphase = 0 and v_wphase = 0 and not v_have_cmd and not v_have_data, "done while a transfer is pending");
            v_exp_err := (run = 1 and (G_ERR_RD > 0 or G_ERR_WR > 0)) or G_ROM_ERR > 0 or C_BAD;
            check((s_error = '1') = v_exp_err, "o_error is " & std_logic'image(s_error) & " in run " & integer'image(run));
            compare;
            if G_ENGINE = 2 then
                check(v_rd_w = 0, "weight reads " & integer'image(v_rd_w) & ", expected 0");
                check(v_rd_b = 0, "bias reads " & integer'image(v_rd_b) & ", expected 0");
            else
                check(v_rd_w = C_TERMS, "weight reads " & integer'image(v_rd_w) & ", expected " & integer'image(C_TERMS));
                check(v_rd_b = C_OUTS, "bias reads " & integer'image(v_rd_b) & ", expected " & integer'image(C_OUTS));
            end if;
            check(v_rd_x = C_X_EXP, "input beats " & integer'image(v_rd_x) & ", expected " & integer'image(C_X_EXP));
            check(v_wr_count = C_WR_EXP or (C_BAD and v_wr_count = 0), "write commands " & integer'image(v_wr_count) & ", expected " & integer'image(C_WR_EXP));
            check(to_integer(s_cycles) > C_TERMS or C_BAD or (G_WIN and not G_ARRAY and to_integer(s_cycles) > C_TERMS / TAPS)
                  or (G_ARRAY and to_integer(s_cycles) > C_TERMS / (TAPS * LANES)),
                  "o_cycles " & integer'image(to_integer(s_cycles)) & " is not above the MAC count");
            report G_LAYER & " run " & integer'image(run) & ": " & integer'image(v_wr_count) & " results, " & integer'image(v_rd_x) & " x, "
                   & integer'image(v_rd_w) & " w and " & integer'image(v_rd_b) & " bias reads, " & integer'image(to_integer(s_cycles))
                   & " cycles for " & integer'image(C_TERMS) & " MACs, error flag " & std_logic'image(s_error)
                   & ", input buffer " & boolean'image(C_USE_BUF);
            tick;
            check(s_done = '0' and s_error = '0', "o_done or o_error is longer than one clock");
            for i in 1 to 5 loop
                tick;
                check(s_busy = '0' and s_done = '0', "engine is not idle after done");
            end loop;
        end loop;

        report "errors: " & integer'image(v_errors);
        if v_errors > 0 then
            report "FAIL" severity failure;
        else
            report "PASS";
        end if;
        s_finished <= true;
        wait;
    end process ddr;

end architecture sim;
