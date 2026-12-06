// ---------------------------------------------------------------------------
// uart_multiplier_top : DE0-Nano top level
//
//  The multiplier has no pins any more: operands go in and the product comes
//  out over a 115200 8N1 serial link on two GPIO_0 pins, which you connect to
//  a 3.3 V USB-to-UART adapter (FT232 / CP2102 / CH340).  The PC then shows
//  the adapter as a COM port.
//
//  ARCH selects which multiplier is built into the FPGA:
//      1 = multiplier_A1  Booth + Wallace + Brent-Kung
//      2 = multiplier_A2  Booth + Wallace + '+'
//      3 = multiplier_A3  Booth + Dadda   + Brent-Kung
//      4 = multiplier_A4  Booth + Dadda   + '+'
//
//  OPERAND_WIDTH selects the reset precision. UART commands change it at runtime.
//
//  LEDs:  0 RX activity      1 TX activity     2 controller busy
//         3 last line = ERR  4 RX FIFO overrun (sticky)
//         5 framing error (sticky)   7:6 = ARCH-1 in binary
// ---------------------------------------------------------------------------
module uart_multiplier_top #(
    parameter int ARCH        = 1,
    parameter int CLK_FREQ    = 50_000_000,
    parameter int BAUD        = 115_200,
    parameter int MULT_CYCLES = 32,            // keep equal to MULT_CYCLES in the .sdc (cycles to wait for the multiplier to settle)
    parameter bit ECHO        = 1'b1,
    parameter bit DECIMAL     = 1'b1,              // 1: decimal I/O, 0: hex I/O
    parameter bit SIGNED_DEFAULT = 1'b0,           // mode after reset: 1 signed, 0 unsigned
    parameter int OPERAND_WIDTH = 128
) (
    input  logic       CLOCK_50,
    input  logic       RESET_N,                // KEY0, active low
    input  logic       UART_RXD,               // from adapter TXD
    output logic       UART_TXD,               // to   adapter RXD
    output logic [7:0] LED
);

    // -----------------------------------------------------------------------
    // Reset: asynchronous assert, synchronous release
    // -----------------------------------------------------------------------
    logic [2:0] rst_sync;
    logic       rst;

    always_ff @(posedge CLOCK_50 or negedge RESET_N) begin
        if (!RESET_N) rst_sync <= 3'b000;
        else          rst_sync <= {rst_sync[1:0], 1'b1};
    end
    assign rst = ~rst_sync[2];

    // -----------------------------------------------------------------------
    // UART + FIFOs
    // -----------------------------------------------------------------------
    logic [7:0] rx_byte;
    logic       rx_valid, rx_ferr;

    uart_rx #(.CLK_FREQ(CLK_FREQ), .BAUD(BAUD)) u_rx (
        .clk       (CLOCK_50),
        .rst       (rst),
        .rxd       (UART_RXD),
        .data      (rx_byte),
        .valid     (rx_valid),
        .frame_err (rx_ferr)
    );

    logic [7:0] rxf_data;
    logic       rxf_empty, rxf_full, rxf_overflow, rxf_rd;

    sync_fifo #(.WIDTH(8), .DEPTH(32)) u_rx_fifo (
        .clk      (CLOCK_50),
        .rst      (rst),
        .wr_en    (rx_valid),
        .wr_data  (rx_byte),
        .full     (rxf_full),
        .rd_en    (rxf_rd),
        .rd_data  (rxf_data),
        .empty    (rxf_empty),
        .overflow (rxf_overflow)
    );

    logic [7:0] txf_in, txf_out;
    logic       txf_wr, txf_full, txf_empty, txf_overflow, txf_rd;

    sync_fifo #(.WIDTH(8), .DEPTH(64)) u_tx_fifo (
        .clk      (CLOCK_50),
        .rst      (rst),
        .wr_en    (txf_wr),
        .wr_data  (txf_in),
        .full     (txf_full),
        .rd_en    (txf_rd),
        .rd_data  (txf_out),
        .empty    (txf_empty),
        .overflow (txf_overflow)
    );

    logic tx_ready, tx_start;

    assign tx_start = !txf_empty && tx_ready;
    assign txf_rd   = tx_start;

    uart_tx #(.CLK_FREQ(CLK_FREQ), .BAUD(BAUD)) u_tx (
        .clk   (CLOCK_50),
        .rst   (rst),
        .data  (txf_out),
        .valid (tx_start),
        .ready (tx_ready),
        .txd   (UART_TXD)
    );

    // -----------------------------------------------------------------------
    // Controller + multiplier
    // -----------------------------------------------------------------------
    logic [63:0] mult_a, mult_b;
    logic [127:0] mult_c;
    logic         ctrl_busy, line_err;

    uart_mult_ctrl #(
        .ARCH        (ARCH),
        .OPERAND_WIDTH (OPERAND_WIDTH),
        .MULT_CYCLES (MULT_CYCLES),
        .ECHO        (ECHO),
        .DECIMAL     (DECIMAL),
        .SIGNED_DEFAULT (SIGNED_DEFAULT)
    ) u_ctrl (
        .clk      (CLOCK_50),
        .rst      (rst),
        .rx_data  (rxf_data),
        .rx_empty (rxf_empty),
        .rx_rd    (rxf_rd),
        .tx_data  (txf_in),
        .tx_wr    (txf_wr),
        .tx_full  (txf_full),
        .mult_a   (mult_a),
        .mult_b   (mult_b),
        .mult_c   (mult_c),
        .busy     (ctrl_busy),
        .line_err (line_err)
    );

    generate
        if (OPERAND_WIDTH != 8 && OPERAND_WIDTH != 16 && OPERAND_WIDTH != 32 &&
            OPERAND_WIDTH != 64 && OPERAND_WIDTH != 128) begin : G_BAD_WIDTH
            ERROR_OPERAND_WIDTH_must_be_8_16_32_64_or_128 u_bad ();
        end
        if (ARCH == 1) begin : G_A1
            multiplier_A1 #(.OPERAND_WIDTH(64)) u_mult (.A(mult_a), .B(mult_b), .C(mult_c));
        end else if (ARCH == 2) begin : G_A2
            multiplier_A2 #(.OPERAND_WIDTH(64)) u_mult (.A(mult_a), .B(mult_b), .C(mult_c));
        end else if (ARCH == 3) begin : G_A3
            multiplier_A3 #(.OPERAND_WIDTH(64)) u_mult (.A(mult_a), .B(mult_b), .C(mult_c));
        end else if (ARCH == 4) begin : G_A4
            multiplier_A4 #(.OPERAND_WIDTH(64)) u_mult (.A(mult_a), .B(mult_b), .C(mult_c));
        end else begin : G_BAD
            // Deliberately undefined module: elaboration fails with a clear name.
            ERROR_ARCH_parameter_must_be_1_to_4 u_bad ();
        end
    endgenerate

    // -----------------------------------------------------------------------
    // Status LEDs
    // -----------------------------------------------------------------------
    localparam int STRETCH = CLK_FREQ / 20;               // 50 ms
    localparam int SW      = $clog2(STRETCH + 1);
    localparam logic [SW-1:0] STRETCH_V = STRETCH;

    logic [SW-1:0] rx_act, tx_act, busy_act;
    logic ovf_sticky, ferr_sticky;

    always_ff @(posedge CLOCK_50) begin
        if (rst) begin
            rx_act      <= '0;
            tx_act      <= '0;
            busy_act    <= '0;
            ovf_sticky  <= 1'b0;
            ferr_sticky <= 1'b0;
        end else begin
            if (rx_valid)           rx_act   <= STRETCH_V;
            else if (rx_act != 0)   rx_act   <= rx_act - 1'b1;

            if (tx_start)           tx_act   <= STRETCH_V;
            else if (tx_act != 0)   tx_act   <= tx_act - 1'b1;

            if (ctrl_busy)          busy_act <= STRETCH_V;
            else if (busy_act != 0) busy_act <= busy_act - 1'b1;

            if (rxf_overflow)    ovf_sticky  <= 1'b1;
            if (rx_ferr)         ferr_sticky <= 1'b1;
        end
    end

    localparam logic [1:0] ARCH_CODE = ARCH - 1;

    assign LED[0] = (rx_act   != 0);
    assign LED[1] = (tx_act   != 0);
    assign LED[2] = (busy_act != 0);
    assign LED[3] = line_err;
    assign LED[4] = ovf_sticky;
    assign LED[5] = ferr_sticky;
    assign LED[6] = ARCH_CODE[0];
    assign LED[7] = ARCH_CODE[1];

endmodule
