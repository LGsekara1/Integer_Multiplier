# 64 × 64 integer multiplier for DE0-Nano

This SystemVerilog project implements a UART-connected integer multiplier on the DE0-Nano's Cyclone IV E **EP4CE22F17C6** FPGA. It accepts two 64-bit integers and returns their full 128-bit product. Four multiplier implementations share the same controller and serial interface, allowing their timing and FPGA resource use to be compared under a common design.

## Digital design

[`uart_multiplier_top`](rtl/uart_multiplier_top.sv) connects the serial interface, two byte FIFOs, and the arithmetic controller. The design runs in the `CLOCK_50` clock domain. The `ARCH` parameter selects one multiplier at elaboration, with A1 as the RTL default.

```mermaid
flowchart LR
    OP[Operand registers] --> BOOTH[Radix-4 Booth recoder]
    BOOTH -->|33 aligned partial products| RED[Wallace or Dadda reduction]
    RED -->|Two 128-bit rows| ADD[Final carry-propagate addition]
    ADD -->|128-bit product| RES[Result capture register]
```

The [radix-4 Booth recoder](rtl/booth_radix4_pp.sv) reads overlapping three-bit groups of the multiplier and selects `0`, `±A`, or `±2A` for each group. The partial products are aligned at two-bit intervals. An extra high-order group preserves unsigned multiplication across the full 64-bit input range.

The [Wallace reducer](rtl/wallace_reduction.sv) groups partial-product rows into carry-save stages. The [Dadda reducer](rtl/dadda_reduction.sv) uses scheduled column heights to determine where full and half adders are needed. Both produce two rows, and a final adder resolves the carries into the 128-bit result.

| Architecture | Reduction | Final adder |
|---|---|---|
| A1 | Wallace | `brent_kung_adder` |
| A2 | Wallace | SystemVerilog `+` |
| A3 | Dadda | `brent_kung_adder` |
| A4 | Dadda | SystemVerilog `+` |

`ARCH` values 1–4 map to A1–A4. The current [`brent_kung_adder`](rtl/brent_kung_adder.sv) implementation retains a dependency on the previous carry in its final carry recurrence. The measured A1 and A3 results describe this RTL implementation.

The [controller](rtl/uart_mult_ctrl.sv) parses operands into `a_q` and `b_q` and holds them stable while the combinational multiplier settles. It captures the product in `res_sh` after the `MULT_CYCLES` wait, which defaults to 32 clocks or **640 ns at 50 MHz**. Signed operation uses the same unsigned multiplier core. The controller multiplies the operand magnitudes and formats the result with the appropriate sign. Decimal results go through a 128-cycle binary-to-BCD conversion before transmission.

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
    C->>M: Two 64-bit magnitudes
    M-->>C: 128-bit product after the settling wait
    C->>TX: Formatted product and CR/LF
    TX-->>H: Serial reply
```

The default protocol is **unsigned decimal**. For example, the operand line `1234 5678` produces the reply `7006652`. Spaces, tabs, commas, and `*` are valid separators. The line editor supports Backspace and Escape, and optional character echo is enabled by default.

| Input or mode | Meaning |
|---|---|
| `S` or `U` | Selects signed or unsigned 64-bit operand interpretation |
| `?` | Returns the banner and current mode |
| Decimal | Returns the product without leading zeros |
| Hexadecimal (`DECIMAL=0`) | Accepts 1–16 hex digits per operand without a `0x` prefix and returns 32 magnitude digits, with a minus sign for negative products |
| Invalid input | Returns `ERR` for malformed operands, values outside the selected range, or lines exceeding 48 characters |

The host interface is a 3.3 V USB-to-UART adapter on GPIO_0. `UART_RXD` is on JP1 pin 2 (`PIN_D3`), `UART_TXD` is on JP1 pin 4 (`PIN_C3`), and JP1 pin 12 is ground. The DE0-Nano USB port provides JTAG. The LEDs indicate receive and transmit activity, controller busy, rejected input, FIFO overrun, framing error, and the selected architecture. The [Terasic DE0-Nano User Manual](https://www.ti.com/lit/ug/tidu737/tidu737.pdf#page=18) shows the GPIO header orientation.

## Timing and resource results

The timing experiment kept the operand-to-result multicycle exceptions commented out in the [SDC](integer_multiplier_uart.sdc), so TimeQuest evaluated the datapath against a single-cycle requirement. Quartus Prime Lite 22.1std fitted the four designs with a 53.805 ns constraint. TimeQuest then swept **30–60 ns** in **0.5 ns** steps with placement and routing fixed. The first common pass on that grid was 56.5 ns. The refined crossing was **56.108 ns (17.823 MHz)**, where A1 reached zero worst-case slack. At 56.107 ns, A1 still had −0.001 ns slack.

![Worst-case timing slack from 30 to 60 ns, highlighting the 56.108 ns common-pass threshold](docs/timing-sweep-30-60ns.png)

| Architecture | Total logic elements | Multiplier logic cells | Worst setup slack at 56.108 ns | Worst slack at 56.108 ns | Minimum reported Fmax |
|---|---:|---:|---:|---:|---:|
| A1 | 13,622 (61.03%) | 11,494 | 0.000 ns | 0.000 ns | 17.82 MHz |
| A2 | 13,404 (60.05%) | 11,145 | +29.688 ns | +0.185 ns | 37.85 MHz |
| A3 | 14,326 (64.18%) | 12,226 | +1.843 ns | +0.163 ns | 18.43 MHz |
| A4 | 14,263 (63.90%) | 12,003 | +30.603 ns | +0.154 ns | 39.21 MHz |

Each design used 1,086 registers, 12 I/O pins, and two M9K blocks holding 768 bits. All four used zero embedded multipliers and PLLs. **A2 used the fewest logic elements. A4 had the highest reported Fmax for this set of fits.** Earlier fits built with a 35 ns constraint reached a common pass at 53.805 ns. The change illustrates how placement and routing affect post-fit timing.

At a shared clock and cycle count, all four architectures have the same controller-level multiplication wait. A performance comparison at individual clock rates depends on each architecture's shortest timing-clean period. End-to-end UART latency also includes serial transfer, parsing, and result formatting.

## Verification

[`tb_core_check.sv`](tb/tb_core_check.sv) checks each multiplier against SystemVerilog multiplication using 684 directed, walking-one, and pseudorandom vectors. [`tb_uart_multiplier.sv`](tb/tb_uart_multiplier.sv) exercises command and reply behavior through the serial pins. Earlier project notes record passing core checks for A1–A4 and fast-baud serial simulation for A2 with echo enabled and disabled.

All four architectures completed Quartus synthesis and fitting. The timing and resource results describe the FPGA builds and TimeQuest analyses. Physical board results have yet to be recorded.
