
module multiplier_A2 (
    input  logic [63:0]  A,
    input  logic [63:0]  B,
    output logic [127:0] C
);

    logic [127:0] pp [0:32];
    logic [127:0] row_sum;
    logic [127:0] row_carry;

    booth_radix4_pp u_booth (
        .A  (A),
        .B  (B),
        .pp (pp)
    );

    wallace_reduction u_wallace (
        .pp        (pp),
        .row_sum   (row_sum),
        .row_carry (row_carry)
    );

    assign C = row_sum + row_carry;

endmodule
