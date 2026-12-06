// osd_layer.sv - Main's menu over a video signal (doc/FRAMEWORK_INTERFACE.md section 6)
//
// Main draws its menu and its info boxes itself, as a picture of 256 x 64 or 256 x 128 pixels
// of one bit, and sends it here; this lays it over the video that passes through. One of these
// sits in the HDMI path and one in the analog path, each with its own select on the word bus.
//
// Main's side (clk): a transaction's first word is the command, in its low byte.
//
//   001r rrrr  write: the following bytes go into the picture from text row r on (256 bytes a
//              row, on into the next rows, around at the end). A row from 8 on makes the
//              overlay tall (16 rows) from then on.
//   0100 xixs  show (s = 1) or hide (s = 0) when the transaction ends; i = an info box, placed
//              and sized by the words that follow (x, y in overlay pixels, width and height in
//              units of 8); x is kept for `menu_open` only. Hide ends the tall form.
//
// The picture: byte row * 256 + x holds the 8 pixels of column x in text row `row`, bit 0 the
// topmost.
//
// The video's side (vclk, a pixel wherever ce is 1): the active width and height are counted
// from de, the settings are taken over at a frame's start (vs rising), and from then on
//
//   an overlay pixel is active width / 512 pixels wide (at least 1) and 1 to 5 lines high (by
//   the active height: from 320, 640, 960, 1280 lines on one more); on 128 lines or fewer every
//   second overlay line is left out;
//   the menu is centred, an info box stands at its (x, y) times that pixel size;
//   inside the overlay's area the video is dimmed to an eighth with TINT added, and a lit
//   pixel is LIT.
//
// The video leaves four pixels later, the syncs and de with it.
//
// `rst` as in main_link.sv, for main's side only. The video's side has none: it starts with
// nothing shown.

(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *)
module osd_layer #(
    parameter logic [23:0] LIT  = 24'hFEF100,        // R, G, B: Pinedra's yellow
    parameter logic [23:0] TINT = 24'h101010         // each part 224 at most
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        stb,                         // main_link's: a word, with its select
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [15:0] word,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        sel,
    output logic        menu_open,                   // the menu is shown (an info box does not count)

    input  logic        vclk,
    input  logic        ce,
    input  logic [23:0] i_rgb,
    input  logic        i_hs, i_vs, i_de,
    output logic [23:0] o_rgb,
    output logic        o_hs, o_vs, o_de
);
    // ---- main's side ----
    logic        open;                               // the transaction has had its command
    logic        t_wr, t_show;                       // what it is
    logic [11:0] wa;
    logic        we;
    logic [7:0]  wd;
    logic [2:0]  pn;                                 // show's next parameter
    logic        n_show, n_info, n_menu;             // the show command's bits, until its end
    logic [11:0] n_x, n_y;                           // and an info box's place and size
    logic [5:0]  n_w, n_h;
    logic        tall;
    // what the video's side takes over, changed only together with `upd`
    logic        c_show, c_info, c_tall;
    logic [11:0] c_x, c_y;
    logic [5:0]  c_w, c_h;
    logic        upd;

    always_ff @(posedge clk) begin
        we <= 1'b0;
        if (stb && sel) begin
            open <= 1'b1;
            if (!open) begin
                t_wr   <= word[7:5] == 3'b001;
                t_show <= word[7:4] == 4'b0100;
                wa     <= {word[3:0], 8'd0};
                pn     <= 3'd0;
                n_show <= word[0];
                n_info <= word[2];
                n_menu <= word[3:2] == 2'b00;
                if (word[7:5] == 3'b001 && word[3]) tall <= 1'b1;
            end else begin
                if (t_wr) begin
                    we <= 1'b1;
                    wd <= word[7:0];
                end
                if (t_show) begin
                    case (pn)
                    3'd0: n_x <= word[11:0];
                    3'd1: n_y <= word[11:0];
                    3'd2: n_w <= word[5:0];
                    3'd3: n_h <= word[5:0];
                    default: ;
                    endcase
                    if (pn != 3'd7) pn <= pn + 3'd1;
                end
            end
        end
        if (we) wa <= wa + 12'd1;
        if (!sel && open) begin                      // the transaction's end
            open <= 1'b0;
            if (t_show) begin
                c_show    <= n_show;
                c_info    <= n_show & n_info;
                c_x <= n_x; c_y <= n_y; c_w <= n_w; c_h <= n_h;
                menu_open <= n_show & n_menu;
                if (!n_show) begin
                    tall   <= 1'b0;
                    c_tall <= 1'b0;
                end else
                    c_tall <= tall;
            end else
                c_tall <= tall;
            upd <= ~upd;
        end
        if (rst) begin
            open <= 1'b0;
            we <= 1'b0;
            tall <= 1'b0;
            c_show <= 1'b0; c_info <= 1'b0; c_tall <= 1'b0;
            menu_open <= 1'b0;
        end
    end

    // ---- the video's side ----
    // the settings: `upd` through two flip-flops; they are steady long before it arrives
    logic [2:0]  u;
    logic        fresh;
    logic        v_show, v_info, v_tall;
    logic [11:0] v_x, v_y;
    logic [5:0]  v_w, v_h;

    // the picture's size, counted
    logic        de_q, vs_q;
    logic [11:0] xn, yn;                             // the pixel in its line, the line in its frame
    logic [11:0] aw, ah;

    // the overlay's place, worked out after a frame's start
    logic [3:0]  gk;                                 // the step of that; 15 = done
    logic [2:0]  hm, vn;                             // an overlay pixel in pixels and lines
    logic        half;
    logic [14:0] ax, ay;                             // x, y times hm, vn
    logic [11:0] x0, y0, y0m;                        // the first pixel and line; y0 - 1
    logic        y0z;                                // y0 is 0
    logic [8:0]  ow;                                 // overlay pixels across
    logic [7:0]  oyl;                                // the last overlay line shown

    logic        in_y, win;
    logic [2:0]  hsub, vsub;
    logic [8:0]  ox;
    logic [7:0]  oy;

    wire [12:0] mw = {2'd0, hm, 8'd0};               // the menu's width in pixels
    wire [10:0] mh = half ? (v_tall ? 11'd64 : 11'd32)
                          : (v_tall ? {1'b0, vn, 7'd0} : {2'd0, vn, 6'd0});
    /* verilator lint_off UNUSEDSIGNAL */
    wire [12:0] cx = {1'b0, aw} - mw;                // twice the menu's left edge
    wire [12:0] cy = {1'b0, ah} - {2'd0, mh};
    /* verilator lint_on UNUSEDSIGNAL */
    wire [8:0]  iw = (v_w > 6'd32) ? 9'd256 : {v_w, 3'd0};
    wire [8:0]  ih = (v_h > 6'd16) ? 9'd128 : {v_h, 3'd0};
    wire [8:0]  oh = v_info ? ih : (v_tall ? 9'd128 : 9'd64);

    initial begin
        v_show = 1'b0; fresh = 1'b0; u = 3'd0;
        in_y = 1'b0; win = 1'b0; gk = 4'd15;
    end

    always_ff @(posedge vclk) begin
        u <= {u[1:0], upd};
        if (u[2] != u[1]) fresh <= 1'b1;

        if (ce) begin
            de_q <= i_de;
            vs_q <= i_vs;

            // a line's pixels and a frame's lines
            if (i_de && xn != 12'hFFF) xn <= xn + 12'd1;
            if (de_q && !i_de) begin
                aw <= xn;
                xn <= 12'd0;
                if (yn != 12'hFFF) yn <= yn + 12'd1;
            end

            // across a line
            if (!i_de)
                win <= 1'b0;
            else if (in_y && xn == x0 && ow != 9'd0) begin
                win  <= 1'b1;
                ox   <= 9'd0;
                hsub <= 3'd1;
            end else if (win) begin
                if (hsub == hm) begin
                    hsub <= 3'd1;
                    ox   <= ox + 9'd1;
                    if (ox + 9'd1 == ow) win <= 1'b0;
                end else
                    hsub <= hsub + 3'd1;
            end

            // down the frame, at a line's end for the next
            if (de_q && !i_de) begin
                if (in_y) begin
                    if (vsub == vn) begin
                        vsub <= 3'd1;
                        oy   <= oy + (half ? 8'd2 : 8'd1);
                        if (oy == oyl) in_y <= 1'b0;
                    end else
                        vsub <= vsub + 3'd1;
                end else if (v_show && !y0z && yn == y0m && gk == 4'd15) begin
                    in_y <= 1'b1;
                    oy   <= 8'd0;
                    vsub <= 3'd1;
                end
            end

            // a frame's start: the settings, the size, then the overlay's place
            if (i_vs && !vs_q) begin
                ah <= yn;
                yn <= 12'd0;
                in_y <= 1'b0;
                gk <= 4'd0;
                if (fresh) begin
                    fresh  <= 1'b0;
                    v_show <= c_show; v_info <= c_info; v_tall <= c_tall;
                    v_x <= c_x; v_y <= c_y; v_w <= c_w; v_h <= c_h;
                end
            end else case (gk)
            4'd0: begin
                hm   <= (aw[11:9] == 3'd0) ? 3'd1 : aw[11:9];
                vn   <= (ah < 12'd320) ? 3'd1 : (ah < 12'd640) ? 3'd2 : (ah < 12'd960) ? 3'd3
                      : (ah < 12'd1280) ? 3'd4 : 3'd5;
                half <= ah <= 12'd128;
                ax   <= 15'd0;
                ay   <= 15'd0;
                gk   <= 4'd1;
            end
            4'd1, 4'd2, 4'd3, 4'd4, 4'd5, 4'd6, 4'd7: begin
                if (gk[2:0] <= hm) ax <= ax + {3'd0, v_x};
                if (gk[2:0] <= vn) ay <= ay + {3'd0, v_y};
                gk <= gk + 4'd1;
            end
            4'd8: begin
                if (v_info) begin
                    x0 <= (ax[14:12] != 3'd0) ? 12'hFFF : ax[11:0];
                    y0 <= (ay[14:12] != 3'd0) ? 12'hFFF : ay[11:0];
                    ow <= iw;
                end else begin
                    x0 <= cx[12] ? 12'd0 : cx[12:1];
                    y0 <= cy[12] ? 12'd0 : cy[12:1];
                    ow <= 9'd256;
                end
                oyl <= 8'(oh - (half ? 9'd2 : 9'd1));
                gk  <= 4'd9;
            end
            4'd9: begin
                y0m <= y0 - 12'd1;
                y0z <= y0 == 12'd0;
                if (v_show && y0 == 12'd0 && oh != 9'd0) begin
                    in_y <= 1'b1;
                    oy   <= 8'd0;
                    vsub <= 3'd1;
                end
                if (oh == 9'd0) ow <= 9'd0;
                gk <= 4'd15;
            end
            default: ;
            endcase
        end
    end

    // the picture's byte for this pixel, two pixels on; the video waits for it
    logic [11:0] ra;
    logic [7:0]  rq;
    logic [23:0] rgb0, rgb1, rgb2;
    logic [2:0]  s0, s1, s2;                         // hs, vs, de
    logic        w1, w2;
    logic [2:0]  b1, b2;
    assign ra = {oy[6:3], ox[7:0]};
    dc_ram #(.AW(12), .DW(8)) u_pic (.wclk(clk), .we, .wa, .wd, .rclk(vclk), .rce(ce), .ra, .q(rq));

    wire lit = rq[b2];
    function automatic logic [7:0] dim(input logic [4:0] c, input logic [7:0] t);
        dim = {3'd0, c} + t;
    endfunction
    always_ff @(posedge vclk) if (ce) begin
        rgb0 <= i_rgb;            s0 <= {i_hs, i_vs, i_de};
        rgb1 <= rgb0; rgb2 <= rgb1;
        s1 <= s0; s2 <= s1;
        w1 <= win; w2 <= w1;
        b1 <= oy[2:0]; b2 <= b1;
        {o_hs, o_vs, o_de} <= s2;
        o_rgb <= !w2 ? rgb2
               : lit ? LIT
               : {dim(rgb2[23:19], TINT[23:16]), dim(rgb2[15:11], TINT[15:8]), dim(rgb2[7:3], TINT[7:0])};
    end
endmodule
