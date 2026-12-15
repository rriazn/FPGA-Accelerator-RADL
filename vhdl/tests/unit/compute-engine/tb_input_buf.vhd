-- Author: Olimjon Mirzayusupov
-- self-checking unit testbench for input_buf, a reference byte array models the RAM and the one clock read
-- every clock compares o_rd_data with the model: fill and pipelined readback, hold with i_rd_en = 0,
-- out of range reads, rewrite of half the beats, random reads, writes and reads to different beats in one clock
-- o_rd_word is compared in the same clocks with the whole beat around the byte address, only for in range reads
-- run from vhdl/ (GHDL, VHDL-2008):
-- ghdl -a --std=08 --workdir=<dir> src/camus_pkg.vhd src/compute-engine/input_buf.vhd tests/unit/compute-engine/tb_input_buf.vhd
-- ghdl -e --std=08 --workdir=<dir> tb_input_buf
-- ghdl -r --std=08 --workdir=<dir> tb_input_buf -gG_BYTES=1024 -gG_DATA_W=128 -gG_SEED=3
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

use work.camus_pkg.all;

entity tb_input_buf is
    generic (
        G_BYTES : positive := 1024;
        G_DATA_W : positive := AXI_DATA_W;
        G_SEED : positive := 1
    );
end entity tb_input_buf;

architecture sim of tb_input_buf is
    constant C_PERIOD : time := 5 ns;
    constant C_BEAT_BYTES : positive := G_DATA_W / 8;
    constant C_DEPTH : natural := G_BYTES / C_BEAT_BYTES;
    constant C_MAX_REPORTS : natural := 10;

    type byte_arr_t is array (natural range <>) of std_logic_vector(7 downto 0);
    subtype addr_t is unsigned(AXI_ADDR_W - 1 downto 0);
    subtype beat_t is std_logic_vector(G_DATA_W - 1 downto 0);

    signal s_clk : std_logic := '0';
    signal s_wr_en : std_logic := '0';
    signal s_wr_idx : addr_t := (others => '0');
    signal s_wr_data : beat_t := (others => '0');
    signal s_rd_en : std_logic := '0';
    signal s_rd_addr : addr_t := (others => '0');
    signal s_rd_data : act_t;
    signal s_rd_word : beat_t;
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

    dut : entity work.input_buf
        generic map (
            G_BYTES => G_BYTES,
            G_DATA_W => G_DATA_W
        )
        port map (
            i_clk => s_clk,
            i_wr_en => s_wr_en,
            i_wr_idx => s_wr_idx,
            i_wr_data => s_wr_data,
            i_rd_en => s_rd_en,
            i_rd_addr => s_rd_addr,
            o_rd_data => s_rd_data,
            o_rd_word => s_rd_word
        );

    stim : process
        constant C_ZERO_BEAT : beat_t := (others => '0');

        variable v_seed1 : positive := G_SEED;
        variable v_seed2 : positive := 1;
        variable v_r : real;
        variable v_checks : natural := 0;
        variable v_word_checks : natural := 0;
        variable v_errors : natural := 0;
        variable v_test : natural := 0;
        -- reference RAM content
        variable v_ref : byte_arr_t(0 to G_BYTES - 1) := (others => (others => '0'));
        -- model of o_rd_data: value after the last edge, its address and test, clocks held since the read
        variable v_exp : std_logic_vector(7 downto 0) := (others => '0');
        variable v_exp_addr : addr_t := (others => '0');
        variable v_exp_test : natural := 0;
        variable v_exp_hold : natural := 0;
        variable v_exp_valid : boolean := false;
        -- model of o_rd_word, only defined after an in range read
        variable v_exp_word : beat_t := (others => '0');
        variable v_exp_word_ok : boolean := false;
        variable v_perm : integer_vector(0 to C_DEPTH - 1);
        variable v_n, v_j, v_tmp, v_a, v_b, v_nz : natural;
        variable v_prev_a : integer;
        variable v_beat : beat_t;

        function ua(v : natural) return addr_t is
        begin
            return to_unsigned(v, AXI_ADDR_W);
        end function ua;

        -- uniform in 0 .. n - 1
        impure function rand_int(n : positive) return natural is
        begin
            uniform(v_seed1, v_seed2, v_r);
            return minimum(natural(floor(v_r * real(n))), n - 1);
        end function rand_int;

        impure function rand_beat return beat_t is
            variable v : beat_t;
        begin
            for j in 0 to C_BEAT_BYTES - 1 loop
                v(8 * j + 7 downto 8 * j) := std_logic_vector(to_unsigned(rand_int(256), 8));
            end loop;
            return v;
        end function rand_beat;

        impure function rand_in return addr_t is
        begin
            return ua(rand_int(G_BYTES));
        end function rand_in;

        -- out of range: half just above G_BYTES (aliases an in range byte if only low bits were used), half anywhere
        impure function rand_oor return addr_t is
            variable v : addr_t;
        begin
            if rand_int(2) = 0 then
                return ua(G_BYTES + rand_int(G_BYTES));
            end if;
            v := to_unsigned(rand_int(65536), 16) & to_unsigned(rand_int(65536), 16);
            if v < G_BYTES then
                v(AXI_ADDR_W - 1) := '1';
            end if;
            return v;
        end function rand_oor;

        -- the byte the RAM gives for a byte address, 0 at or above G_BYTES (range check before to_integer)
        impure function ref_byte(addr : addr_t) return std_logic_vector is
        begin
            if addr >= G_BYTES then
                return x"00";
            end if;
            return v_ref(to_integer(addr));
        end function ref_byte;

        -- the beat around an in range byte address, its lowest byte in bits 7 to 0
        impure function ref_word(addr : addr_t) return beat_t is
            variable v : beat_t;
            variable v_base : natural;
        begin
            v_base := (to_integer(addr) / C_BEAT_BYTES) * C_BEAT_BYTES;
            for j in 0 to C_BEAT_BYTES - 1 loop
                v(8 * j + 7 downto 8 * j) := v_ref(v_base + j);
            end loop;
            return v;
        end function ref_word;

        -- both outputs against the model, called in the delta of a rising edge, so it still shows the previous edge
        procedure check_out is
        begin
            if not v_exp_valid then
                return;
            end if;
            v_checks := v_checks + 1;
            if std_logic_vector(s_rd_data) /= v_exp then
                v_errors := v_errors + 1;
                if v_errors <= C_MAX_REPORTS then
                    report "test " & integer'image(v_exp_test)
                        & ", addr 0x" & to_hstring(std_logic_vector(v_exp_addr))
                        & ", held " & integer'image(v_exp_hold) & " clocks"
                        & ": got 0x" & to_hstring(std_logic_vector(s_rd_data))
                        & ", expected 0x" & to_hstring(v_exp)
                        severity error;
                end if;
            end if;
            if v_exp_word_ok then
                v_word_checks := v_word_checks + 1;
                if s_rd_word /= v_exp_word then
                    v_errors := v_errors + 1;
                    if v_errors <= C_MAX_REPORTS then
                        report "test " & integer'image(v_exp_test)
                            & ", word at addr 0x" & to_hstring(std_logic_vector(v_exp_addr))
                            & ", held " & integer'image(v_exp_hold) & " clocks"
                            & ": got 0x" & to_hstring(s_rd_word)
                            & ", expected 0x" & to_hstring(v_exp_word)
                            severity error;
                    end if;
                end if;
            end if;
        end procedure check_out;

        -- one clock: drive the inputs right after an edge, wait for the next edge, check, then model that edge
        procedure cycle(rd_en : std_logic; rd_addr : addr_t; wr_en : std_logic; wr_idx : natural; wr_data : beat_t) is
        begin
            s_rd_en <= rd_en;
            s_rd_addr <= rd_addr;
            s_wr_en <= wr_en;
            s_wr_idx <= ua(wr_idx);
            s_wr_data <= wr_data;
            wait until rising_edge(s_clk);
            check_out;
            -- read before write, the tests never read and write the same beat in one clock
            if rd_en = '1' then
                v_exp := ref_byte(rd_addr);
                v_exp_addr := rd_addr;
                v_exp_test := v_test;
                v_exp_hold := 0;
                v_exp_valid := true;
                v_exp_word_ok := rd_addr < G_BYTES;
                if v_exp_word_ok then
                    v_exp_word := ref_word(rd_addr);
                end if;
            else
                v_exp_hold := v_exp_hold + 1;
            end if;
            if wr_en = '1' then
                for j in 0 to C_BEAT_BYTES - 1 loop
                    v_ref(wr_idx * C_BEAT_BYTES + j) := wr_data(8 * j + 7 downto 8 * j);
                end loop;
            end if;
        end procedure cycle;

        procedure rd(addr : addr_t) is
        begin
            cycle('1', addr, '0', 0, C_ZERO_BEAT);
        end procedure rd;

        procedure idle(addr : addr_t) is
        begin
            cycle('0', addr, '0', 0, C_ZERO_BEAT);
        end procedure idle;

        procedure wr(idx : natural; data : beat_t) is
        begin
            cycle('0', rand_in, '1', idx, data);
        end procedure wr;
    begin
        assert G_DATA_W mod 8 = 0 and C_DEPTH >= 1 and G_BYTES mod C_BEAT_BYTES = 0
            report "bad generics: G_BYTES " & integer'image(G_BYTES) & ", G_DATA_W " & integer'image(G_DATA_W)
            severity failure;
        wait until rising_edge(s_clk);

        -- 1: fill every beat, then every byte back to back
        v_test := 1;
        for b in 0 to C_DEPTH - 1 loop
            wr(b, rand_beat);
        end loop;
        for i in 0 to G_BYTES - 1 loop
            rd(ua(i));
        end loop;

        -- 2: hold, i_rd_en = 0 for 0 to 20 clocks while i_rd_addr changes every clock
        v_test := 2;
        for rep in 0 to 199 loop
            rd(rand_in);
            v_n := rand_int(21);
            for c in 1 to v_n loop
                if rand_int(10) = 0 then
                    idle(rand_oor);
                else
                    idle(rand_in);
                end if;
            end loop;
        end loop;

        -- 3: out of range reads 0, each one after a non-zero byte so that a hold would show
        v_test := 3;
        v_nz := G_BYTES;
        for i in G_BYTES - 1 downto 0 loop
            if v_ref(i) /= x"00" then
                v_nz := i;
                exit;
            end if;
        end loop;
        if v_nz = G_BYTES then
            wr(C_DEPTH - 1, (others => '1'));
            v_nz := G_BYTES - 1;
        end if;
        rd(ua(v_nz));
        rd(ua(G_BYTES));
        rd(ua(v_nz));
        rd(ua(G_BYTES + 1));
        rd(ua(v_nz));
        rd(ua(2 * G_BYTES));
        rd(ua(v_nz));
        rd(ua(G_BYTES + v_nz));
        rd(ua(v_nz));
        rd(ua(2 * G_BYTES + v_nz));
        rd(ua(v_nz));
        rd(x"7FFFFFFF");
        rd(ua(v_nz));
        rd(x"80000000" + v_nz);
        rd(ua(v_nz));
        rd(x"FFFFFFF0");
        rd(ua(v_nz));
        rd(x"FFFFFFFF");
        -- in range again
        rd(ua(v_nz));
        rd(ua(0));
        rd(ua(G_BYTES - 1));
        -- hold with an out of range address, then a held 0 with an in range address
        rd(ua(v_nz));
        idle(x"FFFFFFFF");
        idle(ua(G_BYTES));
        idle(x"FFFFFFF0");
        rd(x"FFFFFFFF");
        idle(ua(v_nz));
        idle(ua(v_nz));
        rd(ua(v_nz));
        idle(ua(0));

        -- 4: rewrite a random half of the beats in random order (every byte changes), some clocks with
        -- i_wr_en = 0 and garbage on the write port, then everything back, highest address first
        v_test := 4;
        for i in 0 to C_DEPTH - 1 loop
            v_perm(i) := i;
        end loop;
        for i in C_DEPTH - 1 downto 1 loop
            v_j := rand_int(i + 1);
            v_tmp := v_perm(i);
            v_perm(i) := v_perm(v_j);
            v_perm(v_j) := v_tmp;
        end loop;
        for i in 0 to (C_DEPTH + 1) / 2 - 1 loop
            if rand_int(4) = 0 then
                cycle('0', rand_in, '0', rand_int(C_DEPTH), rand_beat);
            end if;
            for j in 0 to C_BEAT_BYTES - 1 loop
                v_beat(8 * j + 7 downto 8 * j) := v_ref(v_perm(i) * C_BEAT_BYTES + j)
                    xor std_logic_vector(to_unsigned(1 + rand_int(255), 8));
            end loop;
            wr(v_perm(i), v_beat);
        end loop;
        for i in G_BYTES - 1 downto 0 loop
            rd(ua(i));
        end loop;

        -- 5: random reads back to back, about one in ten out of range
        v_test := 5;
        for i in 0 to 1999 loop
            if rand_int(10) = 0 then
                rd(rand_oor);
            else
                rd(rand_in);
            end if;
        end loop;

        -- 6: write beat a and read a byte of beat b /= a in the same clock, b is often the beat written one
        -- clock before; then everything back
        v_test := 6;
        if C_DEPTH >= 2 then
            v_prev_a := -1;
            for i in 0 to 499 loop
                v_a := rand_int(C_DEPTH);
                if v_prev_a >= 0 and v_prev_a /= v_a and rand_int(3) = 0 then
                    v_b := v_prev_a;
                else
                    v_b := rand_int(C_DEPTH - 1);
                    if v_b >= v_a then
                        v_b := v_b + 1;
                    end if;
                end if;
                cycle('1', ua(v_b * C_BEAT_BYTES + rand_int(C_BEAT_BYTES)), '1', v_a, rand_beat);
                v_prev_a := v_a;
            end loop;
            for i in 0 to G_BYTES - 1 loop
                rd(ua(i));
            end loop;
        else
            report "test 6 skipped, only one beat";
        end if;

        -- last read checked, then two held clocks
        idle(rand_in);
        idle(rand_in);
        idle(rand_in);

        report "checks: " & integer'image(v_checks) & " bytes, " & integer'image(v_word_checks) & " words";
        report "errors: " & integer'image(v_errors);
        if v_errors > 0 or v_word_checks = 0 then
            report "FAIL" severity failure;
        else
            report "PASS";
        end if;
        s_finished <= true;
        wait;
    end process stim;

end architecture sim;
