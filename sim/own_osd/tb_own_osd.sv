// tb_own_osd.sv - Bench of fpga/own/osd_layer.sv
//
// Plays main (the picture's bytes, show, hide, info boxes) on one clock and a video signal on
// another, and compares every pixel that leaves the overlay with a reference worked out here
// from doc/FRAMEWORK_INTERFACE.md section 6: sizes from 200 x 120 to 1920 x 1080, a pixel a
// clock and a pixel every second clock, the menu in both forms and info boxes, and commands at
// any time of a frame (checked once they have settled); frames whose front porch is longer by
// one line to 4,091 (the output stage waiting for a frame, section 17) and the frames after
// them. The second lane (section 24.5: the HDMI path's masked picture) carries the picture
// inverted, four pixels behind it as the overlay takes it, and has to leave with the same
// overlay over it. Then the same for a turned screen (the show command's fifth word, 3 and 1):
// the menu in both forms and info boxes at the sizes the framework's two paths carry (the
// 15 kHz pictures as 640 pixels a line, 2560 x 1440 as 1280), where the menu is cut at both
// ends, where a box begins above the frame, and commands at any time with the turn changing.
// The pixels of the part before are counted on their own line: it is what the bench checked
// before the turn was built, with the same numbers.

`timescale 1ns/1ps
module tb_own_osd;
    localparam logic [23:0] LIT = 24'hFEF100, TINT = 24'h101010;

    logic clk = 0, vclk = 0, rst = 1;
    real  vper = 6.7;
    always #5 clk = ~clk;
    always #(vper / 2.0) vclk = ~vclk;

    logic        stb = 0, sel = 0;
    logic [15:0] word = 0;
    logic        menu_open;
    logic        ce = 1, half_rate = 0;
    logic [23:0] i_rgb = 0, o_rgb, i_rgbx, o_rgbx;
    logic        i_hs = 0, i_vs = 0, i_de = 0, o_hs, o_vs, o_de;

    osd_layer #(.LIT(LIT), .TINT(TINT)) dut (.*);

    int errors = 0, checks = 0, lit_seen = 0, win_seen = 0, turned_seen = 0;
    task automatic err(input string s);
        errors++;
        if (errors < 20) $display("ERROR %0t: %s", $time, s);
    endtask

    // ---- main ----
    logic [7:0] pic [4096];
    logic       m_show = 0, m_info = 0, m_tall = 0, m_open = 0;
    int         m_x = 0, m_y = 0, m_w = 0, m_h = 0;
    int         m_rot = 0;                           // the turn main sends with its shows from now on: 0, 1 or 3
    int         m_r = 0;                             // and the one the overlay has

    task automatic put(input logic [15:0] w);
        int gap = $urandom_range(0, 3);
        @(negedge clk); word = w; stb = 1;
        @(negedge clk); stb = 0;
        repeat (gap) @(negedge clk);
    endtask
    task automatic begin_t();  @(negedge clk); sel = 1; endtask
    task automatic end_t();    @(negedge clk); sel = 0; repeat (3) @(negedge clk); endtask

    // n bytes into the picture from text row r on
    task automatic wr_rows(input int r, input int n);
        int a = (r & 15) * 256;
        begin_t();
        put(16'(8'h20 | r) | (16'($urandom) & 16'hFF00));
        for (int i = 0; i < n; i++) begin
            logic [7:0] b = 8'($urandom);
            put({8'($urandom), b});
            pic[a & 4095] = b;
            a++;
        end
        if (r & 8) m_tall = 1;
        end_t();
    endtask
    task automatic show_menu();
        begin_t(); put(16'h0041);
        // main sends the five words with every show; a show without them is not turned
        if (m_rot != 0) begin
            repeat (4) put(16'd0);
            put(16'(m_rot) | (16'($urandom) & 16'hFFFC));
        end
        end_t();
        m_show = 1; m_info = 0; m_open = 1; m_r = m_rot;
    endtask
    task automatic hide();
        begin_t(); put(16'h0040); end_t();
        m_show = 0; m_info = 0; m_tall = 0; m_open = 0; m_r = 0;
    endtask
    task automatic show_info(input int x, input int y, input int w, input int h);
        begin_t(); put(16'h0045); put(16'(x)); put(16'(y)); put(16'(w)); put(16'(h)); put(16'(m_rot)); end_t();
        m_show = 1; m_info = 1; m_open = 0; m_r = m_rot;
        m_x = x; m_y = y; m_w = w; m_h = h;
    endtask

    // ---- the video ----
    int aw = 640, ah = 240;
    int f_no = 0;
    // what the frame under way shows: taken at its start
    logic f_show = 0, f_info = 0, f_tall = 0;
    int   f_x, f_y, f_w, f_h, f_aw, f_ah, f_rot = 0;
    bit   f_check = 0;

    function automatic logic [23:0] colour(input int f, input int x, input int y);
        int unsigned h = 32'(f) * 32'h9E3779B1 + 32'(x) * 32'h85EBCA6B + 32'(y) * 32'hC2B2AE35;
        h ^= h >> 15; h *= 32'h2C1B3C6D; h ^= h >> 13;
        return h[23:0];
    endfunction

    // the inputs change a little after the clock's edge
    int cur_x = -1, cur_y = -1;                      // the pixel on the input: -1 outside
    task automatic tick(input logic de, input logic hs, input logic vs, input logic [23:0] c,
                        input int x, input int y);
        if (half_rate) begin
            @(posedge vclk); #0.3; ce = 0;
        end
        @(posedge vclk); #0.3;
        ce = 1; i_de = de; i_hs = hs; i_vs = vs; i_rgb = c;
        cur_x = x; cur_y = y;
    endtask

    task automatic line(input logic vs, input int y, input int w, input int hb);
        for (int x = 0; x < w; x++)
            tick(y >= 0, 0, vs, (y >= 0) ? colour(f_no, x, y) : 24'($urandom), (y >= 0) ? x : -1, y);
        for (int x = 0; x < hb; x++)
            tick(0, x >= 2 && x < hb - 2, vs, 24'($urandom), -1, y);
    endtask

    // one frame: vertical sync, back porch, the picture, a front porch (`more` lines longer: the
    // output stage waited for a frame)
    task automatic frame(input bit check, input int more = 0);
        f_no++;
        f_show = m_show; f_info = m_info; f_tall = m_tall;
        f_x = m_x; f_y = m_y; f_w = m_w; f_h = m_h; f_aw = aw; f_ah = ah; f_rot = m_r;
        f_check = check;
        line(1, -1, aw, 12);
        line(1, -1, aw, 12);
        line(0, -1, aw, 12);
        for (int y = 0; y < ah; y++) line(0, y, aw, 12);
        repeat (1 + more) line(0, -1, aw, 12);
    endtask
    // blank lines while main is busy
    bit idle_run = 0;
    task automatic idle();
        while (idle_run) line(0, -1, 64, 12);
    endtask

    // ---- the reference ----
    function automatic logic [23:0] expect_px(input int x, input int y, input logic [23:0] c);
        int hm, vn, ow, oh, x0, y0, lines, ox, oy;
        bit half;
        hm = (f_aw / 512 < 1) ? 1 : f_aw / 512;
        vn = (f_ah < 320) ? 1 : (f_ah < 640) ? 2 : (f_ah < 960) ? 3 : (f_ah < 1280) ? 4 : 5;
        half = f_ah <= 128;
        if (!f_show) return c;
        if (f_rot[0]) begin
            // Turned: the overlay's rows lie along the line, `fh` pixels each, its columns down the
            // frame, `sv` lines each. Turn 3 (f_rot[1]): the columns run up the frame, the rows to
            // the right; turn 1: the columns down, the rows to the left
            bit turn3 = f_rot[1];
            int fh, sv, rows, cols, xs, ys, j, k;
            if (f_ah < 320)        begin fh = 4; sv = 1; end                 // the 15 kHz pictures
            else if (f_aw < f_ah)  begin fh = (vn + 1) / 2; sv = (hm > 3) ? 7 : 2 * hm; end   // each pixel sent twice
            else                   begin fh = vn; sv = hm; end
            if (f_info) begin
                cols = (f_w * 8 > 256) ? 256 : f_w * 8;
                rows = (f_h * 8 > 128) ? 128 : f_h * 8;
                if (cols == 0 || rows == 0) return c;
                if (turn3) begin                     // the player's top left is the frame's bottom left
                    xs = f_y * fh;
                    ys = f_ah - (f_x + cols) * sv;
                    if (xs >= 4096 || ys < -512) return c;
                end else begin                       // and here its top right
                    ys = f_x * sv;
                    xs = f_aw - (f_y + rows) * fh;
                    if (xs < 0) xs = 0;
                    if (ys >= 4096) return c;
                end
            end else begin
                cols = 256;
                rows = f_tall ? 128 : 64;
                xs = (f_aw - rows * fh < 0) ? 0 : (f_aw - rows * fh) / 2;
                ys = (f_ah - cols * sv) >>> 1;       // above the frame: both ends cut
            end
            if (x < xs || x >= xs + rows * fh || y < ys || y >= ys + cols * sv) return c;
            j = (x - xs) / fh;
            k = (y - ys) / sv;
            oy = turn3 ? j : rows - 1 - j;
            ox = turn3 ? cols - 1 - k : k;
            turned_seen++;
        end else begin
        if (f_info) begin
            ow = (f_w * 8 > 256) ? 256 : f_w * 8;
            oh = (f_h * 8 > 128) ? 128 : f_h * 8;
            x0 = f_x * hm;
            y0 = f_y * vn;
        end else begin
            ow = 256;
            oh = f_tall ? 128 : 64;
            x0 = (f_aw - 256 * hm < 0) ? 0 : (f_aw - 256 * hm) / 2;
        end
        lines = half ? oh / 2 : oh * vn;
        if (!f_info) y0 = (f_ah - lines < 0) ? 0 : (f_ah - lines) / 2;
        if (x < x0 || x >= x0 + ow * hm || y < y0 || y >= y0 + lines) return c;
        ox = (x - x0) / hm;
        oy = half ? 2 * (y - y0) : (y - y0) / vn;
        end
        win_seen++;
        if (pic[(oy / 8) * 256 + ox][oy % 8]) begin
            lit_seen++;
            return LIT;
        end
        return {8'(c[23:19]) + TINT[23:16], 8'(c[15:11]) + TINT[15:8], 8'(c[7:3]) + TINT[7:0]};
    endfunction

    // what entered five pixels ago leaves now
    typedef struct packed { logic de, hs, vs; logic [23:0] c; logic [15:0] x, y; logic chk; } px_t;
    px_t d [5];
    assign i_rgbx = ~d[3].c;                         // the second picture: four pixels behind
    int lane_checks = 0;
    always @(posedge vclk) if (ce) begin
        px_t n;
        n.de = i_de; n.hs = i_hs; n.vs = i_vs; n.c = i_rgb;
        n.x = 16'(cur_x); n.y = 16'(cur_y); n.chk = f_check;
        d[4] <= d[3]; d[3] <= d[2]; d[2] <= d[1]; d[1] <= d[0]; d[0] <= n;
        if (!rst && f_no > 1) begin
            if ({o_de, o_hs, o_vs} !== {d[4].de, d[4].hs, d[4].vs})
                err($sformatf("syncs %b%b%b, expected %b%b%b", o_de, o_hs, o_vs, d[4].de, d[4].hs, d[4].vs));
            if (d[4].de && d[4].chk) begin
                logic [23:0] e = expect_px(int'(d[4].x), int'(d[4].y), d[4].c);
                checks++;
                if (o_rgb !== e)
                    err($sformatf("frame %0d pixel (%0d, %0d): %06x, expected %06x", f_no, d[4].x, d[4].y, o_rgb, e));
                e = expect_px(int'(d[4].x), int'(d[4].y), ~d[4].c);
                lane_checks++;
                if (o_rgbx !== e)
                    err($sformatf("frame %0d pixel (%0d, %0d), the second picture: %06x, expected %06x", f_no, d[4].x, d[4].y, o_rgbx, e));
            end
        end
    end

    // main works while the video idles, then some frames are checked
    task automatic quiet(input int n);
        idle_run = 0;
        repeat (n) frame(1);
    endtask
    task automatic busy_begin();  idle_run = 1; fork idle(); join_none  endtask
    task automatic busy_end();
        repeat (12) @(posedge vclk);
        idle_run = 0;
        wait (cur_x == -1);
        // the idle line under way ends
        repeat (80 * (half_rate ? 2 : 1)) @(posedge vclk);
    endtask

    task automatic size(input int w, input int h, input bit hr, input real per);
        aw = w; ah = h; half_rate = hr; vper = per;
        f_check = 0;
        frame(0); frame(0);                          // the overlay counts the new size
    endtask

    task automatic scene(input int w, input int h, input bit hr, input real per, input int frames);
        int lw0 = lit_seen;
        size(w, h, hr, per);
        // the menu, eight rows
        busy_begin(); wr_rows(0, 2048); show_menu(); busy_end();
        frame(1);
        if (menu_open !== 1) err("menu_open not set by show");
        // tall: rows 8 to 15 too
        busy_begin(); wr_rows(8, 2048); busy_end();
        repeat (frames) frame(1);
        // a longer front porch, and the frame after it
        frame(1, $urandom_range(1, 60)); frame(1);
        // a few bytes somewhere, running over a row's end and the picture's
        busy_begin(); wr_rows($urandom_range(0, 15), $urandom_range(1, 700)); wr_rows(15, 300); busy_end();
        frame(1);
        // hidden: the video as it came, and the tall form is over
        busy_begin(); hide(); busy_end();
        frame(1);
        if (menu_open !== 0) err("menu_open not cleared by hide");
        busy_begin(); show_menu(); busy_end();
        frame(1);
        // info boxes
        busy_begin(); show_info($urandom_range(0, 60), $urandom_range(0, 30), $urandom_range(1, 32), $urandom_range(1, 8)); busy_end();
        frame(1);
        if (menu_open !== 0) err("menu_open set by an info box");
        busy_begin(); show_info(0, 0, 40, 20); busy_end();
        frame(1);
        busy_begin(); show_info($urandom_range(100, 600), $urandom_range(40, 200), 12, 3); busy_end();
        frame(1);
        busy_begin(); hide(); busy_end();
        frame(1);
        if (lit_seen == lw0) err("no lit pixel seen in a scene");
    endtask

    // the longest front porches: more than 2,048 lines, and 4,095 in all
    task automatic long_porches();
        size(300, 120, 0, 11.0);
        busy_begin(); show_menu(); busy_end();
        frame(1, 2100); frame(1);
        busy_begin(); show_info(3, 5, 20, 6); busy_end();
        frame(1, 4091); frame(1);
        // shown and hidden while the front porch lasts: the next frame has it
        fork
            begin repeat (500000) @(posedge clk); hide(); end
            frame(1, 3000);
        join
        frame(1);
        busy_begin(); hide(); busy_end();
    endtask

    // the sizes at which an overlay pixel grows
    task automatic at_size(input int w, input int h);
        size(w, h, 0, 9.0);
        busy_begin(); show_menu(); busy_end();
        frame(1);
        busy_begin(); hide(); busy_end();
    endtask

    // commands at any time of a frame; checked once two quiet frames have passed
    task automatic storm();
        size(640, 240, 0, 13.3);
        fork
            begin
                repeat (30) begin
                    repeat ($urandom_range(100, 30000)) @(posedge clk);
                    case ($urandom_range(0, 4))
                    0: wr_rows($urandom_range(0, 15), $urandom_range(1, 600));
                    1: show_menu();
                    2: hide();
                    3: show_info($urandom_range(0, 300), $urandom_range(0, 100), $urandom_range(0, 40), $urandom_range(0, 20));
                    4: wr_rows($urandom_range(0, 7), 256);
                    endcase
                end
            end
            begin
                f_check = 0;
                repeat (14) frame(0);
            end
        join
        frame(0); frame(0);
        repeat (2) frame(1);
        busy_begin(); hide(); busy_end();
        frame(1);
    endtask

    // a turned screen: the menu in both forms, a longer front porch, info boxes where main puts
    // them (20, 10 and 20, 30) and elsewhere, one larger than the picture and one far out
    task automatic turned(input int rot, input int w, input int h, input bit hr, input real per);
        int lw0 = lit_seen, tw0 = turned_seen;
        m_rot = rot;
        size(w, h, hr, per);
        busy_begin(); wr_rows(0, 2048); show_menu(); busy_end();
        frame(1);
        if (menu_open !== 1) err("menu_open not set by a turned show");
        busy_begin(); wr_rows(8, 2048); busy_end();
        frame(1);
        frame(1, $urandom_range(1, 60)); frame(1);
        busy_begin(); hide(); busy_end();
        frame(1);
        busy_begin(); show_info(20, 10, $urandom_range(1, 32), $urandom_range(1, 16)); busy_end();
        frame(1);
        if (menu_open !== 0) err("menu_open set by a turned info box");
        busy_begin(); show_info($urandom_range(0, 60), $urandom_range(0, 30), $urandom_range(1, 32), $urandom_range(1, 8)); busy_end();
        frame(1);
        busy_begin(); show_info(0, 0, 40, 20); busy_end();
        frame(1);
        busy_begin(); show_info($urandom_range(100, 600), $urandom_range(40, 200), 12, 3); busy_end();
        frame(1);
        busy_begin(); show_info(20, 30, 32, 16); busy_end();
        frame(1);
        busy_begin(); hide(); busy_end();
        frame(1);
        if (lit_seen == lw0 || turned_seen == tw0) err("no lit pixel seen in a turned scene");
        m_rot = 0;
    endtask
    // the turned menu alone, at the sizes where the kind of picture changes
    task automatic turned_at(input int rot, input int w, input int h);
        m_rot = rot;
        size(w, h, 0, 9.0);
        busy_begin(); show_menu(); busy_end();
        frame(1);
        busy_begin(); hide(); busy_end();
        m_rot = 0;
    endtask
    // commands at any time of a frame with the turn changing; checked once two quiet frames have passed
    task automatic storm_turned();
        size(640, 240, 0, 13.3);
        fork
            begin
                repeat (40) begin
                    repeat ($urandom_range(100, 30000)) @(posedge clk);
                    case ($urandom_range(0, 2)) 0: m_rot = 0; 1: m_rot = 1; 2: m_rot = 3; endcase
                    case ($urandom_range(0, 4))
                    0: wr_rows($urandom_range(0, 15), $urandom_range(1, 600));
                    1: show_menu();
                    2: hide();
                    3: show_info($urandom_range(0, 300), $urandom_range(0, 100), $urandom_range(0, 40), $urandom_range(0, 20));
                    4: wr_rows($urandom_range(0, 7), 256);
                    endcase
                end
            end
            begin
                f_check = 0;
                repeat (18) frame(0);
            end
        join
        frame(0); frame(0);
        repeat (2) frame(1);
        busy_begin(); hide(); busy_end();
        frame(1);
        m_rot = 0;
    endtask

    initial begin
        for (int i = 0; i < 4096; i++) pic[i] = 8'hxx;
        repeat (8) @(posedge clk);
        rst = 0;
        // what the picture's memory holds before main writes it is not known: write it all first
        size(640, 240, 0, 13.3);
        busy_begin(); wr_rows(0, 4096); hide(); busy_end();

        scene(640, 240, 1, 20.0, 2);                 // 15 kHz: a pixel every second clock
        scene(640, 480, 0, 40.0, 1);
        scene(300, 120, 0, 11.0, 2);                 // half height
        scene(200, 100, 1, 9.0, 1);                  // narrower than the menu
        scene(1280, 720, 0, 6.7, 1);
        scene(1920, 1080, 0, 6.1, 1);
        scene(1024, 1300, 0, 7.3, 1);                // five lines an overlay pixel
        long_porches();
        begin
            int hs [10] = '{128, 129, 319, 320, 639, 640, 959, 960, 1279, 1280};
            int ws [6]  = '{1023, 1024, 1535, 1536, 255, 257};
            foreach (hs[i]) at_size(260, hs[i]);
            foreach (ws[i]) at_size(ws[i], 130);
        end
        storm();
        $display("unturned: %0d pixels checked (%0d in an overlay, %0d lit), %0d errors", checks, win_seen, lit_seen, errors);
        if (turned_seen != 0) err("a turned pixel before a turned show");

        // a turned screen, both ways: the sizes the framework's two paths carry, then the bench's small ones
        begin
            int rots [2] = '{3, 1};
            foreach (rots[r]) begin
                int t0 = turned_seen;
                turned(rots[r], 640, 240, 1, 20.0);      // 15 kHz: a pixel every second clock; 256 columns on 240 lines
                turned(rots[r], 640, 288, 1, 20.0);
                turned(rots[r], 640, 480, 0, 40.0);
                turned(rots[r], 1280, 720, 0, 6.7);
                turned(rots[r], 1920, 1080, 0, 6.1);
                turned(rots[r], 1280, 1440, 0, 7.3);     // 2560 x 1440 as the FPGA sends it
                turned(rots[r], 300, 120, 0, 11.0);
                turned(rots[r], 200, 100, 1, 9.0);       // narrower than the menu is high
                begin
                    int ws [10] = '{260, 260, 260, 260, 260, 1535, 1024, 2047, 1920, 700};
                    int hs [10] = '{129, 131, 259, 260, 261, 130, 513, 1024, 800, 319};
                    foreach (ws[i]) turned_at(rots[r], ws[i], hs[i]);
                end
                $display("turn %0d: %0d pixels of a turned overlay", rots[r], turned_seen - t0);
            end
        end
        storm_turned();
        // a show without the five words after a turned one is not turned
        size(640, 480, 0, 40.0);
        m_rot = 3;
        busy_begin(); wr_rows(0, 2048); show_menu(); busy_end();
        frame(1);
        m_rot = 0;
        begin
            int t0 = turned_seen, w0 = win_seen;
            busy_begin(); show_menu(); busy_end();
            frame(1); frame(1);
            if (turned_seen != t0 || win_seen == w0) err("a show without the turn's word is still turned");
        end
        busy_begin(); hide(); busy_end();
        frame(1);

        $display("tb_own_osd: %0d pixels checked (%0d in an overlay, %0d lit; the overlay's places counted for both pictures), %0d of the second picture, %0d errors",
                 checks, win_seen, lit_seen, lane_checks, errors);
        if (errors == 0 && checks > 1000000 && lit_seen > 10000 && lane_checks == checks && turned_seen > 1000000) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    initial begin
        #8s;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
