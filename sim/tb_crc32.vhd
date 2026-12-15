-- Test: the CRC-32 matches its published check value (design notes §3).
--   CRC-32 of ASCII "123456789" = 0xCBF43926
-- If this fails, nothing else can pass: no frame will ever be accepted.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.qolink_pkg.all;

entity tb_crc32 is
end entity;

architecture sim of tb_crc32 is
begin
  process
    constant MSG : string := "123456789";
    variable c   : crc_t := CRC_INIT;
  begin
    for i in MSG'range loop
      c := crc32_update(c, std_ulogic_vector(to_unsigned(character'pos(MSG(i)), 8)));
    end loop;
    c := crc32_final(c);

    report "CRC-32(""123456789"") = 0x" & to_hstring(c);
    assert c = CRC_CHECK
      report "FAIL: tb_crc32 expected 0x" & to_hstring(CRC_CHECK) severity failure;

    report "PASS: tb_crc32";
    std.env.finish;
    wait;
  end process;
end architecture;
