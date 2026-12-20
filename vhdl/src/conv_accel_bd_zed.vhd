-- Author: Roman Riazanov
-- conv_accel_bd_zed: conv_accel_top with literal port widths for the ZedBoard, the top of the Vivado block design
-- (module reference), the Ultra96 version is conv_accel_bd, add only one of the two to the project
-- Vivado reads the ports of a module reference without the packages, so the widths from camus_pkg (AXI_DATA_W,
-- AXI_ADDR_W) and the generics of conv_accel_top are not usable there (error IP_Flow 19-627)
-- the widths below are those of BOARD = ZEDBOARD (64 bit data, 32 bit address, 2 bit ID, 8 bit register address)
-- if the widths do not match BOARD in camus_pkg the instance below fails at elaboration, it never mismatches silently
-- the engine is v2 (weights and bias in ROM): the ROM sizes come from the generated quant_pkg (build/export/quant_pkg.vhd)
-- and w_rom.mem and b_rom.mem must be found by the synthesis tool; for the DDR version G_ENGINE => 1 and drop the others
-- Author: Roman Riazanov (16 lanes, task 4.3): the engine is v4 (VERSION 3), w16_rom.mem must be found as well; set G_ARRAY to false
-- (and drop the two G_W16 generics) for v3
library ieee;
use ieee.std_logic_1164.all;

use work.quant_pkg.all;

entity conv_accel_bd_zed is
    port (
        aclk : in std_logic;
        aresetn : in std_logic;
        -- AXI4-Lite slave, control from the ARM
        s_axi_awaddr : in std_logic_vector(7 downto 0);
        s_axi_awvalid : in std_logic;
        s_axi_awready : out std_logic;
        s_axi_wdata : in std_logic_vector(31 downto 0);
        s_axi_wstrb : in std_logic_vector(3 downto 0);
        s_axi_wvalid : in std_logic;
        s_axi_wready : out std_logic;
        s_axi_bresp : out std_logic_vector(1 downto 0);
        s_axi_bvalid : out std_logic;
        s_axi_bready : in std_logic;
        s_axi_araddr : in std_logic_vector(7 downto 0);
        s_axi_arvalid : in std_logic;
        s_axi_arready : out std_logic;
        s_axi_rdata : out std_logic_vector(31 downto 0);
        s_axi_rresp : out std_logic_vector(1 downto 0);
        s_axi_rvalid : out std_logic;
        s_axi_rready : in std_logic;
        -- AXI4 master, read address
        m_axi_arid : out std_logic_vector(1 downto 0);
        m_axi_araddr : out std_logic_vector(31 downto 0);
        m_axi_arlen : out std_logic_vector(7 downto 0);
        m_axi_arsize : out std_logic_vector(2 downto 0);
        m_axi_arburst : out std_logic_vector(1 downto 0);
        m_axi_arlock : out std_logic;
        m_axi_arcache : out std_logic_vector(3 downto 0);
        m_axi_arprot : out std_logic_vector(2 downto 0);
        m_axi_arqos : out std_logic_vector(3 downto 0);
        m_axi_arvalid : out std_logic;
        m_axi_arready : in std_logic;
        -- read data
        m_axi_rid : in std_logic_vector(1 downto 0);
        m_axi_rdata : in std_logic_vector(63 downto 0);
        m_axi_rresp : in std_logic_vector(1 downto 0);
        m_axi_rlast : in std_logic;
        m_axi_rvalid : in std_logic;
        m_axi_rready : out std_logic;
        -- write address
        m_axi_awid : out std_logic_vector(1 downto 0);
        m_axi_awaddr : out std_logic_vector(31 downto 0);
        m_axi_awlen : out std_logic_vector(7 downto 0);
        m_axi_awsize : out std_logic_vector(2 downto 0);
        m_axi_awburst : out std_logic_vector(1 downto 0);
        m_axi_awlock : out std_logic;
        m_axi_awcache : out std_logic_vector(3 downto 0);
        m_axi_awprot : out std_logic_vector(2 downto 0);
        m_axi_awqos : out std_logic_vector(3 downto 0);
        m_axi_awvalid : out std_logic;
        m_axi_awready : in std_logic;
        -- write data
        m_axi_wdata : out std_logic_vector(63 downto 0);
        m_axi_wstrb : out std_logic_vector(7 downto 0);
        m_axi_wlast : out std_logic;
        m_axi_wvalid : out std_logic;
        m_axi_wready : in std_logic;
        -- write response
        m_axi_bid : in std_logic_vector(1 downto 0);
        m_axi_bresp : in std_logic_vector(1 downto 0);
        m_axi_bvalid : in std_logic;
        m_axi_bready : out std_logic
    );
end entity conv_accel_bd_zed;

architecture rtl of conv_accel_bd_zed is
begin
    u_top : entity work.conv_accel_top
        generic map (
            G_ENGINE => 2,
            G_W_INIT => "w_rom.mem",
            G_B_INIT => "b_rom.mem",
            G_W_BYTES => W_ROM_BYTES,
            G_B_WORDS => B_ROM_WORDS,
            -- Author: Olimjon Mirzayusupov: v3 (9 MACs per clock); v2: both false, 4.1: G_XBUF true and G_WIN false
            G_XBUF => true,
            G_WIN => true,
            -- Author: Roman Riazanov (16 lanes, task 4.3): v4, 16 output lanes; v3: G_ARRAY false
            G_ARRAY => true,
            G_W16_INIT => "w16_rom.mem",
            G_W16_WORDS => W16_ROM_WORDS
        )
        port map (
            aclk => aclk, aresetn => aresetn,
            s_axi_awaddr => s_axi_awaddr, s_axi_awvalid => s_axi_awvalid, s_axi_awready => s_axi_awready,
            s_axi_wdata => s_axi_wdata, s_axi_wstrb => s_axi_wstrb, s_axi_wvalid => s_axi_wvalid,
            s_axi_wready => s_axi_wready,
            s_axi_bresp => s_axi_bresp, s_axi_bvalid => s_axi_bvalid, s_axi_bready => s_axi_bready,
            s_axi_araddr => s_axi_araddr, s_axi_arvalid => s_axi_arvalid, s_axi_arready => s_axi_arready,
            s_axi_rdata => s_axi_rdata, s_axi_rresp => s_axi_rresp, s_axi_rvalid => s_axi_rvalid,
            s_axi_rready => s_axi_rready,
            m_axi_arid => m_axi_arid, m_axi_araddr => m_axi_araddr, m_axi_arlen => m_axi_arlen,
            m_axi_arsize => m_axi_arsize, m_axi_arburst => m_axi_arburst, m_axi_arlock => m_axi_arlock,
            m_axi_arcache => m_axi_arcache, m_axi_arprot => m_axi_arprot, m_axi_arqos => m_axi_arqos,
            m_axi_arvalid => m_axi_arvalid, m_axi_arready => m_axi_arready,
            m_axi_rid => m_axi_rid, m_axi_rdata => m_axi_rdata, m_axi_rresp => m_axi_rresp, m_axi_rlast => m_axi_rlast,
            m_axi_rvalid => m_axi_rvalid, m_axi_rready => m_axi_rready,
            m_axi_awid => m_axi_awid, m_axi_awaddr => m_axi_awaddr, m_axi_awlen => m_axi_awlen,
            m_axi_awsize => m_axi_awsize, m_axi_awburst => m_axi_awburst, m_axi_awlock => m_axi_awlock,
            m_axi_awcache => m_axi_awcache, m_axi_awprot => m_axi_awprot, m_axi_awqos => m_axi_awqos,
            m_axi_awvalid => m_axi_awvalid, m_axi_awready => m_axi_awready,
            m_axi_wdata => m_axi_wdata, m_axi_wstrb => m_axi_wstrb, m_axi_wlast => m_axi_wlast,
            m_axi_wvalid => m_axi_wvalid, m_axi_wready => m_axi_wready,
            m_axi_bid => m_axi_bid, m_axi_bresp => m_axi_bresp, m_axi_bvalid => m_axi_bvalid,
            m_axi_bready => m_axi_bready
        );
end architecture rtl;
