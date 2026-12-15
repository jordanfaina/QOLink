-- QOLink physical adapter, receive side ("adapter A", I/O pins).
--
-- The three incoming wires (link clock, data, frame valid) come from the other
-- board. Their clock is NOT related to ours, so (design notes §2.1 rule 5):
--   * each wire goes through two flip-flops before anything looks at it, and
--   * the link clock is treated as data: we look for its rising edge in our
--     own clock domain and sample data and frame valid at that moment.
-- This is only safe if our clock is at least 8 times the bit rate.
--
-- Downstream interface (the seam): byte / valid / last / damaged.
--   out_valid  one-cycle pulse per received byte
--   out_last   with out_valid: this byte ends the frame
--   out_damaged with out_last: the frame ended in the middle of a byte, or had
--              no complete byte at all (then out_valid = '0', out_last = '1').
--
-- Because frame valid is only seen to fall AFTER the last byte has been
-- shifted in, every byte is held back by one byte time, so that "last" can be
-- attached to the right byte.
--
-- frame_start_o pulses when the synchronised frame valid rises
-- ("frame start received", design notes §2.1 rule 6).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.qolink_pkg.all;

entity qolink_phy_rx is
  port (
    clk : in std_ulogic;
    rst : in std_ulogic;

    lclk_i : in std_ulogic;
    data_i : in std_ulogic;
    fv_i   : in std_ulogic;

    out_byte    : out byte_t;
    out_valid   : out std_ulogic := '0';
    out_last    : out std_ulogic := '0';
    out_damaged : out std_ulogic := '0';

    frame_start_o : out std_ulogic := '0'
  );
end entity;

architecture rtl of qolink_phy_rx is

  -- Two-flop synchronisers. Index 0 is the first flop, 1 the second.
  signal lclk_ff, data_ff, fv_ff : std_ulogic_vector(1 downto 0) := "00";
  signal lclk_prev, fv_prev      : std_ulogic := '0';

  signal in_frame     : std_ulogic := '0';
  signal sr           : byte_t := (others => '0');
  signal bit_cnt      : natural range 0 to 7 := 0;   -- bits of current byte so far
  signal pending      : byte_t := (others => '0');   -- last complete byte, not yet output
  signal have_pending : std_ulogic := '0';

  -- Tell synthesis these are synchronisers (Vivado keeps them together).
  attribute ASYNC_REG : string;
  attribute ASYNC_REG of lclk_ff, data_ff, fv_ff : signal is "TRUE";

begin

  process(clk)
    variable lclk_s, data_s, fv_s : std_ulogic;
    variable new_byte : byte_t;
  begin
    if rising_edge(clk) then
      out_valid     <= '0';
      out_last      <= '0';
      out_damaged   <= '0';
      frame_start_o <= '0';

      lclk_ff <= lclk_ff(0) & lclk_i;
      data_ff <= data_ff(0) & data_i;
      fv_ff   <= fv_ff(0)   & fv_i;

      lclk_s := lclk_ff(1);
      data_s := data_ff(1);
      fv_s   := fv_ff(1);

      lclk_prev <= lclk_s;
      fv_prev   <= fv_s;

      if fv_s = '1' and fv_prev = '0' then
        frame_start_o <= '1';
      end if;

      -- Act only at a rising edge of the (synchronised) link clock.
      if lclk_s = '1' and lclk_prev = '0' then
        if fv_s = '1' then
          if in_frame = '0' then
            in_frame     <= '1';
            have_pending <= '0';
          end if;

          new_byte := sr(6 downto 0) & data_s;
          sr       <= new_byte;

          if in_frame = '0' then
            bit_cnt <= 1;           -- first bit of the frame
          elsif bit_cnt = 7 then
            -- A full byte. Output the previous one (it is not the last).
            if have_pending = '1' then
              out_byte  <= pending;
              out_valid <= '1';
            end if;
            pending      <= new_byte;
            have_pending <= '1';
            bit_cnt      <= 0;
          else
            bit_cnt <= bit_cnt + 1;
          end if;

        elsif in_frame = '1' then
          -- Frame valid fell: the frame is over.
          in_frame <= '0';
          out_last <= '1';
          if have_pending = '1' then
            out_byte  <= pending;
            out_valid <= '1';
          end if;
          if have_pending = '0' or bit_cnt /= 0 then
            out_damaged <= '1';     -- partial byte, or no byte at all
          end if;
          have_pending <= '0';
          bit_cnt      <= 0;
        end if;
      end if;

      if rst = '1' then
        in_frame     <= '0';
        have_pending <= '0';
        bit_cnt      <= 0;
      end if;
    end if;
  end process;

end architecture;
