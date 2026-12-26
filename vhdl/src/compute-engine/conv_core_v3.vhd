-- Author: Olimjon Mirzayusupov
-- conv_core_v3: convolution core with one lane of TAPS MACs per clock (task 4.2, docs/plans/window-unroll.md)
-- computes acc = bias + sum(x * w) per output element and writes it as int32, as conv_core_v1, but a term is one input
-- channel of one window: all fy * fx taps in one clock; the order of the terms is k, oy, ox, c (k slowest)
-- limits: fy * fx <= TAPS, in_lanes = 1 or 16; the engine checks them before the start
-- x comes through window_gen, which loads the windows ahead over its own read port: byte offsets inside the input map
-- (the core does not use in_base), words of 128 bit, answers in command order, no command while i_src_ok = 0
-- w and bias come as in conv_core_v1 from memories with a BRAM contract (weight_rom):
-- i_ce = 1: the addresses are sampled and the data shows up in the next cycle; i_ce = 0: the data holds
-- i_ce = 0 freezes the terms and the MACs, the loader of window_gen goes on; if the window of a term is not loaded yet, the
-- core keeps the term and sends a bubble, so i_ce can stay 1 and the last result always comes out
-- pipeline, every stage moves with i_ce: term, memory data, operands, products, group sums, tree sum, accumulator (the last
-- five belong to pe_lane, the group sums since 2026-12-26, for the timing)
-- o_out_we is a one cycle strobe that cannot be stalled, the writer must absorb it
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;

use work.camus_pkg.all;

entity conv_core_v3 is
    port (
        i_clk, i_rst : in std_logic;
        i_ce : in std_logic;
        i_cfg : in layer_cfg_t;
        i_start : in std_logic; -- ignored while busy
        o_busy : out std_logic;
        o_done : out std_logic; -- one cycle, after the last result is written
        o_cycles : out unsigned(31 downto 0); -- clocks from start until done, stalled clocks included
        -- weights and bias, sampled with i_ce
        o_term_valid : out std_logic; -- the addresses belong to a term that the core takes with i_ce
        o_w_addr, o_b_addr : out unsigned(AXI_ADDR_W-1 downto 0); -- tap 0 of the kernel w[k][c], bias[k]
        o_b_rd : out std_logic; -- 1 on the first term of an output element, the bias is only used there
        i_w9_data : in std_logic_vector(TAPS * ACT_W - 1 downto 0); -- the TAPS bytes from o_w_addr on
        i_b_data : in acc_t;
        -- read port for the input map, see window_gen
        i_src_ok : in std_logic;
        o_rd_valid : out std_logic;
        i_rd_ready : in std_logic;
        o_rd_addr : out unsigned(AXI_ADDR_W-1 downto 0);
        i_rsp_valid : in std_logic;
        i_rsp_word : in std_logic_vector(LANES * ACT_W - 1 downto 0);
        -- write port for the int32 results
        o_out_we : out std_logic;
        o_out_addr : out unsigned(AXI_ADDR_W-1 downto 0);
        o_out_data : out acc_t
    );
end entity conv_core_v3;

architecture rtl of conv_core_v3 is
    -- setup: layer_setup latches the config (with in_base = 0) and computes the address steps, then loop and loader start
    signal s_setup_start, s_setup_done : std_logic;
    signal s_cfg_0, s_cfg, s_loop_cfg : layer_cfg_t;
    signal s_const : addr_const_t;
    signal s_at_max : std_logic_vector(5 downto 0);

    -- the current term
    signal s_k, s_oy, s_ox, s_c : natural;
    signal s_wk, s_woy, s_wox, s_wc : natural; -- the same from window_gen
    signal s_first, s_last, s_last_out, s_running : std_logic;
    signal s_w_addr, s_b_addr, s_out_addr : unsigned(AXI_ADDR_W-1 downto 0);
    signal s_win_ready : std_logic;
    signal s_term : std_logic; -- there is a term and its window is loaded
    signal s_step : std_logic; -- it is taken

    -- the memory data stage: control of the term whose data is there
    signal s_valid_d, s_first_d, s_last_d : std_logic := '0';
    signal s_x9 : std_logic_vector(TAPS * ACT_W - 1 downto 0);

    -- output address and last flag travel along: 1 memory data, 2 operands, 3 products, 4 group sums, 5 tree sum,
    -- 6 accumulator; the memory data stage plus the LANE_EDGES enabled edges of pe_lane (camus_pkg) to o_acc_valid
    constant C_PIPE : positive := 1 + LANE_EDGES;
    type t_addr_pipe is array (1 to C_PIPE) of unsigned(AXI_ADDR_W-1 downto 0);
    signal s_out_pipe : t_addr_pipe;
    signal s_last_pipe : std_logic_vector(1 to C_PIPE) := (others => '0');

    signal s_acc : acc_t;
    signal s_acc_valid : std_logic;
    signal s_busy : std_logic := '0';
    signal s_cycles : unsigned(31 downto 0) := (others => '0');
begin

    s_setup_start <= i_start and not s_busy;

    process(i_cfg)
        variable v : layer_cfg_t;
    begin
        v := i_cfg;
        v.in_base := (others => '0');
        s_cfg_0 <= v;
    end process;

    -- the setup does not touch the memories, so it ignores i_ce
    u_setup : entity work.layer_setup
        port map (
            i_clk => i_clk, i_rst => i_rst, i_cfg => s_cfg_0, i_start => s_setup_start,
            o_busy => open, o_done => s_setup_done, o_cfg => s_cfg, o_const => s_const
        );

    -- the taps of a kernel are used in parallel, so loop_nest counts k, oy, ox, c only
    process(s_cfg)
        variable v : layer_cfg_t;
    begin
        v := s_cfg;
        v.fy := 1;
        v.fx := 1;
        s_loop_cfg <= v;
    end process;

    u_loop : entity work.loop_nest
        port map (
            i_clk => i_clk, i_rst => i_rst, i_cfg => s_loop_cfg, i_oh => s_const.oh, i_ow => s_const.ow,
            i_start => s_setup_done, i_step => s_step,
            o_k => s_k, o_oy => s_oy, o_ox => s_ox, o_c => s_c, o_fy => open, o_fx => open,
            o_at_max => s_at_max,
            o_first_mac => s_first, o_last_mac => s_last, o_last_output => s_last_out,
            o_running => s_running
        );

    u_addr : entity work.addr_gen
        generic map (G_WIN => true)
        port map (
            i_clk => i_clk, i_rst => i_rst, i_cfg => s_cfg, i_const => s_const,
            i_start => s_setup_done, i_step => s_step, i_at_max => s_at_max,
            o_x_addr => open, o_x_valid => open, o_w_addr => s_w_addr,
            o_b_addr => s_b_addr, o_out_addr => s_out_addr
        );

    u_win : entity work.window_gen
        port map (
            i_clk => i_clk, i_rst => i_rst, i_cfg => s_cfg, i_const => s_const, i_start => s_setup_done,
            i_src_ok => i_src_ok, o_rd_valid => o_rd_valid, i_rd_ready => i_rd_ready, o_rd_addr => o_rd_addr,
            i_rsp_valid => i_rsp_valid, i_rsp_word => i_rsp_word,
            o_ready => s_win_ready, i_step => s_step, o_x9 => s_x9,
            o_k => s_wk, o_oy => s_woy, o_ox => s_wox, o_c => s_wc
        );

    s_term <= s_running and s_win_ready;
    s_step <= s_term and i_ce;

    o_term_valid <= s_term;
    o_w_addr <= s_w_addr;
    o_b_addr <= s_b_addr;
    o_b_rd <= s_term and s_first;

    process(i_clk)
    begin
        if rising_edge(i_clk) then
            if i_ce = '1' then
                s_valid_d <= s_term;
                s_first_d <= s_first;
                s_last_d <= s_last;
                s_out_pipe <= s_out_addr & s_out_pipe(1 to C_PIPE - 1);
                s_last_pipe <= s_last_out & s_last_pipe(1 to C_PIPE - 1);
            end if;
            if i_rst = '1' then
                s_valid_d <= '0';
            end if;

            -- lockstep (U10), simulation only: window_gen walks the layer on its own, both must be at the same term
            -- pragma translate_off
            assert s_step /= '1' or (s_wk = s_k and s_woy = s_oy and s_wox = s_ox and s_wc = s_c)
                report "conv_core_v3: window " & integer'image(s_wk) & " " & integer'image(s_woy) & " " & integer'image(s_wox) & " "
                    & integer'image(s_wc) & " used for term " & integer'image(s_k) & " " & integer'image(s_oy) & " " & integer'image(s_ox)
                    & " " & integer'image(s_c) severity failure;
            -- pragma translate_on
        end if;
    end process;

    u_lane : entity work.pe_lane
        port map (
            i_clk => i_clk, i_rst => i_rst, i_en => i_ce, i_valid => s_valid_d, i_first => s_first_d, i_last => s_last_d,
            i_bias => i_b_data, i_win => s_x9, i_wgt => i_w9_data,
            o_acc => s_acc, o_acc_valid => s_acc_valid
        );

    o_out_we <= s_acc_valid;
    o_out_addr <= s_out_pipe(C_PIPE);
    o_out_data <= s_acc;

    process(i_clk)
    begin
        if rising_edge(i_clk) then
            o_done <= '0';
            if i_rst = '1' then
                s_busy <= '0';
            elsif s_busy = '0' then
                if i_start = '1' then
                    s_busy <= '1';
                    s_cycles <= (others => '0');
                end if;
            else
                s_cycles <= s_cycles + 1;
                if s_acc_valid = '1' and s_last_pipe(C_PIPE) = '1' then
                    s_busy <= '0';
                    o_done <= '1';
                    assert s_win_ready = '0' report "conv_core_v3: a window is left after the last term" severity failure;
                end if;
            end if;
        end if;
    end process;

    o_busy <= s_busy;
    o_cycles <= s_cycles;
end architecture rtl;
