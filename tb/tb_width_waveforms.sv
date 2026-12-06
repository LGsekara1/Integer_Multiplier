`timescale 1ns/1ps

module tb_width_waveforms #(
    parameter int ARCH = 1
);
    localparam int CLK_FREQ = 50_000_000;
    localparam int BAUD = 2_500_000;
    localparam time RESULT_HOLD = 600us;

    logic clk = 1'b0;
    logic reset_n = 1'b0;
    wire uart_to_fpga, uart_from_fpga;
    logic [7:0] host_tx_data = '0;
    logic host_tx_valid = 1'b0;
    wire host_tx_ready;
    wire [7:0] host_rx_data;
    wire host_rx_valid, host_frame_error;

    // Stable waveform signals for each completed UART transaction.
    wire [2:0] architecture = 3'(ARCH);
    logic [7:0] operand_width = '0;
    logic [127:0] operand_a = '0;
    logic [127:0] operand_b = '0;
    logic [255:0] expected_product = '0;
    logic [255:0] product = '0;
    logic product_valid = 1'b0;

    // Shorter buses keep the full result readable at a zoom that shows all cases.
    wire [63:0] product_word3 = product[255:192];
    wire [63:0] product_word2 = product[191:128];
    wire [63:0] product_word1 = product[127:64];
    wire [63:0] product_word0 = product[63:0];

    always #10 clk = ~clk;

    uart_multiplier_top #(
        .ARCH(ARCH), .CLK_FREQ(CLK_FREQ), .BAUD(BAUD),
        .ECHO(1'b0), .DECIMAL(1'b0), .SIGNED_DEFAULT(1'b0)
    ) dut (
        .CLOCK_50(clk), .RESET_N(reset_n),
        .UART_RXD(uart_to_fpga), .UART_TXD(uart_from_fpga), .LED()
    );

    uart_tx #(.CLK_FREQ(CLK_FREQ), .BAUD(BAUD)) host_tx (
        .clk(clk), .rst(!reset_n), .data(host_tx_data),
        .valid(host_tx_valid), .ready(host_tx_ready), .txd(uart_to_fpga)
    );

    uart_rx #(.CLK_FREQ(CLK_FREQ), .BAUD(BAUD)) host_rx (
        .clk(clk), .rst(!reset_n), .rxd(uart_from_fpga),
        .data(host_rx_data), .valid(host_rx_valid), .frame_err(host_frame_error)
    );

    always @(negedge clk)
        if (host_frame_error) $fatal(1, "Invalid UART stop bit from DUT");

    task automatic send_line(input string line);
        string framed;
        framed = {line, 8'h0D};
        for (int i = 0; i < framed.len(); i++) begin
            do @(negedge clk); while (!host_tx_ready);
            host_tx_data = framed.getc(i);
            host_tx_valid = 1'b1;
            @(negedge clk);
            host_tx_valid = 1'b0;
        end
    endtask

    task automatic read_line(output string line);
        line = "";
        forever begin
            do @(negedge clk); while (!host_rx_valid);
            if (host_rx_data == 8'h0D) begin
                do @(negedge clk); while (!host_rx_valid);
                if (host_rx_data !== 8'h0A)
                    $fatal(1, "Expected LF after CR");
                return;
            end
            line = {line, $sformatf("%c", host_rx_data)};
        end
    endtask

    task automatic show_multiply(input int width, input logic [127:0] a, b);
        string reply;
        logic [7:0] digit;
        logic [255:0] received;

        product_valid = 1'b0;
        operand_width = 8'(width);
        operand_a = a;
        operand_b = b;
        product = '0;
        expected_product = {128'b0, a} * {128'b0, b};

        send_line($sformatf("W %0d", width));
        read_line(reply);
        if (reply != $sformatf("Width: %0d", width))
            $fatal(1, "A%0d: W %0d replied '%s'", ARCH, width, reply);

        send_line($sformatf("%0h %0h", a, b));
        read_line(reply);
        if (reply.len() != width / 2)
            $fatal(1, "A%0d %0d-bit: unexpected result '%s'", ARCH, width, reply);

        received = '0;
        for (int i = 0; i < reply.len(); i++) begin
            digit = reply.getc(i);
            case (digit) inside
                [8'h30:8'h39]: received = {received[251:0], 4'(digit - 8'h30)};
                [8'h41:8'h46]: received = {received[251:0], 4'(digit - 8'h41 + 8'd10)};
                default: $fatal(1, "A%0d %0d-bit: non-hex digit in '%s'", ARCH, width, reply);
            endcase
        end

        product = received;
        if (product !== expected_product)
            $fatal(1, "A%0d %0d-bit: expected %0h, got %s", ARCH, width, expected_product, reply);
        product_valid = 1'b1;
        $display("A%0d %3d-bit: 0x%0h * 0x%0h = 0x%s", ARCH, width, a, b, reply);
        #RESULT_HOLD;
    endtask

    initial begin
        string reply;
        repeat (8) @(negedge clk);
        reset_n = 1'b1;

        read_line(reply);
        if (reply != $sformatf("UART multiplier A%0d ready", ARCH))
            $fatal(1, "Unexpected startup banner '%s'", reply);
        repeat (4) read_line(reply);
        if (reply != "Width: 128")
            $fatal(1, "Unexpected reset width '%s'", reply);

        show_multiply(8,   128'hFF, 128'h81);
        show_multiply(16,  128'hFFFF, 128'h8001);
        show_multiply(32,  128'hFFFF_FFFF, 128'h8000_0001);
        show_multiply(64,  128'hFFFF_FFFF_FFFF_FFFF, 128'h8000_0000_0000_0001);
        show_multiply(128, 128'hFEDC_BA98_7654_3210_0123_4567_89AB_CDEF,
                          128'h8123_4567_89AB_CDEF_FEDC_BA98_7654_3211);
        $display("A%0d: all five runtime widths matched the reference", ARCH);
        $finish;
    end

    initial begin
        #20ms;
        $fatal(1, "Timeout waiting for A%0d %0d-bit UART transaction", ARCH, operand_width);
    end
endmodule
