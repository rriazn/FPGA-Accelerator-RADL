-- Author: Olimjon Mirzayusupov
-- input_buf: on-chip copy of one layer's input map, option A of task 4.1 (docs/plans/input-buffers.md)
-- simple dual-port RAM of G_BYTES bytes, stored as beats of G_DATA_W bits
-- write port: one beat per clock from the fill, i_wr_idx is the beat index
-- read port: one byte with the read contract of conv_core_v1 and weight_rom: i_rd_en = 1 samples the byte address,
-- the byte shows up in the next clock, i_rd_en = 0 holds it
-- a byte address at or above G_BYTES reads 0, compared before any to_integer; top and left padding addresses wrap
-- high and land there, right and bottom padding addresses may read real bytes, the core ignores x at padding anyway
-- o_rd_word is the whole beat around the sampled byte address, with the same timing, for window_gen (task 4.2,
-- docs/plans/window-unroll.md); it is raw RAM data, so it is only defined for a byte address below G_BYTES
-- G_BYTES must be a power of two of at least one beat; no reset, datapath only
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;

use work.camus_pkg.all;

entity input_buf is
    generic (
        G_BYTES : positive; -- capacity in bytes
        G_DATA_W : positive := AXI_DATA_W -- width of one beat
    );
    port (
        i_clk : in std_logic;
        i_wr_en : in std_logic;
        i_wr_idx : in unsigned(AXI_ADDR_W-1 downto 0); -- beat index, below G_BYTES / beat bytes
        i_wr_data : in std_logic_vector(G_DATA_W-1 downto 0);
        i_rd_en : in std_logic;
        i_rd_addr : in unsigned(AXI_ADDR_W-1 downto 0); -- byte offset
        o_rd_data : out act_t;
        o_rd_word : out std_logic_vector(G_DATA_W-1 downto 0) -- byte 0 of the beat in bits 7 to 0
    );
end entity input_buf;

architecture rtl of input_buf is
    function log2c(n : positive) return natural is
        variable r : natural := 0;
        variable v : positive := 1;
    begin
        while v < n loop
            v := v * 2;
            r := r + 1;
        end loop;
        return r;
    end function log2c;

    constant C_BEAT_BYTES : positive := G_DATA_W / 8;
    constant C_OFF_W : natural := log2c(C_BEAT_BYTES); -- byte inside a beat
    constant C_DEPTH : positive := G_BYTES / C_BEAT_BYTES;
    constant C_IDX_W : natural := log2c(C_DEPTH); -- beat index

    type t_mem is array (0 to C_DEPTH - 1) of std_logic_vector(G_DATA_W-1 downto 0);
    signal s_mem : t_mem := (others => (others => '0'));
    attribute ram_style : string;
    attribute ram_style of s_mem : signal is "block";

    signal s_word : std_logic_vector(G_DATA_W-1 downto 0) := (others => '0');
    signal s_sel : natural range 0 to C_BEAT_BYTES - 1 := 0;
    signal s_hit : std_logic := '0';

    -- beat index from the low bits only, so an out of range address never indexes outside the array
    function idx(a : unsigned) return natural is
    begin
        if C_IDX_W = 0 then
            return 0;
        end if;
        return to_integer(a(a'low + C_IDX_W - 1 downto a'low));
    end function idx;
begin
    assert G_DATA_W >= 16 and 2 ** log2c(G_DATA_W) = G_DATA_W
        report "input_buf: G_DATA_W must be a power of two of at least 16" severity failure;
    assert G_BYTES >= C_BEAT_BYTES and 2 ** log2c(G_BYTES) = G_BYTES
        report "input_buf: G_BYTES must be a power of two of at least one beat" severity failure;

    process(i_clk)
    begin
        if rising_edge(i_clk) then
            if i_wr_en = '1' then
                assert i_wr_idx < C_DEPTH report "input_buf: write beyond the buffer" severity failure;
                s_mem(idx(i_wr_idx)) <= i_wr_data;
            end if;
        end if;
    end process;

    process(i_clk)
    begin
        if rising_edge(i_clk) then
            if i_rd_en = '1' then
                s_word <= s_mem(idx(i_rd_addr(AXI_ADDR_W-1 downto C_OFF_W)));
                s_sel <= to_integer(i_rd_addr(C_OFF_W-1 downto 0));
                if i_rd_addr < G_BYTES then
                    s_hit <= '1';
                else
                    s_hit <= '0';
                end if;
            end if;
        end if;
    end process;

    -- byte select with constant slice bounds, a variable bounded slice stops GHDL synthesis
    process(s_word, s_sel, s_hit)
        variable v : act_t;
    begin
        v := (others => '0');
        for i in 0 to C_BEAT_BYTES - 1 loop
            if i = s_sel then
                v := signed(s_word(8 * i + 7 downto 8 * i));
            end if;
        end loop;
        if s_hit = '0' then
            v := (others => '0');
        end if;
        o_rd_data <= v;
    end process;

    o_rd_word <= s_word;
end architecture rtl;
