`timescale 1ns/1ps
// Quick core-level regression for multiplier_A1..A4 (select with +define+ARCH_N)
module tb_core_check;
`ifndef ARCH_N
  `define ARCH_N 1
`endif
    logic [63:0]  A, B;
    logic [127:0] C;
    logic [127:0] expected;
    logic [63:0]  rng;
    logic [63:0]  pat [0:15];
    integer i, j, errors, tests;

    multiplier_A ARCH_N `dut (.A(A), .B(B), .C(C));

    function automatic [63:0] nxt(input [63:0] x);
        reg [63:0] y;
        begin
            y = x; y = y ^ (y << 13); y = y ^ (y >> 7); y = y ^ (y << 17);
            nxt = y;
        end
    endfunction

    task automatic chk(input [63:0] a, input [63:0] b);
        begin
            A = a; B = b;
            expected = {64'b0, a} * {64'b0, b};
            #1; #1;   // two steps: Verilator settles big comb nets one step late
            tests = tests + 1;
            if (C !== expected) begin
                errors = errors + 1;
                if (errors < 5)
                    $display("FAIL A%0d: A=%h B=%h exp=%h got=%h", `ARCH_N, a, b, expected, C);
            end
        end
    endtask

    initial begin
        errors = 0; tests = 0; rng = 64'h1234_5678_ABCD_EF01;
        pat[0]=64'h0; pat[1]=64'h1; pat[2]=64'h2; pat[3]=64'h3; pat[4]=64'hF;
        pat[5]=64'h0000_0000_FFFF_FFFF; pat[6]=64'h0000_0001_0000_0000;
        pat[7]=64'h7FFF_FFFF_FFFF_FFFF; pat[8]=64'h8000_0000_0000_0000;
        pat[9]=64'h8000_0000_0000_0001; pat[10]=64'hFFFF_FFFF_FFFF_FFFF;
        pat[11]=64'hAAAA_AAAA_AAAA_AAAA; pat[12]=64'h5555_5555_5555_5555;
        pat[13]=64'hFFFF_0000_FFFF_0000; pat[14]=64'h0000_FFFF_0000_FFFF;
        pat[15]=64'hC000_0000_0000_0000;
        for (i = 0; i < 16; i = i + 1)
            for (j = 0; j < 16; j = j + 1)
                chk(pat[i], pat[j]);
        for (i = 0; i < 64; i = i + 1) begin
            chk(64'h1 << i, 64'hFFFF_FFFF_FFFF_FFFF);
            chk(64'hFFFF_FFFF_FFFF_FFFF, 64'h1 << i);
        end
        for (i = 0; i < 300; i = i + 1) begin
            rng = nxt(rng); A = rng;
            rng = nxt(rng); B = rng;
            chk(A, B);
        end
        if (errors == 0) $display("CORE A%0d PASS (%0d tests)", `ARCH_N, tests);
        else             $display("CORE A%0d FAIL (%0d of %0d)", `ARCH_N, errors, tests);
        $finish;
    end
endmodule
