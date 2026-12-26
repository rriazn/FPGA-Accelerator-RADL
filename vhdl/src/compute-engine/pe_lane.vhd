-- Author: Olimjon Mirzayusupov
-- pe_lane: one output channel with TAPS MACs per clock (task 4.2, docs/plans/window-unroll.md U12)
-- a term is one input channel of one window: TAPS int8 x int8 products, added up in a tree, then accumulated in int32
-- o_acc = bias + sum over the terms from i_first to i_last, the bias is taken with the first term
-- stages: operands (the input registers of the DSPs), products, group sums, tree sum, accumulator; all of them move only
-- with i_en = 1
-- group sums: TAPS / 3 sums of three products each, each one in its own register; the tree sum adds the groups
-- the group register is there for the timing (U12, revised 2026-12-26): Vivado puts every product and the add behind it into
-- one DSP48E1 and chains the DSPs through PCIN; without a register between the groups and the rest of the tree one path ran
-- through 8 DSPs in one clock, 12.7 ns (WNS -4.451 ns at 10 ns); the register ends every chain after the 3 DSPs of a group
-- i_valid = 0 is a bubble: it moves through the stages and changes nothing, so terms need not follow each other directly
-- o_acc_valid is one clock long and comes after the 5th enabled edge, the edge that takes the last term is the 1st;
-- this count is LANE_EDGES in camus_pkg, used by conv_core_v3 and tb_pe_lane: change it together with the stages
-- it cannot be stalled; o_acc holds until the first term of the next element reaches the accumulator
-- unused taps (kernels with fy * fx < TAPS, padding) must come as x = 0
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;

use work.camus_pkg.all;

entity pe_lane is
    port (
        i_clk, i_rst : in std_logic;
        i_en : in std_logic; -- 0 freezes every stage
        i_valid : in std_logic; -- the inputs are a term, the other inputs are ignored if 0
        i_first, i_last : in std_logic; -- first / last term of the current output element
        i_bias : in acc_t;
        i_win : in std_logic_vector(TAPS * ACT_W - 1 downto 0); -- x, tap t in bits 8t+7 to 8t
        i_wgt : in std_logic_vector(TAPS * ACT_W - 1 downto 0); -- w, same order
        o_acc : out acc_t;
        o_acc_valid : out std_logic
    );
end entity pe_lane;

architecture rtl of pe_lane is
    constant C_GROUPS : natural := TAPS / 3;
    constant C_GRP_W : natural := 2 * ACT_W + 2; -- up to 4 products of 2 * ACT_W bits
    constant C_SUM_W : natural := 2 * ACT_W + 4; -- up to 16 products of 2 * ACT_W bits

    type t_ops is array (0 to TAPS - 1) of act_t;
    type t_prods is array (0 to TAPS - 1) of signed(2 * ACT_W - 1 downto 0);
    type t_grps is array (0 to C_GROUPS - 1) of signed(C_GRP_W - 1 downto 0);
    -- what travels with a term
    type t_ctrl is record
        valid, first, last : std_logic;
    end record;
    constant C_NO_TERM : t_ctrl := (others => '0');

    signal s_x, s_w : t_ops;
    signal s_prod : t_prods;
    signal s_grp : t_grps;
    signal s_sum : signed(C_SUM_W - 1 downto 0);
    signal s_acc : acc_t;
    signal s_ctrl_op, s_ctrl_prod, s_ctrl_grp, s_ctrl_sum : t_ctrl := C_NO_TERM;
    signal s_bias_op, s_bias_prod, s_bias_grp, s_bias_sum : acc_t;
    signal s_acc_valid : std_logic := '0';

    -- 8 x 8 bit is small enough for LUTs, the plan counts on one DSP per tap
    attribute use_dsp : string;
    attribute use_dsp of s_prod : signal is "yes";
begin
    assert TAPS <= 16 and TAPS mod 3 = 0 report "pe_lane: TAPS must be a multiple of 3, at most 16 (C_SUM_W)" severity failure;

    process(i_clk)
        variable v_sum : signed(C_SUM_W - 1 downto 0);
    begin
        if rising_edge(i_clk) then
            s_acc_valid <= i_en and s_ctrl_sum.valid and s_ctrl_sum.last;
            if i_en = '1' then
                -- operands
                for t in 0 to TAPS - 1 loop
                    s_x(t) <= signed(i_win(ACT_W * t + ACT_W - 1 downto ACT_W * t));
                    s_w(t) <= signed(i_wgt(ACT_W * t + ACT_W - 1 downto ACT_W * t));
                end loop;
                s_ctrl_op <= (valid => i_valid, first => i_first, last => i_last);
                s_bias_op <= i_bias;

                -- products
                for t in 0 to TAPS - 1 loop
                    s_prod(t) <= s_x(t) * s_w(t);
                end loop;
                s_ctrl_prod <= s_ctrl_op;
                s_bias_prod <= s_bias_op;

                -- group sums: three products each, at most 3 DSPs in a chain (see the header)
                for g in 0 to C_GROUPS - 1 loop
                    s_grp(g) <= resize(s_prod(3 * g), C_GRP_W) + s_prod(3 * g + 1) + s_prod(3 * g + 2);
                end loop;
                s_ctrl_grp <= s_ctrl_prod;
                s_bias_grp <= s_bias_prod;

                -- tree sum: the groups, in the fabric
                v_sum := (others => '0');
                for g in 0 to C_GROUPS - 1 loop
                    v_sum := v_sum + s_grp(g);
                end loop;
                s_sum <= v_sum;
                s_ctrl_sum <= s_ctrl_grp;
                s_bias_sum <= s_bias_grp;

                -- accumulator
                if s_ctrl_sum.valid = '1' then
                    if s_ctrl_sum.first = '1' then
                        s_acc <= s_bias_sum + s_sum;
                    else
                        s_acc <= s_acc + s_sum;
                    end if;
                end if;
            end if;

            -- the data registers need no reset, the first valid term overwrites them
            if i_rst = '1' then
                s_ctrl_op <= C_NO_TERM;
                s_ctrl_prod <= C_NO_TERM;
                s_ctrl_grp <= C_NO_TERM;
                s_ctrl_sum <= C_NO_TERM;
                s_acc_valid <= '0';
            end if;
        end if;
    end process;

    o_acc <= s_acc;
    o_acc_valid <= s_acc_valid;
end architecture rtl;
