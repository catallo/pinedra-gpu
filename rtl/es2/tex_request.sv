// From the shader core's texture requests to texture coordinates (SPEC_ES2 §5). Bit-exact with sample_quad(),
// cube_face() and edge_step() in model/pinedra/es2/texture.py.
//
// A request is a quad's two rows of results, x to w as f24. Out go rows of s and t with 18 fraction bits, the level
// bias of each pixel (S14.8; 0 without the bias bit) and, for a cube map, each pixel's face. A row a clock, 5 clocks
// later.
//   A cube map's quad is worked on alone, about 45 clocks: one scalar unit and one lane find, for each pixel, the
//   largest coordinate's reciprocal, the face, and s and t within it. If pixels 0 to 2 are on different faces, a step
//   comes before the two rows (out_step): its s is the quad's largest step, for the level of detail.
// Cube maps are rare. Two pixels a clock would take two scalar units and four lanes more.
module tex_request (
    input  logic        clk, rst,
    input  logic [31:0] cube,                   // {slot, unit}: the texture is a cube map
    input  logic        tq_v,
    output logic        tq_rdy,
    input  logic        tq_row,
    input  logic [1:0]  tq_slot,
    input  logic [2:0]  tq_samp,
    input  logic        tq_bias,
    input  logic [1:0][95:0] tq_c,
    input  logic        room,                   // a quad's 3 rows and what is on its way (5 clocks) still find a place
    output logic        out_v,
    output logic        out_step,
    output logic        out_row,
    output logic [1:0]  out_slot,
    output logic [2:0]  out_samp,
    output logic signed [32:0] out_s [2], out_t [2],
    output logic [2:0]  out_face [2],           // +x -x +y -y +z -z
    output logic signed [21:0] out_bias [2]
);
    function automatic logic [22:0] mag(input logic [23:0] x);
        return x[22:16] == 7'd0 ? 23'd0 : x[22:0];
    endfunction

    // ---- rows in: straight on, or a cube map's into h ----
    typedef enum logic [1:0] { S_ROWS, S_CUBE, S_OUT } st_t;
    st_t st;
    logic [3:0][3:0][23:0] h;                   // pixel, component; x and y become s and t
    logic [2:0] face [4];
    logic [1:0] slot; logic [2:0] samp; logic biased;
    logic edges;                                // pixels 0 to 2 are on different faces
    logic [1:0] outn;                           // 0 step, 1 row 0, 2 row 1
    logic start, finished;
    assign tq_rdy = st == S_ROWS && room;
    wire   go = tq_v && tq_rdy;
    wire   is_cube = cube[{tq_slot, tq_samp}];

    // a: the row to convert; b, c: in the converters
    typedef struct packed { logic step, row, bias, clamp; logic [1:0] slot; logic [2:0] samp; logic [1:0][2:0] face; } tag_t;
    logic a_v, b_v, c_v; tag_t a, b, c; logic [1:0][3:0][23:0] ad;
    logic [31:0] fx [2][3];
    genvar n, k;
    generate for (n = 0; n < 2; n = n + 1) begin : g_fx
        for (k = 0; k < 3; k = k + 1) begin : g
            f24_to_s18 u (.clk, .f(ad[n][k == 2 ? 3 : k]), .s(fx[n][k]));
        end
    end endgenerate
    function automatic logic signed [32:0] lim(input logic on, input logic [31:0] s);
        if (on && s[31]) return 33'sd0;
        if (on && s[30:0] > 31'h40000) return 33'sh40000;
        return 33'($signed(s));
    endfunction

    // ---- results of a cube map's quad ----
    logic [4:0] on;                             // next operation; 0-7 s and t of pixels 0-3, 8-16 the quotients of 0-2
    logic       ops;
    logic [32:0] big;                           // largest step
    always_ff @(posedge clk) begin
        start <= 1'b0; a_v <= 1'b0;
        a.step <= 1'b0; a.row <= tq_row; a.bias <= tq_bias; a.clamp <= 1'b0; a.slot <= tq_slot; a.samp <= tq_samp;
        a.face <= '0; ad <= tq_c;
        case (st)
            S_ROWS: if (go) begin
                if (is_cube) begin
                    slot <= tq_slot; samp <= tq_samp; biased <= tq_bias;
                    if (tq_row) begin st <= S_CUBE; start <= 1'b1; end
                end else a_v <= 1'b1;
            end
            S_CUBE: if (finished) begin st <= S_OUT; outn <= edges ? 2'd0 : 2'd1; end
            default: begin
                a_v <= 1'b1; a.step <= outn == 2'd0; a.row <= outn == 2'd2; a.bias <= biased; a.clamp <= 1'b1;
                a.slot <= slot; a.samp <= samp;
                a.face <= outn[1] ? {face[3], face[2]} : {face[1], face[0]};
                ad <= outn[1] ? h[3:2] : h[1:0];
                outn <= outn + 2'd1;
                if (outn == 2'd2) st <= S_ROWS;
            end
        endcase
        b_v <= a_v; b <= a; c_v <= b_v; c <= b;
        out_v <= c_v; out_step <= c.step; out_row <= c.row; out_slot <= c.slot; out_samp <= c.samp;
        for (int i = 0; i < 2; i++) begin
            out_s[i] <= lim(c.clamp, fx[i][0]); out_t[i] <= lim(c.clamp, fx[i][1]);
            out_bias[i] <= c.bias ? $signed(fx[i][2][31:10]) : 22'sd0;
            out_face[i] <= c.face[i];
        end
        if (c.step) out_s[0] <= big;
        if (rst) begin st <= S_ROWS; a_v <= 1'b0; b_v <= 1'b0; c_v <= 1'b0; out_v <= 1'b0; start <= 1'b0; end
    end

    // ---- a pixel a clock: its largest coordinate, the face, and what is divided by it (GLES2 table 3.10) ----
    logic [2:0] p1, p2, p3;                     // {valid, pixel}
    logic [2:0][23:0] x1, x2; logic [2:0][22:0] m1, m2; logic [1:0] ax2; logic neg2;
    logic [22:0] m3;
    logic [23:0] num [4][2], rcp [4];
    always_comb for (int i = 0; i < 3; i++) m1[i] = mag(x1[i]);
    function automatic logic [23:0] flip(input logic [23:0] x, input logic m);
        return {x[23] ^ m, x[22:0]};
    endfunction
    always_ff @(posedge clk) begin
        p1 <= start ? 3'b100 : p1[2] && p1[1:0] != 2'd3 ? p1 + 3'd1 : 3'd0;
        p2 <= p1; p3 <= p2;
        x2 <= x1; m2 <= m1;
        ax2 <= (m1[0] >= m1[1] && m1[0] >= m1[2]) ? 2'd0 : (m1[1] >= m1[2]) ? 2'd1 : 2'd2;
        m3 <= m2[ax2];
        if (p2[2]) begin
            face[p2[1:0]] <= {ax2, neg2};
            case (ax2)
                2'd0:    begin num[p2[1:0]][0] <= flip(x2[2], !neg2); num[p2[1:0]][1] <= flip(x2[1], 1'b1); end
                2'd1:    begin num[p2[1:0]][0] <= x2[0];              num[p2[1:0]][1] <= flip(x2[2], neg2); end
                default: begin num[p2[1:0]][0] <= flip(x2[0], neg2);  num[p2[1:0]][1] <= flip(x2[1], 1'b1); end
            endcase
        end
        if (rst) begin p1 <= 3'd0; p2 <= 3'd0; p3 <= 3'd0; end
    end
    assign x1 = h[p1[1:0]][2:0];
    assign neg2 = x2[ax2][23] && m2[ax2] != 23'd0;

    // 1 / (2 * largest): the reciprocal with its exponent one less
    logic [23:0] rc; logic [9:0][2:0] pr;
    sh_scalar u_rcp (.clk, .op(2'd0), .sat(1'b0), .x({1'b0, m3}), .r(rc));
    always_ff @(posedge clk) begin
        pr <= {pr[8:0], p3};
        if (pr[9][2]) rcp[pr[9][1:0]] <= rc[22:16] <= 7'd1 ? 24'd0 : {1'b0, rc[22:16] - 7'd1, rc[15:0]};
        if (rst) pr <= '0;
    end

    // ---- an operation a clock: s and t = num * rcp + 0.5; then x, y and z of pixels 0 to 2 over pixel 0's largest ----
    logic [23:0] la, lb, lc, lr; logic [4:0] lo; logic lv;
    logic [9:0][5:0] lt;                        // {valid, operation}
    logic [1:0] ep, ei;                         // pixel and component of a quotient
    f24_lane u_lane (.clk, .op(3'd0), .sat(1'b0), .a(la), .b(lb), .c(lc), .r(lr), .prod(), .dot(1'b0), .sum('0));
    assign edges = face[0] != face[1] || face[0] != face[2];
    wire [4:0] last = edges ? 5'd16 : 5'd7;
    always_ff @(posedge clk) begin
        if (pr[9] == 3'b111) begin ops <= 1'b1; on <= 5'd0; ep <= 2'd0; ei <= 2'd0; end
        else if (ops) begin
            on <= on + 5'd1;
            if (on == last) ops <= 1'b0;
            if (on[4:3] != 2'd0) begin
                ei <= ei == 2'd2 ? 2'd0 : ei + 2'd1;
                if (ei == 2'd2) ep <= ep + 2'd1;
            end
        end
        lv <= ops; lo <= on;
        if (on[4:3] == 2'd0) begin la <= num[on[2:1]][on[0]]; lb <= rcp[on[2:1]]; lc <= 24'h3E0000; end
        else                 begin la <= h[ep][ei];           lb <= rcp[0];       lc <= 24'd0;      end
        lt <= {lt[8:0], {lv, lo}};
        if (rst) begin ops <= 1'b0; lv <= 1'b0; lt <= '0; end
    end

    // ---- results: s and t back into h once the quotients have read it; the quotients' largest difference ----
    logic [31:0] qx; logic [5:0] t1, t2, t3; logic signed [31:0] q0 [3]; logic [1:0] qi; logic signed [32:0] diff;
    logic [32:0] dm; logic [5:0] t4, t5;
    logic [23:0] st_ [8];
    f24_to_s18 u_q (.clk, .f(lr), .s(qx));
    always_ff @(posedge clk) begin
        if (go && is_cube) begin h[{tq_row, 1'b0}] <= tq_c[0]; h[{tq_row, 1'b1}] <= tq_c[1]; end
        if (lt[9][5] && lt[9][4:3] == 2'd0) st_[lt[9][2:0]] <= lr;
        t1 <= lt[9]; t2 <= t1; t3 <= t2; t4 <= t3; t5 <= t4;
        // t2: qx is there
        if (start) begin big <= 33'd0; qi <= 2'd0; end
        if (t2[5] && t2[4:3] != 2'd0) begin
            qi <= qi == 2'd2 ? 2'd0 : qi + 2'd1;
            if (t2[4:0] < 5'd11) q0[qi] <= qx;
            diff <= 33'($signed(qx)) - 33'(q0[qi]);
        end
        dm <= diff[32] ? -diff : diff;
        if (t4[5] && t4[4:0] >= 5'd11 && dm > big) big <= dm;
        finished <= t5[5] && t5[4:0] == last;
        if (t5[5] && t5[4:0] == last) for (int i = 0; i < 4; i++) begin h[i][0] <= st_[2*i]; h[i][1] <= st_[2*i+1]; end
        if (rst) begin t1 <= '0; t2 <= '0; t3 <= '0; t4 <= '0; t5 <= '0; finished <= 1'b0; end
    end
endmodule
