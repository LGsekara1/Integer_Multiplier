// ---------------------------------------------------------------------------
// dadda_reduction : 33 partial-product rows -> 2 rows (Dadda tree)
//
//  Structural / generate-based version.  The reduction plan (how many full
//  adders and half adders every column gets in every stage) is computed once
//  at elaboration time by a constant function, then the adders are
//  instantiated with generate loops.  This elaborates in seconds in Quartus,
//  unlike a behavioural version that copies a huge bit heap in nested loops.
//
//  Dadda rules used:
//    * stage target heights 28, 19, 13, 9, 6, 4, 3, 2
//    * columns are planned LSB -> MSB; carries coming from the column to the
//      right in the SAME stage count towards the height of this column
//    * adders only consume bits that existed at the START of the stage, so a
//      carry never feeds an adder of the same stage (no ripple across columns)
//    * carries out of bit 127 are dropped (result is modulo 2^128)
// ---------------------------------------------------------------------------
module dadda_reduction (
    input  logic [127:0] pp [0:32],

    output logic [127:0] row_sum,
    output logic [127:0] row_carry
);

    localparam integer WIDTH  = 128;
    localparam integer NUM_PP = 33;
    localparam integer STAGES = 8;
    localparam integer MAXH   = 40;       // >= tallest column at any stage

    // ------------------------------------------------------------------
    // Elaboration-time plan
    // ------------------------------------------------------------------
    function automatic integer target_of(input integer s);
        begin
            case (s)
                0:       target_of = 28;
                1:       target_of = 19;
                2:       target_of = 13;
                3:       target_of = 9;
                4:       target_of = 6;
                5:       target_of = 4;
                6:       target_of = 3;
                default: target_of = 2;
            endcase
        end
    endfunction

    // Tables (8 bits per entry): t = 0 height entering stage s, 1 = #full
    // adders, 2 = #half adders, indexed [t][s][column].  Entry for s = STAGES
    // holds the final heights.
    localparam integer PLAN_BITS = 3 * (STAGES + 1) * WIDTH * 8;

    function automatic [PLAN_BITS-1:0] build_plan(input integer unused);
        reg [PLAN_BITS-1:0] p;
        reg [WIDTH*8-1:0]   hin;
        reg [WIDTH*8-1:0]   hnx;
        integer s, c, h, cin, need, fa, ha, tgt;
        begin
            p   = {PLAN_BITS{1'b0}};
            hin = {WIDTH*8{1'b0}};
            hnx = {WIDTH*8{1'b0}};
            for (c = 0; c < WIDTH; c = c + 1)
                hin[c*8 +: 8] = NUM_PP;

            for (s = 0; s <= STAGES; s = s + 1) begin
                tgt = target_of(s);
                cin = 0;
                for (c = 0; c < WIDTH; c = c + 1) begin
                    h    = hin[c*8 +: 8];
                    need = h + cin - tgt;
                    if (need < 0) need = 0;
                    fa = need / 2;
                    ha = need % 2;
                    p[((0*(STAGES+1) + s)*WIDTH + c)*8 +: 8] = h;
                    p[((1*(STAGES+1) + s)*WIDTH + c)*8 +: 8] = fa;
                    p[((2*(STAGES+1) + s)*WIDTH + c)*8 +: 8] = ha;
                    hnx[c*8 +: 8] = h - 2*fa - ha + cin;
                    cin = fa + ha;
                end
                hin = hnx;
            end
            build_plan = p;
        end
    endfunction

    localparam [PLAN_BITS-1:0] PLAN = build_plan(0);

    function automatic integer pget(input integer t, input integer s, input integer c);
        begin
            pget = PLAN[((t*(STAGES+1) + s)*WIDTH + c)*8 +: 8];
        end
    endfunction

    // carries entering column c in stage s (from the column to the right)
    function automatic integer cin_of(input integer s, input integer c);
        begin
            if (c == 0) cin_of = 0;
            else        cin_of = pget(1, s, c-1) + pget(2, s, c-1);
        end
    endfunction

    // ------------------------------------------------------------------
    // Bit matrix: col[s][c][i] = i-th bit of column c entering stage s
    // ------------------------------------------------------------------
    wire [MAXH-1:0] col   [0:STAGES][0:WIDTH-1];
    wire [MAXH-1:0] sum_w [0:STAGES-1][0:WIDTH-1];   // adder sums of a column
    wire [MAXH-1:0] car_w [0:STAGES-1][0:WIDTH-1];   // adder carries of a column

    genvar s, c, i, k;

    generate
        // Stage 0 input: the Booth partial products
        for (c = 0; c < WIDTH; c = c + 1) begin : LOAD
            for (i = 0; i < MAXH; i = i + 1) begin : BIT
                if (i < NUM_PP) begin : PPB
                    assign col[0][c][i] = pp[i][c];
                end else begin : ZERO
                    assign col[0][c][i] = 1'b0;
                end
            end
        end

        for (s = 0; s < STAGES; s = s + 1) begin : ST
            for (c = 0; c < WIDTH; c = c + 1) begin : COL

                localparam integer HIN  = pget(0, s, c);
                localparam integer NFA  = pget(1, s, c);
                localparam integer NHA  = pget(2, s, c);
                localparam integer CIN  = cin_of(s, c);
                localparam integer NADD = NFA + NHA;
                localparam integer PASS = HIN - 3*NFA - 2*NHA;
                localparam integer HOUT = HIN - 2*NFA - NHA + CIN;

                if (PASS < 0 || HOUT > MAXH) begin : BAD_PLAN
                    ERROR_dadda_plan_is_not_feasible u_bad ();
                end

                // Full adders: consume input bits 3k, 3k+1, 3k+2
                for (k = 0; k < NFA; k = k + 1) begin : FA
                    wire x  = col[s][c][3*k];
                    wire y  = col[s][c][3*k+1];
                    wire z  = col[s][c][3*k+2];
                    assign sum_w[s][c][k] = x ^ y ^ z;
                    assign car_w[s][c][k] = (x & y) | (x & z) | (y & z);
                end

                // Half adder (at most one per column per stage)
                if (NHA == 1) begin : HA
                    wire x = col[s][c][3*NFA];
                    wire y = col[s][c][3*NFA+1];
                    assign sum_w[s][c][NFA] = x ^ y;
                    assign car_w[s][c][NFA] = x & y;
                end

                // Unused upper bits of the adder vectors
                if (NADD < MAXH) begin : TIE
                    assign sum_w[s][c][MAXH-1:NADD] = {(MAXH-NADD){1'b0}};
                    assign car_w[s][c][MAXH-1:NADD] = {(MAXH-NADD){1'b0}};
                end

                // Output column, built from three slices:
                //   [adder sums][untouched bits][carries from column c-1]
                if (NADD > 0) begin : FROM_SUM
                    assign col[s+1][c][NADD-1:0] = sum_w[s][c][NADD-1:0];
                end
                if (PASS > 0) begin : FROM_PASS
                    assign col[s+1][c][NADD+PASS-1:NADD] = col[s][c][3*NFA + 2*NHA +: PASS];
                end
                if (CIN > 0) begin : FROM_CARRY
                    assign col[s+1][c][HOUT-1:NADD+PASS] = car_w[s][c-1][CIN-1:0];
                end
                if (HOUT < MAXH) begin : UNUSED
                    assign col[s+1][c][MAXH-1:HOUT] = {(MAXH-HOUT){1'b0}};
                end

            end
        end

        // Final two rows
        for (c = 0; c < WIDTH; c = c + 1) begin : FINAL
            localparam integer HF = pget(0, STAGES, c);

            if (HF > 2) begin : BAD_HEIGHT
                ERROR_dadda_final_height_exceeds_two u_bad ();
            end

            if (HF >= 1) begin : R0
                assign row_sum[c] = col[STAGES][c][0];
            end else begin : R0Z
                assign row_sum[c] = 1'b0;
            end

            if (HF >= 2) begin : R1
                assign row_carry[c] = col[STAGES][c][1];
            end else begin : R1Z
                assign row_carry[c] = 1'b0;
            end
        end
    endgenerate

endmodule
