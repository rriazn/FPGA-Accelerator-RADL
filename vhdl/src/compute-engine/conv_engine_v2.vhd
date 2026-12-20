-- Author: Roman Riazanov
-- conv_engine_v2: conv_engine_v1 with the weights and biases in on-chip ROMs (weight_rom)
-- per MAC term: read x from DDR (not at padding), then one i_ce pulse; w and bias come from the ROM at the core's addresses
-- i_cfg.w_base and i_cfg.b_base are byte offsets into the ROMs (rom_map.txt), not DDR addresses
-- a padding term needs no read at all and gets i_ce at once
-- an offset outside the ROMs (or a misaligned bias offset) sets the error flag, the layer runs to the end
-- fifo, done and error as in v1: o_done after the last write response, o_error is a pulse together with it
-- Author: Olimjon Mirzayusupov (writes in flight, task 4.2, docs/plans/window-unroll.md U9): the write side sends the next
-- result as soon as command and data of the last one are taken and does not wait for its response; a counter holds the
-- writes without a response, axi_master_wr allows 8 bursts on the bus
-- Author: Olimjon Mirzayusupov (input buffer G_XBUF, task 4.1 option A, docs/plans/input-buffers.md)
-- G_XBUF = true: at start the input size ceil(c / in_lanes) * in_lanes * h * w is summed, one channel block per clock;
-- if it fits G_XBUF_BYTES and in_base is beat aligned, the input is read into input_buf with commands of up to 256 beats,
-- the core gets i_cfg with in_base = 0 so its x addresses are buffer offsets, and it runs one term per clock once the
-- fill is done; otherwise (DDR fallback) the layer runs as without G_XBUF, one x read per term
-- G_XBUF = false: the engine as above
-- in every build a layer without input or output (layer_empty) does not start, it ends at once with the error flag, without a
-- read or a write
-- Author: Olimjon Mirzayusupov (3x3 window, task 4.2, docs/plans/window-unroll.md): G_WIN = true (needs G_XBUF) is v3
-- the one core is conv_core_v3, up to TAPS MACs per clock, instead of conv_core_v1; the x reads per term do not exist then
-- a layer that fits G_XBUF_BYTES is filled into input_buf as above, in words of 128 bit; window_gen reads it from there once
-- the fill is done; a bigger layer has no fill, window_gen reads its words from DDR, one command per word
-- on a 64-bit bus a beat packer joins two beats to a word, for the fill and for the words from DDR
-- a layer that the core cannot run (fy * fx > TAPS, in_lanes not 1 or 16) or whose in_base is not beat aligned ends at once
-- with the error flag, without a read or a write
-- Author: Roman Riazanov (16 lanes, task 4.3, docs/plans/lane-unroll.md): G_ARRAY = true (needs G_WIN) is v4
-- the one core is conv_core_v4, 16 output lanes (144 MACs per clock); the weights come from weight_rom16, 144 bytes per
-- word, and i_cfg.w_base is a word index into it (VERSION 3); the 16 results of a pixel leave through pixel_writer as one
-- command of 64 bytes; G_FIFO_DEPTH is the depth of its fifo in pixels
-- a layer that v4 cannot run ends at once with the error flag, without a read or a write: out_lanes not 16, out_base not
-- 64 B aligned, b_base not 4 byte aligned, a weight word range or a bias range outside the ROMs (no check per term)
library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;

use work.camus_pkg.all;

entity conv_engine_v2 is
    generic (
        G_FIFO_DEPTH : natural := 8; -- result fifo, at least 4
        G_W_INIT : string; -- path of w_rom.mem
        G_B_INIT : string; -- path of b_rom.mem
        G_W_BYTES : positive; -- W_ROM_BYTES
        G_B_WORDS : positive; -- B_ROM_WORDS
        G_XBUF : boolean := false; -- true: input buffer (input_buf), see above
        G_XBUF_BYTES : positive := 262144; -- input_buf capacity, a power of two; a larger input is read from DDR during the layer
        G_WIN : boolean := false; -- true: v3, the 3x3 window core, needs G_XBUF, see above
        G_ARRAY : boolean := false; -- true: v4, 16 output lanes, needs G_WIN, see above
        G_W16_INIT : string := ""; -- v4: path of w16_rom.mem
        G_W16_WORDS : positive := 1 -- v4: W16_ROM_WORDS
    );
    port (
        i_clk, i_rst : in std_logic;
        i_cfg : in layer_cfg_t;
        i_start : in std_logic;
        o_busy, o_done, o_error : out std_logic; -- done and error are one clock pulses
        o_cycles : out unsigned(31 downto 0); -- clocks from start until done, write drain included
        -- axi_master_rd command and response
        o_rd_cmd_valid : out std_logic;
        i_rd_cmd_ready : in std_logic;
        o_rd_cmd_addr : out unsigned(AXI_ADDR_W-1 downto 0);
        o_rd_cmd_len : out unsigned(7 downto 0);
        i_rd_rsp_valid : in std_logic;
        o_rd_rsp_ready : out std_logic;
        i_rd_rsp_data : in std_logic_vector(AXI_DATA_W-1 downto 0);
        i_rd_rsp_last : in std_logic;
        i_rd_rsp_error : in std_logic;
        -- axi_master_wr command, data and response
        o_wr_cmd_valid : out std_logic;
        i_wr_cmd_ready : in std_logic;
        o_wr_cmd_addr : out unsigned(AXI_ADDR_W-1 downto 0);
        o_wr_cmd_len : out unsigned(7 downto 0);
        o_wr_data_valid : out std_logic;
        i_wr_data_ready : in std_logic;
        o_wr_data : out std_logic_vector(AXI_DATA_W-1 downto 0);
        o_wr_strb : out std_logic_vector(AXI_DATA_W/8-1 downto 0);
        o_wr_last : out std_logic;
        i_wr_done : in std_logic;
        i_wr_error : in std_logic
    );
end entity conv_engine_v2;

architecture rtl of conv_engine_v2 is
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

    constant C_BEAT_BYTES : natural := AXI_DATA_W / 8;
    constant C_OFF_W : natural := log2c(C_BEAT_BYTES); -- address bits inside a beat
    constant C_MAX_CMD : natural := 256; -- beats per fill command, the most axi_master_rd takes

    -- Author: Olimjon Mirzayusupov (3x3 window): width of input_buf, the beats that make one of its words
    function buf_width return positive is
    begin
        if G_WIN then
            return LANES * ACT_W;
        end if;
        return AXI_DATA_W;
    end function buf_width;
    constant C_BUF_W : positive := buf_width;
    constant C_PACK : positive := C_BUF_W / AXI_DATA_W; -- 1, or 2 with G_WIN on a 64-bit bus
    constant C_WORD_OFF_W : natural := log2c(C_BUF_W / 8);

    type rstate_t is (R_IDLE, R_X_CMD, R_X_RSP, R_GO);
    -- input buffer: sizing at start, then the core start and the fill
    type xstate_t is (X_IDLE, X_HW, X_HWL, X_SUM, X_GO, X_RUN);
    type wstate_t is (W_IDLE, W_SEND);
    constant C_MAX_OPEN : natural := 15; -- more than the master can hold: 8 on the bus, one in its command slot, the one in W_SEND
    type addr_fifo_t is array (0 to G_FIFO_DEPTH-1) of unsigned(AXI_ADDR_W-1 downto 0);
    type data_fifo_t is array (0 to G_FIFO_DEPTH-1) of acc_t;

    -- address of the beat that holds a byte address
    function align(a : unsigned(AXI_ADDR_W-1 downto 0)) return unsigned is
    begin
        return a and not to_unsigned(C_BEAT_BYTES - 1, AXI_ADDR_W);
    end function align;

    -- int8 at a byte address inside a beat
    function pick_i8(beat : std_logic_vector(AXI_DATA_W-1 downto 0); a : unsigned(AXI_ADDR_W-1 downto 0)) return act_t is
        variable v : unsigned(AXI_DATA_W-1 downto 0);
    begin
        v := shift_right(unsigned(beat), 8 * to_integer(a(C_OFF_W-1 downto 0)));
        return signed(v(ACT_W-1 downto 0));
    end function pick_i8;

    -- core
    signal s_ce : std_logic;
    signal s_core_cfg : layer_cfg_t;
    signal s_x_core : act_t;
    signal s_core_busy, s_core_done, s_term_valid, s_x_rd, s_b_rd, s_out_we, s_core_start : std_logic;
    signal s_x_addr, s_w_addr, s_b_addr, s_out_addr : unsigned(AXI_ADDR_W-1 downto 0);
    signal s_out_data : acc_t;
    signal s_x_data : act_t := (others => '0');
    signal s_w_data : act_t;
    signal s_b_data : acc_t;

    -- read side: address of the input being fetched, then the fetched value
    signal s_rstate : rstate_t := R_IDLE;
    signal s_x_addr_q : unsigned(AXI_ADDR_W-1 downto 0);
    signal s_x_f : act_t := (others => '0');

    -- input buffer (G_XBUF): latched config, size, fill counters
    signal s_xstate : xstate_t := X_IDLE;
    signal s_cfg_q : layer_cfg_t;
    signal s_hw : unsigned(31 downto 0) := (others => '0');
    signal s_hwl, s_bytes : unsigned(39 downto 0) := (others => '0');
    signal s_rem : natural range 0 to 2**16 - 1 := 0; -- input channels not yet counted
    signal s_use_buf : std_logic := '0'; -- this layer runs from input_buf
    signal s_fill_done : std_logic := '0';
    signal s_req_addr, s_req_left, s_fill_n : unsigned(31 downto 0) := (others => '0'); -- next command, beats not yet asked for
    signal s_rsp_left, s_wr_idx : unsigned(31 downto 0) := (others => '0'); -- beats not yet received, next buffer word
    signal s_buf_we : std_logic;
    signal s_buf_x : act_t := (others => '0');
    signal s_buf_rd_en : std_logic;
    signal s_buf_rd_addr : unsigned(AXI_ADDR_W-1 downto 0);
    signal s_buf_word : std_logic_vector(C_BUF_W-1 downto 0);
    -- beat packer: the word that the current beat completes
    signal s_pack_cnt : natural range 0 to 1 := 0; -- beats already kept for the next word
    signal s_word_valid : std_logic;
    signal s_word : std_logic_vector(C_BUF_W-1 downto 0);

    -- window core (G_WIN): its read port, source input_buf or DDR
    signal s_w9_data : std_logic_vector(TAPS * ACT_W - 1 downto 0);
    signal s_win_ddr : std_logic; -- this layer reads its words from DDR
    signal s_win_rd_valid : std_logic := '0';
    signal s_win_addr : unsigned(AXI_ADDR_W-1 downto 0) := (others => '0');
    signal s_bad : std_logic; -- the core cannot run the latched layer
    -- Author: Roman Riazanov (16 lanes): v4 weight words, pixel writer; s_wwords = ceil(k / 16) * c is a register of its own
    signal s_w16_data : std_logic_vector(LANES * TAPS * ACT_W - 1 downto 0);
    signal s_wwords : unsigned(31 downto 0) := (others => '0');
    signal s_bad_rom : std_logic; -- the weight words or the biases of the latched layer are not all inside the ROMs
    signal s_px_room, s_px_idle : std_logic := '1';
    signal s_wr_idle : std_logic; -- no result waits and every write is answered
    signal s_w_top : unsigned(AXI_ADDR_W downto 0); -- highest weight address of a term, one bit more so that it cannot wrap

    -- result fifo and write side
    signal s_f_addr : addr_fifo_t;
    signal s_f_data : data_fifo_t;
    signal s_f_wp, s_f_rp : natural range 0 to G_FIFO_DEPTH-1 := 0;
    signal s_f_cnt : natural range 0 to G_FIFO_DEPTH := 0;
    signal s_fifo_ok : std_logic;
    signal s_wstate : wstate_t := W_IDLE;
    signal s_wr_addr : unsigned(AXI_ADDR_W-1 downto 0) := (others => '0');
    signal s_wr_data : acc_t := (others => '0');
    signal s_aw_sent, s_w_sent : std_logic := '0';
    signal s_open : natural range 0 to C_MAX_OPEN := 0; -- writes taken from the fifo whose response is not here yet

    -- control
    signal s_busy : std_logic := '0';
    signal s_empty : std_logic; -- i_cfg has no input or no output, nothing may start
    signal s_go : std_logic; -- this clock starts a layer
    signal s_core_done_seen : std_logic := '0';
    -- Author: Olimjon Mirzayusupov: errors only ever set s_err; "s_err <= s_err or ..." in two places of one process loses a
    -- read error that comes in the same clock as a clean write response, because the last assignment wins
    signal s_err : std_logic := '0';
    signal s_cycles : unsigned(31 downto 0) := (others => '0');
begin
    assert G_FIFO_DEPTH >= 4 report "G_FIFO_DEPTH must be at least 4" severity failure;
    assert AXI_DATA_W >= 32 and 2 ** log2c(AXI_DATA_W) = AXI_DATA_W report "AXI_DATA_W must be a power of two of at least 32" severity failure;

    assert G_XBUF or not G_WIN report "conv_engine_v2: G_WIN needs G_XBUF" severity failure;
    assert C_PACK = 1 or C_PACK = 2 report "conv_engine_v2: a word of input_buf must be one or two beats" severity failure;
    assert G_WIN or not G_ARRAY report "conv_engine_v2: G_ARRAY needs G_WIN" severity failure;
    assert not G_ARRAY or (G_W16_INIT'length > 0 and AXI_DATA_W <= LANES * ACC_W)
        report "conv_engine_v2: G_ARRAY needs G_W16_INIT, and a pixel of 64 bytes must be at least one beat" severity failure;

    gen_core_v1 : if not G_WIN generate
    u_core : entity work.conv_core_v1
        port map (
            i_clk => i_clk, i_rst => i_rst, i_ce => s_ce, i_cfg => s_core_cfg, i_start => s_core_start,
            o_busy => s_core_busy, o_done => s_core_done, o_cycles => open,
            o_term_valid => s_term_valid, o_x_addr => s_x_addr, o_w_addr => s_w_addr, o_b_addr => s_b_addr,
            o_x_rd => s_x_rd, o_b_rd => s_b_rd,
            i_x_data => s_x_core, i_w_data => s_w_data, i_b_data => s_b_data,
            o_out_we => s_out_we, o_out_addr => s_out_addr, o_out_data => s_out_data
        );
        s_buf_rd_en <= s_ce;
        s_buf_rd_addr <= s_x_addr;
    end generate gen_core_v1;

    -- Author: Olimjon Mirzayusupov (3x3 window)
    gen_core_v3 : if G_WIN and not G_ARRAY generate
        signal s_rd_ready, s_rsp_valid : std_logic;
        signal s_buf_rsp : std_logic := '0';
        signal s_rsp_word : std_logic_vector(C_BUF_W-1 downto 0);
    begin
        u_core : entity work.conv_core_v3
            port map (
                i_clk => i_clk, i_rst => i_rst, i_ce => s_ce, i_cfg => s_core_cfg, i_start => s_core_start,
                o_busy => s_core_busy, o_done => s_core_done, o_cycles => open,
                o_term_valid => s_term_valid, o_w_addr => s_w_addr, o_b_addr => s_b_addr, o_b_rd => s_b_rd,
                i_w9_data => s_w9_data, i_b_data => s_b_data,
                i_src_ok => s_fill_done, o_rd_valid => s_win_rd_valid, i_rd_ready => s_rd_ready, o_rd_addr => s_win_addr,
                i_rsp_valid => s_rsp_valid, i_rsp_word => s_rsp_word,
                o_out_we => s_out_we, o_out_addr => s_out_addr, o_out_data => s_out_data
            );
        -- the source of the windows: input_buf answers in the next clock, axi_master_rd in command order
        s_buf_rd_en <= s_win_rd_valid;
        s_buf_rd_addr <= s_win_addr;
        process(i_clk)
        begin
            if rising_edge(i_clk) then
                s_buf_rsp <= s_win_rd_valid and s_use_buf and not i_rst;
            end if;
        end process;
        s_rd_ready <= i_rd_cmd_ready when s_win_ddr = '1' else '1';
        s_rsp_valid <= s_word_valid when s_win_ddr = '1' else s_buf_rsp;
        s_rsp_word <= s_word when s_win_ddr = '1' else s_buf_word;
        -- the x reads per term are not used
        s_x_rd <= '0';
        s_x_addr <= (others => '0');
    end generate gen_core_v3;

    -- Author: Roman Riazanov (16 lanes): v4, the same read port as v3; the results go to pixel_writer
    gen_core_v4 : if G_ARRAY generate
        signal s_rd_ready, s_rsp_valid : std_logic;
        signal s_buf_rsp : std_logic := '0';
        signal s_rsp_word : std_logic_vector(C_BUF_W-1 downto 0);
        signal s_px_we : std_logic;
        signal s_px_addr : unsigned(AXI_ADDR_W-1 downto 0);
        signal s_px_data : std_logic_vector(LANES * ACC_W - 1 downto 0);
        signal s_px_mask : std_logic_vector(LANES - 1 downto 0);
    begin
        u_core : entity work.conv_core_v4
            port map (
                i_clk => i_clk, i_rst => i_rst, i_ce => s_ce, i_cfg => s_core_cfg, i_start => s_core_start,
                o_busy => s_core_busy, o_done => s_core_done, o_cycles => open,
                o_term_valid => s_term_valid, o_w_addr => s_w_addr, i_w16_data => s_w16_data,
                o_b_rd => s_b_rd, o_b_addr => s_b_addr, i_b_data => s_b_data,
                i_src_ok => s_fill_done, o_rd_valid => s_win_rd_valid, i_rd_ready => s_rd_ready, o_rd_addr => s_win_addr,
                i_rsp_valid => s_rsp_valid, i_rsp_word => s_rsp_word,
                o_px_we => s_px_we, o_px_addr => s_px_addr, o_px_data => s_px_data, o_px_mask => s_px_mask
            );
        -- w and bias: the ROM samples the core's addresses at every ce edge and holds its output otherwise (BRAM contract)
        u_rom16 : entity work.weight_rom16
            generic map (G_W_INIT => G_W16_INIT, G_B_INIT => G_B_INIT, G_W_WORDS => G_W16_WORDS, G_B_WORDS => G_B_WORDS)
            port map (
                i_clk => i_clk, i_en => s_ce, i_w_addr => s_w_addr, i_b_addr => s_b_addr,
                o_w_data => s_w16_data, o_b_data => s_b_data
            );
        u_pixels : entity work.pixel_writer
            generic map (G_DEPTH => G_FIFO_DEPTH)
            port map (
                i_clk => i_clk, i_rst => i_rst,
                i_px_we => s_px_we, i_px_addr => s_px_addr, i_px_data => s_px_data, i_px_mask => s_px_mask,
                o_room => s_px_room, o_idle => s_px_idle,
                o_cmd_valid => o_wr_cmd_valid, i_cmd_ready => i_wr_cmd_ready, o_cmd_addr => o_wr_cmd_addr,
                o_cmd_len => o_wr_cmd_len,
                o_wdata_valid => o_wr_data_valid, i_wdata_ready => i_wr_data_ready, o_wdata => o_wr_data,
                o_wstrb => o_wr_strb, o_wlast => o_wr_last, i_wr_done => i_wr_done
            );
        s_buf_rd_en <= s_win_rd_valid;
        s_buf_rd_addr <= s_win_addr;
        process(i_clk)
        begin
            if rising_edge(i_clk) then
                s_buf_rsp <= s_win_rd_valid and s_use_buf and not i_rst;
            end if;
        end process;
        s_rd_ready <= i_rd_cmd_ready when s_win_ddr = '1' else '1';
        s_rsp_valid <= s_word_valid when s_win_ddr = '1' else s_buf_rsp;
        s_rsp_word <= s_word when s_win_ddr = '1' else s_buf_word;
        s_x_rd <= '0';
        s_x_addr <= (others => '0');
        s_out_we <= '0';
    end generate gen_core_v4;
    s_win_ddr <= '1' when G_WIN and s_use_buf = '0' else '0';
    s_bad <= '1' when G_WIN and (s_cfg_q.fy * s_cfg_q.fx > TAPS or (s_cfg_q.in_lanes /= 1 and s_cfg_q.in_lanes /= LANES)
                                 or s_cfg_q.in_base(C_OFF_W-1 downto 0) /= 0
                                 or (G_ARRAY and (s_cfg_q.out_lanes /= LANES or s_cfg_q.out_base(5 downto 0) /= 0
                                                  or s_cfg_q.b_base(1 downto 0) /= 0))) else '0';
    -- v4: the weight words and the biases of the whole layer lie inside the ROMs, sums one bit wider than the operands
    s_bad_rom <= '1' when G_ARRAY and (resize(s_cfg_q.w_base, AXI_ADDR_W + 1) + resize(s_wwords, AXI_ADDR_W + 1) > G_W16_WORDS
                                       or resize(s_cfg_q.b_base(AXI_ADDR_W-1 downto 2), AXI_ADDR_W + 1) + s_cfg_q.k > G_B_WORDS) else '0';

    -- w and bias: the ROM samples the core's addresses at every ce edge and holds its output otherwise (BRAM contract)
    gen_rom_v2 : if not G_ARRAY generate
        u_rom : entity work.weight_rom
            generic map (G_W_INIT => G_W_INIT, G_B_INIT => G_B_INIT, G_W_BYTES => G_W_BYTES, G_B_WORDS => G_B_WORDS)
            port map (
                i_clk => i_clk, i_en => s_ce, i_w_addr => s_w_addr, i_b_addr => s_b_addr,
                o_w_data => s_w_data, o_w9_data => s_w9_data, o_b_data => s_b_data
            );
    end generate gen_rom_v2;

    s_empty <= '1' when layer_empty(i_cfg) else '0';
    s_go <= i_start and not s_busy and not s_empty;

    -- Author: Olimjon Mirzayusupov (input buffer): without G_XBUF the core starts with i_start and sees i_cfg as before
    gen_direct : if not G_XBUF generate
        s_core_cfg <= i_cfg;
        s_core_start <= s_go;
    end generate gen_direct;

    -- with G_XBUF the core starts after the sizing (X_GO); from the buffer its input base is 0
    gen_xbuf : if G_XBUF generate
        process(s_cfg_q, s_use_buf)
            variable v : layer_cfg_t;
        begin
            v := s_cfg_q;
            if s_use_buf = '1' then
                v.in_base := (others => '0');
            end if;
            s_core_cfg <= v;
        end process;
        s_core_start <= '1' when s_xstate = X_GO else '0';

        -- beat packer: the first beat of a word is kept, the last one completes it in the same clock
        gen_no_pack : if C_PACK = 1 generate
            s_word_valid <= i_rd_rsp_valid;
            s_word <= i_rd_rsp_data;
        end generate gen_no_pack;
        gen_pack : if C_PACK = 2 generate
            signal s_first : std_logic_vector(AXI_DATA_W-1 downto 0) := (others => '0');
        begin
            process(i_clk)
            begin
                if rising_edge(i_clk) then
                    if i_rd_rsp_valid = '1' then
                        s_first <= i_rd_rsp_data;
                        s_pack_cnt <= 1 - s_pack_cnt;
                    end if;
                    if i_rst = '1' then
                        s_pack_cnt <= 0;
                    end if;
                end if;
            end process;
            s_word_valid <= '1' when i_rd_rsp_valid = '1' and s_pack_cnt = 1 else '0';
            s_word <= i_rd_rsp_data & s_first;
        end generate gen_pack;

        -- the fill writes the words in order; conv_core_v1 reads with the same ce as the ROM
        s_buf_we <= '1' when s_use_buf = '1' and s_xstate = X_RUN and s_word_valid = '1' else '0';
        u_xbuf : entity work.input_buf
            generic map (G_BYTES => G_XBUF_BYTES, G_DATA_W => C_BUF_W)
            port map (
                i_clk => i_clk, i_wr_en => s_buf_we, i_wr_idx => s_wr_idx, i_wr_data => s_word,
                i_rd_en => s_buf_rd_en, i_rd_addr => s_buf_rd_addr, o_rd_data => s_buf_x, o_rd_word => s_buf_word
            );
    end generate gen_xbuf;

    s_x_core <= s_buf_x when s_use_buf = '1' else s_x_data;

    -- with G_WIN a term uses fy * fx weights from s_w_addr on
    s_w_top <= resize(s_w_addr, AXI_ADDR_W + 1) + (s_cfg_q.fy * s_cfg_q.fx - 1) when G_WIN else resize(s_w_addr, AXI_ADDR_W + 1);

    -- Up to 2 results are in flight (one strobe now, one from this ce), so 3 free places are kept in reserve
    -- Author: Roman Riazanov (16 lanes): v4 gets the same reserve from pixel_writer, in pixels
    s_fifo_ok <= s_px_room when G_ARRAY else '1' when s_f_cnt <= G_FIFO_DEPTH - 3 else '0';
    s_wr_idle <= s_px_idle when G_ARRAY else '1' when s_f_cnt = 0 and s_open = 0 else '0';

    -- the core only moves when the data of its term is here (R_GO), when the term needs no read (padding) or while it
    -- has no term (idle, flush)
    -- from the buffer (s_use_buf) it moves every clock once the fill is done
    -- conv_core_v3 waits for its windows itself
    s_ce <= s_fifo_ok when G_WIN else
            s_fifo_ok and s_fill_done when s_use_buf = '1' else
            s_fifo_ok when (s_rstate = R_IDLE and (s_term_valid = '0' or s_x_rd = '0')) or s_rstate = R_GO else '0';

    -- read commands: the fill (whole input, up to 256 beats each), or x per term, or with G_WIN the words of the windows
    s_fill_n <= s_req_left when s_req_left < C_MAX_CMD else to_unsigned(C_MAX_CMD, 32);
    o_rd_cmd_valid <= s_win_rd_valid when s_win_ddr = '1' else
                      '1' when (s_use_buf = '1' and s_xstate = X_RUN and s_req_left /= 0) or s_rstate = R_X_CMD else '0';
    o_rd_cmd_addr <= s_cfg_q.in_base + s_win_addr when s_win_ddr = '1' else
                     s_req_addr when s_use_buf = '1' else align(s_x_addr_q);
    o_rd_cmd_len <= to_unsigned(C_PACK - 1, 8) when s_win_ddr = '1' else
                    resize(s_fill_n - 1, 8) when s_use_buf = '1' else (others => '0');
    o_rd_rsp_ready <= '1' when G_WIN or s_use_buf = '1' or s_rstate = R_X_RSP else '0';

    -- Author: Roman Riazanov (16 lanes): v4 has pixel_writer here
    gen_wr_single : if not G_ARRAY generate
    -- write command and data, the int32 goes to its lane of the beat
        o_wr_cmd_valid <= '1' when s_wstate = W_SEND and s_aw_sent = '0' else '0';
        o_wr_cmd_addr <= align(s_wr_addr);
        o_wr_cmd_len <= (others => '0');
        o_wr_data_valid <= '1' when s_wstate = W_SEND and s_w_sent = '0' else '0';
        o_wr_last <= '1';

        process(s_wr_addr, s_wr_data)
            variable v_lane : natural;
            variable v_data : std_logic_vector(AXI_DATA_W-1 downto 0);
            variable v_strb : std_logic_vector(C_BEAT_BYTES-1 downto 0);
        begin
            v_lane := to_integer(s_wr_addr(C_OFF_W-1 downto 2));
            v_data := (others => '0');
            v_strb := (others => '0');
            -- constant slice bounds, a variable bounded slice stops GHDL synthesis
            for i in 0 to C_BEAT_BYTES / 4 - 1 loop
                if i = v_lane then
                    v_data(32 * i + 31 downto 32 * i) := std_logic_vector(s_wr_data);
                    v_strb(4 * i + 3 downto 4 * i) := "1111";
                end if;
            end loop;
            o_wr_data <= v_data;
            o_wr_strb <= v_strb;
        end process;
    end generate gen_wr_single;

    process(i_clk)
        variable v_push, v_pop, v_aw_hs, v_w_hs : boolean;
    begin
        if rising_edge(i_clk) then
            o_done <= '0';
            o_error <= '0';

            -- read side
            case s_rstate is
                when R_IDLE =>
                    -- a term without an input read (padding) is taken by s_ce above, no state change
                    -- from the buffer no term needs a read
                    if s_term_valid = '1' and s_x_rd = '1' and s_use_buf = '0' then
                        s_x_addr_q <= s_x_addr;
                        s_rstate <= R_X_CMD;
                    end if;
                when R_X_CMD =>
                    if i_rd_cmd_ready = '1' then
                        s_rstate <= R_X_RSP;
                    end if;
                when R_X_RSP =>
                    if i_rd_rsp_valid = '1' then
                        s_x_f <= pick_i8(i_rd_rsp_data, s_x_addr_q);
                        if i_rd_rsp_error = '1' then
                            s_err <= '1';
                        end if;
                        s_rstate <= R_GO;
                    end if;
                when R_GO =>
                    -- the core samples its data at this edge
                    if s_ce = '1' then
                        s_x_data <= s_x_f;
                        s_rstate <= R_IDLE;
                    end if;
            end case;

            -- Author: Olimjon Mirzayusupov (input buffer): sizing, core start and fill, only with G_XBUF
            if G_XBUF then
                case s_xstate is
                    when X_IDLE =>
                        if s_go = '1' then
                            s_cfg_q <= i_cfg;
                            s_use_buf <= '0';
                            s_xstate <= X_HW;
                        end if;
                    when X_HW =>
                        s_hw <= to_unsigned(s_cfg_q.h, 16) * to_unsigned(s_cfg_q.w, 16);
                        -- Author: Roman Riazanov (16 lanes): weight words of the layer, checked in the next state
                        s_wwords <= to_unsigned((s_cfg_q.k + LANES - 1) / LANES, 16) * to_unsigned(s_cfg_q.c, 16);
                        s_xstate <= X_HWL;
                        if s_bad = '1' then
                            -- Author: Olimjon Mirzayusupov (3x3 window): nothing starts, the layer ends as if the core were done
                            s_err <= '1';
                            s_core_done_seen <= '1';
                            s_xstate <= X_RUN;
                        end if;
                    when X_HWL =>
                        s_hwl <= resize(s_hw * to_unsigned(s_cfg_q.in_lanes, 5), 40);
                        s_bytes <= (others => '0');
                        s_rem <= s_cfg_q.c;
                        s_xstate <= X_SUM;
                        if s_bad_rom = '1' then
                            -- Author: Roman Riazanov (16 lanes): as in X_HW, nothing starts, the layer ends with the error flag
                            s_err <= '1';
                            s_core_done_seen <= '1';
                            s_xstate <= X_RUN;
                        end if;
                    when X_SUM =>
                        -- one channel block per clock, no division; stops early once the size is too big
                        if s_rem > 0 and s_bytes <= G_XBUF_BYTES then
                            s_bytes <= s_bytes + s_hwl;
                            if s_rem > s_cfg_q.in_lanes then
                                s_rem <= s_rem - s_cfg_q.in_lanes;
                            else
                                s_rem <= 0;
                            end if;
                        else
                            if s_bytes <= G_XBUF_BYTES and s_cfg_q.in_base(C_OFF_W-1 downto 0) = 0 then
                                s_use_buf <= '1';
                            end if;
                            s_xstate <= X_GO;
                        end if;
                    when X_GO =>
                        -- the core latches s_core_cfg at this edge; the fill asks for whole words of input_buf
                        s_req_addr <= s_cfg_q.in_base;
                        s_req_left <= (others => '0');
                        s_rsp_left <= (others => '0');
                        s_wr_idx <= (others => '0');
                        s_fill_done <= '1';
                        if s_use_buf = '1' and s_bytes /= 0 then
                            s_req_left <= resize(shift_right(s_bytes + (C_BUF_W / 8 - 1), C_WORD_OFF_W) * C_PACK, 32);
                            s_rsp_left <= resize(shift_right(s_bytes + (C_BUF_W / 8 - 1), C_WORD_OFF_W) * C_PACK, 32);
                            s_fill_done <= '0';
                        end if;
                        s_xstate <= X_RUN;
                    when X_RUN =>
                        -- the core waits with ce = 0 until the last beat is in the buffer
                        if s_use_buf = '1' and s_req_left /= 0 and i_rd_cmd_ready = '1' then
                            s_req_addr <= s_req_addr + shift_left(s_fill_n, C_OFF_W);
                            s_req_left <= s_req_left - s_fill_n;
                        end if;
                        if s_use_buf = '1' and i_rd_rsp_valid = '1' then
                            assert s_rsp_left /= 0 report "conv_engine_v2: read response without a fill command" severity failure;
                            if s_word_valid = '1' then
                                s_wr_idx <= s_wr_idx + 1;
                            end if;
                            s_rsp_left <= s_rsp_left - 1;
                            if s_rsp_left = 1 then
                                s_fill_done <= '1';
                            end if;
                        end if;
                        if (s_use_buf = '1' or G_WIN) and i_rd_rsp_valid = '1' and i_rd_rsp_error = '1' then
                            s_err <= '1';
                        end if;
                end case;
            end if;

            -- write side: results of the core into the fifo, from there to the master, without waiting for the responses
            if not G_ARRAY then
                v_push := s_out_we = '1';
                v_pop := false;
                v_aw_hs := i_wr_cmd_ready = '1' and s_aw_sent = '0';
                v_w_hs := i_wr_data_ready = '1' and s_w_sent = '0';
                case s_wstate is
                    when W_IDLE =>
                        if s_f_cnt > 0 and s_open < C_MAX_OPEN then
                            s_wr_addr <= s_f_addr(s_f_rp);
                            s_wr_data <= s_f_data(s_f_rp);
                            v_pop := true;
                            s_aw_sent <= '0';
                            s_w_sent <= '0';
                            s_wstate <= W_SEND;
                        end if;
                    when W_SEND =>
                        if v_aw_hs then
                            s_aw_sent <= '1';
                        end if;
                        if v_w_hs then
                            s_w_sent <= '1';
                        end if;
                        if (s_aw_sent = '1' or v_aw_hs) and (s_w_sent = '1' or v_w_hs) then
                            s_wstate <= W_IDLE;
                        end if;
                end case;
                if i_wr_done = '1' then
                    assert s_open > 0 report "conv_engine_v2: write response without a write" severity failure;
                end if;
                if v_pop and i_wr_done = '0' then
                    s_open <= s_open + 1;
                elsif not v_pop and i_wr_done = '1' then
                    s_open <= s_open - 1;
                end if;

                assert not (v_push and s_f_cnt = G_FIFO_DEPTH and not v_pop) report "result fifo overflow" severity failure;
                if v_push then
                    s_f_addr(s_f_wp) <= s_out_addr;
                    s_f_data(s_f_wp) <= s_out_data;
                    s_f_wp <= (s_f_wp + 1) mod G_FIFO_DEPTH;
                end if;
                if v_pop then
                    s_f_rp <= (s_f_rp + 1) mod G_FIFO_DEPTH;
                end if;
                if v_push and not v_pop then
                    s_f_cnt <= s_f_cnt + 1;
                elsif v_pop and not v_push then
                    s_f_cnt <= s_f_cnt - 1;
                end if;
            end if;
            if i_wr_done = '1' and i_wr_error = '1' then
                s_err <= '1';
            end if;

            -- ROM offsets outside the image (or a misaligned bias offset) at a term the core takes, the ROM reads 0 there
            if s_ce = '1' and s_term_valid = '1' and not G_ARRAY then
                if s_w_top >= G_W_BYTES
                   or (s_b_rd = '1' and (s_b_addr(1 downto 0) /= "00" or s_b_addr >= 4 * G_B_WORDS)) then
                    s_err <= '1';
                end if;
            end if;

            -- control: busy from start until the core is done and every result is written
            if s_busy = '0' then
                if i_start = '1' then
                    s_busy <= '1';
                    s_cycles <= (others => '0');
                    s_core_done_seen <= '0';
                    s_err <= '0';
                    -- Author: Olimjon Mirzayusupov: an empty layer ends at once, as if the core were done
                    if s_empty = '1' then
                        s_core_done_seen <= '1';
                        s_err <= '1';
                    end if;
                end if;
            else
                s_cycles <= s_cycles + 1;
                if s_core_done = '1' then
                    s_core_done_seen <= '1';
                end if;
                if s_core_done_seen = '1' and s_wr_idle = '1' then
                    s_busy <= '0';
                    s_core_done_seen <= '0';
                    o_done <= '1';
                    o_error <= s_err;
                    s_xstate <= X_IDLE; -- Author: Olimjon Mirzayusupov (input buffer), ready for the next start
                end if;
            end if;

            if i_rst = '1' then
                s_rstate <= R_IDLE;
                s_wstate <= W_IDLE;
                s_open <= 0;
                s_f_wp <= 0;
                s_f_rp <= 0;
                s_f_cnt <= 0;
                s_aw_sent <= '0';
                s_w_sent <= '0';
                s_busy <= '0';
                s_core_done_seen <= '0';
                s_err <= '0';
                o_done <= '0';
                o_error <= '0';
                s_xstate <= X_IDLE;
                s_use_buf <= '0';
                s_fill_done <= '0';
                s_req_left <= (others => '0');
                s_rsp_left <= (others => '0');
            end if;
        end if;
    end process;

    o_busy <= s_busy;
    o_cycles <= s_cycles;
end architecture rtl;
