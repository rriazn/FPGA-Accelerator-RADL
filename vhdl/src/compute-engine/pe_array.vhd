-- Author: Roman Riazanov
-- put 16 lanes side by side, so up to 16 output channels can be computed at once
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;

use work.camus_pkg.all;

entity pe_array is
    port (
        i_clk, i_rst : in std_logic;
        i_en : in std_logic; -- 0 freezes every stage of every lane
        i_valid, i_first, i_last : in std_logic; -- one term for all lanes, as pe_lane
        i_bias : in std_logic_vector(LANES * ACC_W - 1 downto 0); -- lane l at bits 32l+31 to 32l, taken with i_first
        i_win : in std_logic_vector(TAPS * ACT_W - 1 downto 0); -- x, shared by all lanes
        i_wgt : in std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0); -- lane l tap t at bits 8(9l+t)+7 to 8(9l+t)
        o_acc : out std_logic_vector(LANES * ACC_W - 1 downto 0); -- lane l at bits 32l+31 to 32l
        o_acc_valid : out std_logic -- as pe_lane, one for all lanes
    );
end entity pe_array;

architecture rtl of pe_array is
    signal s_valid : std_logic_vector(LANES - 1 downto 0);
begin

    gen_lane : for l in 0 to LANES - 1 generate
        signal s_acc : acc_t;
    begin
        u_lane : entity work.pe_lane
            port map (
                i_clk => i_clk,
                i_rst => i_rst,
                i_en => i_en,
                i_valid => i_valid,
                i_first => i_first,
                i_last => i_last,
                i_bias => signed(i_bias(ACC_W * l + ACC_W - 1 downto ACC_W * l)),
                i_win => i_win,
                i_wgt => i_wgt(TAPS * ACT_W * l + TAPS * ACT_W - 1 downto TAPS * ACT_W * l),
                o_acc => s_acc,
                o_acc_valid => s_valid(l)
            );
        o_acc(ACC_W * l + ACC_W - 1 downto ACC_W * l) <= std_logic_vector(s_acc);
    end generate gen_lane;

    o_acc_valid <= s_valid(0);
end architecture rtl;
