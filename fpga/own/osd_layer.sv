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
//              units of 8); x is kept for `menu_open` only. Hide ends the tall form. The fifth
//              word after the command is the turn, for a screen that stands on its side: bit 0
//              = the overlay is turned by a quarter, bit 1 = which way. Main sends 3 for
//              osd_rotate=1 ("rotate right", and an arcade game's direction "cw": a screen
//              turned clockwise) and 1 for osd_rotate=2 ("rotate left", "ccw"); a show without
//              the word is not turned.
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
// Turned (the show command's fifth word): the overlay's x runs down the frame and its y along
// the lines.
//
//   turn 3 (the screen turned clockwise): the overlay's x runs up the frame, its y from left to
//          right: overlay pixel (ox, oy) of a picture W wide is at (oy, W - 1 - ox);
//   turn 1 (counter-clockwise): its x runs down the frame, its y from right to left: (ox, oy)
//          of a picture H high is at (H - 1 - oy, ox);
//   an overlay pixel is as large as unturned with its two sizes changed over (as many pixels
//   along a line as it had lines, as many lines as it had pixels), so the menu is as large on
//   the screen as it was. Two kinds of picture have pixels that are not square: where the
//   lines are fewer than 320 (the 15 kHz pictures, 640 pixels on 240 or 288 lines) an overlay
//   pixel is 4 pixels along the line and 1 line, and where a line has fewer pixels than the
//   frame has lines (2560 x 1440, which comes as 1280 pixels a line) it is half as many pixels
//   as it had lines, rounded up, and twice as many lines as it had pixels (7 at most). No half
//   height;
//   the menu is centred, and where its 256 columns are more than the frame's lines (240) both
//   ends are cut by the same amount;
//   an info box stands at its (x, y) counted from the corner that is the top left for the
//   player: turn 3 from the frame's bottom left (x up the frame, y to the right), turn 1 from
//   its top right (x down the frame, y to the left). A box that begins above the frame is cut
//   there, one that begins more than 512 lines above it is not shown.
//
// The video leaves five pixels later, the syncs and de with it.
//
// A second picture may go through beside it (i_rgbx, o_rgbx): the same overlay laid over it,
// where it is four pixels behind i_rgb (its own stages before the overlay's last). The HDMI
// path's shadow mask comes in there (vid_mask.sv), so that the menu over it is not masked; the
// analog path has none and leaves o_rgbx unused.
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
    input  logic [23:0] i_rgbx,                      // a second picture, three pixels behind i_rgb
    output logic [23:0] o_rgbx,                      // the overlay over it, with o_rgb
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
    logic [1:0]  n_rot;                              // and the turn
    logic        tall;
    // what the video's side takes over, changed only together with `upd`
    logic        c_show, c_info, c_tall;
    logic [12:0] c_x, c_y;
    logic [5:0]  c_w, c_h;
    logic [1:0]  c_rot;
    logic        upd;
    // A turned info box stands at a place counted from the frame's far edge in one direction
    // (its x with turn 3, its y with turn 1): the box's own size in that direction goes into the
    // place here, where there is time, and the video's side takes the sum from the edge
    wire [8:0]   n_iw = (n_w > 6'd32) ? 9'd256 : {n_w, 3'd0};
    wire [8:0]   n_ih = (n_h > 6'd16) ? 9'd128 : {n_h, 3'd0};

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
                n_rot  <= 2'd0;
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
                    3'd4: n_rot <= word[1:0];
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
                c_x <= {1'b0, n_x} + ((n_rot == 2'd3) ? {4'd0, n_iw} : 13'd0);
                c_y <= {1'b0, n_y} + ((n_rot == 2'd1) ? {4'd0, n_ih} : 13'd0);
                c_w <= n_w; c_h <= n_h;
                c_rot <= n_rot;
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
    logic [12:0] v_x, v_y;
    logic [5:0]  v_w, v_h;
    logic [1:0]  v_rot;
    wire         trn = v_rot[0];                     // turned by a quarter
    wire         dir = v_rot[1];                     // 1: the overlay's x runs up the frame (turn 3); 0: its y runs right to left

    // the picture's size, counted
    logic        de_q, vs_q;
    logic [11:0] xn, yn;                             // the pixel in its line, the line in its frame
    logic [11:0] aw, ah;

    // the overlay's place, worked out after a frame's start
    logic [3:0]  gk;                                 // the step of that; 15 = done
    logic [2:0]  hm, vn;                             // an overlay pixel in pixels and lines, unturned
    logic        half;
    logic        slim;                               // the picture's pixels are twice as wide as high
    wire         flat = vn == 3'd1;                  // and here half as wide (a 15 kHz picture: fewer than 320 lines)
    logic [2:0]  fh, sv, hl;                         // the overlay's step along a line in pixels and down the frame in lines; fh - 1
    logic [15:0] ax, ay;                             // x, y times their step, or the frame's size less that (turned, from the far edge)
    logic [11:0] x0, y0, y0m;                        // the first pixel and line; y0 - 1
    logic        y0z;                                // y0 is 0
    logic [8:0]  ow;                                 // the overlay's steps across a line
    logic [7:0]  oys, oyl;                           // the first and the last step down the frame
    logic [3:0]  frr;                                // turned: the text row a video line begins with

    logic        in_y, win;
    logic [2:0]  hsub, vsub;
    logic [8:0]  ox;
    logic [7:0]  oy;
    // The picture's bit address for the pixel under way, kept in the memory's own form (the text
    // row, the column, the line in the row) so that nothing stands between this counter and the
    // memory's address but its own step: unturned the column counts along a line, turned the row
    // and the line in it do, up or down (which of them, and which way, is in the adders' second
    // number). Where a line's window begins is put into the counter while the video is blank (a
    // line's place changes at the line's end and the blanking after it is at least two pixels),
    // so a window's start needs no choice here: a bit of the memory's address is its own or the
    // step's, a function of three (it was one of four: start at 0, step, stay)
    logic [14:0] ra_q;
    wire [14:0]  ra_l = trn ? {frr, oy ^ {8{dir}}, {3{~dir}}} : {oy[6:3], 8'd0, oy[2:0]};
    wire [6:0]   ra_y = {ra_q[14:11], ra_q[2:0]} + {{6{trn & ~dir}}, trn};     // turned: one more, or one less
    wire [7:0]   ra_x = ra_q[10:3] + {7'd0, ~trn};                             // unturned: one more
    wire [14:0]  ra_s = {ra_y[6:3], ra_x, ra_y[2:0]};
    // across a line: the next clock's window, step and sub-pixel, and the memory's address with
    // them, so that its bit is there a clock earlier
    logic        win_n;
    logic [8:0]  ox_n;
    logic [2:0]  hsub_n;
    logic [14:0] ra;
    always_comb begin
        win_n = win; ox_n = ox; hsub_n = hsub; ra = ra_q;
        if (ce) begin
            if (!i_de)
                win_n = 1'b0;
            else if (in_y && xn == x0 && ow != 9'd0) begin
                win_n  = 1'b1;
                ox_n   = 9'd0;
                hsub_n = 3'd0;
            end else if (win) begin
                if (hsub == hl) begin
                    hsub_n = 3'd0;
                    ox_n   = ox + 9'd1;
                    if (ox + 9'd1 == ow) win_n = 1'b0;
                end else
                    hsub_n = hsub + 3'd1;
            end
            // the address without the window's start in front of it: a window starts once a line, so never while it is open
            if (i_de && win && hsub == hl) ra = ra_s;
        end
    end

    // the menu's size in pixels and lines (turned: its rows along the line, its 256 columns down)
    wire [12:0] mw = !trn ? {2'd0, fh, 8'd0} : v_tall ? {3'd0, fh, 7'd0} : {4'd0, fh, 6'd0};
    wire [10:0] mh = half ? (v_tall ? 11'd64 : 11'd32)
                   : trn  ? {sv, 8'd0}
                          : (v_tall ? {1'b0, sv, 7'd0} : {2'd0, sv, 6'd0});
    /* verilator lint_off UNUSEDSIGNAL */
    logic [12:0] cx, cy;                             // twice the menu's left edge and top (a clock behind)
    /* verilator lint_on UNUSEDSIGNAL */
    // registers: the settings change at a frame's start (step 0), and these are used from step 9 on
    logic [8:0] iw, ih;
    logic [8:0] oh;                                  // the overlay's lines shown
    logic [8:0] oc;                                  // and its columns
    always_ff @(posedge vclk) if (ce) begin
        iw <= (v_w > 6'd32) ? 9'd256 : {v_w, 3'd0};
        ih <= (v_h > 6'd16) ? 9'd128 : {v_h, 3'd0};
        oh <= v_info ? ih : (v_tall ? 9'd128 : 9'd64);
        oc <= v_info ? iw : 9'd256;
    end
    // x and y times their step: which step each takes, and whether it is taken from the far edge
    // (x takes the step down the frame when turned, y the one along a line.) The two steps as the
    // frame's size gives them, and how many times x and y are still to be added: counted down, so
    // that an addition waits for nothing but its own count (compared with the step's number, and
    // the step chosen by the turn in front of that, it was the overlay's longest way)
    wire [2:0]  fh_n = !trn ? hm : flat ? 3'd4 : slim ? {1'b0, vn[2:1]} + {2'd0, vn[0]} : vn;
    wire [2:0]  sv_n = !trn ? vn : flat ? 3'd1 : slim ? (hm[2] ? 3'd7 : {hm[1:0], 1'b0}) : hm;
    logic [2:0] kx, ky;
    wire        lend = de_q && !i_de;                // a line's end
    wire        pre  = gk == 4'd11 && ax[15];        // a line of a turned overlay above the frame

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
            cx   <= {1'b0, aw} - mw;
            cy   <= {1'b0, ah} - {2'd0, mh};

            // a line's pixels and a frame's lines
            if (i_de && xn != 12'hFFF) xn <= xn + 12'd1;
            if (de_q && !i_de) begin
                aw <= xn;
                xn <= 12'd0;
                if (yn != 12'hFFF) yn <= yn + 12'd1;
            end

            // across a line
            win <= win_n; ox <= ox_n; hsub <= hsub_n;
            ra_q <= i_de ? ra : ra_l;

            // down the frame, at a line's end for the next (and for each line of a turned overlay
            // that lies above the frame, before the first line: step 11 below)
            if (lend || pre) begin
                if (in_y) begin
                    if (vsub == sv) begin
                        vsub <= 3'd1;
                        oy   <= oy + (half ? 8'd2 : 8'd1);
                        if (oy == oyl) in_y <= 1'b0;
                    end else
                        vsub <= vsub + 3'd1;
                end else if (lend && v_show && !y0z && yn == y0m && gk == 4'd15) begin
                    in_y <= 1'b1;
                    oy   <= oys;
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
                    v_rot <= c_rot;
                end
            end else case (gk)
            4'd0: begin
                hm   <= (aw[11:9] == 3'd0) ? 3'd1 : aw[11:9];
                vn   <= (ah < 12'd320) ? 3'd1 : (ah < 12'd640) ? 3'd2 : (ah < 12'd960) ? 3'd3
                      : (ah < 12'd1280) ? 3'd4 : 3'd5;
                half <= ah <= 12'd128 && !trn;
                slim <= aw < ah;
                ax   <= (trn && dir)  ? {4'd0, ah} : 16'd0;
                ay   <= (trn && !dir) ? {4'd0, aw} : 16'd0;
                gk   <= 4'd1;
            end
            4'd1: begin
                fh <= fh_n;
                sv <= sv_n;
                kx <= trn ? sv_n : fh_n;
                ky <= trn ? fh_n : sv_n;
                gk <= 4'd2;
            end
            4'd2, 4'd3, 4'd4, 4'd5, 4'd6, 4'd7, 4'd8: begin
                hl <= fh - 3'd1;
                if (kx != 3'd0) begin
                    ax <= (trn && dir)  ? ax - {3'd0, v_x} : ax + {3'd0, v_x};
                    kx <= kx - 3'd1;
                end
                if (ky != 3'd0) begin
                    ay <= (trn && !dir) ? ay - {3'd0, v_y} : ay + {3'd0, v_y};
                    ky <= ky - 3'd1;
                end
                gk <= gk + 4'd1;
            end
            4'd9: begin
                if (v_info) begin
                    if (!trn) begin
                        x0 <= (ax[15:12] != 4'd0) ? 12'hFFF : ax[11:0];
                        y0 <= (ay[15:12] != 4'd0) ? 12'hFFF : ay[11:0];
                    end else begin
                        x0 <= ay[15] ? 12'd0 : (ay[14:12] != 3'd0) ? 12'hFFF : ay[11:0];
                        y0 <= ax[15] ? ((ax[14:9] == 6'h3F) ? 12'd0 : 12'hFFF)
                            : (ax[14:12] != 3'd0) ? 12'hFFF : ax[11:0];
                    end
                end else begin
                    x0 <= cx[12] ? 12'd0 : cx[12:1];
                    y0 <= cy[12] ? 12'd0 : cy[12:1];
                    ax <= {{4{cy[12]}}, cy[12:1]};   // turned: the menu's lines above the frame, as a negative number
                end
                ow  <= trn ? oh : oc;
                oyl <= !trn ? 8'(oh - (half ? 9'd2 : 9'd1)) : (dir || !v_info) ? 8'd255 : 8'(iw - 9'd1);
                oys <= (trn && dir && v_info) ? 8'(9'd256 - iw) : 8'd0;
                frr <= dir ? 4'd0 : 4'(oh[7:3] - 5'd1);
                gk  <= 4'd10;
            end
            4'd10: begin
                y0m <= y0 - 12'd1;
                y0z <= y0 == 12'd0;
                if (v_show && y0 == 12'd0 && oh != 9'd0) begin
                    in_y <= 1'b1;
                    oy   <= oys;
                    vsub <= 3'd1;
                end
                if (oh == 9'd0 || oc == 9'd0) ow <= 9'd0;
                gk <= (v_show && trn && ax[15] && y0 == 12'd0) ? 4'd11 : 4'd15;
            end
            // a turned overlay that begins above the frame: its lines up to the frame's first are
            // gone through here, one a clock (`pre` above), long before that line comes
            4'd11: if (ax[15]) ax <= ax + 16'd1; else gk <= 4'd15;
            default: ;
            endcase
        end
    end

    // the picture's bit for this pixel, two pixels on; the video waits for it. The memory is
    // written a byte at a time and read a bit at a time (its address the byte's and the bit's),
    // at the pixel's place as ox takes it (oy stands long before a line's window), so that the
    // bit is there a clock before it is used: it goes into a register for each lane (the HDMI
    // path has two pictures, 48 output bits), each lane with its own copy of the window flag
    // too. (The memory is four blocks: the bit comes through a choice of four.) The bit takes a
    // register more on its way (lit0), the video and the window with it: from the memory's
    // place to the HDMI lanes' output registers was one route, 0.77 ns late at 148.5 MHz in core
    // 1.6.0's sweep (seed 26).
    logic        q_lit, lit0;
    (* dont_merge *) logic lit, litx;
    logic [23:0] rgb0, rgb1, rgb2, rgb3;
    logic [2:0]  s0, s1, s2, s3;                     // hs, vs, de
    logic        w1, w2;
    (* dont_merge *) logic w3, w3x;
    dc_ram_nw #(.AW(12), .WW(8), .RL(3)) u_pic (.wclk(clk), .we, .wa, .wd, .rclk(vclk), .rce(ce), .ra, .q(q_lit));

    function automatic logic [7:0] dim(input logic [4:0] c, input logic [7:0] t);
        dim = {3'd0, c} + t;
    endfunction
    always_ff @(posedge vclk) if (ce) begin
        rgb0 <= i_rgb;            s0 <= {i_hs, i_vs, i_de};
        rgb1 <= rgb0; rgb2 <= rgb1; rgb3 <= rgb2;
        s1 <= s0; s2 <= s1; s3 <= s2;
        w1 <= win; w2 <= w1; w3 <= w2; w3x <= w2;
        lit0 <= q_lit; lit <= lit0; litx <= lit0;
        {o_hs, o_vs, o_de} <= s3;
        o_rgb <= !w3 ? rgb3
               : lit ? LIT
               : {dim(rgb3[23:19], TINT[23:16]), dim(rgb3[15:11], TINT[15:8]), dim(rgb3[7:3], TINT[7:0])};
        o_rgbx <= !w3x ? i_rgbx
                : litx ? LIT
                : {dim(i_rgbx[23:19], TINT[23:16]), dim(i_rgbx[15:11], TINT[15:8]), dim(i_rgbx[7:3], TINT[7:0])};
    end
endmodule
