-- Author: Roman Riazanov
-- self-checking unit testbench for weight_rom16 (task 4.3), reference image from rom_image_pkg (not from the RTL init function)
-- needs build/export from python/export.py
-- run from vhdl/ (GHDL, VHDL-2008):
-- ghdl -a --std=08 --workdir=<dir> ../build/export/quant_pkg.vhd src/camus_pkg.vhd tests/models/rom_image_pkg.vhd src/compute-engine/weight_rom16.vhd tests/unit/compute-engine/tb_weight_rom16.vhd
-- ghdl -r --std=08 --workdir=<dir> tb_weight_rom16 --max-stack-alloc=0
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.camus_pkg.all;
use work.quant_pkg.all;
use work.rom_image_pkg.all;

entity tb_weight_rom16 is
    generic (
        G_EXPORT : string := "../build/export"
    );
end entity tb_weight_rom16;

architecture sim of tb_weight_rom16 is
    constant C_PERIOD : time := 5 ns;
    constant C_ZERO_W : std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0) := (others => '0');

    signal s_clk : std_logic := '0';
    signal s_en : std_logic := '0';
    signal s_w_addr : unsigned(AXI_ADDR_W - 1 downto 0) := (others => '0');
    signal s_b_addr : unsigned(AXI_ADDR_W - 1 downto 0) := (others => '0');
    signal s_w_data : std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0);
    signal s_b_data : acc_t;
    signal s_done : boolean := false;
begin

    clk_gen : process
    begin
        while not s_done loop
            s_clk <= '0';
            wait for C_PERIOD / 2;
            s_clk <= '1';
            wait for C_PERIOD / 2;
        end loop;
        wait;
    end process clk_gen;

    dut : entity work.weight_rom16
        generic map (
            G_W_INIT => G_EXPORT & "/w16_rom.mem",
            G_B_INIT => G_EXPORT & "/b_rom.mem",
            G_W_WORDS => W16_ROM_WORDS,
            G_B_WORDS => B_ROM_WORDS
        )
        port map (
            i_clk => s_clk,
            i_en => s_en,
            i_w_addr => s_w_addr,
            i_b_addr => s_b_addr,
            o_w_data => s_w_data,
            o_b_data => s_b_data
        );

    stim : process
        constant C_W_REF : w16_vec(0 to W16_ROM_WORDS - 1) := read_w16_mem(G_EXPORT & "/w16_rom.mem", W16_ROM_WORDS);
        constant C_B_REF : i32_vec(0 to B_ROM_WORDS - 1) := read_i32_mem(G_EXPORT & "/b_rom.mem", B_ROM_WORDS);
        -- stem has K = 16 and C = 1: word 0 is its whole weight image, lane l tap t = byte 9l + t of stem_w.mem
        constant C_STEM : i8_vec(0 to LANES * TAPS - 1) := read_i8_mem(G_EXPORT & "/stem_w.mem", LANES * TAPS);

        variable v_off : natural;
        variable v_seed : natural := 1;
        variable v_prev_w : std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0);
        variable v_prev_b : acc_t;
        variable v_n : natural;

        procedure fail(msg : string) is
        begin
            report "FAIL: " & msg severity failure;
        end procedure fail;

        -- one enabled clock: inputs change after the last edge, the next edge samples, outputs are checked 1 ns later
        procedure read_both(w_addr, b_addr : unsigned(AXI_ADDR_W - 1 downto 0)) is
        begin
            s_en <= '1';
            s_w_addr <= w_addr;
            s_b_addr <= b_addr;
            wait until rising_edge(s_clk);
            wait for 1 ns;
        end procedure read_both;

        procedure chk_w(exp : std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0); what : string) is
        begin
            if s_w_data /= exp then
                fail(what & ": w 0x" & to_hstring(s_w_data) & ", expected 0x" & to_hstring(exp));
            end if;
        end procedure chk_w;

        procedure chk_b(exp : acc_t; what : string) is
        begin
            if s_b_data /= exp then
                fail(what & ": b " & integer'image(to_integer(s_b_data)) & ", expected " & integer'image(to_integer(exp)));
            end if;
        end procedure chk_b;

        function ua(v : natural) return unsigned is
        begin
            return to_unsigned(v, AXI_ADDR_W);
        end function ua;

        -- small LCG (mod 65537, fits 32 bit integers), enough to spread the hold test over the image
        impure function rnd(n : positive) return natural is
        begin
            v_seed := (v_seed * 75 + 74) mod 65537;
            return v_seed mod n;
        end function rnd;
    begin
        wait until rising_edge(s_clk);
        wait for 1 ns;

        -- the reference itself: word 0 is the stem image, lane l tap t at bits 8(9l+t)+7 to 8(9l+t)
        for l in 0 to LANES - 1 loop
            for t in 0 to TAPS - 1 loop
                if signed(C_W_REF(0)(8 * (TAPS * l + t) + 7 downto 8 * (TAPS * l + t))) /= C_STEM(TAPS * l + t) then
                    fail("reference word 0 lane " & integer'image(l) & " tap " & integer'image(t) & " differs from stem_w.mem");
                end if;
            end loop;
        end loop;

        -- every word, the bias word follows along
        for i in 0 to W16_ROM_WORDS - 1 loop
            read_both(ua(i), ua(4 * (i mod B_ROM_WORDS)));
            chk_w(C_W_REF(i), "word " & integer'image(i));
            chk_b(C_B_REF(i mod B_ROM_WORDS), "bias via word sweep " & integer'image(i));
        end loop;

        -- bias: first, second, last word; byte offsets 1:0 are ignored; the first address past the image reads 0
        read_both(ua(0), ua(0));
        chk_b(C_B_REF(0), "bias word 0");
        read_both(ua(0), ua(4));
        chk_b(C_B_REF(1), "bias word 1");
        read_both(ua(0), ua(4 * (B_ROM_WORDS - 1)));
        chk_b(C_B_REF(B_ROM_WORDS - 1), "bias last word");
        for i in 0 to B_ROM_WORDS - 1 loop
            for o in 0 to 3 loop
                read_both(ua(0), ua(4 * i + o));
                chk_b(C_B_REF(i), "bias " & integer'image(i) & " offset " & integer'image(o));
            end loop;
        end loop;
        read_both(ua(0), ua(5));
        chk_b(C_B_REF(1), "bias at byte offset 5");
        read_both(ua(0), ua(4 * B_ROM_WORDS));
        chk_b(to_signed(0, ACC_W), "bias past the image");

        -- hold: i_en = 0 for 0 to 20 clocks with changing addresses, both outputs keep their value
        for rep in 0 to 199 loop
            read_both(ua(rnd(W16_ROM_WORDS)), ua(4 * rnd(B_ROM_WORDS)));
            v_prev_w := s_w_data;
            v_prev_b := s_b_data;
            v_n := rnd(21);
            for c in 1 to v_n loop
                s_en <= '0';
                s_w_addr <= ua(rnd(W16_ROM_WORDS));
                s_b_addr <= ua(4 * rnd(B_ROM_WORDS));
                wait until rising_edge(s_clk);
                wait for 1 ns;
                chk_w(v_prev_w, "hold w, rep " & integer'image(rep));
                chk_b(v_prev_b, "hold b, rep " & integer'image(rep));
            end loop;
        end loop;

        -- out of range reads 0, also with the full 32 bit address (no to_integer overflow, no abort)
        read_both(ua(1), ua(4));
        chk_w(C_W_REF(1), "pre out of range w");
        read_both(ua(W16_ROM_WORDS), ua(0));
        chk_w(C_ZERO_W, "w_addr = W16_ROM_WORDS");
        read_both(ua(1), ua(4));
        read_both(ua(W16_ROM_WORDS + 1), ua(0));
        chk_w(C_ZERO_W, "w_addr = W16_ROM_WORDS + 1");
        read_both(ua(1), ua(4));
        read_both(x"FFFFFFFF", x"FFFFFFFF");
        chk_w(C_ZERO_W, "w_addr = 0xFFFFFFFF");
        chk_b(to_signed(0, ACC_W), "b_addr = 0xFFFFFFFF");
        read_both(ua(1), ua(4));
        read_both(x"80000000", x"80000003");
        chk_w(C_ZERO_W, "w_addr = 0x80000000");
        chk_b(to_signed(0, ACC_W), "b_addr = 0x80000003");
        -- the last valid word still reads, and an out of range read with i_en = 0 holds
        read_both(ua(W16_ROM_WORDS - 1), ua(4 * (B_ROM_WORDS - 1)));
        chk_w(C_W_REF(W16_ROM_WORDS - 1), "last word");
        s_en <= '0';
        s_w_addr <= ua(W16_ROM_WORDS);
        s_b_addr <= x"FFFFFFFF";
        wait until rising_edge(s_clk);
        wait for 1 ns;
        chk_w(C_W_REF(W16_ROM_WORDS - 1), "hold out of range w");
        chk_b(C_B_REF(B_ROM_WORDS - 1), "hold out of range b");

        -- rom_map.txt column 6
        rom_map_lookup16(G_EXPORT & "/rom_map.txt", "stem", v_off);
        if v_off /= 0 then
            fail("rom_map stem: " & integer'image(v_off));
        end if;
        rom_map_lookup16(G_EXPORT & "/rom_map.txt", "b3c2", v_off);
        if v_off /= 289 then
            fail("rom_map b3c2: " & integer'image(v_off));
        end if;
        rom_map_lookup16(G_EXPORT & "/rom_map.txt", "b3sc", v_off);
        if v_off /= 545 then
            fail("rom_map b3sc: " & integer'image(v_off));
        end if;

        s_en <= '0';
        wait for 4 * C_PERIOD;
        report "PASS";
        s_done <= true;
        wait;
    end process stim;

end architecture sim;
