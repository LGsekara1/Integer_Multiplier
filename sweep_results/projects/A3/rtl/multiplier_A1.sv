
module multiplier_A1 (
    input  logic [63:0]  A,
    input  logic [63:0]  B,
    output logic [127:0] C
);

    logic [127:0] pp [0:32];
    logic [127:0] row_sum;
    logic [127:0] row_carry;

    booth_radix4_pp u_booth (
        .A      (A),
        .B      (B),
        .pp     (pp)
    );

    wallace_reduction u_wallace (
        .pp        (pp),
        .row_sum   (row_sum),
        .row_carry (row_carry)
    );

    brent_kung_adder #(
        .WIDTH(128)
    ) u_final_adder (
        .A    (row_sum),
        .B    (row_carry),
        .Cin  (1'b0),
        .Sum  (C),
        .Cout ()
    );

endmodule
