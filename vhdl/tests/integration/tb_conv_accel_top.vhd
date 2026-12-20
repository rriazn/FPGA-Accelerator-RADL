-- Author: Roman Riazanov
-- end to end test of conv_accel_top: a testbench process plays the ARM and drives only the AXI4-Lite port,
-- the m_axi port goes to axi_mem_model (random ready, random latency, protocol checks that stop the simulation on any violation)
-- per run: write the layer registers, read some back, write CTRL.start, poll STATUS until done, read CYCLES,
-- compare the result region word by word and the AR and AW counts of the bus with the expectation
-- checks on the control path: reset values, start clears done and error, layer registers locked while busy,
-- STATUS.error after an injected SLVERR (G_ERR as in tb_conv_engine_axi), done and error sticky until the next start
-- layers, data and memory map as in tb_conv_engine_axi (golden stem .. b3sc from G_EXPORT, or tiny_a .. tiny_e with random data)
-- G_ENGINE = 2 builds the top level with conv_engine_v2 and checks VERSION (0 for v1, 2 for v2); the weight and bias regions of
-- the model stay empty, W_BASE and B_BASE are written as ROM byte offsets, the bus must see no w or bias reads, G_ERR = 1 hits
-- the first input beat, G_ROM_ERR (1 to 4, as in tb_conv_engine_v1) expects STATUS.error with done and compares no values
-- Author: Olimjon Mirzayusupov (G_WIN, task 4.2, docs/plans/window-unroll.md): G_WIN = true (with G_ENGINE = 2 and G_XBUF)
-- tests v3: the fill comes in whole 128-bit words, a layer too big for the buffer reads one word per tap inside the input
-- and channel block, and a layer that v3 cannot run (tiny_f, tiny_g) must end with the error
-- flag and without any read or write
-- Author: Olimjon Mirzayusupov: the layers with a size of 0 or a kernel larger than the padded input (zero_c to flat_x) must end
-- like that in every version
-- Author: Olimjon Mirzayusupov (input buffer): G_XBUF = true (with G_ENGINE = 2) builds the top level with input_buf of
-- G_XBUF_BYTES; when the input fits, the AR count is that of the fill (commands of 256 beats from IN_BASE, split by the
-- master at 4 KB and AXI_MAX_BURST), otherwise the per-term x reads (DDR fallback)
-- Author: Roman Riazanov (G_ARRAY, task 4.3): G_ARRAY = true (with G_ENGINE = 2, G_XBUF and G_WIN) builds v4: VERSION reads 3,
-- W_BASE is a word index into w16_rom.mem, the AW count is ceil(K / 16) * OH * OW (one burst of 64 bytes per pixel), and the
-- layers that v4 refuses end with STATUS.error and without a read or a write (see tb_conv_engine_axi)
-- run from vhdl/ (GHDL, VHDL-2008):
-- ghdl -a --std=08 --workdir=<dir> ../build/export/quant_pkg.vhd src/camus_pkg.vhd tests/models/rom_image_pkg.vhd src/axi_pkg.vhd \
-- src/compute-engine/{layer_setup,loop_nest,addr_gen,mac_int8,pe_lane,window_gen,conv_core_v1,conv_core_v3,weight_rom,input_buf,conv_engine_v1,conv_engine_v2}.vhd \
-- src/interface/{axi_lite_regs,sync_fifo,axi_skid,axi_master_rd,axi_master_wr,axi_ddr_master}.vhd src/conv_accel_top.vhd \
-- tests/models/axi_mem_model_pkg.vhd tests/models/axi_mem_model_shared.vhd tests/models/axi_mem_model.vhd \
-- tests/integration/tb_conv_accel_top.vhd
-- ghdl -r --std=08 --workdir=<dir> tb_conv_accel_top -gG_LAYER=tiny_b
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use std.textio.all;

use work.camus_pkg.all;
use work.quant_pkg.all;
use work.rom_image_pkg.all;
use work.axi_pkg.all;
use work.axi_mem_model_pkg.all;
use work.axi_mem_model_shared.all;

entity tb_conv_accel_top is
    generic (
        G_ENGINE : natural range 1 to 2 := 1;
        G_ROM_ERR : natural range 0 to 4 := 0;
        G_LAYER : string := "tiny_a";
        G_FRAME : string := "f000";
        G_EXPORT : string := "../build/export";
        G_RUNS : positive := 2; -- runs on the same instance, error injection only in the first
        G_RD_LAT_MAX : natural := 3; -- model read latency, 0 to this many extra clocks
        G_WR_LAT_MAX : natural := 3; -- model write response latency
        G_READY_PCT : natural := 70; -- model AR/AW/W ready chance in percent
        G_ERR : natural := 0; -- 0 none, 1 SLVERR on the first weight beat, 2 on the first result beat (run 1)
        G_FIFO : positive := 8; -- engine result fifo
        G_SEED : positive := 1;
        G_XBUF : boolean := false; -- v2 with the input buffer
        G_XBUF_BYTES : positive := 262144; -- its capacity, a power of two
        G_WIN : boolean := false; -- v3: the 3x3 window core
        G_ARRAY : boolean := false -- v4: 16 output lanes
    );
end entity tb_conv_accel_top;

architecture sim of tb_conv_accel_top is
    constant C_PERIOD : time := 5 ns; -- 200 MHz
    constant C_IN_BASE : natural := 16#10000000#;
    constant C_W_BASE : natural := 16#20000000#;
    constant C_B_BASE : natural := 16#30000000#;
    constant C_OUT_BASE : natural := 16#40000000#;
    constant C_REGION : natural := 262144;
    constant C_MEM_SIZE : natural := C_REGION / 4; -- int32 words in the result region
    constant C_BEAT : natural := AXI_DATA_W / 8;
    constant C_ID_W : positive := 2;
    constant C_LITE_W : natural := 8;
    constant C_FILL : std_logic_vector(7 downto 0) := x"5A";
    constant C_MARGIN : natural := 256; -- bytes after the results that must stay untouched

    -- byte offsets of the register map, written out here on purpose so the testbench does not share them with the design
    constant A_CTRL : natural := 16#00#;
    constant A_STATUS : natural := 16#04#;
    constant A_C : natural := 16#08#;
    constant A_K : natural := 16#0C#;
    constant A_H : natural := 16#10#;
    constant A_W : natural := 16#14#;
    constant A_FY : natural := 16#18#;
    constant A_FX : natural := 16#1C#;
    constant A_STRIDE : natural := 16#20#;
    constant A_PAD : natural := 16#24#;
    constant A_IN_LANES : natural := 16#28#;
    constant A_OUT_LANES : natural := 16#2C#;
    constant A_IN_BASE : natural := 16#30#;
    constant A_W_BASE : natural := 16#34#;
    constant A_B_BASE : natural := 16#38#;
    constant A_OUT_BASE : natural := 16#3C#;
    constant A_CYCLES : natural := 16#40#;
    constant A_VERSION : natural := 16#44#;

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
        elsif name = "tiny_a" then return (5, 3, 7, 6, 3, 3, 1, 1, 1, 16, false);
        elsif name = "tiny_b" then return (18, 20, 6, 5, 3, 3, 2, 1, 16, 16, false);
        elsif name = "tiny_c" then return (3, 17, 5, 7, 1, 1, 2, 0, 16, 1, false);
        elsif name = "tiny_d" then return (2, 1, 4, 4, 3, 3, 1, 1, 1, 1, false);
        elsif name = "tiny_e" then return (4, 1, 5, 5, 1, 1, 1, 0, 1, 1, false);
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

    -- v2: ROM byte offsets (W_BASE, B_BASE) of the small layers, inside the network image on purpose (as in tb_conv_engine_v1)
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
    -- Author: Roman Riazanov (G_ARRAY): k blocks, AW per layer
    constant C_NBLK : natural := (C_SHAPE.k + LANES - 1) / LANES;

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
    function version return natural is
    begin
        if G_ARRAY then
            return 3;
        end if;
        return 2 * (G_ENGINE - 1);
    end function version;
    constant C_WR_EXP : natural := wr_exp;
    -- int32 words of the result layout, padding lanes included
    constant C_OUT_WORDS : natural := ((C_SHAPE.k + C_SHAPE.outl - 1) / C_SHAPE.outl) * C_OH * C_OW * C_SHAPE.outl;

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

    -- input buffer: bytes of the input layout, whether this layer runs from the buffer, the x beats the bus must carry
    constant C_X_BYTES : natural := ((C_SHAPE.c + C_SHAPE.inl - 1) / C_SHAPE.inl) * C_SHAPE.inl * C_SHAPE.h * C_SHAPE.w;
    constant C_USE_BUF : boolean := G_ENGINE = 2 and G_XBUF and C_X_BYTES <= G_XBUF_BYTES;
    -- the engine refuses the layer: every version an empty one, v3 also because of kernel or lanes
    -- Author: Roman Riazanov (G_ARRAY): v4 also out_lanes and a ROM error
    constant C_BAD : boolean := C_EMPTY or (G_WIN and (C_SHAPE.fy * C_SHAPE.fx > TAPS or (C_SHAPE.inl /= 1 and C_SHAPE.inl /= LANES)))
                                or (G_ARRAY and (C_SHAPE.outl /= LANES or G_ROM_ERR > 0));
    constant C_WORD_BEATS : positive := LANES / C_BEAT; -- beats of a 128-bit word

    -- AR bursts on the bus for the input: the fill (commands of up to 256 beats, split at 4 KB and AXI_MAX_BURST),
    -- or one single beat read per term
    function x_ars_exp return natural is
        variable v_addr, v_left, v_cmd, v_n, v_ars : natural;
    begin
        if C_BAD then
            return 0;
        elsif G_WIN and not C_USE_BUF then
            return k_win * ((C_SHAPE.c + C_SHAPE.inl - 1) / C_SHAPE.inl) * count_inside; -- one burst per word
        elsif not C_USE_BUF then
            return C_X_READS;
        end if;
        v_addr := C_IN_BASE;
        if G_WIN then
            v_left := (C_X_BYTES + LANES - 1) / LANES * C_WORD_BEATS;
        else
            v_left := (C_X_BYTES + C_BEAT - 1) / C_BEAT;
        end if;
        v_ars := 0;
        while v_left > 0 loop
            v_cmd := minimum(v_left, 256);
            v_left := v_left - v_cmd;
            while v_cmd > 0 loop
                v_n := minimum(v_cmd, minimum(AXI_MAX_BURST, (4096 - v_addr mod 4096) / C_BEAT));
                v_ars := v_ars + 1;
                v_addr := v_addr + v_n * C_BEAT;
                v_cmd := v_cmd - v_n;
            end loop;
        end loop;
        return v_ars;
    end function x_ars_exp;
    constant C_X_ARS : natural := x_ars_exp;

    -- SLVERR window of the model: the first weight beat (G_ERR = 1) or the first result beat (G_ERR = 2)
    function err_lo return natural is
    begin
        if G_ERR = 1 and G_ENGINE = 2 then
            return C_IN_BASE; -- v2 reads no weights, the first read is the first input beat
        elsif G_ERR = 1 then
            return C_W_BASE;
        elsif G_ERR = 2 then
            return C_OUT_BASE;
        end if;
        return 0;
    end function err_lo;
    constant C_ERR_LO : natural := err_lo;
    constant C_ERR_HI : natural := C_ERR_LO + C_BEAT * boolean'pos(G_ERR > 0);

    signal s_clk : std_logic := '0';
    signal s_aresetn : std_logic := '0';
    signal s_err_en : boolean := false;
    signal s_clk_cnt : natural := 0;

    -- AXI4-Lite port of the DUT
    signal s_awaddr, s_araddr : std_logic_vector(C_LITE_W-1 downto 0) := (others => '0');
    signal s_awvalid, s_awready, s_wvalid, s_wready, s_bvalid, s_bready : std_logic := '0';
    signal s_arvalid, s_arready, s_rvalid, s_rready : std_logic := '0';
    signal s_wdata, s_rdata : std_logic_vector(31 downto 0) := (others => '0');
    signal s_wstrb : std_logic_vector(3 downto 0) := (others => '0');
    signal s_bresp, s_rresp : std_logic_vector(1 downto 0);

    -- m_axi port of the DUT <-> axi_mem_model
    signal m_arid, m_rid, m_awid, m_bid : std_logic_vector(C_ID_W-1 downto 0);
    signal m_araddr, m_awaddr : std_logic_vector(AXI_ADDR_W-1 downto 0);
    signal m_arlen, m_awlen : std_logic_vector(7 downto 0);
    signal m_arsize, m_awsize, m_arprot, m_awprot : std_logic_vector(2 downto 0);
    signal m_arburst, m_awburst, m_rresp, m_bresp : std_logic_vector(1 downto 0);
    signal m_arcache, m_awcache, m_arqos, m_awqos : std_logic_vector(3 downto 0);
    signal m_arlock, m_awlock : std_logic;
    signal m_arvalid, m_arready, m_rlast, m_rvalid, m_rready : std_logic;
    signal m_awvalid, m_awready, m_wlast, m_wvalid, m_wready, m_bvalid, m_bready : std_logic;
    signal m_rdata, m_wdata : std_logic_vector(AXI_DATA_W-1 downto 0);
    signal m_wstrb : std_logic_vector(C_BEAT-1 downto 0);

    signal s_finished : boolean := false;
begin
    s_clk <= not s_clk after C_PERIOD / 2 when not s_finished;

    clk_count : process(s_clk)
    begin
        if rising_edge(s_clk) then
            s_clk_cnt <= s_clk_cnt + 1;
        end if;
    end process clk_count;

    dut : entity work.conv_accel_top
        generic map (
            G_LITE_ADDR_W => C_LITE_W,
            G_ID_W => C_ID_W,
            G_FIFO_DEPTH => G_FIFO,
            G_ENGINE => G_ENGINE,
            G_W_INIT => G_EXPORT & "/w_rom.mem",
            G_B_INIT => G_EXPORT & "/b_rom.mem",
            G_W_BYTES => W_ROM_BYTES,
            G_B_WORDS => B_ROM_WORDS,
            G_XBUF => G_XBUF,
            G_XBUF_BYTES => G_XBUF_BYTES,
            G_WIN => G_WIN,
            G_ARRAY => G_ARRAY,
            G_W16_INIT => G_EXPORT & "/w16_rom.mem",
            G_W16_WORDS => W16_ROM_WORDS
        )
        port map (
            aclk => s_clk, aresetn => s_aresetn,
            s_axi_awaddr => s_awaddr, s_axi_awvalid => s_awvalid, s_axi_awready => s_awready,
            s_axi_wdata => s_wdata, s_axi_wstrb => s_wstrb, s_axi_wvalid => s_wvalid, s_axi_wready => s_wready,
            s_axi_bresp => s_bresp, s_axi_bvalid => s_bvalid, s_axi_bready => s_bready,
            s_axi_araddr => s_araddr, s_axi_arvalid => s_arvalid, s_axi_arready => s_arready,
            s_axi_rdata => s_rdata, s_axi_rresp => s_rresp, s_axi_rvalid => s_rvalid, s_axi_rready => s_rready,
            m_axi_arid => m_arid, m_axi_araddr => m_araddr, m_axi_arlen => m_arlen, m_axi_arsize => m_arsize,
            m_axi_arburst => m_arburst, m_axi_arlock => m_arlock, m_axi_arcache => m_arcache, m_axi_arprot => m_arprot,
            m_axi_arqos => m_arqos, m_axi_arvalid => m_arvalid, m_axi_arready => m_arready,
            m_axi_rid => m_rid, m_axi_rdata => m_rdata, m_axi_rresp => m_rresp, m_axi_rlast => m_rlast,
            m_axi_rvalid => m_rvalid, m_axi_rready => m_rready,
            m_axi_awid => m_awid, m_axi_awaddr => m_awaddr, m_axi_awlen => m_awlen, m_axi_awsize => m_awsize,
            m_axi_awburst => m_awburst, m_axi_awlock => m_awlock, m_axi_awcache => m_awcache, m_axi_awprot => m_awprot,
            m_axi_awqos => m_awqos, m_axi_awvalid => m_awvalid, m_axi_awready => m_awready,
            m_axi_wdata => m_wdata, m_axi_wstrb => m_wstrb, m_axi_wlast => m_wlast, m_axi_wvalid => m_wvalid,
            m_axi_wready => m_wready,
            m_axi_bid => m_bid, m_axi_bresp => m_bresp, m_axi_bvalid => m_bvalid, m_axi_bready => m_bready
        );

    u_mem : entity work.axi_mem_model
        generic map (
            G_DATA_W => AXI_DATA_W,
            G_ID_W => C_ID_W,
            G_ADDR_W => AXI_ADDR_W,
            G_MAX_BURST => AXI_MAX_BURST,
            G_REGION_BYTES => C_REGION,
            G_BASE_0 => C_IN_BASE,
            G_BASE_1 => C_W_BASE,
            G_BASE_2 => C_B_BASE,
            G_BASE_3 => C_OUT_BASE,
            G_READY_PCT => G_READY_PCT,
            G_RD_LAT_MAX => G_RD_LAT_MAX,
            G_WR_LAT_MAX => G_WR_LAT_MAX,
            G_REORDER => true,
            G_ACCEPT => 8,
            G_ERR_ADDR_LO => C_ERR_LO,
            G_ERR_ADDR_HI => C_ERR_HI,
            G_SEED => G_SEED
        )
        port map (
            i_clk => s_clk, i_rst => not s_aresetn, i_err_en => s_err_en,
            s_axi_arid => m_arid, s_axi_araddr => m_araddr, s_axi_arlen => m_arlen, s_axi_arsize => m_arsize,
            s_axi_arburst => m_arburst, s_axi_arlock => m_arlock, s_axi_arcache => m_arcache, s_axi_arprot => m_arprot,
            s_axi_arqos => m_arqos, s_axi_arvalid => m_arvalid, s_axi_arready => m_arready,
            s_axi_rid => m_rid, s_axi_rdata => m_rdata, s_axi_rresp => m_rresp, s_axi_rlast => m_rlast,
            s_axi_rvalid => m_rvalid, s_axi_rready => m_rready,
            s_axi_awid => m_awid, s_axi_awaddr => m_awaddr, s_axi_awlen => m_awlen, s_axi_awsize => m_awsize,
            s_axi_awburst => m_awburst, s_axi_awlock => m_awlock, s_axi_awcache => m_awcache, s_axi_awprot => m_awprot,
            s_axi_awqos => m_awqos, s_axi_awvalid => m_awvalid, s_axi_awready => m_awready,
            s_axi_wdata => m_wdata, s_axi_wstrb => m_wstrb, s_axi_wlast => m_wlast, s_axi_wvalid => m_wvalid,
            s_axi_wready => m_wready,
            s_axi_bid => m_bid, s_axi_bresp => m_bresp, s_axi_bvalid => m_bvalid, s_axi_bready => m_bready
        );

    main : process
        type t_i8_mem is array (0 to C_MEM_SIZE - 1) of act_t;
        type t_i32_mem is array (0 to C_MEM_SIZE - 1) of acc_t;
        type t_bool_mem is array (0 to C_MEM_SIZE - 1) of boolean;
        variable v_x_mem, v_w_mem : t_i8_mem := (others => (others => '0'));
        variable v_b_mem, v_exp_mem : t_i32_mem := (others => (others => '0'));
        variable v_exp_valid : t_bool_mem := (others => false);
        variable v_n_x, v_n_w, v_n_b, v_n_exp : natural := 0;

        variable v_seed1, v_seed2 : positive := 5;
        variable v_errors : natural := 0;
        variable v_run : natural := 0;
        variable v_exp_err : boolean;
        variable v_ar0, v_aw0, v_b0, v_t0 : natural;
        variable v_val : std_logic_vector(31 downto 0);
        -- v2: ROM offsets of the layer, and the W_BASE and B_BASE written to the registers (differ with G_ROM_ERR)
        variable v_w_off, v_b_off, v_b_cfg : natural := 0;
        variable v_w_cfg : unsigned(31 downto 0) := (others => '0');

        -- the ROM image of export.py, the reference of v2 reads its weights and bias from here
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

        procedure clocks(n : natural) is
        begin
            for i in 1 to n loop
                wait until rising_edge(s_clk);
            end loop;
        end procedure clocks;

        -- AXI4-Lite write as the PS does it: AW and W together, a random gap before and before BREADY
        procedure lite_write(addr : natural; data : std_logic_vector(31 downto 0)) is
        begin
            clocks(rnd(0, 3));
            s_awaddr <= std_logic_vector(to_unsigned(addr, C_LITE_W));
            s_awvalid <= '1';
            s_wdata <= data;
            s_wstrb <= "1111";
            s_wvalid <= '1';
            loop
                wait until rising_edge(s_clk);
                exit when s_awready = '1' and s_wready = '1';
            end loop;
            s_awvalid <= '0';
            s_wvalid <= '0';
            clocks(rnd(0, 3));
            s_bready <= '1';
            loop
                wait until rising_edge(s_clk);
                exit when s_bvalid = '1';
            end loop;
            check(s_bresp = "00", "write response is not OKAY");
            s_bready <= '0';
        end procedure lite_write;

        procedure lite_read(addr : natural; data : out std_logic_vector(31 downto 0)) is
        begin
            clocks(rnd(0, 3));
            s_araddr <= std_logic_vector(to_unsigned(addr, C_LITE_W));
            s_arvalid <= '1';
            loop
                wait until rising_edge(s_clk);
                exit when s_arready = '1';
            end loop;
            s_arvalid <= '0';
            clocks(rnd(0, 3));
            s_rready <= '1';
            loop
                wait until rising_edge(s_clk);
                exit when s_rvalid = '1';
            end loop;
            check(s_rresp = "00", "read response is not OKAY");
            data := s_rdata;
            s_rready <= '0';
        end procedure lite_read;

        procedure expect_reg(addr : natural; exp : natural; name : string) is
            variable v : std_logic_vector(31 downto 0);
        begin
            lite_read(addr, v);
            check(unsigned(v) = to_unsigned(exp, 32), name & ": read " & integer'image(to_integer(unsigned(v)))
                  & ", expected " & integer'image(exp));
        end procedure expect_reg;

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

        -- Author: Roman Riazanov (G_ARRAY): the weights of the layer from the 16 lane image, as in tb_conv_engine_v1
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

        -- random data and a reference convolution for the small layers (as in tb_conv_engine_axi)
        procedure make_data is
            variable v_acc : integer;
            variable v_iy, v_ix, v_nblk_in : natural;
        begin
            v_nblk_in := (C_SHAPE.c + C_SHAPE.inl - 1) / C_SHAPE.inl;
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
                                    v_iy := oy * C_SHAPE.stride + fy;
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
        end procedure make_data;

        -- input, weights and bias into the model memory, little endian
        procedure preload is
        begin
            for i in 0 to v_n_x - 1 loop
                mem_write(to_unsigned(C_IN_BASE + i, 32), std_logic_vector(v_x_mem(i)));
            end loop;
            -- v2 keeps weights and bias in the ROM, the model regions stay empty
            if G_ENGINE = 1 then
                for i in 0 to v_n_w - 1 loop
                    mem_write(to_unsigned(C_W_BASE + i, 32), std_logic_vector(v_w_mem(i)));
                end loop;
                for i in 0 to v_n_b - 1 loop
                    mem_write(to_unsigned(C_B_BASE + 4 * i, 32), std_logic_vector(v_b_mem(i)));
                end loop;
            end if;
        end procedure preload;

        -- the result region and a margin after it get the fill byte before a run
        procedure fill_results is
        begin
            for i in 0 to 4 * C_OUT_WORDS + C_MARGIN - 1 loop
                mem_write(to_unsigned(C_OUT_BASE + i, 32), C_FILL);
            end loop;
        end procedure fill_results;

        -- every result word as expected, every other word and the margin still filled
        procedure compare is
            variable v_word : std_logic_vector(31 downto 0);
            variable v_byte : std_logic_vector(7 downto 0);
            variable v_skip : boolean;
        begin
            for i in 0 to C_OUT_WORDS - 1 loop
                mem_read(to_unsigned(C_OUT_BASE + 4 * i, 32), v_word);
                -- in the run with a write error the words of the erroring beat are not written by the model
                v_skip := v_run = 1 and G_ERR = 2 and C_OUT_BASE + 4 * i < C_ERR_HI;
                if v_skip then
                    null;
                elsif v_exp_valid(i) and G_ROM_ERR > 0 then
                    check(v_word /= C_FILL & C_FILL & C_FILL & C_FILL, "result " & integer'image(i) & " was not written");
                elsif v_exp_valid(i) then
                    check(signed(v_word) = v_exp_mem(i), "result " & integer'image(i) & ": got " & integer'image(to_integer(signed(v_word)))
                          & ", expected " & integer'image(to_integer(v_exp_mem(i))));
                else
                    check(v_word = C_FILL & C_FILL & C_FILL & C_FILL, "word " & integer'image(i) & " was written but is not a result");
                end if;
            end loop;
            for i in 0 to C_MARGIN - 1 loop
                mem_read(to_unsigned(C_OUT_BASE + 4 * C_OUT_WORDS + i, 32), v_byte);
                check(v_byte = C_FILL, "byte " & integer'image(i) & " after the results was written");
            end loop;
        end procedure compare;

        -- the layer registers as the ARM driver writes them
        procedure program_layer is
        begin
            lite_write(A_C, std_logic_vector(to_unsigned(C_SHAPE.c, 32)));
            lite_write(A_K, std_logic_vector(to_unsigned(C_SHAPE.k, 32)));
            lite_write(A_H, std_logic_vector(to_unsigned(C_SHAPE.h, 32)));
            lite_write(A_W, std_logic_vector(to_unsigned(C_SHAPE.w, 32)));
            lite_write(A_FY, std_logic_vector(to_unsigned(C_SHAPE.fy, 32)));
            lite_write(A_FX, std_logic_vector(to_unsigned(C_SHAPE.fx, 32)));
            lite_write(A_STRIDE, std_logic_vector(to_unsigned(C_SHAPE.stride, 32)));
            lite_write(A_PAD, std_logic_vector(to_unsigned(C_SHAPE.pad, 32)));
            lite_write(A_IN_LANES, std_logic_vector(to_unsigned(C_SHAPE.inl, 32)));
            lite_write(A_OUT_LANES, std_logic_vector(to_unsigned(C_SHAPE.outl, 32)));
            lite_write(A_IN_BASE, std_logic_vector(to_unsigned(C_IN_BASE, 32)));
            if G_ENGINE = 2 then
                lite_write(A_W_BASE, std_logic_vector(v_w_cfg));
                lite_write(A_B_BASE, std_logic_vector(to_unsigned(v_b_cfg, 32)));
            else
                lite_write(A_W_BASE, std_logic_vector(to_unsigned(C_W_BASE, 32)));
                lite_write(A_B_BASE, std_logic_vector(to_unsigned(C_B_BASE, 32)));
            end if;
            lite_write(A_OUT_BASE, std_logic_vector(to_unsigned(C_OUT_BASE, 32)));
        end procedure program_layer;
    begin
        assert 4 * C_OUT_WORDS + C_MARGIN <= C_REGION report "the result layout does not fit the result region" severity failure;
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
        preload;

        s_aresetn <= '0';
        clocks(4);
        s_aresetn <= '1';
        clocks(2);

        -- reset values
        expect_reg(A_STATUS, 0, "STATUS after reset");
        expect_reg(A_C, 0, "C after reset");
        expect_reg(A_OUT_BASE, 0, "OUT_BASE after reset");
        expect_reg(A_CYCLES, 0, "CYCLES after reset");
        expect_reg(A_VERSION, version, "VERSION");
        lite_write(A_VERSION, x"FFFFFFFF");
        expect_reg(A_VERSION, version, "VERSION is read only");

        if C_BAD then
            v_exp_valid := (others => false); -- nothing may be written
        end if;

        for run in 1 to G_RUNS loop
            v_run := run;
            fill_results;
            v_ar0 := axi_stats.get(ST_AR);
            v_aw0 := axi_stats.get(ST_AW);
            v_b0 := axi_stats.get(ST_B);
            s_err_en <= run = 1 and G_ERR > 0;
            v_exp_err := (run = 1 and G_ERR > 0) or G_ROM_ERR > 0 or C_BAD;

            if run > 1 and (G_ERR > 0 or G_ROM_ERR > 0) then
                -- the error of the previous run is still sticky before the new start
                lite_read(A_STATUS, v_val);
                check(v_val(2) = '1' and v_val(1) = '1', "run " & integer'image(run) & ": done and error are not sticky");
            end if;

            program_layer;
            expect_reg(A_C, C_SHAPE.c, "C readback");
            expect_reg(A_K, C_SHAPE.k, "K readback");
            expect_reg(A_STRIDE, C_SHAPE.stride, "STRIDE readback");
            expect_reg(A_IN_LANES, C_SHAPE.inl, "IN_LANES readback");
            expect_reg(A_IN_BASE, C_IN_BASE, "IN_BASE readback");
            if G_ENGINE = 2 then
                lite_read(A_W_BASE, v_val);
                check(v_val = std_logic_vector(v_w_cfg), "W_BASE readback");
                expect_reg(A_B_BASE, v_b_cfg, "B_BASE readback");
            end if;
            expect_reg(A_OUT_BASE, C_OUT_BASE, "OUT_BASE readback");

            lite_write(A_CTRL, x"00000001");
            lite_read(A_STATUS, v_val);
            -- a refused layer is done before the first status read
            check(v_val(0) = '1' or C_BAD, "busy is not set after start");
            check((v_val(1) = '0' and v_val(2) = '0') or C_BAD, "start did not clear done and error");
            lite_read(A_CTRL, v_val);
            check(v_val = x"00000000", "CTRL does not read 0");

            -- a layer register write while busy is answered with OKAY and ignored
            if not C_BAD then
                lite_write(A_C, x"00000063");
            end if;

            v_t0 := s_clk_cnt;
            loop
                lite_read(A_STATUS, v_val);
                exit when v_val(1) = '1';
                if s_clk_cnt - v_t0 > C_TERMS * 3 * (12 + G_RD_LAT_MAX) + 100000 then
                    fail("timeout, STATUS.done did not rise");
                end if;
            end loop;
            check(v_val(0) = '0', "busy is still high with done");
            check((v_val(2) = '1') = v_exp_err, "STATUS.error is " & std_logic'image(v_val(2)) & " in run " & integer'image(run));
            check(axi_stats.get(ST_B) - v_b0 = axi_stats.get(ST_AW) - v_aw0, "done before every write response was taken");

            lite_read(A_CYCLES, v_val);
            check(unsigned(v_val) >= C_TERMS or C_BAD or (G_WIN and not G_ARRAY and unsigned(v_val) >= C_TERMS / TAPS)
                  or (G_ARRAY and unsigned(v_val) >= C_TERMS / (TAPS * LANES)), "CYCLES " & integer'image(to_integer(unsigned(v_val))) & " is below the MAC count");
            expect_reg(A_C, C_SHAPE.c, "C after the ignored write");
            lite_read(A_STATUS, v_val);
            check(v_val(1) = '1' and v_val(0) = '0', "done is not sticky");

            compare;
            if G_ENGINE = 2 then
                check(axi_stats.get(ST_AR) - v_ar0 = C_X_ARS,
                      "AR count " & integer'image(axi_stats.get(ST_AR) - v_ar0) & ", expected " & integer'image(C_X_ARS));
            else
                check(axi_stats.get(ST_AR) - v_ar0 = C_X_READS + C_TERMS + C_OUTS,
                      "AR count " & integer'image(axi_stats.get(ST_AR) - v_ar0) & ", expected " & integer'image(C_X_READS + C_TERMS + C_OUTS));
            end if;
            check(axi_stats.get(ST_AW) - v_aw0 = C_WR_EXP or (C_BAD and axi_stats.get(ST_AW) = v_aw0),
                  "AW count " & integer'image(axi_stats.get(ST_AW) - v_aw0) & ", expected " & integer'image(C_WR_EXP));
            report G_LAYER & " run " & integer'image(run) & " (" & integer'image(AXI_DATA_W) & " bit): "
                   & integer'image(C_OUTS) & " results, " & integer'image(C_TERMS) & " MACs, error flag " & std_logic'image(v_val(2));
            s_err_en <= false;
            clocks(5);
        end loop;

        check(axi_stats.get(ST_VIOLATION) = 0, "AXI protocol violations: " & integer'image(axi_stats.get(ST_VIOLATION)));
        report "errors: " & integer'image(v_errors) & ", model: AR " & integer'image(axi_stats.get(ST_AR))
               & ", AW " & integer'image(axi_stats.get(ST_AW)) & ", R errors " & integer'image(axi_stats.get(ST_R_ERR))
               & ", B errors " & integer'image(axi_stats.get(ST_B_ERR));
        if v_errors > 0 then
            report "FAIL" severity failure;
        else
            report "PASS";
        end if;
        s_finished <= true;
        wait;
    end process main;

end architecture sim;
