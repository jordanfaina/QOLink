-- QOLink frame checker (design notes §3, "how it runs" §1).
--
-- Consumes the byte stream from the physical adapter and decides, at the end
-- of each frame, whether the frame is good:
--   * at least 9 bytes             (else TOO_SHORT)
--   * at most Max + 8 bytes        (else TOO_LONG)
--   * last 4 bytes = CRC-32 of all bytes before them (else BAD_FCS)
--   * the adapter did not flag it  (else DAMAGED: ended mid-byte)
--
-- The FCS is only known at the end, so the last four bytes received are kept
-- in a small delay line. A byte leaves the delay line four bytes later; only
-- then is it known not to be FCS, and it is added to the CRC and passed on.
--
-- Payload bytes are passed on as they leave the delay line (pay_valid),
-- before the verdict. Whoever stores them (the receive slots, later) must
-- keep them provisional until frame_ok, and drop them on frame_bad.
-- This is what lets the receiver hold only one frame, whatever Max is.
--
-- Discarded frames are counted per reason (design notes §11 item 2). The
-- DAMAGED counter is an addition to that list; it separates "the wire cut the
-- frame short" from "a bit flipped".
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.qolink_pkg.all;

entity qolink_frame_rx is
  generic (
    MAX_PAYLOAD : positive := 256
  );
  port (
    clk : in std_ulogic;
    rst : in std_ulogic;

    now_tick : in unsigned(31 downto 0);

    -- From the physical adapter (the seam).
    in_byte       : in byte_t;
    in_valid      : in std_ulogic;
    in_last       : in std_ulogic;
    in_damaged    : in std_ulogic;
    frame_start_i : in std_ulogic;

    -- Payload bytes, provisional until the verdict.
    pay_byte  : out byte_t;
    pay_valid : out std_ulogic := '0';

    -- Verdict, one-cycle pulses at the end of each frame.
    frame_ok     : out std_ulogic := '0';
    frame_bad    : out std_ulogic := '0';
    bad_reason   : out discard_reason_t;   -- valid with frame_bad

    -- Fields of the frame, valid with frame_ok.
    rx_header    : out byte_t;
    rx_tx_delay  : out unsigned(23 downto 0);
    rx_pay_len   : out natural range 0 to MAX_PAYLOAD;
    rx_arrival   : out unsigned(31 downto 0);  -- tick at "frame start received"

    -- Counters.
    frames_ok_cnt : out class_counters_t;
    bad_fcs_cnt   : out counter_t;
    too_short_cnt : out counter_t;
    too_long_cnt  : out counter_t;
    damaged_cnt   : out counter_t
  );
end entity;

architecture rtl of qolink_frame_rx is

  constant MAX_FRAME : positive := MAX_PAYLOAD + FRAME_OVERHEAD;

  type delay_line_t is array (0 to 3) of byte_t;  -- index 0 = newest byte
  signal dl : delay_line_t := (others => (others => '0'));

  -- Bytes of the current frame received so far. Stops counting just past
  -- MAX_FRAME, which is enough to know the frame is too long.
  signal cnt : natural range 0 to MAX_FRAME + 1 := 0;

  signal crc      : crc_t := CRC_INIT;
  signal header   : byte_t := (others => '0');
  signal tx_delay : unsigned(23 downto 0) := (others => '0');
  signal arrival  : unsigned(31 downto 0) := (others => '0');

  signal ok_cnt                         : class_counters_t := (others => (others => '0'));
  signal fcs_cnt, short_cnt, long_cnt, dmg_cnt : counter_t := (others => '0');

begin

  frames_ok_cnt <= ok_cnt;
  bad_fcs_cnt   <= fcs_cnt;
  too_short_cnt <= short_cnt;
  too_long_cnt  <= long_cnt;
  damaged_cnt   <= dmg_cnt;

  process(clk)
    variable c      : crc_t;
    variable n      : natural range 0 to MAX_FRAME + 1;  -- bytes incl. this one
    variable idx    : natural;                           -- index of byte leaving dl
    variable fcs_rx : crc_t;
    variable reason : discard_reason_t;
  begin
    if rising_edge(clk) then
      pay_valid <= '0';
      frame_ok  <= '0';
      frame_bad <= '0';

      if frame_start_i = '1' then
        arrival <= now_tick;
      end if;

      c := crc;
      n := cnt;

      if in_valid = '1' then
        -- The oldest byte in the delay line is now known not to be FCS.
        if cnt >= 4 then
          idx := cnt - 4;
          c   := crc32_update(crc, dl(3));
          if idx = 0 then
            header <= dl(3);
          elsif idx <= 3 then
            tx_delay <= tx_delay(15 downto 0) & unsigned(dl(3));  -- MSB first
          elsif idx - 4 < MAX_PAYLOAD then
            pay_byte  <= dl(3);
            pay_valid <= '1';
          end if;
        end if;

        dl <= in_byte & dl(0 to 2);
        if cnt <= MAX_FRAME then
          n := cnt + 1;
        end if;
      end if;

      crc <= c;
      cnt <= n;

      if in_last = '1' then
        -- End of frame. The last four bytes are the FCS, MSB first.
        fcs_rx := dl(2) & dl(1) & dl(0) & in_byte;

        if in_damaged = '1' then
          reason := REASON_DAMAGED;
        elsif n < FRAME_OVERHEAD + 1 then
          reason := REASON_TOO_SHORT;
        elsif n > MAX_FRAME then
          reason := REASON_TOO_LONG;
        elsif crc32_final(c) /= fcs_rx then
          reason := REASON_BAD_FCS;
        else
          reason := REASON_NONE;
        end if;

        bad_reason <= reason;
        case reason is
          when REASON_NONE =>
            frame_ok    <= '1';
            rx_header   <= header;
            rx_tx_delay <= tx_delay;
            rx_pay_len  <= n - FRAME_OVERHEAD;
            rx_arrival  <= arrival;
            ok_cnt(header_class(header)) <= ok_cnt(header_class(header)) + 1;
          when REASON_BAD_FCS   => frame_bad <= '1'; fcs_cnt   <= fcs_cnt + 1;
          when REASON_TOO_SHORT => frame_bad <= '1'; short_cnt <= short_cnt + 1;
          when REASON_TOO_LONG  => frame_bad <= '1'; long_cnt  <= long_cnt + 1;
          when REASON_DAMAGED   => frame_bad <= '1'; dmg_cnt   <= dmg_cnt + 1;
        end case;

        -- Ready for the next frame.
        cnt <= 0;
        crc <= CRC_INIT;
      end if;

      if rst = '1' then
        cnt       <= 0;
        crc       <= CRC_INIT;
        ok_cnt    <= (others => (others => '0'));
        fcs_cnt   <= (others => '0');
        short_cnt <= (others => '0');
        long_cnt  <= (others => '0');
        dmg_cnt   <= (others => '0');
      end if;
    end if;
  end process;

end architecture;
