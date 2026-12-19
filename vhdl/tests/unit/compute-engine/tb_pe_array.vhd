-- Author: Roman Riazanov
-- self-checking unit testbench for pe_array (task 4.3, docs/plans/lane-unroll.md), modelled on tb_pe_lane
-- the reference adds x * w of every accepted term in integers, per lane, with a different random weight vector per lane
-- on every term; the window x is shared by all lanes. Every clock is checked: o_acc_valid must be 1 exactly in the clock
-- after the 4th enabled edge (the edge that takes the last term counts as the 1st) and for one clock only, and all 16
-- lanes of o_acc must then be the reference sums
-- tests: 1 lane_extremes, 2 single_term, 3 back_to_back, 4 gaps, 5 reset_mid, 6 random
-- run from vhdl/ (GHDL, VHDL-2008):
-- ghdl -a --std=08 --workdir=<dir> src/camus_pkg.vhd src/compute-engine/pe_lane.vhd src/compute-engine/pe_array.vhd tests/unit/compute-engine/tb_pe_array.vhd
-- ghdl -e --std=08 --workdir=<dir> tb_pe_array
-- ghdl -r --std=08 --workdir=<dir> tb_pe_array -gG_STALL=50 -gG_BUBBLE=30 -gG_SEED=2
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

use work.camus_pkg.all;

entity tb_pe_array is
    generic (
        G_STALL : natural := 30; -- chance in percent that a clock has i_en = 0
        G_BUBBLE : natural := 20; -- chance in percent that an enabled clock carries no term
        G_SEED : positive := 1
    );
end entity tb_pe_array;

architecture sim of tb_pe_array is
    constant C_PERIOD : time := 5 ns;
    constant C_EDGES : positive := 4; -- enabled edges from taking the last term to the result
    constant C_MAX_REPORTS : natural := 10;

    subtype taps_t is std_logic_vector(TAPS * ACT_W - 1 downto 0);
    subtype wgts_t is std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0);
    subtype accs_t is std_logic_vector(LANES * ACC_W - 1 downto 0);
    type ints_t is array (0 to LANES - 1) of integer;

    signal s_clk : std_logic := '0';
    signal s_rst : std_logic := '1';
    signal s_en, s_valid, s_first, s_last : std_logic := '0';
    signal s_bias : accs_t := (others => '0');
    signal s_win : taps_t := (others => '0');
    signal s_wgt : wgts_t := (others => '0');
    signal s_acc : accs_t;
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

    dut : entity work.pe_array
        port map (
            i_clk => s_clk, i_rst => s_rst, i_en => s_en, i_valid => s_valid, i_first => s_first, i_last => s_last,
            i_bias => s_bias, i_win => s_win, i_wgt => s_wgt,
            o_acc => s_acc, o_acc_valid => s_acc_valid
        );

    stim : process
        type pend_t is record
            due : boolean; -- a result leaves here
            sum : ints_t;
        end record;
        type pend_arr_t is array (1 to C_EDGES) of pend_t;
        constant C_ZEROS : ints_t := (others => 0);
        constant C_NONE : pend_t := (false, C_ZEROS);

        variable v_seed1 : positive := G_SEED;
        variable v_seed2 : positive := 7;
        variable v_r : real;
        variable v_sum : ints_t := C_ZEROS; -- reference of the running element, per lane
        variable v_pend : pend_arr_t := (others => C_NONE); -- by enabled edges since the last term was taken
        variable v_exp : pend_t := C_NONE; -- what the outputs must show after the last edge
        variable v_results, v_errors, v_stalled, v_bubbles : natural := 0;
        variable v_test : natural := 0;
        variable v_n : positive;
        variable v_win : taps_t;
        variable v_wgt : wgts_t;
        variable v_bias : ints_t;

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

        -- a different random weight vector for every lane
        impure function rand_wgts return wgts_t is
            variable v : wgts_t;
        begin
            for i in 0 to LANES * TAPS - 1 loop
                v(ACT_W * i + ACT_W - 1 downto ACT_W * i) := std_logic_vector(to_unsigned(rand_int(2 ** ACT_W), ACT_W));
            end loop;
            return v;
        end function rand_wgts;

        function all_taps(x : integer) return taps_t is
            variable v : taps_t;
        begin
            for t in 0 to TAPS - 1 loop
                v(ACT_W * t + ACT_W - 1 downto ACT_W * t) := std_logic_vector(to_signed(x, ACT_W));
            end loop;
            return v;
        end function all_taps;

        -- lane l has x_lane on all taps, every other lane x_other
        function lane_wgts(l : natural; x_lane, x_other : integer) return wgts_t is
            variable v : wgts_t;
        begin
            for i in 0 to LANES * TAPS - 1 loop
                if i / TAPS = l then
                    v(ACT_W * i + ACT_W - 1 downto ACT_W * i) := std_logic_vector(to_signed(x_lane, ACT_W));
                else
                    v(ACT_W * i + ACT_W - 1 downto ACT_W * i) := std_logic_vector(to_signed(x_other, ACT_W));
                end if;
            end loop;
            return v;
        end function lane_wgts;

        -- weight byte 9l + t = 9l + t (wraps past 127): every lane and tap differs
        function ramp_wgts return wgts_t is
            variable v : wgts_t;
        begin
            for i in 0 to LANES * TAPS - 1 loop
                v(ACT_W * i + ACT_W - 1 downto ACT_W * i) := std_logic_vector(to_unsigned(i mod 256, ACT_W));
            end loop;
            return v;
        end function ramp_wgts;

        function ramp_taps return taps_t is
            variable v : taps_t;
        begin
            for t in 0 to TAPS - 1 loop
                v(ACT_W * t + ACT_W - 1 downto ACT_W * t) := std_logic_vector(to_signed(t + 1, ACT_W));
            end loop;
            return v;
        end function ramp_taps;

        impure function rand_biases return ints_t is
            variable v : ints_t;
        begin
            for l in 0 to LANES - 1 loop
                v(l) := rand_int(2000001) - 1000000;
            end loop;
            return v;
        end function rand_biases;

        function to_accs(b : ints_t) return accs_t is
            variable v : accs_t;
        begin
            for l in 0 to LANES - 1 loop
                v(ACC_W * l + ACC_W - 1 downto ACC_W * l) := std_logic_vector(to_signed(b(l), ACC_W));
            end loop;
            return v;
        end function to_accs;

        function bit_of(b : boolean) return std_logic is
        begin
            if b then
                return '1';
            end if;
            return '0';
        end function bit_of;

        function same(x : integer) return ints_t is
        begin
            return (others => x);
        end function same;

        function dot(a : taps_t; b : wgts_t; l : natural) return integer is
            variable v : integer := 0;
        begin
            for t in 0 to TAPS - 1 loop
                v := v + to_integer(signed(a(ACT_W * t + ACT_W - 1 downto ACT_W * t)))
                     * to_integer(signed(b(ACT_W * (TAPS * l + t) + ACT_W - 1 downto ACT_W * (TAPS * l + t))));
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
        procedure cycle(en, valid, first, last : std_logic; bias : ints_t; win : taps_t; wgt : wgts_t) is
            variable v_new : pend_t;
        begin
            s_en <= en;
            s_valid <= valid;
            s_first <= first;
            s_last <= last;
            s_bias <= to_accs(bias);
            s_win <= win;
            s_wgt <= wgt;
            wait until rising_edge(s_clk);
            if (s_acc_valid = '1') /= v_exp.due or (s_acc_valid /= '0' and s_acc_valid /= '1') then
                err("o_acc_valid is " & std_logic'image(s_acc_valid) & ", expected a result: " & boolean'image(v_exp.due));
            elsif v_exp.due then
                v_results := v_results + 1;
                for l in 0 to LANES - 1 loop
                    if to_integer(signed(s_acc(ACC_W * l + ACC_W - 1 downto ACC_W * l))) /= v_exp.sum(l) then
                        err("lane " & integer'image(l) & " o_acc "
                            & integer'image(to_integer(signed(s_acc(ACC_W * l + ACC_W - 1 downto ACC_W * l))))
                            & ", expected " & integer'image(v_exp.sum(l)));
                    end if;
                end loop;
            end if;
            -- the edge that just passed
            v_exp := C_NONE;
            if s_rst = '1' then
                v_pend := (others => C_NONE);
            elsif en = '1' then
                v_new := C_NONE;
                if valid = '1' then
                    for l in 0 to LANES - 1 loop
                        if first = '1' then
                            v_sum(l) := bias(l);
                        end if;
                        v_sum(l) := v_sum(l) + dot(win, wgt, l);
                    end loop;
                    if last = '1' then
                        v_new := (true, v_sum);
                    end if;
                end if;
                v_pend := v_new & v_pend(1 to C_EDGES - 1);
                v_exp := v_pend(C_EDGES);
            end if;
        end procedure cycle;

        -- one term, after random stalls and bubbles with garbage on everything that must be ignored
        procedure term(first, last : std_logic; bias : ints_t; win : taps_t; wgt : wgts_t) is
        begin
            loop
                if rand_int(100) < G_STALL then
                    v_stalled := v_stalled + 1;
                    cycle('0', '1', '1', '1', rand_biases, rand_taps, rand_wgts);
                elsif rand_int(100) < G_BUBBLE then
                    v_bubbles := v_bubbles + 1;
                    cycle('1', '0', '1', '1', rand_biases, rand_taps, rand_wgts);
                else
                    exit;
                end if;
            end loop;
            cycle('1', '1', first, last, bias, win, wgt);
        end procedure term;

        -- n terms with the same operands
        procedure element(n : positive; bias : ints_t; win : taps_t; wgt : wgts_t) is
            variable v_f, v_l : std_logic;
        begin
            for i in 1 to n loop
                v_f := '1' when i = 1 else '0';
                v_l := '1' when i = n else '0';
                if i = 1 then
                    term(v_f, v_l, bias, win, wgt);
                else
                    term(v_f, v_l, rand_biases, win, wgt); -- the bias only counts on the first term
                end if;
            end loop;
        end procedure element;

        -- n terms with new random operands on every term and a random bias per lane
        procedure rand_element(n : positive) is
            variable v_f, v_l : std_logic;
            variable v_b : ints_t;
        begin
            v_b := rand_biases;
            for i in 1 to n loop
                v_f := '1' when i = 1 else '0';
                v_l := '1' when i = n else '0';
                if i = 1 then
                    term(v_f, v_l, v_b, rand_taps, rand_wgts);
                else
                    term(v_f, v_l, rand_biases, rand_taps, rand_wgts);
                end if;
            end loop;
        end procedure rand_element;

        -- enabled clocks without a term until the pipeline is empty
        procedure flush is
        begin
            for i in 1 to C_EDGES + 1 loop
                cycle('1', '0', '1', '1', rand_biases, rand_taps, rand_wgts);
            end loop;
        end procedure flush;
    begin
        for i in 1 to 3 loop
            wait until rising_edge(s_clk);
        end loop;
        s_rst <= '0';

        -- 1 lane_extremes: the largest products in one lane at a time, so a slice that is off by one lane shows
        v_test := 1;
        element(1, C_ZEROS, all_taps(-128), lane_wgts(15, -128, 0));
        element(1, C_ZEROS, all_taps(-128), lane_wgts(0, -128, 0));
        for l in 0 to LANES - 1 loop
            element(1, C_ZEROS, all_taps(-128), lane_wgts(l, -128, 0));
            element(1, same(5), all_taps(127), lane_wgts(l, 127, -128));
        end loop;
        -- all lanes at once, the longest element of the network (C = 64) and far beyond it
        element(1, C_ZEROS, all_taps(-128), lane_wgts(0, -128, -128));
        element(1, C_ZEROS, all_taps(-128), lane_wgts(0, 127, 127));
        element(64, C_ZEROS, all_taps(-128), lane_wgts(0, -128, -128));
        element(2000, C_ZEROS, all_taps(-128), lane_wgts(0, -128, -128));
        -- sums that end at 2^31 - 1 in lane 5 and at -2^31 + 1 in lane 6 (x = -128 on all taps)
        v_bias := C_ZEROS;
        v_bias(5) := integer'high - 147456;
        v_bias(6) := -2147483647 + 146304;
        v_wgt := lane_wgts(0, -128, -128);
        for t in 0 to TAPS - 1 loop
            v_wgt(ACT_W * (TAPS * 6 + t) + ACT_W - 1 downto ACT_W * (TAPS * 6 + t)) := std_logic_vector(to_signed(127, ACT_W));
        end loop;
        element(1, v_bias, all_taps(-128), v_wgt);
        -- every lane and tap has its own weight, a swapped lane or tap changes the sums
        element(1, C_ZEROS, ramp_taps, ramp_wgts);
        flush;

        -- 2 single_term: elements of one term, one result per enabled clock (a 1x1 layer with C = 1)
        v_test := 2;
        for i in 1 to 200 loop
            cycle('1', '1', '1', '1', rand_biases, rand_taps, rand_wgts);
        end loop;
        flush;

        -- 3 back_to_back: elements of 1 to 4 terms, a term in every clock, no stalls
        v_test := 3;
        for e in 1 to 100 loop
            v_n := 1 + rand_int(4);
            v_bias := rand_biases;
            for i in 1 to v_n loop
                if i = 1 then
                    cycle('1', '1', '1', bit_of(i = v_n), v_bias, rand_taps, rand_wgts);
                else
                    cycle('1', '1', '0', bit_of(i = v_n), rand_biases, rand_taps, rand_wgts);
                end if;
            end loop;
        end loop;
        flush;

        -- 4 gaps: a bubble, a stall or both between all terms of an element
        v_test := 4;
        for e in 1 to 60 loop
            v_n := 2 + rand_int(5);
            v_bias := rand_biases;
            for i in 1 to v_n loop
                case rand_int(3) is
                    when 0 => cycle('1', '0', '1', '1', rand_biases, rand_taps, rand_wgts);
                    when 1 => cycle('0', '1', '1', '1', rand_biases, rand_taps, rand_wgts);
                    when others =>
                        cycle('1', '0', '1', '1', rand_biases, rand_taps, rand_wgts);
                        cycle('0', '0', '1', '1', rand_biases, rand_taps, rand_wgts);
                end case;
                if i = 1 then
                    cycle('1', '1', '1', bit_of(i = v_n), v_bias, rand_taps, rand_wgts);
                else
                    cycle('1', '1', '0', bit_of(i = v_n), rand_biases, rand_taps, rand_wgts);
                end if;
            end loop;
        end loop;
        flush;

        -- 5 reset_mid: a reset drops everything in the pipeline, also with i_en = 0, and the next element is right
        v_test := 5;
        for r in 1 to 20 loop
            for i in 1 to 1 + rand_int(C_EDGES) loop
                cycle('1', '1', '1', '1', rand_biases, rand_taps, rand_wgts);
            end loop;
            s_rst <= '1';
            cycle('0', '1', '1', '1', rand_biases, rand_taps, rand_wgts);
            s_rst <= '0';
            rand_element(3);
            flush;
        end loop;

        -- 6 random: elements of 1 to 64 terms with random stalls and bubbles
        v_test := 6;
        for e in 1 to 500 loop
            rand_element(1 + rand_int(64));
        end loop;
        flush;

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
