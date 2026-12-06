
module booth_radix4_pp #(
    parameter int OPERAND_WIDTH = 64
) (
    input  logic [OPERAND_WIDTH-1:0] A,
    input  logic [OPERAND_WIDTH-1:0] B,

    output logic [2*OPERAND_WIDTH-1:0] pp [0:OPERAND_WIDTH/2]
);

    // --------------------------------------------------
    // Parameters
    // --------------------------------------------------
    localparam int PP_WIDTH    = 2 * OPERAND_WIDTH;
    localparam int NUM_PP      = OPERAND_WIDTH / 2 + 1;
    localparam int BOOTH_WIDTH = OPERAND_WIDTH + 2;

    // --------------------------------------------------
    // Internal signals
    // --------------------------------------------------

    // Zero-extend unsigned A into a signed value with two extra bits.
    // This accommodates +2A and -2A safely.
    logic signed [BOOTH_WIDTH-1:0] a_ext;

    // Selected Booth multiple: 0, +A, -A, +2A, -2A
    logic signed [BOOTH_WIDTH-1:0] booth_value;

    // Sign-extended and shifted partial product
    logic signed [PP_WIDTH-1:0] pp_temp;

    // Booth recoding window
    logic [2:0] booth_bits;

    integer i;

    // --------------------------------------------------
    // Radix-4 Modified Booth Partial-Product Generation
    // --------------------------------------------------
    always_comb begin

        // Default assignments
        a_ext      = $signed({2'b00, A});
        booth_value = '0;
        pp_temp     = '0;
        booth_bits  = '0;

        for (i = 0; i < NUM_PP; i = i + 1) begin

            // ------------------------------------------
            // Step 1: Select the 3-bit Booth group
            // ------------------------------------------
            //
            // Group 0: {B[1], B[0], 0}
            // Interior groups: {B[2i+1], B[2i], B[2i-1]}
            // The extra top group corrects the unsigned weight of the MSB.

            if (i == 0) begin
                booth_bits = {B[1:0], 1'b0};
            end
            else if (i == NUM_PP - 1) begin
                booth_bits = {2'b00, B[OPERAND_WIDTH-1]};
            end
            else begin
                booth_bits = {
                    B[2*i+1],
                    B[2*i],
                    B[2*i-1]
                };
            end

            // ------------------------------------------
            // Step 2: Booth recoding
            // ------------------------------------------
            //
            // 000 ->  0
            // 001 -> +A
            // 010 -> +A
            // 011 -> +2A
            // 100 -> -2A
            // 101 -> -A
            // 110 -> -A
            // 111 ->  0

            case (booth_bits)

                3'b000,
                3'b111: booth_value = '0;

                3'b001,
                3'b010: booth_value = a_ext;

                3'b011: booth_value = a_ext <<< 1;

                3'b100: booth_value = -(a_ext <<< 1);

                3'b101,
                3'b110: booth_value = -a_ext;

                default: booth_value = '0;

            endcase

            // ------------------------------------------
            // Step 3: Sign-extend to the product width
            // ------------------------------------------

            pp_temp = {
                {(PP_WIDTH-BOOTH_WIDTH){booth_value[BOOTH_WIDTH-1]}},
                booth_value
            };

            // ------------------------------------------
            // Step 4: Apply radix-4 positional weight
            // ------------------------------------------
            //
            // PP[i] = booth_value * 2^(2i)

            pp[i] = pp_temp << (2*i);

        end
    end

endmodule
