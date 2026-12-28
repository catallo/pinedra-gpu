// tex_cache.sv - Texture cache (TIMING.md §3.6): 16 KB, 4-way, 64-byte lines, in order
//
// Two pixels per clock, four taps each (tex_tap.sv: line address and byte
// offset per tap). The cache never changes a result, only when it appears.
//
//   lookup   pairs are looked up in order, one a clock, and never again: every
//            tap in its own copy of the tags (eight copies), each four RAMs of
//            64 x {valid, slot, tag}, one per way. L0 issue (tag addresses), L1
//            tag RAM, L2 tag data register, L3 compare, L4 decide.
//   misses   at L4 a missing line takes a way at once: round robin over the
//            set's ways that the pair does not read itself and that are not
//            busy (below). Its tag is written, its fill goes out, and the pair
//            goes on into the queue like a hit. The pair stays at L4 for two
//            clocks per missing line (pick the line, pick the way, take it); the
//            lookups behind it wait, none is dropped.
//   in flight the lookups at L1 to L3 read the tags before such an allocation:
//            each compares its taps with every allocation while it is in flight.
//            A tap on the new line has it (in its new way); a tap that the RAM
//            shows in the taken way has lost it.
//   slots    a way has two slots in the banks: a new line goes into the slot its
//            old line does not use, so the pairs ahead in the queue still read
//            the old line. The way is busy (not taken again) until the pair that
//            took it reaches the queue's head: every pair that can read the old
//            line has read it then.
//   queue    the looked-up pairs wait in a FIFO of FD pairs with every tap's
//            slot. The pair at the head reads its texels once every line
//            allocated up to its own is in (lines complete in allocation order);
//            the texels go out in order.
//   fills    up to NF lines between allocation and completion, NO reads out at
//            a time; the beats come back in order into a line buffer, a line is
//            written into its slot in four clocks and completes.
//   data     four banks keyed by texel parity (i & 1, j & 1), each holding the
//            16 bytes of every line that have its parity: the four taps of a
//            bilinear footprint read four different banks (or the same texel).
//            Two copies, one per pixel; 512 slots x 4 words x 32 bits per bank.
//
// A pair never needs more than four lines of one set (each pixel's footprint
// has at most two lines in a set: its two lines of a block row lie an odd
// number of lines apart, neighbours or a row's last and first block, and the
// set keeps a line's bit 0, below), so a way that the pair does not read
// itself is always there.
//
// Bank layout of a line by texel size (byte offset o within the 64-byte line,
// SPEC §8.2 block): parity bits, and the texel's 32-bit word within the bank
//   32 bpp (4x4):  i0 = o[2], j0 = o[4]; word {o[5], o[3]}, byte 0
//   16 bpp (8x4):  i0 = o[1], j0 = o[4]; word {o[5], o[3]}, byte {o[2], 0}
//    8 bpp (8x8):  i0 = o[0], j0 = o[3]; word {o[5], o[4]}, byte {o[2], o[1]}
// bank = {j0, i0}.
//   32 bpp in rows (16x1, a framebuffer; tex_tap gives the row's parity jp in o[0]): a line is 16
//   texels of one row, so its texels cannot go by (i & 1, j & 1). Bank = (i + 2 jp) mod 4 =
//   {o[3] ^ jp, o[2]}, word {o[5], o[4]} (i >> 2), byte 0: texels i and i + 1 of a row lie in
//   neighbouring banks, and the rows j and j + 1 two banks apart, so a footprint's four taps
//   still read four different banks. The fill places a line's words by the same rule (jp with
//   the line in ft_sb).
module tex_cache #(
    parameter int PW = 64,                  // payload bits per pair (weights, pixel data)
    parameter int FD = 256                  // pairs in the queue (a power of two)
) (
    input  logic        clk,
    input  logic        rst,
    // pixel pairs from the tap units
    input  logic        in_valid,
    output logic        in_ready,
    input  logic [7:0]  in_use,             // taps that are read: pixel p tap t at [4p + t]
    input  logic [25:0] in_line [8],
    input  logic [5:0]  in_off [8],
    input  logic [1:0]  in_bpp,             // 0: 32, 1: 16, 2: 8 bits per texel, 3: 32 in rows
    input  logic [PW-1:0] in_pay,
    // pulse: invalidate every line once the pairs in hand are done (64 clocks;
    // no pair is taken meanwhile): the host may rewrite texture memory between frames
    input  logic        inval,
    // texel words, in order
    output logic        out_valid,
    input  logic        out_ready,
    output logic [31:0] out_word [8],
    output logic [1:0]  out_byte [8],       // texel byte offset within the word
    output logic [1:0]  out_bpp,
    output logic [PW-1:0] out_pay,
    // DDR master, reads only
    output logic        m_rd,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,
    // statistics
    output logic [31:0] st_pairs,
    output logic [31:0] st_misses,
    output logic        idle
);
    localparam int NB = 8;                  // pairs in the lookup buffer
    localparam int BB = $clog2(NB);
    localparam logic [BB:0] NBV = NB;
    localparam int NF = 32;                 // lines between allocation and completion
    localparam int FB = $clog2(NF);
    localparam int NO = 16;                 // fill reads out at a time (8 before core 1.4.1)
    localparam int QB = $clog2(FD);
    localparam int TW = 15;                 // per tap in the queue: {slot, word, bank, byte}
    localparam int LB = 2;
    localparam int QW = 8 + LB + PW + 10 + 4 + 8 * TW;
    localparam int OW = 8 * 32 + 8 * 2 + LB + PW;

    function automatic logic [1:0] bank_of(input logic [1:0] bpp, input logic [5:0] o);
        case (bpp)
            2'd0:    return {o[4], o[2]};
            2'd1:    return {o[4], o[1]};
            2'd2:    return {o[3], o[0]};
            default: return {o[3] ^ o[0], o[2]};
        endcase
    endfunction
    function automatic logic [1:0] word_of(input logic [1:0] bpp, input logic [5:0] o);
        return bpp[1] ? {o[5], o[4]} : {o[5], o[3]};
    endfunction
    function automatic logic [1:0] byte_of(input logic [1:0] bpp, input logic [5:0] o);
        case (bpp)
            2'd1:    return {o[2], 1'b0};
            2'd2:    return {o[2], o[1]};
            default: return 2'd0;
        endcase
    endfunction

    // The lines inside the cache (core 1.4.1): bits 5:1 replaced by bits 5:1 ^ 10:6, the others kept,
    // so a line's set is its bits 5:0 here as before but no longer its address bits 5:0 alone. With
    // those, every texture aligned to 4 KB put its corresponding lines into the same sets, and many
    // small textures drawn together (a fighter's sprite tiles) waited for a free way of a set whose
    // four were taken by lines still in the queue. Bit 0 stays: a footprint's two lines of a block
    // row (neighbours, or the last and the first block of a row a power of two wide) lie an odd
    // number of lines apart and never share a set. The form is its own inverse, taken where a tap's
    // line comes in and undone where a fill's read goes out. TC_PLAIN_SETS (test bench only: its
    // case of four lines of one set needs sets by address) leaves the lines as they are.
    function automatic logic [25:0] hl(input logic [25:0] l);
`ifdef TC_PLAIN_SETS
        return l;
`else
        return {l[25:6], l[5:1] ^ l[10:6], l[0]};
`endif
    endfunction
    function automatic logic [5:0] bl_set(input logic [25:0] l);   // hl(l)[5:0]
        logic [25:0] h;
        h = hl(l);
        return h[5:0];
    endfunction
    // an allocation in this clock (the snoop of the lookups in flight): {line, way, slot}
    logic        fire;
    logic [25:0] a_line;
    logic [1:0]  a_w;
    logic        a_g;
    // a tap's view of its line's set beside the tag RAM's: allocations since the RAM was read.
    // fv: the tap's line was allocated (in way fw, slot fg); vic: ways whose line changed.
    // eq, st: the tap's line is the allocation's, in its set (compared a clock ahead: the
    // lookups are held in the clock before an allocation, so lines and a_line stand still)
    typedef struct packed { logic fv; logic [1:0] fw; logic fg; logic [3:0] vic; } snp_t;
    function automatic snp_t snoop(input snp_t s, input logic eq, input logic st, input logic a,
                                   input logic [1:0] aw, input logic ag);
        snp_t r;
        r = s;
        if (a) begin
            if (eq) begin r.fv = 1'b1; r.fw = aw; r.fg = ag; end
            else if (st) begin
                r.vic[aw] = 1'b1;
                if (s.fv && s.fw == aw) r.fv = 1'b0;
            end
        end
        return r;
    endfunction

    // ------------------------------------------------------------------ pair buffer
    (* ramstyle = "logic" *) logic [7:0] b_use [NB];   // registers: use4 must not be a RAM's output
    // the taps' lines and offsets in a RAM, read at the issue (for L1: what reads it there is
    // registered); the sets the issue needs at once in flip-flops
    (* ramstyle = "M10K" *) logic [255:0] bl_a [NB];
    logic [255:0] bla_q;                    // {off[8], line[8]}: line k at [26*k], offset k at [208 + 6*k]
    logic [5:0]  b_set [NB][8];
    logic        bl_we;
    logic [BB-1:0] bl_wa;
    logic [255:0] bl_wd;
    function automatic logic [25:0] bln(input logic [255:0] q, input int k);
        return q[26*k +: 26];
    endfunction
    function automatic logic [5:0] blo(input logic [255:0] q, input int k);
        return q[208 + 6*k +: 6];
    endfunction
    logic [LB-1:0] b_bpp [NB];
    logic [PW-1:0] b_pay [NB];
    logic [BB:0] b_head, b_look, b_tail, b_tail_q;   // pointers mod 2 NB, index [BB-1:0]
    wire  [BB:0] b_used = b_tail - b_head;
    logic        inv_req, inv_on;
    logic [6:0]  inv_k;
    assign in_ready = (b_used < NBV) && !inv_req;

    // ------------------------------------------------------------------ tags: eight copies of four way RAMs
    // a copy reads {valid, slot, tag} of the four ways of one set: [22*w +: 22]; one write
    // port per way, shared by the eight copies: an allocation (straight from the registers of
    // L4, so the lookup reading in the same clock is the last that needs the snoop) or the
    // invalidation
    logic          tw_we [4];
    logic [5:0]    tw_wa;
    logic [21:0]   tw_wd;
    logic [5:0]    tg_ra [8];
    logic [87:0]   tg_q0 [8], tg_q [8];
    logic          adv;                     // the lookups move on (L4 empty or its pair leaves)
`ifdef VERILATOR
    logic [21:0]   tpeek [4];               // copy 0's four ways at the set being allocated (a check, below)
`endif
    genvar c, p, b, w;                      // Quartus 17: genvars outside the for
    generate for (c = 0; c < 8; c++) begin : g_tag
        for (w = 0; w < 4; w++) begin : g_way
            (* ramstyle = "M10K" *) logic [21:0] mem [64];
            initial for (int s = 0; s < 64; s++) mem[s] = '0;
            always_ff @(posedge clk) begin
                if (tw_we[w]) mem[tw_wa] <= tw_wd;
                if (adv) tg_q0[c][22*w +: 22] <= mem[tg_ra[c]];
            end
        end
        always_ff @(posedge clk) if (adv) tg_q[c] <= tg_q0[c];
    end endgenerate
`ifdef VERILATOR
    generate for (w = 0; w < 4; w++) begin : g_peek
        assign tpeek[w] = g_tag[0].g_way[w].mem[a_line[5:0]];
    end endgenerate
`endif

    // ------------------------------------------------------------------ data banks, two copies
    logic        bw_en;
    logic [10:0] bw_addr;                   // {set, way, slot, word}
    logic [31:0] bw_data [4];
    logic [10:0] br_addr [2][4];
    logic [31:0] br_q0 [2][4], br_q [2][4];
    generate for (p = 0; p < 2; p++) begin : g_copy
        for (b = 0; b < 4; b++) begin : g_bank
            (* ramstyle = "M10K" *) logic [31:0] mem [2048];
            always_ff @(posedge clk) begin
                if (bw_en) mem[bw_addr] <= bw_data[b];
                br_q0[p][b] <= mem[br_addr[p][b]];
                br_q[p][b]  <= br_q0[p][b];
            end
        end
    end endgenerate

    // ------------------------------------------------------------------ lookup L0 .. L3
    logic        v1, v2, v3;
    logic [BB-1:0] e1, e2, e3;
    snp_t        s1 [8], s2 [8], s3 [8];
    logic [25:0] ln2 [8], ln3 [8];
    logic [1:0]  pb2 [8], pb3 [8], pw2 [8], pw3 [8], py2 [8], py3 [8];   // bank, word, byte
    logic [7:0]  pj2, pj3, pj4;             // a tap's row parity (rows: for its line's fill)
    logic        a_jp;                      // the row parity of the line being allocated
    // L4: the pair being decided
    logic        v4;
    logic [BB-1:0] e4;
    logic [7:0]  use4;
    logic [25:0] ln4 [8];
    logic [7:0]  h4;                        // taps with their line (a hit or this pair's allocation)
    logic [1:0]  w4 [8];
    logic [7:0]  g4;
    logic [1:0]  pb4 [8], pw4 [8], py4 [8];
    logic [3:0]  nl4;                       // lines this pair allocated
    typedef enum logic [1:0] { S_LOOK, S_PREP, S_FIRE } l4_t;
    l4_t         l4;
    logic [7:0]  a_eq;                      // the pair's taps on the line being allocated
    logic [3:0]  a_gs;                      // the slots of the four ways of a_line's set
    assign a_g = !a_gs[a_w];                // the slot the way's old line does not use
    logic [9:0]  a_cnt, c_cnt;              // lines allocated, completed
    wire  [7:0]  miss4 = use4 & ~h4;
    // snoop results at L1 to L3 (L1's lines from the buffer RAM), and L3's decision for L4
    snp_t        n1 [8], n2 [8], n3 [8];
    logic [7:0]  ce1, cs1, ce2, cs2, ce3, cs3;   // per tap at L1 to L3: line, set equal to a_line (a clock ago)
    logic [7:0]  r_h, r_g;
    logic [1:0]  r_w [8];
    always_ff @(posedge clk)
        for (int k = 0; k < 8; k++) begin
            ce1[k] <= bln(bla_q, k) == a_line; cs1[k] <= bla_q[26*k +: 6] == a_line[5:0];
            ce2[k] <= ln2[k] == a_line;        cs2[k] <= ln2[k][5:0] == a_line[5:0];
            ce3[k] <= ln3[k] == a_line;        cs3[k] <= ln3[k][5:0] == a_line[5:0];
        end
    always_comb
        for (int k = 0; k < 8; k++) begin
            logic [3:0] hv;                 // per way: the RAM holds the tap's line (in one way at most)
            logic hg; logic [1:0] hw;
            n1[k] = snoop(s1[k], ce1[k], cs1[k], fire, a_w, a_g);
            n2[k] = snoop(s2[k], ce2[k], cs2[k], fire, a_w, a_g);
            n3[k] = snoop(s3[k], ce3[k], cs3[k], fire, a_w, a_g);
            hg = 1'b0; hw = 2'd0;
            for (int x = 0; x < 4; x++) begin
                hv[x] = tg_q[k][22*x + 21] && tg_q[k][22*x +: 20] == ln3[k][25:6];
                if (hv[x]) begin hw = 2'(x); hg = tg_q[k][22*x + 20]; end
            end
            r_h[k] = n3[k].fv || ((hv & ~n3[k].vic) != 4'd0);
            r_w[k] = n3[k].fv ? n3[k].fw : hw;
            r_g[k] = n3[k].fv ? n3[k].fg : hg;
        end

    // ------------------------------------------------------------------ queue
    logic          q_wr, q_pop, q_v;
    logic [QW-1:0] q_din, q_dout;
    logic [QB:0]   q_count;
    sync_fifo #(.W(QW), .DEPTH(FD)) u_q (.clk, .rst, .wr(q_wr), .din(q_din), .pop(q_pop),
        .dout(q_dout), .dvalid(q_v), .count(q_count));
    logic          h_v;                     // the head, in registers (below)
    logic [QW-1:0] h_d;
    logic [3:0]    h_nl;                    // allocations of the pair that went last
    logic q_room;                           // room for a pair (one push a clock: decided a clock ahead)
    // the pair leaves L4: no line missing (after this clock's allocation) and room in the queue
    wire take = fire && ((miss4 & ~a_eq) == 8'd0);
    wire push = v4 && q_room && ((l4 == S_LOOK && miss4 == 8'd0) || take);
    assign adv = !v4 || push;
    wire issue = adv && (b_look != b_tail_q);

    // ways busy (their other slot still read by pairs in the queue), the slot of each way's
    // line, the round-robin victim pointer per set
    // In memories by set, for an allocation reads and writes one set and a release one: {a bit per way that each allocation
    // turns, victim pointer, slots} and a bit per way that each release turns. A way is busy while its two bits differ.
    // The invalidation, before which all ways are released, clears both. The releases' twice, for its two readers
    (* ramstyle = "MLAB, no_rw_check" *) logic [9:0] al_m [64];
    (* ramstyle = "MLAB, no_rw_check" *) logic [3:0] rl_a [64];
    (* ramstyle = "MLAB, no_rw_check" *) logic [3:0] rl_b [64];
    wire  [9:0]  al_q = al_m[a_line[5:0]];
    logic [3:0]  a_al;                      // the allocations' bits of a_line's set
    wire  [3:0]  busy = al_q[9:6] ^ rl_a[a_line[5:0]];
    logic        al_we, rl_we; logic [5:0] al_wa, rl_wa; logic [9:0] al_wd; logic [3:0] rl_wd;
    always_ff @(posedge clk) begin
        if (al_we) al_m[al_wa] <= al_wd;
        if (rl_we) begin rl_a[rl_wa] <= rl_wd; rl_b[rl_wa] <= rl_wd; end
    end
    // fills: lines from allocation to completion, in order
    (* ramstyle = "MLAB" *) logic [25:0] ft_line [NF];
    (* ramstyle = "MLAB" *) logic [LB+9:0] ft_sb [NF];  // {set, way, slot, row parity, bpp}
    logic [FB:0] ft_head, ft_issue, ft_tail;            // pointers mod 2 NF
    wire  [FB:0] ft_used = ft_tail - ft_head;
    logic ft_room;                          // room for a line (one allocation a clock: decided a clock ahead)
    assign fire = v4 && (l4 == S_FIRE) && ft_room;
    // released ways: one per allocation, in order, freed as their pairs reach the head
    logic        vf_pop, vf_v;
    logic [7:0]  vf_dout;
    logic [8:0]  vf_count;
    logic [9:0]  rel;                       // allocations whose pairs have passed the head
    wire  rel_go = (rel != 10'd0) && vf_v;
    assign vf_pop = rel_go;
    sync_fifo #(.W(8), .DEPTH(256)) u_vf (.clk, .rst, .wr(fire), .din({a_line[5:0], a_w}), .pop(vf_pop),
        .dout(vf_dout), .dvalid(vf_v), .count(vf_count));

    always_ff @(posedge clk) begin
        bl_we <= 1'b0;
        b_tail_q <= b_tail;
        q_room <= ({1'b0, q_count} + (QB+2)'(q_wr) + (QB+2)'(push)) < (QB+2)'(FD - 1);
        ft_room <= ft_used + (fire ? 1'b1 : 1'b0) < (FB+1)'(NF - 1);
        // ---- accept ----
        if (in_valid && in_ready) begin
            b_use[b_tail[BB-1:0]] <= in_use;
            for (int k = 0; k < 8; k++) begin
                b_set[b_tail[BB-1:0]][k] <= bl_set(in_line[k]);
                bl_wd[26*k +: 26] <= hl(in_line[k]);
                bl_wd[208 + 6*k +: 6] <= in_off[k];
            end
            bl_we <= 1'b1; bl_wa <= b_tail[BB-1:0];
            b_bpp[b_tail[BB-1:0]] <= in_bpp;
            b_pay[b_tail[BB-1:0]] <= in_pay;
            b_tail <= b_tail + 1'b1;
        end
        if (bl_we) bl_a[bl_wa] <= bl_wd;
        // ---- L0: issue (an entry is read a clock after its write: b_tail_q) ----
        if (issue) begin
            for (int k = 0; k < 8; k++) tg_ra[k] <= b_set[b_look[BB-1:0]][k];
            bla_q <= bl_a[b_look[BB-1:0]];
            b_look <= b_look + 1'b1;
        end
        // ---- L1 .. L3: move on, or wait and keep snooping ----
        if (adv) begin
            v1 <= issue; e1 <= b_look[BB-1:0];
            v2 <= v1; e2 <= e1;
            v3 <= v2; e3 <= e2;
            for (int k = 0; k < 8; k++) begin
                s1[k] <= '0;
                s2[k] <= n1[k];
                ln2[k] <= bln(bla_q, k);
                pb2[k] <= bank_of(b_bpp[e1], blo(bla_q, k));
                pw2[k] <= word_of(b_bpp[e1], blo(bla_q, k));
                py2[k] <= byte_of(b_bpp[e1], blo(bla_q, k));
                pj2[k] <= bla_q[208 + 6*k]; pj3[k] <= pj2[k];      // bit 0 of the tap's offset
                s3[k] <= n2[k];
                ln3[k] <= ln2[k]; pb3[k] <= pb2[k]; pw3[k] <= pw2[k]; py3[k] <= py2[k];
            end
        end else
            for (int k = 0; k < 8; k++) begin s1[k] <= n1[k]; s2[k] <= n2[k]; s3[k] <= n3[k]; end
        // ---- L4: decide ----
        if (adv) begin
            v4 <= v3; e4 <= e3; use4 <= b_use[e3];
            h4 <= r_h; g4 <= r_g;
            for (int k = 0; k < 8; k++) begin
                w4[k] <= r_w[k]; ln4[k] <= ln3[k]; pb4[k] <= pb3[k]; pw4[k] <= pw3[k]; py4[k] <= py3[k];
                pj4[k] <= pj3[k];
            end
            l4 <= S_LOOK; nl4 <= 4'd0;
        end else if (v4)
            case (l4)
            S_LOOK: begin
                // the first missing tap's line, and the taps on it
                logic [25:0] fl;
                logic        fj;
                fl = '0; fj = 1'b0;
                for (int k = 7; k >= 0; k--) if (miss4[k]) begin fl = ln4[k]; fj = pj4[k]; end
                a_line <= fl; a_jp <= fj;
                if (miss4 != 8'd0) l4 <= S_PREP;
            end
            S_PREP: begin
                // a way the pair does not read and no pair in the queue may still read, the
                // first from the set's round-robin pointer; the pair's taps on the line
                logic [3:0] pr, fr, fo;
                logic [1:0] r, f;
                pr = 4'd0;
                for (int k = 0; k < 8; k++)
                    if (use4[k] && h4[k] && ln4[k][5:0] == a_line[5:0]) pr[w4[k]] = 1'b1;
                fr = ~busy & ~pr;
                r = al_q[5:4];
                for (int k = 0; k < 4; k++) fo[k] = fr[2'(r + 2'(k))];
                f = fo[0] ? 2'd0 : fo[1] ? 2'd1 : fo[2] ? 2'd2 : 2'd3;
                a_w <= r + f;
                a_gs <= al_q[3:0]; a_al <= al_q[9:6];
                for (int k = 0; k < 8; k++) a_eq[k] <= use4[k] && (ln4[k] == a_line);
                if (fo != 4'd0) l4 <= S_FIRE;
`ifdef VERILATOR
                if (pr == 4'hF) $display("TEXCACHE: a pair reads all four ways of set %0d and misses another line", a_line[5:0]);
`endif
            end
            S_FIRE: if (fire) begin
                for (int k = 0; k < 8; k++) if (a_eq[k]) begin h4[k] <= 1'b1; w4[k] <= a_w; g4[k] <= a_g; end
                nl4 <= nl4 + 4'd1;
                l4 <= S_LOOK;
            end
            default: l4 <= S_LOOK;
            endcase
        // ---- an allocation: the way's tag (written straight from these registers), busy,
        // its slot, the victim pointer, the fill ----
        if (fire) begin
            ft_line[ft_tail[FB-1:0]] <= a_line;
            ft_sb[ft_tail[FB-1:0]] <= {a_line[5:0], a_w, a_g, a_jp, b_bpp[e4]};
            ft_tail <= ft_tail + 1'b1;
            a_cnt <= a_cnt + 10'd1;
            st_misses <= st_misses + 32'd1;
`ifdef VERILATOR
            if (busy[a_w]) $display("TEXCACHE: way %0d of set %0d taken while busy", a_w, a_line[5:0]);
            for (int x = 0; x < 4; x++)
                if (tpeek[x][21] && tpeek[x][19:0] == a_line[25:6]) $display("TEXCACHE: line %h allocated while in way %0d", a_line, x);
`endif
        end
        // ---- into the queue ----
        q_wr <= push;
        if (push) begin
            q_din[QW-1 -: 8] <= use4;
            q_din[QW-9 -: LB] <= b_bpp[e4];
            q_din[QW-9-LB -: PW] <= b_pay[e4];
            q_din[8*TW + 4 +: 10] <= a_cnt + (fire ? 10'd1 : 10'd0);
            q_din[8*TW +: 4] <= nl4 + (fire ? 4'd1 : 4'd0);
            for (int k = 0; k < 8; k++) begin
                logic [1:0] ww; logic gg;
                ww = (fire && a_eq[k]) ? a_w : w4[k];
                gg = (fire && a_eq[k]) ? a_g : g4[k];
                q_din[TW*k +: TW] <= {ln4[k][5:0], ww, gg, pw4[k], pb4[k], py4[k]};
            end
            b_head <= b_head + 1'b1;
        end
        // ---- invalidation, once nothing is in hand ----
        if (inval) inv_req <= 1'b1;
        if (inv_req && !inv_on && b_used == '0 && !v1 && !v2 && !v3 && !v4 && !q_wr && q_count == '0 && !h_v && !hb_v
            && h_nl == 4'd0 && ft_used == '0 && rel == 10'd0 && !vf_v && vf_count == '0) begin
            inv_on <= 1'b1; inv_k <= 7'd0;
        end
        if (inv_on) begin
            inv_k <= inv_k + 7'd1;
            if (inv_k == 7'd63) begin inv_on <= 1'b0; inv_req <= 1'b0; end
        end
        if (rst) begin
            b_head <= '0; b_look <= '0; b_tail <= '0; b_tail_q <= '0;
            v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0; l4 <= S_LOOK;
            ft_tail <= '0; a_cnt <= 10'd0; q_wr <= 1'b0; q_room <= 1'b0; ft_room <= 1'b0;
            inv_req <= 1'b1; inv_on <= 1'b0;
            st_misses <= 32'd0;
        end
    end
    always_comb begin
        al_we = inv_on || fire; al_wa = tw_wa;
        al_wd = inv_on ? '0 : {a_al ^ (4'd1 << a_w), a_w + 2'd1, a_gs ^ (4'd1 << a_w)};
        rl_we = inv_on || rel_go; rl_wa = inv_on ? inv_k[5:0] : vf_dout[7:2];
        rl_wd = inv_on ? '0 : rl_b[vf_dout[7:2]] ^ (4'd1 << vf_dout[1:0]);
    end
    always_comb begin
        for (int x = 0; x < 4; x++) tw_we[x] = inv_on || (fire && a_w == 2'(x));
        tw_wa = inv_on ? inv_k[5:0] : a_line[5:0];
        tw_wd = inv_on ? '0 : {1'b1, a_g, a_line[25:6]};
    end

    // ------------------------------------------------------------------ the head: texels, in order
    logic        d_v [1:3];
    logic [1:0]  d_tb [1:3][8], d_by [1:3][8];
    logic [LB-1:0] d_bpp [1:3];
    logic [PW-1:0] d_pay [1:3];
    logic          of_wr, of_v, of_pop;
    logic [OW-1:0] of_din, of_dout;
    logic [4:0]    of_count;
    sync_fifo #(.W(OW), .DEPTH(16)) u_of (.clk, .rst, .wr(of_wr), .din(of_din), .pop(of_pop),
        .dout(of_dout), .dvalid(of_v), .count(of_count));
    assign out_valid = of_v;
    assign of_pop = of_v && out_ready;
    always_comb begin
        for (int k = 0; k < 8; k++) begin
            out_word[k] = of_dout[32*k +: 32];
            out_byte[k] = of_dout[256 + 2*k +: 2];
        end
        out_bpp = of_dout[272 +: LB];
        out_pay = of_dout[272 + LB +: PW];
    end
    // the head in registers (the queue's output is a RAM's): A goes out, B waits behind it
    // (the queue is read whenever B is free, whatever A does). A's lines up to its last
    // allocation are in once c_cnt has reached that count (counts mod 1024: at most 512 apart)
    logic          hb_v;
    logic [QW-1:0] hb_d;
    wire  [9:0] h_ahead = c_cnt - h_d[8*TW + 4 +: 10];
    wire        h_in = !h_ahead[9];
    wire  [5:0] o_used = 6'(of_count) + 6'(d_v[1]) + 6'(d_v[2]) + 6'(d_v[3]) + 6'(of_wr);
    wire        go = h_v && h_in && (o_used < 6'd15);
    assign q_pop = q_v && !hb_v;
    always_ff @(posedge clk) begin
        if (!h_v || go) begin
            if (hb_v) begin h_d <= hb_d; hb_v <= 1'b0; h_v <= 1'b1; end
            else if (q_pop) begin h_d <= q_dout; h_v <= 1'b1; end
            else h_v <= 1'b0;
        end else if (q_pop) begin hb_d <= q_dout; hb_v <= 1'b1; end
        d_v[1] <= go;
        h_nl <= go ? h_d[8*TW +: 4] : 4'd0;
        if (go) begin
            for (int k = 0; k < 8; k++) begin
                logic [TW-1:0] t;
                t = h_d[TW*k +: TW];                // {slot, word, bank, byte}
                if (h_d[QW-8 + k]) br_addr[k >> 2][t[3:2]] <= t[14:4];
                d_tb[1][k] <= t[3:2];
                d_by[1][k] <= t[1:0];
            end
            d_bpp[1] <= h_d[QW-9 -: LB];
            d_pay[1] <= h_d[QW-9-LB -: PW];
            st_pairs <= st_pairs + 32'd1;
        end
        rel <= rel + 10'(h_nl) - (rel_go ? 10'd1 : 10'd0);
        d_v[2] <= d_v[1]; d_tb[2] <= d_tb[1]; d_by[2] <= d_by[1]; d_bpp[2] <= d_bpp[1]; d_pay[2] <= d_pay[1];
        d_v[3] <= d_v[2]; d_tb[3] <= d_tb[2]; d_by[3] <= d_by[2]; d_bpp[3] <= d_bpp[2]; d_pay[3] <= d_pay[2];
        of_wr <= d_v[3];
        for (int k = 0; k < 8; k++) begin
            of_din[32*k +: 32]    <= br_q[k >> 2][d_tb[3][k]];
            of_din[256 + 2*k +: 2] <= d_by[3][k];
        end
        of_din[272 +: LB] <= d_bpp[3];
        of_din[272 + LB +: PW] <= d_pay[3];
        if (rst) begin
            h_v <= 1'b0; hb_v <= 1'b0; h_nl <= 4'd0;
            d_v[1] <= 1'b0; d_v[2] <= 1'b0; d_v[3] <= 1'b0; of_wr <= 1'b0;
            rel <= 10'd0; st_pairs <= 32'd0;
        end
    end

    assign idle = !inv_req && b_used == '0 && !v1 && !v2 && !v3 && !v4 && !q_wr && q_count == '0 && !h_v && !hb_v
                  && !d_v[1] && !d_v[2] && !d_v[3] && !of_wr && !of_v && ft_used == '0 && !m_rd;

    // ------------------------------------------------------------------ fills
    // Reads go out in table order, up to NO at a time (the line read from its RAM a clock
    // ahead); the beats come back in that order into one line buffer. The clock after a line's
    // eighth beat the writer starts: four writes of one word into each bank of both copies,
    // then the line completes. The next line's beats may already arrive: write k reads beats
    // {2k, 2k + 1} (8 bpp) or {k', k' + 2} with k' = 0, 1, 4, 5 (16, 32 bpp), always before
    // beat j of the next line lands (clock j + 2).
    logic [63:0] fb [8];
    logic [2:0]  rx_k;
    logic        wr_act;
    logic [2:0]  wr_k;
    logic [25:0] fq;                        // the line at ft_issue, read a clock ago
    logic [FB:0] fq_a;
    logic        fq_ok;
    logic [LB+9:0] fw_sb;                   // {set, way, slot, row parity, bpp} of the line at ft_head
    logic        c_v;                       // a line completed (for testbenches)
    always_ff @(posedge clk) begin
        bw_en <= 1'b0;
        c_v <= 1'b0;
        fq <= ft_line[ft_issue[FB-1:0]]; fq_a <= ft_issue; fq_ok <= (ft_issue != ft_tail);
        fw_sb <= ft_sb[ft_head[FB-1:0]];
        // issue
        if (m_rd && !m_busy) begin m_rd <= 1'b0; ft_issue <= ft_issue + 1'b1; end
        else if (!m_rd && fq_ok && fq_a == ft_issue && (ft_issue - ft_head) < (FB+1)'(NO)) begin
            m_rd <= 1'b1; m_addr <= {hl(fq), 3'd0}; m_bcnt <= 8'd8;   // hl: the line's address again
        end
        // write the line into the banks
        if (wr_act) begin
            if (wr_k < 3'd4) begin
                for (int bk = 0; bk < 4; bk++) begin
                    logic [31:0] wv;
                    for (int y = 0; y < 4; y++) begin
                        logic [5:0] o;           // line offset of byte y of word wr_k in bank bk
                        case (fw_sb[1:0])
                            2'd0:    o = {wr_k[1], bk[1], wr_k[0], bk[0], 2'(y)};
                            2'd1:    o = {wr_k[1], bk[1], wr_k[0], y[1], bk[0], y[0]};
                            2'd2:    o = {wr_k[1], wr_k[0], bk[1], y[1], y[0], bk[0]};
                            default: o = {wr_k[1], wr_k[0], bk[1] ^ fw_sb[2], bk[0], 2'(y)};   // rows: i = {word, bank - 2 jp}
                        endcase
                        wv[8*y +: 8] = fb[o[5:3]][8*o[2:0] +: 8];
                    end
                    bw_data[bk] <= wv;
                end
                bw_en <= 1'b1; bw_addr <= {fw_sb[LB+9 -: 9], wr_k[1:0]};
                wr_k <= wr_k + 3'd1;
            end else begin
                c_v <= 1'b1;
                c_cnt <= c_cnt + 10'd1;
                wr_act <= 1'b0;
                ft_head <= ft_head + 1'b1;
            end
        end
        // receive (a line's eighth beat starts the writer; the last one finished long before)
        if (m_dout_ready) begin
            fb[rx_k] <= m_dout;
            rx_k <= rx_k + 3'd1;
            if (rx_k == 3'd7) begin wr_act <= 1'b1; wr_k <= 3'd0; end
        end
        if (rst) begin
            m_rd <= 1'b0; ft_issue <= '0; ft_head <= '0; rx_k <= 3'd0; wr_act <= 1'b0; c_cnt <= 10'd0;
        end
    end
endmodule


// tex_cache_dp - The texture cache for two texture stages a clock (2026-11-17; doc/BUDGET.md,
// "Two textures a clock: two caches, or one cache read twice a clock"). tex_cache's design
// (above) for a group of two pairs in place of one: half A, a pass of stage 0, and half B, a
// pass of stage 1 of the same row, sixteen taps. The group is looked up in one directory,
// sixteen copies of the tags (every tap its own, as in tex_cache), and read from one set of data
// banks that tex_ram_dp (below) reads twice in each core clock at clk_2x: A's taps in the first
// half of the clock, B's in the second (B's words come a clock after A's, and A's wait for
// them). The allocation of missing lines at L4, the two slots of a way, the queue and the fills
// are tex_cache's; the lines' 16 KB serve both stages.
//
// A group whose halves read lines in a common set (the caller says so: in_ovl) goes in as two
// groups, its A half alone, then its B half alone. So no group reads more lines of a set than a
// pair does, at most four, and tex_cache's argument for a free way holds.
//
// A half is there or not (in_hv); a half without taps in use (an empty pass, or pixels not
// covered) is still a half and comes out as one.
module tex_cache_dp #(
    parameter int PW = 64,                  // payload bits per half
    parameter int FD = 512                  // groups in the queue (a power of two)
) (
    input  logic        clk,
    input  logic        clk_2x,             // twice clk, edge on edge
    input  logic        rst,
    // groups from the tap units
    input  logic        in_valid,
    output logic        in_ready,
    input  logic [1:0]  in_hv,              // the halves there: [0] A, [1] B
    input  logic        in_ovl,             // the halves' taps in use read a common set
    input  logic [15:0] in_use,             // taps that are read: half h, pixel p, tap t at [8h + 4p + t]
    input  logic [25:0] in_line [16],
    input  logic [5:0]  in_off [16],
    input  logic [1:0]  in_bpp [2],         // per half: 0: 32, 1: 16, 2: 8 bits per texel, 3: 32 in rows
    input  logic [PW-1:0] in_pay [2],
    input  logic        inval,              // as tex_cache's
    // texel words, in order
    output logic        out_valid,
    input  logic        out_ready,
    output logic [1:0]  out_hv,
    output logic [31:0] out_word [16],
    output logic [1:0]  out_byte [16],
    output logic [1:0]  out_bpp [2],
    output logic [PW-1:0] out_pay [2],
    // DDR master, reads only
    output logic        m_rd,
    output logic [28:0] m_addr,
    output logic [7:0]  m_bcnt,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,
    // statistics
    output logic [31:0] st_pairs,
    output logic [31:0] st_misses,
    output logic        idle
);
    localparam int NT = 16;                 // taps of a group
    localparam int NB = 8;                  // groups in the lookup buffer
    localparam int BB = $clog2(NB);
    localparam logic [BB:0] NBV = NB;
    localparam int NF = 32;                 // lines between allocation and completion
    localparam int FB = $clog2(NF);
    localparam int NO = 8;                  // fill reads out at a time
    localparam int QB = $clog2(FD);
    localparam int TW = 15;                 // per tap in the queue: {slot, word, bank, byte}
    localparam int LO = NT * 26;            // the buffer RAM's word: lines, offsets from here
    localparam int BW = NT * 32;
    // a queue entry: the taps, the group's allocations, the allocation count, payloads, texel
    // sizes, halves, taps in use
    localparam int Q_NL = NT * TW;
    localparam int Q_AC = Q_NL + 4;
    localparam int Q_PY = Q_AC + 10;
    localparam int Q_BP = Q_PY + 2 * PW;
    localparam int Q_HV = Q_BP + 4;
    localparam int Q_US = Q_HV + 2;
    localparam int QW = Q_US + NT;
    // the output FIFO's entry: words, bytes, texel sizes, payloads, halves
    localparam int O_BY = NT * 32;
    localparam int O_BP = O_BY + NT * 2;
    localparam int O_PY = O_BP + 4;
    localparam int O_HV = O_PY + 2 * PW;
    localparam int OW = O_HV + 2;

    function automatic logic [1:0] bank_of(input logic [1:0] bpp, input logic [5:0] o);
        case (bpp)
            2'd0:    return {o[4], o[2]};
            2'd1:    return {o[4], o[1]};
            2'd2:    return {o[3], o[0]};
            default: return {o[3] ^ o[0], o[2]};
        endcase
    endfunction
    function automatic logic [1:0] word_of(input logic [1:0] bpp, input logic [5:0] o);
        return bpp[1] ? {o[5], o[4]} : {o[5], o[3]};
    endfunction
    function automatic logic [1:0] byte_of(input logic [1:0] bpp, input logic [5:0] o);
        case (bpp)
            2'd1:    return {o[2], 1'b0};
            2'd2:    return {o[2], o[1]};
            default: return 2'd0;
        endcase
    endfunction

    // an allocation in this clock (the snoop of the lookups in flight): {line, way, slot}
    logic        fire;
    logic [25:0] a_line;
    logic [1:0]  a_w;
    logic        a_g;
    typedef struct packed { logic fv; logic [1:0] fw; logic fg; logic [3:0] vic; } snp_t;
    function automatic snp_t snoop(input snp_t s, input logic eq, input logic st, input logic a,
                                   input logic [1:0] aw, input logic ag);
        snp_t r;
        r = s;
        if (a) begin
            if (eq) begin r.fv = 1'b1; r.fw = aw; r.fg = ag; end
            else if (st) begin
                r.vic[aw] = 1'b1;
                if (s.fv && s.fw == aw) r.fv = 1'b0;
            end
        end
        return r;
    endfunction

    // ------------------------------------------------------------------ group buffer
    (* ramstyle = "logic" *) logic [NT-1:0] b_use [NB];
    (* ramstyle = "M10K" *) logic [BW-1:0] bl_a [NB];
    logic [BW-1:0] bla_q;                   // {off[16], line[16]}: line k at [26*k], offset k at [LO + 6*k]
    logic [5:0]  b_set [NB][NT];
    logic        bl_we;
    logic [BB-1:0] bl_wa;
    logic [BW-1:0] bl_wd;
    function automatic logic [25:0] bln(input logic [BW-1:0] q, input int k);
        return q[26*k +: 26];
    endfunction
    function automatic logic [5:0] blo(input logic [BW-1:0] q, input int k);
        return q[LO + 6*k +: 6];
    endfunction
    logic [1:0]  b_bpp [NB][2];
    logic [PW-1:0] b_pay [NB][2];
    logic [1:0]  b_hv [NB];
    logic [BB:0] b_head, b_look, b_tail, b_tail_q;   // pointers mod 2 NB, index [BB-1:0]
    wire  [BB:0] b_used = b_tail - b_head;
    logic        inv_req, inv_on;
    logic [6:0]  inv_k;
    // a group that goes in as two: its A half is in, its B half goes next
    logic        acc_b;
    wire         two = in_ovl && (in_hv == 2'b11);
    wire         b_room = (b_used < NBV) && !inv_req;
    assign in_ready = b_room && (!two || acc_b);

    // ------------------------------------------------------------------ tags: sixteen copies of four way RAMs
    logic          tw_we [4];
    logic [5:0]    tw_wa;
    logic [21:0]   tw_wd;
    logic [5:0]    tg_ra [NT];
    logic [87:0]   tg_q0 [NT], tg_q [NT];
    logic          adv;                     // the lookups move on (L4 empty or its group leaves)
`ifdef VERILATOR
    logic [21:0]   tpeek [4];               // copy 0's four ways at the set being allocated (a check, below)
`endif
    genvar c, p, b, w;
    generate for (c = 0; c < NT; c++) begin : g_tag
        for (w = 0; w < 4; w++) begin : g_way
            (* ramstyle = "M10K" *) logic [21:0] mem [64];
            initial for (int s = 0; s < 64; s++) mem[s] = '0;
            always_ff @(posedge clk) begin
                if (tw_we[w]) mem[tw_wa] <= tw_wd;
                if (adv) tg_q0[c][22*w +: 22] <= mem[tg_ra[c]];
            end
        end
        always_ff @(posedge clk) if (adv) tg_q[c] <= tg_q0[c];
    end endgenerate
`ifdef VERILATOR
    generate for (w = 0; w < 4; w++) begin : g_peek
        assign tpeek[w] = g_tag[0].g_way[w].mem[a_line[5:0]];
    end endgenerate
`endif

    // ------------------------------------------------------------------ data banks, two copies, read twice a clock
    logic        bw_en;
    logic [10:0] bw_addr;                   // {set, way, slot, word}
    logic [31:0] bw_data [4];
    logic [31:0] qa [2][4], qb [2][4];      // A's words (when tex_cache's br_q has them), B's a clock later
    logic [10:0] ra_nx [2][4], rb_nx [2][4];
    logic        ra_ld [2][4], rb_ld [2][4];
    // The phase of clk_2x against clk, once for the cache (tex_ram_dp's head; tex_cache's trial of
    // 2026-11-17, doc/BUDGET.md): a toggle at the core's clock, taken at every rising edge of
    // clk_2x. ph_n turns over at the middle edges and ph_s an edge later; m0 is 1 while the coming
    // rising edge of clk_2x is a middle one (between two of the core's).
    logic ph_t = 1'b0, ph_n = 1'b0, ph_s = 1'b0, m0 = 1'b0;
    always_ff @(posedge clk) ph_t <= ~ph_t;
    always_ff @(posedge clk_2x) begin
        ph_n <= ph_t;
        ph_s <= ph_n;
        m0   <= (ph_n != ph_s);
    end
    generate for (p = 0; p < 2; p++) begin : g_copy
        for (b = 0; b < 4; b++) begin : g_bank
            tex_ram_dp #(.D(2048), .W(32), .SW(4)) u_ram (
                .clk, .clk_2x, .m0, .we(bw_en), .wa(bw_addr), .wd(bw_data[b]),
                .a_load(ra_ld[p][b]), .a_next(ra_nx[p][b]), .q_a(qa[p][b]),
                .b_load(rb_ld[p][b]), .b_next(rb_nx[p][b]), .q_b(qb[p][b]));
        end
    end endgenerate

    // ------------------------------------------------------------------ lookup L0 .. L3
    logic        v1, v2, v3;
    logic [BB-1:0] e1, e2, e3;
    snp_t        s1 [NT], s2 [NT], s3 [NT];
    logic [25:0] ln2 [NT], ln3 [NT];
    logic [1:0]  pb2 [NT], pb3 [NT], pw2 [NT], pw3 [NT], py2 [NT], py3 [NT];   // bank, word, byte
    logic [NT-1:0] pj2, pj3, pj4;           // a tap's row parity (rows: for its line's fill)
    logic        a_jp;                      // the row parity of the line being allocated
    logic        a_h;                       // the half of the line being allocated (its texel size)
    // L4: the group being decided
    logic        v4;
    logic [BB-1:0] e4;
    logic [NT-1:0] use4;
    logic [25:0] ln4 [NT];
    logic [NT-1:0] h4;                      // taps with their line (a hit or this group's allocation)
    logic [1:0]  w4 [NT];
    logic [NT-1:0] g4;
    logic [1:0]  pb4 [NT], pw4 [NT], py4 [NT];
    logic [3:0]  nl4;                       // lines this group allocated
    typedef enum logic [1:0] { S_LOOK, S_PREP, S_FIRE } l4_t;
    l4_t         l4;
    logic [NT-1:0] a_eq;                    // the group's taps on the line being allocated
    logic [3:0]  a_gs;                      // the slots of the four ways of a_line's set
    assign a_g = !a_gs[a_w];                // the slot the way's old line does not use
    logic [9:0]  a_cnt, c_cnt;              // lines allocated, completed
    wire  [NT-1:0] miss4 = use4 & ~h4;
    snp_t        n1 [NT], n2 [NT], n3 [NT];
    logic [NT-1:0] ce1, cs1, ce2, cs2, ce3, cs3;
    logic [NT-1:0] r_h, r_g;
    logic [1:0]  r_w [NT];
    always_ff @(posedge clk)
        for (int k = 0; k < NT; k++) begin
            ce1[k] <= bln(bla_q, k) == a_line; cs1[k] <= bla_q[26*k +: 6] == a_line[5:0];
            ce2[k] <= ln2[k] == a_line;        cs2[k] <= ln2[k][5:0] == a_line[5:0];
            ce3[k] <= ln3[k] == a_line;        cs3[k] <= ln3[k][5:0] == a_line[5:0];
        end
    always_comb
        for (int k = 0; k < NT; k++) begin
            logic [3:0] hv;
            logic hg; logic [1:0] hw;
            n1[k] = snoop(s1[k], ce1[k], cs1[k], fire, a_w, a_g);
            n2[k] = snoop(s2[k], ce2[k], cs2[k], fire, a_w, a_g);
            n3[k] = snoop(s3[k], ce3[k], cs3[k], fire, a_w, a_g);
            hg = 1'b0; hw = 2'd0;
            for (int x = 0; x < 4; x++) begin
                hv[x] = tg_q[k][22*x + 21] && tg_q[k][22*x +: 20] == ln3[k][25:6];
                if (hv[x]) begin hw = 2'(x); hg = tg_q[k][22*x + 20]; end
            end
            r_h[k] = n3[k].fv || ((hv & ~n3[k].vic) != 4'd0);
            r_w[k] = n3[k].fv ? n3[k].fw : hw;
            r_g[k] = n3[k].fv ? n3[k].fg : hg;
        end

    // ------------------------------------------------------------------ queue
    logic          q_wr, q_pop, q_v;
    logic [QW-1:0] q_din, q_dout;
    logic [QB:0]   q_count;
    sync_fifo #(.W(QW), .DEPTH(FD)) u_q (.clk, .rst, .wr(q_wr), .din(q_din), .pop(q_pop),
        .dout(q_dout), .dvalid(q_v), .count(q_count));
    logic          h_v;
    logic [QW-1:0] h_d;
    logic [3:0]    h_nl;
    logic q_room;
    wire take = fire && ((miss4 & ~a_eq) == '0);
    wire push = v4 && q_room && ((l4 == S_LOOK && miss4 == '0) || take);
    assign adv = !v4 || push;
    wire issue = adv && (b_look != b_tail_q);

    logic [255:0] busy, gen;
    logic [1:0]  rr [64];
    (* ramstyle = "MLAB" *) logic [25:0] ft_line [NF];
    (* ramstyle = "MLAB" *) logic [11:0] ft_sb [NF];    // {set, way, slot, row parity, bpp}
    logic [FB:0] ft_head, ft_issue, ft_tail;
    wire  [FB:0] ft_used = ft_tail - ft_head;
    logic ft_room;
    assign fire = v4 && (l4 == S_FIRE) && ft_room;
    logic        vf_pop, vf_v;
    logic [7:0]  vf_dout;
    logic [8:0]  vf_count;
    logic [9:0]  rel;
    wire  rel_go = (rel != 10'd0) && vf_v;
    assign vf_pop = rel_go;
    sync_fifo #(.W(8), .DEPTH(256)) u_vf (.clk, .rst, .wr(fire), .din({a_line[5:0], a_w}), .pop(vf_pop),
        .dout(vf_dout), .dvalid(vf_v), .count(vf_count));

    always_ff @(posedge clk) begin
        bl_we <= 1'b0;
        b_tail_q <= b_tail;
        q_room <= ({1'b0, q_count} + (QB+2)'(q_wr) + (QB+2)'(push)) < (QB+2)'(FD - 1);
        ft_room <= ft_used + (fire ? 1'b1 : 1'b0) < (FB+1)'(NF - 1);
        // ---- accept: the group, or of a group that goes in as two its A half, then its B half ----
        if (in_valid && b_room) begin
            logic [1:0] hm;
            hm = !two ? in_hv : acc_b ? 2'b10 : 2'b01;
            b_use[b_tail[BB-1:0]] <= in_use & {{8{hm[1]}}, {8{hm[0]}}};
            for (int k = 0; k < NT; k++) begin
                b_set[b_tail[BB-1:0]][k] <= in_line[k][5:0];
                bl_wd[26*k +: 26] <= in_line[k];
                bl_wd[LO + 6*k +: 6] <= in_off[k];
            end
            bl_we <= 1'b1; bl_wa <= b_tail[BB-1:0];
            for (int h = 0; h < 2; h++) begin
                b_bpp[b_tail[BB-1:0]][h] <= in_bpp[h];
                b_pay[b_tail[BB-1:0]][h] <= in_pay[h];
            end
            b_hv[b_tail[BB-1:0]] <= hm;
            b_tail <= b_tail + 1'b1;
            acc_b <= two && !acc_b;
        end
        if (bl_we) bl_a[bl_wa] <= bl_wd;
        // ---- L0: issue (an entry is read a clock after its write: b_tail_q) ----
        if (issue) begin
            for (int k = 0; k < NT; k++) tg_ra[k] <= b_set[b_look[BB-1:0]][k];
            bla_q <= bl_a[b_look[BB-1:0]];
            b_look <= b_look + 1'b1;
        end
        // ---- L1 .. L3: move on, or wait and keep snooping ----
        if (adv) begin
            v1 <= issue; e1 <= b_look[BB-1:0];
            v2 <= v1; e2 <= e1;
            v3 <= v2; e3 <= e2;
            for (int k = 0; k < NT; k++) begin
                s1[k] <= '0;
                s2[k] <= n1[k];
                ln2[k] <= bln(bla_q, k);
                pb2[k] <= bank_of(b_bpp[e1][k >> 3], blo(bla_q, k));
                pw2[k] <= word_of(b_bpp[e1][k >> 3], blo(bla_q, k));
                py2[k] <= byte_of(b_bpp[e1][k >> 3], blo(bla_q, k));
                pj2[k] <= bla_q[LO + 6*k]; pj3[k] <= pj2[k];
                s3[k] <= n2[k];
                ln3[k] <= ln2[k]; pb3[k] <= pb2[k]; pw3[k] <= pw2[k]; py3[k] <= py2[k];
            end
        end else
            for (int k = 0; k < NT; k++) begin s1[k] <= n1[k]; s2[k] <= n2[k]; s3[k] <= n3[k]; end
        // ---- L4: decide ----
        if (adv) begin
            v4 <= v3; e4 <= e3; use4 <= b_use[e3];
            h4 <= r_h; g4 <= r_g;
            for (int k = 0; k < NT; k++) begin
                w4[k] <= r_w[k]; ln4[k] <= ln3[k]; pb4[k] <= pb3[k]; pw4[k] <= pw3[k]; py4[k] <= py3[k];
                pj4[k] <= pj3[k];
            end
            l4 <= S_LOOK; nl4 <= 4'd0;
        end else if (v4)
            case (l4)
            S_LOOK: begin
                logic [25:0] fl;
                logic        fj, fh;
                fl = '0; fj = 1'b0; fh = 1'b0;
                for (int k = NT - 1; k >= 0; k--) if (miss4[k]) begin fl = ln4[k]; fj = pj4[k]; fh = (k >= 8); end
                a_line <= fl; a_jp <= fj; a_h <= fh;
                if (miss4 != '0) l4 <= S_PREP;
            end
            S_PREP: begin
                logic [3:0] pr, fr, fo;
                logic [1:0] r, f;
                pr = 4'd0;
                for (int k = 0; k < NT; k++)
                    if (use4[k] && h4[k] && ln4[k][5:0] == a_line[5:0]) pr[w4[k]] = 1'b1;
                fr = ~busy[{a_line[5:0], 2'b00} +: 4] & ~pr;
                r = rr[a_line[5:0]];
                for (int k = 0; k < 4; k++) fo[k] = fr[2'(r + 2'(k))];
                f = fo[0] ? 2'd0 : fo[1] ? 2'd1 : fo[2] ? 2'd2 : 2'd3;
                a_w <= r + f;
                a_gs <= gen[{a_line[5:0], 2'b00} +: 4];
                for (int k = 0; k < NT; k++) a_eq[k] <= use4[k] && (ln4[k] == a_line);
                if (fo != 4'd0) l4 <= S_FIRE;
`ifdef VERILATOR
                if (pr == 4'hF) $display("TEXCACHE: a group reads all four ways of set %0d and misses another line", a_line[5:0]);
`endif
            end
            S_FIRE: if (fire) begin
                for (int k = 0; k < NT; k++) if (a_eq[k]) begin h4[k] <= 1'b1; w4[k] <= a_w; g4[k] <= a_g; end
                nl4 <= nl4 + 4'd1;
                l4 <= S_LOOK;
            end
            default: l4 <= S_LOOK;
            endcase
        // ---- an allocation ----
        if (fire) begin
            busy[{a_line[5:0], a_w}] <= 1'b1;
            gen[{a_line[5:0], a_w}] <= a_g;
            rr[a_line[5:0]] <= a_w + 2'd1;
            ft_line[ft_tail[FB-1:0]] <= a_line;
            ft_sb[ft_tail[FB-1:0]] <= {a_line[5:0], a_w, a_g, a_jp, b_bpp[e4][a_h]};
            ft_tail <= ft_tail + 1'b1;
            a_cnt <= a_cnt + 10'd1;
            st_misses <= st_misses + 32'd1;
`ifdef VERILATOR
            if (busy[{a_line[5:0], a_w}]) $display("TEXCACHE: way %0d of set %0d taken while busy", a_w, a_line[5:0]);
            for (int x = 0; x < 4; x++)
                if (tpeek[x][21] && tpeek[x][19:0] == a_line[25:6]) $display("TEXCACHE: line %h allocated while in way %0d", a_line, x);
`endif
        end
        if (rel_go) busy[vf_dout] <= 1'b0;
        // ---- into the queue ----
        q_wr <= push;
        if (push) begin
            q_din[Q_US +: NT] <= use4;
            q_din[Q_HV +: 2] <= b_hv[e4];
            q_din[Q_BP +: 4] <= {b_bpp[e4][1], b_bpp[e4][0]};
            q_din[Q_PY +: 2*PW] <= {b_pay[e4][1], b_pay[e4][0]};
            q_din[Q_AC +: 10] <= a_cnt + (fire ? 10'd1 : 10'd0);
            q_din[Q_NL +: 4] <= nl4 + (fire ? 4'd1 : 4'd0);
            for (int k = 0; k < NT; k++) begin
                logic [1:0] ww; logic gg;
                ww = (fire && a_eq[k]) ? a_w : w4[k];
                gg = (fire && a_eq[k]) ? a_g : g4[k];
                q_din[TW*k +: TW] <= {ln4[k][5:0], ww, gg, pw4[k], pb4[k], py4[k]};
            end
            b_head <= b_head + 1'b1;
        end
        // ---- invalidation, once nothing is in hand ----
        if (inval) inv_req <= 1'b1;
        if (inv_req && !inv_on && b_used == '0 && !v1 && !v2 && !v3 && !v4 && !q_wr && q_count == '0 && !h_v && !hb_v
            && h_nl == 4'd0 && ft_used == '0 && rel == 10'd0 && !vf_v && vf_count == '0) begin
            inv_on <= 1'b1; inv_k <= 7'd0;
        end
        if (inv_on) begin
            inv_k <= inv_k + 7'd1;
            if (inv_k == 7'd63) begin inv_on <= 1'b0; inv_req <= 1'b0; end
        end
        if (rst) begin
            b_head <= '0; b_look <= '0; b_tail <= '0; b_tail_q <= '0; acc_b <= 1'b0;
            v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0; l4 <= S_LOOK;
            busy <= '0; gen <= '0;
            for (int s = 0; s < 64; s++) rr[s] <= 2'd0;
            ft_tail <= '0; a_cnt <= 10'd0; q_wr <= 1'b0; q_room <= 1'b0; ft_room <= 1'b0;
            inv_req <= 1'b1; inv_on <= 1'b0;
            st_misses <= 32'd0;
        end
    end
    always_comb begin
        for (int x = 0; x < 4; x++) tw_we[x] = inv_on || (fire && a_w == 2'(x));
        tw_wa = inv_on ? inv_k[5:0] : a_line[5:0];
        tw_wd = inv_on ? '0 : {1'b1, a_g, a_line[25:6]};
    end

    // ------------------------------------------------------------------ the head: texels, in order
    // As tex_cache's, a clock longer: A's words are where tex_cache has them (d_v[3]) and wait a
    // clock for B's (d_v[4]).
    logic        d_v [1:4];
    logic [1:0]  d_tb [1:4][NT], d_by [1:4][NT];
    logic [1:0]  d_bpp [1:4][2];
    logic [PW-1:0] d_pay [1:4][2];
    logic [1:0]  d_hv [1:4];
    logic [31:0] aw [8];                    // A's words, a clock behind
    logic          of_wr, of_v, of_pop;
    logic [OW-1:0] of_din, of_dout;
    logic [4:0]    of_count;
    sync_fifo #(.W(OW), .DEPTH(16)) u_of (.clk, .rst, .wr(of_wr), .din(of_din), .pop(of_pop),
        .dout(of_dout), .dvalid(of_v), .count(of_count));
    assign out_valid = of_v;
    assign of_pop = of_v && out_ready;
    always_comb begin
        for (int k = 0; k < NT; k++) begin
            out_word[k] = of_dout[32*k +: 32];
            out_byte[k] = of_dout[O_BY + 2*k +: 2];
        end
        for (int h = 0; h < 2; h++) begin
            out_bpp[h] = of_dout[O_BP + 2*h +: 2];
            out_pay[h] = of_dout[O_PY + PW*h +: PW];
        end
        out_hv = of_dout[O_HV +: 2];
    end
    logic          hb_v;
    logic [QW-1:0] hb_d;
    wire  [9:0] h_ahead = c_cnt - h_d[Q_AC +: 10];
    wire        h_in = !h_ahead[9];
    wire  [5:0] o_used = 6'(of_count) + 6'(d_v[1]) + 6'(d_v[2]) + 6'(d_v[3]) + 6'(d_v[4]) + 6'(of_wr);
    wire        go = h_v && h_in && (o_used < 6'd15);
    assign q_pop = q_v && !hb_v;
    // the data banks' next addresses: A's taps are read in the first half of the clock, B's in
    // the second (the RAMs' address registers load as tex_cache's br_addr)
    always_comb begin
        for (int pp = 0; pp < 2; pp++)
            for (int bb = 0; bb < 4; bb++) begin
                ra_nx[pp][bb] = '0; ra_ld[pp][bb] = 1'b0; rb_nx[pp][bb] = '0; rb_ld[pp][bb] = 1'b0;
            end
        if (go)
            for (int k = 0; k < NT; k++) begin
                logic [TW-1:0] t;
                t = h_d[TW*k +: TW];
                if (h_d[Q_US + k]) begin
                    if (k < 8) begin ra_nx[(k >> 2) & 1][t[3:2]] = t[14:4]; ra_ld[(k >> 2) & 1][t[3:2]] = 1'b1; end
                    else begin rb_nx[(k >> 2) & 1][t[3:2]] = t[14:4]; rb_ld[(k >> 2) & 1][t[3:2]] = 1'b1; end
                end
            end
    end
    always_ff @(posedge clk) begin
        if (!h_v || go) begin
            if (hb_v) begin h_d <= hb_d; hb_v <= 1'b0; h_v <= 1'b1; end
            else if (q_pop) begin h_d <= q_dout; h_v <= 1'b1; end
            else h_v <= 1'b0;
        end else if (q_pop) begin hb_d <= q_dout; hb_v <= 1'b1; end
        d_v[1] <= go;
        h_nl <= go ? h_d[Q_NL +: 4] : 4'd0;
        if (go) begin
            for (int k = 0; k < NT; k++) begin
                logic [TW-1:0] t;
                t = h_d[TW*k +: TW];
                d_tb[1][k] <= t[3:2];
                d_by[1][k] <= t[1:0];
            end
            for (int h = 0; h < 2; h++) begin
                d_bpp[1][h] <= h_d[Q_BP + 2*h +: 2];
                d_pay[1][h] <= h_d[Q_PY + PW*h +: PW];
            end
            d_hv[1] <= h_d[Q_HV +: 2];
            st_pairs <= st_pairs + 32'd1;
        end
        rel <= rel + 10'(h_nl) - (rel_go ? 10'd1 : 10'd0);
        for (int x = 2; x <= 4; x++) begin
            d_v[x] <= d_v[x-1]; d_tb[x] <= d_tb[x-1]; d_by[x] <= d_by[x-1]; d_bpp[x] <= d_bpp[x-1];
            d_pay[x] <= d_pay[x-1]; d_hv[x] <= d_hv[x-1];
        end
        for (int k = 0; k < 8; k++) aw[k] <= qa[k >> 2][d_tb[3][k]];
        of_wr <= d_v[4];
        for (int k = 0; k < 8; k++) begin
            of_din[32*k +: 32]       <= aw[k];
            of_din[32*(k + 8) +: 32] <= qb[k >> 2][d_tb[4][k + 8]];
        end
        for (int k = 0; k < NT; k++) of_din[O_BY + 2*k +: 2] <= d_by[4][k];
        for (int h = 0; h < 2; h++) begin
            of_din[O_BP + 2*h +: 2] <= d_bpp[4][h];
            of_din[O_PY + PW*h +: PW] <= d_pay[4][h];
        end
        of_din[O_HV +: 2] <= d_hv[4];
        if (rst) begin
            h_v <= 1'b0; hb_v <= 1'b0; h_nl <= 4'd0;
            for (int x = 1; x <= 4; x++) d_v[x] <= 1'b0;
            of_wr <= 1'b0;
            rel <= 10'd0; st_pairs <= 32'd0;
        end
    end

    assign idle = !inv_req && b_used == '0 && !v1 && !v2 && !v3 && !v4 && !q_wr && q_count == '0 && !h_v && !hb_v
                  && !d_v[1] && !d_v[2] && !d_v[3] && !d_v[4] && !of_wr && !of_v && ft_used == '0 && !m_rd && !acc_b;

    // ------------------------------------------------------------------ fills (tex_cache's)
    logic [63:0] fb [8];
    logic [2:0]  rx_k;
    logic        wr_act;
    logic [2:0]  wr_k;
    logic [25:0] fq;
    logic [FB:0] fq_a;
    logic        fq_ok;
    logic [11:0] fw_sb;
    logic        c_v;
    always_ff @(posedge clk) begin
        bw_en <= 1'b0;
        c_v <= 1'b0;
        fq <= ft_line[ft_issue[FB-1:0]]; fq_a <= ft_issue; fq_ok <= (ft_issue != ft_tail);
        fw_sb <= ft_sb[ft_head[FB-1:0]];
        if (m_rd && !m_busy) begin m_rd <= 1'b0; ft_issue <= ft_issue + 1'b1; end
        else if (!m_rd && fq_ok && fq_a == ft_issue && (ft_issue - ft_head) < (FB+1)'(NO)) begin
            m_rd <= 1'b1; m_addr <= {fq, 3'd0}; m_bcnt <= 8'd8;
        end
        if (wr_act) begin
            if (wr_k < 3'd4) begin
                for (int bk = 0; bk < 4; bk++) begin
                    logic [31:0] wv;
                    for (int y = 0; y < 4; y++) begin
                        logic [5:0] o;
                        case (fw_sb[1:0])
                            2'd0:    o = {wr_k[1], bk[1], wr_k[0], bk[0], 2'(y)};
                            2'd1:    o = {wr_k[1], bk[1], wr_k[0], y[1], bk[0], y[0]};
                            2'd2:    o = {wr_k[1], wr_k[0], bk[1], y[1], y[0], bk[0]};
                            default: o = {wr_k[1], wr_k[0], bk[1] ^ fw_sb[2], bk[0], 2'(y)};
                        endcase
                        wv[8*y +: 8] = fb[o[5:3]][8*o[2:0] +: 8];
                    end
                    bw_data[bk] <= wv;
                end
                bw_en <= 1'b1; bw_addr <= {fw_sb[11:3], wr_k[1:0]};
                wr_k <= wr_k + 3'd1;
            end else begin
                c_v <= 1'b1;
                c_cnt <= c_cnt + 10'd1;
                wr_act <= 1'b0;
                ft_head <= ft_head + 1'b1;
            end
        end
        if (m_dout_ready) begin
            fb[rx_k] <= m_dout;
            rx_k <= rx_k + 3'd1;
            if (rx_k == 3'd7) begin wr_act <= 1'b1; wr_k <= 3'd0; end
        end
        if (rst) begin
            m_rd <= 1'b0; ft_issue <= '0; ft_head <= '0; rx_k <= 3'd0; wr_act <= 1'b0; c_cnt <= 10'd0;
        end
    end
endmodule


// tex_ram_dp - A RAM of the texture cache read twice in each core clock, at twice the core clock
// (2026-11-17; doc/BUDGET.md, "Sprite trimming, and two textures a clock by double pumping",
// whose probes found this form: rtl/probe/dp_cache_probe.sv).
//
// Pass A gives what "q0 <= mem[a]; q <= q0" gives a caller whose address register a is loaded at
// a core edge T: the word in q_a from T + 20 ns. Pass B reads its own address in the other half
// of the clock; its word is in q_b a core clock after A's would be. The core's edges are every
// other edge of clk_2x; the others are the middle ones:
//
//     T       a_c, b_c loaded (core clock: the caller's next addresses, a copy per slice)
//     T + 5   middle: the RAM's address register takes a_c (A's read); b_s takes b_c
//     T + 10  the RAM's output register: A's word; its address register takes b_s (B's read)
//     T + 15  middle: qa_s takes A's word; the output register: B's word
//     T + 20  q_a takes qa_s (core clock); qh takes B's word
//     T + 25  middle: qb_s takes qh
//     T + 30  q_b takes qb_s (core clock)
//
// What crosses between the clocks is used only as a middle edge takes it: the core's registers
// (a_c, b_c) 5 ns after they changed and 5 ns before they change again (b_s takes b_c at every
// edge, but only what a middle edge took is read), and the registers the core takes (qa_s,
// qb_s) change only there. At the core's edges the timing analysis still checks a hold of each
// of those paths (it does not know that nothing is used there); the fitter meets it with delay.
//
// The phase comes from the cache (m0: 1 while the coming edge of clk_2x is a middle one) through
// two registers that each invert it, one for the RAM and two for each slice (one for the
// address, one for the words): a signal that turns over at every edge means the same again
// after two edges, and inverted, after one.
//
// Cut into slices of SW bits (one M10K each), every slice with its own copies of the address
// registers and of the phase, so that no register drives more than one block (the probes: one
// register into the eight blocks of a 2048 x 32 RAM kept the 200 MHz half at 214 MHz; sliced,
// 258 MHz alone). Writes come at the core clock (the write port's own clock); a read in the middle
// of a clock sees every write of the edge before it, as the caller's read at the core edge does.
module tex_ram_dp #(
    parameter int D = 2048,                 // words
    parameter int W = 32,                   // bits a word
    parameter int SW = 4,                   // bits a slice
    parameter int AW = $clog2(D)            // (not to be overridden)
) (
    input  logic          clk,
    input  logic          clk_2x,
    input  logic          m0,               // clk_2x: 1 while its coming edge is a middle one
    input  logic          we,               // write (core clock)
    input  logic [AW-1:0] wa,
    input  logic [W-1:0]  wd,
    input  logic          a_load,           // pass A: the caller's address register's load and next value
    input  logic [AW-1:0] a_next,
    output logic [W-1:0]  q_a,
    input  logic          b_load,           // pass B
    input  logic [AW-1:0] b_next,
    output logic [W-1:0]  q_b
);
    localparam int NS = (W + SW - 1) / SW;
    logic [NS*SW-1:0] wdx, qa_x, qb_x;
    assign wdx = (NS*SW)'(wd);
    always_ff @(posedge clk) begin
        q_a <= W'(qa_x);
        q_b <= W'(qb_x);
    end
    (* dont_merge *) logic mr = 1'b0;
    always_ff @(posedge clk_2x) mr <= ~m0;  // as m0 (a signal that turns over at every edge, an edge late and inverted)
    genvar sl;
    generate for (sl = 0; sl < NS; sl++) begin : g_sl
        (* ramstyle = "M10K, no_rw_check" *) logic [SW-1:0] mem [D];
        initial for (int i = 0; i < D; i++) mem[i] = '0;
        always_ff @(posedge clk) if (we) mem[wa] <= wdx[SW*sl +: SW];
        (* dont_merge *) logic [AW-1:0] a_c, b_c;
        always_ff @(posedge clk) begin
            if (a_load) a_c <= a_next;
            if (b_load) b_c <= b_next;
        end
        (* dont_merge *) logic [AW-1:0] b_s;
        (* dont_merge *) logic ma = 1'b0, mq = 1'b0;
        logic [AW-1:0] ra;
        logic [SW-1:0] q, qa_s, qh, qb_s;
        always_ff @(posedge clk_2x) begin
            ma <= ~mr;                      // 1 while the coming edge is a middle one: the address's copy
            mq <= ~mr;                      // and the words' copy
            b_s <= b_c;                     // at every edge; only what a middle edge takes is read
            qh  <= q;                       // at every edge; only what the core's edge takes goes on
            ra  <= ma ? a_c : b_s;          // a middle edge: A's address; the core's: B's
            if (mq) begin                   // a middle edge: A's word, and B's word on
                qa_s <= q;
                qb_s <= qh;
            end
            q <= mem[ra];
        end
        assign qa_x[SW*sl +: SW] = qa_s;
        assign qb_x[SW*sl +: SW] = qb_s;
    end endgenerate
endmodule
