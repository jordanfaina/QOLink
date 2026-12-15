-- QOLink frame builder (design notes §3, "how it runs" §1).
--
-- Takes one frame description plus its payload bytes and streams the complete
-- frame to the physical adapter:
--
--   Header (1) | TX Delay (3, MSB first) | Payload (1..Max) | FCS (4, MSB first)
--
-- Two rules from "how it runs" §1 live here and only here:
--   1. The sequence number is assigned at launch, per class, by this block.
--   2. TX Delay and FCS are computed at launch, by this block.
--
-- TX Delay = now_tick - desc_stamp at the moment the adapter takes the header
-- byte, saturated to 0xFFFFFF. The adapter puts that byte on the wire at its
-- next bit boundary, so the value is early by less than one bit time
-- (1 us at 1 Mbit/s, i.e. at most 1 tick). Good enough for now; revisit at
-- build step 8 (timing) if the tick gets smaller than a bit time.
--
-- Not done here (later build steps): queues, arbiter, retransmit store.
-- The descriptor input is where the arbiter will plug in.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.qolink_pkg.all;

entity qolink_frame_tx is
  generic (
    MAX_PAYLOAD : positive := 256
  );
  port (
    clk : in std_ulogic;
    rst : in std_ulogic;

    now_tick : in unsigned(31 downto 0);  -- free-running tick counter

    -- Frame description, taken when desc_valid = '1' and desc_ready = '1'.
    desc_valid : in  std_ulogic;
    desc_ready : out std_ulogic;
    desc_class : in  natural range 0 to 3;
    desc_more  : in  std_ulogic;
    desc_stamp : in  unsigned(31 downto 0); -- tick when the first payload byte was enqueued

    -- Payload bytes of that frame. pay_last marks the final payload byte.
    pay_byte  : in  byte_t;
    pay_valid : in  std_ulogic;
    pay_last  : in  std_ulogic;
    pay_ready : out std_ulogic;

    -- To the physical adapter (the seam).
    out_byte  : out byte_t;
    out_valid : out std_ulogic;
    out_last  : out std_ulogic;
    out_ready : in  std_ulogic;

    frames_sent : out class_counters_t
  );
end entity;

architecture rtl of qolink_frame_tx is

  type state_t is (IDLE, HDR, DLY2, DLY1, DLY0, PAY, FCS3, FCS2, FCS1, FCS0);
  signal state : state_t := IDLE;

  type seq_array_t is array (0 to 3) of unsigned(4 downto 0);
  signal next_seq : seq_array_t := (others => (others => '0'));

  signal cls      : natural range 0 to 3 := 0;
  signal header   : byte_t := (others => '0');
  signal stamp    : unsigned(31 downto 0) := (others => '0');
  signal tx_delay : unsigned(23 downto 0) := (others => '0');
  signal crc      : crc_t := CRC_INIT;
  signal fcs      : crc_t := (others => '0');
  signal pay_cnt  : natural range 0 to MAX_PAYLOAD := 0;
  signal sent     : class_counters_t := (others => (others => '0'));

  signal o_byte  : byte_t;
  signal o_valid : std_ulogic;
  signal o_last  : std_ulogic;

begin

  desc_ready  <= '1' when state = IDLE else '0';
  frames_sent <= sent;

  -- Output multiplexer: what byte is offered to the adapter in each state.
  process(all)
  begin
    o_byte  <= (others => '0');
    o_valid <= '1';
    o_last  <= '0';
    case state is
      when IDLE => o_valid <= '0';
      when HDR  => o_byte <= header;
      when DLY2 => o_byte <= std_ulogic_vector(tx_delay(23 downto 16));
      when DLY1 => o_byte <= std_ulogic_vector(tx_delay(15 downto 8));
      when DLY0 => o_byte <= std_ulogic_vector(tx_delay(7 downto 0));
      when PAY  => o_byte <= pay_byte; o_valid <= pay_valid;
      when FCS3 => o_byte <= fcs(31 downto 24);
      when FCS2 => o_byte <= fcs(23 downto 16);
      when FCS1 => o_byte <= fcs(15 downto 8);
      when FCS0 => o_byte <= fcs(7 downto 0); o_last <= '1';
    end case;
  end process;

  out_byte  <= o_byte;
  out_valid <= o_valid;
  out_last  <= o_last;
  pay_ready <= out_ready when state = PAY else '0';

  process(clk)
    variable c     : crc_t;
    variable delay : unsigned(31 downto 0);
  begin
    if rising_edge(clk) then

      if state = IDLE then
        if desc_valid = '1' then
          cls    <= desc_class;
          header <= make_header(desc_class, desc_more, to_integer(next_seq(desc_class)));
          stamp  <= desc_stamp;
          crc    <= CRC_INIT;
          pay_cnt <= 0;
          state  <= HDR;
        end if;

      elsif o_valid = '1' and out_ready = '1' then
        -- The adapter took the byte we offered. Add it to the CRC (not for the
        -- FCS bytes themselves) and move on.
        c := crc32_update(crc, o_byte);

        case state is
          when HDR =>
            crc <= c;
            delay := now_tick - stamp;
            if delay > resize(TX_DELAY_MAX, 32) then
              tx_delay <= TX_DELAY_MAX;      -- "more than the field can hold"
            else
              tx_delay <= delay(23 downto 0);
            end if;
            next_seq(cls) <= next_seq(cls) + 1;  -- wraps 31 -> 0
            state <= DLY2;
          when DLY2 => crc <= c; state <= DLY1;
          when DLY1 => crc <= c; state <= DLY0;
          when DLY0 => crc <= c; state <= PAY;
          when PAY =>
            crc     <= c;
            pay_cnt <= pay_cnt + 1;
            if pay_last = '1' then
              fcs   <= crc32_final(c);
              state <= FCS3;
            end if;
            -- Upstream (the cutter) guarantees at most Max bytes per frame.
            assert pay_cnt < MAX_PAYLOAD
              report "qolink_frame_tx: payload longer than MAX_PAYLOAD"
              severity error;
          when FCS3 => state <= FCS2;
          when FCS2 => state <= FCS1;
          when FCS1 => state <= FCS0;
          when FCS0 =>
            sent(cls) <= sent(cls) + 1;
            state <= IDLE;
          when IDLE => null;
        end case;
      end if;

      if rst = '1' then
        state    <= IDLE;
        next_seq <= (others => (others => '0'));
        sent     <= (others => (others => '0'));
      end if;
    end if;
  end process;

end architecture;
