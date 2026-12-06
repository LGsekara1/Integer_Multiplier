
module multiplier_A2 #(
    parameter int OPERAND_WIDTH = 64
) (
    input  logic [OPERAND_WIDTH-1:0]  A,
    input  logic [OPERAND_WIDTH-1:0]  B,
    output logic [2*OPERAND_WIDTH-1:0] C
);

    localparam int PRODUCT_WIDTH = 2 * OPERAND_WIDTH;
    localparam int NUM_PP = OPERAND_WIDTH / 2 + 1;

    logic [PRODUCT_WIDTH-1:0] pp [0:NUM_PP-1];
    logic [PRODUCT_WIDTH-1:0] row_sum;
    logic [PRODUCT_WIDTH-1:0] row_carry;

    booth_radix4_pp #(.OPERAND_WIDTH(OPERAND_WIDTH)) u_booth (
        .A  (A),
        .B  (B),
        .pp (pp)
    );

    wallace_reduction #(.WIDTH(PRODUCT_WIDTH), .NUM_PP(NUM_PP)) u_wallace (
        .pp        (pp),
        .row_sum   (row_sum),
        .row_carry (row_carry)
    );

    assign C = row_sum + row_carry;

endmodule
