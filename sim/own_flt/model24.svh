// model24.svh - doc/FRAMEWORK_INTERFACE.md sections 24.4 and 24.5 as a bench's model
//
// Included into a bench module that defines, before the include,
//
//   function automatic logic [23:0] src_px(input int line, input int col);
//
// the framebuffer's pixel {R, G, B} at a line and column of the frame the model describes.
// Everything here is written from the section's words, not from the hardware's way of doing it:
// the table's place by exact integers, every tap's weight looked up and multiplied out, down
// the frame first. The rule for a direction where the picture is smaller than the framebuffer
// is the section's to leave to the framework (fpga/own/README.md, "Filter tables and shadow
// masks"): across nearest pixels, down the frame the old "between two" lines down to half the
// size and nearest below that (the steps and weights of vid_scale.sv's head, 0 and 2).

// ---- the filter tables, as main has written them: [0] across, [1] down; 10-bit signed ----
int     m24_tab [2][64][4];

// the power-up content (24.3): phases 0 to 31 128 at tap 1, phases 32 to 63 128 at tap 2
task automatic m24_tab_nearest(input int d);
    for (int p = 0; p < 64; p++)
        for (int t = 0; t < 4; t++)
            m24_tab[d][p][t] = ((p < 32 && t == 1) || (p >= 32 && t == 2)) ? 128 : 0;
endtask

// ---- a frame: each direction's taps for every picture pixel ----
// [0] across (index: the picture's column), [1] down (its line). A tap: the framebuffer's
// pixel or line, its weight; the sum is divided by 2^sh, rounded to the nearest (2^(sh-1)
// added, shifted keeping the sign) and kept within 0 to 255; sh 0: the one pixel as it is.
int     m24_n  [2][8192];
int     m24_i  [2][8192][4];
int     m24_w  [2][8192][4];
int     m24_sh [2][8192];
int     m24_mode [2];                                // 0 nearest, 2 between two, 3 the table
int     m24_S [2], m24_D [2];

function automatic longint m24_floordiv(input longint a, input longint b);   // b > 0
    longint q = a / b;
    if (a % b != 0 && a < 0) q = q - 1;
    return q;
endfunction

// The direction's steps for n picture pixels: S framebuffer pixels shown as D (= n).
// mode 3: the table (24.4); 0 and 2 the steppings of today (step = S * 2^20 / D, truncated).
task automatic m24_steps(input int d, input int mode, input int S, input int D);
    longint step = (longint'(S) << 20) / longint'(D);
    if (step >= (64'd1 << 26)) step = (64'd1 << 26) - 1;
    m24_mode[d] = mode; m24_S[d] = S; m24_D[d] = D;
    for (int i = 0; i < D; i++) begin
        if (mode == 3) begin
            // u = (i + 1/2) S / D - 1/2 = N / 2D, N = (2i + 1) S - D; k = floor(u); the phase
            // floor(64 (u - k)); the taps k - 1 to k + 2, those beyond an edge at the edge
            longint N = longint'(2 * i + 1) * longint'(S) - longint'(D);
            longint k = m24_floordiv(N, 2 * longint'(D));
            longint rem = N - k * 2 * longint'(D);
            int ph = int'((64 * rem) / (2 * longint'(D)));
            m24_n[d][i] = 4; m24_sh[d][i] = 7;
            for (int t = 0; t < 4; t++) begin
                longint j = k - 1 + t;
                if (j < 0) j = 0;
                if (j > S - 1) j = S - 1;
                m24_i[d][i][t] = int'(j);
                m24_w[d][i][t] = m24_tab[d][ph][t];
            end
        end else begin
            longint u = (mode == 2) ? (step >> 1) - (longint'(1) << 19) + longint'(i) * step : (step >> 1) + longint'(i) * step;
            int j = int'(u >> 20), w = int'((u >> 12) & 255);
            if (mode == 2 && w != 0) begin
                m24_n[d][i] = 2; m24_sh[d][i] = 8;
                m24_i[d][i][0] = j;     m24_w[d][i][0] = 256 - w;
                m24_i[d][i][1] = j + 1; m24_w[d][i][1] = w;
            end else begin                           // nearest, or between two with all of the first
                m24_n[d][i] = 1; m24_sh[d][i] = 0;
                m24_i[d][i][0] = j;     m24_w[d][i][0] = 1;
            end
        end
    end
endtask

// Which rule each direction takes (24.4 and the framework's choices): the filter's number 0
// gives nearest pixels; otherwise the table where the picture is no smaller than the
// framebuffer; where it is smaller, across nearest pixels, down the frame between two lines
// down to half the size and nearest below that.
task automatic m24_frame(input bit filter, input int sw, input int sh, input int pw, input int ph);
    int mh, mv;
    if (!filter) begin mh = 0; mv = 0; end
    else begin
        mh = (pw >= sw) ? 3 : 0;
        mv = (ph >= sh) ? 3 : (sh <= 2 * ph) ? 2 : 0;
    end
    m24_steps(0, mh, sw, pw);
    m24_steps(1, mv, sh, ph);
endtask

function automatic int m24_round(input longint s, input int sh);
    longint v;
    if (sh == 0) v = s;
    else v = (s + (longint'(1) << (sh - 1))) >>> sh;     // (signed throughout: the shift keeps the sign)
    if (v < 0) v = 0;
    if (v > 255) v = 255;
    return int'(v);
endfunction

// picture pixel (px, py): down the frame at each column the taps across reach, each kept
// within 0 to 255, then across
function automatic logic [23:0] m24_pixel(input int px, input int py);
    logic [23:0] o;
    int col [4], v [4][3];
    for (int t = 0; t < m24_n[0][px]; t++) begin
        longint s [3] = '{0, 0, 0};
        col[t] = m24_i[0][px][t];
        for (int u = 0; u < m24_n[1][py]; u++) begin
            logic [23:0] p = src_px(m24_i[1][py][u], col[t]);
            for (int c = 0; c < 3; c++) s[c] += longint'(m24_w[1][py][u]) * longint'(p[c*8 +: 8]);
        end
        for (int c = 0; c < 3; c++) v[t][c] = m24_round(s[c], m24_sh[1][py]);
    end
    for (int c = 0; c < 3; c++) begin
        longint s = 0;
        for (int t = 0; t < m24_n[0][px]; t++) s += longint'(m24_w[0][px][t]) * longint'(v[t][c]);
        o[c*8 +: 8] = 8'(m24_round(s, m24_sh[0][px]));
    end
    return o;
endfunction

// ---- the shadow mask (24.5) ----
bit     m24_mk_on = 0, m24_mk_turn = 0, m24_mk_dbl = 0;
int     m24_mk_w = 1, m24_mk_h = 1;                  // the cell's width and height
int     m24_cell [256];                              // entries, row * 16 + column

// the screen pixel (x, y) of the active screen, masked
function automatic logic [23:0] m24_mask(input logic [23:0] rgb, input int x, input int y);
    int col, row, e, a, b;
    logic [23:0] o;
    if (!m24_mk_on) return rgb;
    if (m24_mk_dbl) begin x = x / 2; y = y / 2; end
    if (m24_mk_turn) begin col = y % m24_mk_w; row = x % m24_mk_h; end
    else             begin col = x % m24_mk_w; row = y % m24_mk_h; end
    e = m24_cell[row * 16 + col];
    a = (e >> 4) & 15; b = e & 15;
    for (int c = 0; c < 3; c++) begin                // c = 0 blue (bit 8), 1 green (9), 2 red (10)
        int v = int'(rgb[c*8 +: 8]);
        v = ((e >> (8 + c)) & 1) ? v * (16 + a) / 16 : v * b / 16;
        if (v > 255) v = 255;
        o[c*8 +: 8] = 8'(v);
    end
    return o;
endfunction
