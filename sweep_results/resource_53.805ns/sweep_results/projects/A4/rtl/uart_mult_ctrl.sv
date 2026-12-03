// ---------------------------------------------------------------------------
// uart_mult_ctrl : text-line front end for the 64x64 multiplier
//
//  Serial protocol (8N1, ASCII, type it in any serial terminal):
//
//      DECIMAL = 1 (default)   <decA> <decB> <Enter>  ->  A*B in decimal + CR LF
//      DECIMAL = 0             <hexA> <hexB> <Enter>  ->  32 hex digits   + CR LF
//
//    * unsigned mode (power-up default, "U" + Enter): each operand 0 .. 2^64-1
//    * signed mode   ("S" + Enter): each operand may start with '-' or '+' and
//      must be in -2^63 .. 2^63-1; the product is printed as sign + magnitude
//      ("-" in front when negative, nothing for zero or positive).  Hex mode
//      uses the same sign-magnitude form, not two's complement patterns.
//    * decimal: the product is printed without leading zeros (0 .. 39 digits)
//    * hex: 1..16 digits per operand, upper or lower case
//    * separators: space, tab, comma or '*' (any number, also leading/trailing)
//    * Enter = CR or LF (a CR+LF pair is fine, empty lines are ignored)
//    * anything else (invalid digit, 0x prefix, missing/extra operand, operand
//      out of range, line longer than 48 characters) -> "ERR" CR LF
//    * Backspace (0x08 / 0x7F) edits the line, ESC (0x1B) cancels it
//    * "?" + Enter prints the banner again; the banner is also sent after reset
//    * "S" / "U" + Enter select signed / unsigned mode and print the mode line
//    * with ECHO = 1 every typed character is echoed back (local echo)
//
//  The multiplier core is unsigned.  Signed operation multiplies the two
//  magnitudes on it and applies the sign afterwards, so the cores are unchanged.
//
//  The multiplier is purely combinational.  Operands are held in a_q / b_q and
//  the product is only captured MULT_CYCLES clocks after the last operand
//  change, so the timing constraints treat a_q/b_q -> res_sh as a multicycle
//  path (see quartus/uart_multiplier_top.sdc).
// ---------------------------------------------------------------------------

`define START_PRINT(K, RP) \
    begin kind_q <= K; pidx <= '0; ret_parse <= RP; state <= S_PRINT; end

module uart_mult_ctrl #(
    parameter int ARCH        = 1,
    parameter int MULT_CYCLES = 32,          // >= 1; must match the SDC
    parameter bit ECHO        = 1'b1,
    parameter bit DECIMAL     = 1'b1,          // 1: decimal I/O, 0: hex I/O
    parameter bit SIGNED_DEFAULT = 1'b0        // mode after reset: 1 signed, 0 unsigned
) (
    input  logic         clk,
    input  logic         rst,                // synchronous, active high

    // RX FIFO (first-word-fall-through)
    input  logic [7:0]   rx_data,
    input  logic         rx_empty,
    output logic         rx_rd,

    // TX FIFO
    output logic [7:0]   tx_data,
    output logic         tx_wr,
    input  logic         tx_full,

    // Multiplier core (combinational)
    output logic [63:0]  mult_a,
    output logic [63:0]  mult_b,
    input  logic [127:0] mult_c,

    output logic         busy,
    output logic         line_err            // last line was rejected
);

    // -----------------------------------------------------------------------
    // Constants
    // -----------------------------------------------------------------------
    localparam int LINE_MAX = 48;          // 2 x 20 digits + separator
    localparam int LW       = $clog2(LINE_MAX + 1);
    localparam logic [LW-1:0] LMAX = LINE_MAX;

    localparam logic [7:0] ARCH_CH = 8'h30 + ARCH;

    // Implicit-width localparam: the width is that of the concatenation.
    localparam BANNER_D = {"UART 64x64 multiplier A", ARCH_CH, " ready\015\012",
                           "Usage: <decA> <decB> + Enter, e.g. 1234 5678\015\012",
                           "S = signed, U = unsigned, ? = help\015\012"};
    localparam BANNER_H = {"UART 64x64 multiplier A", ARCH_CH, " ready\015\012",
                           "Usage: <hexA> <hexB> + Enter, e.g. FFFF 10\015\012",
                           "S = signed, U = unsigned, ? = help\015\012"};
    localparam int BANNER_LEN_D = $bits(BANNER_D) / 8;
    localparam int BANNER_LEN_H = $bits(BANNER_H) / 8;
    localparam int BANNER_LEN   = DECIMAL ? BANNER_LEN_D : BANNER_LEN_H;
    localparam logic [7:0] BN_LEN = BANNER_LEN;

    localparam MODE_S = "Mode: signed\015\012";
    localparam MODE_U = "Mode: unsigned\015\012";
    localparam int MODE_LEN_S = $bits(MODE_S) / 8;      // 14
    localparam int MODE_LEN_U = $bits(MODE_U) / 8;      // 16
    wire [8*MODE_LEN_S-1:0] mode_ws = MODE_S;
    wire [8*MODE_LEN_U-1:0] mode_wu = MODE_U;
    localparam logic [15:0] CYC_INIT = MULT_CYCLES - 1;

    localparam int NDIG_MAX = 39;                // digits of 2^128-1

    wire [8*BANNER_LEN_D-1:0] banner_wd = BANNER_D;
    wire [8*BANNER_LEN_H-1:0] banner_wh = BANNER_H;

    // -----------------------------------------------------------------------
    // Types
    // -----------------------------------------------------------------------
    typedef enum logic [2:0] {S_PRINT, S_IDLE, S_PINIT, S_PARSE, S_COMPUTE, S_DD, S_DSKIP} state_t;
    typedef enum logic [2:0] {K_ECHO, K_BS, K_NL, K_RES, K_ERR, K_BANNER, K_MODE} kind_t;
    typedef enum logic [1:0] {P_A, P_SEP, P_B, P_TAIL}                     pstate_t;

    // -----------------------------------------------------------------------
    // Registers
    // -----------------------------------------------------------------------
    state_t         state;
    kind_t          kind_q;
    logic [7:0]     pidx;          // index of the byte being printed
    logic           ret_parse;     // after printing go to S_PINIT instead of S_IDLE
    logic [7:0]     echo_ch;

    logic [7:0]     lbuf [0:LINE_MAX-1];
    logic [LW-1:0]  lptr;          // number of characters in the line buffer
    logic           ovf;           // line was longer than LINE_MAX

    logic [LW-1:0]  pi;            // parse index
    pstate_t        pst;
    logic [5:0]     pcnt;          // digits seen in the current operand
    logic           perr;

    logic [63:0]    a_q, b_q;
    logic [127:0]   res_sh;        // product; shifted left 4 bits per printed digit
    logic [15:0]    cyc;

    // decimal output (double-dabble): BCD digits, most significant digit on top
    logic [4*NDIG_MAX-1:0] bcd;
    logic [7:0]     dcnt;          // double-dabble iteration counter
    logic [6:0]     ndig;          // digits still to print (leading zeros removed)

    // signed operation
    logic           sig_mode;      // 1: signed, 0: unsigned
    logic           sa_q, sb_q;    // operand signs ('-' seen)
    logic           sgn_seen;      // sign char read, digit of this operand still to come
    logic           neg_q;         // product is negative (and non-zero)

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------
    function automatic logic [7:0] hex_ascii(input logic [3:0] n);
        hex_ascii = (n < 4'd10) ? (8'h30 + {4'b0000, n}) : (8'h37 + {4'b0000, n});
    endfunction

    function automatic logic is_hex(input logic [7:0] c);
        is_hex = ((c >= 8'h30) && (c <= 8'h39)) ||
                 ((c >= 8'h41) && (c <= 8'h46)) ||
                 ((c >= 8'h61) && (c <= 8'h66));
    endfunction

    function automatic logic [3:0] hex_val(input logic [7:0] c);
        if (c <= 8'h39)      hex_val = c[3:0];                  // '0'..'9'
        else if (c <= 8'h46) hex_val = c[3:0] + 4'd9;           // 'A'..'F'
        else                 hex_val = c[3:0] + 4'd9;           // 'a'..'f'
    endfunction

    function automatic logic is_dec(input logic [7:0] c);
        is_dec = (c >= 8'h30) && (c <= 8'h39);
    endfunction

    function automatic logic is_num(input logic [7:0] c);
        is_num = DECIMAL ? is_dec(c) : is_hex(c);
    endfunction

    // value*10 + digit, 68 bits wide so that overflow of 64 bits is visible
    function automatic logic [67:0] mul10_add(input logic [63:0] v, input logic [3:0] d);
        mul10_add = ({4'b0, v} << 3) + ({4'b0, v} << 1) + {64'b0, d};
    endfunction

    function automatic logic is_sep(input logic [7:0] c);
        is_sep = (c == 8'h20) || (c == 8'h09) || (c == 8'h2C) || (c == 8'h2A);
    endfunction

    function automatic logic [7:0] mode_byte(input logic [7:0] i);
        integer sh;
        begin
            if (sig_mode) begin
                sh = 8 * (MODE_LEN_S - 1 - i);
                mode_byte = (i < MODE_LEN_S) ? mode_ws[sh +: 8] : 8'h00;
            end else begin
                sh = 8 * (MODE_LEN_U - 1 - i);
                mode_byte = (i < MODE_LEN_U) ? mode_wu[sh +: 8] : 8'h00;
            end
        end
    endfunction

    // banner text followed by the current mode line
    function automatic logic [7:0] banner_byte(input logic [7:0] i);
        integer sh;
        begin
            if (i >= BN_LEN) begin
                banner_byte = mode_byte(i - BN_LEN);
            end else if (DECIMAL) begin
                sh = 8 * (BANNER_LEN_D - 1 - i);
                banner_byte = banner_wd[sh +: 8];
            end else begin
                sh = 8 * (BANNER_LEN_H - 1 - i);
                banner_byte = banner_wh[sh +: 8];
            end
        end
    endfunction

    wire [67:0] a_next = mul10_add(a_q, lbuf[pi][3:0]);
    wire [67:0] b_next = mul10_add(b_q, lbuf[pi][3:0]);

    // Double-dabble: add 3 to every BCD digit that is >= 5
    logic [4*NDIG_MAX-1:0] bcd_adj;
    always_comb begin
        for (int i = 0; i < NDIG_MAX; i++)
            bcd_adj[4*i +: 4] = (bcd[4*i +: 4] >= 4'd5) ? (bcd[4*i +: 4] + 4'd3)
                                                       :  bcd[4*i +: 4];
    end

    // -----------------------------------------------------------------------
    // Combinational outputs
    // -----------------------------------------------------------------------
    assign mult_a = a_q;
    assign mult_b = b_q;
    assign busy   = (state != S_IDLE);

    always_comb begin
        rx_rd = 1'b0;
        tx_wr = 1'b0;
        if (state == S_IDLE)  rx_rd = !rx_empty;
        if (state == S_PRINT) tx_wr = !tx_full;
    end

    wire [7:0] mlen   = sig_mode ? 8'(MODE_LEN_S) : 8'(MODE_LEN_U);
    wire [7:0] nd     = DECIMAL ? {1'b0, ndig} : 8'd32;           // result digits
    wire       sgn_slot = neg_q && (pidx == 8'd0);               // '-' before the digits
    wire [7:0] didx   = neg_q ? (pidx - 8'd1) : pidx;             // digit index

    logic [7:0] plen;
    always_comb begin
        case (kind_q)
            K_ECHO:   plen = 8'd1;
            K_BS:     plen = 8'd3;
            K_NL:     plen = 8'd2;
            K_RES:    plen = nd + 8'd2 + {7'b0, neg_q};
            K_ERR:    plen = 8'd5;
            K_BANNER: plen = BN_LEN + mlen;
            K_MODE:   plen = mlen;
            default:  plen = 8'd1;
        endcase
    end

    always_comb begin
        tx_data = 8'h00;
        case (kind_q)
            K_ECHO: tx_data = echo_ch;
            K_BS:   tx_data = (pidx == 8'd1) ? 8'h20 : 8'h08;          // BS, ' ', BS
            K_NL:   tx_data = (pidx == 8'd0) ? 8'h0D : 8'h0A;
            K_RES: begin
                if (sgn_slot)           tx_data = 8'h2D;                // '-'
                else if (didx < nd)     tx_data = DECIMAL ? (8'h30 + {4'b0000, bcd[4*NDIG_MAX-1 -: 4]})
                                                          : hex_ascii(res_sh[127:124]);
                else if (didx == nd)    tx_data = 8'h0D;
                else                    tx_data = 8'h0A;
            end
            K_ERR: begin
                case (pidx)
                    8'd0:    tx_data = 8'h45;    // E
                    8'd1:    tx_data = 8'h52;    // R
                    8'd2:    tx_data = 8'h52;    // R
                    8'd3:    tx_data = 8'h0D;
                    default: tx_data = 8'h0A;
                endcase
            end
            K_BANNER: tx_data = banner_byte(pidx);
            K_MODE:   tx_data = mode_byte(pidx);
            default: tx_data = 8'h00;
        endcase
    end

    // operand range check for signed mode: magnitude <= 2^63 (negative) or 2^63-1
    wire rng_bad_a = sig_mode && a_q[63] && (!sa_q || (|a_q[62:0]));
    wire rng_bad_b = sig_mode && b_q[63] && (!sb_q || (|b_q[62:0]));

    // -----------------------------------------------------------------------
    // Main FSM
    // -----------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (rst) begin
            state     <= S_PRINT;               // banner after reset
            kind_q    <= K_BANNER;
            pidx      <= '0;
            ret_parse <= 1'b0;
            echo_ch   <= '0;
            lptr      <= '0;
            ovf       <= 1'b0;
            pi        <= '0;
            pst       <= P_A;
            pcnt      <= '0;
            perr      <= 1'b0;
            a_q       <= '0;
            b_q       <= '0;
            res_sh    <= '0;
            cyc       <= '0;
            bcd       <= '0;
            dcnt      <= '0;
            ndig      <= '0;
            sig_mode  <= SIGNED_DEFAULT;
            sa_q      <= 1'b0;
            sb_q      <= 1'b0;
            sgn_seen  <= 1'b0;
            neg_q     <= 1'b0;
            line_err  <= 1'b0;
        end else begin
            case (state)

                // ---------------------------------------------------------
                // Push a short fixed sequence into the TX FIFO
                // ---------------------------------------------------------
                S_PRINT: begin
                    if (!tx_full) begin
                        if (kind_q == K_RES && !sgn_slot && didx < nd) begin
                            if (DECIMAL) bcd    <= {bcd[4*NDIG_MAX-5:0], 4'h0};
                            else         res_sh <= {res_sh[123:0], 4'h0};
                        end
                        if (pidx == plen - 8'd1) begin
                            pidx      <= '0;
                            ret_parse <= 1'b0;
                            state     <= ret_parse ? S_PINIT : S_IDLE;
                        end else begin
                            pidx <= pidx + 8'd1;
                        end
                    end
                end

                // ---------------------------------------------------------
                // Line editor: consume one received character per clock
                // ---------------------------------------------------------
                S_IDLE: begin
                    if (!rx_empty) begin
                        if ((rx_data >= 8'h20 && rx_data <= 8'h7E) || rx_data == 8'h09) begin   // printable or TAB
                            if (lptr != LMAX) begin
                                lbuf[lptr] <= rx_data;
                                lptr       <= lptr + 1'b1;
                                if (ECHO) begin
                                    echo_ch <= rx_data;
                                    `START_PRINT(K_ECHO, 1'b0)
                                end
                            end else begin
                                ovf <= 1'b1;
                            end
                        end
                        else if (rx_data == 8'h08 || rx_data == 8'h7F) begin
                            if (lptr != '0) begin
                                lptr <= lptr - 1'b1;
                                if (ECHO) begin
                                    `START_PRINT(K_BS, 1'b0)
                                end
                            end
                        end
                        else if (rx_data == 8'h1B) begin
                            lptr <= '0;
                            ovf  <= 1'b0;
                            if (ECHO) begin
                                `START_PRINT(K_NL, 1'b0)
                            end
                        end
                        else if (rx_data == 8'h0D || rx_data == 8'h0A) begin
                            if (lptr != '0 || ovf) begin
                                if (ECHO) begin
                                    `START_PRINT(K_NL, 1'b1)
                                end else begin
                                    state <= S_PINIT;
                                end
                            end
                        end
                    end
                end

                S_PINIT: begin
                    a_q   <= '0;
                    b_q   <= '0;
                    pi    <= '0;
                    pst   <= P_A;
                    pcnt  <= '0;
                    perr  <= 1'b0;
                    sa_q  <= 1'b0;
                    sb_q  <= 1'b0;
                    sgn_seen <= 1'b0;
                    state <= S_PARSE;
                end

                // ---------------------------------------------------------
                // Parse the stored line: "<hexA> <hexB>"
                // ---------------------------------------------------------
                S_PARSE: begin
                    if (pi == lptr) begin
                        lptr <= '0;
                        ovf  <= 1'b0;
                        if (!ovf && lptr == 1 && lbuf[0] == 8'h3F) begin       // "?"
                            `START_PRINT(K_BANNER, 1'b0)
                        end else if (!ovf && lptr == 1 && (lbuf[0] | 8'h20) == 8'h73) begin   // "S"/"s"
                            sig_mode <= 1'b1;
                            line_err <= 1'b0;
                            `START_PRINT(K_MODE, 1'b0)
                        end else if (!ovf && lptr == 1 && (lbuf[0] | 8'h20) == 8'h75) begin   // "U"/"u"
                            sig_mode <= 1'b0;
                            line_err <= 1'b0;
                            `START_PRINT(K_MODE, 1'b0)
                        end else if (!perr && !ovf && (pst == P_B || pst == P_TAIL) &&
                                     !rng_bad_a && !rng_bad_b) begin
                            line_err <= 1'b0;
                            neg_q    <= (sa_q ^ sb_q) && (a_q != 64'd0) && (b_q != 64'd0);
                            cyc      <= CYC_INIT;
                            state    <= S_COMPUTE;
                        end else begin
                            line_err <= 1'b1;
                            `START_PRINT(K_ERR, 1'b0)
                        end
                    end else begin
                        pi <= pi + 1'b1;
                        if (is_num(lbuf[pi])) begin
                            sgn_seen <= 1'b0;
                            case (pst)
                                P_A: begin
                                    if (DECIMAL) begin
                                        if (a_next[67:64] != 4'd0) perr <= 1'b1;
                                        else a_q <= a_next[63:0];
                                        pcnt <= pcnt + 6'd1;
                                    end else if (pcnt == 6'd16) perr <= 1'b1;
                                    else begin
                                        a_q  <= {a_q[59:0], hex_val(lbuf[pi])};
                                        pcnt <= pcnt + 6'd1;
                                    end
                                end
                                P_SEP: begin
                                    b_q  <= {60'b0, DECIMAL ? lbuf[pi][3:0] : hex_val(lbuf[pi])};
                                    pcnt <= 6'd1;
                                    pst  <= P_B;
                                end
                                P_B: begin
                                    if (DECIMAL) begin
                                        if (b_next[67:64] != 4'd0) perr <= 1'b1;
                                        else b_q <= b_next[63:0];
                                        pcnt <= pcnt + 6'd1;
                                    end else if (pcnt == 6'd16) perr <= 1'b1;
                                    else begin
                                        b_q  <= {b_q[59:0], hex_val(lbuf[pi])};
                                        pcnt <= pcnt + 6'd1;
                                    end
                                end
                                default: perr <= 1'b1;      // digits after operand B
                            endcase
                        end else if (is_sep(lbuf[pi])) begin
                            if (sgn_seen) perr <= 1'b1;             // sign must touch its digits
                            case (pst)
                                P_A:     if (pcnt != 6'd0) pst <= P_SEP;
                                P_B:     pst <= P_TAIL;
                                default: ;
                            endcase
                        end else if (sig_mode && (lbuf[pi] == 8'h2D || lbuf[pi] == 8'h2B) &&
                                     !sgn_seen && ((pst == P_A && pcnt == 6'd0) || pst == P_SEP)) begin
                            sgn_seen <= 1'b1;                       // '-' or '+' in front of an operand
                            if (pst == P_A) sa_q <= (lbuf[pi] == 8'h2D);
                            else            sb_q <= (lbuf[pi] == 8'h2D);
                        end else begin
                            perr <= 1'b1;
                        end
                    end
                end

                // ---------------------------------------------------------
                // Wait for the combinational multiplier to settle, then print
                // ---------------------------------------------------------
                S_COMPUTE: begin
                    if (cyc == 16'd0) begin
                        res_sh <= mult_c;
                        if (DECIMAL) begin
                            bcd   <= '0;
                            dcnt  <= 8'd127;
                            ndig  <= 7'(NDIG_MAX);
                            state <= S_DD;
                        end else begin
                            `START_PRINT(K_RES, 1'b0)
                        end
                    end else begin
                        cyc <= cyc - 16'd1;
                    end
                end

                // ---------------------------------------------------------
                // Binary -> BCD, one bit per clock (double dabble, 128 clocks)
                // ---------------------------------------------------------
                S_DD: begin
                    bcd    <= {bcd_adj[4*NDIG_MAX-2:0], res_sh[127]};
                    res_sh <= {res_sh[126:0], 1'b0};
                    if (dcnt == 8'd0) state <= S_DSKIP;
                    else              dcnt  <= dcnt - 8'd1;
                end

                // ---------------------------------------------------------
                // Drop leading zero digits (keep at least one digit)
                // ---------------------------------------------------------
                S_DSKIP: begin
                    if (bcd[4*NDIG_MAX-1 -: 4] == 4'd0 && ndig != 7'd1) begin
                        bcd  <= {bcd[4*NDIG_MAX-5:0], 4'h0};
                        ndig <= ndig - 7'd1;
                    end else begin
                        `START_PRINT(K_RES, 1'b0)
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule

`undef START_PRINT
