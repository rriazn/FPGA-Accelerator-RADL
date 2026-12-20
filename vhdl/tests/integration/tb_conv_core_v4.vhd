-- Author: Roman Riazanov
-- integration test of conv_core_v4 (task 4.3): layer_setup, loop_nest, window_gen and pe_array against real results
-- G_LAYER is a golden layer (stem, b1c1, b1c2, b2c1, b2c2, b2sc, b3c1, b3c2, b3sc) compared with <layer>_acc.mem of
-- build/export, or a small layer with random data and a reference convolution in this file:
-- tiny_a, tiny_b (K = 18: two k blocks, the second with 2 lanes), k13, k31 (K = 17), k22, k17 (kernel shapes),
-- s3p2 (stride 3, padding 2), k32 (two full k blocks), c1k20 (K = 20, C = 1: every term is a whole pixel)
-- every layer runs G_RUNS times on the same instance, a second start while the core is busy must be ignored
-- weights: a memory of 144 byte words with a BRAM contract, built here from the kernels (not from w16_rom.mem), word
-- w_base + kblk * C + c, lane l tap t at byte 9l + t; lanes of k >= K and taps from fy * fx on hold random bytes
-- bias: a memory with a BRAM contract; without a read it returns garbage, as the weights do without a term
-- input map: G_DDR = false a memory like input_buf (always ready, the next clock), true one like axi_master_rd (random
-- ready, up to G_LAT clocks late, in order); in_base is garbage, the core must not use it
-- G_STALL: chance in percent that a clock has i_ce = 0, at any time, also during the setup and the flush
-- checks: the pixels come in order at out_base + 64 * n with the right mask and values, bias reads in order, o_done right
-- after the last pixel, o_cycles, and without stalls and DDR the number of clocks
-- run from vhdl/ (GHDL, VHDL-2008), golden layers need --max-stack-alloc=0:
-- ghdl -r --std=08 --workdir=<dir> tb_conv_core_v4 -gG_LAYER=tiny_b -gG_STALL=30 -gG_DDR=true
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use std.textio.all;

use work.camus_pkg.all;

entity tb_conv_core_v4 is
    generic (
        G_LAYER : string := "tiny_a";
        G_FRAME : string := "f000";
        G_EXPORT : string := "../build/export";
        G_RUNS : positive := 2;
        G_STALL : natural := 0;
        G_DDR : boolean := false;
        G_LAT : positive := 20;
        G_SEED : positive := 1
    );
end entity tb_conv_core_v4;

architecture sim of tb_conv_core_v4 is
    constant C_PERIOD : time := 5 ns;
    constant C_MEM : natural := 65536;
    constant C_WORDS : natural := 512;
    constant C_W_BASE : natural := 16#12345#; -- a word index
    constant C_B_BASE : natural := 16#30000000#;
    constant C_OUT_BASE : natural := 16#40000000#;
    constant C_MAX_REPORTS : natural := 10;
    constant C_WORD_W : natural := LANES * TAPS * ACT_W;

    type shape_t is record
        k, c, h, w, fy, fx, stride, pad, inl, outl : natural;
        golden : boolean;
    end record;

    function get_shape(name : string) return shape_t is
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
        elsif name = "k13" then return (3, 5, 4, 9, 1, 3, 1, 1, 16, 16, false); -- rows of windows that see only padding
        elsif name = "k31" then return (17, 16, 9, 4, 3, 1, 1, 1, 16, 16, false);
        elsif name = "k22" then return (2, 33, 5, 5, 2, 2, 2, 0, 16, 16, false);
        elsif name = "k17" then return (2, 16, 3, 9, 1, 7, 1, 3, 16, 16, false);
        elsif name = "s3p2" then return (3, 7, 8, 8, 3, 3, 3, 2, 16, 16, false);
        elsif name = "k32" then return (32, 3, 5, 5, 3, 3, 1, 1, 1, 16, false);
        elsif name = "c1k20" then return (20, 1, 6, 6, 3, 3, 1, 1, 1, 16, false);
        end if;
        report "unknown layer " & name severity failure;
        return (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, false);
    end function get_shape;

    constant C_S : shape_t := get_shape(G_LAYER);
    constant C_OH : natural := out_dim(C_S.h, C_S.fy, C_S.stride, C_S.pad);
    constant C_OW : natural := out_dim(C_S.w, C_S.fx, C_S.stride, C_S.pad);
    constant C_NBLK : natural := (C_S.k + LANES - 1) / LANES;
    constant C_PIX : natural := C_NBLK * C_OH * C_OW; -- pixels of the layer, one strobe each
    constant C_TERMS : natural := C_PIX * C_S.c;
    constant C_IN_BYTES : natural := ((C_S.c + C_S.inl - 1) / C_S.inl) * C_S.inl * C_S.h * C_S.w;
    constant C_W_BYTES : natural := C_S.k * C_S.c * C_S.fy * C_S.fx;
    constant C_NWORDS : natural := C_NBLK * C_S.c;

    subtype addr_t is unsigned(AXI_ADDR_W - 1 downto 0);
    type w_mem_t is array (0 to C_WORDS - 1) of std_logic_vector(C_WORD_W - 1 downto 0);

    signal s_clk : std_logic := '0';
    signal s_rst, s_ce : std_logic := '1';
    signal s_start, s_src_ok, s_rd_ready, s_rsp_valid : std_logic := '0';
    signal s_cfg : layer_cfg_t;
    signal s_busy, s_core_done, s_term_valid, s_b_rd, s_rd_valid, s_px_we : std_logic;
    signal s_cycles : unsigned(31 downto 0);
    signal s_w_addr, s_b_addr, s_rd_addr, s_px_addr : addr_t;
    signal s_w16 : std_logic_vector(C_WORD_W - 1 downto 0) := (others => '0');
    signal s_b_data : acc_t := (others => '0');
    signal s_px_data : std_logic_vector(LANES * ACC_W - 1 downto 0);
    signal s_px_mask : std_logic_vector(LANES - 1 downto 0);
    signal s_rsp_word : std_logic_vector(LANES * ACT_W - 1 downto 0) := (others => '0');
    signal s_finished : boolean := false;
begin

    assert C_NWORDS <= C_WORDS report "tb_conv_core_v4: weight memory too small" severity failure;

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

    dut : entity work.conv_core_v4
        port map (
            i_clk => s_clk, i_rst => s_rst, i_ce => s_ce, i_cfg => s_cfg, i_start => s_start,
            o_busy => s_busy, o_done => s_core_done, o_cycles => s_cycles,
            o_term_valid => s_term_valid, o_w_addr => s_w_addr, i_w16_data => s_w16,
            o_b_rd => s_b_rd, o_b_addr => s_b_addr, i_b_data => s_b_data,
            i_src_ok => s_src_ok, o_rd_valid => s_rd_valid, i_rd_ready => s_rd_ready, o_rd_addr => s_rd_addr,
            i_rsp_valid => s_rsp_valid, i_rsp_word => s_rsp_word,
            o_px_we => s_px_we, o_px_addr => s_px_addr, o_px_data => s_px_data, o_px_mask => s_px_mask
        );

    stim : process
        type i8_mem_t is array (0 to C_MEM - 1) of act_t;
        type i32_mem_t is array (0 to C_MEM - 1) of acc_t;
        type queue_t is array (0 to 63) of natural;
        type byte_vals_t is array (0 to 7) of natural;
        variable v_x, v_w : i8_mem_t := (others => (others => '0'));
        variable v_b, v_exp : i32_mem_t := (others => (others => '0'));
        variable v_wmem : w_mem_t := (others => (others => '0'));
        variable v_q : queue_t;
        variable v_g : byte_vals_t;
        variable v_wd : std_logic_vector(C_WORD_W - 1 downto 0);
        variable v_wp, v_rp, v_wait : natural := 0;
        variable v_seed1 : positive := G_SEED;
        variable v_seed2 : positive := 13;
        variable v_r : real;
        variable v_errors, v_writes, v_dones, v_clocks, v_src_delay, v_terms, v_breads, v_n, v_k : natural := 0;
        variable v_acc, v_iy, v_ix : integer;
        variable v_loaded, v_free1, v_free2, v_limit : natural := 0;
        variable v_last_write, v_done_clock : natural := 0;
        variable v_byte : act_t;
        variable v_lane : acc_t;

        impure function rand_int(n : positive) return natural is
        begin
            uniform(v_seed1, v_seed2, v_r);
            return minimum(natural(floor(v_r * real(n))), n - 1);
        end function rand_int;

        procedure err(msg : string) is
        begin
            v_errors := v_errors + 1;
            if v_errors <= C_MAX_REPORTS then
                report msg severity error;
            end if;
        end procedure err;

        procedure load_i8(path : string; mem : inout i8_mem_t; n : in natural) is
            file f : text;
            variable st : file_open_status;
            variable l : line;
            variable v : std_logic_vector(7 downto 0);
        begin
            file_open(st, f, path, read_mode);
            assert st = open_ok report "cannot open " & path severity failure;
            for i in 0 to n - 1 loop
                readline(f, l);
                hread(l, v);
                mem(i) := signed(v);
            end loop;
            assert endfile(f) report path & " is longer than expected" severity failure;
            file_close(f);
        end procedure load_i8;

        procedure load_i32(path : string; mem : inout i32_mem_t; n : in natural) is
            file f : text;
            variable st : file_open_status;
            variable l : line;
            variable v : std_logic_vector(31 downto 0);
        begin
            file_open(st, f, path, read_mode);
            assert st = open_ok report "cannot open " & path severity failure;
            for i in 0 to n - 1 loop
                readline(f, l);
                hread(l, v);
                mem(i) := signed(v);
            end loop;
            assert endfile(f) report path & " is longer than expected" severity failure;
            file_close(f);
        end procedure load_i32;

        -- eight random bytes repeated over the whole word: cheap garbage
        procedure garbage(variable word : out std_logic_vector(C_WORD_W - 1 downto 0)) is
        begin
            for i in 0 to 7 loop
                v_g(i) := rand_int(256);
            end loop;
            for i in 0 to LANES * TAPS - 1 loop
                word(8 * i + 7 downto 8 * i) := std_logic_vector(to_unsigned(v_g(i mod 8), 8));
            end loop;
        end procedure garbage;

        -- one clock, from 1 ns after an edge to 1 ns after the next one
        procedure tick is
            variable v_accept, v_ce, v_term, v_brd : boolean;
            variable v_wa, v_ba, v_ra : addr_t;
            variable v_idx : natural;
        begin
            s_ce <= '0' when rand_int(100) < G_STALL else '1';
            if G_DDR then
                s_rd_ready <= '1' when rand_int(100) < 60 else '0';
            else
                s_rd_ready <= '1';
            end if;
            if v_src_delay > 0 then
                v_src_delay := v_src_delay - 1;
                s_src_ok <= '0';
            else
                s_src_ok <= '1';
            end if;
            wait for 1 ns;
            v_accept := s_rd_valid = '1' and s_rd_ready = '1';
            v_ce := s_ce = '1';
            v_term := s_term_valid = '1';
            v_brd := s_b_rd = '1';
            v_wa := s_w_addr;
            v_ba := s_b_addr;
            v_ra := s_rd_addr;
            if v_accept and (s_src_ok = '0' or v_ra >= C_IN_BYTES) then
                err("input read at 0x" & to_hstring(v_ra) & ", source ready " & std_logic'image(s_src_ok));
            end if;

            -- pixels: the strobe lasts one clock, they come in order
            if s_px_we = '1' then
                v_last_write := v_clocks;
                if s_px_addr /= to_unsigned(C_OUT_BASE + 64 * v_writes, AXI_ADDR_W) then
                    err("pixel " & integer'image(v_writes) & " at 0x" & to_hstring(s_px_addr) & ", expected 0x"
                        & to_hstring(to_unsigned(C_OUT_BASE + 64 * v_writes, AXI_ADDR_W)));
                end if;
                if v_writes >= C_PIX then
                    err("more pixels than the layer has");
                else
                    for l in 0 to LANES - 1 loop
                        v_k := (v_writes / (C_OH * C_OW)) * LANES + l;
                        if (v_k < C_S.k) /= (s_px_mask(l) = '1') then
                            err("pixel " & integer'image(v_writes) & " lane " & integer'image(l) & ": mask " & std_logic'image(s_px_mask(l)));
                        elsif s_px_mask(l) = '1' then
                            v_lane := signed(s_px_data(ACC_W * l + ACC_W - 1 downto ACC_W * l));
                            if v_lane /= v_exp(v_writes * LANES + l) then
                                err("pixel " & integer'image(v_writes) & " lane " & integer'image(l) & ": " & integer'image(to_integer(v_lane))
                                    & ", expected " & integer'image(to_integer(v_exp(v_writes * LANES + l))));
                            end if;
                        end if;
                    end loop;
                end if;
                v_writes := v_writes + 1;
            end if;
            if s_core_done = '1' then
                v_dones := v_dones + 1;
                v_done_clock := v_clocks;
            end if;

            wait until rising_edge(s_clk);
            wait for 1 ns;
            v_clocks := v_clocks + 1;

            -- weights and bias
            if v_ce then
                garbage(v_wd);
                s_b_data <= to_signed(rand_int(1000000) - 500000, ACC_W);
                if v_term then
                    v_terms := v_terms + 1;
                    if v_wa < C_W_BASE or v_wa - C_W_BASE >= C_NWORDS then
                        err("weight address " & integer'image(to_integer(v_wa)));
                    else
                        v_wd := v_wmem(to_integer(v_wa - C_W_BASE));
                    end if;
                end if;
                s_w16 <= v_wd;
                if v_brd then
                    if v_breads >= C_S.k or v_ba /= to_unsigned(C_B_BASE + 4 * v_breads, AXI_ADDR_W) then
                        err("bias address 0x" & to_hstring(v_ba) & ", read " & integer'image(v_breads));
                    else
                        s_b_data <= v_b(v_breads);
                    end if;
                    v_breads := v_breads + 1;
                end if;
            end if;

            -- input map
            if v_accept then
                v_q(v_wp mod 64) := to_integer(v_ra(15 downto 0));
                if v_wp = v_rp and G_DDR then
                    v_wait := rand_int(G_LAT);
                end if;
                v_wp := v_wp + 1;
            end if;
            s_rsp_valid <= '0';
            s_rsp_word <= (others => 'X');
            if v_wp > v_rp then
                if v_wait = 0 then
                    for i in 0 to LANES - 1 loop
                        s_rsp_word(8 * i + 7 downto 8 * i) <= std_logic_vector(v_x((v_q(v_rp mod 64) + i) mod C_MEM));
                    end loop;
                    s_rsp_valid <= '1';
                    v_rp := v_rp + 1;
                    if G_DDR and rand_int(4) = 0 then
                        v_wait := rand_int(G_LAT);
                    end if;
                else
                    v_wait := v_wait - 1;
                end if;
            end if;
        end procedure tick;
    begin
        -- data and expected results; the spare lanes of the input hold garbage in the small layers
        if C_S.golden then
            load_i8(G_EXPORT & "/golden/" & G_FRAME & "/" & G_LAYER & "_in.mem", v_x, C_IN_BYTES);
            load_i8(G_EXPORT & "/" & G_LAYER & "_w.mem", v_w, C_W_BYTES);
            load_i32(G_EXPORT & "/" & G_LAYER & "_b.mem", v_b, C_S.k);
            load_i32(G_EXPORT & "/golden/" & G_FRAME & "/" & G_LAYER & "_acc.mem", v_exp, C_PIX * LANES);
        else
            for i in 0 to C_IN_BYTES - 1 loop
                v_x(i) := to_signed(rand_int(256) - 128, ACT_W);
            end loop;
            for i in 0 to C_W_BYTES - 1 loop
                v_w(i) := to_signed(rand_int(256) - 128, ACT_W);
            end loop;
            for k in 0 to C_S.k - 1 loop
                v_b(k) := to_signed(rand_int(200001) - 100000, ACC_W);
                for oy in 0 to C_OH - 1 loop
                    for ox in 0 to C_OW - 1 loop
                        v_acc := to_integer(v_b(k));
                        for c in 0 to C_S.c - 1 loop
                            for fy in 0 to C_S.fy - 1 loop
                                for fx in 0 to C_S.fx - 1 loop
                                    v_iy := oy * C_S.stride - C_S.pad + fy;
                                    v_ix := ox * C_S.stride - C_S.pad + fx;
                                    if v_iy >= 0 and v_iy < C_S.h and v_ix >= 0 and v_ix < C_S.w then
                                        v_acc := v_acc + to_integer(v_x(elem_addr(c, v_iy, v_ix, C_S.h, C_S.w, C_S.inl)))
                                                 * to_integer(v_w(((k * C_S.c + c) * C_S.fy + fy) * C_S.fx + fx));
                                    end if;
                                end loop;
                            end loop;
                        end loop;
                        v_exp(elem_addr(k, oy, ox, C_OH, C_OW, LANES)) := to_signed(v_acc, ACC_W);
                    end loop;
                end loop;
            end loop;
        end if;

        -- the weight words, built from the kernels: word kblk * C + c, lane l tap t at byte 9l + t
        for kb in 0 to C_NBLK - 1 loop
            for c in 0 to C_S.c - 1 loop
                for l in 0 to LANES - 1 loop
                    for t in 0 to TAPS - 1 loop
                        if kb * LANES + l < C_S.k and t < C_S.fy * C_S.fx then
                            v_byte := v_w(((kb * LANES + l) * C_S.c + c) * C_S.fy * C_S.fx + t);
                        else
                            v_byte := to_signed(rand_int(256) - 128, ACT_W);
                        end if;
                        v_wmem(kb * C_S.c + c)(8 * (TAPS * l + t) + 7 downto 8 * (TAPS * l + t)) := std_logic_vector(v_byte);
                    end loop;
                end loop;
            end loop;
        end loop;

        -- clocks of a run without stalls: the schedule of the two window registers (see tb_window_gen), the setup before it
        -- and the pipeline after it
        for i in 1 to C_PIX loop
            v_n := C_S.c;
            while v_n > 0 loop
                v_loaded := maximum(v_loaded, v_free2) + C_S.fy * C_S.fx;
                v_free2 := v_free1;
                v_free1 := maximum(v_free1, v_loaded + 1) + minimum(v_n, C_S.inl);
                v_n := v_n - minimum(v_n, C_S.inl);
            end loop;
        end loop;

        wait until rising_edge(s_clk);
        wait for 1 ns;
        for i in 1 to 3 loop
            tick;
        end loop;
        s_rst <= '0';
        tick;

        for run in 1 to G_RUNS loop
            v_writes := 0;
            v_dones := 0;
            v_terms := 0;
            v_breads := 0;
            v_src_delay := rand_int(60) when run = 1 else 0; -- the fill ends after or before the setup
            -- at most the window schedule plus the setup, the pipeline and one bias load (16 clocks and 2 more) per k block
            v_limit := v_free1 + v_src_delay + maximum(C_OH, C_OW) + 16 + 18 * C_NBLK;
            v_clocks := 0;
            s_cfg <= (c => C_S.c, k => C_S.k, h => C_S.h, w => C_S.w, fy => C_S.fy, fx => C_S.fx, stride => C_S.stride, pad => C_S.pad,
                      in_lanes => C_S.inl, out_lanes => C_S.outl, in_base => x"12345678", w_base => to_unsigned(C_W_BASE, AXI_ADDR_W),
                      b_base => to_unsigned(C_B_BASE, AXI_ADDR_W), out_base => to_unsigned(C_OUT_BASE, AXI_ADDR_W));
            s_start <= '1';
            tick;
            s_start <= '0';
            s_cfg <= (c => 1, k => 1, h => 1, w => 1, fy => 1, fx => 1, stride => 1, pad => 0, in_lanes => 1, out_lanes => 1,
                      others => (others => '1')); -- latched at the start
            while v_dones = 0 loop
                s_start <= '1' when v_clocks = 30 and s_busy = '1' else '0'; -- must be ignored
                tick;
                if v_clocks > (v_limit + 100) * 100 then
                    report "FAIL: " & G_LAYER & " hangs after " & integer'image(v_writes) & " of " & integer'image(C_PIX) & " pixels" severity failure;
                end if;
            end loop;
            s_start <= '0';

            if v_done_clock /= v_last_write + 1 then
                err("o_done comes " & integer'image(v_done_clock - v_last_write) & " clocks after the last pixel, expected 1");
            end if;
            if to_integer(s_cycles) /= v_done_clock - 1 then
                err("o_cycles " & integer'image(to_integer(s_cycles)) & ", expected " & integer'image(v_done_clock - 1));
            end if;
            if G_STALL = 0 and not G_DDR then
                if v_done_clock > v_limit then
                    err("took " & integer'image(v_done_clock) & " clocks, at most " & integer'image(v_limit) & " expected");
                end if;
                if v_done_clock < C_TERMS + LANES * C_NBLK then
                    err("took " & integer'image(v_done_clock) & " clocks, at least " & integer'image(C_TERMS + LANES * C_NBLK) & " expected");
                end if;
            end if;
            for i in 1 to 30 loop
                tick;
            end loop;
            if v_dones /= 1 or s_busy = '1' or v_writes /= C_PIX or v_terms /= C_TERMS or v_breads /= C_S.k then
                err(integer'image(v_dones) & " dones, " & integer'image(v_writes) & " pixels of " & integer'image(C_PIX) & ", "
                    & integer'image(v_terms) & " terms of " & integer'image(C_TERMS) & ", "
                    & integer'image(v_breads) & " bias reads of " & integer'image(C_S.k));
            end if;
            report G_LAYER & " run " & integer'image(run) & ": " & integer'image(v_writes) & " pixels, " & integer'image(to_integer(s_cycles))
                & " cycles for " & integer'image(C_PIX * LANES * C_S.c * C_S.fy * C_S.fx) & " MACs, " & integer'image(v_errors) & " errors";
        end loop;

        if v_errors > 0 then
            report "FAIL" severity failure;
        else
            report "PASS";
        end if;
        s_finished <= true;
        wait;
    end process stim;
end architecture sim;
