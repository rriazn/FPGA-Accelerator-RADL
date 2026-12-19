-- Author: Roman Riazanov
-- self-checking unit testbench for pixel_writer (task 4.3, docs/plans/lane-unroll.md KP4), with the real axi_master_wr
-- and axi_mem_model, wired as in tb_conv_engine_axi
-- a pusher sends 300 pixels at distinct random 64 B aligned addresses of one 256 KB region, which was pre-filled with 0xA5
-- bytes; the masks are random (bit 0 always set), all ones, or only bit 0. It pushes in back-to-back clocks while o_room
-- is 1 and at most 2 more after it drops, as the core can; every third pixel it pushes whenever it is allowed
-- checks: after o_idle, written lanes hold their int32 and masked lanes still 0xA5; every AW is the pixel's address with
-- len = beats - 1, size full, INCR; every W beat has the right data, strobes and wlast; AW, W and B counts; o_idle comes
-- only after the B of every pushed pixel; o_room dropped at least once; no o_error; no model violation
-- with an ideal memory (G_READY_PCT=100, G_WR_LAT_MAX=0) the 300 pixels take at most beats + 40 clocks
-- the FIFO overflow assert of pixel_writer stops the run
-- run from vhdl/ (GHDL, VHDL-2008), the board of camus_pkg sets the data width (4 beats at 128 bit, 8 at 64 bit):
-- ghdl -a --std=08 --workdir=<dir> src/camus_pkg.vhd src/axi_pkg.vhd src/interface/sync_fifo.vhd src/interface/axi_skid.vhd \
-- src/interface/axi_master_wr.vhd src/compute-engine/pixel_writer.vhd tests/models/axi_mem_model_pkg.vhd \
-- tests/models/axi_mem_model_shared.vhd tests/models/axi_mem_model.vhd tests/unit/compute-engine/tb_pixel_writer.vhd
-- ghdl -r --std=08 --workdir=<dir> tb_pixel_writer -gG_READY_PCT=50 -gG_WR_LAT_MAX=40 -gG_DEPTH=4 -gG_SEED=2
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

use work.camus_pkg.all;
use work.axi_pkg.all;
use work.axi_mem_model_pkg.all;
use work.axi_mem_model_shared.all;

entity tb_pixel_writer is
    generic (
        G_READY_PCT : natural := 70; -- chance per clock that AW and W ready of the memory are high
        G_WR_LAT_MAX : natural := 3; -- extra clocks from the last W beat to B, 0..max
        G_DEPTH : positive := 8; -- pixels in the FIFO of the DUT
        G_SEED : positive := 1
    );
end entity tb_pixel_writer;

architecture sim of tb_pixel_writer is
    constant C_N : positive := 300; -- pixels
    constant C_BEATS : positive := LANES * ACC_W / AXI_DATA_W;
    constant C_PER_BEAT : positive := AXI_DATA_W / ACC_W; -- lanes in one beat
    constant C_ID_W : positive := 2;
    constant C_PERIOD : time := 5 ns;
    constant C_BASE : natural := 16#10000000#;
    constant C_SLOTS : positive := 4096; -- pixels of the 256 KB region
    constant C_FILL : std_logic_vector(31 downto 0) := x"A5A5A5A5";

    function mix(x : unsigned(31 downto 0)) return unsigned is
        variable v : unsigned(63 downto 0);
        variable r : unsigned(31 downto 0);
    begin
        v := x * unsigned'(x"9E3779B1");
        r := v(47 downto 16) xor v(31 downto 0);
        r := r xor shift_right(r, 15);
        return r;
    end function mix;

    function hash(a, b, c : natural) return natural is
        variable v : unsigned(31 downto 0);
    begin
        v := mix(to_unsigned(a, 32) xor x"5BD1E995");
        v := mix(v xor to_unsigned(b, 32));
        v := mix(v xor to_unsigned(c, 32));
        v := mix(v xor to_unsigned(G_SEED, 32));
        return to_integer(v(30 downto 0));
    end function hash;

    -- slot of pixel k: k * odd + offset mod 4096 is a bijection, so the 300 addresses are distinct
    function pix_addr(k : natural) return unsigned is
        constant C_MUL : natural := 2 * (hash(0, 1, 2) mod 2048) + 1;
        constant C_OFF : natural := hash(0, 3, 4) mod C_SLOTS;
    begin
        return to_unsigned(C_BASE + 64 * ((k * C_MUL + C_OFF) mod C_SLOTS), AXI_ADDR_W);
    end function pix_addr;

    function pix_mask(k : natural) return std_logic_vector is
        variable v : std_logic_vector(LANES - 1 downto 0);
    begin
        case k mod 5 is
            when 0 => v := (others => '1');
            when 1 => v := (0 => '1', others => '0');
            when others => v := std_logic_vector(to_unsigned(hash(k, 9, 0) mod 65536, LANES));
        end case;
        v(0) := '1';
        return v;
    end function pix_mask;

    function pix_lane(k, l : natural) return std_logic_vector is
    begin
        return std_logic_vector(to_unsigned(hash(k, l, 100), 31)) & std_logic_vector(to_unsigned(k mod 2, 1));
    end function pix_lane;

    function pix_data(k : natural) return std_logic_vector is
        variable v : std_logic_vector(LANES * ACC_W - 1 downto 0);
    begin
        for l in 0 to LANES - 1 loop
            v(ACC_W * l + ACC_W - 1 downto ACC_W * l) := pix_lane(k, l);
        end loop;
        return v;
    end function pix_data;

    signal s_clk : std_logic := '0';
    signal s_rst : std_logic := '1';
    signal s_finished : boolean := false;

    -- pixels
    signal s_px_we : std_logic := '0';
    signal s_px_addr : unsigned(AXI_ADDR_W - 1 downto 0) := (others => '0');
    signal s_px_data : std_logic_vector(LANES * ACC_W - 1 downto 0) := (others => '0');
    signal s_px_mask : std_logic_vector(LANES - 1 downto 0) := (others => '0');
    signal s_room, s_idle : std_logic;
    signal s_pushed : natural := 0; -- pixels driven by the pusher

    -- requester side of the master
    signal s_cmd_valid, s_cmd_ready : std_logic;
    signal s_cmd_addr : unsigned(AXI_ADDR_W - 1 downto 0);
    signal s_cmd_len : unsigned(7 downto 0);
    signal s_wd_valid, s_wd_ready, s_wd_last : std_logic;
    signal s_wd_data : std_logic_vector(AXI_DATA_W - 1 downto 0);
    signal s_wd_strb : std_logic_vector(AXI_DATA_W / 8 - 1 downto 0);
    signal s_done, s_error : std_logic;

    -- AXI
    signal s_awid : std_logic_vector(C_ID_W - 1 downto 0);
    signal s_awaddr : std_logic_vector(31 downto 0);
    signal s_awlen : std_logic_vector(7 downto 0);
    signal s_awsize : std_logic_vector(2 downto 0);
    signal s_awburst : std_logic_vector(1 downto 0);
    signal s_awlock : std_logic;
    signal s_awcache : std_logic_vector(3 downto 0);
    signal s_awprot : std_logic_vector(2 downto 0);
    signal s_awqos : std_logic_vector(3 downto 0);
    signal s_awvalid, s_awready : std_logic;
    signal s_wdata : std_logic_vector(AXI_DATA_W - 1 downto 0);
    signal s_wstrb : std_logic_vector(AXI_DATA_W / 8 - 1 downto 0);
    signal s_wlast, s_wvalid, s_wready : std_logic;
    signal s_bid : std_logic_vector(C_ID_W - 1 downto 0);
    signal s_bresp : std_logic_vector(1 downto 0);
    signal s_bvalid, s_bready : std_logic;

    -- bus monitor results
    signal s_aw_total, s_w_total, s_b_total, s_room_drops, s_errors_seen : natural := 0;
begin
    s_clk <= not s_clk after C_PERIOD / 2 when not s_finished;

    u_dut : entity work.pixel_writer
        generic map (
            G_DEPTH => G_DEPTH
        )
        port map (
            i_clk => s_clk,
            i_rst => s_rst,
            i_px_we => s_px_we,
            i_px_addr => s_px_addr,
            i_px_data => s_px_data,
            i_px_mask => s_px_mask,
            o_room => s_room,
            o_idle => s_idle,
            o_cmd_valid => s_cmd_valid,
            i_cmd_ready => s_cmd_ready,
            o_cmd_addr => s_cmd_addr,
            o_cmd_len => s_cmd_len,
            o_wdata_valid => s_wd_valid,
            i_wdata_ready => s_wd_ready,
            o_wdata => s_wd_data,
            o_wstrb => s_wd_strb,
            o_wlast => s_wd_last,
            i_wr_done => s_done
        );

    u_master : entity work.axi_master_wr
        generic map (
            G_ID_W => C_ID_W
        )
        port map (
            i_clk => s_clk,
            i_rst => s_rst,
            i_cmd_valid => s_cmd_valid,
            o_cmd_ready => s_cmd_ready,
            i_cmd_addr => s_cmd_addr,
            i_cmd_len => s_cmd_len,
            i_wdata_valid => s_wd_valid,
            o_wdata_ready => s_wd_ready,
            i_wdata => s_wd_data,
            i_wstrb => s_wd_strb,
            i_wlast => s_wd_last,
            o_done => s_done,
            o_error => s_error,
            m_axi_awid => s_awid,
            m_axi_awaddr => s_awaddr,
            m_axi_awlen => s_awlen,
            m_axi_awsize => s_awsize,
            m_axi_awburst => s_awburst,
            m_axi_awlock => s_awlock,
            m_axi_awcache => s_awcache,
            m_axi_awprot => s_awprot,
            m_axi_awqos => s_awqos,
            m_axi_awvalid => s_awvalid,
            m_axi_awready => s_awready,
            m_axi_wdata => s_wdata,
            m_axi_wstrb => s_wstrb,
            m_axi_wlast => s_wlast,
            m_axi_wvalid => s_wvalid,
            m_axi_wready => s_wready,
            m_axi_bid => s_bid,
            m_axi_bresp => s_bresp,
            m_axi_bvalid => s_bvalid,
            m_axi_bready => s_bready
        );

    u_mem : entity work.axi_mem_model
        generic map (
            G_ID_W => C_ID_W,
            G_READY_PCT => G_READY_PCT,
            G_RD_LAT_MAX => 0,
            G_WR_LAT_MAX => G_WR_LAT_MAX,
            G_FAIL_ON_VIOLATION => true,
            G_SEED => G_SEED
        )
        port map (
            i_clk => s_clk,
            i_rst => s_rst,
            i_err_en => false,
            s_axi_arid => (others => '0'),
            s_axi_araddr => (others => '0'),
            s_axi_arlen => (others => '0'),
            s_axi_arsize => (others => '0'),
            s_axi_arburst => (others => '0'),
            s_axi_arvalid => '0',
            s_axi_arready => open,
            s_axi_rid => open,
            s_axi_rdata => open,
            s_axi_rresp => open,
            s_axi_rlast => open,
            s_axi_rvalid => open,
            s_axi_rready => '0',
            s_axi_awid => s_awid,
            s_axi_awaddr => s_awaddr,
            s_axi_awlen => s_awlen,
            s_axi_awsize => s_awsize,
            s_axi_awburst => s_awburst,
            s_axi_awlock => s_awlock,
            s_axi_awcache => s_awcache,
            s_axi_awprot => s_awprot,
            s_axi_awqos => s_awqos,
            s_axi_awvalid => s_awvalid,
            s_axi_awready => s_awready,
            s_axi_wdata => s_wdata,
            s_axi_wstrb => s_wstrb,
            s_axi_wlast => s_wlast,
            s_axi_wvalid => s_wvalid,
            s_axi_wready => s_wready,
            s_axi_bid => s_bid,
            s_axi_bresp => s_bresp,
            s_axi_bvalid => s_bvalid,
            s_axi_bready => s_bready
        );

    -- pusher: drives at the falling edge from the o_room of that clock, the DUT samples it at the next rising edge
    p_push : process
        variable v_seed1 : positive := G_SEED;
        variable v_seed2 : positive := 303;
        variable v_r : real;
        variable v_k : natural := 0;
        variable v_budget : natural := 2; -- pushes still allowed while o_room is 0
        variable v_go : boolean;
    begin
        wait until s_rst = '0';
        while v_k < C_N loop
            wait until falling_edge(s_clk);
            s_px_we <= '0';
            if s_room = '1' then
                v_budget := 2;
                v_go := true;
            else
                v_go := v_budget > 0;
            end if;
            uniform(v_seed1, v_seed2, v_r);
            if v_go and (v_k mod 3 = 0 or v_r < 0.5) then
                s_px_we <= '1';
                s_px_addr <= pix_addr(v_k);
                s_px_data <= pix_data(v_k);
                s_px_mask <= pix_mask(v_k);
                if s_room = '0' then
                    v_budget := v_budget - 1;
                end if;
                v_k := v_k + 1;
                s_pushed <= v_k;
            end if;
        end loop;
        wait until falling_edge(s_clk);
        s_px_we <= '0';
        wait;
    end process p_push;

    -- bus monitor: AW, W and B against the reference of the pixel in order; o_idle only after the last B
    p_bus : process(s_clk)
        variable v_aw, v_wk, v_wb, v_b, v_pushed : natural := 0;
        variable v_prev_room : std_logic := '1';
        variable v_drops : natural := 0;
        variable v_exp_strb : std_logic_vector(AXI_DATA_W / 8 - 1 downto 0);
        variable v_mask : std_logic_vector(LANES - 1 downto 0);
        variable v_data : std_logic_vector(LANES * ACC_W - 1 downto 0);
        variable v_lane : natural;
    begin
        if rising_edge(s_clk) and s_rst = '0' then
            -- o_idle needs the B of every pixel pushed before this edge
            if s_idle = '1' then
                assert v_b = v_pushed
                    report "o_idle after " & integer'image(v_b) & " B responses, " & integer'image(v_pushed) & " pixels pushed"
                    severity failure;
            end if;
            if s_room = '0' and v_prev_room = '1' then
                v_drops := v_drops + 1;
            end if;
            v_prev_room := s_room;
            if s_px_we = '1' then
                v_pushed := v_pushed + 1;
            end if;

            if s_error = '1' then
                s_errors_seen <= s_errors_seen + 1;
            end if;

            if s_awvalid = '1' and s_awready = '1' then
                assert v_aw < C_N report "AW burst after the last pixel" severity failure;
                assert unsigned(s_awaddr) = pix_addr(v_aw)
                    report "AW address " & to_hstring(s_awaddr) & ", expected " & to_hstring(pix_addr(v_aw)) & " (pixel "
                           & integer'image(v_aw) & ")" severity failure;
                assert to_integer(unsigned(s_awlen)) + 1 = C_BEATS
                    report "AW length " & integer'image(to_integer(unsigned(s_awlen)) + 1) & ", expected "
                           & integer'image(C_BEATS) & " (pixel " & integer'image(v_aw) & ")" severity failure;
                assert unsigned(s_awid) = 0 and s_awsize = axi_size(AXI_DATA_W) and s_awburst = AXI_BURST_INCR
                    report "AW id, size or burst type" severity failure;
                v_aw := v_aw + 1;
            end if;

            if s_wvalid = '1' and s_wready = '1' then
                assert v_wk < C_N report "W beat after the last pixel" severity failure;
                v_mask := pix_mask(v_wk);
                v_data := pix_data(v_wk);
                for i in 0 to C_PER_BEAT - 1 loop
                    v_lane := v_wb * C_PER_BEAT + i;
                    v_exp_strb(4 * i + 3 downto 4 * i) := (others => v_mask(v_lane));
                    if v_mask(v_lane) = '1' then
                        assert s_wdata(ACC_W * i + ACC_W - 1 downto ACC_W * i) = v_data(ACC_W * v_lane + ACC_W - 1 downto ACC_W * v_lane)
                            report "W data of lane " & integer'image(v_lane) & " of pixel " & integer'image(v_wk) severity failure;
                    end if;
                end loop;
                assert s_wstrb = v_exp_strb
                    report "W strobes " & to_hstring(s_wstrb) & ", expected " & to_hstring(v_exp_strb) & " (pixel "
                           & integer'image(v_wk) & " beat " & integer'image(v_wb) & ")" severity failure;
                assert (s_wlast = '1') = (v_wb = C_BEATS - 1)
                    report "WLAST " & std_logic'image(s_wlast) & " on beat " & integer'image(v_wb) & " of pixel " & integer'image(v_wk)
                    severity failure;
                if v_wb = C_BEATS - 1 then
                    v_wb := 0;
                    v_wk := v_wk + 1;
                else
                    v_wb := v_wb + 1;
                end if;
            end if;

            if s_bvalid = '1' and s_bready = '1' then
                v_b := v_b + 1;
            end if;

            s_aw_total <= v_aw;
            s_w_total <= v_wk * C_BEATS + v_wb;
            s_b_total <= v_b;
            s_room_drops <= v_drops;
        end if;
    end process p_bus;

    p_check : process
        variable v_errors : natural := 0;
        variable v_a : unsigned(AXI_ADDR_W - 1 downto 0);
        variable v_got : std_logic_vector(31 downto 0);
        variable v_mask : std_logic_vector(LANES - 1 downto 0);
        variable v_exp : std_logic_vector(31 downto 0);
        variable v_clocks : natural := 0;
        variable v_masked : natural := 0;
        variable v_fill : std_logic_vector(8 * 64 - 1 downto 0);

        procedure check(cond : boolean; msg : string) is
        begin
            if not cond then
                v_errors := v_errors + 1;
                if v_errors <= 10 then
                    report "ERROR: " & msg & " at " & time'image(now) severity error;
                end if;
            end if;
        end procedure check;
    begin
        s_rst <= '1';
        -- the output region of every pixel holds 0xA5 bytes
        for i in 0 to 15 loop
            v_fill(32 * i + 31 downto 32 * i) := C_FILL;
        end loop;
        for k in 0 to C_N - 1 loop
            mem_write(pix_addr(k), v_fill);
        end loop;
        for i in 1 to 4 loop
            wait until rising_edge(s_clk);
        end loop;
        wait until falling_edge(s_clk);
        s_rst <= '0';

        -- all pixels pushed, then the DUT idle
        while s_pushed < C_N loop
            wait until rising_edge(s_clk);
            v_clocks := v_clocks + 1;
            if v_clocks > 200000 then
                report "FAIL: the pusher did not finish (timeout)" severity failure;
            end if;
        end loop;
        wait until rising_edge(s_clk);
        loop
            wait until rising_edge(s_clk);
            exit when s_idle = '1';
            v_clocks := v_clocks + 1;
            if v_clocks > 400000 then
                report "FAIL: o_idle never came (timeout)" severity failure;
            end if;
        end loop;
        for i in 1 to 20 loop
            wait until rising_edge(s_clk);
        end loop;

        -- memory: written lanes hold their int32, masked lanes keep 0xA5
        for k in 0 to C_N - 1 loop
            v_mask := pix_mask(k);
            for l in 0 to LANES - 1 loop
                v_a := pix_addr(k) + to_unsigned(4 * l, AXI_ADDR_W);
                mem_read(v_a, v_got);
                if v_mask(l) = '1' then
                    v_exp := pix_lane(k, l);
                else
                    v_exp := C_FILL;
                    v_masked := v_masked + 1;
                end if;
                check(v_got = v_exp, "pixel " & integer'image(k) & " lane " & integer'image(l) & " is " & to_hstring(v_got)
                      & ", expected " & to_hstring(v_exp));
            end loop;
        end loop;

        check(s_aw_total = C_N, "AW count " & integer'image(s_aw_total) & ", expected " & integer'image(C_N));
        check(s_w_total = C_N * C_BEATS, "W beats " & integer'image(s_w_total) & ", expected " & integer'image(C_N * C_BEATS));
        check(s_b_total = C_N, "B count " & integer'image(s_b_total) & ", expected " & integer'image(C_N));
        check(axi_stats.get(ST_B) = C_N, "B responses of the model do not match the pixels");
        check(axi_stats.get(ST_VIOLATION) = 0, "model violations");
        check(s_errors_seen = 0, "o_error from the master");
        check(s_room_drops > 0, "o_room never dropped, the FIFO was not exercised");
        check(v_masked > 0, "no masked lane in the test");
        -- an ideal memory and a pusher that never waits: one beat per clock, no bubble between pixels
        if G_READY_PCT = 100 and G_WR_LAT_MAX = 0 then
            check(v_clocks <= C_N * C_BEATS + 40, integer'image(v_clocks) & " clocks for " & integer'image(C_N * C_BEATS) & " beats");
        end if;

        report "seed " & integer'image(G_SEED) & ", depth " & integer'image(G_DEPTH) & ": " & integer'image(C_N) & " pixels, "
               & integer'image(s_aw_total) & " commands, " & integer'image(s_w_total) & " beats, o_room dropped "
               & integer'image(s_room_drops) & " times, " & integer'image(v_clocks) & " clocks, masked lanes " & integer'image(v_masked) & ", "
               & integer'image(v_errors) & " check errors";
        if v_errors > 0 then
            report "FAIL" severity failure;
        else
            report "PASS";
        end if;
        s_finished <= true;
        wait;
    end process p_check;
end architecture sim;
