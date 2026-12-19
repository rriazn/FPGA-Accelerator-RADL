-- Author: Roman Riazanov
-- pixel_writer: buffers the 16 results of one pixel and writes them to DDR as a single 64-byte burst
-- pauses the core (using o_room = '0') when FIFO is full
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;

use work.camus_pkg.all;

entity pixel_writer is
    generic (
        G_DEPTH : positive := 8 -- pixels in the FIFO, at least 4
    );
    port (
        i_clk, i_rst : in std_logic;
        -- one pixel per strobe, cannot be stalled
        i_px_we : in std_logic;
        i_px_addr : in unsigned(AXI_ADDR_W - 1 downto 0); -- 64 B aligned
        i_px_data : in std_logic_vector(LANES * ACC_W - 1 downto 0); -- lane l at bits 32l+31 to 32l
        i_px_mask : in std_logic_vector(LANES - 1 downto 0); -- 1: write lane l; bit 0 is always 1
        o_room : out std_logic; -- at least 3 places free, the core may move
        o_idle : out std_logic; -- FIFO empty and every command answered
        -- axi_master_wr requester
        o_cmd_valid : out std_logic;
        i_cmd_ready : in std_logic;
        o_cmd_addr : out unsigned(AXI_ADDR_W - 1 downto 0);
        o_cmd_len : out unsigned(7 downto 0); -- 64 * 8 / AXI_DATA_W - 1: 3 on the Ultra96, 7 on the ZedBoard
        o_wdata_valid : out std_logic;
        i_wdata_ready : in std_logic;
        o_wdata : out std_logic_vector(AXI_DATA_W - 1 downto 0);
        o_wstrb : out std_logic_vector(AXI_DATA_W / 8 - 1 downto 0);
        o_wlast : out std_logic;
        i_wr_done : in std_logic
    );
end entity pixel_writer;

architecture rtl of pixel_writer is
    constant C_PX_BITS : positive := LANES * ACC_W;
    constant C_BEATS : positive := C_PX_BITS / AXI_DATA_W; -- beats of one pixel
    constant C_PER_BEAT : positive := AXI_DATA_W / ACC_W; -- lanes in one beat
    constant C_MAX_OPEN : natural := 15;

    type t_addr_mem is array (0 to G_DEPTH - 1) of unsigned(AXI_ADDR_W - 1 downto 0);
    type t_data_mem is array (0 to G_DEPTH - 1) of std_logic_vector(C_PX_BITS - 1 downto 0);
    type t_mask_mem is array (0 to G_DEPTH - 1) of std_logic_vector(LANES - 1 downto 0);

    signal s_f_addr : t_addr_mem;
    signal s_f_data : t_data_mem;
    signal s_f_mask : t_mask_mem;
    signal s_f_wp, s_f_rp : natural range 0 to G_DEPTH - 1 := 0;
    signal s_f_cnt : natural range 0 to G_DEPTH := 0;

    -- the pixel being sent
    signal s_busy : std_logic := '0';
    signal s_cmd_sent, s_w_sent : std_logic := '0';
    signal s_beat : natural range 0 to C_BEATS - 1 := 0;
    signal s_addr : unsigned(AXI_ADDR_W - 1 downto 0) := (others => '0');
    signal s_data : std_logic_vector(C_PX_BITS - 1 downto 0) := (others => '0');
    signal s_mask : std_logic_vector(LANES - 1 downto 0) := (others => '0');
    signal s_open : natural range 0 to C_MAX_OPEN := 0; -- commands taken from the FIFO whose response is not here yet
begin
    assert G_DEPTH >= 4 report "pixel_writer: G_DEPTH must be at least 4" severity failure;
    assert C_PX_BITS mod AXI_DATA_W = 0 and C_BEATS <= 256 and AXI_DATA_W >= ACC_W
        report "pixel_writer: a pixel must be a whole number of beats, at most 256" severity failure;

    o_room <= '1' when s_f_cnt <= G_DEPTH - 3 else '0';
    o_idle <= '1' when s_f_cnt = 0 and s_busy = '0' and s_open = 0 else '0';

    o_cmd_valid <= s_busy and not s_cmd_sent;
    o_cmd_addr <= s_addr;
    o_cmd_len <= to_unsigned(C_BEATS - 1, 8);
    o_wdata_valid <= s_busy and not s_w_sent;
    o_wlast <= '1' when s_beat = C_BEATS - 1 else '0';

    -- beat s_beat of the pixel with its strobes, constant slice bounds (a variable bounded slice stops GHDL synthesis)
    process(s_beat, s_data, s_mask)
        variable v_d : std_logic_vector(AXI_DATA_W - 1 downto 0);
        variable v_s : std_logic_vector(AXI_DATA_W / 8 - 1 downto 0);
    begin
        v_d := (others => '0');
        v_s := (others => '0');
        for b in 0 to C_BEATS - 1 loop
            if s_beat = b then
                v_d := s_data(AXI_DATA_W * b + AXI_DATA_W - 1 downto AXI_DATA_W * b);
                for i in 0 to C_PER_BEAT - 1 loop
                    v_s(4 * i + 3 downto 4 * i) := (others => s_mask(b * C_PER_BEAT + i));
                end loop;
            end if;
        end loop;
        o_wdata <= v_d;
        o_wstrb <= v_s;
    end process;

    process(i_clk)
        variable v_cmd_hs, v_w_hs, v_last_hs, v_fin, v_pop : boolean;
    begin
        if rising_edge(i_clk) then
            v_cmd_hs := s_busy = '1' and s_cmd_sent = '0' and i_cmd_ready = '1';
            v_w_hs := s_busy = '1' and s_w_sent = '0' and i_wdata_ready = '1';
            v_last_hs := v_w_hs and s_beat = C_BEATS - 1;
            v_pop := false;

            -- send FSM: the command once, the beats in order
            if v_cmd_hs then
                s_cmd_sent <= '1';
            end if;
            if v_w_hs then
                if v_last_hs then
                    s_w_sent <= '1';
                else
                    s_beat <= s_beat + 1;
                end if;
            end if;
            v_fin := s_busy = '1' and (s_cmd_sent = '1' or v_cmd_hs) and (s_w_sent = '1' or v_last_hs);
            if v_fin then
                s_busy <= '0';
            end if;
            -- the next pixel in the clock in which the current one is finished
            if (s_busy = '0' or v_fin) and s_f_cnt > 0 and s_open < C_MAX_OPEN then
                s_addr <= s_f_addr(s_f_rp);
                s_data <= s_f_data(s_f_rp);
                s_mask <= s_f_mask(s_f_rp);
                s_beat <= 0;
                s_cmd_sent <= '0';
                s_w_sent <= '0';
                s_busy <= '1';
                v_pop := true;
            end if;

            -- commands without a response yet
            if i_wr_done = '1' then
                assert s_open > 0 report "pixel_writer: write response without a command" severity failure;
            end if;
            if v_pop and i_wr_done = '0' then
                s_open <= s_open + 1;
            elsif not v_pop and i_wr_done = '1' then
                s_open <= s_open - 1;
            end if;

            -- FIFO
            assert not (i_px_we = '1' and s_f_cnt = G_DEPTH and not v_pop)
                report "pixel_writer: pixel fifo overflow, the core did not stop on o_room" severity failure;
            assert not (i_px_we = '1' and i_px_addr(5 downto 0) /= 0)
                report "pixel_writer: pixel address is not 64 B aligned" severity failure;
            if i_px_we = '1' then
                s_f_addr(s_f_wp) <= i_px_addr;
                s_f_data(s_f_wp) <= i_px_data;
                s_f_mask(s_f_wp) <= i_px_mask;
                s_f_wp <= (s_f_wp + 1) mod G_DEPTH;
            end if;
            if v_pop then
                s_f_rp <= (s_f_rp + 1) mod G_DEPTH;
            end if;
            if i_px_we = '1' and not v_pop then
                s_f_cnt <= s_f_cnt + 1;
            elsif i_px_we = '0' and v_pop then
                s_f_cnt <= s_f_cnt - 1;
            end if;

            if i_rst = '1' then
                s_f_wp <= 0;
                s_f_rp <= 0;
                s_f_cnt <= 0;
                s_busy <= '0';
                s_cmd_sent <= '0';
                s_w_sent <= '0';
                s_open <= 0;
            end if;
        end if;
    end process;
end architecture rtl;
