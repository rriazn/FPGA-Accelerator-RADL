-- Author: Olimjon Mirzayusupov
-- integration test: different layers one after the other on one conv_engine_v2, without a reset in between, over axi_ddr_master
-- and axi_mem_model; the other testbenches repeat one layer, so they cannot see state that one layer leaves for the next
-- (docs/plans/window-unroll.md); every layer starts two clocks after the done of the one before
-- G_GOLDEN = false: the small layers of tb_conv_engine_axi, in an order that changes kernel, lanes, stride and buffer use
-- G_GOLDEN = true: the nine golden layers of frame G_FRAME against <layer>_acc.mem, small layers in between, the stem at both ends
-- with G_WIN (v3) some steps must be refused: 5x5 kernel (tiny_f), 4 input lanes (tiny_g), input base not beat aligned; v2 and
-- 4.1 run them; every version must refuse a size of 0 and a kernel larger than the padded input (zero_c to flat_x, only with
-- G_GOLDEN = false), one_px has a kernel exactly as large and must run
-- a small G_XBUF_BYTES makes layers from DDR and layers from the buffer follow each other
-- Author: Roman Riazanov (G_ARRAY, task 4.3): G_ARRAY = true (with G_XBUF and G_WIN) runs v4 with a list of layers that has
-- out_lanes 16 layers, c1k20 (two k blocks) among them, and refused ones in between: out_lanes 1 (tiny_c), a 5x5 kernel
-- (tiny_f), an input base that is not beat aligned, a size of 0 (zero_k); W_BASE is a word index into w16_rom.mem, the
-- writes are one burst of 64 bytes per pixel
-- checks per layer: o_error only for a refused layer, which must also leave the bus alone; every result word, nothing else
-- written; one write per result; the input beats are those of the buffer fill exactly when the layer fits the buffer
-- run from vhdl/ (GHDL, VHDL-2008, the LLVM/GCC backend needs -e): file list as in tb_conv_engine_axi, then
-- ghdl -e --std=08 --workdir=<dir> tb_layer_sequence
-- ghdl -r --std=08 --workdir=<dir> tb_layer_sequence -gG_XBUF=true -gG_WIN=true -gG_XBUF_BYTES=128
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

entity tb_layer_sequence is
    generic (
        G_GOLDEN : boolean := false;
        G_FRAME : string := "f000";
        G_EXPORT : string := "../build/export";
        G_XBUF : boolean := false;
        G_XBUF_BYTES : positive := 262144;
        G_WIN : boolean := false;
        G_ARRAY : boolean := false; -- v4: 16 output lanes
        G_RD_LAT_MAX : natural := 3; -- model read latency, 0 to this many extra clocks
        G_WR_LAT_MAX : natural := 3; -- model write response latency
        G_READY_PCT : natural := 70; -- model AR/AW/W ready chance in percent
        G_SEED : positive := 1
    );
end entity tb_layer_sequence;

architecture sim of tb_layer_sequence is
    constant C_PERIOD : time := 5 ns; -- 200 MHz
    constant C_IN_BASE : natural := 16#10000000#;
    constant C_OUT_BASE : natural := 16#40000000#;
    constant C_REGION : natural := 262144;
    constant C_WORDS : natural := C_REGION / 4; -- int32 words in the result region
    constant C_MARGIN : natural := 64; -- words after the results that must stay untouched
    constant C_BEAT : natural := AXI_DATA_W / 8;
    constant C_ID_W : positive := 2;
    constant C_FILL : std_logic_vector(31 downto 0) := x"5A5A5A5A";

    type shape_t is record
        k, c, h, w, fy, fx, stride, pad, inl, outl : natural;
        golden : boolean;
        w_off, b_off : natural; -- ROM byte offsets of the small layers, those of the golden layers come from rom_map.txt
    end record;

    -- shapes and ROM offsets as in tb_conv_engine_axi
    function get_shape(name : string) return shape_t is
    begin
        if name = "stem  " then return (16, 1, 112, 112, 3, 3, 2, 1, 1, 16, true, 0, 0);
        elsif name = "b1c1  " then return (16, 16, 56, 56, 3, 3, 1, 1, 16, 16, true, 0, 0);
        elsif name = "b1c2  " then return (16, 16, 56, 56, 3, 3, 1, 1, 16, 16, true, 0, 0);
        elsif name = "b2c1  " then return (32, 16, 56, 56, 3, 3, 2, 1, 16, 16, true, 0, 0);
        elsif name = "b2c2  " then return (32, 32, 28, 28, 3, 3, 1, 1, 16, 16, true, 0, 0);
        elsif name = "b2sc  " then return (32, 16, 56, 56, 1, 1, 2, 0, 16, 16, true, 0, 0);
        elsif name = "b3c1  " then return (64, 32, 28, 28, 3, 3, 2, 1, 16, 16, true, 0, 0);
        elsif name = "b3c2  " then return (64, 64, 14, 14, 3, 3, 1, 1, 16, 16, true, 0, 0);
        elsif name = "b3sc  " then return (64, 32, 28, 28, 1, 1, 2, 0, 16, 16, true, 0, 0);
        elsif name = "tiny_a" then return (5, 3, 7, 6, 3, 3, 1, 1, 1, 16, false, 0, 0);
        elsif name = "tiny_b" then return (18, 20, 6, 5, 3, 3, 2, 1, 16, 16, false, W_ROM_BYTES - 18 * 20 * 9, 4 * (B_ROM_WORDS - 18));
        elsif name = "tiny_c" then return (3, 17, 5, 7, 1, 1, 2, 0, 16, 1, false, 12345, 4 * 77);
        elsif name = "tiny_d" then return (2, 1, 4, 4, 3, 3, 1, 1, 1, 1, false, 1, 4);
        elsif name = "tiny_e" then return (4, 1, 5, 5, 1, 1, 1, 0, 1, 1, false, 40000, 4 * 300);
        elsif name = "tiny_f" then return (2, 3, 7, 7, 5, 5, 1, 2, 16, 16, false, 20000, 4 * 10);
        elsif name = "tiny_g" then return (2, 6, 5, 5, 3, 3, 1, 1, 4, 16, false, 30001, 4 * 20);
        elsif name = "tiny_h" then return (2, 1, 4, 5, 3, 3, 1, 1, 1, 16, false, 35003, 4 * 40);
        elsif name = "zero_c" then return (2, 0, 4, 4, 3, 3, 1, 1, 1, 16, false, 0, 0);
        elsif name = "zero_k" then return (0, 2, 4, 4, 3, 3, 1, 1, 1, 16, false, 0, 0);
        elsif name = "zero_h" then return (2, 1, 0, 4, 3, 3, 1, 2, 1, 16, false, 0, 0);
        elsif name = "zero_w" then return (2, 1, 4, 0, 3, 3, 1, 2, 1, 16, false, 0, 0);
        elsif name = "flat_y" then return (2, 1, 1, 5, 3, 3, 1, 0, 1, 16, false, 0, 0);
        elsif name = "flat_x" then return (2, 1, 5, 1, 3, 3, 1, 0, 1, 16, false, 0, 0);
        elsif name = "one_px" then return (2, 1, 1, 1, 3, 3, 1, 1, 1, 16, false, 50001, 4 * 50);
        elsif name = "c1k20 " then return (20, 1, 6, 6, 3, 3, 1, 1, 1, 16, false, 60001, 4 * 60);
        end if;
        report "unknown layer " & name severity failure;
        return (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, false, 0, 0);
    end function get_shape;

    -- Author: Roman Riazanov (G_ARRAY): word index of a small layer in w16_rom.mem, tiny_b ends on the last word
    function w16_off(name : string) return natural is
    begin
        if name = "tiny_a" then return 0;
        elsif name = "tiny_b" then return W16_ROM_WORDS - 40;
        elsif name = "tiny_f" then return 100;
        elsif name = "tiny_g" then return 200;
        elsif name = "tiny_h" then return 300;
        elsif name = "c1k20 " then return 400;
        elsif name = "one_px" then return 500;
        end if;
        return 0; -- refused, the offset does not matter
    end function w16_off;

    type step_t is record
        name : string(1 to 6);
        off : natural; -- bytes added to the input base
    end record;
    type step_vec is array (natural range <>) of step_t;

    function steps return step_vec is
        constant C_SMALL : step_vec := (
            ("tiny_b", 0), ("tiny_f", 0), ("tiny_a", 0), ("tiny_c", 0), ("tiny_d", 0), ("tiny_g", 0), ("tiny_h", 0),
            ("tiny_b", 3), ("tiny_e", 0), ("tiny_b", 8), ("tiny_a", 8), ("tiny_c", 0), ("tiny_e", 0), ("tiny_b", 0),
            ("zero_c", 0), ("tiny_a", 0), ("zero_k", 0), ("zero_h", 0), ("one_px", 0), ("zero_w", 0), ("tiny_b", 0), ("flat_y", 0),
            ("flat_x", 0), ("tiny_d", 0));
        constant C_GOLDEN : step_vec := (
            ("stem  ", 0), ("tiny_f", 0), ("b1c1  ", 0), ("b2sc  ", 0), ("tiny_b", 3), ("b1c2  ", 0), ("b2c1  ", 0),
            ("tiny_g", 0), ("b2c2  ", 0), ("b3sc  ", 0), ("b3c1  ", 0), ("tiny_c", 0), ("b3c2  ", 0), ("stem  ", 0));
        constant C_ARRAY : step_vec := (
            ("tiny_b", 0), ("tiny_a", 0), ("tiny_c", 0), ("c1k20 ", 0), ("tiny_h", 0), ("tiny_b", 3), ("tiny_f", 0), ("one_px", 0),
            ("tiny_a", 8), ("tiny_b", 0), ("zero_k", 0), ("c1k20 ", 0), ("tiny_a", 0), ("tiny_b", 0));
    begin
        if G_ARRAY and not G_GOLDEN then
            return C_ARRAY;
        elsif G_GOLDEN then
            return C_GOLDEN;
        end if;
        return C_SMALL;
    end function steps;
    constant C_STEPS : step_vec := steps;

    signal s_clk, s_rst, s_start : std_logic := '0';
    signal s_cfg : layer_cfg_t := (
        c => 1, k => 1, h => 1, w => 1, fy => 1, fx => 1, stride => 1, pad => 0,
        in_lanes => 16, out_lanes => 16,
        in_base => to_unsigned(C_IN_BASE, AXI_ADDR_W), w_base => (others => '0'),
        b_base => (others => '0'), out_base => to_unsigned(C_OUT_BASE, AXI_ADDR_W));
    signal s_busy, s_done, s_error : std_logic;
    signal s_cycles : unsigned(31 downto 0);

    -- engine <-> axi_ddr_master
    signal s_rd_cmd_valid, s_rd_cmd_ready : std_logic;
    signal s_rd_cmd_addr : unsigned(AXI_ADDR_W-1 downto 0);
    signal s_rd_cmd_len : unsigned(7 downto 0);
    signal s_rd_rsp_valid, s_rd_rsp_ready, s_rd_rsp_last, s_rd_rsp_error : std_logic;
    signal s_rd_rsp_data : std_logic_vector(AXI_DATA_W-1 downto 0);
    signal s_wr_cmd_valid, s_wr_cmd_ready, s_wr_data_valid, s_wr_data_ready, s_wr_last : std_logic;
    signal s_wr_cmd_addr : unsigned(AXI_ADDR_W-1 downto 0);
    signal s_wr_cmd_len : unsigned(7 downto 0);
    signal s_wr_data : std_logic_vector(AXI_DATA_W-1 downto 0);
    signal s_wr_strb : std_logic_vector(C_BEAT-1 downto 0);
    signal s_wr_done, s_wr_error : std_logic;

    -- axi_ddr_master <-> axi_mem_model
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

    u_engine : entity work.conv_engine_v2
        generic map (
            G_FIFO_DEPTH => 8,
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

    -- the engine's ports map name for name; the single read stream uses element 0 of the per-stream vectors
    u_link : entity work.axi_ddr_master
        generic map (
            G_N_RD => 1,
            G_ID_W => C_ID_W,
            G_DATA_W => AXI_DATA_W
        )
        port map (
            i_clk => s_clk, i_rst => s_rst,
            i_rd_cmd_valid(0) => s_rd_cmd_valid, o_rd_cmd_ready(0) => s_rd_cmd_ready,
            i_rd_cmd_addr => s_rd_cmd_addr, i_rd_cmd_len => s_rd_cmd_len,
            o_rd_rsp_valid(0) => s_rd_rsp_valid, i_rd_rsp_ready(0) => s_rd_rsp_ready, o_rd_rsp_data => s_rd_rsp_data,
            o_rd_rsp_last(0) => s_rd_rsp_last, o_rd_rsp_error(0) => s_rd_rsp_error,
            i_wr_cmd_valid => s_wr_cmd_valid, o_wr_cmd_ready => s_wr_cmd_ready,
            i_wr_cmd_addr => s_wr_cmd_addr, i_wr_cmd_len => s_wr_cmd_len,
            i_wr_data_valid => s_wr_data_valid, o_wr_data_ready => s_wr_data_ready,
            i_wr_data => s_wr_data, i_wr_strb => s_wr_strb, i_wr_last => s_wr_last,
            o_wr_done => s_wr_done, o_wr_error => s_wr_error,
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
            G_BASE_1 => 16#20000000#, -- not used, the weights and the bias are in the ROM
            G_BASE_2 => 16#30000000#,
            G_BASE_3 => C_OUT_BASE,
            G_READY_PCT => G_READY_PCT,
            G_RD_LAT_MAX => G_RD_LAT_MAX,
            G_WR_LAT_MAX => G_WR_LAT_MAX,
            G_REORDER => true,
            G_ACCEPT => 8,
            G_ERR_ADDR_LO => 0,
            G_ERR_ADDR_HI => 0,
            G_SEED => G_SEED
        )
        port map (
            i_clk => s_clk, i_rst => s_rst, i_err_en => false,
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
        type i8_mem is array (0 to C_REGION - 1) of act_t;
        type i32_mem is array (0 to C_WORDS - 1) of acc_t;
        type bool_mem is array (0 to C_WORDS - 1) of boolean;
        constant C_W_IMG : i8_vec := read_i8_mem(G_EXPORT & "/w_rom.mem", W_ROM_BYTES);
        constant C_B_IMG : i32_vec := read_i32_mem(G_EXPORT & "/b_rom.mem", B_ROM_WORDS);
        -- Author: Roman Riazanov (G_ARRAY): the 16 lane image of v4, a dummy word otherwise
        impure function img_w16 return w16_vec is
        begin
            if G_ARRAY then
                return read_w16_mem(G_EXPORT & "/w16_rom.mem", W16_ROM_WORDS);
            end if;
            return (0 => (others => '0'));
        end function img_w16;
        constant C_W16_IMG : w16_vec := img_w16;
        variable v_x : i8_mem;
        variable v_exp : i32_mem;
        variable v_valid : bool_mem; -- this word is a result
        variable v_seed1, v_seed2 : positive := G_SEED;
        variable v_errors, v_total : natural := 0;
        variable v_sh : shape_t;
        variable v_name : string(1 to 6);
        variable v_oh, v_ow, v_outs, v_writes, v_words, v_bytes, v_w, v_b : natural;
        variable v_empty, v_aligned, v_bad, v_buf : boolean;
        variable v_ar0, v_aw0, v_r0, v_beats, v_fill, v_clocks : natural;
        variable v_word : std_logic_vector(31 downto 0);

        procedure check(cond : boolean; msg : string) is
        begin
            if not cond then
                v_errors := v_errors + 1;
                if v_errors <= 10 then
                    report v_name & ": " & msg severity error;
                end if;
            end if;
        end procedure check;

        -- one hex value per line, sign extended to 32 bits
        procedure load(path : string; digits : positive; n : natural; is_input : boolean) is
            file f : text;
            variable v_st : file_open_status;
            variable v_l : line;
            variable v_v : std_logic_vector(4 * digits - 1 downto 0);
        begin
            file_open(v_st, f, path, read_mode);
            assert v_st = open_ok report "cannot open " & path severity failure;
            for i in 0 to n - 1 loop
                readline(f, v_l);
                hread(v_l, v_v);
                if is_input then
                    v_x(i) := resize(signed(v_v), ACT_W);
                else
                    v_exp(i) := resize(signed(v_v), ACC_W);
                    v_valid(i) := true;
                end if;
            end loop;
            assert endfile(f) report path & " is longer than the layer" severity failure;
            file_close(f);
        end procedure load;

        -- random input and the reference convolution of a small layer, weights and bias from the ROM image
        -- one weight of the kernel [k][c][fy][fx] at the ROM offset v_w: a byte of the image, or with G_ARRAY lane k mod 16 of the
        -- word v_w + k / 16 * C + c
        impure function weight(k, c, fy, fx : natural) return integer is
            variable v_w16 : std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0);
            variable v_pos : natural;
        begin
            if G_ARRAY then
                v_w16 := C_W16_IMG(v_w + (k / LANES) * v_sh.c + c);
                v_pos := TAPS * (k mod LANES) + fy * v_sh.fx + fx;
                return to_integer(signed(v_w16(8 * v_pos + 7 downto 8 * v_pos)));
            end if;
            return to_integer(C_W_IMG(v_w + ((k * v_sh.c + c) * v_sh.fy + fy) * v_sh.fx + fx));
        end function weight;

        procedure make_data is
            variable v_acc, v_iy, v_ix : integer;
            variable v_r : real;
        begin
            for i in 0 to v_bytes - 1 loop
                uniform(v_seed1, v_seed2, v_r);
                v_x(i) := to_signed(integer(floor(v_r * 256.0)) - 128, ACT_W);
            end loop;
            for k in 0 to v_sh.k - 1 loop
                for oy in 0 to v_oh - 1 loop
                    for ox in 0 to v_ow - 1 loop
                        v_acc := to_integer(C_B_IMG(v_b / 4 + k));
                        for c in 0 to v_sh.c - 1 loop
                            for fy in 0 to v_sh.fy - 1 loop
                                for fx in 0 to v_sh.fx - 1 loop
                                    v_iy := oy * v_sh.stride + fy - v_sh.pad;
                                    v_ix := ox * v_sh.stride + fx - v_sh.pad;
                                    if v_iy >= 0 and v_iy < v_sh.h and v_ix >= 0 and v_ix < v_sh.w then
                                        v_acc := v_acc + to_integer(v_x(elem_addr(c, v_iy, v_ix, v_sh.h, v_sh.w, v_sh.inl)))
                                            * weight(k, c, fy, fx);
                                    end if;
                                end loop;
                            end loop;
                        end loop;
                        v_exp(elem_addr(k, oy, ox, v_oh, v_ow, v_sh.outl)) := to_signed(v_acc, ACC_W);
                        v_valid(elem_addr(k, oy, ox, v_oh, v_ow, v_sh.outl)) := true;
                    end loop;
                end loop;
            end loop;
        end procedure make_data;
    begin
        s_rst <= '1';
        for i in 1 to 4 loop
            wait until rising_edge(s_clk);
        end loop;
        s_rst <= '0';

        for n in C_STEPS'range loop
            v_name := C_STEPS(n).name;
            v_sh := get_shape(v_name);
            v_empty := v_sh.c = 0 or v_sh.k = 0 or v_sh.h = 0 or v_sh.w = 0
                or v_sh.h + 2 * v_sh.pad < v_sh.fy or v_sh.w + 2 * v_sh.pad < v_sh.fx;
            v_oh := 0;
            v_ow := 0;
            if not v_empty then
                v_oh := out_dim(v_sh.h, v_sh.fy, v_sh.stride, v_sh.pad);
                v_ow := out_dim(v_sh.w, v_sh.fx, v_sh.stride, v_sh.pad);
            end if;
            v_outs := v_sh.k * v_oh * v_ow;
            v_writes := v_outs;
            if G_ARRAY then
                v_writes := (v_sh.k + LANES - 1) / LANES * v_oh * v_ow; -- one burst per pixel
            end if;
            v_words := (v_sh.k + v_sh.outl - 1) / v_sh.outl * v_oh * v_ow * v_sh.outl;
            v_bytes := (v_sh.c + v_sh.inl - 1) / v_sh.inl * v_sh.h * v_sh.w * v_sh.inl;
            assert v_words + C_MARGIN <= C_WORDS and v_bytes + C_STEPS(n).off <= C_REGION
                report v_name & " does not fit the memory model" severity failure;
            v_aligned := C_STEPS(n).off mod C_BEAT = 0;
            v_bad := v_empty or (G_WIN and (v_sh.fy * v_sh.fx > TAPS or (v_sh.inl /= 1 and v_sh.inl /= LANES) or not v_aligned))
                     or (G_ARRAY and v_sh.outl /= LANES);
            v_buf := G_XBUF and v_bytes <= G_XBUF_BYTES and v_aligned and not v_bad;

            -- data
            v_valid := (others => false);
            v_w := v_sh.w_off;
            v_b := v_sh.b_off;
            if G_ARRAY then
                v_w := w16_off(v_name);
            end if;
            if v_sh.golden then
                -- the golden names have 4 characters
                rom_map_lookup(G_EXPORT & "/rom_map.txt", v_name(1 to 4), v_w, v_b);
                if G_ARRAY then
                    rom_map_lookup16(G_EXPORT & "/rom_map.txt", v_name(1 to 4), v_w);
                end if;
                load(G_EXPORT & "/golden/" & G_FRAME & "/" & v_name(1 to 4) & "_in.mem", 2, v_bytes, true);
                load(G_EXPORT & "/golden/" & G_FRAME & "/" & v_name(1 to 4) & "_acc.mem", 8, v_outs, false);
            else
                make_data;
            end if;
            if v_bad then
                v_valid := (others => false); -- nothing may be written
            end if;
            for i in 0 to v_bytes - 1 loop
                mem_write(to_unsigned(C_IN_BASE + C_STEPS(n).off + i, 32), std_logic_vector(v_x(i)));
            end loop;
            for i in 0 to v_words + C_MARGIN - 1 loop
                for j in 0 to 3 loop
                    mem_write(to_unsigned(C_OUT_BASE + 4 * i + j, 32), C_FILL(7 downto 0));
                end loop;
            end loop;

            -- run
            v_ar0 := axi_stats.get(ST_AR);
            v_aw0 := axi_stats.get(ST_AW);
            v_r0 := axi_stats.get(ST_R_BEATS);
            s_cfg <= (
                c => v_sh.c, k => v_sh.k, h => v_sh.h, w => v_sh.w, fy => v_sh.fy, fx => v_sh.fx, stride => v_sh.stride, pad => v_sh.pad,
                in_lanes => v_sh.inl, out_lanes => v_sh.outl,
                in_base => to_unsigned(C_IN_BASE + C_STEPS(n).off, AXI_ADDR_W), w_base => to_unsigned(v_w, AXI_ADDR_W),
                b_base => to_unsigned(v_b, AXI_ADDR_W), out_base => to_unsigned(C_OUT_BASE, AXI_ADDR_W));
            wait until rising_edge(s_clk);
            s_start <= '1';
            wait until rising_edge(s_clk);
            s_start <= '0';
            v_clocks := 0;
            loop
                wait until rising_edge(s_clk);
                exit when s_done = '1';
                v_clocks := v_clocks + 1;
                assert v_clocks < 20000000 report v_name & " does not finish" severity failure;
            end loop;

            -- checks
            check((s_error = '1') = v_bad, "o_error is " & std_logic'image(s_error));
            v_beats := axi_stats.get(ST_R_BEATS) - v_r0;
            if v_bad then
                check(axi_stats.get(ST_AR) = v_ar0 and axi_stats.get(ST_AW) = v_aw0, "a refused layer used the bus");
            else
                check(axi_stats.get(ST_AW) - v_aw0 = v_writes, integer'image(axi_stats.get(ST_AW) - v_aw0) & " writes, expected " & integer'image(v_writes));
                -- v3 fills whole 128-bit words
                if G_WIN then
                    v_fill := (v_bytes + LANES - 1) / LANES * (LANES / C_BEAT);
                else
                    v_fill := (v_bytes + C_BEAT - 1) / C_BEAT;
                end if;
                check((v_beats = v_fill) = v_buf, integer'image(v_beats) & " input beats, the fill has " & integer'image(v_fill)
                      & ", from the buffer " & boolean'image(v_buf));
            end if;
            for i in 0 to v_words + C_MARGIN - 1 loop
                mem_read(to_unsigned(C_OUT_BASE + 4 * i, 32), v_word);
                if v_valid(i) then
                    check(signed(v_word) = v_exp(i), "result " & integer'image(i) & ": got " & integer'image(to_integer(signed(v_word)))
                          & ", expected " & integer'image(to_integer(v_exp(i))));
                else
                    check(v_word = C_FILL, "word " & integer'image(i) & " was written but is not a result");
                end if;
            end loop;
            v_total := v_total + to_integer(s_cycles);
            report v_name & " + " & integer'image(C_STEPS(n).off) & ": " & integer'image(to_integer(s_cycles)) & " cycles, refused "
                   & boolean'image(v_bad) & ", from the buffer " & boolean'image(v_buf);
        end loop;

        check(axi_stats.get(ST_VIOLATION) = 0, "AXI protocol violations: " & integer'image(axi_stats.get(ST_VIOLATION)));
        report integer'image(C_STEPS'length) & " layers, " & integer'image(v_total) & " cycles, errors: " & integer'image(v_errors);
        if v_errors > 0 then
            report "FAIL" severity failure;
        else
            report "PASS";
        end if;
        s_finished <= true;
        wait;
    end process main;
end architecture sim;
