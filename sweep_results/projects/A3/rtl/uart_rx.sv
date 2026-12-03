// ---------------------------------------------------------------------------
// uart_rx : 8N1 UART receiver
//
//  - 2-FF synchroniser on the asynchronous rxd input
//  - start bit is re-validated at its centre (rejects glitches)
//  - every following bit is sampled at its centre
//  - `valid` is a one-clock pulse, `data` is held until the next byte
//  - `frame_err` is a one-clock pulse when the stop bit was low; after a
//    framing error the receiver waits for the line to return high so a
//    break condition does not produce a stream of 0x00 bytes
// ---------------------------------------------------------------------------
module uart_rx #(
    parameter int CLK_FREQ = 50_000_000,
    parameter int BAUD     = 115_200
) (
    input  logic       clk,
    input  logic       rst,        // synchronous, active high
    input  logic       rxd,        // serial input, idle = 1
    output logic [7:0] data,
    output logic       valid,
    output logic       frame_err
);

    localparam int CLKS_PER_BIT = (CLK_FREQ + BAUD / 2) / BAUD;
    localparam int HALF_BIT     = CLKS_PER_BIT / 2;
    localparam int CW           = $clog2(CLKS_PER_BIT + 1);
    localparam logic [CW-1:0] HALF_M1 = HALF_BIT - 1;
    localparam logic [CW-1:0] FULL_M1 = CLKS_PER_BIT - 1;

    typedef enum logic [2:0] {R_IDLE, R_START, R_DATA, R_STOP, R_RECOVER} rx_state_t;

    rx_state_t     state;
    logic [1:0]    sync_q;
    logic          rxd_s;
    logic [CW-1:0] cnt;
    logic [2:0]    bit_idx;
    logic [7:0]    shreg;

    assign rxd_s = sync_q[1];

    always_ff @(posedge clk) begin
        if (rst) begin
            sync_q    <= 2'b11;
            state     <= R_IDLE;
            cnt       <= '0;
            bit_idx   <= '0;
            shreg     <= '0;
            data      <= '0;
            valid     <= 1'b0;
            frame_err <= 1'b0;
        end else begin
            sync_q    <= {sync_q[0], rxd};
            valid     <= 1'b0;
            frame_err <= 1'b0;

            case (state)

                R_IDLE: begin
                    cnt <= '0;
                    if (!rxd_s) state <= R_START;
                end

                // Wait half a bit, then confirm the start bit is still low.
                R_START: begin
                    if (cnt == HALF_M1) begin
                        cnt <= '0;
                        if (!rxd_s) begin
                            bit_idx <= '0;
                            state   <= R_DATA;
                        end else begin
                            state <= R_IDLE;          // glitch
                        end
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end

                // One sample per bit period, LSB first.
                R_DATA: begin
                    if (cnt == FULL_M1) begin
                        cnt     <= '0;
                        shreg   <= {rxd_s, shreg[7:1]};
                        bit_idx <= bit_idx + 3'd1;
                        if (bit_idx == 3'd7) state <= R_STOP;
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end

                // Centre of the stop bit.
                R_STOP: begin
                    if (cnt == FULL_M1) begin
                        cnt <= '0;
                        if (rxd_s) begin
                            data  <= shreg;
                            valid <= 1'b1;
                            state <= R_IDLE;
                        end else begin
                            frame_err <= 1'b1;
                            state     <= R_RECOVER;
                        end
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end

                R_RECOVER: begin
                    if (rxd_s) state <= R_IDLE;
                end

                default: state <= R_IDLE;
            endcase
        end
    end

endmodule
