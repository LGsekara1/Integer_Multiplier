
module wallace_reduction (
    input  logic [127:0] pp [0:32],

    output logic [127:0] row_sum,
    output logic [127:0] row_carry
);

    localparam int NUM_PP = 33;
    localparam int WIDTH  = 128;
    localparam int STAGES = 8;

    // Number of active rows after each reduction stage.
    function automatic integer rows_at_stage(input integer stage_num);
        integer n;
        integer s;
        begin
            n = NUM_PP;

            for (s = 0; s < stage_num; s = s + 1) begin
                n = (n / 3) * 2 + (n % 3);
            end

            rows_at_stage = n;
        end
    endfunction

    // stage[0] contains the Booth partial products.
    // Each subsequent stage reduces the active row count.
    logic [WIDTH-1:0] stage [0:STAGES][0:NUM_PP-1];

    genvar i, s, k;

    // --------------------------------------------------
    // Stage 0: Load the Booth partial products
    // --------------------------------------------------

    generate
        for (i = 0; i < NUM_PP; i = i + 1) begin : LOAD_PP
            assign stage[0][i] = pp[i];
        end
    endgenerate

    // --------------------------------------------------
    // Wallace reduction stages
    // --------------------------------------------------

    generate
        for (s = 0; s < STAGES; s = s + 1) begin : WALLACE_STAGE

            localparam integer N_IN =
                rows_at_stage(s);

            localparam integer N_OUT =
                rows_at_stage(s + 1);

            localparam integer GROUPS =
                N_IN / 3;

            localparam integer COMPRESSED_ROWS =
                2 * GROUPS;

            for (k = 0; k < NUM_PP; k = k + 1) begin : ROW

                if (k < COMPRESSED_ROWS) begin : COMPRESSED

                    if ((k % 2) == 0) begin : SUM_ROW

                        // Three input rows -> sum row
                        assign stage[s+1][k] =
                            stage[s][(k/2)*3] ^
                            stage[s][(k/2)*3+1] ^
                            stage[s][(k/2)*3+2];

                    end
                    else begin : CARRY_ROW

                        // Three input rows -> carry row.
                        // Shift left by one to align bit weights.
                        assign stage[s+1][k] =
                            (
                                (stage[s][((k/2))*3] &
                                 stage[s][((k/2))*3+1])
                              |
                                (stage[s][((k/2))*3] &
                                 stage[s][((k/2))*3+2])
                              |
                                (stage[s][((k/2))*3+1] &
                                 stage[s][((k/2))*3+2])
                            ) << 1;

                    end

                end
                else if (k < N_OUT) begin : PASS_ROW

                    // Rows not included in a group of three
                    // pass unchanged to the next stage.
                    assign stage[s+1][k] =
                        stage[s][COMPRESSED_ROWS / 2 * 3
                                 + (k - COMPRESSED_ROWS)];

                end
                else begin : UNUSED_ROW

                    assign stage[s+1][k] = '0;

                end

            end
        end
    endgenerate

    // --------------------------------------------------
    // Final two rows
    // --------------------------------------------------

    assign row_sum   = stage[STAGES][0];
    assign row_carry = stage[STAGES][1];

endmodule
