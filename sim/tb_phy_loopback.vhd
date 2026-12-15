-- Test, build step 1: pin adapter in loopback ("one connector wired to itself",
-- pin 1 to 7, 2 to 8, 3 to 9).
--
-- Sends frames of several lengths back to back through qolink_phy_tx, over
-- three "wires" with a small delay, into qolink_phy_rx. Checks that:
--   * every byte comes out, in order, unchanged
--   * frame boundaries are kept (last is on the right byte)
--   * no frame is flagged damaged
--   * one "frame start" pulse per frame on each side
--   * the gap between frames is at least 2 bit times
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.qolink_pkg.all;

entity tb_phy_loopback is
end entity;

architecture sim of tb_phy_loopback is

  constant CLK_HZ   : positive := 50_000_000;
  constant BIT_RATE : positive := 1_000_000;
  constant BIT_TIME : time     := 1 sec / BIT_RATE;
  constant WIRE_DLY : time     := 3 ns;   -- 20-30 cm of jumper wire is ~1-2 ns

  type len_array_t is array (natural range <>) of positive;
  constant LENS : len_array_t := (1, 2, 9, 19, 64, 264, 3);

  -- Byte i of frame k. Any pattern works; this one changes every byte.
  function pattern(k, i : natural) return byte_t is
  begin
    return std_ulogic_vector(to_unsigned((k * 37 + i * 11 + 5) mod 256, 8));
  end function;

  signal clk : std_ulogic := '0';
  signal rst : std_ulogic := '1';

  signal in_byte  : byte_t := (others => '0');
  signal in_valid, in_last, in_ready : std_ulogic := '0';

  signal tx_lclk, tx_data, tx_fv : std_ulogic;
  signal rx_lclk, rx_data, rx_fv : std_ulogic;

  signal out_byte : byte_t;
  signal out_valid, out_last, out_damaged : std_ulogic;
  signal start_sent, start_rcvd : std_ulogic;
  signal underrun : std_ulogic;

  signal n_start_sent, n_start_rcvd : natural := 0;
  signal frames_checked : natural := 0;

begin

  clk <= not clk after 10 ns;  -- 50 MHz

  -- The wires.
  rx_lclk <= transport tx_lclk after WIRE_DLY;
  rx_data <= transport tx_data after WIRE_DLY;
  rx_fv   <= transport tx_fv   after WIRE_DLY;

  u_tx : entity work.qolink_phy_tx
    generic map (CLK_HZ => CLK_HZ, BIT_RATE => BIT_RATE)
    port map (clk => clk, rst => rst,
              in_byte => in_byte, in_valid => in_valid, in_last => in_last,
              in_ready => in_ready,
              lclk_o => tx_lclk, data_o => tx_data, fv_o => tx_fv,
              frame_start_o => start_sent, underrun_o => underrun);

  u_rx : entity work.qolink_phy_rx
    port map (clk => clk, rst => rst,
              lclk_i => rx_lclk, data_i => rx_data, fv_i => rx_fv,
              out_byte => out_byte, out_valid => out_valid, out_last => out_last,
              out_damaged => out_damaged, frame_start_o => start_rcvd);

  -- Source: all frames back to back, as fast as the adapter takes them.
  source : process
  begin
    rst <= '1';
    wait for 200 ns;
    wait until rising_edge(clk);
    rst <= '0';
    for k in LENS'range loop
      for i in 0 to LENS(k) - 1 loop
        in_byte  <= pattern(k, i);
        in_last  <= '1' when i = LENS(k) - 1 else '0';
        in_valid <= '1';
        wait until rising_edge(clk) and in_ready = '1';
      end loop;
    end loop;
    in_valid <= '0';
    wait;
  end process;

  -- Sink: compare against the same pattern.
  sink : process
    variable k, i : natural := 0;
  begin
    wait until rising_edge(clk);
    if out_valid = '1' or out_last = '1' then
      assert out_damaged = '0'
        report "FAIL: frame " & integer'image(k) & " flagged damaged" severity failure;
      assert out_valid = '1'
        report "FAIL: frame end without a byte" severity failure;
      assert out_byte = pattern(k, i)
        report "FAIL: frame " & integer'image(k) & " byte " & integer'image(i) &
               " got 0x" & to_hstring(out_byte) & " expected 0x" & to_hstring(pattern(k, i))
        severity failure;
      if i = LENS(k) - 1 then
        assert out_last = '1'
          report "FAIL: frame " & integer'image(k) & " last byte not marked last"
          severity failure;
        k := k + 1;
        i := 0;
        frames_checked <= k;
      else
        assert out_last = '0'
          report "FAIL: frame " & integer'image(k) & " ended early at byte " & integer'image(i)
          severity failure;
        i := i + 1;
      end if;
    end if;
  end process;

  count : process(clk)
  begin
    if rising_edge(clk) then
      if start_sent = '1' then n_start_sent <= n_start_sent + 1; end if;
      if start_rcvd = '1' then n_start_rcvd <= n_start_rcvd + 1; end if;
      assert underrun /= '1' report "FAIL: transmit underrun" severity failure;
    end if;
  end process;

  -- Frame valid must stay low at least 2 bit times between frames (rule 4).
  gap_check : process
    variable t_fall : time;
  begin
    wait until falling_edge(tx_fv);
    t_fall := now;
    wait until rising_edge(tx_fv);
    assert now - t_fall >= 2 * BIT_TIME - 1 ns
      report "FAIL: inter-frame gap " & time'image(now - t_fall) & " < 2 bit times"
      severity failure;
  end process;

  finish : process
  begin
    wait until frames_checked = LENS'length for 10 ms;
    assert frames_checked = LENS'length
      report "FAIL: timeout, only " & integer'image(frames_checked) & " frames received"
      severity failure;
    wait for 1 us;
    assert n_start_sent = LENS'length and n_start_rcvd = LENS'length
      report "FAIL: frame start pulses sent=" & integer'image(n_start_sent) &
             " received=" & integer'image(n_start_rcvd)
      severity failure;
    report "PASS: tb_phy_loopback, " & integer'image(frames_checked) & " frames, " &
           "bytes and boundaries intact";
    std.env.finish;
    wait;
  end process;

end architecture;
