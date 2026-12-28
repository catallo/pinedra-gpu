// Vertex programs (SPEC_ES2 §4.1): what is beside the shader core and the renderer's own parts for a VERTS packet.
//
// The renderer lends them between two records, when nothing is left in the core: tile_renderer.sv, states S_V*. Vertices
// take the way of a quad's inputs, four at a time in the place of its pixels:
//
//   memory -> vert_in -> quad_inputs' queue -> sh_core -> vert_out -> the resolve's FIFO and its write engine -> memory
//
// vert_in: asks for the vertices of a quad in one burst, and makes a register of every one or two words as they come. A
// register begins with a memory word, so each word belongs to one. Registers go into the queue for a pixel alone (`px`).
module vert_in #(parameter int ROWS = 256) (       // the queue's places
    input  logic        clk, rst, start,
    input  logic [28:0] src,
    input  logic [16:0] count,
    input  logic [2:0]  nin,                       // input registers - 1
    input  logic [15:0] sizes,                     // their components - 1
    // ---- bursts; `ack` with the clock that takes one ----
    output logic        req,
    output logic [28:0] addr,
    output logic [7:0]  n,
    input  logic        ack,
    input  logic        d_v,
    input  logic [63:0] d,
    // ---- registers, into the queue; `pop`: one has left it ----
    output logic        wr, row, last,
    output logic [3:0]  r,
    output logic [1:0]  px,
    output logic [95:0] q,
    input  logic        pop
);
    logic [4:0]  nb;                               // words of a vertex
    logic [16:0] ask, left;                        // vertices to ask for, and to come
    logic [8:0]  owed;                             // places of the queue taken, or promised to words on their way
    logic [1:0]  set;                              // clocks until n is right
    wire  [2:0]  four = ask[16:2] != '0 ? 3'd4 : {1'b0, ask[1:0]};
    always_ff @(posedge clk) begin
        logic [4:0] s;
        s = '0;
        for (int i = 0; i < 8; i++) if (3'(i) <= nin) s = s + (sizes[2*i + 1] ? 5'd2 : 5'd1);
        nb <= s;
        n <= four[2] ? {1'b0, nb, 2'b00} : 8'(four[0] ? nb : 5'd0) + 8'(four[1] ? {nb, 1'b0} : 6'd0);
        set <= start || ack ? 2'd3 : set != 2'd0 ? set - 2'd1 : 2'd0;
        if (start) begin ask <= count; addr <= src; end
        else if (ack) begin ask <= ask - 17'(four); addr <= addr + 29'(n); end
        req <= !start && !ack && set == 2'd0 && ask != '0 && owed <= 9'(ROWS - 64);
        owed <= start ? 9'd0 : owed + (ack ? {1'b0, n} : 9'd0) - 9'(d_v && !whole) - 9'(pop);
        if (rst) begin ask <= '0; req <= 1'b0; owed <= '0; set <= 2'd3; end
    end

    // ---- words into registers ----
    logic [2:0]  k; logic half; logic [1:0] v; logic [47:0] lo;
    wire  [1:0]  sz = sizes[{k, 1'b0} +: 2];
    wire         whole = half || !sz[1];           // the register's last word
    localparam logic [23:0] ONE = 24'h3F0000;
    always_ff @(posedge clk) begin
        wr <= d_v && whole && !rst; row <= v[1]; px <= {v[0], !v[0]}; r <= {1'b0, k};
        last <= k == nin && (v == 2'd3 || left == 17'd1);
        q <= half ? {sz[0] ? d[55:32] : ONE, d[23:0], lo} : {ONE, 24'd0, sz[0] ? d[55:32] : 24'd0, d[23:0]};
        if (d_v) begin
            lo <= {d[55:32], d[23:0]};
            half <= !whole;
            if (whole) begin
                k <= k == nin ? 3'd0 : k + 3'd1;
                if (k == nin) begin v <= v + 2'd1; left <= left - 17'd1; end
            end
        end
        if (start || rst) begin k <= 3'd0; half <= 1'b0; v <= 2'd0; left <= count; end
    end
endmodule

// The programs' results, kept by quad and output until all of the quad are there; then as vertices for vtx_fetch, in order:
// x, y (S14.8), z (24 bits), 1/w and the varyings (binary32), filled up to 8 bytes. A context of the core is free again
// (`v_free`) when its results have been read.
module vert_out (
    input  logic        clk, rst, start,
    input  logic [16:0] count,
    input  logic [3:0]  nvar,
    input  logic [15:0] sizes,                     // the varyings' components - 1
    // ---- the core's results: a row of two pixels, for output o_dst ----
    input  logic [1:0]  o_we,
    input  logic        o_row,
    input  logic [3:0]  o_q, o_dst,
    input  logic [1:0][95:0] o_d,
    input  logic        v_done,                    // the oldest quad, v_q, has ended
    input  logic [3:0]  v_q,
    output logic        v_free,
    // ---- memory words ----
    input  logic        room,                      // for two quads at least, 72 words each
    output logic        w_v,
    output logic [63:0] w,
    output logic        done                       // all are out
);
    // ---- results by quad, output, row ----
    logic [1:0] we; logic [8:0] wa, ra; logic [1:0][95:0] wd, q1, q2;
    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : px
        (* ramstyle = "M10K, no_rw_check" *) logic [95:0] mem [512];
        always_ff @(posedge clk) begin
            if (we[g]) mem[wa] <= wd[g];
            q1[g] <= mem[ra]; q2[g] <= q1[g];
        end
    end endgenerate
    always_ff @(posedge clk) begin we <= o_we; wa <= {o_q, o_dst, o_row}; wd <= o_d; end

    // ---- which component, or two: x, y, z with 1/w; then each varying's in pairs. The last ones come so that a word is
    // complete with them, or they are alone in it ----
    typedef struct packed { logic v, two, fix, z, eov, x; logic [1:0] c; } op_t;
    logic run; logic [1:0] v, c; logic [3:0] k; logic [16:0] left; logic odd;
    op_t o0, o [1:4];
    wire [1:0] sz = sizes[{k[2:0] - 3'd1, 1'b0} +: 2];
    wire       head = k == 4'd0, end_k = k == nvar;
    logic      two, fin_k;
    always_comb begin
        two = head ? c == 2'd2 : c != sz && !(end_k && c + 2'd1 == sz && odd);
        fin_k = head ? c == 2'd2 : c + 2'(two) == sz;
        o0 = {run, two, head, head && c == 2'd2, fin_k && end_k, v[0], c};
    end
    always_ff @(posedge clk) begin
        v_free <= 1'b0;
        if (!run) begin
            if (v_done && !v_free && room && left != '0) begin run <= 1'b1; v <= 2'd0; k <= 4'd0; c <= 2'd0; odd <= 1'b0; end
        end else begin
            c <= fin_k ? 2'd0 : c + 2'd1 + 2'(two);
            if (!head) odd <= odd ^ !two;
            if (fin_k) k <= k + 4'd1;
            if (fin_k && end_k) begin
                k <= 4'd0; odd <= 1'b0; v <= v + 2'd1; left <= left - 17'd1;
                if (v == 2'd3 || left == 17'd1) begin run <= 1'b0; v_free <= 1'b1; end
            end
        end
        ra <= {v_q, k, v[1]};
        o[1] <= o0; for (int i = 2; i <= 4; i++) o[i] <= o[i-1];
        if (start) left <= count;
        if (rst) begin run <= 1'b0; left <= '0; for (int i = 1; i <= 4; i++) o[i].v <= 1'b0; end
    end

    // ---- a: fixed point or binary32; b: binary32. Three clocks ----
    logic [23:0] a0, b0; op_t f [1:3];
    logic [47:0] ab [1:2];
    logic [7:0]  sh; logic zero, neg1, neg2, sat2; logic [16:0] m; logic [24:0] t2;
    function automatic logic [31:0] f32(input logic [23:0] x);
        return x[22:16] == 7'd0 ? 32'd0 : {x[23], {1'b0, x[22:16]} + 8'd64, x[15:0], 7'd0};
    endfunction
    logic [31:0] w0, w1;
    always_ff @(posedge clk) begin
        logic [95:0] p; logic [31:0] h;
        p = q2[o[3].x];                            // o[1] with ra, o[3] with q2
        a0 <= p[24*o[3].c +: 24]; b0 <= p[24*(o[3].c | 2'd1) +: 24];
        if (o[3].c[0]) b0 <= p[24*(o[3].c + 2'd1) +: 24];
        // 1: how far to the right of 2^24, with a bit for the half
        sh <= (o[4].z ? 8'd86 : 8'd78) - {1'b0, a0[22:16]};
        zero <= a0[22:16] == 7'd0; neg1 <= a0[23]; m <= {1'b1, a0[15:0]};
        // 2
        t2 <= zero || (!sh[7] && sh > 8'd24) ? 25'd0 : 25'({m, 8'd0} >> sh[4:0]);
        sat2 <= !zero && sh[7]; neg2 <= neg1;
        // 3: a half away from zero, by one addition
        h = {8'd0, t2[24:1]};
        w0 <= !f[2].fix ? f32(ab[2][23:0]) :
              f[2].z ? (neg2 ? 32'd0 : sat2 ? 32'h00FF_FFFF : h + 32'(t2[0])) :
              sat2 || t2[24:22] != 3'd0 ? (neg2 ? -32'sh1F_FFFF : 32'sh1F_FFFF) : (neg2 ? ~h : h) + 32'(neg2 ^ t2[0]);
        w1 <= f32(ab[2][47:24]);
        ab[1] <= {b0, a0}; ab[2] <= ab[1];
        f[1] <= o[4]; f[2] <= f[1]; f[3] <= f[2];
        if (rst) for (int i = 1; i <= 3; i++) f[i].v <= 1'b0;
    end

    // ---- in pairs ----
    logic have; logic [31:0] keep;
    always_ff @(posedge clk) begin
        w_v <= 1'b0;
        if (f[3].v) begin
            w <= have ? {w0, keep} : {f[3].two ? w1 : 32'd0, w0};
            w_v <= have || f[3].two || f[3].eov;
            have <= f[3].two ? have : !have && !f[3].eov;
            keep <= f[3].two ? w1 : w0;
        end
        done <= left == '0 && !run && !o[1].v && !o[2].v && !o[3].v && !o[4].v && !f[1].v && !f[2].v && !f[3].v && !start;
        if (rst || start) begin have <= 1'b0; w_v <= 1'b0; done <= 1'b0; end
    end
endmodule
