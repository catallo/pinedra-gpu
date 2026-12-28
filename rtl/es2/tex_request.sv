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
    logic [23:0] lr;                            // the lane's result, below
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
            S_CUBE: begin ad[0][0] <= lr; if (finished) begin st <= S_OUT; outn <= edges ? 2'd0 : 2'd1; end end      // a quotient takes the converter of a row's s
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

    // ---- a pixel in two clocks: its largest coordinate and the face (GLES2 table 3.10). x2 has it in the second, for the
    // comparison, and in the one behind that ----
    logic [2:0] p1, p2, p3; logic half;         // {valid, pixel}; the second clock
    logic [2:0][23:0] x1, x2; logic [2:0][22:0] m1; logic [1:0] ax2; logic neg2;
    logic [22:0] m3;
    logic [23:0] rcp [4];
    logic [1:0] px;                             // the pixel whose x, y and z are read: also for the operations below
    always_comb for (int i = 0; i < 3; i++) m1[i] = mag(x2[i]);
    always_ff @(posedge clk) begin
        half <= p1[2] && !half;
        p1 <= start ? 3'b100 : !p1[2] || !half ? p1 : p1[1:0] != 2'd3 ? p1 + 3'd1 : 3'd0;
        p2 <= {p1[2] && half, p1[1:0]}; p3 <= p2;
        x2 <= x1;
        ax2 <= (m1[0] >= m1[1] && m1[0] >= m1[2]) ? 2'd0 : (m1[1] >= m1[2]) ? 2'd1 : 2'd2;
        m3 <= mag(x2[ax2]);
        if (p2[2]) face[p2[1:0]] <= {ax2, neg2};
        if (rst) begin p1 <= 3'd0; p2 <= 3'd0; p3 <= 3'd0; half <= 1'b0; end
    end
    assign x1 = h[px][2:0];
    assign neg2 = x2[ax2][23] && x2[ax2][22:16] != 7'd0;

    // 1 / (2 * largest): the reciprocal with its exponent one less
    logic [23:0] rc; logic [9:0][2:0] pr;
    sh_scalar u_rcp (.clk, .op(2'd0), .sat(1'b0), .x({1'b0, m3}), .r(rc));
    always_ff @(posedge clk) begin
        pr <= {pr[8:0], p3};
        if (pr[9][2]) rcp[pr[9][1:0]] <= rc[22:16] <= 7'd1 ? 24'd0 : {1'b0, rc[22:16] - 7'd1, rc[15:0]};
        if (rst) pr <= '0;
    end

    // ---- an operation a clock: s and t = num * rcp + 0.5; then x, y and z of pixels 0 to 2 over pixel 0's largest ----
    // num is a coordinate of the pixel, with another sign for some faces. They start with the first reciprocal: one comes every
    // two clocks, and two operations need it
    logic [23:0] la, lb, lc; logic [4:0] ln, lo; logic nv, lv;
    logic [9:0][5:0] lt;                        // {valid, operation}
    logic [1:0] ep, ei, ni;                     // pixel and component of a quotient
    logic [1:0] nc; logic nm;                   // the coordinate for the operation in ln, and whether its sign changes
    f24_lane u_lane (.clk, .op(3'd0), .sat(1'b0), .a(la), .b(lb), .c(lc), .r(lr), .prod(), .dot(1'b0), .sum('0));
    assign edges = face[0] != face[1] || face[0] != face[2];
    wire [4:0] last = edges ? 5'd16 : 5'd7;
    assign px = !ops ? p1[1:0] : on[4:3] == 2'd0 ? on[2:1] : ep;
    always_comb begin
        logic [2:0] f;
        f = face[ln[2:1]];
        if (ln[4:3] != 2'd0) begin nc = ni; nm = 1'b0; end
        else if (!ln[0])     begin nc = f[2:1] == 2'd0 ? 2'd2 : 2'd0; nm = f[2:1] == 2'd0 ? !f[0] : f[2] && f[0]; end
        else                 begin nc = f[2:1] == 2'd1 ? 2'd2 : 2'd1; nm = f[2:1] == 2'd1 ? f[0] : 1'b1; end
    end
    always_ff @(posedge clk) begin
        if (pr[9] == 3'b100) begin ops <= 1'b1; on <= 5'd0; ep <= 2'd0; ei <= 2'd0; end
        else if (ops) begin
            on <= on + 5'd1;
            if (on == last) ops <= 1'b0;
            if (on[4:3] != 2'd0) begin
                ei <= ei == 2'd2 ? 2'd0 : ei + 2'd1;
                if (ei == 2'd2) ep <= ep + 2'd1;
            end
        end
        nv <= ops; ln <= on; ni <= ei;          // with x2, the pixel's coordinates
        lv <= nv; lo <= ln;
        la <= {x2[nc][23] ^ nm, x2[nc][22:0]};
        lb <= rcp[ln[4:3] == 2'd0 ? ln[2:1] : 2'd0];
        lc <= ln[4:3] == 2'd0 ? 24'h3E0000 : 24'd0;
        lt <= {lt[8:0], {lv, lo}};
        if (rst) begin ops <= 1'b0; nv <= 1'b0; lv <= 1'b0; lt <= '0; end
    end

    // ---- results: s and t into h in the place of x and y; the quotients' largest difference ----
    // Operation i reads h with on = i and writes it 12 clocks later: s and t of pixel p with on = 2p + 12 and 2p + 13. Its x
    // and y are read last for the quotients 8 + 3p and 9 + 3p, before that for p up to 2
    logic [31:0] qx; logic [5:0] t1, t2, t3, t4, t5, t6; logic signed [31:0] q0 [3]; logic [1:0] qi; logic signed [32:0] diff;
    logic [32:0] dm;
    assign qx = fx[0][0];
    always_ff @(posedge clk) begin
        if (go && is_cube) begin h[{tq_row, 1'b0}] <= tq_c[0]; h[{tq_row, 1'b1}] <= tq_c[1]; end
        if (lt[9][5] && lt[9][4:3] == 2'd0) h[lt[9][2:1]][lt[9][0]] <= lr;
        t1 <= lt[9]; t2 <= t1; t3 <= t2; t4 <= t3; t5 <= t4; t6 <= t5;
        // t3: qx is there
        if (start) begin big <= 33'd0; qi <= 2'd0; end
        if (t3[5] && t3[4:3] != 2'd0) begin
            qi <= qi == 2'd2 ? 2'd0 : qi + 2'd1;
            if (t3[4:0] < 5'd11) q0[qi] <= qx;
            diff <= 33'($signed(qx)) - 33'(q0[qi]);
        end
        dm <= diff[32] ? -diff : diff;
        if (t5[5] && t5[4:0] >= 5'd11 && dm > big) big <= dm;
        finished <= t6[5] && t6[4:0] == last;
        if (rst) begin t1 <= '0; t2 <= '0; t3 <= '0; t4 <= '0; t5 <= '0; t6 <= '0; finished <= 1'b0; end
    end
endmodule
