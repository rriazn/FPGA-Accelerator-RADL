-- Author: Olimjon Mirzayusupov
-- self-checking unit testbench for pe_lane (task 4.2, docs/plans/window-unroll.md)
-- the reference adds x * w of every accepted term in integers, so it does not follow the stages of the RTL
-- every clock is checked: o_acc_valid must be 1 exactly in the clock after the LANE_EDGES-th enabled edge (camus_pkg, 5;
-- the edge that takes the last term counts as the 1st; the 4th until the group sums of 2026-12-26) and for one clock only,
-- o_acc must then be the reference sum; so this testbench checks that LANE_EDGES matches the stages of pe_lane
-- tests: 1 int8 extremes and bias extremes, 2 one result per clock (elements of one term), 3 random elements with
-- stalls (i_en = 0) and bubbles (i_valid = 0, garbage on all other inputs), 4 reset with terms in the pipeline
-- run from vhdl/ (GHDL, VHDL-2008):
-- ghdl -a --std=08 --workdir=<dir> src/camus_pkg.vhd src/compute-engine/pe_lane.vhd tests/unit/compute-engine/tb_pe_lane.vhd
-- ghdl -e --std=08 --workdir=<dir> tb_pe_lane
-- ghdl -r --std=08 --workdir=<dir> tb_pe_lane -gG_STALL=50 -gG_BUBBLE=30 -gG_SEED=2
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

use work.camus_pkg.all;

entity tb_pe_lane is
    generic (
        G_STALL : natural := 30; -- chance in percent that a clock has i_en = 0
        G_BUBBLE : natural := 20; -- chance in percent that an enabled clock carries no term
        G_SEED : positive := 1
    );
end entity tb_pe_lane;

architecture sim of tb_pe_lane is
    constant C_PERIOD : time := 5 ns;
    constant C_EDGES : positive := LANE_EDGES; -- enabled edges from taking the last term to the result
    constant C_MAX_REPORTS : natural := 10;

    subtype taps_t is std_logic_vector(TAPS * ACT_W - 1 downto 0);

    signal s_clk : std_logic := '0';
    signal s_rst : std_logic := '1';
    signal s_en, s_valid, s_first, s_last : std_logic := '0';
    signal s_bias : acc_t := (others => '0');
    signal s_win, s_wgt : taps_t := (others => '0');
    signal s_acc : acc_t;
    signal s_acc_valid : std_logic;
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

    dut : entity work.pe_lane
        port map (
            i_clk => s_clk, i_rst => s_rst, i_en => s_en, i_valid => s_valid, i_first => s_first, i_last => s_last,
            i_bias => s_bias, i_win => s_win, i_wgt => s_wgt,
            o_acc => s_acc, o_acc_valid => s_acc_valid
        );

    stim : process
        type pend_t is record
            due : boolean; -- a result leaves here
            sum : integer;
        end record;
        type pend_arr_t is array (1 to C_EDGES) of pend_t;

        variable v_seed1 : positive := G_SEED;
        variable v_seed2 : positive := 7;
        variable v_r : real;
        variable v_sum : integer := 0; -- reference of the running element
        variable v_pend : pend_arr_t := (others => (false, 0)); -- by enabled edges since the last term was taken
        variable v_exp : pend_t := (false, 0); -- what the outputs must show after the last edge
        variable v_results, v_errors, v_stalled, v_bubbles : natural := 0;
        variable v_test : natural := 0;
        variable v_n : positive;
        variable v_win, v_wgt : taps_t;
        variable v_bias : integer;

        impure function rand_int(n : positive) return natural is
        begin
            uniform(v_seed1, v_seed2, v_r);
            return minimum(natural(floor(v_r * real(n))), n - 1);
        end function rand_int;

        impure function rand_taps return taps_t is
            variable v : taps_t;
        begin
            for t in 0 to TAPS - 1 loop
                v(ACT_W * t + ACT_W - 1 downto ACT_W * t) := std_logic_vector(to_unsigned(rand_int(2 ** ACT_W), ACT_W));
            end loop;
            return v;
        end function rand_taps;

        function all_taps(x : integer) return taps_t is
            variable v : taps_t;
        begin
            for t in 0 to TAPS - 1 loop
                v(ACT_W * t + ACT_W - 1 downto ACT_W * t) := std_logic_vector(to_signed(x, ACT_W));
            end loop;
            return v;
        end function all_taps;

        impure function rand_bias return integer is
        begin
            return rand_int(2000001) - 1000000;
        end function rand_bias;

        function dot(a, b : taps_t) return integer is
            variable v : integer := 0;
        begin
            for t in 0 to TAPS - 1 loop
                v := v + to_integer(signed(a(ACT_W * t + ACT_W - 1 downto ACT_W * t)))
                     * to_integer(signed(b(ACT_W * t + ACT_W - 1 downto ACT_W * t)));
            end loop;
            return v;
        end function dot;

        procedure err(msg : string) is
        begin
            v_errors := v_errors + 1;
            if v_errors <= C_MAX_REPORTS then
                report "test " & integer'image(v_test) & ": " & msg severity error;
            end if;
        end procedure err;

        -- one clock: drive right after an edge, wait for the next edge; the outputs still show the edge before it
        procedure cycle(en, valid, first, last : std_logic; bias : integer; win, wgt : taps_t) is
            variable v_new : pend_t;
        begin
            s_en <= en;
            s_valid <= valid;
            s_first <= first;
            s_last <= last;
            s_bias <= to_signed(bias, ACC_W);
            s_win <= win;
            s_wgt <= wgt;
            wait until rising_edge(s_clk);
            if (s_acc_valid = '1') /= v_exp.due or (s_acc_valid /= '0' and s_acc_valid /= '1') then
                err("o_acc_valid is " & std_logic'image(s_acc_valid) & ", expected a result: " & boolean'image(v_exp.due));
            elsif v_exp.due then
                v_results := v_results + 1;
                if to_integer(s_acc) /= v_exp.sum then
                    err("o_acc " & integer'image(to_integer(s_acc)) & ", expected " & integer'image(v_exp.sum));
                end if;
            end if;
            -- the edge that just passed
            v_exp := (false, 0);
            if s_rst = '1' then
                v_pend := (others => (false, 0));
            elsif en = '1' then
                v_new := (false, 0);
                if valid = '1' then
                    if first = '1' then
                        v_sum := bias;
                    end if;
                    v_sum := v_sum + dot(win, wgt);
                    if last = '1' then
                        v_new := (true, v_sum);
                    end if;
                end if;
                v_pend := v_new & v_pend(1 to C_EDGES - 1);
                v_exp := v_pend(C_EDGES);
            end if;
        end procedure cycle;

        -- one term, after random stalls and bubbles with garbage on everything that must be ignored
        procedure term(first, last : std_logic; bias : integer; win, wgt : taps_t) is
        begin
            loop
                if rand_int(100) < G_STALL then
                    v_stalled := v_stalled + 1;
                    cycle('0', '1', '1', '1', rand_bias, rand_taps, rand_taps);
                elsif rand_int(100) < G_BUBBLE then
                    v_bubbles := v_bubbles + 1;
                    cycle('1', '0', '1', '1', rand_bias, rand_taps, rand_taps);
                else
                    exit;
                end if;
            end loop;
            cycle('1', '1', first, last, bias, win, wgt);
        end procedure term;

        -- n terms with the same operands
        procedure element(n : positive; bias : integer; win, wgt : taps_t) is
            variable v_f, v_l : std_logic;
        begin
            for i in 1 to n loop
                v_f := '1' when i = 1 else '0';
                v_l := '1' when i = n else '0';
                if i = 1 then
                    term(v_f, v_l, bias, win, wgt);
                else
                    term(v_f, v_l, rand_bias, win, wgt); -- the bias only counts on the first term
                end if;
            end loop;
        end procedure element;

        -- enabled clocks without a term until the pipeline is empty
        procedure flush is
        begin
            for i in 1 to C_EDGES + 1 loop
                cycle('1', '0', '1', '1', rand_bias, rand_taps, rand_taps);
            end loop;
        end procedure flush;
    begin
        for i in 1 to 3 loop
            wait until rising_edge(s_clk);
        end loop;
        s_rst <= '0';

        -- 1: the largest products and sums of both signs, the longest element of the network (C = 64) and far beyond it
        v_test := 1;
        element(1, 0, all_taps(-128), all_taps(-128));
        element(1, 0, all_taps(-128), all_taps(127));
        element(64, 0, all_taps(-128), all_taps(-128));
        element(64, 0, all_taps(127), all_taps(-128));
        element(2000, 0, all_taps(-128), all_taps(-128));
        element(1, integer'high - 147456, all_taps(-128), all_taps(-128)); -- ends at 2^31 - 1
        element(1, -2147483647 + 146304, all_taps(127), all_taps(-128)); -- ends at -2^31 + 1
        -- one tap at a time, so a lost or swapped tap shows
        for t in 0 to TAPS - 1 loop
            v_win := (others => '0');
            v_win(ACT_W * t + ACT_W - 1 downto ACT_W * t) := std_logic_vector(to_signed(t + 1, ACT_W));
            for u in 0 to TAPS - 1 loop
                v_wgt := (others => '0');
                v_wgt(ACT_W * u + ACT_W - 1 downto ACT_W * u) := std_logic_vector(to_signed(10 + u, ACT_W));
                element(1, 0, v_win, v_wgt);
            end loop;
        end loop;
        flush;

        -- 2: elements of one term, one result per enabled clock (a 1x1 layer with C = 1)
        v_test := 2;
        for i in 1 to 200 loop
            v_win := rand_taps;
            cycle('1', '1', '1', '1', rand_bias, v_win, rand_taps);
        end loop;
        flush;

        -- 3: random elements of 1 to 40 terms
        v_test := 3;
        for e in 1 to 500 loop
            v_n := 1 + rand_int(40);
            v_bias := rand_bias;
            for i in 1 to v_n loop
                if i = 1 and i = v_n then
                    term('1', '1', v_bias, rand_taps, rand_taps);
                elsif i = 1 then
                    term('1', '0', v_bias, rand_taps, rand_taps);
                elsif i = v_n then
                    term('0', '1', rand_bias, rand_taps, rand_taps);
                else
                    term('0', '0', rand_bias, rand_taps, rand_taps);
                end if;
            end loop;
        end loop;
        flush;

        -- 4: a reset drops everything in the pipeline, also with i_en = 0, and the next element is right
        v_test := 4;
        for r in 1 to 20 loop
            for i in 1 to 1 + rand_int(C_EDGES) loop
                cycle('1', '1', '1', '1', rand_bias, rand_taps, rand_taps);
            end loop;
            s_rst <= '1';
            cycle('0', '1', '1', '1', rand_bias, rand_taps, rand_taps);
            s_rst <= '0';
            element(3, rand_bias, rand_taps, rand_taps);
            flush;
        end loop;

        report "results: " & integer'image(v_results) & ", stalled clocks: " & integer'image(v_stalled)
               & ", bubbles: " & integer'image(v_bubbles) & ", errors: " & integer'image(v_errors);
        if v_errors > 0 or v_results < 700 then
            report "FAIL" severity failure;
        else
            report "PASS";
        end if;
        s_finished <= true;
        wait;
    end process stim;
end architecture sim;
