// vid_geom.sv - Which framebuffer a frame of HDMI shows, where and how large
// (doc/FRAMEWORK_INTERFACE.md sections 9.3 and 17.3)
//
// When a frame's front porch ends, vid_scale.sv raises `vbl`, and the core's framebuffer
// (address, size, bytes a row), the mode's size and main's settings are taken for the frame
// that follows, all in one clock of `clk`, in which the core changes them: a frame is always
// shown from one set. The core changes its framebuffer only while it sees `vbl` low, and it
// sees the level three of its clocks late: for 40 ns after the rise the values may still
// change, then they stand until the level falls, and what the core holds when it sees the
// rise is what it takes for the framebuffer on screen. So the set is taken at the twelfth
// clock after the rise, 110 to 120 ns after it (section 17.3 asks for 100 ns or more). From
// it the picture's place is worked out, in a few hundred clocks:
//
//   the area to fill is the mode's W x H, or the width and height main has set where they
//   are not 0 and smaller;
//   with "free scale", or while the core reports no ratio for the picture (`fill`, its "Full
//   screen", section 26: the top level then tells main a ratio of 0 : 0), the picture fills
//   that area; otherwise it is as large as fits into it with the picture's ratio w : ay: the
//   area's height and height * w / ay across if that fits, else the area's width and
//   width * ay / w down;
//   it is centred in W x H.
//
//   The ratio is the framebuffer's own width to its height (square pixels), or to twice its
//   height when it is more than twice as wide as tall: a framebuffer of half the lines, each
//   standing for two (section 20; vid_ratio, at this file's end, which the top level asks
//   too for what it tells main of the picture). Only the fit takes it: the framebuffer is read
//   and stepped through as it is, w pixels and h lines.
//
//   With pixel repetition (m_rep) the transmitter sends every pixel of the mode twice: the
//   screen is twice as wide as the mode. The fit is made with the area's width doubled, and
//   the width it gives is halved.
//
// and how the framebuffer is stepped through, across and down, each one of
//
//   0  nearest: main's filter choice is 0, or the picture is smaller across. The source pixel
//      of picture pixel x is (x + 1/2) * step, rounded down; step = source size / picture size.
//   2  between two, down the frame only: the picture is smaller, down to half the size. A
//      picture line is weighed from the two source lines around the place (y + 1/2) * step -
//      1/2. Smaller than half, lines are picked as in 0.
//   3  the table (section 24.4): the picture is no smaller than the source. The step is then
//      64 S / D as a whole part `a` (at most 64) and a remainder `ra` (S the source's size, D
//      the picture's): g_*step = {a, ra}, 13 bits each. vid_scale.sv steps through the places
//      u = (x + 1/2) S / D - 1/2 with them exactly.
//
// Steps of 0 and 2 have 20 bits behind the point.
//
// f_* and g_* are steady from `ok` (less than 2 us after the rise) until the next rise; the
// other clock domains take them in between (vid_scale.sv a line after the rise).

module vid_geom (
    input  logic        clk,
    input  logic        rst,
    input  logic        vbl,                         // HDMI: the front porch has ended (it rises there), any clock

    input  logic [31:0] fb_base,
    input  logic [11:0] fb_w, fb_h,
    input  logic [13:0] fb_stride,
    input  logic [11:0] m_w, m_h,                    // the mode's size in pixels
    input  logic        m_rep,
    input  logic [11:0] set_w, set_h,
    input  logic        free_scale,
    input  logic        fill,                        // no ratio for the picture (section 26): it fills the area
    input  logic        flt,                         // main's filter choice is not 0

    output logic [31:0] f_base,
    output logic [13:0] f_stride,
    output logic [11:0] f_w, f_h,
    output logic [12:0] g_x0, g_pw,
    output logic [11:0] g_y0, g_ph,
    output logic [1:0]  g_hmode, g_vmode,
    output logic [25:0] g_hstep, g_vstep,
    output logic        ok
);
    typedef enum logic [3:0] { G_IDLE, G_A, G_T0, G_T1, G_P0, G_P1, G_POS, G_H0, G_H1, G_V0, G_V1 } st_t;
    st_t         st;
    logic [2:0]  vb;
    logic [3:0]  tk;                                 // clocks until the set is taken; 0: none is due
    logic [11:0] W, H, aw, ah, pw, ph, x0, y0;
    logic [11:0] ry;                                 // the picture's ratio is f_w : ry
    logic        rep, fr, fl;
    logic [12:0] ma;
    logic [11:0] mb;
    logic [24:0] prod;

    // a divider, a bit a clock
    logic [32:0] d_num, d_q;
    logic [12:0] d_den;
    logic [12:0] d_rem;
    logic [5:0]  d_n;
    wire  [13:0] d_r   = {d_rem, d_num[32]};
    wire         d_ge  = d_r >= {1'b0, d_den};
    wire         d_end = d_n == 6'd0;

    wire  [12:0] aw2   = rep ? {aw, 1'b0} : {1'b0, aw};      // the area's width as the screen has it
    wire  [11:0] ay;                                 // the ratio's height for the set just taken
    vid_ratio u_ratio (.w(f_w), .h(f_h), .ay);
    wire  [12:0] pwt   = {1'b0, pw};
    wire         h_up  = pw >= f_w;
    wire         v_up  = ph >= f_h;
    wire         v_two = {1'b0, f_h} <= {ph, 1'b0};
    function automatic logic [25:0] clamp(input logic [32:0] q);
        clamp = (q[32:26] != 7'd0) ? 26'h3FFFFFF : q[25:0];
    endfunction

    always_ff @(posedge clk) begin
        // the rise is seen here at the third clock after it; nine more
        vb   <= {vb[1:0], vbl};
        if (vb[1] & ~vb[2])   tk <= 4'd9;
        else if (tk != 4'd0)  tk <= tk - 4'd1;
        prod <= ma * mb;

        if (!d_end) begin
            d_num <= {d_num[31:0], 1'b0};
            d_rem <= d_ge ? 13'(d_r - {1'b0, d_den}) : d_r[12:0];
            d_q   <= {d_q[31:0], d_ge};
            d_n   <= d_n - 6'd1;
        end

        case (st)
        G_IDLE: ;
        G_A: begin                                   // the product ah * w; the ratio's height, in a
            ry <= ay;                                // register of its own before anything is made of it
            st <= G_T0;
        end
        G_T0: begin
            d_num <= {8'd0, prod};
            d_den <= {1'b0, ry};
            d_rem <= 13'd0;
            d_n   <= 6'd33;
            ma    <= aw2;
            mb    <= ry;
            st    <= G_T1;
        end
        G_T1: if (d_end) begin
            if (fr) begin
                pw <= aw; ph <= ah;
                st <= G_POS;
            end else if (d_q[23:0] <= {11'd0, aw2}) begin
                pw <= rep ? d_q[12:1] : d_q[11:0]; ph <= ah;
                st <= G_POS;
            end else begin
                pw <= aw;
                st <= G_P0;
            end
        end
        G_P0: begin
            d_num <= {8'd0, prod};                   // aw * ay
            d_den <= {1'b0, f_w};
            d_rem <= 13'd0;
            d_n   <= 6'd33;
            st    <= G_P1;
        end
        G_P1: if (d_end) begin
            ph <= d_q[11:0];
            st <= G_POS;
        end
        G_POS: begin
            if (pw == 12'd0) pw <= 12'd1;
            if (ph == 12'd0) ph <= 12'd1;
            x0 <= (W - pw) >> 1;
            y0 <= (H - ph) >> 1;
            st <= G_H0;
        end
        G_H0: begin
            g_x0    <= {1'b0, x0};
            g_pw    <= pwt;
            g_hmode <= (fl && h_up) ? 2'd3 : 2'd0;
            if (fl && h_up) begin                    // 64 S / D: its whole part and remainder
                d_num <= {15'd0, f_w, 6'd0};
                d_den <= pwt;
            end else begin
                d_num <= {1'b0, f_w, 20'd0};
                d_den <= pwt;
            end
            d_rem <= 13'd0;
            d_n   <= 6'd33;
            st    <= G_H1;
        end
        G_H1: if (d_end) begin
            g_hstep <= (g_hmode == 2'd3) ? {d_q[12:0], d_rem} : clamp(d_q);
            st      <= G_V0;
        end
        G_V0: begin
            g_y0    <= y0;
            g_ph    <= ph;
            g_vmode <= !fl ? 2'd0 : v_up ? 2'd3 : v_two ? 2'd2 : 2'd0;
            if (fl && v_up) begin
                d_num <= {15'd0, f_h, 6'd0};
                d_den <= {1'b0, ph};
            end else begin
                d_num <= {1'b0, f_h, 20'd0};
                d_den <= {1'b0, ph};
            end
            d_rem <= 13'd0;
            d_n   <= 6'd33;
            st    <= G_V1;
        end
        G_V1: if (d_end) begin
            g_vstep <= (g_vmode == 2'd3) ? {d_q[12:0], d_rem} : clamp(d_q);
            ok      <= 1'b1;
            st      <= G_IDLE;
        end
        default: st <= G_IDLE;
        endcase

        // the front porch has ended: the frame's set
        if (tk == 4'd1) begin
            ok       <= 1'b0;
            f_base   <= fb_base;
            f_stride <= fb_stride;
            f_w      <= (fb_w == 12'd0) ? 12'd1 : fb_w;
            f_h      <= (fb_h == 12'd0) ? 12'd1 : fb_h;
            W        <= m_w;
            H        <= m_h;
            rep      <= m_rep;
            aw       <= (set_w != 12'd0 && set_w < m_w) ? set_w : m_w;
            ah       <= (set_h != 12'd0 && set_h < m_h) ? set_h : m_h;
            fr       <= free_scale | fill;
            fl       <= flt;
            ma       <= {1'b0, (set_h != 12'd0 && set_h < m_h) ? set_h : m_h};
            mb       <= (fb_w == 12'd0) ? 12'd1 : fb_w;
            d_n      <= 6'd0;
            st       <= G_A;
        end

        if (rst) begin
            st  <= G_IDLE;
            ok  <= 1'b0;
            d_n <= 6'd0;
            tk  <= 4'd0;
        end
    end
endmodule

// The height of the picture's ratio for a framebuffer of w x h
// (doc/FRAMEWORK_INTERFACE.md section 20.1)
//
// The ratio is w : ay. ay is the framebuffer's own height, the pixels square; a framebuffer
// more than twice as wide as tall holds half the lines of its picture, each standing for
// two, and ay is twice its height. Nothing says so but the shape: no size a game draws with
// square pixels is that wide (the widest are 16 : 9), and every one of half the lines is
// (640 x 240, 640 x 288). The ratio's width is the framebuffer's in either case.
//
// The rule is here and nowhere else. Two take it, each into a register: vid_geom above for
// the fit of a frame's picture, and the top level for what main is told of the picture
// (section 2.5). With w of 12 bits, twice the height is below 4,096 wherever it is taken.
module vid_ratio (
    input  logic [11:0] w, h,
    output logic [11:0] ay
);
    wire half = {1'b0, w} > {h, 1'b0};               // w > 2 * h
    assign ay = half ? {h[10:0], 1'b0} : h;
endmodule
