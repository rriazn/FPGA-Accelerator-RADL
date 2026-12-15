-- Author: Olimjon Mirzayusupov
-- self-checking unit testbench for window_gen (task 4.2, docs/plans/window-unroll.md), with the real layer_setup in front
-- the reference window comes from the layout formula (elem_addr of camus_pkg) on a random memory, not from address steps
-- 13 layer shapes run one after the other on the same instance: kernels 3x3, 1x1, 1x3, 3x1, 2x2 and 1x7, stride 1 to 3,
-- padding up to windows that lie outside the input completely, L = 1 and 16, C not a multiple of 16
-- G_DDR = false: memory like input_buf, always ready, the word comes one clock after the command
-- G_DDR = true: memory like axi_master_rd, random ready, random latency up to G_LAT clocks, answers in command order
-- checks: o_x9 after every step and while it holds, the indices o_k, o_oy, o_ox, o_c at every step, commands only for
-- words inside the input map and only while i_src_ok = 1, stable until taken, the exact number of reads, silence after
-- the last term; with G_DDR = false and G_STEP = 100 also the speed, against the schedule of two
-- registers that load one tap per clock
-- run from vhdl/ (GHDL, VHDL-2008):
-- ghdl -a --std=08 --workdir=<dir> src/camus_pkg.vhd src/compute-engine/{layer_setup,window_gen}.vhd tests/unit/compute-engine/tb_window_gen.vhd
-- ghdl -e --std=08 --workdir=<dir> tb_window_gen
-- ghdl -r --std=08 --workdir=<dir> tb_window_gen -gG_DDR=true -gG_STEP=70 -gG_SEED=2
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

use work.camus_pkg.all;

entity tb_window_gen is
    generic (
        G_DDR : boolean := false;
        G_LAT : positive := 20; -- longest latency in clocks, only with G_DDR
        G_STEP : positive := 100; -- chance in percent that a ready term is taken in a clock
        G_SEED : positive := 1
    );
end entity tb_window_gen;

architecture sim of tb_window_gen is
    constant C_PERIOD : time := 5 ns;
    constant C_WORD : natural := LANES; -- bytes per word
    constant C_MEM : natural := 8192;
    constant C_MAX_REPORTS : natural := 10;

    type shape_t is record
        k, c, h, w, fy, fx, stride, pad, l : natural;
    end record;
    type shape_arr_t is array (natural range <>) of shape_t;
    constant C_SHAPES : shape_arr_t := (
        (2, 16, 14, 14, 3, 3, 1, 1, 16), -- like b1c1
        (2, 1, 20, 20, 3, 3, 2, 1, 1), -- like the stem
        (3, 32, 8, 8, 1, 1, 2, 0, 16), -- like b2sc
        (5, 3, 7, 6, 3, 3, 1, 1, 1), -- tiny_a, three planes of one channel
        (3, 20, 6, 5, 3, 3, 2, 1, 16), -- tiny_b, the second block has 4 channels
        (3, 17, 5, 7, 1, 1, 2, 0, 16), -- tiny_c, the second block has 1 channel
        (2, 1, 4, 4, 3, 3, 1, 1, 1), -- tiny_d
        (4, 1, 5, 5, 1, 1, 1, 0, 1), -- tiny_e
        (2, 5, 4, 9, 1, 3, 1, 1, 16), -- 1x3 with padding: the first and last output rows see only padding
        (2, 33, 5, 5, 2, 2, 2, 0, 16), -- 2x2, three blocks
        (3, 16, 9, 4, 3, 1, 1, 1, 16), -- 3x1
        (1, 7, 8, 8, 3, 3, 3, 2, 16), -- stride 3, padding 2
        (1, 16, 3, 9, 1, 7, 1, 3, 16) -- 1x7
    );

    subtype x9_t is std_logic_vector(TAPS * ACT_W - 1 downto 0);
    subtype addr_t is unsigned(AXI_ADDR_W - 1 downto 0);

    signal s_clk : std_logic := '0';
    signal s_rst : std_logic := '1';
    signal s_cfg_in, s_cfg : layer_cfg_t;
    signal s_const : addr_const_t;
    signal s_setup, s_start : std_logic := '0';
    signal s_src_ok, s_rd_valid, s_rd_ready, s_rsp_valid, s_ready, s_step : std_logic := '0';
    signal s_rd_addr : addr_t;
    signal s_rsp_word : std_logic_vector(LANES * ACT_W - 1 downto 0) := (others => '0');
    signal s_x9 : x9_t;
    signal s_k, s_oy, s_ox, s_c : natural;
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

    u_setup : entity work.layer_setup
        port map (
            i_clk => s_clk, i_rst => s_rst, i_cfg => s_cfg_in, i_start => s_setup,
            o_busy => open, o_done => s_start, o_cfg => s_cfg, o_const => s_const
        );

    dut : entity work.window_gen
        port map (
            i_clk => s_clk, i_rst => s_rst, i_cfg => s_cfg, i_const => s_const, i_start => s_start,
            i_src_ok => s_src_ok, o_rd_valid => s_rd_valid, i_rd_ready => s_rd_ready, o_rd_addr => s_rd_addr,
            i_rsp_valid => s_rsp_valid, i_rsp_word => s_rsp_word,
            o_ready => s_ready, i_step => s_step, o_x9 => s_x9,
            o_k => s_k, o_oy => s_oy, o_ox => s_ox, o_c => s_c
        );

    stim : process
        type mem_t is array (0 to C_MEM - 1) of std_logic_vector(7 downto 0);
        type queue_t is array (0 to 63) of natural; -- word address of the commands in flight
        variable v_mem : mem_t;
        variable v_q : queue_t;
        variable v_wp, v_rp : natural := 0; -- counts, modulo 64 in the array
        variable v_wait : natural := 0; -- clocks until the oldest command is answered
        variable v_seed1 : positive := G_SEED;
        variable v_seed2 : positive := 11;
        variable v_r : real;
        variable v_errors, v_steps, v_reads, v_clocks, v_idle, v_max_open : natural := 0;
        variable v_size, v_src_delay, v_exp_reads, v_exp_clocks, v_n, v_oh, v_ow : natural := 0;
        variable v_loaded, v_free1, v_free2, v_margin : natural := 0;
        variable v_exp : x9_t := (others => '0');
        variable v_exp_valid, v_taken : boolean := false;
        variable v_hold : boolean := false; -- the last command was not taken
        variable v_hold_addr : addr_t := (others => '0');
        variable v_sh : shape_t;
        variable v_s : natural := 0; -- index of the running shape

        impure function rand_int(n : positive) return natural is
        begin
            uniform(v_seed1, v_seed2, v_r);
            return minimum(natural(floor(v_r * real(n))), n - 1);
        end function rand_int;

        procedure err(msg : string) is
        begin
            v_errors := v_errors + 1;
            if v_errors <= C_MAX_REPORTS then
                report "shape " & integer'image(v_s) & ": " & msg severity error;
            end if;
        end procedure err;

        -- one clock, starting 1 ns after an edge and ending 1 ns after the next one
        -- want: take the current term if there is one, ek to ec: the indices it must have
        procedure tick(want : boolean; ek, eoy, eox, ec : natural) is
            variable v_accept : boolean;
            variable v_adr : natural;
        begin
            v_taken := want and s_ready = '1';
            s_step <= '1' when v_taken else '0';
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

            if s_rd_valid = '1' then
                if s_src_ok = '0' then
                    err("read command before the source is ready");
                end if;
                if v_hold and s_rd_addr /= v_hold_addr then
                    err("read command changed before it was taken");
                end if;
                if s_rd_addr(3 downto 0) /= 0 or s_rd_addr >= v_size then
                    err("read outside the input map at 0x" & to_hstring(s_rd_addr));
                end if;
            elsif v_hold then
                err("read command withdrawn");
            end if;
            v_accept := s_rd_valid = '1' and s_rd_ready = '1';
            v_hold := s_rd_valid = '1' and s_rd_ready = '0';
            v_hold_addr := s_rd_addr;
            if v_taken and (s_k /= ek or s_oy /= eoy or s_ox /= eox or s_c /= ec) then
                err("indices " & integer'image(s_k) & " " & integer'image(s_oy) & " " & integer'image(s_ox) & " " & integer'image(s_c)
                    & ", expected " & integer'image(ek) & " " & integer'image(eoy) & " " & integer'image(eox) & " " & integer'image(ec));
            end if;

            wait until rising_edge(s_clk);
            wait for 1 ns;
            v_clocks := v_clocks + 1;

            -- memory: the answer to the command taken at this edge is visible from here on at the earliest
            if v_accept then
                v_reads := v_reads + 1;
                v_q(v_wp mod 64) := to_integer(v_hold_addr(15 downto 0));
                if v_wp = v_rp and G_DDR then
                    v_wait := rand_int(G_LAT);
                end if;
                v_wp := v_wp + 1;
                v_max_open := maximum(v_max_open, v_wp - v_rp);
            end if;
            s_rsp_valid <= '0';
            s_rsp_word <= (others => 'X');
            if v_wp > v_rp then
                if v_wait = 0 then
                    v_adr := v_q(v_rp mod 64);
                    for i in 0 to C_WORD - 1 loop
                        s_rsp_word(8 * i + 7 downto 8 * i) <= v_mem((v_adr + i) mod C_MEM);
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

            -- o_x9 against the term taken last
            if v_taken then
                v_exp := (others => '0');
                for fy in 0 to v_sh.fy - 1 loop
                    for fx in 0 to v_sh.fx - 1 loop
                        if eoy * v_sh.stride + fy >= v_sh.pad and eoy * v_sh.stride + fy < v_sh.pad + v_sh.h
                           and eox * v_sh.stride + fx >= v_sh.pad and eox * v_sh.stride + fx < v_sh.pad + v_sh.w then
                            v_n := fy * v_sh.fx + fx;
                            v_exp(8 * v_n + 7 downto 8 * v_n) := v_mem(elem_addr(ec, eoy * v_sh.stride + fy - v_sh.pad,
                                                                                 eox * v_sh.stride + fx - v_sh.pad, v_sh.h, v_sh.w, v_sh.l));
                        end if;
                    end loop;
                end loop;
                v_exp_valid := true;
                v_steps := v_steps + 1;
            end if;
            if v_exp_valid and s_x9 /= v_exp then
                err("o_x9 0x" & to_hstring(s_x9) & ", expected 0x" & to_hstring(v_exp) & " for k oy ox c " & integer'image(ek) & " "
                    & integer'image(eoy) & " " & integer'image(eox) & " " & integer'image(ec) & ", taken " & boolean'image(v_taken));
            end if;
        end procedure tick;
    begin
        wait until rising_edge(s_clk);
        wait for 1 ns;
        for i in 1 to 3 loop
            tick(false, 0, 0, 0, 0);
        end loop;
        s_rst <= '0';

        for s in C_SHAPES'range loop
            v_s := s;
            v_sh := C_SHAPES(s);
            v_oh := out_dim(v_sh.h, v_sh.fy, v_sh.stride, v_sh.pad);
            v_ow := out_dim(v_sh.w, v_sh.fx, v_sh.stride, v_sh.pad);
            v_size := ((v_sh.c + v_sh.l - 1) / v_sh.l) * v_sh.l * v_sh.h * v_sh.w;
            assert v_size <= C_MEM report "shape does not fit the memory of the testbench" severity failure;
            for i in v_mem'range loop
                v_mem(i) := std_logic_vector(to_unsigned(1 + rand_int(255), 8)); -- never 0, so a missing tap shows
            end loop;

            -- reads and clocks this layer may take
            v_exp_reads := 0;
            for oy in 0 to v_oh - 1 loop
                for ox in 0 to v_ow - 1 loop
                    for fy in 0 to v_sh.fy - 1 loop
                        for fx in 0 to v_sh.fx - 1 loop
                            if oy * v_sh.stride + fy >= v_sh.pad and oy * v_sh.stride + fy < v_sh.pad + v_sh.h
                               and ox * v_sh.stride + fx >= v_sh.pad and ox * v_sh.stride + fx < v_sh.pad + v_sh.w then
                                v_exp_reads := v_exp_reads + 1;
                            end if;
                        end loop;
                    end loop;
                end loop;
            end loop;
            v_exp_reads := v_exp_reads * v_sh.k * ((v_sh.c + v_sh.l - 1) / v_sh.l);
            -- schedule of two registers: a window is loaded, one tap per clock, after the one before it and after its register
            -- is free (released by the window two before); its last word comes one clock later, then it is used
            v_loaded := 0;
            v_free1 := 0; -- end of use of the window one and two before
            v_free2 := 0;
            for i in 1 to v_sh.k * v_oh * v_ow loop
                v_n := v_sh.c;
                while v_n > 0 loop
                    v_loaded := maximum(v_loaded, v_free2) + v_sh.fy * v_sh.fx;
                    v_free2 := v_free1;
                    v_free1 := maximum(v_free1, v_loaded + 1) + minimum(v_n, v_sh.l);
                    v_n := v_n - minimum(v_n, v_sh.l);
                end loop;
            end loop;
            v_exp_clocks := v_free1;
            -- the clocks before the first command: one, or the whole setup if the source was ready before it
            v_margin := 2;

            -- start; the source is ready long after the setup is done (fill) or from the start on (DDR)
            s_cfg_in <= (c => v_sh.c, k => v_sh.k, h => v_sh.h, w => v_sh.w, fy => v_sh.fy, fx => v_sh.fx, stride => v_sh.stride,
                         pad => v_sh.pad, in_lanes => v_sh.l, out_lanes => 16, others => (others => '0'));
            v_src_delay := 40 + rand_int(40);
            if s mod 3 = 2 then
                v_src_delay := 0;
                v_margin := maximum(v_oh, v_ow) + 10;
            end if;
            v_reads := 0;
            s_setup <= '1';
            tick(false, 0, 0, 0, 0);
            s_setup <= '0';
            while v_src_delay > 0 loop
                tick(false, 0, 0, 0, 0);
            end loop;
            v_clocks := 0;

            for k in 0 to v_sh.k - 1 loop
                for oy in 0 to v_oh - 1 loop
                    for ox in 0 to v_ow - 1 loop
                        for c in 0 to v_sh.c - 1 loop
                            v_idle := 0;
                            loop
                                tick(rand_int(100) < G_STEP, k, oy, ox, c);
                                exit when v_taken;
                                v_idle := v_idle + 1;
                                if v_idle > 5000 then
                                    report "FAIL: shape " & integer'image(s) & " hangs at k oy ox c " & integer'image(k) & " " & integer'image(oy)
                                        & " " & integer'image(ox) & " " & integer'image(c) severity failure;
                                end if;
                            end loop;
                        end loop;
                    end loop;
                end loop;
            end loop;
            if not G_DDR and G_STEP = 100 and v_clocks > v_exp_clocks + v_margin then
                err("took " & integer'image(v_clocks) & " clocks, at most " & integer'image(v_exp_clocks + v_margin) & " expected");
            end if;
            report "shape " & integer'image(s) & ": " & integer'image(v_clocks) & " clocks, the schedule of two registers takes "
                & integer'image(v_exp_clocks) & ", " & integer'image(v_reads) & " reads";

            -- nothing may come after the last term
            for i in 1 to 40 loop
                tick(false, 0, 0, 0, 0);
                if s_ready = '1' then
                    err("a term after the last one");
                end if;
            end loop;
            if v_reads /= v_exp_reads or v_wp /= v_rp then
                err(integer'image(v_reads) & " reads, expected " & integer'image(v_exp_reads));
            end if;
        end loop;

        report "terms: " & integer'image(v_steps) & ", most reads in flight: " & integer'image(v_max_open)
               & ", errors: " & integer'image(v_errors);
        if v_errors > 0 or v_steps = 0 then
            report "FAIL" severity failure;
        else
            report "PASS";
        end if;
        s_finished <= true;
        wait;
    end process stim;
end architecture sim;
