-- Author: Olimjon Mirzayusupov
-- window_gen: the x side of conv_core_v3 (task 4.2, docs/plans/window-unroll.md section 3)
-- gives the fy * fx input values of one window for one input channel per clock, tap t = fy * FX + fx in byte t
-- two window registers of TAPS words: the loader fills one with the next (pixel, channel block), the other one is in use
-- loader: its own counters walk k, oy, ox, channel block, fy, fx (k slowest), one tap per clock, no division; the steps
-- come from layer_setup, with in_base = 0, so an address is a byte offset inside the input map
-- a tap inside the input is one read of the 128-bit word around its byte; a padding tap is not read and gives 0, and so do
-- the taps from fy * fx on; a register is only loaded again once its last channel was taken, so answers never have to wait
-- read port: command with valid / ready, answers in command order without ready, from input_buf (next clock) or from DDR;
-- no command while i_src_ok = 0, the input map must be complete before
-- use: o_ready = 1 means the current term is here; i_step = 1 (only then) takes it, o_x9 shows it from the next clock on
-- and holds; a window lasts min(in_lanes, channels left) terms
-- o_k, o_oy, o_ox, o_c are the indices of the current term, the core compares them with its own (lockstep assert)
-- limits: fy * fx <= TAPS, in_lanes = 1 or 16; i_cfg and i_const hold from i_start until the layer is done
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;

use work.camus_pkg.all;

entity window_gen is
    port (
        i_clk, i_rst : in std_logic;
        i_cfg : in layer_cfg_t; -- as latched by layer_setup, with in_base = 0
        i_const : in addr_const_t;
        i_start : in std_logic; -- one clock, with o_done of layer_setup
        i_src_ok : in std_logic; -- the source holds the input map: after the fill, or at once for DDR
        -- read port
        o_rd_valid : out std_logic;
        i_rd_ready : in std_logic;
        o_rd_addr : out unsigned(AXI_ADDR_W-1 downto 0); -- byte offset of a word, a multiple of 16
        i_rsp_valid : in std_logic;
        i_rsp_word : in std_logic_vector(LANES * ACT_W - 1 downto 0);
        -- the core
        o_ready : out std_logic;
        i_step : in std_logic;
        o_x9 : out std_logic_vector(TAPS * ACT_W - 1 downto 0);
        o_k, o_oy, o_ox, o_c : out natural
    );
end entity window_gen;

architecture rtl of window_gen is
    subtype addr_t is unsigned(AXI_ADDR_W-1 downto 0);
    subtype dim_t is natural range 0 to 2**16 - 1;
    subtype pos_t is integer range -8 to 2**17; -- input row or column, negative in the top and left padding
    subtype reg_t is natural range 0 to 1;
    subtype tap_t is natural range 0 to TAPS - 1;
    subtype lane_t is natural range 0 to LANES - 1;
    subtype word_t is std_logic_vector(LANES * ACT_W - 1 downto 0);

    -- the two window registers: the words, which taps hold one (the others read 0), reads on their way
    type t_window is array (tap_t) of word_t;
    type t_windows is array (reg_t) of t_window;
    type t_has is array (reg_t) of std_logic_vector(0 to TAPS - 1);
    type t_open is array (reg_t) of natural range 0 to TAPS;
    signal s_win : t_windows;
    signal s_has : t_has := (others => (others => '0'));
    signal s_open : t_open := (others => 0);
    signal s_walked : std_logic_vector(0 to 1) := "00"; -- every tap of the window was handled by the loader
    -- what a window is for
    type t_tag is record
        k, oy, ox, c : dim_t; -- c: first channel
        last : lane_t; -- lane of the last channel
    end record;
    type t_tags is array (reg_t) of t_tag;
    signal s_tag : t_tags := (others => (0, 0, 0, 0, 0));

    -- loader: indices, channels left from this block on, then the pointers, one per loop level as in addr_gen
    signal s_walk : std_logic := '0';
    signal s_ld : reg_t := 0; -- the register being loaded
    signal s_k, s_oy, s_ox, s_c, s_c_left : dim_t := 0;
    signal s_fy, s_fx : natural range 0 to 7 := 0;
    signal s_tap : tap_t := 0;
    signal s_p, s_p_row, s_p_win, s_p_pix, s_p_line : addr_t; -- tap, kernel row, window, output pixel, output row
    signal s_blk : addr_t; -- step to the next channel block, in_lanes * h * w
    signal s_iy, s_ix, s_iy_win, s_ix_win : pos_t := 0;
    signal s_inside, s_go, s_rd, s_adv : std_logic;

    -- where the answers belong, in command order; at most 2 * TAPS are on their way
    type t_dest is record
        reg : reg_t;
        tap : tap_t;
        off : lane_t; -- byte of the tap inside the word, 0 for in_lanes = 16
    end record;
    constant C_QUEUE : natural := 32;
    type t_queue is array (0 to C_QUEUE - 1) of t_dest;
    signal s_queue : t_queue;
    signal s_wp, s_rp : natural range 0 to C_QUEUE - 1 := 0;

    -- use
    signal s_use : reg_t := 0;
    signal s_lane : lane_t := 0;
    signal s_ready : std_logic;
    signal s_x9 : std_logic_vector(TAPS * ACT_W - 1 downto 0) := (others => '0');

    function pick(word : word_t; lane : lane_t) return std_logic_vector is
    begin
        return std_logic_vector(resize(shift_right(unsigned(word), ACT_W * lane), ACT_W));
    end function pick;
begin
    assert 2 * TAPS <= C_QUEUE report "window_gen: the queue is too small for this many taps" severity failure;

    -- the current tap: go on if its register is free, with a read only if it lies inside the input
    s_inside <= '1' when s_iy >= 0 and s_iy < i_cfg.h and s_ix >= 0 and s_ix < i_cfg.w else '0';
    s_go <= s_walk and i_src_ok and not s_walked(s_ld);
    s_rd <= s_go and s_inside;
    s_adv <= s_go and (i_rd_ready or not s_inside);
    o_rd_valid <= s_rd;
    o_rd_addr <= s_p(AXI_ADDR_W-1 downto 4) & "0000";

    s_ready <= '1' when s_walked(s_use) = '1' and s_open(s_use) = 0 else '0';
    o_ready <= s_ready;
    o_x9 <= s_x9;
    o_k <= s_tag(s_use).k;
    o_oy <= s_tag(s_use).oy;
    o_ox <= s_tag(s_use).ox;
    o_c <= s_tag(s_use).c + s_lane;

    process(i_clk)
        variable v_open : t_open;
        variable v_dest : t_dest;
        variable v_word : word_t;
        variable v_p : addr_t;
    begin
        if rising_edge(i_clk) then
            v_open := s_open;

            -- answers; for in_lanes = 1 the byte of the tap moves to lane 0
            v_dest := s_queue(s_rp);
            if i_rsp_valid = '1' then
                assert s_rp /= s_wp report "window_gen: answer without a command" severity failure;
                v_word := i_rsp_word;
                v_word(ACT_W - 1 downto 0) := pick(i_rsp_word, v_dest.off);
                s_win(v_dest.reg)(v_dest.tap) <= v_word;
                s_has(v_dest.reg)(v_dest.tap) <= '1';
                v_open(v_dest.reg) := v_open(v_dest.reg) - 1;
                s_rp <= (s_rp + 1) mod C_QUEUE;
            end if;

            -- use: one channel per step, the register is free again after its last one
            if i_step = '1' then
                assert s_ready = '1' report "window_gen: step without a window" severity failure;
                for t in 0 to TAPS - 1 loop
                    if s_has(s_use)(t) = '1' then
                        s_x9(ACT_W * t + ACT_W - 1 downto ACT_W * t) <= pick(s_win(s_use)(t), s_lane);
                    else
                        s_x9(ACT_W * t + ACT_W - 1 downto ACT_W * t) <= (others => '0');
                    end if;
                end loop;
                if s_lane = s_tag(s_use).last then
                    s_lane <= 0;
                    s_walked(s_use) <= '0';
                    s_has(s_use) <= (others => '0');
                    s_use <= 1 - s_use;
                else
                    s_lane <= s_lane + 1;
                end if;
            end if;

            -- loader
            if s_adv = '1' then
                if s_inside = '1' then
                    s_queue(s_wp) <= (reg => s_ld, tap => s_tap, off => to_integer(s_p(3 downto 0)));
                    s_wp <= (s_wp + 1) mod C_QUEUE;
                    v_open(s_ld) := v_open(s_ld) + 1;
                end if;

                if s_fx /= i_cfg.fx - 1 then -- next tap of the kernel row
                    s_fx <= s_fx + 1;
                    s_tap <= s_tap + 1;
                    s_p <= s_p + i_const.x_fx;
                    s_ix <= s_ix + 1;
                elsif s_fy /= i_cfg.fy - 1 then -- next kernel row
                    s_fx <= 0;
                    s_fy <= s_fy + 1;
                    s_tap <= s_tap + 1;
                    v_p := s_p_row + i_const.x_fy;
                    s_p <= v_p;
                    s_p_row <= v_p;
                    s_iy <= s_iy + 1;
                    s_ix <= s_ix_win;
                else -- the window is complete, go on with the other register
                    s_walked(s_ld) <= '1';
                    s_tag(s_ld).k <= s_k;
                    s_tag(s_ld).oy <= s_oy;
                    s_tag(s_ld).ox <= s_ox;
                    s_tag(s_ld).c <= s_c;
                    if s_c_left > i_cfg.in_lanes then
                        s_tag(s_ld).last <= i_cfg.in_lanes - 1;
                    else
                        s_tag(s_ld).last <= s_c_left - 1;
                    end if;
                    s_ld <= 1 - s_ld;
                    s_fx <= 0;
                    s_fy <= 0;
                    s_tap <= 0;

                    if s_c_left > i_cfg.in_lanes then -- next channel block, same pixel
                        s_c <= s_c + i_cfg.in_lanes;
                        s_c_left <= s_c_left - i_cfg.in_lanes;
                        v_p := s_p_win + s_blk;
                        s_iy <= s_iy_win;
                        s_ix <= s_ix_win;
                    else
                        s_c <= 0;
                        s_c_left <= i_cfg.c;
                        if s_ox /= i_const.ow - 1 then -- next output pixel
                            s_ox <= s_ox + 1;
                            v_p := s_p_pix + i_const.x_ox;
                            s_iy <= s_iy_win;
                            s_ix_win <= s_ix_win + i_cfg.stride;
                            s_ix <= s_ix_win + i_cfg.stride;
                        else
                            s_ox <= 0;
                            s_ix_win <= -i_cfg.pad;
                            s_ix <= -i_cfg.pad;
                            if s_oy /= i_const.oh - 1 then -- next output row
                                s_oy <= s_oy + 1;
                                v_p := s_p_line + i_const.x_oy;
                                s_iy_win <= s_iy_win + i_cfg.stride;
                                s_iy <= s_iy_win + i_cfg.stride;
                            else -- next output channel, or the end
                                s_oy <= 0;
                                v_p := i_const.x_org;
                                s_iy_win <= -i_cfg.pad;
                                s_iy <= -i_cfg.pad;
                                if s_k /= i_cfg.k - 1 then
                                    s_k <= s_k + 1;
                                else
                                    s_walk <= '0';
                                end if;
                            end if;
                            s_p_line <= v_p;
                        end if;
                        s_p_pix <= v_p;
                    end if;
                    s_p_win <= v_p;
                    s_p_row <= v_p;
                    s_p <= v_p;
                end if;
            end if;
            s_open <= v_open;

            if i_start = '1' then
                assert i_cfg.fy * i_cfg.fx <= TAPS and (i_cfg.in_lanes = 1 or i_cfg.in_lanes = LANES)
                    report "window_gen: kernel with too many taps, or in_lanes is not 1 or 16" severity failure;
                assert s_walk = '0' and s_walked = "00" report "window_gen: start while a layer runs" severity failure;
                s_walk <= '1';
                s_k <= 0;
                s_oy <= 0;
                s_ox <= 0;
                s_c <= 0;
                s_c_left <= i_cfg.c;
                s_blk <= i_const.x_cblk + i_const.x_fx - 1;
                s_p <= i_const.x_org;
                s_p_row <= i_const.x_org;
                s_p_win <= i_const.x_org;
                s_p_pix <= i_const.x_org;
                s_p_line <= i_const.x_org;
                s_iy <= -i_cfg.pad;
                s_iy_win <= -i_cfg.pad;
                s_ix <= -i_cfg.pad;
                s_ix_win <= -i_cfg.pad;
            end if;

            if i_rst = '1' then
                s_walk <= '0';
                s_walked <= "00";
                s_has <= (others => (others => '0'));
                s_open <= (others => 0);
                s_ld <= 0;
                s_use <= 0;
                s_lane <= 0;
                s_fx <= 0;
                s_fy <= 0;
                s_tap <= 0;
                s_wp <= 0;
                s_rp <= 0;
            end if;
        end if;
    end process;
end architecture rtl;
