-- QOLink physical adapter, transmit side ("adapter A", I/O pins).
--
-- Three wires per direction (design notes §2.1):
--   lclk_o  link clock, driven by the sender, runs all the time
--   data_o  one bit per link clock period, most significant bit first
--   fv_o    frame valid: high for exactly the bytes of one frame
--
-- Timing rules implemented here:
--   * data_o and fv_o change on the FALLING edge of lclk_o and are stable at
--     the RISING edge, where the receiver samples them.
--   * Between frames fv_o stays low for at least GAP_BITS bit times (rule 4: >= 2).
--   * Frame start = the falling edge of lclk_o where fv_o rises. frame_start_o
--     pulses for one system clock cycle at that instant ("frame start sent").
--
-- Upstream interface (the seam): byte / valid / last / ready.
--   A byte is taken when in_valid = '1' and in_ready = '1'. There is one byte
--   of buffering, so upstream has a whole byte time (8 bit times) to present
--   the next byte. If it fails to, the frame cannot be continued: fv_o drops
--   early, the far end discards the damaged frame, and underrun_o pulses.
--   In this design the frame builder always keeps up, so underrun means a bug.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.qolink_pkg.all;

entity qolink_phy_tx is
  generic (
    CLK_HZ   : positive := 50_000_000;  -- system clock of this endpoint
    BIT_RATE : positive := 1_000_000;   -- link bit rate, at most far-end CLK_HZ / 8
    GAP_BITS : positive := 2            -- minimum idle bit times between frames
  );
  port (
    clk   : in  std_ulogic;
    rst   : in  std_ulogic;             -- synchronous, active high

    in_byte  : in  byte_t;
    in_valid : in  std_ulogic;
    in_last  : in  std_ulogic;          -- this byte is the last of the frame
    in_ready : out std_ulogic;

    lclk_o : out std_ulogic;
    data_o : out std_ulogic;
    fv_o   : out std_ulogic;

    frame_start_o : out std_ulogic := '0';     -- one-cycle pulse: frame start sent
    underrun_o    : out std_ulogic := '0'   -- one-cycle pulse: upstream was late
  );
end entity;

architecture rtl of qolink_phy_tx is

  -- Number of system clocks in half a link clock period.
  constant HALF : positive := CLK_HZ / (2 * BIT_RATE);

  type state_t is (IDLE, SEND, GAP);
  signal state : state_t := IDLE;

  signal div_cnt : natural range 0 to HALF - 1 := 0;
  signal lclk    : std_ulogic := '0';

  -- One-byte holding buffer between the seam and the shift register.
  signal buf      : byte_t := (others => '0');
  signal buf_last : std_ulogic := '0';
  signal buf_full : std_ulogic := '0';

  signal sr       : byte_t := (others => '0');  -- byte on the wire, MSB first
  signal sr_last  : std_ulogic := '0';          -- byte in sr ends the frame
  signal bit_idx  : natural range 0 to 7 := 0;  -- bits of sr already sent - 1
  signal gap_cnt  : natural range 0 to GAP_BITS := 0;
  signal fv       : std_ulogic := '0';

begin

  assert HALF >= 4
    report "qolink_phy_tx: BIT_RATE too high for CLK_HZ (need CLK_HZ / BIT_RATE >= 8)"
    severity failure;

  in_ready <= not buf_full;
  lclk_o   <= lclk;
  fv_o     <= fv;
  data_o   <= sr(7);

  process(clk)
    variable fall : boolean;  -- this cycle is a falling edge of the link clock
  begin
    if rising_edge(clk) then
      frame_start_o <= '0';
      underrun_o    <= '0';

      -- Accept a byte from upstream into the buffer.
      if in_valid = '1' and buf_full = '0' then
        buf      <= in_byte;
        buf_last <= in_last;
        buf_full <= '1';
      end if;

      -- Link clock generator: toggles every HALF system clocks.
      fall := false;
      if div_cnt = HALF - 1 then
        div_cnt <= 0;
        lclk    <= not lclk;
        fall    := (lclk = '1');
      else
        div_cnt <= div_cnt + 1;
      end if;

      -- Everything on the wire changes only at a falling link-clock edge.
      if fall then
        case state is

          when IDLE =>
            if buf_full = '1' then
              sr            <= buf;
              sr_last       <= buf_last;
              buf_full      <= '0';
              bit_idx       <= 0;
              fv            <= '1';
              frame_start_o <= '1';
              state         <= SEND;
            end if;

          when SEND =>
            if bit_idx < 7 then
              sr      <= sr(6 downto 0) & '0';
              bit_idx <= bit_idx + 1;
            elsif sr_last = '1' then
              -- Frame done. The falling edge of fv is the frame boundary.
              fv      <= '0';
              sr      <= (others => '0');
              gap_cnt <= 1;
              state   <= GAP;
            elsif buf_full = '1' then
              sr       <= buf;
              sr_last  <= buf_last;
              buf_full <= '0';
              bit_idx  <= 0;
            else
              -- Upstream did not deliver in time. End the frame here; the far
              -- end will see a frame that fails its checks.
              fv         <= '0';
              sr         <= (others => '0');
              underrun_o <= '1';
              gap_cnt    <= 1;
              state      <= GAP;
            end if;

          when GAP =>
            if gap_cnt >= GAP_BITS then
              -- fv has now been low for GAP_BITS bit times. Start the next
              -- frame at this edge if a byte is waiting, else go idle.
              if buf_full = '1' then
                sr            <= buf;
                sr_last       <= buf_last;
                buf_full      <= '0';
                bit_idx       <= 0;
                fv            <= '1';
                frame_start_o <= '1';
                state         <= SEND;
              else
                state <= IDLE;
              end if;
            else
              gap_cnt <= gap_cnt + 1;
            end if;

        end case;
      end if;

      if rst = '1' then
        state    <= IDLE;
        div_cnt  <= 0;
        lclk     <= '0';
        buf_full <= '0';
        sr       <= (others => '0');
        fv       <= '0';
      end if;
    end if;
  end process;

end architecture;
