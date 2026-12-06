
module multiplier_A1 #(
    parameter int OPERAND_WIDTH = 64
) (
    input  logic [OPERAND_WIDTH-1:0] A,
    input  logic [OPERAND_WIDTH-1:0] B,
    output logic [2*OPERAND_WIDTH-1:0] C
);

    localparam int PRODUCT_WIDTH = 2 * OPERAND_WIDTH;
    localparam int NUM_PP = OPERAND_WIDTH / 2 + 1;

    logic [PRODUCT_WIDTH-1:0] pp [0:NUM_PP-1];
    logic [PRODUCT_WIDTH-1:0] row_sum;
    logic [PRODUCT_WIDTH-1:0] row_carry;

    booth_radix4_pp #(.OPERAND_WIDTH(OPERAND_WIDTH)) u_booth (
        .A      (A),
        .B      (B),
        .pp     (pp)
    );

    wallace_reduction #(.WIDTH(PRODUCT_WIDTH), .NUM_PP(NUM_PP)) u_wallace (
        .pp        (pp),
        .row_sum   (row_sum),
        .row_carry (row_carry)
    );

    brent_kung_adder #(
        .WIDTH(PRODUCT_WIDTH)
    ) u_final_adder (
        .A    (row_sum),
        .B    (row_carry),
        .Cin  (1'b0),
        .Sum  (C),
        .Cout ()
    );

endmodule
