# Configurable integer multiplier for DE0-Nano

This SystemVerilog project implements a UART-connected integer multiplier on the DE0-Nano's Cyclone IV E **EP4CE22F17C6** FPGA. It accepts two 8-, 16-, 32-, 64-, or 128-bit integers and returns their full double-width product. Four multiplier implementations share the same controller and serial interface, allowing their timing and FPGA resource use to be compared under a common design.

## Select a build

Edit the two assignments in [integer_multiplier_uart.qsf](integer_multiplier_uart.qsf), then compile the project in Quartus. The checked-in settings select A1 and start in 128-bit operand mode.

```tcl
set_parameter -name ARCH 1
set_parameter -name OPERAND_WIDTH 128
```

Choose `ARCH` from 1 through 4. `OPERAND_WIDTH` sets the width after reset. At runtime, send `W 8`, `W 16`, `W 32`, `W 64`, or `W 128` followed by Enter. The controller replies with the selected width, for example `Width: 32`. Send `?` to see the architecture, active width, and signedness.

## Digital design

[`uart_multiplier_top`](rtl/uart_multiplier_top.sv) connects the serial interface, two byte FIFOs, and the arithmetic controller. The design runs in the `CLOCK_50` clock domain. The `ARCH` parameter selects one multiplier at elaboration, with A1 as the RTL default.

```mermaid
flowchart LR
    OP[Operand registers and half-word selector] --> BOOTH[Radix-4 Booth recoder]
    BOOTH -->|33 aligned partial products| RED[Wallace or Dadda reduction]
    RED -->|Two 128-bit rows| ADD[Final carry-propagate addition]
    ADD -->|128-bit core product| RES[Result capture and word accumulation]
```

The [radix-4 Booth recoder](rtl/booth_radix4_pp.sv) reads overlapping three-bit groups of the multiplier and selects `0`, `±A`, or `±2A` for each group. The partial products are aligned at two-bit intervals. An extra high-order group preserves unsigned multiplication across the full core input range.

The [Wallace reducer](rtl/wallace_reduction.sv) groups partial-product rows into carry-save stages. The [Dadda reducer](rtl/dadda_reduction.sv) uses scheduled column heights to determine where full and half adders are needed. Both produce two rows, and a final adder resolves the carries into the double-width result.

| Architecture | Reduction | Final adder |
|---|---|---|
| A1 | Wallace | `brent_kung_adder` |
| A2 | Wallace | SystemVerilog `+` |
| A3 | Dadda | `brent_kung_adder` |
| A4 | Dadda | SystemVerilog `+` |

`ARCH` values 1–4 map to A1–A4. The current [`brent_kung_adder`](rtl/brent_kung_adder.sv) implementation retains a dependency on the previous carry in its final carry recurrence. The measured A1 and A3 results describe this RTL implementation.

The [controller](rtl/uart_mult_ctrl.sv) reuses the selected 64×64 core in every width mode. Widths through 64 bits use one core operation. The 128-bit mode multiplies the four combinations of low and high 64-bit halves, then adds their weighted products in 64-bit words to form the full 256-bit result. Each core product has a `MULT_CYCLES` settling wait, which defaults to 32 clocks or **640 ns at 50 MHz**. If you change that parameter, update the setup and hold cycle counts in [the SDC](integer_multiplier_uart.sdc) to match. Signed operation uses the same unsigned multiplier core. The controller multiplies the operand magnitudes and formats the result with the appropriate sign. Decimal results go through a binary-to-BCD conversion that takes one clock per product bit before transmission.

## UART communication

The serial interface uses **115200 baud, 8N1** by default. Each byte occupies one start bit, eight data bits sent least significant bit first, and one stop bit. The RX input is asynchronous to `CLOCK_50`. [`uart_rx`](rtl/uart_rx.sv) synchronizes it, checks the start bit near its midpoint, and samples subsequent bits near their centers. A low stop bit signals a framing error. [`uart_tx`](rtl/uart_tx.sv) serializes reply bytes using the same clock-derived bit period.

```mermaid
sequenceDiagram
    participant H as Host serial terminal
    participant RX as UART RX and 32-byte FIFO
    participant C as Arithmetic controller
    participant M as Multiplier core
    participant TX as 64-byte FIFO and UART TX
    H->>RX: ASCII operand line ending in CR or LF
    RX->>C: Buffered input bytes
    C->>M: One or four pairs of 64-bit magnitudes
    M-->>C: A 128-bit core product after each settling wait
    C->>TX: Formatted product and CR/LF
    TX-->>H: Serial reply
```

The default protocol is **unsigned decimal**. For example, the operand line `12 34` produces the reply `408`. Spaces, tabs, commas, and `*` are valid separators. The line editor supports Backspace and Escape, and optional character echo is enabled by default.

| Input or mode | Meaning |
|---|---|
| `W 8`, `W 16`, `W 32`, `W 64`, `W 128` | Selects the operand width for subsequent requests. Reset selects 128 bits by default |
| `S` or `U` | Selects signed or unsigned interpretation independently of the width |
| `?` | Returns the banner, signedness, and active operand width |
| Decimal | Returns the product without leading zeros |
| Hexadecimal (`DECIMAL=0`) | Accepts up to N/4 hex digits per operand without a `0x` prefix and returns N/2 magnitude digits, with a minus sign for negative products |
| Invalid input | Returns `ERR` for malformed operands, values outside the selected range, or lines exceeding 86 characters |

Width commands accept an uppercase or lowercase `W`, with optional spaces or tabs around the width. For example, `W 8` and `w8` both select 8-bit operands.

The host interface is a 3.3 V USB-to-UART adapter on GPIO_0. `UART_RXD` is on JP1 pin 2 (`PIN_D3`), `UART_TXD` is on JP1 pin 4 (`PIN_C3`), and JP1 pin 12 is ground. The DE0-Nano USB port provides JTAG. The LEDs indicate receive and transmit activity, controller busy, rejected input, FIFO overrun, framing error, and the selected architecture. The [Terasic DE0-Nano User Manual](https://www.ti.com/lit/ug/tidu737/tidu737.pdf#page=18) shows the GPIO header orientation.

## Timing and resource results for the original 64-bit builds

The original timing experiment evaluated the datapath against a single-cycle requirement. The current [board SDC](integer_multiplier_uart.sdc) uses the 50 MHz clock and constrains the core product path according to the controller's 32-cycle wait. Quartus Prime Lite 22.1std fitted the four designs with a 53.805 ns constraint. TimeQuest then swept **30–60 ns** in **0.5 ns** steps with placement and routing fixed. The first common pass on that grid was 56.5 ns. The refined crossing was **56.108 ns (17.823 MHz)**, where A1 reached zero worst-case slack. At 56.107 ns, A1 still had −0.001 ns slack.

![Worst-case timing slack from 30 to 60 ns, highlighting the 56.108 ns common-pass threshold](docs/timing-sweep-30-60ns.png)

| Architecture | Total logic elements | Multiplier logic cells | Worst setup slack at 56.108 ns | Worst slack at 56.108 ns | Minimum reported Fmax |
|---|---:|---:|---:|---:|---:|
| A1 | 13,622 (61.03%) | 11,494 | 0.000 ns | 0.000 ns | 17.82 MHz |
| A2 | 13,404 (60.05%) | 11,145 | +29.688 ns | +0.185 ns | 37.85 MHz |
| A3 | 14,326 (64.18%) | 12,226 | +1.843 ns | +0.163 ns | 18.43 MHz |
| A4 | 14,263 (63.90%) | 12,003 | +30.603 ns | +0.154 ns | 39.21 MHz |

Each design used 1,086 registers, 12 I/O pins, and two M9K blocks holding 768 bits. All four used zero embedded multipliers and PLLs. **A2 used the fewest logic elements. A4 had the highest reported Fmax for this set of fits.** Earlier fits built with a 35 ns constraint reached a common pass at 53.805 ns. The change illustrates how placement and routing affect post-fit timing.

At a shared clock and selected width, all four architectures have the same controller-level multiplication wait. Changing width at runtime keeps the fitted resources fixed. A performance comparison at individual clock rates depends on each architecture's shortest timing-clean period. End-to-end UART latency also includes serial transfer, parsing, and result formatting.

## Verification

### Core arithmetic

[`tb_core_check.sv`](tb/tb_core_check.sv) tests the selected unsigned 64×64 core directly. It compares the entire 128-bit output against SystemVerilog multiplication for 693 operand pairs per architecture.

| Checks | Operand pairs |
|---|---:|
| All pairings of 16 directed patterns, including zero, maximum values, and alternating bits | 256 |
| A walking one multiplied by the unsigned maximum, in both operand orders | 128 |
| Zero-extended 8-, 16-, and 32-bit maximum values and high bits | 9 |
| Pseudorandom operand pairs from a fixed seed | 300 |

Select A1–A4 with `ARCH_1`–`ARCH_4` at compile time. The testbench defaults to A1.

### UART regression

[`tb_uart_multiplier.sv`](tb/tb_uart_multiplier.sv) drives the UART pins and compares the returned bytes with expected replies. It covers the following cases.

- The 128-bit power-up mode and all five runtime widths. Each width checks the maximum unsigned value squared, the signed minimum multiplied by both signed limits, and rejection of out-of-range operands.
- Width commands with lowercase letters, compact syntax, spaces, and tabs. Invalid commands must return `ERR` and preserve the active width. A valid width command can be followed immediately by an operand line.
- Decimal and hexadecimal input and output in their respective build configurations, including fixed-width hex replies and signed magnitude formatting without a negative sign on zero.
- Operand separators, CR/LF handling, echo, Backspace, Escape, blank lines, malformed operands, overlong lines, and recovery after errors.
- Back-to-back transactions, sender baud offsets of ±2%, a bad stop bit followed by recovery, and a reset during an unfinished line that restores the default width and signedness.

The bench supports `ARCH_N`, `BAUD_TB`, `ECHO_TB`, `DEC_TB`, and `SIGNED_TB` compile-time options. `QUICK` reduces the 64-bit vector set while retaining the runtime-width checks.

### Waveform demonstration

[`tb_width_waveforms.sv`](tb/tb_width_waveforms.sv) selects each width over UART and checks one unsigned multiplication in hexadecimal. It verifies the startup architecture and reset width, the acknowledgement for each width command, the reply length and framing, and the complete product against a SystemVerilog reference.

| Width | Operand A (hex) | Operand B (hex) | Expected product (hex) |
|---:|---|---|---|
| 8 | `FF` | `81` | `807F` |
| 16 | `FFFF` | `8001` | `8000_7FFF` |
| 32 | `FFFF_FFFF` | `8000_0001` | `8000_0000_7FFF_FFFF` |
| 64 | `FFFF_FFFF_FFFF_FFFF` | `8000_0000_0000_0001` | `8000_0000_0000_0000_7FFF_FFFF_FFFF_FFFF` |
| 128 | `FEDC_BA98_7654_3210_0123_4567_89AB_CDEF` | `8123_4567_89AB_CDEF_FEDC_BA98_7654_3211` | `8090_574C_E8A1_F04B_2084_8742_4F47_C562_3B91_0379_5908_EF73_235A_1DF7_6F0D_5ADF` |

Run the following in the Questa Transcript from the `uart_mult_package` directory to capture A3.

```tcl
do run_width_waveforms.do 3
```

Choose an architecture from 1 to 4 or omit the argument for A1. The script prints each multiplication and records `width_A3.wlf` for the command above. Capture the `product_valid` high intervals to show the width, operands, UART product, and reference together. Expand **Product words, MSB first** to read the 256-bit product as four 64-bit words.

### Recorded results

The current testbenches compiled in Questa. Simulations of these versions have yet to be run. Earlier project notes record passing core simulations for A1–A4 and fast-baud UART simulations for A2 with echo enabled and disabled. The timing and resource results above describe the original Quartus builds.
