-- Author: Roman Riazanov
-- weight_rom16: weights for 16 output lanes (one 144 byte word per clock) and biases (int32, word addressed), task 4.3
-- init from w16_rom.mem and b_rom.mem
-- word = one (layer, k block, c): lane l tap t at bits 8(9l+t)+7 to 8(9l+t), as written by python/export.py
-- one ROM per lane (72 bit wide, block RAM), all read with the same address
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;
use std.textio.all;

use work.camus_pkg.all;

entity weight_rom16 is
    generic (
        G_W_INIT : string; -- path of w16_rom.mem
        G_B_INIT : string; -- path of b_rom.mem
        G_W_WORDS : positive; -- W16_ROM_WORDS
        G_B_WORDS : positive -- B_ROM_WORDS
    );
    port (
        i_clk : in std_logic;
        i_en : in std_logic; -- 1 samples both addresses, 0 holds both outputs
        i_w_addr : in unsigned(AXI_ADDR_W - 1 downto 0); -- word index
        i_b_addr : in unsigned(AXI_ADDR_W - 1 downto 0); -- byte offset, bits 1:0 ignored
        o_w_data : out std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0); -- clock after i_en, lane l tap t at bits 8(9l+t)+7 to 8(9l+t), 0 if i_w_addr >= G_W_WORDS
        o_b_data : out acc_t -- clock after i_en, 0 if i_b_addr/4 >= G_B_WORDS
    );
end entity weight_rom16;

architecture rtl of weight_rom16 is
    constant C_LANE_W : positive := TAPS * ACT_W; -- bits of one lane in a word
    type t_w_rom is array (0 to G_W_WORDS - 1) of std_logic_vector(C_LANE_W - 1 downto 0);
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

    constant C_W_AW : positive := addr_bits(G_W_WORDS);
    constant C_B_AW : positive := addr_bits(G_B_WORDS);

    -- init loops stay under the 65536 iteration limit of Vivado synthesis
    constant C_CHUNK : positive := 4096;

    -- the file is read once into all words, the lanes take their 72 bits from there (16 reads of 1152 bit lines are slow)
    type t_w_all is array (0 to G_W_WORDS - 1) of std_logic_vector(LANES * C_LANE_W - 1 downto 0);

    impure function init_w_all return t_w_all is
        file f : text;
        variable v_st : file_open_status;
        variable v_l : line;
        variable v_v : std_logic_vector(LANES * C_LANE_W - 1 downto 0);
        variable v_rom : t_w_all := (others => (others => '0'));
        variable v_i : natural;
    begin
        file_open(v_st, f, G_W_INIT, read_mode);
        assert v_st = open_ok report "weight_rom16: cannot open " & G_W_INIT severity failure;
        for blk in 0 to (G_W_WORDS - 1) / C_CHUNK loop
            for j in 0 to C_CHUNK - 1 loop
                v_i := blk * C_CHUNK + j;
                if v_i < G_W_WORDS then
                    assert not endfile(f) report "weight_rom16: " & G_W_INIT & " has fewer than "
                        & integer'image(G_W_WORDS) & " lines" severity failure;
                    readline(f, v_l);
                    hread(v_l, v_v);
                    v_rom(v_i) := v_v;
                end if;
            end loop;
        end loop;
        assert endfile(f) report "weight_rom16: " & G_W_INIT & " has more than "
            & integer'image(G_W_WORDS) & " lines" severity failure;
        file_close(f);
        return v_rom;
    end function init_w_all;

    constant C_W_ALL : t_w_all := init_w_all;

    -- the 72 bits of one lane of every word
    function init_w(lane : natural) return t_w_rom is
        variable v_rom : t_w_rom := (others => (others => '0'));
    begin
        for i in 0 to G_W_WORDS - 1 loop
            v_rom(i) := C_W_ALL(i)(C_LANE_W * lane + C_LANE_W - 1 downto C_LANE_W * lane);
        end loop;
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
        assert v_st = open_ok report "weight_rom16: cannot open " & G_B_INIT severity failure;
        for i in t_b_rom'range loop
            assert not endfile(f) report "weight_rom16: " & G_B_INIT & " has fewer than "
                & integer'image(G_B_WORDS) & " lines" severity failure;
            readline(f, v_l);
            hread(v_l, v_v);
            v_rom(i) := signed(v_v);
        end loop;
        assert endfile(f) report "weight_rom16: " & G_B_INIT & " has more than "
            & integer'image(G_B_WORDS) & " lines" severity failure;
        file_close(f);
        return v_rom;
    end function init_b;

    constant C_B_ROM : t_b_rom := init_b;

    attribute rom_style : string;
    attribute rom_style of C_B_ROM : constant is "block";

    signal s_w_data : std_logic_vector(LANES * C_LANE_W - 1 downto 0) := (others => '0');
    signal s_b_data : acc_t := (others => '0');
begin

    gen_lane : for l in 0 to LANES - 1 generate
        constant C_W_ROM : t_w_rom := init_w(l);
        attribute rom_style of C_W_ROM : constant is "block";
    begin
        process(i_clk)
        begin
            if rising_edge(i_clk) then
                if i_en = '1' then
                    -- compare the full address first, convert only the low bits
                    if i_w_addr < G_W_WORDS then
                        s_w_data(C_LANE_W * l + C_LANE_W - 1 downto C_LANE_W * l) <= C_W_ROM(to_integer(i_w_addr(C_W_AW - 1 downto 0)));
                    else
                        s_w_data(C_LANE_W * l + C_LANE_W - 1 downto C_LANE_W * l) <= (others => '0');
                    end if;
                end if;
            end if;
        end process;
    end generate gen_lane;

    process(i_clk)
        variable v_b_word : unsigned(AXI_ADDR_W - 3 downto 0);
    begin
        if rising_edge(i_clk) then
            if i_en = '1' then
                v_b_word := i_b_addr(AXI_ADDR_W - 1 downto 2);
                if v_b_word < G_B_WORDS then
                    s_b_data <= C_B_ROM(to_integer(v_b_word(C_B_AW - 1 downto 0)));
                else
                    s_b_data <= (others => '0');
                end if;
            end if;
        end if;
    end process;

    o_w_data <= s_w_data;
    o_b_data <= s_b_data;
end architecture rtl;
