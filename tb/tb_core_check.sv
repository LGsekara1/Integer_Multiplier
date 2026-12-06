
`timescale 1ns/1ps

module tb_core_check;

    localparam int CORE_WIDTH = 64;

    logic [63:0]  A, B;
    logic [127:0] C;
    logic [127:0] expected;
    logic [63:0]  rng;
    logic [63:0]  pat [0:15];

    integer i, j, errors, tests;

    // ========================================================
    // Architecture selection
    // ========================================================

    `ifdef ARCH_1
        localparam integer ARCH_ID = 1;
        multiplier_A1 #(.OPERAND_WIDTH(CORE_WIDTH)) dut (.A(A), .B(B), .C(C));

    `elsif ARCH_2
        localparam integer ARCH_ID = 2;
        multiplier_A2 #(.OPERAND_WIDTH(CORE_WIDTH)) dut (.A(A), .B(B), .C(C));

    `elsif ARCH_3
        localparam integer ARCH_ID = 3;
        multiplier_A3 #(.OPERAND_WIDTH(CORE_WIDTH)) dut (.A(A), .B(B), .C(C));

    `elsif ARCH_4
        localparam integer ARCH_ID = 4;
        multiplier_A4 #(.OPERAND_WIDTH(CORE_WIDTH)) dut (.A(A), .B(B), .C(C));

    `else
        // Match the top level when no architecture macro is selected.
        localparam integer ARCH_ID = 1;
        multiplier_A1 #(.OPERAND_WIDTH(CORE_WIDTH)) dut (.A(A), .B(B), .C(C));

    `endif

    // ========================================================
    // Pseudo-random number generator
    // ========================================================

    function automatic [63:0] nxt(input [63:0] x);
        reg [63:0] y;
        begin
            y = x;
            y = y ^ (y << 13);
            y = y ^ (y >> 7);
            y = y ^ (y << 17);
            nxt = y;
        end
    endfunction

    // ========================================================
    // Self-checking test task
    // ========================================================

    task automatic chk(
        input [63:0] a,
        input [63:0] b
    );
        begin
            A = a;
            B = b;

            expected = {64'b0, a} * {64'b0, b};

            #2;

            tests = tests + 1;

            if (C !== expected) begin
                errors = errors + 1;

                if (errors <= 5)
                    $display(
                        "FAIL A%0d: A=%h B=%h exp=%h got=%h",
                        ARCH_ID, a, b, expected, C
                    );
            end
        end
    endtask

    // ========================================================
    // Test sequence
    // ========================================================

    initial begin

        errors = 0;
        tests  = 0;
        rng    = 64'h1234_5678_ABCD_EF01;

        $display("========================================");
        $display("Testing multiplier architecture A%0d", ARCH_ID);
        $display("========================================");

        pat[0]  = 64'h0000_0000_0000_0000;
        pat[1]  = 64'h0000_0000_0000_0001;
        pat[2]  = 64'h0000_0000_0000_0002;
        pat[3]  = 64'h0000_0000_0000_0003;
        pat[4]  = 64'h0000_0000_0000_000F;
        pat[5]  = 64'h0000_0000_FFFF_FFFF;
        pat[6]  = 64'h0000_0001_0000_0000;
        pat[7]  = 64'h7FFF_FFFF_FFFF_FFFF;
        pat[8]  = 64'h8000_0000_0000_0000;
        pat[9]  = 64'h8000_0000_0000_0001;
        pat[10] = 64'hFFFF_FFFF_FFFF_FFFF;
        pat[11] = 64'hAAAA_AAAA_AAAA_AAAA;
        pat[12] = 64'h5555_5555_5555_5555;
        pat[13] = 64'hFFFF_0000_FFFF_0000;
        pat[14] = 64'h0000_FFFF_0000_FFFF;
        pat[15] = 64'hC000_0000_0000_0000;

        // Test 1: Directed corner cases
        for (i = 0; i < 16; i = i + 1)
            for (j = 0; j < 16; j = j + 1)
                chk(pat[i], pat[j]);

        // Test 2: Walking-one patterns
        for (i = 0; i < 64; i = i + 1) begin
            chk(64'h1 << i, 64'hFFFF_FFFF_FFFF_FFFF);
            chk(64'hFFFF_FFFF_FFFF_FFFF, 64'h1 << i);
        end

        // Zero-extended input limits for the narrower UART modes.
        for (int width = 8; width < CORE_WIDTH; width *= 2) begin
            logic [63:0] max_operand, high_bit;
            max_operand = {64{1'b1}} >> (CORE_WIDTH - width);
            high_bit = 64'd1 << (width - 1);
            chk(max_operand, max_operand);
            chk(max_operand, high_bit);
            chk(high_bit, max_operand);
        end

        // Test 3: Pseudo-random inputs
        for (i = 0; i < 300; i = i + 1) begin
            rng = nxt(rng);
            A = rng;

            rng = nxt(rng);
            B = rng;

            chk(A, B);
        end

        // Final results
        $display("========================================");

        if (errors == 0)
            $display("CORE A%0d PASS (%0d tests)",
                     ARCH_ID, tests);
        else
            $fatal(1, "CORE A%0d FAIL (%0d of %0d)",
                     ARCH_ID, errors, tests);

        $display("========================================");

        $finish;
    end

endmodule
