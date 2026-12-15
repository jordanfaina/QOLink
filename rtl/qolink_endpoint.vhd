-- One QOLink endpoint as far as build step 3: timing tick, frame builder,
-- frame checker and the pin adapter, wired together.
--
--   user TX --> frame_tx --> phy_tx --> pins out  ~~~ wire ~~~>  far end
--   user RX <-- frame_rx <-- phy_rx <-- pins in   <~~ wire ~~~   far end
--
-- Pins: this entity has separate output and input pins per direction. Which
-- physical connector pins they land on ("left" or "right" build, design notes
-- §2.1) is decided by the board top level, once the Mercury 2 pins are chosen.
-- In simulation the testbench simply connects A's outputs to B's inputs.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.qolink_pkg.all;

entity qolink_endpoint is
  generic (
    CLK_HZ      : positive := 50_000_000;
    BIT_RATE    : positive := 1_000_000;
    TICK_HZ     : positive := 1_000_000;  -- 1 tick = 1 us (design notes §12)
    MAX_PAYLOAD : positive := 256
  );
  port (
    clk : in std_ulogic;
    rst : in std_ulogic;

    now_tick : out unsigned(31 downto 0);

    -- Transmit: one frame description, then its payload bytes.
    desc_valid : in  std_ulogic;
    desc_ready : out std_ulogic;
    desc_class : in  natural range 0 to 3;
    desc_more  : in  std_ulogic;
    desc_stamp : in  unsigned(31 downto 0);
    pay_byte   : in  byte_t;
    pay_valid  : in  std_ulogic;
    pay_last   : in  std_ulogic;
    pay_ready  : out std_ulogic;

    -- Receive: provisional payload bytes, then a verdict.
    rx_pay_byte  : out byte_t;
    rx_pay_valid : out std_ulogic;
    rx_frame_ok  : out std_ulogic;
    rx_frame_bad : out std_ulogic;
    rx_reason    : out discard_reason_t;
    rx_header    : out byte_t;
    rx_tx_delay  : out unsigned(23 downto 0);
    rx_pay_len   : out natural range 0 to MAX_PAYLOAD;
    rx_arrival   : out unsigned(31 downto 0);

    -- Counters.
    frames_sent   : out class_counters_t;
    frames_ok_cnt : out class_counters_t;
    bad_fcs_cnt   : out counter_t;
    too_short_cnt : out counter_t;
    too_long_cnt  : out counter_t;
    damaged_cnt   : out counter_t;
    underrun_cnt  : out counter_t;

    -- Timing pulses (used by calibration, build step 8).
    frame_start_sent : out std_ulogic;
    frame_start_rcvd : out std_ulogic;

    -- Pins.
    tx_lclk : out std_ulogic;
    tx_data : out std_ulogic;
    tx_fv   : out std_ulogic;
    rx_lclk : in  std_ulogic;
    rx_data : in  std_ulogic;
    rx_fv   : in  std_ulogic
  );
end entity;

architecture rtl of qolink_endpoint is

  constant TICK_CYCLES : positive := CLK_HZ / TICK_HZ;

  signal tick_div : natural range 0 to TICK_CYCLES - 1 := 0;
  signal tick     : unsigned(31 downto 0) := (others => '0');

  signal ph_byte  : byte_t;
  signal ph_valid, ph_last, ph_ready : std_ulogic;

  signal rx_byte  : byte_t;
  signal rx_valid, rx_last, rx_damaged, rx_start : std_ulogic;

  signal underrun : std_ulogic;
  signal urun_cnt : counter_t := (others => '0');

begin

  -- Timing unit: free-running tick counter (wraps after ~71 minutes at 1 us).
  process(clk)
  begin
    if rising_edge(clk) then
      if tick_div = TICK_CYCLES - 1 then
        tick_div <= 0;
        tick     <= tick + 1;
      else
        tick_div <= tick_div + 1;
      end if;
      if underrun = '1' then
        urun_cnt <= urun_cnt + 1;
      end if;
      if rst = '1' then
        tick_div <= 0;
        tick     <= (others => '0');
        urun_cnt <= (others => '0');
      end if;
    end if;
  end process;

  now_tick     <= tick;
  underrun_cnt <= urun_cnt;
  frame_start_rcvd <= rx_start;

  u_frame_tx : entity work.qolink_frame_tx
    generic map (MAX_PAYLOAD => MAX_PAYLOAD)
    port map (
      clk => clk, rst => rst, now_tick => tick,
      desc_valid => desc_valid, desc_ready => desc_ready,
      desc_class => desc_class, desc_more => desc_more, desc_stamp => desc_stamp,
      pay_byte => pay_byte, pay_valid => pay_valid, pay_last => pay_last,
      pay_ready => pay_ready,
      out_byte => ph_byte, out_valid => ph_valid, out_last => ph_last,
      out_ready => ph_ready,
      frames_sent => frames_sent
    );

  u_phy_tx : entity work.qolink_phy_tx
    generic map (CLK_HZ => CLK_HZ, BIT_RATE => BIT_RATE)
    port map (
      clk => clk, rst => rst,
      in_byte => ph_byte, in_valid => ph_valid, in_last => ph_last,
      in_ready => ph_ready,
      lclk_o => tx_lclk, data_o => tx_data, fv_o => tx_fv,
      frame_start_o => frame_start_sent, underrun_o => underrun
    );

  u_phy_rx : entity work.qolink_phy_rx
    port map (
      clk => clk, rst => rst,
      lclk_i => rx_lclk, data_i => rx_data, fv_i => rx_fv,
      out_byte => rx_byte, out_valid => rx_valid, out_last => rx_last,
      out_damaged => rx_damaged, frame_start_o => rx_start
    );

  u_frame_rx : entity work.qolink_frame_rx
    generic map (MAX_PAYLOAD => MAX_PAYLOAD)
    port map (
      clk => clk, rst => rst, now_tick => tick,
      in_byte => rx_byte, in_valid => rx_valid, in_last => rx_last,
      in_damaged => rx_damaged, frame_start_i => rx_start,
      pay_byte => rx_pay_byte, pay_valid => rx_pay_valid,
      frame_ok => rx_frame_ok, frame_bad => rx_frame_bad, bad_reason => rx_reason,
      rx_header => rx_header, rx_tx_delay => rx_tx_delay,
      rx_pay_len => rx_pay_len, rx_arrival => rx_arrival,
      frames_ok_cnt => frames_ok_cnt, bad_fcs_cnt => bad_fcs_cnt,
      too_short_cnt => too_short_cnt, too_long_cnt => too_long_cnt,
      damaged_cnt => damaged_cnt
    );

end architecture;
