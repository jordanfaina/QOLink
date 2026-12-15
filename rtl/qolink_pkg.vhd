-- QOLink common definitions: frame constants, CRC-32, discard reasons.
--
-- References: "QOLink design notes" v0.1, section 3 (frame) and section 11 (counters).
--
-- Frame on the wire (all multi-byte fields most significant byte first):
--   Header   1 byte   bits 7..6 class, bit 5 More, bits 4..0 sequence number
--   TX Delay 3 bytes  ticks the frame waited before launch, 0xFFFFFF = overflow
--   Payload  1..Max   no length field: payload length = frame bytes - 8
--   FCS      4 bytes  CRC-32 over header, TX Delay and payload
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package qolink_pkg is

  subtype byte_t is std_ulogic_vector(7 downto 0);
  subtype crc_t  is std_ulogic_vector(31 downto 0);

  -- Bytes in a frame that are not payload: header (1) + TX Delay (3) + FCS (4).
  constant FRAME_OVERHEAD : natural := 8;

  -- Largest value TX Delay can hold. It also means "more than the field can hold".
  constant TX_DELAY_MAX : unsigned(23 downto 0) := (others => '1');

  -- CRC-32 as used by Ethernet and zlib (often called CRC-32/ISO-HDLC):
  --   polynomial 0x04C11DB7, processed bit-reflected (0xEDB88320),
  --   initial value 0xFFFFFFFF, final XOR 0xFFFFFFFF, input and output reflected.
  -- Check value: CRC of the ASCII string "123456789" is 0xCBF43926.
  -- The reflection only describes how the CRC is computed. On the wire, QOLink
  -- sends the final 32-bit value most significant byte first (design notes §3).
  constant CRC_INIT     : crc_t := x"FFFFFFFF";
  constant CRC_POLY_REF : crc_t := x"EDB88320";
  constant CRC_CHECK    : crc_t := x"CBF43926";

  -- Add one byte to a running CRC register. Start from CRC_INIT.
  function crc32_update(crc : crc_t; data : byte_t) return crc_t;

  -- Turn the running register into the value that is sent (final XOR).
  function crc32_final(crc : crc_t) return crc_t;

  -- One counter per class (design notes §11 asks for several per-class counters).
  subtype counter_t is unsigned(15 downto 0);
  type class_counters_t is array (0 to 3) of counter_t;

  -- Why the frame checker threw a frame away.
  type discard_reason_t is (
    REASON_NONE,
    REASON_BAD_FCS,    -- error check failed
    REASON_TOO_SHORT,  -- fewer than 9 bytes
    REASON_TOO_LONG,   -- more than Max + 8 bytes
    REASON_DAMAGED     -- the adapter saw the frame end in the middle of a byte
  );

  -- Header helpers.
  function make_header(cls : natural range 0 to 3; more : std_ulogic;
                       seq : natural range 0 to 31) return byte_t;
  function header_class(h : byte_t) return natural;
  function header_more (h : byte_t) return std_ulogic;
  function header_seq  (h : byte_t) return natural;

end package;

package body qolink_pkg is

  function crc32_update(crc : crc_t; data : byte_t) return crc_t is
    variable c : crc_t := crc;
  begin
    -- Reflected algorithm: the byte enters least significant bit first.
    for i in 0 to 7 loop
      if (c(0) xor data(i)) = '1' then
        c := ('0' & c(31 downto 1)) xor CRC_POLY_REF;
      else
        c := '0' & c(31 downto 1);
      end if;
    end loop;
    return c;
  end function;

  function crc32_final(crc : crc_t) return crc_t is
  begin
    return not crc;
  end function;

  function make_header(cls : natural range 0 to 3; more : std_ulogic;
                       seq : natural range 0 to 31) return byte_t is
  begin
    return std_ulogic_vector(to_unsigned(cls, 2)) & more &
           std_ulogic_vector(to_unsigned(seq, 5));
  end function;

  function header_class(h : byte_t) return natural is
  begin
    return to_integer(unsigned(h(7 downto 6)));
  end function;

  function header_more(h : byte_t) return std_ulogic is
  begin
    return h(5);
  end function;

  function header_seq(h : byte_t) return natural is
  begin
    return to_integer(unsigned(h(4 downto 0)));
  end function;

end package body;
