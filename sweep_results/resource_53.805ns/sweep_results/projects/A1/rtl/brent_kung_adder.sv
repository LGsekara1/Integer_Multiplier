module brent_kung_adder #(
    parameter integer WIDTH = 128
) (
    input  logic [WIDTH-1:0] A,
    input  logic [WIDTH-1:0] B,
    input  logic             Cin,

    output logic [WIDTH-1:0] Sum,
    output logic             Cout
);

    localparam integer LEVELS = $clog2(WIDTH);

    logic [WIDTH-1:0] P [0:LEVELS];
    logic [WIDTH-1:0] G [0:LEVELS];

    logic [WIDTH-1:0] C;

    integer level;
    integer i;
    integer distance;

    always_comb begin

        // Initial propagate and generate signals.
        P[0] = A ^ B;
        G[0] = A & B;

        // Initialize all prefix levels.
        for (level = 1; level <= LEVELS; level = level + 1) begin
            P[level] = P[level-1];
            G[level] = G[level-1];
        end

        // ------------------------------------------------
        // Brent-Kung up-sweep.
        // ------------------------------------------------

        for (level = 1; level <= LEVELS; level = level + 1) begin

            distance = 2**(level-1);

            for (i = 0; i < WIDTH; i = i + 1) begin

                if (((i + 1) % (2*distance)) == 0) begin

                    G[level][i] =
                        G[level-1][i] |
                        (P[level-1][i] &
                         G[level-1][i-distance]);

                    P[level][i] =
                        P[level-1][i] &
                        P[level-1][i-distance];

                end
                else begin
                    G[level][i] = G[level-1][i];
                    P[level][i] = P[level-1][i];
                end

            end
        end

        // ------------------------------------------------
        // Down-sweep to compute the remaining prefixes.
        // ------------------------------------------------

        for (level = LEVELS-1; level >= 1; level = level - 1) begin
				 distance = 2**(level-1);

				 for (i = 0; i < WIDTH; i = i + 1) begin
					  if (((i + 1) % distance) == 0 &&
							((i + 1) % (2*distance)) != 0 &&
							(i - distance) >= 0) begin

							G[level][i] =
								 G[level][i] |
								 (P[level][i] &
								  G[level][i-distance]);

							P[level][i] =
								 P[level][i] &
								 P[level][i-distance];
					  end
				 end
			end


        // ------------------------------------------------
        // Carry generation and sum.
        // ------------------------------------------------

        C = '0;
        C[0] = Cin;

        for (i = 1; i < WIDTH; i = i + 1) begin
            C[i] = G[LEVELS][i-1] |
                   (P[LEVELS][i-1] & C[i-1]);  // fixed carry chain
        end

        Sum = P[0] ^ C;

        Cout = G[LEVELS][WIDTH-1] |
               (P[LEVELS][WIDTH-1] & C[WIDTH-1]); // fixed Cout

    end

endmodule
