-- Author: Roman Riazanov
-- weight_rom: conv weights (int8, byte addressed) and biases (int32, word addressed) in two ROMs
-- init from the .mem files
-- Author: Olimjon Mirzayusupov (9-byte read, task 4.2, docs/plans/window-unroll.md U3): the weights sit in two banks of
-- 8-byte words, bytes 0 to 7 of every 16 in the even bank, 8 to 15 in the odd one; 9 consecutive bytes touch at most one
-- word of each bank, so one read port per bank gives the 9 weights of a 3x3 kernel in one clock, at any byte offset
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;
use std.textio.all;

use work.camus_pkg.all;

entity weight_rom is
    generic (
        G_W_INIT : string; -- path of w_rom.mem
        G_B_INIT : string; -- path of b_rom.mem
        G_W_BYTES : positive; -- W_ROM_BYTES
        G_B_WORDS : positive -- B_ROM_WORDS
    );
    port (
        i_clk : in std_logic;
        i_en : in std_logic; -- 1 samples both addresses, 0 holds both outputs
        i_w_addr : in unsigned(AXI_ADDR_W - 1 downto 0); -- byte offset
        i_b_addr : in unsigned(AXI_ADDR_W - 1 downto 0); -- byte offset, bits 1:0 ignored
        o_w_data : out act_t; -- clock after i_en, 0 if i_w_addr >= G_W_BYTES
        o_w9_data : out std_logic_vector(TAPS * ACT_W - 1 downto 0); -- same clock, byte t is the weight at i_w_addr + t
        o_b_data : out acc_t -- clock after i_en, 0 if i_b_addr/4 >= G_B_WORDS
    );
end entity weight_rom;

architecture rtl of weight_rom is
    -- Author: Olimjon Mirzayusupov (9-byte read): words of the two weight banks
    constant C_WORD_BYTES : positive := 8;
    constant C_PAIR_BYTES : positive := 2 * C_WORD_BYTES; -- one word of each bank
    constant C_BANK_WORDS : positive := (G_W_BYTES + C_PAIR_BYTES - 1) / C_PAIR_BYTES;
    type t_w_bank is array (0 to C_BANK_WORDS - 1) of std_logic_vector(8 * C_WORD_BYTES - 1 downto 0);
    type t_b_rom is array (0 to G_B_WORDS - 1) of acc_t;

    -- address bits needed for an index, at most 31 so that to_integer cannot overflow
    function addr_bits(n : positive) return positive is
        variable v_b : positive := 1;
    begin
        while v_b < 31 and 2 ** v_b < n loop
            v_b := v_b + 1;
        end loop;
        return v_b;
    end function addr_bits;

    constant C_W_AW : positive := addr_bits(C_BANK_WORDS);
    constant C_B_AW : positive := addr_bits(G_B_WORDS);

    -- init loops stay under the 65536 iteration limit of Vivado synthesis
    constant C_CHUNK : positive := 4096;

    -- the words of one bank (0 even, 1 odd), bytes past the end of the image stay 0
    impure function init_w(bank : natural) return t_w_bank is
        file f : text;
        variable v_st : file_open_status;
        variable v_l : line;
        variable v_v : std_logic_vector(ACT_W - 1 downto 0);
        variable v_rom : t_w_bank := (others => (others => '0'));
        variable v_i, v_b : natural;
    begin
        file_open(v_st, f, G_W_INIT, read_mode);
        assert v_st = open_ok report "weight_rom: cannot open " & G_W_INIT severity failure;
        for blk in 0 to (G_W_BYTES - 1) / C_CHUNK loop
            for j in 0 to C_CHUNK - 1 loop
                v_i := blk * C_CHUNK + j;
                if v_i < G_W_BYTES then
                    assert not endfile(f) report "weight_rom: " & G_W_INIT & " has fewer than "
                        & integer'image(G_W_BYTES) & " lines" severity failure;
                    readline(f, v_l);
                    hread(v_l, v_v);
                    if (v_i / C_WORD_BYTES) mod 2 = bank then
                        v_b := v_i mod C_WORD_BYTES;
                        v_rom(v_i / C_PAIR_BYTES)(8 * v_b + 7 downto 8 * v_b) := v_v;
                    end if;
                end if;
            end loop;
        end loop;
        assert endfile(f) report "weight_rom: " & G_W_INIT & " has more than "
            & integer'image(G_W_BYTES) & " lines" severity failure;
        file_close(f);
        return v_rom;
    end function init_w;

    impure function init_b return t_b_rom is
        file f : text;
        variable v_st : file_open_status;
        variable v_l : line;
        variable v_v : std_logic_vector(ACC_W - 1 downto 0);
        variable v_rom : t_b_rom := (others => (others => '0'));
    begin
        file_open(v_st, f, G_B_INIT, read_mode);
        assert v_st = open_ok report "weight_rom: cannot open " & G_B_INIT severity failure;
        for i in t_b_rom'range loop
            assert not endfile(f) report "weight_rom: " & G_B_INIT & " has fewer than "
                & integer'image(G_B_WORDS) & " lines" severity failure;
            readline(f, v_l);
            hread(v_l, v_v);
            v_rom(i) := signed(v_v);
        end loop;
        assert endfile(f) report "weight_rom: " & G_B_INIT & " has more than "
            & integer'image(G_B_WORDS) & " lines" severity failure;
        file_close(f);
        return v_rom;
    end function init_b;

    constant C_W_EVEN : t_w_bank := init_w(0);
    constant C_W_ODD : t_w_bank := init_w(1);
    constant C_B_ROM : t_b_rom := init_b;

    attribute rom_style : string;
    attribute rom_style of C_W_EVEN : constant is "block";
    attribute rom_style of C_W_ODD : constant is "block";
    attribute rom_style of C_B_ROM : constant is "block";

    signal s_even, s_odd : std_logic_vector(8 * C_WORD_BYTES - 1 downto 0) := (others => '0');
    signal s_off : unsigned(3 downto 0) := (others => '0'); -- first byte inside the pair of words
    signal s_ring : unsigned(8 * C_PAIR_BYTES - 1 downto 0);
    signal s_w9 : std_logic_vector(TAPS * ACT_W - 1 downto 0);
    signal s_b_data : acc_t := (others => '0');
begin

    process(i_clk)
        variable v_b_word : unsigned(AXI_ADDR_W - 3 downto 0);
        variable v_odd, v_even : unsigned(AXI_ADDR_W - 4 downto 0); -- word index, one bit more than i_w_addr / 16 so + 1 cannot wrap
    begin
        if rising_edge(i_clk) then
            if i_en = '1' then
                -- compare the full address first, convert only the low bits
                -- Author: Olimjon Mirzayusupov (9-byte read): from byte 8 on the even bytes come from the next pair
                v_odd := resize(i_w_addr(AXI_ADDR_W - 1 downto 4), v_odd'length);
                v_even := v_odd;
                if i_w_addr(3) = '1' then
                    v_even := v_odd + 1;
                end if;
                s_off <= i_w_addr(3 downto 0);
                if v_even < C_BANK_WORDS then
                    s_even <= C_W_EVEN(to_integer(v_even(C_W_AW - 1 downto 0)));
                else
                    s_even <= (others => '0');
                end if;
                if v_odd < C_BANK_WORDS then
                    s_odd <= C_W_ODD(to_integer(v_odd(C_W_AW - 1 downto 0)));
                else
                    s_odd <= (others => '0');
                end if;
                v_b_word := i_b_addr(AXI_ADDR_W - 1 downto 2);
                if v_b_word < G_B_WORDS then
                    s_b_data <= C_B_ROM(to_integer(v_b_word(C_B_AW - 1 downto 0)));
                else
                    s_b_data <= (others => '0');
                end if;
            end if;
        end if;
    end process;

    -- the two words form a ring of 16 bytes, turned so that byte s_off comes first
    s_ring <= unsigned(s_odd) & unsigned(s_even);
    s_w9 <= std_logic_vector(resize(rotate_right(s_ring, 8 * to_integer(s_off)), s_w9'length));
    o_w9_data <= s_w9;
    o_w_data <= signed(s_w9(ACT_W - 1 downto 0));
    o_b_data <= s_b_data;
end architecture rtl;
