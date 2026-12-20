-- Author: Roman Riazanov
-- conv_core_v4: convolution core with 16 output lanes of TAPS MACs each, 144 MACs per clock (task 4.3)
-- one term is one input channel of one window for 16 output channels (one k block) at once, the order of the terms is
-- k block, oy, ox, c; the 16 results of a pixel leave together as one strobe, as int32 with a lane mask
-- limits: out_lanes = 16, fy * fx <= TAPS, in_lanes = 1 or 16; the engine checks them before the start
-- x comes through window_gen as in conv_core_v3 (byte offsets inside the input map, in_base is not used), shared by all lanes
-- weights: one word per (k block, c) from a memory with a BRAM contract (weight_rom16): word index w_base + kblock * c + ch
-- i_ce = 1: the addresses are sampled and the data shows up in the next cycle; i_ce = 0: the data holds
-- bias: before the first term of every k block no term is issued and the 16 biases are read one per enabled clock from
-- b_base + 4 * k into a register; lanes of k >= K get 0, they are not written (mask = 0)
-- i_ce = 0 freezes the terms, the bias load and the MACs, the loader of window_gen goes on; if the window of a term is
-- not loaded yet, the core keeps the term and sends a bubble, so i_ce can stay 1 and the last pixel always comes out
-- pipeline, every stage moves with i_ce: term, memory data, operands, products, tree sum, accumulator (the last four
-- belong to pe_lane)
-- o_px_we is a one cycle strobe that cannot be stalled, the writer must absorb it
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;

use work.camus_pkg.all;

entity conv_core_v4 is
    port (
        i_clk, i_rst : in std_logic;
        i_ce : in std_logic;
        i_cfg : in layer_cfg_t; -- out_lanes 16, fy * fx <= TAPS, in_lanes 1 or 16; the engine checks them
        i_start : in std_logic; -- ignored while busy
        o_busy : out std_logic;
        o_done : out std_logic; -- one clock, after the last pixel
        o_cycles : out unsigned(31 downto 0); -- clocks from start until done, stalled clocks included
        -- weights and bias, sampled with i_ce
        o_term_valid : out std_logic; -- the address belongs to a term that the core takes with i_ce
        o_w_addr : out unsigned(AXI_ADDR_W - 1 downto 0); -- word w_base + kblk * c + ch
        i_w16_data : in std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0);
        o_b_rd : out std_logic; -- a bias read of the load phase
        o_b_addr : out unsigned(AXI_ADDR_W - 1 downto 0); -- b_base + 4 * k
        i_b_data : in acc_t;
        -- read port for the input map, see window_gen
        i_src_ok : in std_logic;
        o_rd_valid : out std_logic;
        i_rd_ready : in std_logic;
        o_rd_addr : out unsigned(AXI_ADDR_W - 1 downto 0);
        i_rsp_valid : in std_logic;
        i_rsp_word : in std_logic_vector(LANES * ACT_W - 1 downto 0);
        -- one pixel of 16 results, cannot be stalled
        o_px_we : out std_logic;
        o_px_addr : out unsigned(AXI_ADDR_W - 1 downto 0); -- out_base + 64 * pixel number of the layer
        o_px_data : out std_logic_vector(LANES * ACC_W - 1 downto 0); -- lane l at bits 32l+31 to 32l
        o_px_mask : out std_logic_vector(LANES - 1 downto 0) -- lane l: kblk * 16 + l < k
    );
end entity conv_core_v4;

architecture rtl of conv_core_v4 is
    subtype addr_t is unsigned(AXI_ADDR_W - 1 downto 0);
    constant C_PX_BYTES : natural := LANES * ACC_W / 8;

    -- setup: layer_setup latches the config (with in_base = 0) and computes the address steps, then loop and loader start
    signal s_setup_start, s_setup_done : std_logic;
    signal s_cfg_0, s_cfg, s_loop_cfg, s_win_cfg : layer_cfg_t;
    signal s_const : addr_const_t;
    signal s_at_max : std_logic_vector(5 downto 0);

    -- the current term
    signal s_k, s_oy, s_ox, s_c : natural; -- s_k counts k blocks
    signal s_wk, s_woy, s_wox, s_wc : natural; -- the same from window_gen
    signal s_first, s_last, s_last_out, s_running : std_logic;
    signal s_win_ready : std_logic;
    signal s_term : std_logic; -- there is a term and its window is loaded
    signal s_step : std_logic; -- it is taken
    signal s_x9 : std_logic_vector(TAPS * ACT_W - 1 downto 0);

    -- bias load before every k block, then the terms
    type t_state is (ST_IDLE, ST_BIAS, ST_RUN);
    signal s_state : t_state := ST_IDLE;
    signal s_lane : natural range 0 to LANES - 1 := 0; -- lane of the bias read
    signal s_k_rem : natural := 0; -- output channels left from the current k block on
    signal s_real : std_logic; -- the lane of the bias read exists
    signal s_mask : std_logic_vector(LANES - 1 downto 0);
    signal s_w_ptr, s_w_blk, s_b_ptr, s_px_ptr : addr_t; -- weight word, start of the k block, bias byte, pixel byte
    signal s_bd_valid, s_bd_real : std_logic := '0'; -- the bias memory data stage holds a read
    signal s_bd_lane : natural range 0 to LANES - 1 := 0;
    signal s_bias : std_logic_vector(LANES * ACC_W - 1 downto 0) := (others => '0');

    -- the memory data stage: control of the term whose data is there
    signal s_valid_d, s_first_d, s_last_d : std_logic := '0';

    -- pixel address, mask and last flag travel along: 1 memory data, 2 operands, 3 products, 4 tree sum, 5 accumulator
    type t_addr_pipe is array (1 to 5) of addr_t;
    type t_mask_pipe is array (1 to 5) of std_logic_vector(LANES - 1 downto 0);
    signal s_px_pipe : t_addr_pipe;
    signal s_mask_pipe : t_mask_pipe;
    signal s_last_pipe : std_logic_vector(1 to 5) := (others => '0');

    signal s_acc : std_logic_vector(LANES * ACC_W - 1 downto 0);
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

    -- loop_nest and window_gen count k blocks of 16 output channels, the taps are used in parallel
    process(s_cfg)
        variable v : layer_cfg_t;
    begin
        v := s_cfg;
        v.k := (s_cfg.k + LANES - 1) / LANES;
        s_win_cfg <= v;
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

    u_win : entity work.window_gen
        port map (
            i_clk => i_clk, i_rst => i_rst, i_cfg => s_win_cfg, i_const => s_const, i_start => s_setup_done,
            i_src_ok => i_src_ok, o_rd_valid => o_rd_valid, i_rd_ready => i_rd_ready, o_rd_addr => o_rd_addr,
            i_rsp_valid => i_rsp_valid, i_rsp_word => i_rsp_word,
            o_ready => s_win_ready, i_step => s_step, o_x9 => s_x9,
            o_k => s_wk, o_oy => s_woy, o_ox => s_wox, o_c => s_wc
        );

    s_term <= s_running and s_win_ready when s_state = ST_RUN else '0';
    s_step <= s_term and i_ce;

    o_term_valid <= s_term;
    o_w_addr <= s_w_ptr;

    -- bias read of lane s_lane, none for a lane of k >= K
    s_real <= '1' when s_lane < s_k_rem else '0';
    o_b_rd <= '1' when s_state = ST_BIAS and s_real = '1' else '0';
    o_b_addr <= s_b_ptr;

    gen_mask : for l in 0 to LANES - 1 generate
        s_mask(l) <= '1' when l < s_k_rem else '0';
    end generate gen_mask;

    process(i_clk)
    begin
        if rising_edge(i_clk) then
            if s_setup_done = '1' then
                s_state <= ST_BIAS;
                s_lane <= 0;
                s_w_ptr <= s_cfg.w_base;
                s_w_blk <= s_cfg.w_base;
                s_b_ptr <= s_cfg.b_base;
                s_px_ptr <= s_cfg.out_base;
                s_k_rem <= s_cfg.k;
            end if;

            -- bias load: one lane per enabled clock, then the terms
            if s_state = ST_BIAS and i_ce = '1' then
                if s_real = '1' then
                    s_b_ptr <= s_b_ptr + 4;
                end if;
                if s_lane = LANES - 1 then
                    s_state <= ST_RUN;
                else
                    s_lane <= s_lane + 1;
                end if;
            end if;

            -- pointers move with the term that is taken: weight word, pixel, k block
            if s_step = '1' then
                if s_at_max(2) = '0' then
                    s_w_ptr <= s_w_ptr + 1;
                else
                    s_px_ptr <= s_px_ptr + C_PX_BYTES;
                    if s_at_max(3) = '1' and s_at_max(4) = '1' then -- the last pixel of the k block
                        s_w_blk <= s_w_blk + s_cfg.c;
                        s_w_ptr <= s_w_blk + s_cfg.c;
                        if s_at_max(5) = '0' then -- bias of the next k block
                            s_k_rem <= s_k_rem - LANES;
                            s_state <= ST_BIAS;
                            s_lane <= 0;
                        end if;
                    else
                        s_w_ptr <= s_w_blk;
                    end if;
                end if;
            end if;

            if i_ce = '1' then
                -- bias memory data stage: the register changes only while no term waits for it
                s_bd_valid <= '1' when s_state = ST_BIAS else '0';
                s_bd_real <= s_real;
                s_bd_lane <= s_lane;
                if s_bd_valid = '1' then
                    for l in 0 to LANES - 1 loop
                        if s_bd_lane = l then
                            if s_bd_real = '1' then
                                s_bias(ACC_W * l + ACC_W - 1 downto ACC_W * l) <= std_logic_vector(i_b_data);
                            else
                                s_bias(ACC_W * l + ACC_W - 1 downto ACC_W * l) <= (others => '0');
                            end if;
                        end if;
                    end loop;
                end if;

                s_valid_d <= s_term;
                s_first_d <= s_first;
                s_last_d <= s_last;
                s_px_pipe <= s_px_ptr & s_px_pipe(1 to 4);
                s_mask_pipe <= s_mask & s_mask_pipe(1 to 4);
                s_last_pipe <= s_last_out & s_last_pipe(1 to 4);
            end if;

            if i_rst = '1' then
                s_state <= ST_IDLE;
                s_bd_valid <= '0';
                s_valid_d <= '0';
            end if;

            -- lockstep (U10), simulation only: window_gen walks the layer on its own, both must be at the same term
            -- pragma translate_off
            assert s_step /= '1' or (s_wk = s_k and s_woy = s_oy and s_wox = s_ox and s_wc = s_c)
                report "conv_core_v4: window " & integer'image(s_wk) & " " & integer'image(s_woy) & " " & integer'image(s_wox) & " "
                    & integer'image(s_wc) & " used for term " & integer'image(s_k) & " " & integer'image(s_oy) & " " & integer'image(s_ox)
                    & " " & integer'image(s_c) severity failure;
            -- pragma translate_on
        end if;
    end process;

    u_array : entity work.pe_array
        port map (
            i_clk => i_clk, i_rst => i_rst, i_en => i_ce, i_valid => s_valid_d, i_first => s_first_d, i_last => s_last_d,
            i_bias => s_bias, i_win => s_x9, i_wgt => i_w16_data,
            o_acc => s_acc, o_acc_valid => s_acc_valid
        );

    o_px_we <= s_acc_valid;
    o_px_addr <= s_px_pipe(5);
    o_px_data <= s_acc;
    o_px_mask <= s_mask_pipe(5);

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
                if s_acc_valid = '1' and s_last_pipe(5) = '1' then
                    s_busy <= '0';
                    o_done <= '1';
                    assert s_win_ready = '0' report "conv_core_v4: a window is left after the last term" severity failure;
                end if;
            end if;
        end if;
    end process;

    o_busy <= s_busy;
    o_cycles <= s_cycles;
end architecture rtl;
