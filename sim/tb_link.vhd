-- Test, build step 3 / simulation plan step 3: two endpoints wired pin to pin.
--
-- Endpoint A and endpoint B each run on their OWN 50 MHz clock, and B's clock
-- is 100 ppm fast with a different phase, like two real oscillators. Both send
-- at the same time (full duplex). A is the "left" build, B the "right" build:
-- A's outputs go to B's inputs and B's outputs to A's inputs.
--
-- Each direction carries N_FRAMES frames: classes 1, 2, 3 in turn, payload
-- lengths from 1 to Max, single-frame messages (More = 0). The receiver
-- checks every delivered frame: class, sequence number, length, payload
-- bytes and TX Delay.
--
-- Faults and edge cases:
--   * One data bit is flipped on the A -> B wire during A's frame FLIP_IDX.
--     B must discard it (bad FCS, counted) and deliver every other frame.
--     The gap shows up as a skipped sequence number in that class.
--   * Frame STAMP_IDX is handed over with a stamp 1000 ticks in the past:
--     TX Delay must read about 1000.
--   * Frame OVF_IDX has a stamp 20 s in the past: TX Delay must read
--     0xFFFFFF ("more than the field can hold"), not a wrapped value.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.qolink_pkg.all;

entity tb_link is
end entity;

architecture sim of tb_link is

  constant CLK_HZ      : positive := 50_000_000;
  constant BIT_RATE    : positive := 1_000_000;
  constant BIT_TIME    : time     := 1 sec / BIT_RATE;
  constant MAX_PAYLOAD : positive := 256;

  constant N_FRAMES  : positive := 24;
  constant FLIP_IDX  : natural  := 7;
  constant STAMP_IDX : natural  := 3;
  constant OVF_IDX   : natural  := 4;

  -- Frame k from endpoint d (0 = A, 1 = B).
  function f_class(k : natural) return natural is
  begin
    return 1 + k mod 3;
  end function;

  function f_len(k : natural) return positive is
  begin
    if k = 10 then
      return MAX_PAYLOAD;            -- one largest frame
    end if;
    return 1 + (k * 53) mod 97;      -- 1 .. 97 bytes
  end function;

  function f_byte(d, k, i : natural) return byte_t is
  begin
    return std_ulogic_vector(to_unsigned((d * 101 + k * 29 + i * 7) mod 256, 8));
  end function;

  -- Sequence number frame k should carry: frames of its class sent before it.
  function f_seq(k : natural) return natural is
    variable n : natural := 0;
  begin
    for j in 0 to k - 1 loop
      if f_class(j) = f_class(k) then
        n := n + 1;
      end if;
    end loop;
    return n mod 32;
  end function;

  type ep_t is record
    desc_valid : std_ulogic;
    desc_class : natural range 0 to 3;
    desc_stamp : unsigned(31 downto 0);
    pay_byte   : byte_t;
    pay_valid  : std_ulogic;
    pay_last   : std_ulogic;
  end record;
  constant EP_IDLE : ep_t := ('0', 0, (others => '0'), (others => '0'), '0', '0');

  type ep_out_t is record
    now_tick    : unsigned(31 downto 0);
    desc_ready  : std_ulogic;
    pay_ready   : std_ulogic;
    rx_pay_byte : byte_t;
    rx_pay_valid: std_ulogic;
    rx_ok       : std_ulogic;
    rx_bad      : std_ulogic;
    rx_reason   : discard_reason_t;
    rx_header   : byte_t;
    rx_tx_delay : unsigned(23 downto 0);
    rx_pay_len  : natural range 0 to MAX_PAYLOAD;
    sent        : class_counters_t;
    ok_cnt      : class_counters_t;
    fcs_cnt, short_cnt, long_cnt, dmg_cnt, urun_cnt : counter_t;
    start_sent  : std_ulogic;
  end record;

  type ep_in_array_t  is array (0 to 1) of ep_t;
  type ep_out_array_t is array (0 to 1) of ep_out_t;
  type sl_array_t     is array (0 to 1) of std_ulogic;

  signal clk : sl_array_t := ('0', '0');
  signal rst : std_ulogic := '1';

  signal ei : ep_in_array_t := (others => EP_IDLE);
  signal eo : ep_out_array_t;

  -- Pins: *_o driven by endpoint d, *_i seen by endpoint d.
  signal lclk_o, data_o, fv_o : sl_array_t;
  signal lclk_i, data_i, fv_i : sl_array_t;

  signal flip : std_ulogic := '0';

  type nat_array_t is array (0 to 1) of natural;
  signal delivered : nat_array_t := (0, 0);  -- frames checked at receiver d
  signal sent_all  : sl_array_t := ('0', '0');

begin

  clk(0) <= not clk(0) after 10 ns;                -- A: 50 MHz
  -- B: 100 ppm fast (period 19.998 ns) and started 7 ns later, so the two
  -- clocks drift past each other and every phase relation gets exercised.
  clk_b : process
  begin
    wait for 7 ns;
    loop
      clk(1) <= not clk(1);
      wait for 9.999 ns;
    end loop;
  end process;

  -- The cable: A out -> B in, B out -> A in, 2 ns of wire, one bit flipper on A -> B.
  lclk_i(1) <= transport lclk_o(0) after 2 ns;
  data_i(1) <= transport (data_o(0) xor flip) after 2 ns;
  fv_i(1)   <= transport fv_o(0) after 2 ns;
  lclk_i(0) <= transport lclk_o(1) after 2 ns;
  data_i(0) <= transport data_o(1) after 2 ns;
  fv_i(0)   <= transport fv_o(1) after 2 ns;

  endpoints : for d in 0 to 1 generate
    u_ep : entity work.qolink_endpoint
      generic map (CLK_HZ => CLK_HZ, BIT_RATE => BIT_RATE, MAX_PAYLOAD => MAX_PAYLOAD)
      port map (
        clk => clk(d), rst => rst,
        now_tick => eo(d).now_tick,
        desc_valid => ei(d).desc_valid, desc_ready => eo(d).desc_ready,
        desc_class => ei(d).desc_class, desc_more => '0',
        desc_stamp => ei(d).desc_stamp,
        pay_byte => ei(d).pay_byte, pay_valid => ei(d).pay_valid,
        pay_last => ei(d).pay_last, pay_ready => eo(d).pay_ready,
        rx_pay_byte => eo(d).rx_pay_byte, rx_pay_valid => eo(d).rx_pay_valid,
        rx_frame_ok => eo(d).rx_ok, rx_frame_bad => eo(d).rx_bad,
        rx_reason => eo(d).rx_reason, rx_header => eo(d).rx_header,
        rx_tx_delay => eo(d).rx_tx_delay, rx_pay_len => eo(d).rx_pay_len,
        rx_arrival => open,
        frames_sent => eo(d).sent, frames_ok_cnt => eo(d).ok_cnt,
        bad_fcs_cnt => eo(d).fcs_cnt, too_short_cnt => eo(d).short_cnt,
        too_long_cnt => eo(d).long_cnt, damaged_cnt => eo(d).dmg_cnt,
        underrun_cnt => eo(d).urun_cnt,
        frame_start_sent => eo(d).start_sent, frame_start_rcvd => open,
        tx_lclk => lclk_o(d), tx_data => data_o(d), tx_fv => fv_o(d),
        rx_lclk => lclk_i(d), rx_data => data_i(d), rx_fv => fv_i(d)
      );

    -- Sender d: N_FRAMES frames, one after the other.
    sender : process
    begin
      wait until rst = '0';
      wait until rising_edge(clk(d));
      for k in 0 to N_FRAMES - 1 loop
        ei(d).desc_class <= f_class(k);
        if k = STAMP_IDX then
          ei(d).desc_stamp <= eo(d).now_tick - 1000;
        elsif k = OVF_IDX then
          ei(d).desc_stamp <= eo(d).now_tick - 20_000_000;  -- 20 s at 1 us/tick
        else
          ei(d).desc_stamp <= eo(d).now_tick;
        end if;
        ei(d).desc_valid <= '1';
        wait until rising_edge(clk(d)) and eo(d).desc_ready = '1';
        ei(d).desc_valid <= '0';
        for i in 0 to f_len(k) - 1 loop
          ei(d).pay_byte  <= f_byte(d, k, i);
          ei(d).pay_last  <= '1' when i = f_len(k) - 1 else '0';
          ei(d).pay_valid <= '1';
          wait until rising_edge(clk(d)) and eo(d).pay_ready = '1';
        end loop;
        ei(d).pay_valid <= '0';
      end loop;
      sent_all(d) <= '1';
      wait;
    end process;

    -- Receiver d checks frames sent by the other endpoint, s = 1 - d.
    receiver : process
      constant s : natural := 1 - d;
      variable k : natural := 0;    -- index of the frame expected next
      variable i : natural := 0;    -- payload byte index within it
      variable ok_bytes : boolean := true;
    begin
      wait until rising_edge(clk(d));

      if eo(d).rx_pay_valid = '1' then
        if eo(d).rx_pay_byte /= f_byte(s, k, i) then
          ok_bytes := false;
        end if;
        i := i + 1;
      end if;

      if eo(d).rx_bad = '1' then
        assert d = 1 and k = FLIP_IDX and eo(d).rx_reason = REASON_BAD_FCS
          report "FAIL: endpoint " & integer'image(d) & " discarded frame " &
                 integer'image(k) & " as " & discard_reason_t'image(eo(d).rx_reason)
          severity failure;
        report "endpoint B discarded A's frame " & integer'image(k) &
               " (bit flipped on the wire): bad FCS, as expected";
        k := k + 1;
        i := 0;
        ok_bytes := true;
      end if;

      if eo(d).rx_ok = '1' then
        assert not (d = 1 and k = FLIP_IDX)
          report "FAIL: corrupted frame was accepted" severity failure;
        assert ok_bytes
          report "FAIL: endpoint " & integer'image(d) & " frame " & integer'image(k) &
                 " payload bytes differ" severity failure;
        assert eo(d).rx_pay_len = f_len(k) and i = f_len(k)
          report "FAIL: endpoint " & integer'image(d) & " frame " & integer'image(k) &
                 " length " & integer'image(eo(d).rx_pay_len) & ", expected " &
                 integer'image(f_len(k)) severity failure;
        assert header_class(eo(d).rx_header) = f_class(k) and
               header_seq(eo(d).rx_header) = f_seq(k) and
               header_more(eo(d).rx_header) = '0'
          report "FAIL: endpoint " & integer'image(d) & " frame " & integer'image(k) &
                 " header 0x" & to_hstring(eo(d).rx_header) & ", expected class " &
                 integer'image(f_class(k)) & " seq " & integer'image(f_seq(k))
          severity failure;

        if k = OVF_IDX then
          assert eo(d).rx_tx_delay = TX_DELAY_MAX
            report "FAIL: overflowed TX Delay reads " & to_hstring(eo(d).rx_tx_delay)
            severity failure;
        elsif k = STAMP_IDX then
          assert eo(d).rx_tx_delay >= 1000 and eo(d).rx_tx_delay <= 1040
            report "FAIL: TX Delay of an old frame reads " &
                   integer'image(to_integer(eo(d).rx_tx_delay)) severity failure;
        else
          -- Waited at most behind the previous frame's tail and the gap.
          assert eo(d).rx_tx_delay <= 40
            report "FAIL: TX Delay " & integer'image(to_integer(eo(d).rx_tx_delay)) &
                   " ticks for a frame that did not wait" severity failure;
        end if;

        k := k + 1;
        i := 0;
        ok_bytes := true;
      end if;

      delivered(d) <= k;
    end process;
  end generate;

  -- Flip one bit in the payload of A's frame FLIP_IDX.
  injector : process
    variable n : natural := 0;
  begin
    wait until rising_edge(clk(0)) and eo(0).start_sent = '1';
    if n = FLIP_IDX then
      wait for (8 * 6 + 3) * BIT_TIME + BIT_TIME / 10;  -- bit 3 of byte 6
      flip <= '1';
      wait for BIT_TIME * 8 / 10;
      flip <= '0';
    end if;
    n := n + 1;
  end process;

  control : process
    variable total_a, total_b : natural := 0;
  begin
    rst <= '1';
    wait for 300 ns;
    rst <= '0';

    wait until delivered(0) = N_FRAMES and delivered(1) = N_FRAMES for 100 ms;
    assert delivered(0) = N_FRAMES and delivered(1) = N_FRAMES
      report "FAIL: timeout, A got " & integer'image(delivered(0)) & ", B got " &
             integer'image(delivered(1)) & " of " & integer'image(N_FRAMES)
      severity failure;
    wait for 10 us;

    -- Counters on both sides.
    for c in 0 to 3 loop
      total_a := total_a + to_integer(eo(0).ok_cnt(c));
      total_b := total_b + to_integer(eo(1).ok_cnt(c));
    end loop;
    assert total_a = N_FRAMES and total_b = N_FRAMES - 1
      report "FAIL: frames accepted A=" & integer'image(total_a) & " B=" & integer'image(total_b)
      severity failure;
    assert eo(1).fcs_cnt = 1 and eo(0).fcs_cnt = 0
      report "FAIL: bad FCS counters A=" & integer'image(to_integer(eo(0).fcs_cnt)) &
             " B=" & integer'image(to_integer(eo(1).fcs_cnt)) severity failure;
    for d in 0 to 1 loop
      assert eo(d).short_cnt = 0 and eo(d).long_cnt = 0 and eo(d).dmg_cnt = 0 and
             eo(d).urun_cnt = 0
        report "FAIL: unexpected discards or underruns at endpoint " & integer'image(d)
        severity failure;
      assert to_integer(eo(d).sent(1)) + to_integer(eo(d).sent(2)) +
             to_integer(eo(d).sent(3)) = N_FRAMES
        report "FAIL: frames-sent counters at endpoint " & integer'image(d)
        severity failure;
    end loop;

    report "Link: A->B " & integer'image(total_b) & " frames delivered, 1 corrupted and discarded; " &
           "B->A " & integer'image(total_a) & " frames delivered; finished at " & time'image(now);
    report "PASS: tb_link, two endpoints on independent clocks, full duplex, " &
           "error injection, TX Delay and overflow checked";
    std.env.finish;
    wait;
  end process;

end architecture;
