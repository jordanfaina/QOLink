-- Test, build step 2 / simulation plan step 2: the frame checker with good
-- and corrupted frames.
--
-- The testbench builds raw frames itself (header, TX Delay, payload, FCS) so
-- that it can also build WRONG ones, sends them through the real pin adapter,
-- and checks the verdict of qolink_frame_rx for each one:
--
--   #  frame                                   expected verdict
--   1  "hello world", class 1                   OK, payload 11 bytes, fields intact
--   2  same, last FCS byte changed              BAD_FCS
--   3  5 bytes                                  TOO_SHORT
--   4  8 bytes, valid FCS, no payload           TOO_SHORT
--   5  Max + 9 bytes, valid FCS                 TOO_LONG
--   6  Max + 8 bytes (largest legal frame)      OK, payload Max bytes
--   7  frame valid cut in the middle of a byte  DAMAGED
--   8  one data bit flipped on the wire         BAD_FCS
--   9  normal frame again                       OK (the checker recovered)
--
-- At the end the counters must read: ok 3, bad FCS 2, too short 2,
-- too long 1, damaged 1.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.qolink_pkg.all;

entity tb_frame_check is
end entity;

architecture sim of tb_frame_check is

  constant CLK_HZ      : positive := 50_000_000;
  constant BIT_RATE    : positive := 1_000_000;
  constant BIT_TIME    : time     := 1 sec / BIT_RATE;
  constant MAX_PAYLOAD : positive := 256;

  type bytes_t is array (natural range <>) of byte_t;

  signal clk : std_ulogic := '0';
  signal rst : std_ulogic := '1';
  signal now_tick : unsigned(31 downto 0) := (others => '0');

  signal in_byte  : byte_t := (others => '0');
  signal in_valid, in_last, in_ready : std_ulogic := '0';

  signal tx_lclk, tx_data, tx_fv : std_ulogic;
  signal rx_lclk, rx_data, rx_fv : std_ulogic;
  signal start_sent, underrun    : std_ulogic;

  -- Fault injection on the wire.
  type inject_t is (NONE, CUT, FLIP);
  signal inject   : inject_t   := NONE;
  signal cut_fv   : std_ulogic := '0';  -- force frame valid low
  signal flip_bit : std_ulogic := '0';  -- invert the data wire

  signal ph_byte : byte_t;
  signal ph_valid, ph_last, ph_damaged, ph_start : std_ulogic;

  signal pay_byte  : byte_t;
  signal pay_valid : std_ulogic;
  signal frame_ok, frame_bad : std_ulogic;
  signal reason    : discard_reason_t;
  signal rx_header : byte_t;
  signal rx_delay  : unsigned(23 downto 0);
  signal rx_len    : natural range 0 to MAX_PAYLOAD;
  signal rx_arr    : unsigned(31 downto 0);
  signal ok_cnt    : class_counters_t;
  signal fcs_cnt, short_cnt, long_cnt, dmg_cnt : counter_t;

  -- Payload bytes collected by the monitor for the last frame.
  signal got_len : natural := 0;
  signal got_sum : natural := 0;  -- simple checksum of the collected payload

  -- Verdicts seen so far, and the last one. A verdict can come before the
  -- sender has finished (frame 7 is cut short), so it is recorded here.
  signal n_verdicts  : natural := 0;
  signal last_ok     : std_ulogic := '0';
  signal last_reason : discard_reason_t := REASON_NONE;

begin

  clk <= not clk after 10 ns;

  rx_lclk <= transport tx_lclk after 2 ns;
  rx_data <= transport (tx_data xor flip_bit) after 2 ns;
  rx_fv   <= transport (tx_fv and not cut_fv) after 2 ns;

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
              out_byte => ph_byte, out_valid => ph_valid, out_last => ph_last,
              out_damaged => ph_damaged, frame_start_o => ph_start);

  dut : entity work.qolink_frame_rx
    generic map (MAX_PAYLOAD => MAX_PAYLOAD)
    port map (clk => clk, rst => rst, now_tick => now_tick,
              in_byte => ph_byte, in_valid => ph_valid, in_last => ph_last,
              in_damaged => ph_damaged, frame_start_i => ph_start,
              pay_byte => pay_byte, pay_valid => pay_valid,
              frame_ok => frame_ok, frame_bad => frame_bad, bad_reason => reason,
              rx_header => rx_header, rx_tx_delay => rx_delay,
              rx_pay_len => rx_len, rx_arrival => rx_arr,
              frames_ok_cnt => ok_cnt, bad_fcs_cnt => fcs_cnt,
              too_short_cnt => short_cnt, too_long_cnt => long_cnt,
              damaged_cnt => dmg_cnt);

  -- Collect payload bytes. At each verdict, publish the totals of that frame
  -- (including the byte that may arrive in the verdict cycle) and start over.
  monitor : process(clk)
    variable len, sm : natural := 0;
  begin
    if rising_edge(clk) then
      if pay_valid = '1' then
        len := len + 1;
        sm  := sm + to_integer(unsigned(pay_byte));
      end if;
      if frame_ok = '1' or frame_bad = '1' then
        got_len <= len;
        got_sum <= sm;
        n_verdicts  <= n_verdicts + 1;
        last_ok     <= frame_ok;
        last_reason <= reason;
        len := 0;
        sm  := 0;
      end if;
    end if;
  end process;

  stimulus : process

    -- Build a correct frame: header, 3-byte TX Delay, payload, FCS (MSB first).
    function build(header : byte_t; delay : natural; payload : bytes_t) return bytes_t is
      variable f : bytes_t(0 to payload'length + 7);
      variable c : crc_t := CRC_INIT;
      variable d : unsigned(23 downto 0) := to_unsigned(delay, 24);
      variable fcs : crc_t;
    begin
      f(0) := header;
      f(1) := std_ulogic_vector(d(23 downto 16));
      f(2) := std_ulogic_vector(d(15 downto 8));
      f(3) := std_ulogic_vector(d(7 downto 0));
      for i in 0 to payload'length - 1 loop
        f(4 + i) := payload(payload'low + i);
      end loop;
      for i in 0 to payload'length + 3 loop
        c := crc32_update(c, f(i));
      end loop;
      fcs := crc32_final(c);
      f(payload'length + 4) := fcs(31 downto 24);
      f(payload'length + 5) := fcs(23 downto 16);
      f(payload'length + 6) := fcs(15 downto 8);
      f(payload'length + 7) := fcs(7 downto 0);
      return f;
    end function;

    function text(s : string) return bytes_t is
      variable b : bytes_t(0 to s'length - 1);
    begin
      for i in 0 to s'length - 1 loop
        b(i) := std_ulogic_vector(to_unsigned(character'pos(s(s'low + i)), 8));
      end loop;
      return b;
    end function;

    function counting(n : natural) return bytes_t is
      variable b : bytes_t(0 to n - 1);
    begin
      for i in 0 to n - 1 loop
        b(i) := std_ulogic_vector(to_unsigned(i mod 256, 8));
      end loop;
      return b;
    end function;

    function sum(b : bytes_t) return natural is
      variable s : natural := 0;
    begin
      for i in b'range loop
        s := s + to_integer(unsigned(b(i)));
      end loop;
      return s;
    end function;

    -- Push raw bytes into the pin adapter.
    procedure send(f : bytes_t) is
    begin
      for i in f'range loop
        in_byte  <= f(i);
        in_last  <= '1' when i = f'high else '0';
        in_valid <= '1';
        wait until rising_edge(clk) and in_ready = '1';
      end loop;
      in_valid <= '0';
    end procedure;

    -- Wait for the verdict of the frame just sent and check it.
    procedure expect(n : positive; want : discard_reason_t) is
    begin
      if n_verdicts < n then
        wait until n_verdicts >= n for 4 ms;
      end if;
      assert n_verdicts = n
        report "FAIL: frame " & integer'image(n) & ": no verdict" severity failure;
      if want = REASON_NONE then
        assert last_ok = '1'
          report "FAIL: frame " & integer'image(n) & ": discarded as " &
                 discard_reason_t'image(last_reason) & ", expected OK" severity failure;
      else
        assert last_ok = '0' and last_reason = want
          report "FAIL: frame " & integer'image(n) & ": expected " &
                 discard_reason_t'image(want) & ", got " &
                 discard_reason_t'image(last_reason) severity failure;
      end if;
      report "frame " & integer'image(n) & ": " &
             discard_reason_t'image(want) & " as expected";
    end procedure;

    constant HELLO : bytes_t := text("hello world");
    variable f : bytes_t(0 to 18);   -- the "hello world" frame, 19 bytes

  begin
    wait for 200 ns;
    wait until rising_edge(clk);
    rst <= '0';

    -- 1. Good frame. Header: class 1, More 0, sequence 5. TX Delay 0x012345.
    f := build(make_header(1, '0', 5), 16#012345#, HELLO);
    send(f);
    expect(1, REASON_NONE);
    assert rx_header = make_header(1, '0', 5) and rx_delay = x"012345" and rx_len = 11
      report "FAIL: frame 1 fields: header 0x" & to_hstring(rx_header) &
             " delay 0x" & to_hstring(rx_delay) & " len " & integer'image(rx_len)
      severity failure;
    assert got_len = 11 and got_sum = sum(HELLO)
      report "FAIL: frame 1 payload bytes wrong" severity failure;

    -- 2. Same frame, FCS damaged.
    f(18) := f(18) xor x"01";
    send(f);
    expect(2, REASON_BAD_FCS);

    -- 3. Five bytes.
    send(f(0 to 4));
    expect(3, REASON_TOO_SHORT);

    -- 4. Eight bytes: header, delay and a valid FCS, but no payload.
    send(build(make_header(1, '0', 6), 0, bytes_t'(0 to -1 => x"00")));
    expect(4, REASON_TOO_SHORT);

    -- 5. One byte too long.
    send(build(make_header(3, '0', 0), 0, counting(MAX_PAYLOAD + 1)));
    expect(5, REASON_TOO_LONG);

    -- 6. Largest legal frame.
    send(build(make_header(3, '0', 1), 7, counting(MAX_PAYLOAD)));
    expect(6, REASON_NONE);
    assert rx_len = MAX_PAYLOAD
      report "FAIL: frame 6 length " & integer'image(rx_len) severity failure;
    assert got_len = MAX_PAYLOAD and got_sum = sum(counting(MAX_PAYLOAD))
      report "FAIL: frame 6 payload bytes wrong" severity failure;

    -- 7. Frame valid cut 4 bits into byte 10 (see the injector process).
    inject <= CUT;
    send(build(make_header(1, '0', 7), 0, HELLO));
    expect(7, REASON_DAMAGED);

    -- 8. One data bit flipped on the wire, in byte 6 (payload).
    wait for 5 * BIT_TIME;
    inject <= FLIP;
    send(build(make_header(1, '0', 8), 0, HELLO));
    expect(8, REASON_BAD_FCS);

    -- 9. A normal frame: the checker must have recovered from all of the above.
    inject <= NONE;
    send(build(make_header(2, '1', 9), 42, HELLO));
    expect(9, REASON_NONE);
    assert rx_header = make_header(2, '1', 9) and rx_delay = 42 and rx_len = 11
      report "FAIL: frame 9 fields" severity failure;

    -- Counters.
    wait for 1 us;
    assert ok_cnt(1) = 1 and ok_cnt(2) = 1 and ok_cnt(3) = 1 and ok_cnt(0) = 0
      report "FAIL: ok counters" severity failure;
    assert fcs_cnt = 2 and short_cnt = 2 and long_cnt = 1 and dmg_cnt = 1
      report "FAIL: discard counters: bad FCS " & integer'image(to_integer(fcs_cnt)) &
             ", too short " & integer'image(to_integer(short_cnt)) &
             ", too long " & integer'image(to_integer(long_cnt)) &
             ", damaged " & integer'image(to_integer(dmg_cnt))
      severity failure;

    report "PASS: tb_frame_check, 9 frames: 3 accepted, 6 discarded for the right reason, counters correct";
    std.env.finish;
    wait;
  end process;

  -- Fault injector. Armed by "inject", acts on the next frame that starts.
  -- Bit j of byte b is sampled (BIT_TIME/2) after its falling-edge launch, at
  -- frame start + (8*b + j + 0.5) bit times.
  injector : process
  begin
    wait until rising_edge(start_sent);
    case inject is
      when CUT =>
        wait for (8 * 10 + 4) * BIT_TIME + BIT_TIME / 4;
        cut_fv <= '1';
        wait until falling_edge(tx_fv);
        wait for BIT_TIME;
        cut_fv <= '0';
      when FLIP =>
        wait for (8 * 6 + 3) * BIT_TIME + BIT_TIME / 10;
        flip_bit <= '1';
        wait for BIT_TIME * 8 / 10;
        flip_bit <= '0';
      when NONE =>
        null;
    end case;
  end process;

end architecture;
