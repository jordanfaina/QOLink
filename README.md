# QOLink: simulation, build steps 1–3

This folder holds the QOLink gateware written so far and its testbenches. It follows the build order in "QOLink design notes" v0.1, §13. Everything runs in simulation. Nothing here depends on a board yet.

| Build step | What it covers | Testbench |
|---|---|---|
| 1 | Pin adapter (clock, data, frame valid) in loopback | `tb_phy_loopback` |
| 2 | Frame layer: CRC-32, frame builder, frame checker, discard counters | `tb_crc32`, `tb_frame_check` |
| 3 | Two endpoints wired pin to pin, one class at a time, single-frame messages | `tb_link` |

Steps 4–8 (queues, arbiter, budgets, messages, STATUS and retransmit, HELLO, calibration) come next. The NEORV32/XBUS attachment and the Ada driver come after that.

## Run it

**Windows, Questa Starter** (installed with Quartus; the license is already set up on this PC):

```powershell
.\sim\run.ps1
```

```powershell
.\sim\run.ps1 tb_link -Gui
```

The first command runs all four testbenches and ends with `ALL PASSED`. The second opens one testbench in the Questa GUI with every signal in the wave window. A full run takes under a minute.

**Linux or WSL, GHDL** (same as the seed repo's `sim/run.sh`; needs `sudo apt install ghdl gtkwave`):

```sh
./sim/run.sh
WAVE=1 ./sim/run.sh tb_link    # then: gtkwave sim/build/tb_link.ghw
```

`run.sh` has not been run yet: GHDL is not installed in this PC's WSL.

## Files

```
rtl/qolink_pkg.vhd        constants, CRC-32 function, header helpers, discard reasons
rtl/qolink_phy_tx.vhd     pin adapter, transmit: bytes -> link clock / data / frame valid
rtl/qolink_phy_rx.vhd     pin adapter, receive: 2-flop sync, edge detect, bytes + frame end
rtl/qolink_frame_tx.vhd   frame builder: header + sequence number, TX Delay, payload, FCS
rtl/qolink_frame_rx.vhd   frame checker: length and FCS checks, verdict, counters
rtl/qolink_endpoint.vhd   one endpoint: tick counter + the four blocks above
sim/tb_*.vhd              testbenches (each prints PASS: or stops at FAIL:)
sim/run.ps1, sim/run.sh   run scripts
```

## How each block works (walkthrough for review)

### Pin adapter, transmit (`qolink_phy_tx`)

- A counter divides the 50 MHz system clock into the link clock. `HALF = CLK_HZ / (2 * BIT_RATE)` is 25 system clocks per half bit at 1 Mbit/s.
- Data and frame valid change only on the **falling** edge of the link clock. The receiver samples them on the **rising** edge, half a bit later, when they are stable.
- A one-byte buffer sits between the frame builder and the shift register. The builder therefore has a whole byte time (8 µs) to supply the next byte. If it doesn't, the adapter ends the frame early and pulses `underrun_o`. The far end then discards the frame.
- After the last byte, frame valid drops and stays low for `GAP_BITS` = 2 bit times (design notes §2.1 rule 4).
- `frame_start_o` pulses at the falling edge where frame valid rises. This is the "frame start sent" instant used for timing.

### Pin adapter, receive (`qolink_phy_rx`)

- The three wires come from another board's clock, so each one goes through two flip-flops first (rule 5). The `ASYNC_REG` attribute tells Vivado these flops are synchronizers.
- The receiver finds the rising edge of the link clock in its own clock domain and samples data and frame valid there. This only works if the system clock is at least 8 × the bit rate. The Mercury 2 has 50 MHz, so the link can go up to 6.25 Mbit/s; we start at 1 Mbit/s.
- Frame valid is seen to fall only after the last byte is in. So each byte is held back by one byte. That way `last` lands on the right byte.
- If frame valid falls in the middle of a byte, the frame is marked `damaged`.

### Frame builder (`qolink_frame_tx`)

- A state machine walks HDR → 3 × TX Delay → payload → 4 × FCS.
- The sequence number (per class, 0–31, wraps) is assigned here, at launch, and nowhere else ("how it runs" §1, rule 1).
- TX Delay = `now_tick − stamp`, computed when the adapter takes the header byte. It saturates at 0xFFFFFF. It can be early by less than one bit time (≤ 1 tick at 1 Mbit/s). Revisit this at step 8 if the tick becomes shorter than a bit.
- The CRC is updated with every byte the adapter accepts. Its final value is sent most significant byte first.

### Frame checker (`qolink_frame_rx`)

- The last four bytes might be the FCS, so they wait in a 4-byte delay line. When a byte leaves the delay line, it is known not to be FCS. It is then added to the CRC and passed on: as the header, as TX Delay, or as a payload byte.
- At the frame end it checks, in this order: damaged → shorter than 9 bytes → longer than Max + 8 → FCS. It then pulses `frame_ok` or `frame_bad` with the reason, and counts the result.
- Payload bytes come out **before** the verdict. Whatever stores them (the receive slots, at a later step) must treat them as provisional until `frame_ok`. This keeps the receiver at one frame of buffering.

### CRC-32

The CRC is the reflected form (poly 0xEDB88320, init and final XOR 0xFFFFFFFF), the same as Ethernet and zlib. `tb_crc32` checks that `"123456789"` gives `0xCBF43926`, as design notes §3 requires.

## What the tests prove

- **`tb_phy_loopback`:** frames of 1, 2, 9, 19, 64, 264 and 3 bytes go back to back through the adapter. Every byte and every frame boundary comes out intact. There is one frame-start pulse per frame on each side. The inter-frame gap is at least 2 bit times.
- **`tb_frame_check`:** nine frames, each given the correct verdict:
  1. good "hello world" (fields and payload checked)
  2. bad FCS
  3. 5 bytes, too short
  4. 8 bytes, too short
  5. Max + 9 bytes, too long
  6. Max + 8 bytes, good
  7. frame valid cut mid-byte, damaged
  8. one bit flipped on the wire, bad FCS
  9. good again (the checker recovered)

  All counters are checked at the end.
- **`tb_link`:** two endpoints on **independent clocks**. B's clock is 100 ppm fast and out of phase. They send 24 frames each, at the same time (full duplex), over classes 1–3, with lengths from 1 to 256. Every delivered frame is checked for class, sequence number, length, payload bytes and TX Delay. One bit is flipped on the A→B wire: B discards exactly that frame (bad FCS) and delivers the other 23. A stamp 1000 ticks old reads TX Delay ≈ 1000, and a stamp 20 s old reads 0xFFFFFF.

I checked that the tests can fail: three deliberate bugs were each caught by `tb_link`. These were removing the TX Delay saturation, not advancing the sequence number, and not injecting the bit flip.

## Measured in simulation (1 Mbit/s, 50 MHz, Max = 256)

| Quantity | Value | Where from |
|---|---|---|
| Largest frame (264 B) on the wire | 2.112 ms + 2 µs gap | 264 × 8 bits at 1 µs/bit |
| TX Delay for a frame that did not wait | ≤ 40 ticks (test limit) | `tb_link` |
| Frames corrupted by one bit flip that got through | 0 of 1 | `tb_link`, `tb_frame_check` |

## Differences from the design notes, and open points

1. **New `damaged` counter.** Design notes §11 lists three discard counters: bad FCS, too short and too long. The checker adds a fourth for "frame valid fell mid-byte", which tells a cut wire apart from a flipped bit. Drop it if the team prefers the original three.
2. **Left/right build.** The endpoint has separate output and input pins. The board top level will map them to physical pins as the "left" or "right" build once the Mercury 2 pins are chosen (open question 2 in the context file).
3. **No link-clock-loss watchdog in the receiver.** If the far end stops mid-frame (a pulled cable), the frame stays open until the link clock returns. The link-level dead timeout (step 7) will cover this. A small watchdog in `qolink_phy_rx` would be cheap if the team wants one sooner.
4. **The class-count mismatch (3 in the proposal, 4 here) and CRC-16 → CRC-32** are still open in the requirements documents. This code follows the design notes: four classes and CRC-32.
