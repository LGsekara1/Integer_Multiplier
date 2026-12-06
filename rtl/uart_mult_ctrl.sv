// ---------------------------------------------------------------------------
// uart_mult_ctrl : text-line front end for the configurable multiplier
//
//  Serial protocol (8N1, ASCII, type it in any serial terminal):
//
//      DECIMAL = 1 (default)   <decA> <decB> <Enter>  ->  A*B in decimal + CR LF
//      DECIMAL = 0             <hexA> <hexB> <Enter>  ->  2*N/4 hex digits   + CR LF
//
//    * unsigned mode (power-up default, "U" + Enter): each operand 0 .. 2^N-1
//    * signed mode   ("S" + Enter): each operand may start with '-' or '+' and
//      must be in -2^(N-1) .. 2^(N-1)-1; the product is printed as sign + magnitude
//      ("-" in front when negative, nothing for zero or positive).  Hex mode
//      uses the same sign-magnitude form, not two's complement patterns.
//    * decimal: the product is printed without leading zeros
//    * hex: 1..N/4 digits per operand, upper or lower case
//    * separators: space, tab, comma or '*' (any number, also leading/trailing)
//    * Enter = CR or LF (a CR+LF pair is fine, empty lines are ignored)
//    * anything else (invalid digit, 0x prefix, missing/extra operand, operand
//      out of range, line longer than LINE_MAX) -> "ERR" CR LF
//    * Backspace (0x08 / 0x7F) edits the line, ESC (0x1B) cancels it
//    * "?" + Enter prints the banner again; the banner is also sent after reset
//    * "S" / "U" + Enter select signed / unsigned mode and print the mode line
//    * "W 8", "W 16", "W 32", "W 64", or "W 128" sets N, the operand width
//    * with ECHO = 1 every typed character is echoed back (local echo)
//
//  The multiplier core is unsigned.  Signed operation multiplies the two
//  magnitudes on it and applies the sign afterwards, so the cores are unchanged.
//
//  The unsigned 64-bit core is reused for four half-word products in 128-bit
//  mode. Each core product is captured after the MULT_CYCLES settling wait.
// ---------------------------------------------------------------------------

`define START_PRINT(K, RP) \
    begin kind_q <= K; pidx <= '0; ret_parse <= RP; state <= S_PRINT; end

module uart_mult_ctrl #(
    parameter int ARCH        = 1,
    parameter int MULT_CYCLES = 32,          // >= 1; match the SDC if multicycle constraints are enabled
    parameter bit ECHO        = 1'b1,
    parameter bit DECIMAL     = 1'b1,          // 1: decimal I/O, 0: hex I/O
    parameter bit SIGNED_DEFAULT = 1'b0,       // mode after reset: 1 signed, 0 unsigned
    parameter int OPERAND_WIDTH = 128     // reset mode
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
    localparam int MAX_OPERAND_WIDTH = 128;
    localparam int PRODUCT_WIDTH = 2 * MAX_OPERAND_WIDTH;
    localparam int NDIG_MAX = 78;  // Decimal digits of a 256-bit result.
    localparam int DCOUNT_WIDTH = $clog2(PRODUCT_WIDTH);
    localparam int LINE_MAX = 86;  // Two 39-digit decimal magnitudes plus signs and spacing.
    localparam int LW       = $clog2(LINE_MAX + 1);
    localparam logic [LW-1:0] LMAX = LINE_MAX;

    localparam logic [7:0] ARCH_CH = 8'h30 + ARCH;

    localparam BANNER_HEAD = {"UART multiplier A", ARCH_CH, " ready\015\012"};
    localparam HELP = "W 8/16/32/64/128 = width, S = signed, U = unsigned, ? = help\015\012";
    localparam BANNER_D = {BANNER_HEAD, "Usage: <decA> <decB> + Enter, e.g. 12 34\015\012", HELP};
    localparam BANNER_H = {BANNER_HEAD, "Usage: <hexA> <hexB> + Enter, e.g. 7F 10\015\012", HELP};
    localparam int BANNER_LEN_D = $bits(BANNER_D) / 8;
    localparam int BANNER_LEN_H = $bits(BANNER_H) / 8;
    localparam int BANNER_LEN   = DECIMAL ? BANNER_LEN_D : BANNER_LEN_H;
    localparam logic [7:0] BN_LEN = BANNER_LEN;

    localparam WIDTH_PREFIX = "Width: ";
    localparam int WIDTH_PREFIX_LEN = $bits(WIDTH_PREFIX) / 8;
    localparam MODE_S = "Mode: signed\015\012";
    localparam MODE_U = "Mode: unsigned\015\012";
    localparam int MODE_LEN_S = $bits(MODE_S) / 8;      // 14
    localparam int MODE_LEN_U = $bits(MODE_U) / 8;      // 16
    wire [8*MODE_LEN_S-1:0] mode_ws = MODE_S;
    wire [8*MODE_LEN_U-1:0] mode_wu = MODE_U;
    localparam logic [15:0] CYC_INIT = MULT_CYCLES - 1;

    wire [8*BANNER_LEN_D-1:0] banner_wd = BANNER_D;
    wire [8*BANNER_LEN_H-1:0] banner_wh = BANNER_H;

    // -----------------------------------------------------------------------
    // Types
    // -----------------------------------------------------------------------
    typedef enum logic [3:0] {
        S_PRINT, S_IDLE, S_PINIT, S_PARSE, S_WIDTH, S_COMPUTE, S_SAVE_PRODUCT,
        S_ADD_WORD1_FIRST, S_ADD_WORD1_LAST, S_ADD_WORD2_FIRST, S_ADD_WORD2_NEXT,
        S_ADD_WORD2_CARRY, S_ADD_WORD3, S_FORMAT, S_DD, S_DSKIP
    } state_t;
    typedef enum logic [2:0] {K_ECHO, K_BS, K_NL, K_RES, K_ERR, K_BANNER, K_MODE, K_WIDTH} kind_t;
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
    logic [LW-1:0]  pcnt;          // digits seen in the current operand
    logic           perr;

    logic [MAX_OPERAND_WIDTH-1:0] a_q, b_q;
    logic [7:0]     width_mode;
    logic [23:0]    width_arg;
    logic [1:0]     product_step;
    logic [127:0]   core_product_q;
    logic [127:0]   cross_a, cross_b;
    logic [65:0]    word_sum;
    logic [1:0]     word_carry;
    logic [PRODUCT_WIDTH-1:0] res_sh;        // product; shifted left 4 bits per printed digit
    logic [15:0]    cyc;

    // decimal output (double-dabble): BCD digits, most significant digit on top
    logic [4*NDIG_MAX-1:0] bcd;
    logic [DCOUNT_WIDTH-1:0] dcnt;          // double-dabble iteration counter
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

    // Keep four extra bits so overflow is visible before truncating to the operand width.
    function automatic logic [MAX_OPERAND_WIDTH+3:0] mul10_add(input logic [MAX_OPERAND_WIDTH-1:0] v, input logic [3:0] d);
        mul10_add = ({4'b0, v} << 3) + ({4'b0, v} << 1) + {{MAX_OPERAND_WIDTH{1'b0}}, d};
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

    wire [7:0] mlen = sig_mode ? 8'(MODE_LEN_S) : 8'(MODE_LEN_U);
    wire [23:0] width_text = width_mode == 8'd128 ? "128" :
                             width_mode == 8'd64  ? "64" :
                             width_mode == 8'd32  ? "32" :
                             width_mode == 8'd16  ? "16" : "8";
    wire [7:0] width_digits = width_mode == 8'd128 ? 8'd3 :
                              width_mode == 8'd8   ? 8'd1 : 8'd2;
    wire [7:0] width_len = 8'(WIDTH_PREFIX_LEN) + width_digits + 8'd2;

    function automatic logic [7:0] width_byte(input logic [7:0] i);
        integer digit_index;
        integer shift;
        if (i < WIDTH_PREFIX_LEN) begin
            shift = 8 * (WIDTH_PREFIX_LEN - 1 - i);
            width_byte = WIDTH_PREFIX[shift +: 8];
        end else begin
            digit_index = int'(i) - WIDTH_PREFIX_LEN;
            if (digit_index < width_digits) begin
                shift = 8 * (width_digits - 1 - digit_index);
                width_byte = width_text[shift +: 8];
            end else begin
                width_byte = (digit_index == width_digits) ? 8'h0D : 8'h0A;
            end
        end
    endfunction

    // Banner followed by the signedness and active operand width.
    function automatic logic [7:0] banner_byte(input logic [7:0] i);
        integer sh;
        begin
            if (i >= BN_LEN + mlen) begin
                banner_byte = width_byte(i - BN_LEN - mlen);
            end else if (i >= BN_LEN) begin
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

    wire [MAX_OPERAND_WIDTH+3:0] decimal_next =
        mul10_add(pst == P_A ? a_q : b_q, lbuf[pi][3:0]);

    logic [7:0] requested_width;
    always_comb begin
        case (width_arg)
            {16'b0, "8"}: requested_width = 8'd8;
            {8'b0, "16"}: requested_width = 8'd16;
            {8'b0, "32"}: requested_width = 8'd32;
            {8'b0, "64"}: requested_width = 8'd64;
            "128":         requested_width = 8'd128;
            default:       requested_width = '0;
        endcase
    end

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
    assign mult_a = product_step[1] ? a_q[127:64] : a_q[63:0];
    assign mult_b = product_step[0] ? b_q[127:64] : b_q[63:0];
    assign busy   = (state != S_IDLE);

    always_comb begin
        rx_rd = 1'b0;
        tx_wr = 1'b0;
        if (state == S_IDLE)  rx_rd = !rx_empty;
        if (state == S_PRINT) tx_wr = !tx_full;
    end

    wire [7:0] nd = DECIMAL ? {1'b0, ndig} : (width_mode >> 1);
    wire [LW-1:0] hex_operand_digits = LW'(width_mode >> 2);
    logic [3:0] result_nibble;
    always_comb begin
        case (width_mode)
            8'd8:  result_nibble = res_sh[15:12];
            8'd16: result_nibble = res_sh[31:28];
            8'd32: result_nibble = res_sh[63:60];
            8'd64: result_nibble = res_sh[127:124];
            default: result_nibble = res_sh[255:252];
        endcase
    end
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
            K_BANNER: plen = BN_LEN + mlen + width_len;
            K_WIDTH:  plen = width_len;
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
                                                          : hex_ascii(result_nibble);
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
            K_WIDTH:  tx_data = width_byte(pidx);
            default: tx_data = 8'h00;
        endcase
    end

    logic [MAX_OPERAND_WIDTH-1:0] width_mask;
    always_comb begin
        case (width_mode)
            8'd8:  width_mask = 128'hFF;
            8'd16: width_mask = 128'hFFFF;
            8'd32: width_mask = 128'hFFFF_FFFF;
            8'd64: width_mask = 128'hFFFF_FFFF_FFFF_FFFF;
            default: width_mask = '1;
        endcase
    end

    function automatic logic out_of_range(input logic [MAX_OPERAND_WIDTH-1:0] magnitude,
                                          input logic negative);
        logic [MAX_OPERAND_WIDTH-1:0] positive_limit;
        positive_limit = width_mask >> 1;
        // The signed negative limit includes one additional magnitude.
        out_of_range = |(magnitude & ~width_mask) ||
                       (sig_mode && (|(magnitude & (width_mask ^ positive_limit))) &&
                        (!negative || (|(magnitude & positive_limit))));
    endfunction

    wire rng_bad_a = out_of_range(a_q, sa_q);
    wire rng_bad_b = out_of_range(b_q, sb_q);

    // Add cross terms one word at a time. A word can carry up to two into
    // the next word, so intermediate sums have two extra bits.
    logic [65:0] add_left, add_right;
    wire [65:0] add_result = add_left + add_right;
    always_comb begin
        add_left  = word_sum;
        add_right = '0;
        case (state)
            S_ADD_WORD1_FIRST: begin
                add_left  = {2'b00, res_sh[127:64]};
                add_right = {2'b00, cross_a[63:0]};
            end
            S_ADD_WORD1_LAST: add_right = {2'b00, cross_b[63:0]};
            S_ADD_WORD2_FIRST: begin
                add_left  = {2'b00, res_sh[191:128]};
                add_right = {2'b00, cross_a[127:64]};
            end
            S_ADD_WORD2_NEXT: add_right = {2'b00, cross_b[127:64]};
            S_ADD_WORD2_CARRY: add_right = 66'(word_carry);
            S_ADD_WORD3: begin
                add_left  = {2'b00, res_sh[255:192]};
                add_right = 66'(word_carry);
            end
            default: ;
        endcase
    end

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
            width_mode <= 8'(OPERAND_WIDTH);
            width_arg <= '0;
            product_step <= '0;
            core_product_q <= '0;
            cross_a <= '0;
            cross_b <= '0;
            word_sum <= '0;
            word_carry <= '0;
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
                            else         res_sh <= {res_sh[PRODUCT_WIDTH-5:0], 4'h0};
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
                            neg_q    <= (sa_q ^ sb_q) && (a_q != '0) && (b_q != '0);
                            product_step <= 2'd0;
                            cyc      <= CYC_INIT;
                            state    <= S_COMPUTE;
                        end else begin
                            line_err <= 1'b1;
                            `START_PRINT(K_ERR, 1'b0)
                        end
                    end else begin
                        pi <= pi + 1'b1;
                        if (pst == P_A && pcnt == '0 && !sgn_seen &&
                            (lbuf[pi] | 8'h20) == "w") begin
                            width_arg <= '0;
                            state <= S_WIDTH;
                        end else if (is_num(lbuf[pi])) begin
                            sgn_seen <= 1'b0;
                            case (pst)
                                P_A: begin
                                    if (DECIMAL) begin
                                        if (decimal_next[MAX_OPERAND_WIDTH+3:MAX_OPERAND_WIDTH] != 4'd0) perr <= 1'b1;
                                        else a_q <= decimal_next[MAX_OPERAND_WIDTH-1:0];
                                        pcnt <= pcnt + 1'b1;
                                    end else if (pcnt == hex_operand_digits) perr <= 1'b1;
                                    else begin
                                        a_q  <= {a_q[MAX_OPERAND_WIDTH-5:0], hex_val(lbuf[pi])};
                                        pcnt <= pcnt + 1'b1;
                                    end
                                end
                                P_SEP: begin
                                    b_q  <= {{(MAX_OPERAND_WIDTH-4){1'b0}}, DECIMAL ? lbuf[pi][3:0] : hex_val(lbuf[pi])};
                                    pcnt <= LW'(1);
                                    pst  <= P_B;
                                end
                                P_B: begin
                                    if (DECIMAL) begin
                                        if (decimal_next[MAX_OPERAND_WIDTH+3:MAX_OPERAND_WIDTH] != 4'd0) perr <= 1'b1;
                                        else b_q <= decimal_next[MAX_OPERAND_WIDTH-1:0];
                                        pcnt <= pcnt + 1'b1;
                                    end else if (pcnt == hex_operand_digits) perr <= 1'b1;
                                    else begin
                                        b_q  <= {b_q[MAX_OPERAND_WIDTH-5:0], hex_val(lbuf[pi])};
                                        pcnt <= pcnt + 1'b1;
                                    end
                                end
                                default: perr <= 1'b1;      // digits after operand B
                            endcase
                        end else if (is_sep(lbuf[pi])) begin
                            if (sgn_seen) perr <= 1'b1;             // sign must touch its digits
                            case (pst)
                                P_A:     if (pcnt != '0) pst <= P_SEP;
                                P_B:     pst <= P_TAIL;
                                default: ;
                            endcase
                        end else if (sig_mode && (lbuf[pi] == 8'h2D || lbuf[pi] == 8'h2B) &&
                                     !sgn_seen && ((pst == P_A && pcnt == '0) || pst == P_SEP)) begin
                            sgn_seen <= 1'b1;                       // '-' or '+' in front of an operand
                            if (pst == P_A) sa_q <= (lbuf[pi] == 8'h2D);
                            else            sb_q <= (lbuf[pi] == 8'h2D);
                        end else begin
                            perr <= 1'b1;
                        end
                    end
                end

                // Read the width command argument through the same byte index
                // as operands. Spaces and tabs may surround the digits.
                S_WIDTH: begin
                    if (pi == lptr) begin
                        lptr <= '0;
                        ovf  <= 1'b0;
                        if (!perr && !ovf && requested_width != '0) begin
                            width_mode <= requested_width;
                            line_err <= 1'b0;
                            `START_PRINT(K_WIDTH, 1'b0)
                        end else begin
                            line_err <= 1'b1;
                            `START_PRINT(K_ERR, 1'b0)
                        end
                    end else begin
                        pi <= pi + 1'b1;
                        if (lbuf[pi] == 8'h20 || lbuf[pi] == 8'h09) begin
                            if (pcnt != '0) pst <= P_TAIL;
                        end else if (is_dec(lbuf[pi]) && pcnt < 3 && pst != P_TAIL) begin
                            width_arg <= {width_arg[15:0], lbuf[pi]};
                            pcnt <= pcnt + 1'b1;
                        end else begin
                            perr <= 1'b1;
                        end
                    end
                end

                // ---------------------------------------------------------
                // Capture one 64x64 product after each settling interval.
                // ---------------------------------------------------------
                S_COMPUTE: begin
                    if (cyc == 16'd0) begin
                        core_product_q <= mult_c;
                        state <= S_SAVE_PRODUCT;
                    end else begin
                        cyc <= cyc - 16'd1;
                    end
                end

                S_SAVE_PRODUCT: begin
                    if (width_mode != 8'd128) begin
                        res_sh <= {128'b0, core_product_q};
                        state <= S_FORMAT;
                    end else begin
                        case (product_step)
                            2'd0: res_sh[127:0]   <= core_product_q;
                            2'd1: cross_a        <= core_product_q;
                            2'd2: cross_b        <= core_product_q;
                            2'd3: res_sh[255:128] <= core_product_q;
                        endcase
                        if (product_step == 2'd3) begin
                            state <= S_ADD_WORD1_FIRST;
                        end else begin
                            product_step <= product_step + 1'b1;
                            cyc <= CYC_INIT;
                            state <= S_COMPUTE;
                        end
                    end
                end

                S_ADD_WORD1_FIRST: begin
                    word_sum <= add_result;
                    state <= S_ADD_WORD1_LAST;
                end
                S_ADD_WORD1_LAST: begin
                    {word_carry, res_sh[127:64]} <= add_result;
                    state <= S_ADD_WORD2_FIRST;
                end
                S_ADD_WORD2_FIRST: begin
                    word_sum <= add_result;
                    state <= S_ADD_WORD2_NEXT;
                end
                S_ADD_WORD2_NEXT: begin
                    word_sum <= add_result;
                    state <= S_ADD_WORD2_CARRY;
                end
                S_ADD_WORD2_CARRY: begin
                    {word_carry, res_sh[191:128]} <= add_result;
                    state <= S_ADD_WORD3;
                end
                S_ADD_WORD3: begin
                    res_sh[255:192] <= add_result[63:0];
                    state <= S_FORMAT;
                end

                S_FORMAT: begin
                    if (DECIMAL) begin
                        bcd   <= '0;
                        dcnt  <= DCOUNT_WIDTH'({width_mode, 1'b0} - 9'd1);
                        ndig  <= 7'(NDIG_MAX);
                        state <= S_DD;
                    end else begin
                        `START_PRINT(K_RES, 1'b0)
                    end
                end

                // ---------------------------------------------------------
                // Binary -> BCD, one product bit per clock (double dabble)
                // ---------------------------------------------------------
                S_DD: begin
                    bcd    <= {bcd_adj[4*NDIG_MAX-2:0], result_nibble[3]};
                    res_sh <= {res_sh[PRODUCT_WIDTH-2:0], 1'b0};
                    if (dcnt == '0) state <= S_DSKIP;
                    else              dcnt  <= dcnt - 1'b1;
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
