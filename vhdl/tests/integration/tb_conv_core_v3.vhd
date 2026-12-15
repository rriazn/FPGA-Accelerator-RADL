-- Author: Olimjon Mirzayusupov
-- integration test of conv_core_v3 (task 4.2, docs/plans/window-unroll.md): layer_setup, loop_nest, addr_gen, window_gen
-- and pe_lane against real results
-- G_LAYER is a golden layer (stem, b1c1, b1c2, b2c1, b2c2, b2sc, b3c1, b3c2, b3sc) compared with <layer>_acc.mem of
-- build/export, or a small layer with random data and a reference convolution in this file:
-- tiny_a to tiny_e as in the other testbenches, k13, k31, k22, k17 (kernel shapes), s3p2 (stride 3, padding 2)
-- every layer runs G_RUNS times on the same instance, a second start while the core is busy must be ignored
-- weights and bias: memories with a BRAM contract, sampled with i_ce; without a term they return garbage, the bias also
-- when o_b_rd = 0; the weights after the kernel are real neighbours, as in weight_rom
-- input map: G_DDR = false a memory like input_buf (always ready, the next clock), true one like axi_master_rd (random
-- ready, up to G_LAT clocks late, in order); in_base is garbage, the core must not use it
-- G_STALL: chance in percent that a clock has i_ce = 0, at any time, also during the setup and the flush
-- checks: every result written once at its address with the right value, nothing else written, o_done right after the last
-- result, o_cycles, and without stalls and DDR the number of clocks
-- run from vhdl/ (GHDL, VHDL-2008), golden layers need --max-stack-alloc=0:
-- ghdl -a --std=08 --workdir=<dir> src/camus_pkg.vhd src/compute-engine/{layer_setup,loop_nest,addr_gen,window_gen,pe_lane,conv_core_v3}.vhd tests/integration/tb_conv_core_v3.vhd
-- ghdl -e --std=08 --workdir=<dir> tb_conv_core_v3
-- ghdl -r --std=08 --workdir=<dir> tb_conv_core_v3 -gG_LAYER=tiny_b -gG_STALL=30 -gG_DDR=true
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use std.textio.all;

use work.camus_pkg.all;

entity tb_conv_core_v3 is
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
end entity tb_conv_core_v3;

architecture sim of tb_conv_core_v3 is
    constant C_PERIOD : time := 5 ns;
    constant C_MEM : natural := 65536;
    constant C_W_BASE : natural := 16#20000000#;
    constant C_B_BASE : natural := 16#30000000#;
    constant C_OUT_BASE : natural := 16#40000000#;
    constant C_MAX_REPORTS : natural := 10;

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
        elsif name = "tiny_c" then return (3, 17, 5, 7, 1, 1, 2, 0, 16, 1, false);
        elsif name = "tiny_d" then return (2, 1, 4, 4, 3, 3, 1, 1, 1, 1, false);
        elsif name = "tiny_e" then return (4, 1, 5, 5, 1, 1, 1, 0, 1, 1, false);
        elsif name = "k13" then return (3, 5, 4, 9, 1, 3, 1, 1, 16, 16, false); -- rows of windows that see only padding
        elsif name = "k31" then return (17, 16, 9, 4, 3, 1, 1, 1, 16, 16, false);
        elsif name = "k22" then return (2, 33, 5, 5, 2, 2, 2, 0, 16, 16, false);
        elsif name = "k17" then return (2, 16, 3, 9, 1, 7, 1, 3, 16, 16, false);
        elsif name = "s3p2" then return (3, 7, 8, 8, 3, 3, 3, 2, 16, 1, false);
        end if;
        report "unknown layer " & name severity failure;
        return (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, false);
    end function get_shape;

    constant C_S : shape_t := get_shape(G_LAYER);
    constant C_OH : natural := out_dim(C_S.h, C_S.fy, C_S.stride, C_S.pad);
    constant C_OW : natural := out_dim(C_S.w, C_S.fx, C_S.stride, C_S.pad);
    constant C_OUTS : natural := C_S.k * C_OH * C_OW;
    constant C_IN_BYTES : natural := ((C_S.c + C_S.inl - 1) / C_S.inl) * C_S.inl * C_S.h * C_S.w;
    constant C_W_BYTES : natural := C_S.k * C_S.c * C_S.fy * C_S.fx;

    subtype addr_t is unsigned(AXI_ADDR_W - 1 downto 0);

    signal s_clk : std_logic := '0';
    signal s_rst, s_ce : std_logic := '1';
    signal s_start, s_src_ok, s_rd_ready, s_rsp_valid : std_logic := '0';
    signal s_cfg : layer_cfg_t;
    signal s_busy, s_core_done, s_term_valid, s_b_rd, s_rd_valid, s_out_we : std_logic;
    signal s_cycles : unsigned(31 downto 0);
    signal s_w_addr, s_b_addr, s_rd_addr, s_out_addr : addr_t;
    signal s_w9 : std_logic_vector(TAPS * ACT_W - 1 downto 0) := (others => '0');
    signal s_b_data, s_out_data : acc_t := (others => '0');
    signal s_rsp_word : std_logic_vector(LANES * ACT_W - 1 downto 0) := (others => '0');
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

    dut : entity work.conv_core_v3
        port map (
            i_clk => s_clk, i_rst => s_rst, i_ce => s_ce, i_cfg => s_cfg, i_start => s_start,
            o_busy => s_busy, o_done => s_core_done, o_cycles => s_cycles,
            o_term_valid => s_term_valid, o_w_addr => s_w_addr, o_b_addr => s_b_addr, o_b_rd => s_b_rd,
            i_w9_data => s_w9, i_b_data => s_b_data,
            i_src_ok => s_src_ok, o_rd_valid => s_rd_valid, i_rd_ready => s_rd_ready, o_rd_addr => s_rd_addr,
            i_rsp_valid => s_rsp_valid, i_rsp_word => s_rsp_word,
            o_out_we => s_out_we, o_out_addr => s_out_addr, o_out_data => s_out_data
        );

    stim : process
        type i8_mem_t is array (0 to C_MEM - 1) of act_t;
        type i32_mem_t is array (0 to C_MEM - 1) of acc_t;
        type bool_mem_t is array (0 to C_MEM - 1) of boolean;
        type queue_t is array (0 to 63) of natural;
        variable v_x, v_w : i8_mem_t := (others => (others => '0'));
        variable v_b, v_exp, v_out : i32_mem_t := (others => (others => '0'));
        variable v_must, v_written : bool_mem_t := (others => false);
        variable v_q : queue_t;
        variable v_wp, v_rp, v_wait : natural := 0;
        variable v_seed1 : positive := G_SEED;
        variable v_seed2 : positive := 13;
        variable v_r : real;
        variable v_errors, v_writes, v_dones, v_clocks, v_src_delay, v_terms, v_n, v_idx : natural := 0;
        variable v_acc, v_iy, v_ix : integer;
        variable v_loaded, v_free1, v_free2, v_limit : natural := 0;
        variable v_last_write, v_done_clock : natural := 0;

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

        -- one clock, from 1 ns after an edge to 1 ns after the next one
        procedure tick is
            variable v_accept, v_ce, v_term, v_brd : boolean;
            variable v_wa, v_ba, v_ra, v_oa : addr_t;
            variable v_adr : natural;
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

            -- results: the strobe lasts one clock
            if s_out_we = '1' then
                v_writes := v_writes + 1;
                v_last_write := v_clocks;
                v_oa := s_out_addr - C_OUT_BASE;
                v_idx := to_integer(v_oa(17 downto 2));
                if v_oa(1 downto 0) /= 0 or v_oa >= 4 * C_MEM then
                    err("result address 0x" & to_hstring(s_out_addr));
                elsif not v_must(v_idx) then
                    err("result in word " & integer'image(v_idx) & ", which belongs to no output element");
                elsif v_written(v_idx) then
                    err("word " & integer'image(v_idx) & " written twice");
                else
                    v_written(v_idx) := true;
                    v_out(v_idx) := s_out_data;
                end if;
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
                for t in 0 to TAPS - 1 loop
                    s_w9(8 * t + 7 downto 8 * t) <= std_logic_vector(to_unsigned(rand_int(256), 8));
                end loop;
                s_b_data <= to_signed(rand_int(1000000) - 500000, ACC_W);
                if v_term then
                    v_terms := v_terms + 1;
                    if v_wa < C_W_BASE or v_wa - C_W_BASE > C_W_BYTES - C_S.fy * C_S.fx then
                        err("weight address 0x" & to_hstring(v_wa));
                    else
                        v_adr := to_integer(v_wa - C_W_BASE);
                        for t in 0 to TAPS - 1 loop
                            s_w9(8 * t + 7 downto 8 * t) <= std_logic_vector(v_w((v_adr + t) mod C_MEM));
                        end loop;
                    end if;
                    if v_brd then
                        if v_ba < C_B_BASE or v_ba - C_B_BASE >= 4 * C_S.k then
                            err("bias address 0x" & to_hstring(v_ba));
                        else
                            s_b_data <= v_b(to_integer(v_ba - C_B_BASE) / 4);
                        end if;
                    end if;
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
            load_i32(G_EXPORT & "/golden/" & G_FRAME & "/" & G_LAYER & "_acc.mem", v_exp, C_OUTS);
            for i in 0 to C_OUTS - 1 loop
                v_must(i) := true;
            end loop;
        else
            for i in 0 to C_IN_BYTES - 1 loop
                v_x(i) := to_signed(rand_int(256) - 128, ACT_W);
            end loop;
            for i in 0 to C_W_BYTES + TAPS loop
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
                        v_idx := elem_addr(k, oy, ox, C_OH, C_OW, C_S.outl);
                        v_must(v_idx) := true;
                        v_exp(v_idx) := to_signed(v_acc, ACC_W);
                    end loop;
                end loop;
            end loop;
        end if;

        -- clocks of a run without stalls: the schedule of the two window registers (see tb_window_gen), the setup before it
        -- and the pipeline after it
        for i in 1 to C_OUTS loop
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
            v_written := (others => false);
            v_writes := 0;
            v_dones := 0;
            v_terms := 0;
            v_src_delay := rand_int(60) when run = 1 else 0; -- the fill ends after or before the setup
            v_limit := v_free1 + v_src_delay + maximum(C_OH, C_OW) + 16;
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
                    report "FAIL: " & G_LAYER & " hangs after " & integer'image(v_writes) & " of " & integer'image(C_OUTS) & " results" severity failure;
                end if;
            end loop;
            s_start <= '0';

            if v_done_clock /= v_last_write + 1 then
                err("o_done comes " & integer'image(v_done_clock - v_last_write) & " clocks after the last result, expected 1");
            end if;
            if to_integer(s_cycles) /= v_done_clock - 1 then
                err("o_cycles " & integer'image(to_integer(s_cycles)) & ", expected " & integer'image(v_done_clock - 1));
            end if;
            if G_STALL = 0 and not G_DDR and v_done_clock > v_limit then
                err("took " & integer'image(v_done_clock) & " clocks, at most " & integer'image(v_limit) & " expected");
            end if;
            for i in 1 to 30 loop
                tick;
            end loop;
            if v_dones /= 1 or s_busy = '1' or v_writes /= C_OUTS or v_terms /= C_OUTS * C_S.c then
                err(integer'image(v_dones) & " dones, " & integer'image(v_writes) & " results of " & integer'image(C_OUTS) & ", "
                    & integer'image(v_terms) & " terms of " & integer'image(C_OUTS * C_S.c));
            end if;
            for i in 0 to C_MEM - 1 loop
                if v_must(i) and not v_written(i) then
                    err("word " & integer'image(i) & " is missing");
                elsif v_must(i) and v_out(i) /= v_exp(i) then
                    err("word " & integer'image(i) & ": " & integer'image(to_integer(v_out(i))) & ", expected " & integer'image(to_integer(v_exp(i))));
                end if;
            end loop;
            report G_LAYER & " run " & integer'image(run) & ": " & integer'image(v_writes) & " results, " & integer'image(to_integer(s_cycles))
                & " cycles for " & integer'image(C_OUTS * C_S.c * C_S.fy * C_S.fx) & " MACs, " & integer'image(v_errors) & " errors";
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
