`timescale 1ps/1ps
// ---------------------------------------------------------------------------
// End-to-end testbench: talks to uart_multiplier_top ONLY through its serial
// pins, exactly like a PC terminal would.
//
//   +define+ARCH_N=1..4     which multiplier is built in (default 1)
//   +define+BAUD_TB=<baud>  default 2_500_000 (fast sim); use 115200 for real
//   +define+ECHO_TB=0|1     DUT ECHO parameter (default 1)
//   +define+DEC_TB=0|1      DUT DECIMAL parameter: 1 = decimal I/O (default), 0 = hex I/O
//   +define+SIGNED_TB=0|1   DUT SIGNED_DEFAULT (power-up mode, default 0 = unsigned)
//   +define+QUICK           small vector set (for the slow 115200 run)
// ---------------------------------------------------------------------------
`ifndef ARCH_N
  `define ARCH_N 1
`endif
`ifndef BAUD_TB
  `define BAUD_TB 2500000
`endif
`ifndef ECHO_TB
  `define ECHO_TB 1
`endif
`ifndef DEC_TB
  `define DEC_TB 1
`endif
`ifndef SIGNED_TB
  `define SIGNED_TB 0
`endif

module tb_uart_multiplier;

    localparam int CLK_FREQ     = 50_000_000;
    localparam int BAUD         = `BAUD_TB;
    localparam int ECHO         = `ECHO_TB;
    localparam int ARCH         = `ARCH_N;
    localparam bit DEC          = (`DEC_TB != 0);
    localparam bit SGN0         = (`SIGNED_TB != 0);
    localparam int RESET_WIDTH  = 128;
    bit            smode        = SGN0;      // expected signedness
    int            active_width = RESET_WIDTH;
    localparam int CLK_PS       = 20_000;
    localparam int CLKS_PER_BIT = (CLK_FREQ + BAUD / 2) / BAUD;
    localparam time NOM_BIT_PS  = time'(CLKS_PER_BIT) * CLK_PS;

    // ------------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------------
    logic       clk = 1'b0;
    logic       rst_n = 1'b0;
    logic       rxd = 1'b1;          // PC TX  -> FPGA RX
    wire        txd;                 // FPGA TX -> PC RX
    wire  [7:0] led;

    always #(CLK_PS/2) clk = ~clk;

    uart_multiplier_top #(
        .ARCH        (ARCH),
        .CLK_FREQ    (CLK_FREQ),
        .BAUD        (BAUD),
        .MULT_CYCLES (32),
        .ECHO        (ECHO != 0),
        .DECIMAL     (DEC),
        .SIGNED_DEFAULT (SGN0)
    ) dut (
        .CLOCK_50 (clk),
        .RESET_N  (rst_n),
        .UART_RXD (rxd),
        .UART_TXD (txd),
        .LED      (led)
    );

    // ------------------------------------------------------------------
    // Bookkeeping
    // ------------------------------------------------------------------
    integer errors = 0;
    integer tests  = 0;
    time tx_bit_ps = NOM_BIT_PS;        // bit time used when the TB transmits

    // ------------------------------------------------------------------
    // Serial monitor (PC receiver): collects every byte the FPGA sends
    // ------------------------------------------------------------------
    logic [7:0] rxbuf [0:16383];
    integer     rx_wr = 0;
    integer     rx_rd = 0;
    integer     stop_errors = 0;

    initial begin : serial_monitor
        logic [7:0] sh;
        #(5 * CLK_PS);                         // line is idle-high by now
        forever begin
            @(negedge txd);
            #(NOM_BIT_PS + NOM_BIT_PS / 2);    // centre of data bit 0
            for (int k = 0; k < 8; k++) begin
                sh[k] = txd;
                #(NOM_BIT_PS);
            end                                // now at centre of stop bit
            if (txd !== 1'b1) stop_errors++;
            rxbuf[rx_wr % 16384] = sh;
            rx_wr++;
        end
    end

    // ------------------------------------------------------------------
    // PC transmitter
    // ------------------------------------------------------------------
    task automatic send_byte(input logic [7:0] b);
        begin
            rxd = 1'b0;                  #(tx_bit_ps);
            for (int k = 0; k < 8; k++) begin
                rxd = b[k];              #(tx_bit_ps);
            end
            rxd = 1'b1;                  #(tx_bit_ps);
        end
    endtask

    task automatic send_str(input string s);
        begin
            for (int i = 0; i < s.len(); i++) send_byte(s.getc(i));
        end
    endtask

    // ------------------------------------------------------------------
    // Helpers for building expected text
    // ------------------------------------------------------------------
    function automatic string crlf();
        crlf = $sformatf("%c%c", 8'h0D, 8'h0A);
    endfunction

    function automatic string echo(input string s);
        echo = (ECHO != 0) ? s : "";
    endfunction

    function automatic string nl();
        nl = (ECHO != 0) ? crlf() : "";
    endfunction

    function automatic string unsigned_text(input logic [255:0] value);
        string text_value;
        if (DEC) return $sformatf("%0d", value);
        text_value = $sformatf("%0h", value);
        return text_value.toupper();
    endfunction

    function automatic string product_text(input logic [255:0] magnitude, input bit negative);
        string text_value;
        text_value = unsigned_text(magnitude);
        if (!DEC)
            while (text_value.len() < active_width / 2) text_value = {"0", text_value};
        if (negative) text_value = {"-", text_value};
        return {text_value, crlf()};
    endfunction

    function automatic string result(input logic [127:0] a, input logic [127:0] b);
        logic [255:0] product;
        product = {128'b0, a} * {128'b0, b};
        return product_text(product, 1'b0);
    endfunction

    function automatic string mode_line();
        string t;
        begin
            if (smode) t = "Mode: signed"; else t = "Mode: unsigned";
            mode_line = {t, crlf()};
        end
    endfunction

    // signed product printed as sign + magnitude
    function automatic string result_s(input logic signed [127:0] a, input logic signed [127:0] b);
        logic signed [255:0] product;
        product = 256'(a) * 256'(b);
        return product_text(product < 0 ? -product : product, product < 0);
    endfunction

    // The magnitude of the most negative operand still fits in 128 unsigned bits.
    function automatic string sline(input logic signed [127:0] a);
        logic [127:0] magnitude;
        magnitude = (a < 0) ? -a : a;
        if (a < 0) return {"-", unsigned_text(magnitude)};
        return unsigned_text(magnitude);
    endfunction

    function automatic string width_line();
        return {$sformatf("Width: %0d", active_width), crlf()};
    endfunction

    function automatic string banner();
        banner = {$sformatf("UART multiplier A%0d ready", ARCH), crlf(),
                  DEC ? "Usage: <decA> <decB> + Enter, e.g. 12 34"
                      : "Usage: <hexA> <hexB> + Enter, e.g. 7F 10", crlf(),
                  "W 8/16/32/64/128 = width, S = signed, U = unsigned, ? = help", crlf(),
                  mode_line(), width_line()};
    endfunction

    function automatic string err_str();
        err_str = {"ERR", crlf()};
    endfunction

    function automatic string esc(input string s);
        string o;
        begin
            o = "";
            for (int i = 0; i < s.len(); i++) begin
                if (s.getc(i) == 8'h0D)                    o = {o, "\\r"};
                else if (s.getc(i) == 8'h0A)               o = {o, "\\n"};
                else if (s.getc(i) < 8'h20 || s.getc(i) > 8'h7E)
                                                           o = {o, $sformatf("<%02X>", s.getc(i))};
                else                                       o = {o, $sformatf("%c", s.getc(i))};
            end
            esc = o;
        end
    endfunction

    // Wait for exactly s.len() more bytes from the FPGA and compare.
    task automatic expect_str(input string s, input string what);
        integer waited;
        integer limit;
        string  got;
        logic   ok;
        begin
            waited = 0;
            limit  = (s.len() + 40) * 12 + 4000;           // in bit times
            while ((rx_wr - rx_rd) < s.len() && waited < limit) begin
                #(NOM_BIT_PS);
                waited++;
            end
            got = "";
            ok  = 1'b1;
            for (int i = 0; i < s.len() && (rx_rd + i) < rx_wr; i++)
                got = {got, $sformatf("%c", rxbuf[(rx_rd + i) % 16384])};
            if (got != s) ok = 1'b0;
            tests++;
            if (!ok) begin
                errors++;
                $display("[%0t] FAIL %s\n    expected: %s\n    received: %s",
                         $time, what, esc(s), esc(got));
            end
            rx_rd = rx_rd + ((rx_wr - rx_rd < s.len()) ? (rx_wr - rx_rd) : s.len());
        end
    endtask

    // Let the FPGA finish anything it still wants to say, then assert silence.
    task automatic expect_silence(input string what);
        begin
            #(NOM_BIT_PS * 300);
            tests++;
            if (rx_wr != rx_rd) begin
                errors++;
                $display("[%0t] FAIL %s: %0d unexpected byte(s) received", $time, what, rx_wr - rx_rd);
                rx_rd = rx_wr;
            end
        end
    endtask

    // ------------------------------------------------------------------
    // One complete transaction: type "A B", press Enter, check echo + result
    // ------------------------------------------------------------------
    task automatic mult_line(input string line, input logic [127:0] a, input logic [127:0] b,
                             input string what);
        begin
            send_str(line);
            send_byte(8'h0D);
            expect_str({echo(line), nl(), result(a, b)}, what);
        end
    endtask

    task automatic mult_pair(input logic [127:0] a, input logic [127:0] b);
        string line;
        begin
            line = {unsigned_text(a), " ", unsigned_text(b)};
            mult_line(line, a, b, $sformatf("mult %s", line));
        end
    endtask

    task automatic mult_s(input logic signed [127:0] a, input logic signed [127:0] b);
        string line;
        begin
            line = {sline(a), " ", sline(b)};
            send_str(line);
            send_byte(8'h0D);
            expect_str({echo(line), nl(), result_s(a, b)}, {"signed mult ", line});
        end
    endtask

    // "S" / "U" command: expect the mode line back
    task automatic set_mode(input bit to_signed);
        begin
            smode = to_signed;
            send_str(to_signed ? "S" : "U");
            send_byte(8'h0D);
            expect_str({echo(to_signed ? "S" : "U"), nl(), mode_line()},
                       to_signed ? "switch to signed" : "switch to unsigned");
        end
    endtask

    task automatic set_width(input int new_width, input string command = "");
        if (command == "") command = $sformatf("W %0d", new_width);
        send_str(command);
        send_byte(8'h0D);
        active_width = new_width;
        expect_str({echo(command), nl(), width_line()}, $sformatf("select %0d-bit operands", new_width));
    endtask

    task automatic err_line(input string line, input string what);
        begin
            send_str(line);
            send_byte(8'h0D);
            expect_str({echo(line), nl(), err_str()}, what);
        end
    endtask

    task automatic check_width(input int width);
        logic [127:0] unsigned_max, sign_bit;
        logic signed [127:0] signed_min, signed_max;
        set_width(width);
        unsigned_max = {128{1'b1}} >> (128 - width);
        sign_bit = 128'd1 << (width - 1);
        signed_min = -$signed(sign_bit);
        signed_max = $signed(sign_bit - 1'b1);

        mult_pair(unsigned_max, unsigned_max);
        err_line({unsigned_text({1'b0, unsigned_max} + 129'd1), " 1"}, "unsigned overflow");

        set_mode(1'b1);
        mult_s(signed_min, signed_max);
        mult_s(signed_min, signed_min);
        err_line({unsigned_text(sign_bit), " 1"}, "signed positive overflow");
        err_line({"1 -", unsigned_text(sign_bit + 1'b1)}, "signed negative overflow");
        set_mode(1'b0);
    endtask

    function automatic [63:0] xorshift(input [63:0] x);
        reg [63:0] y;
        begin
            y = x; y = y ^ (y << 13); y = y ^ (y >> 7); y = y ^ (y << 17);
            xorshift = y;
        end
    endfunction

    // ------------------------------------------------------------------
    // Test sequence
    // ------------------------------------------------------------------
    logic [63:0] pat [0:15];
    logic [63:0] rng, ra, rb;
    logic signed [63:0] sv [0:11];
    string       s1, s2;
    integer      n_rand;

    initial begin
        pat[0]  = 64'h0000_0000_0000_0000;  pat[1]  = 64'h0000_0000_0000_0001;
        pat[2]  = 64'h0000_0000_0000_0002;  pat[3]  = 64'h0000_0000_0000_0003;
        pat[4]  = 64'h0000_0000_0000_000F;  pat[5]  = 64'h0000_0000_FFFF_FFFF;
        pat[6]  = 64'h0000_0001_0000_0000;  pat[7]  = 64'h7FFF_FFFF_FFFF_FFFF;
        pat[8]  = 64'h8000_0000_0000_0000;  pat[9]  = 64'h8000_0000_0000_0001;
        pat[10] = 64'hFFFF_FFFF_FFFF_FFFF;  pat[11] = 64'hAAAA_AAAA_AAAA_AAAA;
        pat[12] = 64'h5555_5555_5555_5555;  pat[13] = 64'hFFFF_0000_FFFF_0000;
        pat[14] = 64'h0000_FFFF_0000_FFFF;  pat[15] = 64'hC000_0000_0000_0000;
        rng = 64'h1234_5678_ABCD_EF01;

        // ---- reset -----------------------------------------------------
        rst_n = 1'b0;
        repeat (10) @(posedge clk);
        rst_n = 1'b1;
        expect_str(banner(), "banner after reset");
        if (SGN0) set_mode(1'b0);            // the unsigned tests below need unsigned mode
        mult_pair(128'h8000_0000_0000_0001_0000_0000_0000_0003,
                  128'h0000_0000_0000_0005_0000_0000_0000_0007);

        for (int width = 8; width <= RESET_WIDTH; width *= 2)
            check_width(width);

        set_width(8, "w8");
        set_width(16, {" ", 8'h09, "W", 8'h09, "16  "});
        err_line("W 7", "unsupported width");
        err_line("W", "missing width");
        err_line("W 1 6", "split width argument");
        err_line("W 1600", "width argument too long");
        err_line("W 16x", "trailing width argument characters");
        send_str("?"); send_byte(8'h0D);
        expect_str({echo("?"), nl(), banner()}, "invalid width commands preserve active width");
        mult_pair(16'hFFFF, 16'hFFFF);

        // Change width and immediately send an operand line.
        send_str("W 32"); send_byte(8'h0D);
        send_str("12 3"); send_byte(8'h0D);
        active_width = 32;
        expect_str({echo("W 32"), nl(), width_line(), echo("12 3"), nl(),
                    result(DEC ? 128'd12 : 128'h12, 128'd3)}, "pipelined width command and multiply");

        set_width(64);

        // ---- directed values -------------------------------------------
`ifdef QUICK
        mult_pair(64'h0, 64'h0);
        mult_pair(64'h1, 64'h1);
        mult_pair(64'hFFFF_FFFF_FFFF_FFFF, 64'hFFFF_FFFF_FFFF_FFFF);
        mult_pair(64'h8000_0000_0000_0001, 64'h8000_0000_0000_0001);
        mult_pair(64'hDEAD_BEEF_0BAD_F00D, 64'h0123_4567_89AB_CDEF);
`else
        for (int i = 0; i < 16; i++)
            for (int j = 0; j < 16; j++)
                mult_pair(pat[i], pat[j]);

        for (int i = 0; i < 64; i++) begin
            mult_pair(64'h1 << i, 64'hFFFF_FFFF_FFFF_FFFF);
            mult_pair(64'hFFFF_FFFF_FFFF_FFFF, 64'h1 << i);
        end

        n_rand = 200;
        for (int i = 0; i < n_rand; i++) begin
            rng = xorshift(rng); ra = rng;
            rng = xorshift(rng); rb = rng;
            // vary operand length so short operands are covered too
            ra = ra >> ((i * 7) % 60);
            rb = rb >> ((i * 13) % 60);
            mult_pair(ra, rb);
        end
`endif

        // ---- input format variations -----------------------------------
        if (DEC) begin
            mult_line("  255   16  ",                 64'd255, 64'd16, "leading/trailing/multiple spaces");
            mult_line("65535,43981",                  64'd65535, 64'd43981, "comma separator");
            mult_line("3*4",                           64'h3,  64'h4,  "star separator");
            mult_line("0000000000000000000005 0000000000000000000007", 64'h5, 64'h7, "22 digit operands with leading zeros");
            mult_line({"7", 8'h09, "9"},               64'h7,  64'h9,  "tab separator");
            mult_line("18446744073709551615 18446744073709551615", 64'hFFFF_FFFF_FFFF_FFFF, 64'hFFFF_FFFF_FFFF_FFFF, "max * max (20 digits each)");
            mult_line("18446744073709551615 1",        64'hFFFF_FFFF_FFFF_FFFF, 64'h1, "max * 1");
            mult_line("0 0",                           64'h0, 64'h0, "zero product prints a single 0");
            mult_line("0 18446744073709551615",        64'h0, 64'hFFFF_FFFF_FFFF_FFFF, "zero * max");
            mult_line("9223372036854775808 2",         64'h8000_0000_0000_0000, 64'h2, "2^63 * 2 = 2^64");
            // digit-count boundaries of the product: 10^i * 10^j
            for (int i = 0; i <= 19; i++) begin
                mult_pair(64'd1 * (64'd10 ** i), 64'd1);
                mult_pair(64'd1 * (64'd10 ** i), 64'd10);
                mult_pair(64'd1 * (64'd10 ** i), 64'd1 * (64'd10 ** i));
            end
            mult_pair(64'd9, 64'd1);
            mult_pair(64'd99, 64'd101);
            mult_pair(64'd99999999999, 64'd99999999999);
        end else begin
            mult_line("  ff   10  ",                   64'hFF, 64'h10, "leading/trailing/multiple spaces");
            mult_line("ff 10",                         64'hFF, 64'h10, "lower case");
            mult_line("FfFf,aBcD",                     64'hFFFF, 64'hABCD, "comma separator + mixed case");
            mult_line("3*4",                           64'h3,  64'h4,  "star separator");
            mult_line("0000000000000005 0000000000000007", 64'h5, 64'h7, "16 digit operands with leading zeros");
            mult_line({"7", 8'h09, "9"},               64'h7,  64'h9,  "tab separator");
            mult_line("FFFFFFFFFFFFFFFF FFFFFFFFFFFFFFFF", 64'hFFFF_FFFF_FFFF_FFFF, 64'hFFFF_FFFF_FFFF_FFFF, "max * max");
        end

        // CR LF terminated line: LF must be swallowed silently
        send_str("5 6"); send_byte(8'h0D); send_byte(8'h0A);
        expect_str({echo("5 6"), nl(), result(64'h5, 64'h6)}, "CR+LF terminator");
        expect_silence("after CR+LF");

        // LF-only terminator
        send_str("7 8"); send_byte(8'h0A);
        expect_str({echo("7 8"), nl(), result(64'h7, 64'h8)}, "LF-only terminator");

        // blank lines produce nothing
        send_byte(8'h0D); send_byte(8'h0A); send_byte(8'h0D);
        expect_silence("blank lines");

        // ---- error handling --------------------------------------------
        err_line("ZZ 1",                             "non-digit character");
        err_line("1",                                "single operand");
        err_line("1 2 3",                            "three operands");
        if (DEC) begin
            err_line("FF 1",                         "hex letters rejected in decimal mode");
            err_line("1 A",                          "hex letter in operand B");
            err_line("18446744073709551616 1",       "operand A = 2^64 overflows");
            err_line("1 18446744073709551616",       "operand B = 2^64 overflows");
            err_line("99999999999999999999 1",        "20-digit operand A too big");
            err_line("1 99999999999999999999",        "20-digit operand B too big");
            err_line("184467440737095516150 1",      "21-digit operand A");
            err_line("-5 3",                         "minus sign rejected");
            err_line("1.5 2",                        "decimal point rejected");
        end else begin
            err_line("12345678901234567 1",          "17-digit operand A");
            err_line("1 12345678901234567",          "17-digit operand B");
        end
        err_line("0x10 2",                           "0x prefix rejected");
        err_line("1 2x",                             "trailing garbage");
        if (led[3] !== 1'b1) begin errors++; $display("FAIL: LED[3] not set after ERR"); end

        // A line longer than the buffer echoes only its first 86 characters.
        s1 = "1";
        repeat (86) s1 = {s1, " "};
        s1 = {s1, "2"};
        send_str(s1); send_byte(8'h0D);
        expect_str({echo(s1.substr(0, 85)), nl(), err_str()}, "line too long");

        // the design recovers: a good line right after errors
        mult_pair(64'h1234, 64'h5678);
        if (led[3] !== 1'b0) begin errors++; $display("FAIL: LED[3] still set after good line"); end

        // ---- line editing ----------------------------------------------
        // type 12, backspace, 3, " 4"  ->  "13 4"
        send_str("12"); send_byte(8'h08); send_str("3 4"); send_byte(8'h0D);
        expect_str({echo({"12", $sformatf("%c %c", 8'h08, 8'h08), "3 4"}), nl(), result(DEC ? 64'd13 : 64'h13, 64'h4)},
                   "backspace editing");

        // DEL (0x7F) behaves like backspace
        send_str("9"); send_byte(8'h7F); send_str(DEC ? "7 2" : "A 2"); send_byte(8'h0D);
        expect_str({echo({"9", $sformatf("%c %c", 8'h08, 8'h08), DEC ? "7 2" : "A 2"}), nl(), result(DEC ? 64'd7 : 64'hA, 64'h2)},
                   "DEL editing");

        // backspace on an empty line does nothing
        send_byte(8'h08); send_str("2 2"); send_byte(8'h0D);
        expect_str({echo("2 2"), nl(), result(64'h2, 64'h2)}, "backspace on empty line");

        // ESC cancels the line
        send_str("123 4"); send_byte(8'h1B); send_str("5 6"); send_byte(8'h0D);
        expect_str({echo("123 4"), nl(), echo("5 6"), nl(), result(64'h5, 64'h6)}, "ESC cancel");

        // ---- help --------------------------------------------------------
        send_str("?"); send_byte(8'h0D);
        expect_str({echo("?"), nl(), banner()}, "help banner");

        // ---- back-to-back lines without waiting for answers --------------
        s1 = "10 10"; s2 = DEC ? "99 99" : "FF FF";
        send_str(s1); send_byte(8'h0D);
        send_str(s2); send_byte(8'h0D);
        send_str("3 3"); send_byte(8'h0D);
        expect_str({echo(s1), nl(), result(DEC ? 64'd10 : 64'h10, DEC ? 64'd10 : 64'h10),
                    echo(s2), nl(), result(DEC ? 64'd99 : 64'hFF, DEC ? 64'd99 : 64'hFF),
                    echo("3 3"), nl(), result(64'h3, 64'h3)}, "pipelined lines");

        // ---- sender baud rate tolerance (+-2 %) ---------------------------
        tx_bit_ps = NOM_BIT_PS + NOM_BIT_PS / 50;
        mult_pair(64'hCAFE_BABE_1234_5678, 64'h0F0F_0F0F_F0F0_F0F0);
        tx_bit_ps = NOM_BIT_PS - NOM_BIT_PS / 50;
        mult_pair(64'hCAFE_BABE_1234_5678, 64'h0F0F_0F0F_F0F0_F0F0);
        tx_bit_ps = NOM_BIT_PS;

        // ---- framing error: stop bit low ----------------------------------
        rxd = 1'b0;
        #(NOM_BIT_PS * 10);                  // 'start + 8 zeros + low stop'
        rxd = 1'b1;
        #(NOM_BIT_PS * 4);
        if (led[5] !== 1'b1) begin errors++; $display("FAIL: LED[5] not set after framing error"); end
        rx_rd = rx_wr;                       // nothing should have been echoed anyway
        mult_pair(64'h6, 64'h7);             // link still works afterwards

        // ---- signed mode ---------------------------------------------------
        // unsigned mode must still reject signs
        err_line("-5 3",                     "minus rejected in unsigned mode");
        err_line("5 +3",                     "plus rejected in unsigned mode");

        set_mode(1'b1);
        sv[0] = 0;  sv[1] = 1;  sv[2] = -1;  sv[3] = 2;  sv[4] = -5;  sv[5] = 255;
        sv[6] = -256;  sv[7] = 64'sh7FFF_FFFF_FFFF_FFFF;  sv[8] = 64'sh8000_0000_0000_0000;
        sv[9] = 64'sd12345678901;  sv[10] = -64'sd987654321987;  sv[11] = 64'sd4294967296;
`ifdef QUICK
        mult_s(sv[4], sv[2]);
        mult_s(sv[8], sv[8]);
        mult_s(sv[7], sv[8]);
`else
        for (int i = 0; i < 12; i++)
            for (int j = 0; j < 12; j++)
                mult_s(sv[i], sv[j]);

        for (int i = 0; i < 100; i++) begin
            rng = xorshift(rng); ra = rng;
            rng = xorshift(rng); rb = rng;
            // arithmetic shifts keep the sign and vary the operand length
            mult_s($signed(ra) >>> ((i * 7) % 60), $signed(rb) >>> ((i * 13) % 60));
        end
`endif

        // explicit text forms
        mult_line("+5 3",                    64'd5, 64'd3, "plus sign is accepted");
        send_str("-5 +3"); send_byte(8'h0D);
        expect_str({echo("-5 +3"), nl(), result_s(-64'sd5, 64'sd3)}, "-5 +3");
        send_str("  -7   -8 "); send_byte(8'h0D);
        expect_str({echo("  -7   -8 "), nl(), result_s(-64'sd7, -64'sd8)}, "spaces around signed operands");
        send_str("-0 5"); send_byte(8'h0D);
        expect_str({echo("-0 5"), nl(), result_s(64'sd0, 64'sd5)}, "-0 * 5 prints 0 without a sign");
        send_str("-3 0"); send_byte(8'h0D);
        expect_str({echo("-3 0"), nl(), result_s(-64'sd3, 64'sd0)}, "-3 * 0 prints 0 without a sign");

        // range limits and malformed signs
        if (DEC) begin
            err_line("9223372036854775808 1",      "+2^63 out of signed range");
            err_line("1 9223372036854775808",      "+2^63 out of signed range (B)");
            err_line("-9223372036854775809 1",     "-(2^63+1) out of signed range");
            err_line("1 -9223372036854775809",     "-(2^63+1) out of signed range (B)");
            err_line("18446744073709551615 1",     "2^64-1 is not a signed value");
        end else begin
            err_line("8000000000000000 1",         "+2^63 out of signed range");
            err_line("1 8000000000000000",         "+2^63 out of signed range (B)");
            err_line("-8000000000000001 1",        "-(2^63+1) out of signed range");
            err_line("1 -8000000000000001",        "-(2^63+1) out of signed range (B)");
        end
        err_line("- 5 3",                    "space after sign");
        err_line("5 - 3",                    "space after sign (B)");
        err_line("--5 3",                    "double sign");
        err_line("+-5 3",                    "mixed double sign");
        err_line("5- 3",                     "sign after digits");
        err_line("5 3-",                     "trailing sign");
        err_line("-",                        "sign only");
        err_line("5 -",                      "sign only for B");
        err_line("-5",                       "single signed operand");
        err_line("-5 3 4",                   "three operands, signed");
        mult_s(64'sd6, -64'sd7);             // recovers after errors
        mult_s(64'sh8000_0000_0000_0000, 64'sh8000_0000_0000_0000);   // (-2^63)^2 = +2^126

        // "?" shows the banner with the current mode
        send_str("?"); send_byte(8'h0D);
        expect_str({echo("?"), nl(), banner()}, "help banner in signed mode");

        // lower-case command letters
        smode = 1'b0; send_str("u"); send_byte(8'h0D);
        expect_str({echo("u"), nl(), mode_line()}, "lower-case u");
        err_line("-5 3",                     "minus rejected after switching back");
        smode = 1'b1; send_str("s"); send_byte(8'h0D);
        expect_str({echo("s"), nl(), mode_line()}, "lower-case s");
        mult_s(-64'sd5, 64'sd3);
        // pipelined signed lines
        send_str("-1 -1"); send_byte(8'h0D);
        send_str("-2 3");  send_byte(8'h0D);
        send_str("U");     send_byte(8'h0D);
        smode = 1'b0;
        send_str("4 5");   send_byte(8'h0D);
        expect_str({echo("-1 -1"), nl(), result_s(-64'sd1, -64'sd1),
                    echo("-2 3"),  nl(), result_s(-64'sd2, 64'sd3),
                    echo("U"),     nl(), mode_line(),
                    echo("4 5"),   nl(), result(64'd4, 64'd5)}, "pipelined signed lines + mode switch");

        // ---- reset in the middle of a line --------------------------------
        set_width(8);
        set_mode(!SGN0);                     // Reset must restore signedness and width.
        send_str("12 3");                    // partial line, no Enter
        expect_str(echo("12 3"), "partial echo before reset");
        rst_n = 1'b0;
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        smode = SGN0;
        active_width = RESET_WIDTH;
        expect_str(banner(), "banner after mid-line reset");
        mult_pair(64'h4, 64'h4);             // old partial line must be gone

        expect_silence("end of test");

        // ---- verdict ---------------------------------------------------------
        if (stop_errors != 0) begin
            errors++;
            $display("FAIL: %0d stop-bit error(s) seen on FPGA TX", stop_errors);
        end

        if (errors == 0)
            $display("PASS: UART A%0d baud=%0d echo=%0d %s powerup=%s (%0d checks)", ARCH, BAUD, ECHO, DEC ? "decimal" : "hex", SGN0 ? "signed" : "unsigned", tests);
        else
            $fatal(1, "FAIL: UART A%0d baud=%0d echo=%0d %s powerup=%s (%0d errors / %0d checks)", ARCH, BAUD, ECHO, DEC ? "decimal" : "hex", SGN0 ? "signed" : "unsigned", errors, tests);
        $finish;
    end

    // watchdog
    initial begin
        #(64'd20_000_000_000_000);
        $fatal(1, "FAIL: simulation watchdog expired");
    end

endmodule
