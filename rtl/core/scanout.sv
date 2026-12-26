// scanout.sv - The core's own video signal for the MiSTer analog port
// (doc/CORE.md §7). HDMI shows the framebuffer through the framework's
// scaler (FB_EN), whose output cannot drive a 15 kHz display; this block
// reads the same framebuffer from DDR and sends it out as 31 kHz 480p,
// 15 kHz 480i or 240p (60 Hz), or 15 kHz 576i or 288p (50 Hz).
//
// A framebuffer of any size fills the whole active area (640 pixels, every
// active line) by nearest-neighbour stepping: output pixel X shows source
// pixel floor(X * fb_w / 640), output line Y source line floor(Y * fb_h /
// lines), both stepped with a quotient and a remainder computed once per
// field. 640 x 480 is shown 1:1 in 480p and 480i.
//
// Everything runs in the core clock. A pixel lasts PIX_CLKS clocks (25 MHz)
// at 31 kHz and twice as many (12.5 MHz) at 15 kHz: 4 and 8 at 100 MHz, 5 and
// 10 in the 125 MHz core (fpga/own/pinedra_top.sv, PND_CLK125); the framework
// samples the registered outputs with CLK_VIDEO = 25 MHz from the core clock's
// PLL, a rise every PIX_CLKS of the core clock's, so it sees every pixel
// exactly once (twice at 15 kHz).
//
// Every line of a mode has the same length: 59.97 Hz at 480p and 480i,
// 59.94 at 240p, 50.00 at 576i, 50.02 at 288p (HDMI with vsync_adjust
// follows any of them). Until 2026-11-07 some lines were a pixel longer, for
// 60.000 Hz exactly: a 15 kHz CRT's line sync follows each line, and every
// vertical edge, the OSD's too, came out jagged.
//
// The refresh a program asks for (cfg_scan, CTRL + 0x70/0x78 through cmd_proc.sv; identity level
// 18, core 1.4.0; doc/CORE.md section 7, "Refresh set by a program"): for each mode a number of
// periods of the 25 MHz video clock added to every line (ld, signed) and of lines added to every
// field (nd, signed). The framework samples the outputs at 25 MHz, so a line is a whole number of
// those periods: at 31 kHz a period is a pixel; at 15 kHz half of one, which the pixel clock's
// divider waits at the line's end (the last blank pixel of the back porch a period longer).
// Time added goes before the syncs (the front porches: the line sync ld pixels later, the field
// sync nd lines later); time taken comes out of the front porches as far as they have room (480p: 7
// lines and 8 pixels, 15 kHz: 16 pixels, 18 at 50 Hz, no lines: 2 and 3 there), the rest out of the
// back porches. A CRT places the picture by its distance from the syncs' ends, so it keeps its
// place except for what the back porches give (480p at 62.5 a second showed 17 lines higher on a CRT
// while all of it came from the back porch). Zero: the timing above.
// The driver keeps the values inside what CRTs take (driver/README.md); nothing here checks them.
//
// The picture's position (Pinedra Collection's, CTRL + 0x48 through cmd_proc.sv;
// 2026-11-08): the syncs move against the picture, 2 pixels and 1 line a step
// (picture right: the line sync earlier; down: the field sync earlier), up to
// 32 pixels and 16 lines either way.
// The pixels and lines that come too near a sync then are blank: what is
// nearer than 2 pixels before or 24 (31 kHz: 16) after the line sync, the
// line before the field sync and after it, and the first lines of a field
// that follow the field sync by fewer than 8 (31 kHz: 16). A TV shows none of
// them (they fall into its retrace); the data enable is low there too, as
// the framework's direct video to HDMI needs. The fetch and the lines stay as
// they are; the field syncs' half line in the interlaced modes too.
//
// The field sync's place in a line. Progressive, it begins and ends where a
// line begins (h 0). Interlaced (core 1.6.5), it begins and ends with a line
// sync's beginning in the field of the upper lines, and half a line before
// that place in the field of the lower lines: what tells the two fields apart
// to whatever looks at the syncs as numbers (a receiver behind direct video;
// MiSTer's cores send theirs so, through its video_cleaner), and the composite
// sync's edges then all lie on the half-line grid. Until 1.6.4 the interlaced
// field syncs began where a line begins too, and half a line before that:
// both the line's blanking (130 pixels) away from that grid. (A report of
// 480i jumping on an arcade monitor behind a direct video board, 240p steady
// there, led to the change.)
//
// Line l of a field is fetched into half l & 1 of a two-line buffer while
// line l - 1 is shown, line 0 in the vertical blank. The mode, the position
// and the framebuffer are taken at the end of each field's active lines.
//
// Against the flicker of the interlaced modes (cfg_blend, 2026-11-14): a
// detail one line high is in one field only and is lit 30 (25) times a
// second. With cfg_blend every line of a field is mixed with the output line
// under it, which belongs to the other field: 3 parts to 1 (cfg_blend 1) or
// half and half (2), so the detail is in both fields, and the picture loses
// some of its sharpness from line to line. The line and the one under it are
// fetched one after the other, the first into a buffer of its own, and mixed
// as the second arrives: the two-line buffer and the pixels' path are as
// without it. Two lines are fetched for every line shown, as many words a
// second as in the 31 kHz mode. For framebuffers up to 1024 pixels wide (the
// buffer's size; wider ones are shown as without cfg_blend); the picture's
// last output line has none under it and is shown as it is.

module scanout #(
    parameter int PIX_CLKS = 4            // core clocks a 25 MHz period: 4 at 100 MHz, 5 at 125 MHz
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        cfg_31k,          // 1: 480p at 31 kHz, 0: 15 kHz
    input  logic        cfg_50hz,         // 15 kHz: 576i/288p at 50 Hz instead of 480i/240p at 60 Hz
    input  logic [1:0]  cfg_lines,        // 15 kHz: 0 interlaced when fb_h exceeds a field, 1 interlaced, 2 progressive
    input  logic [4:0]  cfg_hpos,         // the position, two's complement: 2 pixels right a step
    input  logic [4:0]  cfg_vpos,         // 1 line down a step
    input  logic [1:0]  cfg_blend,        // interlaced: each line mixed with the one under it, 0 not, 1 3:1, 2 1:1
    input  logic [79:0] cfg_scan,         // the refresh asked for: per mode 480p, 480i, 240p, 576i, 288p (bits
                                          // 16k +: 16) [8:0] ld, video clock periods a line, [15:9] nd, lines a field
    input  logic [31:0] fb_base,          // bytes, 8-aligned
    input  logic [11:0] fb_w, fb_h,       // up to 2048 x 2048
    input  logic [13:0] fb_stride,        // bytes, multiple of 8
    output logic        m_rd,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,
    output logic [7:0]  vid_r, vid_g, vid_b,
    output logic        vid_hs, vid_vs, vid_de,   // syncs active high
    output logic        vid_f1,           // interlaced: 1 in the field of the lower lines
    output logic        vid_15k,          // a pixel every other video clock
    output logic        vid_pe,           // 15 kHz: 1 in the video clock period that follows a pixel's start (fpga/own
                                          // takes the pixel at the video clock after it, so that a line half a pixel
                                          // longer keeps its length on the analog pins: core 1.6.3)
    output logic        underrun,         // pulse: a line started before its fetch had finished
    output logic [31:0] shown_base,       // the framebuffer this field shows (taken with the mode)
    output logic        taken,            // pulse: shown_base is taken (the end of a field's active lines)
    output logic        retimed           // pulse: the field just taken has another length of line or field than the one
                                          // before (a mode or a refresh changed): the framework's "new mode", so that
                                          // main measures the video again and HDMI follows (vsync_adjust)
);
    localparam logic [9:0] ACT_W = 10'd640;
    localparam logic [7:0] BURST = 8'd64;

    // ------------------------------------------------------------------ mode
    // taken at the end of the active lines (take), with the framebuffer
    logic       m31, mil, blank;
    logic       mhalf;                // 15 kHz: the line half a pixel longer (cfg_scan's ld odd)
    logic [1:0] mbl;                  // cfg_blend as it holds for this field (0 unless interlaced and narrow enough)
    logic [9:0] h_tot, hs_b, hs_e, hg_b, hg_w;
    logic [9:0] v_act, v_tot, vs_b, vs_e, vs_h1, v_out, vg_b, vg_t;
    logic [31:0] l_base;
    logic [11:0] l_w, l_h;
    logic [13:0] l_stride;

    // The mode, its table entry and its timing in three registered steps (core 1.4.0): the
    // framebuffer's height decides interlace, which picks the table's entry, which moves the line's
    // length and the syncs, which move the guards; in one clock that missed 100 MHz by 2.5 ns.
    // The take uses the last step's values only (q_*, p_*), all from one snapshot of the inputs,
    // three clocks old: a field begins as the inputs stood three clocks before its take.
    // A: the mode and the entry
    logic       a31, a50, ail;
    logic [15:0] asc;
    wire        il_now = !cfg_31k && (cfg_lines == 2'd1 || (cfg_lines != 2'd2 && fb_h > (cfg_50hz ? 12'd288 : 12'd240)));
    wire [2:0]  mi_now = cfg_31k ? 3'd0 : cfg_50hz ? (il_now ? 3'd3 : 3'd4) : (il_now ? 3'd1 : 3'd2);
    always_ff @(posedge clk) begin
        a31 <= cfg_31k; a50 <= cfg_50hz; ail <= il_now;
        asc <= cfg_scan[16 * mi_now +: 16];
    end
    // B: the line, the field and the syncs as the entry makes them
    logic [9:0] c_vact, c_htot, c_hsb, c_hse, c_vtot, c_vsb, c_vse;
    logic       c_half;
    logic signed [9:0] c_lp;          // pixels added to the line
    logic signed [6:0] c_nd;          // lines added to the field
    logic signed [9:0] c_hsh, c_hfp;  // the line sync's move; what the front porch can give (negative)
    logic signed [6:0] c_vsh, c_vfp;  // the field sync's move; likewise
    always_comb begin
        c_vact = a31 ? 10'd480 : a50 ? 10'd288 : 10'd240;
        c_lp   = a31 ? {asc[8], asc[8:0]} : {{2{asc[8]}}, asc[8:1]};
        c_half = !a31 && asc[0];
        c_nd   = asc[15:9];
        c_hfp  = a31 ? -10'sd8 : a50 ? -10'sd18 : -10'sd16;
        c_vfp  = a31 ? -7'sd7 : 7'sd0;
        c_hsh  = (c_lp < c_hfp) ? c_hfp : c_lp;
        c_vsh  = (c_nd < c_vfp) ? c_vfp : c_nd;
        c_htot = (a31 ? 10'd794 : a50 ? (ail ? 10'd800 : 10'd801) : (ail ? 10'd794 : 10'd796)) + 10'(c_lp);
        // the syncs move by what the front porches give or take (c_hsh, c_vsh)
        c_hsb  = (a31 ? 10'd653 : a50 ? 10'd666 : 10'd664) + 10'(c_hsh);
        c_hse  = (a31 ? 10'd749 : a50 ? 10'd725 : 10'd722) + 10'(c_hsh);
        c_vtot = (a31 ? 10'd525 : a50 ? (ail ? 10'd313 : 10'd312) : (ail ? 10'd263 : 10'd262)) + 10'(c_nd);
        c_vsb  = (a31 ? 10'd490 : a50 ? 10'd290 : 10'd243) + 10'(c_vsh);
        c_vse  = (a31 ? 10'd492 : a50 ? 10'd293 : 10'd246) + 10'(c_vsh);
    end
    logic       b31, bil, bhalf;
    logic [9:0] bvact, bhtot, bhsb, bhse, bvtot, bvsb, bvse;
    always_ff @(posedge clk) begin
        b31 <= a31; bil <= ail; bhalf <= c_half; bvact <= c_vact;
        bhtot <= c_htot; bhsb <= c_hsb; bhse <= c_hse; bvtot <= c_vtot; bvsb <= c_vsb; bvse <= c_vse;
    end

    // C: the position: the syncs moved and the guards; and B's values the take needs beside them
    wire signed [11:0] dx    = {{6{cfg_hpos[4]}}, cfg_hpos, 1'b0};
    wire signed [11:0] dy    = {{7{cfg_vpos[4]}}, cfg_vpos};
    wire signed [11:0] s_hsb = $signed({2'b00, bhsb}) - dx;
    wire signed [11:0] s_hse = $signed({2'b00, bhse}) - dx;
    wire signed [11:0] s_hge = s_hse + (b31 ? 12'sd16 : 12'sd24) - $signed({2'b00, bhtot});
    wire signed [11:0] s_vsb = $signed({2'b00, bvsb}) - dy;
    wire signed [11:0] s_vse = $signed({2'b00, bvse}) - dy;
    // the lines from the field sync's end to the shorter field's end, and the guard's lines the
    // next field misses of them (interlaced, the sync ends inside the line s_vse: a line less)
    wire signed [11:0] s_vgt = (b31 ? 12'sd16 : 12'sd8)
                             - ($signed({2'b00, bvtot}) - (bil ? 12'sd2 : 12'sd0) - s_vse);
    logic [9:0] p_hsb, p_hse, p_hgw, p_vsb, p_vse, p_vgt;
    logic       q31, qil, qhalf;
    logic [9:0] qvact, qhtot, qvtot;
    always_ff @(posedge clk) begin
        p_hsb <= s_hsb[9:0];
        p_hse <= s_hse[9:0];
        p_hgw <= (s_hge > 12'sd0) ? s_hge[9:0] : 10'd0;
        p_vsb <= s_vsb[9:0];
        p_vse <= s_vse[9:0];
        p_vgt <= (s_vgt > 12'sd0) ? s_vgt[9:0] : 10'd0;
        q31 <= b31; qil <= bil; qhalf <= bhalf; qvact <= bvact; qhtot <= bhtot; qvtot <= bvtot;
    end

    // ------------------------------------------------------------------ timing
    // PIX_CLKS 4 is the 100 MHz core's divider as it always was (3 bits, wrapping); 5 counts 0 to 9
    localparam bit P4 = PIX_CLKS == 4;
    localparam int DW = P4 ? 3 : 4, TW = P4 ? 2 : 3;
    logic [DW-1:0] div;
    logic [TW-1:0] stl;               // the divider waits: the half pixel at a 15 kHz line's end
    logic       ce;
    logic [9:0] h, v;
    logic       fld, nfld;
    wire        eol    = (h == h_tot - 10'd1);
    wire [9:0]  v_last = v_tot - 10'd1 - {9'd0, mil & fld};
    wire        take   = ce && eol && (v == v_act - 10'd1);
    wire [9:0]  nv     = (v == v_last) ? 10'd0 : v + 10'd1;

    wire        half_now = ce && eol && mhalf;
    always_ff @(posedge clk) begin
        if (half_now) stl <= TW'(PIX_CLKS - 1);
        else if (stl != '0) stl <= stl - 1'b1;
        if (!half_now && stl == '0) div <= (P4 || div != DW'(2 * PIX_CLKS - 1)) ? div + 1'b1 : '0;
        // the outputs change with the clock after ce (div 0 to 1, or 0 for PIX_CLKS clocks more at a half
        // pixel); vid_pe is 1 over the PIX_CLKS clocks after that change in which div counts 1 to PIX_CLKS,
        // once a pixel
        vid_pe <= !half_now && stl == '0 && (P4 ? !div[2] : div < DW'(PIX_CLKS));
        ce  <= P4 ? (m31 ? (div[1:0] == 2'd3) : (div == DW'(7)))
                  : (m31 ? (div == DW'(PIX_CLKS - 1) || div == DW'(2 * PIX_CLKS - 1)) : (div == DW'(2 * PIX_CLKS - 1)));
        // one clock, at the take (a clock of ce)
        retimed <= take && (qhtot != h_tot || qvtot != v_tot || qhalf != mhalf || q31 != m31 || qil != mil);
        if (ce) begin
            if (!eol) h <= h + 10'd1;
            else begin
                h <= 10'd0;
                if (take) v <= qvact;                        // the new mode's first blank line
                else begin
                    v <= nv;
                    if (v == v_last) fld <= nfld;
                end
            end
            if (take) begin
                m31   <= q31;
                mil   <= qil;
                h_tot <= qhtot;
                hs_b  <= p_hsb;
                hs_e  <= p_hse;
                hg_b  <= p_hsb - 10'd2;                      // the picture blank from here ...
                hg_w  <= p_hgw;                              // ... and before this
                mhalf <= qhalf;
                v_act <= qvact;
                v_tot <= qvtot;
                vs_b  <= p_vsb;
                vs_e  <= p_vse;
                vs_h1 <= p_hsb - (qhtot >> 1);               // the field of the lower lines: half a line before the line sync
                vg_b  <= p_vsb - 10'd1;                      // lines blank from here ...
                vg_t  <= p_vgt;                              // ... and before this
                v_out <= qil ? {qvact[8:0], 1'b0} : qvact;
                nfld  <= qil && !fld;
                blank <= (fb_w == 12'd0) || (fb_h == 12'd0);
                mbl   <= (qil && fb_w <= 12'd1024 && cfg_blend != 2'd3) ? cfg_blend : 2'd0;
            end
        end
        if (rst) begin
            m31 <= 1'b1; mil <= 1'b0; blank <= 1'b1; mbl <= 2'd0; mhalf <= 1'b0; stl <= 2'd0; retimed <= 1'b0;
            h_tot <= 10'd794; hs_b <= 10'd653; hs_e <= 10'd749;
            hg_b <= 10'd651; hg_w <= 10'd0;
            v_act <= 10'd480; v_tot <= 10'd525; vs_b <= 10'd490; vs_e <= 10'd492;
            vs_h1 <= 10'd256; v_out <= 10'd480; vg_b <= 10'd489; vg_t <= 10'd0;
            h <= 10'd792; v <= 10'd479; fld <= 1'b0; nfld <= 1'b0;
        end
    end

    always_ff @(posedge clk)
        if (take) begin l_base <= fb_base; l_w <= fb_w; l_h <= fb_h; l_stride <= fb_stride; end
    assign shown_base = l_base;
    assign taken = take;

    // ------------------------------------------------------------------ line buffer
    (* ramstyle = "M10K" *) logic [47:0] lbuf [2048];     // two lines, two pixels {RGB1, RGB0} per entry
    logic        lb_we;
    logic [10:0] lb_wa, lb_ra;
    logic [47:0] lb_wd, lb_q;
    always_ff @(posedge clk) begin
        if (lb_we) lbuf[lb_wa] <= lb_wd;
        lb_q <= lbuf[lb_ra];
    end

    // the line to be mixed with the one under it: 1024 pixels, two per entry as above. Its second
    // register is the memory block's own output register
    (* ramstyle = "M10K" *) logic [47:0] tbuf [512];
    logic        tb_we;
    logic [8:0]  tb_wa, tb_ra;
    logic [47:0] tb_wd, tb_q1, tb_q;
    always_ff @(posedge clk) begin
        if (tb_we) tbuf[tb_wa] <= tb_wd;
        tb_q1 <= tbuf[tb_ra];
        tb_q  <= tb_q1;
    end

    // a of the line itself and b of the one under it: (3a + b + 2) / 4 or (2a + 2b + 2) / 4
    function automatic logic [7:0] mix(input logic [7:0] a, input logic [7:0] b, input logic even);
        logic [9:0] sum;
        sum = (even ? {1'b0, a, 1'b0} + {1'b0, b, 1'b0} : {1'b0, a, 1'b0} + {2'b00, a} + {2'b00, b}) + 10'd2;
        return sum[9:2];
    endfunction

    // ------------------------------------------------------------------ pixels
    // A: counters -> syncs and the buffer address; the buffer reads in the
    // clocks between; B: the next pixel clock registers the outputs
    logic [10:0] sx;                 // source pixel of output pixel h
    logic [9:0]  hacc, rh;
    logic [1:0]  qh;
    logic        a_de, a_hs, a_vs, a_f1, a_sel;
    wire  [10:0] hsum = {1'b0, hacc} + {1'b0, rh};
    wire         hcarry = (hsum >= 11'(ACT_W));
    // interlaced: where in its lines the field sync begins and ends (the line sync's beginning, or half
    // a line before it)
    wire  [9:0]  vs_h = fld ? vs_h1 : hs_b;

    always_ff @(posedge clk) begin
        if (ce) begin
            a_de  <= (h < ACT_W) && (v < v_act) && (h < hg_b) && (h >= hg_w) && (v < vg_b) && (v >= vg_t);
            a_hs  <= (h >= hs_b) && (h < hs_e);
            a_vs  <= mil ? ((v == vs_b && h >= vs_h) || (v > vs_b && v < vs_e) || (v == vs_e && h < vs_h))
                         : (v >= vs_b && v < vs_e);
            a_f1  <= fld;
            a_sel <= sx[0];
            lb_ra <= {v[0], sx[10:1]};
            if (eol) begin sx <= 11'd0; hacc <= 10'd0; end
            else if (h < ACT_W) begin
                sx   <= sx + 11'(qh) + 11'(hcarry);
                hacc <= hcarry ? 10'(hsum - 11'(ACT_W)) : hsum[9:0];
            end
            vid_de <= a_de; vid_hs <= a_hs; vid_vs <= a_vs; vid_f1 <= a_f1;
            {vid_r, vid_g, vid_b} <= (a_de && !blank) ? (a_sel ? lb_q[47:24] : lb_q[23:0]) : 24'd0;
        end
        vid_15k <= !m31;
    end

    // ------------------------------------------------------------------ fetch
    typedef enum logic [2:0] { F_IDLE, F_DIV, F_STEP, F_MUL, F_ADDR, F_REQ, F_DATA } fs_t;
    fs_t         fs;
    logic        f_new;              // a field was taken and is not set up yet
    logic [9:0]  want, fl;           // lines up to want may be fetched; fl is the next one
    logic [11:0] hx, vx;             // remainders of the divisions
    logic [3:0]  q1;                 // floor(fb_h / v_out), r1 in vx
    logic [4:0]  qs;                 // source lines per field line: quotient and remainder
    logic [9:0]  rs, vacc;
    logic [10:0] sy;                 // source line of field line fl
    logic [24:0] off;
    logic [28:0] addr;
    logic [10:0] wleft;              // words of the line still to request
    logic [9:0]  wptr;
    logic [7:0]  bleft;
    wire  [10:0] vsum   = {1'b0, vacc} + {1'b0, rs};
    wire         vcarry = (vsum >= {1'b0, v_out});
    wire  [10:0] vx2    = {vx[9:0], 1'b0};
    wire  [11:0] nwords = (l_w + 12'd1) >> 1;
    // mixing: the line itself first (ph 0, into tbuf), then the output line under it (ph 1), whose
    // source line is one output line's step on (sy1), or the line itself at the picture's end
    logic        ph;
    logic [10:0] syb;
    wire  [10:0] v1sum   = {1'b0, vacc} + {1'b0, vx[9:0]};
    wire         v1carry = (v1sum >= {1'b0, v_out});
    wire  [11:0] sy1     = {1'b0, sy} + 12'(q1) + 12'(v1carry);
    // the second line's words on their way to the buffer: beside tbuf's two registers, then mixed
    logic        b_v1, b_v2;
    logic [10:0] b_a1, b_a2;
    logic [47:0] b_d1, b_d2;
    assign tb_ra = wptr[8:0];

    always_ff @(posedge clk) begin
        lb_we <= 1'b0;
        tb_we <= 1'b0;
        b_v1  <= 1'b0;
        underrun <= 1'b0;
        case (fs)
            F_IDLE:
                if (f_new) begin
                    f_new <= 1'b0; fl <= 10'd0; ph <= 1'b0;
                    hx <= l_w; vx <= l_h; qh <= 2'd0; q1 <= 4'd0;
                    fs <= F_DIV;
                end else if (!blank && fl <= want && fl < v_act)
                    fs <= F_MUL;
            F_DIV: begin
                if (hx >= 12'(ACT_W)) begin hx <= hx - 12'(ACT_W); qh <= qh + 2'd1; end
                if (vx >= 12'(v_out)) begin vx <= vx - 12'(v_out); q1 <= q1 + 4'd1; end
                if (hx < 12'(ACT_W) && vx < 12'(v_out)) fs <= F_STEP;
            end
            F_STEP: begin
                rh <= hx[9:0];
                // an interlaced field steps two output lines per line
                if (!mil) begin qs <= {1'b0, q1}; rs <= vx[9:0]; end
                else if (vx2 >= {1'b0, v_out}) begin qs <= {q1, 1'b1}; rs <= 10'(vx2 - {1'b0, v_out}); end
                else begin qs <= {q1, 1'b0}; rs <= vx2[9:0]; end
                // the field of the lower lines starts one output line down
                if (mil && nfld) begin sy <= {7'd0, q1}; vacc <= vx[9:0]; end
                else begin sy <= 11'd0; vacc <= 10'd0; end
                fs <= F_IDLE;
            end
            F_MUL: begin
                off <= (ph ? syb : sy) * l_stride;
                if (!ph) syb <= (sy1 >= l_h) ? sy : sy1[10:0];
                fs <= F_ADDR;
            end
            F_ADDR: begin
                addr  <= l_base[31:3] + 29'(off[24:3]);
                wleft <= (nwords > 12'd1024) ? 11'd1024 : nwords[10:0];
                wptr  <= 10'd0;
                fs <= F_REQ;
            end
            F_REQ:
                if (!m_rd) begin
                    m_rd <= 1'b1; m_addr <= addr;
                    m_bcnt <= (wleft > 11'(BURST)) ? BURST : wleft[7:0];
                    bleft  <= (wleft > 11'(BURST)) ? BURST : wleft[7:0];
                end else if (!m_busy) begin
                    m_rd <= 1'b0;
                    fs <= F_DATA;
                end
            F_DATA:
                if (m_dout_ready) begin
                    if (mbl == 2'd0) begin
                        lb_we <= 1'b1; lb_wa <= {fl[0], wptr}; lb_wd <= {m_dout[55:32], m_dout[23:0]};
                    end else if (!ph) begin
                        tb_we <= 1'b1; tb_wa <= wptr[8:0]; tb_wd <= {m_dout[55:32], m_dout[23:0]};
                    end else begin
                        b_v1 <= 1'b1; b_a1 <= {fl[0], wptr}; b_d1 <= {m_dout[55:32], m_dout[23:0]};
                    end
                    wptr  <= wptr + 10'd1;
                    bleft <= bleft - 8'd1;
                    if (bleft == 8'd1) begin
                        addr  <= addr + 29'(m_bcnt);
                        wleft <= wleft - 11'(m_bcnt);
                        if (f_new) fs <= F_IDLE;                     // a new field: drop this line
                        else if (wleft == 11'(m_bcnt)) begin
                            if (mbl != 2'd0 && !ph) begin            // now the line under it
                                ph <= 1'b1;
                                fs <= F_MUL;
                            end else begin
                                ph   <= 1'b0;
                                fl   <= fl + 10'd1;
                                sy   <= sy + 11'(qs) + 11'(vcarry);
                                vacc <= vcarry ? 10'(vsum - {1'b0, v_out}) : vsum[9:0];
                                fs <= F_IDLE;
                            end
                        end else fs <= F_REQ;
                    end
                end
            default: fs <= F_IDLE;
        endcase
        // the second line's word k meets tbuf's word k: tbuf is read at wptr, which was k for a
        // clock at least when the word came, so tb_q1 has it a clock later and tb_q beside b_d2
        b_v2 <= b_v1; b_a2 <= b_a1; b_d2 <= b_d1;
        if (b_v2) begin
            lb_we <= 1'b1; lb_wa <= b_a2;
            for (int i = 0; i < 6; i++)
                lb_wd[8 * i +: 8] <= mix(tb_q[8 * i +: 8], b_d2[8 * i +: 8], mbl[1]);
        end
        // pixel clock events: a new field, the next line on screen
        if (ce && eol) begin
            if (take) begin f_new <= 1'b1; want <= 10'd0; end
            else if (nv < v_act) begin
                want <= nv + 10'd1;
                if (fl <= nv && !blank) underrun <= 1'b1;
            end
        end
        if (rst) begin
            fs <= F_IDLE; f_new <= 1'b0; want <= 10'd0; fl <= 10'd0; m_rd <= 1'b0; ph <= 1'b0;
            b_v1 <= 1'b0; b_v2 <= 1'b0;
            qh <= 2'd0; rh <= 10'd0; sy <= 11'd0; vacc <= 10'd0; qs <= 5'd0; rs <= 10'd0;
        end
    end
endmodule
