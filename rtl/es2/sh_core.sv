// The shader unit: 32 quads in flight, two pixels a clock. Bit-exact with model/pinedra/es2/core.py.
//
// There are 32 contexts of 8 registers a pixel. A quad of a program that uses only registers 0 to 7 takes one. Others take
// two, an even one and the next, and are known by the even one. So bit 3 of a register's number is bit 0 of the context's
// for the first kind, and for the second, where that is 0, its own: an OR of both, made at the issue (`at8`).
//
// A quad takes its context, gets its inputs written into registers, runs its program and leaves in the order it came.
// It has one instruction in flight at a time: a plain one comes round again after 16 clocks. An instruction takes the ALU
// for two clocks, a row each, or for one if it is narrow (sh_alu.sv). The pick has to know which, before the instruction is
// read: the one before says so (insn_t's `nn`), and of a program's first one, the slot. So 8 to 16 ready quads keep the ALU
// busy. A quad waiting for a texture does not hold up the others.
//
//   pick  -> state -> program memory (2) -> decode -> issue (row 0, row 1) -> ... LAT clocks ... -> result
module sh_core import sh_pkg::*; #(parameter int PA = 10) (
    input  logic          clk, rst,
    // program, uniforms, and per state slot the program's first instruction and first uniform. A slot, its program and
    // uniforms may change when no quad of the slot is inside
    input  logic          prog_we,
    input  logic [PA-1:0] prog_a,
    input  logic [73:0]   prog_d,
    input  logic          uni_we,
    input  logic [7:0]    uni_a,
    input  logic [95:0]   uni_d,
    input  logic          cfg_we,
    input  logic [1:0]    cfg_slot,
    input  logic [PA-1:0] cfg_pc,
    input  logic [7:0]    cfg_u,
    input  logic          cfg_half,     // the program uses registers 0 to 7 only
    input  logic          cfg_nar,      // its first instruction is narrow
    // a quad's inputs: one register of a pixel row a clock; `last` ends the quad and brings its coverage and slot
    input  logic          in_v,
    output logic          in_rdy,
    input  logic          in_row,
    input  logic [3:0]    in_reg,
    input  logic [1:0][95:0] in_d,
    input  logic          in_last,
    input  logic [3:0]    in_cov,
    input  logic [1:0]    in_slot,
    // with a row, texels for another register of it, or for the same one: then they stay
    input  logic          in_tex,
    input  logic [3:0]    in_treg,
    input  logic [1:0][95:0] in_td,
    // texture requests, a quad's two rows in consecutive entries: each pixel's result, x lowest (tex_request.sv)
    output logic          tq_v,
    input  logic          tq_rdy,
    output logic          tq_row,
    output logic [1:0]    tq_slot,
    output logic [2:0]    tq_samp,
    output logic          tq_bias,
    output logic [1:0][95:0] tq_c,
    // texels in the order of the requests; never refused
    input  logic          tr_v,
    input  logic [1:0][95:0] tr_d,      // as registers
    // finished rows, in the order the quads came; never refused
    output logic          out_v,
    output logic          out_row,
    output logic [1:0]    out_alive,    // covered and not discarded
    output logic [1:0][31:0] out_rgba,
    output logic          idle,
    // vertex programs (SPEC_ES2 §4.1, vert_unit.sv): four vertices in the place of a quad's pixels, in quads of 16 registers.
    // While `vtx`, an input register is for the pixels of a row that in_cov[1:0] names, a quad gives out no colours but the
    // results of its ALU instructions with wmask 0 and of its END, and it leaves when v_free says so
    input  logic          vtx,
    output logic [1:0]    vo_we,
    output logic          vo_row,
    output logic [3:0]    vo_q, vo_dst,
    output logic [1:0][95:0] vo_d,
    output logic          v_done,       // the oldest quad has ended,
    output logic [3:0]    v_q,          // this one
    input  logic          v_free
);
    localparam int QB = 5, NQ = 1 << QB;
    localparam logic [NQ-1:0] ONE = 1;
    logic [1:0] rs; always_ff @(posedge clk) rs <= {rs[0], rst};
    wire        r = rs[1];

    // ---- contexts ----
    logic [NQ-1:0] ready, first, done, nar;     // nar: the next instruction is narrow
    logic [3:0]  run [NQ];              // pixels still in the loop
    logic [3:0]  alive [NQ];
    logic [1:0]  slot [NQ];
    logic [QB-1:0] tail, head; logic [QB:0] used; logic free;
    logic [PA-1:0] s_start [4]; logic [7:0] s_u [4]; logic [3:0] s_half, s_nar;
    always_ff @(posedge clk) if (cfg_we) begin s_start[cfg_slot] <= cfg_pc; s_u[cfg_slot] <= cfg_u; s_half[cfg_slot] <= cfg_half; s_nar[cfg_slot] <= cfg_nar; end
    function automatic logic [3:0] at8(input logic [3:0] r, input logic [QB-1:0] q); return {r[3] | q[0], r[2:0]}; endfunction
    logic [NQ-1:0] wide, skip;          // takes the next context too; an odd one left out before such a quad

    // ---- pick: the next ready quad after the last one picked. None after one whose instruction takes two clocks ----
    logic hold, go, p1_v;
    (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) logic p1_n, n1, n2, n3; logic [QB-1:0] p1_q;
    logic [NQ-1:0] above, hi; logic [QB-1:0] pq; logic pv;
    function automatic logic [QB-1:0] low(input logic [NQ-1:0] x);
        low = '0; for (int i = NQ - 1; i >= 0; i--) if (x[i]) low = i[QB-1:0];
    endfunction
    assign hi = ready & above;
    assign pq = |hi ? low(hi) : low(ready);
    assign pv = |ready;
    assign go = pv && !hold;

    // ---- state: program counter, loop count, loop start. Read after the pick, written at the decode ----
    typedef struct packed { logic [PA-1:0] pc; logic [7:0] cnt; logic [PA-1:0] lpc; } st_t;
    (* ramstyle = "MLAB, no_rw_check" *) logic [2*PA+7:0] stm [NQ];
    st_t s1, s2, s3, sn; logic v1, v2, v3; logic [QB-1:0] q1, q2, q3; logic [1:0] sl1, sl2, sl3;
    (* ramstyle = "M10K, no_rw_check" *) logic [73:0] prog [1 << PA];
    logic [73:0] pr2, pr3; insn_t d3;
    assign d3 = insn_t'(pr3);
    always_ff @(posedge clk) begin
        if (prog_we) prog[prog_a] <= prog_d;
        pr2 <= prog[s1.pc]; pr3 <= pr2;
    end

    // ---- decode: next state. Loops are decided here; run[] is up to date, see `wake` ----
    logic again; logic [PA-1:0] pc1;
    always_comb begin
        pc1 = s3.pc + 1'b1; sn = s3; sn.pc = pc1;
        again = s3.cnt != 8'd0 && run[q3] != 4'd0;
        case (d3.kind)
            K_LOOP:    begin sn.cnt = d3.u - 8'd1; sn.lpc = pc1; end
            K_ENDLOOP: begin sn.cnt = s3.cnt - 8'd1; if (again) sn.pc = s3.lpc; end
            default: ;
        endcase
    end
    wire dec = v3;
    always_ff @(posedge clk) if (dec) stm[q3] <= sn;

    insn_t is; logic is_v, is_row, is_n; logic [QB-1:0] is_q; logic [1:0] is_s;
    always_ff @(posedge clk) begin
        p1_v <= go; p1_q <= pq; p1_n <= nar[pq]; hold <= go && !nar[pq];
        if (go) above <= ~ONE << pq;
        v1 <= p1_v; q1 <= p1_q; n1 <= p1_n; sl1 <= slot[p1_q];
        s1 <= first[p1_q] ? {s_start[slot[p1_q]], {(PA+8){1'b0}}} : stm[p1_q];
        v2 <= v1; q2 <= q1; s2 <= s1; sl2 <= sl1; n2 <= n1;
        v3 <= v2; q3 <= q2; s3 <= s2; sl3 <= sl2; n3 <= n2;
        // an instruction of two clocks stays for the second: row 1. None comes then
        is_v <= v3 || (is_v && !is_n && !is_row); is_row <= !v3;
        if (v3) begin
            is_n <= n3; is <= d3; is.u <= d3.u + s_u[sl3]; is.a.r <= at8(d3.a.r, q3); is.b.r <= at8(d3.b.r, q3); is.c.r <= at8(d3.c.r, q3); is.dst <= at8(d3.dst, q3); is_q <= q3; is_s <= sl3;
        end
        if (r) begin p1_v <= 1'b0; hold <= 1'b0; v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; is_v <= 1'b0; above <= '0; end
    end

    // ---- ALU, and what goes with an instruction beside it ----
    logic [1:0] ext_ready; logic [1:0][1:0] ext_we; logic [1:0][7:0] ext_a; logic [1:0][3:0] ext_mask; logic [1:0][1:0][95:0] ext_d;
    logic [1:0][95:0] res;
    wire [1:0] is_run = {run[is_q][{is_row, 1'b1}], run[is_q][{is_row, 1'b0}]};
    sh_alu u_alu (.clk, .wr(is_v && (is.kind == K_ALU || is.kind == K_SCL)), .quad(is_q[QB-1:1]), .row(is_row),
        .nar(is_n), .insn(is), .mask(is_n ? run[is_q] : {is_run & {2{is_row}}, is_run & {2{!is_row}}}),
        .ext_we, .ext_a, .ext_mask, .ext_d, .ext_ready, .uni_we, .uni_a, .uni_d, .res);
    typedef struct packed {
        logic row; logic [QB-1:0] q; kind_t kind; logic [1:0] run; logic [3:0] dst, wmask;
        logic [2:0] samp; logic bias; logic [1:0] slot; logic nar;
    } tag_t;
    logic [LAT+2:1] gv; tag_t g [1:LAT+2];
    // beside the result: registers, for Quartus makes a slow block of the stages before
    (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) tag_t gl; logic gl_tex, gl_kill, gl_brk;
    always_ff @(posedge clk) begin
        gv <= r ? '0 : {gv[LAT+1:1], is_v};
        g[1] <= {is_row, is_q, is.kind, is_run, is.dst, is.wmask, is.samp, is.bias, is_s, is_n};
        for (int i = 2; i <= LAT + 2; i++) g[i] <= g[i-1];
        gl <= g[LAT-1];
        gl_tex <= gv[LAT-1] && g[LAT-1].kind == K_TEX && !r; gl_kill <= gv[LAT-1] && g[LAT-1].kind == K_KILL && !r;
        gl_brk <= gv[LAT-1] && g[LAT-1].kind == K_BRK && !r;
    end

    // ---- a quad becomes ready again ----
    // plain: so that the next issue is 16 clocks after this one, when the result is in the registers.
    // kill, break: when run[] and alive[] hold the result. Loop start and end: at once, the state is written.
    logic [NQ-1:0] wake; logic tx_wake, in_wake, s_go, s_last; logic [QB-1:0] tx_wq, s_q;
    always_comb begin
        wake = '0;
        if (is_v && !is_row && (is.kind == K_LOOP || is.kind == K_ENDLOOP)) wake[is_q] = 1'b1;
        if (gv[10] && !g[10].row && (g[10].kind == K_ALU || g[10].kind == K_SCL)) wake[g[10].q] = 1'b1;
        if (gv[11] && !g[11].row && (g[11].kind == K_KILL || g[11].kind == K_BRK)) wake[g[11].q] = 1'b1;
        if (tx_wake) wake[tx_wq] = 1'b1;
        if (in_wake && !in_s) wake[tail] = 1'b1;
        if (s_go && s_last) wake[s_q] = 1'b1;   // what waited is written too
    end

    // ---- results that are not register writes ----
    logic [1:0] nz;
    assign nz = {res[1][22:16] != 7'd0, res[0][22:16] != 7'd0} & gl.run;
    logic rrow, o_go;
    always_ff @(posedge clk) begin
        ready <= (ready | wake) & ~(go ? ONE << pq : '0);
        if (in_wake) begin first[tail] <= 1'b1; alive[tail] <= in_cov; slot[tail] <= in_slot; run[tail] <= 4'hF; nar[tail] <= s_nar[in_slot]; end
        if (dec) begin first[q3] <= 1'b0; nar[q3] <= d3.nn; end
        if (dec && d3.kind == K_ENDLOOP && !again) run[q3] <= 4'hF;
        for (int n = 0; n < 2; n++) if (nz[n]) begin
            if (gl_kill) alive[gl.q][{gl.row, n[0]}] <= 1'b0;
            if (gl_brk)  run[gl.q][{gl.row, n[0]}] <= 1'b0;
        end
        if (r) begin ready <= '0; first <= '0; end
    end

    // ---- a vertex program's outputs ----
    logic gl_vo;
    always_ff @(posedge clk) begin
        gl_vo <= vtx && gv[LAT-1] && (g[LAT-1].kind == K_END || (g[LAT-1].kind == K_ALU && g[LAT-1].wmask == 4'd0)) && !r;
        v_done <= vtx && done[head] && !v_free && !r;
    end
    assign vo_we = {2{gl_vo}} & gl.run; assign vo_row = gl.row; assign vo_q = gl.q[QB-1:1]; assign vo_dst = gl.dst; assign vo_d = res;
    assign v_q = head[QB-1:1];

    // ---- texture requests, through a FIFO. 32 quads have at most 64 rows waiting ----
    genvar n, k;
    tag_t gx; logic gxv; assign gx = g[LAT+2]; assign gxv = gv[LAT+2];
    wire tq_wr = gl_tex;
    sync_fifo #(.W(192 + 7), .DEPTH(2*NQ)) u_tq (.clk, .rst(r), .wr(tq_wr), .din({gl.row, gl.slot, gl.samp, gl.bias, res}),
        .pop(tq_v && tq_rdy), .dout({tq_row, tq_slot, tq_samp, tq_bias, tq_c}), .dvalid(tq_v), .count());
    // where the texels go
    logic tt_v, tt_row, tx_pop, tr_hv; logic [QB-1:0] tt_q; logic [3:0] tt_dst, tt_mask; logic [1:0] tt_run;
    sync_fifo #(.W(11+QB), .DEPTH(2*NQ)) u_tt (.clk, .rst(r), .wr(tq_wr), .din({gl.row, gl.q, gl.dst, gl.wmask, gl.run}),
        .pop(tx_pop),
        .dout({tt_row, tt_q, tt_dst, tt_mask, tt_run}), .dvalid(tt_v), .count());
    logic [1:0][95:0] tr_h, tx_d;
    sync_fifo #(.W(192), .DEPTH(2*NQ)) u_tr (.clk, .rst(r), .wr(tr_v), .din(tr_d), .pop(tx_pop),
        .dout(tr_h), .dvalid(tr_hv), .count());
    logic tx_v, tx_row; logic [QB-1:0] tx_q; logic [3:0] tx_dst, tx_mask; logic [1:0] tx_run;
    wire   tx_go = tx_v && ext_ready[tx_row];
    assign tx_pop = tr_hv && tt_v && (!tx_v || tx_go);
    always_ff @(posedge clk) begin
        if (!tx_v || tx_go) begin
            tx_v <= tr_hv && tt_v; tx_d <= tr_h;
            {tx_row, tx_q, tx_dst, tx_mask, tx_run} <= {tt_row, tt_q, tt_dst, tt_mask, tt_run};
        end
        tx_wake <= tx_go && tx_row; tx_wq <= tx_q;
        if (r) begin tx_v <= 1'b0; tx_wake <= 1'b0; end
    end

    // ---- register writes from outside: texels first, then inputs ----
    // The texels that come with an input's row are written a clock after it, beside the next row, which is the quad's other
    // one or the next quad's: each row has its own memory blocks. As rows alternate, no clock is lost.
    // A row 0 without texels waits in their place for row 1, so that both are written in one clock: a narrow instruction's
    // result takes both rows' memory, and in such a clock row 0 can still come
    logic s_v, s_row; logic [1:0] s_px; logic [3:0] s_reg;
    wire  [1:0] in_px = in_cov[1:0] | {2{!vtx}};
    logic [1:0][95:0] s_d;
    wire   in_half = s_half[in_slot];
    wire   in_skip = in_v && !in_half && tail[0] && !used[QB];
    assign s_go = s_v && ext_ready[s_row] && !(tx_v && tx_row == s_row);
    wire   in_s = in_tex || !in_row;    // something goes to s_d: the texels, or the row itself
    wire   in_w = in_tex || in_row;     // the row is written now
    assign in_rdy = !used[QB] && (in_half || (!tail[0] && !(&used[QB-1:0]))) && (!s_v || (s_go && (!in_w || s_row != in_row))) &&
                    (!in_w || (ext_ready[in_row] && !tx_v)) && !r;
    wire   in_go = in_v && in_rdy;
    assign in_wake = in_go && in_last;
    always_ff @(posedge clk) begin
        if (s_go) s_v <= 1'b0;
        if (in_go) begin
            s_v <= in_s; s_row <= in_row; s_px <= in_px; s_last <= in_last; s_q <= tail; s_reg <= at8(in_tex ? in_treg : in_reg, tail); s_d <= in_tex ? in_td : in_d;
        end
        if (r) s_v <= 1'b0;
    end
    always_comb for (int w = 0; w < 2; w++) begin
        ext_we[w] = {2{s_go && s_row == w[0]}} & s_px; ext_a[w] = {s_q[QB-1:1], s_reg}; ext_mask[w] = 4'hF; ext_d[w] = s_d;
        if (tx_v ? tx_row == w[0] : !(s_v && s_row == w[0]) && in_row == w[0]) begin
            ext_we[w] = tx_v ? tx_run : {2{in_go && in_w}} & in_px;
            ext_a[w] = tx_v ? {tx_q[QB-1:1], tx_dst} : {tail[QB-1:1], at8(in_reg, tail)};
            ext_mask[w] = tx_v ? tx_mask : 4'hF; ext_d[w] = tx_v ? tx_d : in_d;
        end
    end

    // ---- colours: to 8 bits, kept until the quad's turn. A narrow END has both rows at once: of each pixel its r, g and b,
    // which are one, and its a. So they are as many bytes as a row's colours and take the place of row 0's ----
    logic [1:0][31:0] c8;
    generate for (n = 0; n < 2; n = n + 1) begin : g_c8
        for (k = 0; k < 4; k = k + 1) begin : c
            f24_to_u8 u (.clk, .f(res[n][24*k +: 24]), .u(c8[n][8*k +: 8]));
        end
    end endgenerate
    (* ramstyle = "M10K, no_rw_check" *) logic [68:0] om [2*NQ];
    logic [68:0] oq1, oq2; logic ov1, ov2, ov3, or1, or2, or3;
    logic [NQ-1:0] both;                // a quad's colours came from a narrow END
    logic [1:0] al3; logic [1:0][31:0] c3;
    wire o_wr = gxv && gx.kind == K_END;
    assign o_go = done[head] && !vtx;
    assign free = vtx ? v_free : o_go && rrow;
    wire   o_skip = skip[head];
    logic [QB:0] take, give;
    always_comb begin
        take = in_wake ? (in_half ? 6'd1 : 6'd2) : in_skip ? 6'd1 : 6'd0;
        give = free ? (wide[head] ? 6'd2 : 6'd1) : o_skip ? 6'd1 : 6'd0;
    end
    always_ff @(posedge clk) begin
        if (o_wr) begin om[{gx.q, gx.row}] <= {gx.nar, alive[gx.q], c8}; both[gx.q] <= gx.nar; end
        oq1 <= om[{head, rrow && !both[head]}]; oq2 <= oq1;
        ov1 <= o_go; ov2 <= ov1; ov3 <= ov2; or1 <= rrow; or2 <= or1; or3 <= or2;
        al3 <= oq2[64 + 2*or2 +: 2];
        for (int i = 0; i < 2; i++) begin
            logic [31:0] w; w = oq2[32*i +: 32];
            c3[i] <= oq2[68] ? {or2 ? w[31:24] : w[15:8], {3{or2 ? w[23:16] : w[7:0]}}} : w;
        end
        if (o_wr && (gx.row || gx.nar)) done[gx.q] <= 1'b1;
        if (o_go) rrow <= !rrow;
        if (free) done[head] <= 1'b0;
        if (o_skip) skip[head] <= 1'b0;
        if (in_wake) wide[tail] <= !in_half;
        if (in_skip) skip[tail] <= 1'b1;
        head <= head + give[QB-1:0]; tail <= tail + take[QB-1:0]; used <= used + take - give;
        if (r) begin
            done <= '0; skip <= '0; rrow <= 1'b0; head <= '0; tail <= '0; used <= '0; ov1 <= 1'b0; ov2 <= 1'b0; ov3 <= 1'b0;
        end
    end
    assign out_v = ov3; assign out_row = or3; assign out_alive = al3; assign out_rgba = c3;
    always_ff @(posedge clk) idle <= used == '0 && !ov1 && !ov2 && !ov3;
endmodule
