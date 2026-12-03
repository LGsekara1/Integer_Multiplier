# 64x64 integer multiplier with UART front end (DE0-Nano)

The multiplier no longer has A/B/C ports. Operands go in and the product comes out over a serial
link, so the FPGA shows up as a COM port in any serial monitor (PuTTY, Tera Term, RealTerm, minicom, ...).

## Hardware you need

The DE0-Nano has **no USB-to-serial bridge** (its USB port is JTAG only). Use an external
**3.3 V** USB-UART adapter (FT232, CP2102, CH340, ...) on the GPIO_0 header (JP1):

| Signal       | FPGA pin | JP1 header pin | Connect to adapter |
|--------------|----------|----------------|--------------------|
| `UART_RXD`   | PIN_D3 (GPIO_00) | 2      | adapter **TXD**    |
| `UART_TXD`   | PIN_C3 (GPIO_01) | 4      | adapter **RXD**    |
| GND          | -        | 12             | adapter **GND**    |

Do not connect the adapter's 5 V pin. Make sure the adapter's logic level is set to 3.3 V.
Other pins: `CLOCK_50` PIN_R8, `RESET_N` (KEY0) PIN_J15, `LED[7:0]` = A15, A13, B13, A11, D1, F3, B1, L3.
Use I/O standard **3.3-V LVTTL** for all of them, and turn on the weak pull-up for `UART_RXD`.
(These pin numbers were taken from published DE0-Nano tables; check them against the DE0-Nano user manual before powering up.)

## Files

| File | Role |
|------|------|
| `uart_multiplier_top.sv` | **Top level.** Ports: `CLOCK_50, RESET_N, UART_RXD, UART_TXD, LED[7:0]`. Picks the multiplier with `ARCH`. |
| `uart_mult_ctrl.sv` | Line editor, hex parser, multiplier sequencing, reply formatter |
| `uart_rx.sv`, `uart_tx.sv` | 8N1 UART (default 115200 baud from the 50 MHz clock) |
| `sync_fifo.sv` | Small FIFO used for RX (32 bytes) and TX (64 bytes) |
| `multiplier_A1..A4.sv`, `booth_radix4_pp.sv`, `wallace_reduction.sv`, `dadda_reduction.sv`, `brent_kung_adder.sv` | Your multiplier cores, **unchanged** |
| `tb_uart_multiplier.sv` | End-to-end testbench through the serial pins |
| `tb_core_check.sv` | Core-level regression for A1..A4 (your original `tb_multiplier_A1.sv` still works too) |

## Building in Quartus

1. Create a project for device **EP4CE22F17C6** (Cyclone IV E) with top-level entity `uart_multiplier_top`.
2. Add all `.sv` files from `rtl/`.
3. Pick the architecture with the `ARCH` parameter of `uart_multiplier_top` (1 to 4; edit the default, or use
   `set_parameter -name ARCH 3` in the .qsf). Only one multiplier is built per compile; four would not fit.

   | ARCH | Core | Reduction | Final adder |
   |------|------|-----------|-------------|
   | 1 | `multiplier_A1` | Wallace | Brent-Kung |
   | 2 | `multiplier_A2` | Wallace | `+` |
   | 3 | `multiplier_A3` | Dadda | Brent-Kung |
   | 4 | `multiplier_A4` | Dadda | `+` |

4. Assign the pins above and add `create_clock -period 20.000 [get_ports CLOCK_50]` to your SDC.
5. If Quartus stops on a loop iteration limit in `dadda_reduction.sv` (A3/A4), raise the Verilog HDL loop limit in
   Analysis & Synthesis settings.

Parameters of `uart_multiplier_top`: `BAUD` (115200), `CLK_FREQ` (50 MHz), `ECHO` (1), `MULT_CYCLES` (32).

## Using it

Open the adapter's COM port at **115200 baud, 8 data bits, no parity, 1 stop bit, no flow control**.
Press KEY0 (reset) and the banner appears, which also confirms the FPGA to PC direction works:

```
UART 64x64 multiplier A1 ready
Usage: <hexA> <hexB> + Enter, e.g. FFFF 10
```

Type two unsigned hex numbers and press Enter:

```
FFFFFFFFFFFFFFFF FFFFFFFFFFFFFFFF
FFFFFFFFFFFFFFFE0000000000000001
```

- 1 to 16 hex digits per operand, upper or lower case, leading zeros optional. **No `0x` prefix.**
- Separators: space, tab, comma or `*`. Enter is CR, LF or CR+LF.
- The reply is always 32 hex digits followed by CR LF (the full 128-bit product).
- A bad line gives `ERR` (non-hex character, one or three operands, more than 16 digits, line over 40 characters).
- Backspace/Delete edits the line, Esc cancels it, `?` + Enter reprints the banner.
- Check against Python: `python -c "print(f'{0xFF*0x10:032X}')"`

Scripting: with `ECHO=1` the FPGA sends back every typed character, so a script should read each reply before
sending the next line, or set `ECHO` to 0. Pasting many lines at once with echo on can overflow the 32-byte RX FIFO.

## LEDs

| LED | Meaning |
|-----|---------|
| 0 | RX activity |
| 1 | TX activity |
| 2 | controller busy |
| 3 | last line was rejected (`ERR`) |
| 4 | RX FIFO overrun (sticky until reset) |
| 5 | framing error seen (sticky until reset); usually a wrong baud rate |
| 7:6 | `ARCH - 1` in binary |

## Timing

The multiplier is purely combinational and far slower than one 50 MHz clock. The controller holds the operands
steady and captures the product `MULT_CYCLES` clocks later (32 clocks = 640 ns), so it works without pipelining.
If you want clean timing reports, add a multicycle constraint from the operand registers (`u_ctrl|a_q`, `u_ctrl|b_q`)
to the result register (`u_ctrl|res_sh`) with the same cycle count. Without it, Quartus will report the multiplier
path as failing at 50 MHz even though the design works. To read the real delay of each architecture, run
`report_timing` on that path with the multicycle set to 1.

## Verification status

- Cores A1 to A4 pass a 684-vector product check.
- The full serial test (banner, 618 checks: directed patterns, random values, format variants, error lines,
  backspace/Esc/`?`, pipelined lines, +/-2 % sender baud error, framing error, reset mid-line) passes for **A2** with
  echo on and echo off, in simulation at a fast baud rate.
- The same serial test was **not completed** for A1, A3 and A4, and not at 115200 baud. The UART and controller are
  identical for all four, so only the core selection differs.
- Nothing has been compiled in Quartus or run on a board.

## Issues found in the existing cores (left unchanged)

- `brent_kung_adder.sv` computes the final carries with a 128-long ripple chain (`C[i]` depends on `C[i-1]`), and
  the down-sweep results are never used. It gives correct sums, but it is not a real Brent-Kung adder and its delay
  grows linearly with width. This matters if you compare A1/A3 against A2/A4.
- `dadda_reduction.sv` lets carries created in a stage feed adders in the next column of the same stage, so the
  tree ripples across columns instead of having a fixed number of adder levels. The result is correct, but the
  delay is not that of a true Dadda tree.
- Both are the reason `MULT_CYCLES` defaults to a generous 32.
