// ---------------------------------------------------------------------------
// uart_tx : 8N1 UART transmitter
//
//  Handshake: a byte is accepted on any clock where `valid && ready`.
//  `ready` is high while the transmitter is idle.  txd is a registered output.
// ---------------------------------------------------------------------------
module uart_tx #(
    parameter int CLK_FREQ = 50_000_000,
    parameter int BAUD     = 115_200
) (
    input  logic       clk,
    input  logic       rst,        // synchronous, active high
    input  logic [7:0] data,
    input  logic       valid,
    output logic       ready,
    output logic       txd
);

    localparam int CLKS_PER_BIT = (CLK_FREQ + BAUD / 2) / BAUD;
    localparam int CW           = $clog2(CLKS_PER_BIT + 1);
    localparam logic [CW-1:0] FULL_M1 = CLKS_PER_BIT - 1;

    logic          active;
    logic [CW-1:0] cnt;
    logic [3:0]    bit_cnt;     // 0 = start bit on the wire, 1..8 = data, 9 = stop
    logic [8:0]    shreg;       // {stop, data[7:0]}, LSB leaves first

    assign ready = !active;

    always_ff @(posedge clk) begin
        if (rst) begin
            active  <= 1'b0;
            cnt     <= '0;
            bit_cnt <= '0;
            shreg   <= '1;
            txd     <= 1'b1;
        end else begin
            if (!active) begin
                txd <= 1'b1;
                if (valid) begin
                    active  <= 1'b1;
                    txd     <= 1'b0;             // start bit
                    shreg   <= {1'b1, data};
                    cnt     <= '0;
                    bit_cnt <= 4'd0;
                end
            end else begin
                if (cnt == FULL_M1) begin
                    cnt <= '0;
                    if (bit_cnt == 4'd9) begin
                        active <= 1'b0;          // stop bit finished
                    end else begin
                        txd     <= shreg[0];
                        shreg   <= {1'b1, shreg[8:1]}; // forwarding the data bits shreg[1:8] appended with a 1 at start for start bit
                        bit_cnt <= bit_cnt + 4'd1;
                    end
                end else begin
                    cnt <= cnt + 1'b1;
                end
            end
        end
    end

endmodule
