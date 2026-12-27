// SPDX-License-Identifier: GPL-3.0-or-later
//
// The ARM's side of a Pinedra core: the control block, the command ring and the input ring in DDR3
// (docs/HOST_PORT.md; the interface: docs/INTERFACE.md). It knows nothing of
// the board but a stream of writes (hw_*), a read port (hr_*) and the status words' inputs.
//
//   poll      a burst of 0x20-0x6F every POLL clocks, whatever else goes on: ring, epoch and tail,
//             the OSD lines hidden, the options held
//   ring      read ahead in bursts of up to 16 beats; commands run in order, one after the other
//   writes    single 64-bit words, one request at a time in the order they are made, so a fence is
//             in memory after everything before it, and a status word is one moment's values
//   resets    brd_rst goes up only when no read is outstanding, as hornet_ddr3's drain drops reads. A new
//             epoch resets the board and starts a session. `restart` (the OSD's or the HPS's reset)
//             ends the session: the epoch in memory then is not acted on, only a later one
//
// Every address is taken as 0x3000_0000 + its low 28 bits: no command reaches Linux's memory.

module arm_host #(
    parameter logic [31:0] CTRL     = 32'h3100_0000,
    parameter logic [31:0] TAG      = 32'h544E_4850,        // "PHNT"
    parameter logic [15:0] LEVEL    = 16'd1,                // this core's interface
    parameter logic [15:0] SHARED   = 16'd17,               // Pinedra's, its shared parts
    parameter logic [47:0] RELEASE  = 48'h0000_0001_0000,   // major, minor, patch
    parameter int          POLL     = 1024,                 // clocks
    parameter int          RST_CLKS = 64                    // brd_rst's length at least
) (
    input  logic        clk,
    input  logic        rst,            // power-up only
    input  logic        restart,        // level
    output logic        brd_rst,
    input  logic        brd_idle,       // hornet_ddr3 has nothing outstanding

    // DDR3: a wide Avalon master of hornet_ddr3
    output logic        m_read,
    output logic        m_write,
    output logic [31:0] m_addr,
    output logic [10:0] m_burst,        // words, even
    output logic [3:0]  m_be,
    output logic [3:0]  m_be_hi,
    output logic [31:0] m_wdata,
    output logic [31:0] m_wdata_hi,
    input  logic        m_waitn,
    input  logic        m_rvalid,
    input  logic [31:0] m_rdata,
    input  logic [31:0] m_rdata_hi,

    // the board: writes in order, and reads of target 0
    output logic        hw_valid,
    input  logic        hw_ready,
    output logic [2:0]  hw_sel,
    output logic [21:0] hw_addr,        // word address in the target
    output logic [3:0]  hw_be,          // hw_be[3] = bits 31:24
    output logic [31:0] hw_wdata,
    output logic        hr_valid,
    input  logic        hr_ready,
    output logic [13:0] hr_addr,
    input  logic        hr_rvalid,
    input  logic [31:0] hr_rdata,

    // status
    input  logic [31:0] st_comm,
    input  logic [15:0] st_dsp_wr,
    input  logic [15:0] st_swaps,
    input  logic        vblank,
    input  logic [31:0] fb_shown,

    // hps_io
    input  logic [10:0] ps2_key,
    input  logic [24:0] ps2_mouse,
    input  logic [15:0] ps2_mouse_ext,
    input  logic [31:0] joy0, joy1,
    input  logic [15:0] joy0_l, joy0_r,
    input  logic [63:0] status,
    output logic [15:0] osd_hide,       // status_menumask
    output logic        opt_set,        // status_set, with opt_new as status_in[15:0]
    output logic [15:0] opt_new
);

function automatic logic [31:0] win(input logic [31:0] a);
    return {4'h3, a[27:3], 3'b000};
endfunction

typedef enum logic [3:0] { M_STOP, M_BRD, M_BRD2, M_POLL, M_POLLW, M_INIT, M_SESS, M_SESS2, M_RUN } m_t;
typedef enum logic [3:0] { C_OFF, C_HDR, C_PAR, C_EXEC, C_COPY, C_RD, C_RDW, C_RDP, C_H18, C_H38, C_BAD } c_t;
typedef enum logic [1:0] { K_POLL, K_RING, K_DATA } k_t;
m_t  m;
c_t  c;
wire run_m = m == M_RUN;
logic [15:0] comm_n;                    // COMM writes taken by the board
logic [31:0] hr_rdata_q;
logic        rf_make;                   // a ring burst is made up, of rf_mn beats
logic [4:0]  rf_mn;

// ------------------------------------------------------------------------------------------
// requests: one on the port at a time
// ------------------------------------------------------------------------------------------

// a word to write: the control FSM's and the commands'
logic        pw_v;
logic [31:0] pw_a;
logic [63:0] pw_d;
logic [7:0]  pw_be;
// the input ring's
logic        br_we;
logic [28:0] br_addr;
logic [63:0] br_din;
// the status words
wire  [63:0] s0_now = {comm_n, st_dsp_wr, st_comm};
wire  [63:0] s8_now = {48'd0, st_swaps};
logic [63:0] s0_put;
logic [15:0] s8_put;
logic        s0_f, s8_f;                // to be written whatever they hold
wire         s0_pend = s0_f || s0_now != s0_put;
wire         s8_pend = s8_f || st_swaps != s8_put;
// reads
logic        pl_v;                      // the poll
logic        rf_v;                      // the ring's
logic [31:0] rf_a;
logic [4:0]  rf_n;                      // beats
logic        rf_lo, rf_hi;              // the first beat's low word, the last one's high word are not the ring's
logic [31:0] cf_a;                      // COPY's data: the next beat, the beats left
logic [31:0] cf_left;
wire  [4:0]  cf_n = cf_left > 32'd16 ? 5'd16 : cf_left[4:0];

typedef struct packed { k_t k; logic [4:0] n; logic lo; logic hi; } tag_t;
tag_t        tq [4];
logic [1:0]  tq_w, tq_r;
logic [2:0]  tq_n;
tag_t        th;
assign       th = tq[tq_r];
logic [4:0]  rx_k;
wire         rx_last = m_rvalid && rx_k == th.n - 5'd1;

logic [5:0]  ring_u, data_u;            // beats of the FIFOs spoken for
wire         free   = !(m_read || m_write) || m_waitn;
wire         tag_ok = tq_n != 3'd4;
wire         go_pl  = free && tag_ok && pl_v;       // first, so that no traffic of its own holds it up
wire         w_ok   = free && !go_pl;
wire         go_br  = w_ok && br_we;
wire         go_s0  = w_ok && !br_we && s0_pend;
wire         go_s8  = w_ok && !br_we && !s0_pend && s8_pend;
wire         go_pw  = w_ok && !br_we && !s0_pend && !s8_pend && pw_v;
wire         no_w   = !br_we && !s0_pend && !s8_pend && !pw_v;
wire         go_cf  = free && no_w && tag_ok && !pl_v && run_m && cf_left != 0 && data_u <= 6'd16;
wire         go_rf  = free && no_w && tag_ok && !pl_v && !go_cf && run_m && rf_v;
wire         go_rd  = go_pl || go_cf || go_rf;

always_ff @(posedge clk) begin
    if (free) begin m_read <= 1'b0; m_write <= 1'b0; end
    if (go_br || go_s0 || go_s8 || go_pw) begin
        m_write <= 1'b1; m_burst <= 11'd2;
        m_addr <= win(go_br ? {br_addr, 3'b000} : go_s0 ? CTRL + 32'h8000 : go_s8 ? CTRL + 32'h8008 : pw_a);
        {m_wdata_hi, m_wdata} <= go_br ? br_din : go_s0 ? s0_now : go_s8 ? s8_now : pw_d;
        {m_be_hi, m_be} <= go_pw ? pw_be : 8'hFF;
    end
    if (go_rd) begin
        m_read <= 1'b1; {m_be_hi, m_be} <= 8'hFF;
        m_addr  <= win(go_pl ? CTRL + 32'h20 : go_cf ? cf_a : rf_a);
        m_burst <= go_pl ? 11'd20 : go_cf ? {5'd0, cf_n, 1'b0} : {5'd0, rf_n, 1'b0};
        tq[tq_w].k  <= go_pl ? K_POLL : go_cf ? K_DATA : K_RING;
        tq[tq_w].n  <= go_pl ? 5'd10 : go_cf ? cf_n : rf_n;
        tq[tq_w].lo <= !go_pl && !go_cf && rf_lo;
        tq[tq_w].hi <= !go_pl && !go_cf && rf_hi;
        tq_w <= tq_w + 2'd1;
    end
    if (go_s0) begin s0_put <= s0_now; s0_f <= 1'b0; end
    if (go_s8) begin s8_put <= st_swaps; s8_f <= 1'b0; end
    if (m == M_SESS || m == M_BRD) begin s0_f <= 1'b1; s8_f <= 1'b1; end
    if (m_rvalid) rx_k <= rx_last ? 5'd0 : rx_k + 5'd1;
    if (rx_last) tq_r <= tq_r + 2'd1;
    tq_n <= tq_n + 3'(go_rd) - 3'(rx_last);
    if (rst) begin
        m_read <= 1'b0; m_write <= 1'b0; tq_w <= '0; tq_r <= '0; tq_n <= '0; rx_k <= '0;
        s0_f <= 1'b0; s8_f <= 1'b0; s0_put <= '0; s8_put <= '0;
    end
end

// ------------------------------------------------------------------------------------------
// read data
// ------------------------------------------------------------------------------------------

// the poll's words
logic [31:0] p_base;
logic [19:0] p_mask, p_tail;
logic [11:0] p_epoch;
logic [15:0] p_hide;
logic [31:0] p_hold;
logic        pl_done;
always_ff @(posedge clk) begin
    pl_done <= rx_last && th.k == K_POLL;
    if (m_rvalid && th.k == K_POLL) case (rx_k)
        5'd0: begin p_base <= m_rdata; p_mask <= 20'(m_rdata_hi - 32'd1); end       // 0x20
        5'd2: {p_epoch, p_tail} <= m_rdata;                                         // 0x30
        5'd8: p_hide <= (m_rdata_hi == 32'h4544_4948) ? m_rdata[15:0] : 16'd0;      // 0x60 "HIDE"
        5'd9: p_hold <= (m_rdata_hi == 32'h444C_4F48) ? m_rdata : 32'd0;            // 0x68 "HOLD"
        default: ;
    endcase
end

wire         flush = rst || m == M_BRD;
logic        rq_v, rq_pop, dq_v, dq_pop;
logic [65:0] rq;
logic [63:0] dq;
arm_host_fifo #(.W(66)) u_ring (.clk, .rst(flush),
    .wr(m_rvalid && th.k == K_RING), .din({th.hi && rx_last, th.lo && rx_k == 5'd0, m_rdata_hi, m_rdata}),
    .pop(rq_pop), .dout(rq), .dvalid(rq_v));
arm_host_fifo #(.W(64)) u_data (.clk, .rst(flush),
    .wr(m_rvalid && th.k == K_DATA), .din({m_rdata_hi, m_rdata}),
    .pop(dq_pop), .dout(dq), .dvalid(dq_v));
always_ff @(posedge clk) begin
    ring_u <= ring_u + ((rf_make) ? {1'b0, rf_mn} : 6'd0) - 6'(rq_pop);
    data_u <= data_u + (go_cf ? {1'b0, cf_n} : 6'd0) - 6'(dq_pop);
    if (flush) begin ring_u <= '0; data_u <= '0; end
end

// the ring's words, one a clock
logic        rh;                        // the low word is gone
logic        w_take;
wire         rhi    = rh || rq[64];
wire  [31:0] w      = rhi ? rq[63:32] : rq[31:0];
assign       rq_pop = w_take && (rhi || rq[65]);
always_ff @(posedge clk) begin
    if (w_take) rh <= !rq_pop;
    if (flush) rh <= 1'b0;
end

// the ring's read-ahead: up to 32 words to the tail or the ring's end, whole beats
logic [31:0] base;
logic [19:0] mask, tail, head, rp;      // word indices: executed up to head, asked for up to rp
wire  [19:0] rp_avail = (tail - rp) & mask;
wire  [20:0] rp_end   = {1'b0, mask} + 21'd1 - {1'b0, rp};
wire  [5:0]  rp_room  = 6'd32 - {5'd0, rp[0]};
logic [5:0]  rp_n;
always_comb begin
    rp_n = rp_room;
    if (rp_avail < 20'(rp_n)) rp_n = rp_avail[5:0];
    if (rp_end < 21'(rp_n)) rp_n = rp_end[5:0];
end
assign       rf_make = run_m && !rf_v && rp_avail != 0 && ring_u <= 6'd16;
assign       rf_mn   = 5'((6'(rp[0]) + rp_n + 6'd1) >> 1);
always_ff @(posedge clk) begin
    if (go_rf) rf_v <= 1'b0;
    if (rf_make) begin
        rf_v <= 1'b1; rf_n <= rf_mn; rf_a <= base + {10'd0, rp[19:1], 3'b000};
        rf_lo <= rp[0]; rf_hi <= rp[0] ^ rp_n[0];
        rp <= (rp + 20'(rp_n)) & mask;
    end
    if (m == M_SESS) rp <= 20'd0;
    if (rst || !run_m) rf_v <= 1'b0;
end

// ------------------------------------------------------------------------------------------
// sessions
// ------------------------------------------------------------------------------------------

logic        to_init;                   // after the board's reset: the core's words, no session
logic        cold;                      // the core was just loaded: the ARM's OSD words are an earlier core's
logic        session;
logic [11:0] epoch;
logic [15:0] tmr;
logic [3:0]  ik;
logic        c_push;                    // the commands' word goes into pw this clock
logic [31:0] c_pa;
logic [63:0] c_pd;
logic [7:0]  c_pbe;
logic [31:0] packets;
logic        bad;

always_ff @(posedge clk) begin
    if (go_pl) pl_v <= 1'b0;
    if (go_pw) pw_v <= 1'b0;
    tmr <= tmr + 16'd1;
    if (c_push) begin pw_v <= 1'b1; pw_a <= c_pa; pw_d <= c_pd; pw_be <= c_pbe; end
    case (m)
    M_STOP: if (tq_n == 3'd0 && !pl_v) begin brd_rst <= 1'b1; tmr <= 16'd0; m <= M_BRD; end
    M_BRD: if (tmr >= 16'(RST_CLKS) && brd_idle && !restart) begin brd_rst <= 1'b0; tmr <= 16'd0; m <= M_BRD2; end
    M_BRD2: if (tmr == 16'd15) m <= M_POLL;
    // the poll after the board's reset: the ring's place is read after the epoch was seen
    M_POLL: begin pl_v <= 1'b1; m <= M_POLLW; end
    M_POLLW: if (pl_done) begin
        epoch <= p_epoch; ik <= cold ? 4'd0 : 4'd2;
        m <= to_init ? M_INIT : M_SESS;
    end
    M_INIT: if (!pw_v) begin
        pw_v <= 1'b1; pw_be <= 8'hFF; ik <= ik + 4'd1;
        case (ik)
        4'd0: begin pw_a <= CTRL + 32'h60; pw_d <= 64'd0; end
        4'd1: begin pw_a <= CTRL + 32'h68; pw_d <= 64'd0; end
        4'd2: begin pw_a <= CTRL + 32'h18; pw_d <= 64'd0; end
        4'd3: begin pw_a <= CTRL + 32'h38; pw_d <= {32'hFFFF_FFFF, 32'd0}; end      // no epoch taken
        4'd4: begin pw_a <= CTRL + 32'h58; pw_d <= {16'd0, RELEASE}; end
        4'd5: begin pw_a <= CTRL + 32'hC0; pw_d <= {TAG, LEVEL, SHARED}; end
        default: begin pw_a <= CTRL + 32'h10; pw_d <= {16'd0, LEVEL, TAG}; tmr <= 16'd0; cold <= 1'b0; m <= M_RUN; end
        endcase
    end
    M_SESS: begin                       // the status words are written before the epoch is acknowledged
        base <= p_base; mask <= p_mask; tail <= p_tail & p_mask;
        m <= M_SESS2;
    end
    M_SESS2: if (!s0_f && !s8_f && !pw_v) begin session <= 1'b1; tmr <= 16'd0; m <= M_RUN; end
    default: begin
        if (tmr >= 16'(POLL - 1) && !pl_v) begin tmr <= 16'd0; pl_v <= 1'b1; end
        if (pl_done) begin
            osd_hide <= p_hide;
            if (p_epoch != epoch) begin to_init <= 1'b0; session <= 1'b0; m <= M_STOP; end
            else if (session) tail <= p_tail & mask;
        end
    end
    endcase
    if (restart && !((m == M_STOP || m == M_BRD) && to_init)) begin
        to_init <= 1'b1; session <= 1'b0; m <= M_STOP;
    end
    if (rst) begin
        m <= M_BRD; to_init <= 1'b1; cold <= 1'b1; session <= 1'b0; brd_rst <= 1'b1; tmr <= 16'd0;
        pl_v <= 1'b0; pw_v <= 1'b0; osd_hide <= 16'd0; epoch <= 12'd0;
    end
end

// ------------------------------------------------------------------------------------------
// commands
// ------------------------------------------------------------------------------------------

localparam logic [7:0] OP_NOP = 8'h00, OP_FENCE = 8'h05, OP_COPY = 8'h80, OP_WRITE = 8'h81, OP_READ = 8'h82;
logic [7:0]  op, a;
logic [1:0]  pi, pn;                    // the parameter next in, the last one
logic [31:0] p1, p2, p3;
logic [31:0] left;                      // COPY, READ: words left
logic [21:0] off;                       // ... the next word in the target
logic        half;                      // ... the high word of the beat is next
logic [31:0] rd_lo;
logic [31:0] rd_a;
logic [19:0] hd_put;                    // the head as written last
logic        hd_due;

wire  hw_free = !hw_valid || hw_ready;
wire  copy_go = c == C_COPY && dq_v && hw_free;
assign dq_pop = copy_go && (half || left == 32'd1);
assign w_take = rq_v && ((c == C_HDR && !hd_due && (head != tail)) || c == C_PAR);

always_comb begin
    c_push = 1'b0; c_pa = CTRL + 32'h18; c_pd = {30'd0, bad, 1'b0, packets}; c_pbe = 8'hFF;
    if (run_m && !pw_v) case (c)
        C_EXEC: if (op == OP_FENCE && !hw_valid) begin
            c_push = 1'b1; c_pa = p1; c_pd = {p2, p2}; c_pbe = p1[2] ? 8'hF0 : 8'h0F;
        end
        C_RDP: begin
            c_push = 1'b1; c_pa = rd_a; c_pd = half ? {hr_rdata_q, rd_lo} : {32'd0, hr_rdata_q};
            c_pbe = half ? 8'hFF : 8'h0F;
        end
        C_H18: c_push = 1'b1;
        C_H38: begin c_push = 1'b1; c_pa = CTRL + 32'h38; c_pd = {20'd0, epoch, 12'd0, head}; end
        default: ;
    endcase
end

always_ff @(posedge clk) begin
    if (hw_ready) hw_valid <= 1'b0;
    if (hr_ready) hr_valid <= 1'b0;
    if (go_cf) begin cf_a <= cf_a + {24'd0, cf_n, 3'b000}; cf_left <= cf_left - 32'(cf_n); end
    if (w_take) head <= (head + 20'd1) & mask;
    if (hw_valid && hw_ready && hw_sel == 3'd1) comm_n <= comm_n + 16'd1;
    case (c)
    C_OFF: ;
    C_HDR: begin
        pi <= 2'd1;
        if (hd_due || (head == tail && head != hd_put)) c <= C_H18;
        else if (w_take) begin
            op <= w[31:24]; a <= w[23:16];
            case (w[31:24])
            OP_NOP:             packets <= packets + 32'd1;
            OP_FENCE, OP_WRITE: begin pn <= 2'd2; c <= C_PAR; end
            OP_COPY, OP_READ:   begin pn <= 2'd3; c <= C_PAR; end
            default:            begin bad <= 1'b1; c <= C_H18; end
            endcase
        end
    end
    C_PAR: if (w_take) begin
        case (pi)
        2'd1:    p1 <= w;
        2'd2:    p2 <= w;
        default: p3 <= w;
        endcase
        pi <= pi + 2'd1;
        if (pi == pn) c <= C_EXEC;
    end
    C_EXEC: begin
        half <= 1'b0; left <= p3; off <= p1[23:2]; rd_a <= p2;
        case (op)
        OP_FENCE: if (c_push) begin packets <= packets + 32'd1; hd_due <= 1'b1; c <= C_HDR; end
        OP_WRITE:
            if (a[7:4] > 4'd5) begin bad <= 1'b1; c <= C_H18; end
            else if (hw_free) begin
                hw_valid <= 1'b1; hw_sel <= a[6:4]; hw_addr <= p1[23:2]; hw_be <= a[3:0]; hw_wdata <= p2;
                packets <= packets + 32'd1; c <= C_HDR;
            end
        OP_COPY:
            if (a > 8'd5) begin bad <= 1'b1; c <= C_H18; end
            else if (p3 == 0) begin packets <= packets + 32'd1; c <= C_HDR; end
            else begin cf_a <= p2; cf_left <= {1'b0, p3[31:1]} + 32'(p3[0]); c <= C_COPY; end
        default:                        // READ, once the writes before it are taken
            if (a != 8'd0) begin bad <= 1'b1; c <= C_H18; end
            else if (p3 == 0) begin packets <= packets + 32'd1; c <= C_HDR; end
            else if (!hw_valid) c <= C_RD;
        endcase
    end
    C_COPY: if (copy_go) begin
        hw_valid <= 1'b1; hw_sel <= a[2:0]; hw_addr <= off; hw_be <= 4'hF; hw_wdata <= half ? dq[63:32] : dq[31:0];
        half <= !half; off <= off + 22'd1; left <= left - 32'd1;
        if (left == 32'd1) begin packets <= packets + 32'd1; c <= C_HDR; end
    end
    C_RD: begin hr_valid <= 1'b1; hr_addr <= off[13:0]; c <= C_RDW; end
    C_RDW: if (hr_rvalid) begin
        hr_rdata_q <= hr_rdata; off <= off + 22'd1; left <= left - 32'd1;
        if (half || left == 32'd1) c <= C_RDP;
        else begin rd_lo <= hr_rdata; half <= 1'b1; c <= C_RD; end
    end
    C_RDP: if (c_push) begin
        half <= 1'b0; rd_a <= rd_a + 32'd8;
        if (left == 0) begin packets <= packets + 32'd1; c <= C_HDR; end else c <= C_RD;
    end
    C_H18: if (c_push) c <= C_H38;
    C_H38: if (c_push) begin hd_put <= head; hd_due <= 1'b0; c <= bad ? C_BAD : C_HDR; end
    default: ;                          // C_BAD: nothing more until the next epoch
    endcase
    if (m == M_SESS) begin
        head <= 20'd0; packets <= 32'd0; bad <= 1'b0; hd_due <= 1'b0;
        c <= C_H18;                     // the acknowledgement, once M_RUN lets it go
    end
    if (m == M_STOP || m == M_BRD) begin c <= C_OFF; hw_valid <= 1'b0; hr_valid <= 1'b0; cf_left <= 32'd0; comm_n <= 16'd0; end
    if (rst) begin
        c <= C_OFF; hw_valid <= 1'b0; hr_valid <= 1'b0; cf_left <= 32'd0; comm_n <= 16'd0;
        head <= 20'd0; hd_put <= 20'd0; hd_due <= 1'b0; packets <= 32'd0; bad <= 1'b0;
    end
end

// ------------------------------------------------------------------------------------------
// the input ring, the display word, the OSD's options
// ------------------------------------------------------------------------------------------

logic [15:0] vbl_n;
logic        vb_q;
logic [3:0]  disp_d;                    // the count's change, then the display word
logic        disp_on;                   // a display word has been written
logic [31:0] fb_put;                    // its buffer: another one in front is a new word with the same count
wire         disp_new = disp_d[3] || (disp_on && disp_d == 4'd0 && fb_shown != fb_put && !brd_rst);
logic [31:0] j1;
logic [36:0] pad_ev;
always_ff @(posedge clk) begin
    vb_q <= vblank;
    disp_d <= {disp_d[2:0], vblank && !vb_q && !brd_rst};
    if (disp_d[2]) vbl_n <= vbl_n + 16'd1;
    if (disp_new) begin fb_put <= fb_shown; disp_on <= 1'b1; end
    j1 <= joy1;
    if (j1 != pad_ev[31:0]) pad_ev <= {!pad_ev[36], 4'd5, j1};
    if (rst) begin vbl_n <= 16'd0; disp_d <= 4'd0; disp_on <= 1'b0; pad_ev <= {1'b0, 4'd5, 32'd0}; end
end
input_bridge #(.CTRL(CTRL)) u_input (
    .clk, .rst(rst), .ps2_key, .ps2_mouse, .ps2_mouse_ext, .joy(joy0), .joy_l(joy0_l), .joy_r(joy0_r), .pad_ev,
    .disp_new, .disp_word({fb_shown, 3'b000, vbl_n}), .status, .dbg_word(192'd0),
    .fld_new(1'b0), .fld_word(42'd0),
    .m_we(br_we), .m_addr(br_addr), .m_din(br_din), .m_busy(!go_br), .port_rd(1'b0)
);

// an option held at another value is asked for once every 4,095 clocks until the option word has it
logic [31:0] p_hold_q;
wire  [15:0] hold_m = p_hold_q[31:16], hold_v = p_hold_q[15:0];
logic [11:0] opt_gap;
always_ff @(posedge clk) begin
    if (run_m && pl_done) p_hold_q <= p_hold;
    opt_set <= 1'b0;
    if (opt_gap != 12'd0) opt_gap <= opt_gap - 12'd1;
    else if (|((status[15:0] ^ hold_v) & hold_m)) begin
        opt_set <= 1'b1; opt_gap <= 12'hFFF;
        opt_new <= (status[15:0] & ~hold_m) | (hold_v & hold_m);
    end
    if (rst) begin opt_set <= 1'b0; opt_gap <= 12'd0; p_hold_q <= 32'd0; end
end

endmodule

// 32 entries in MLAB and an output register: dout is valid while dvalid, and goes with pop. (Quartus 17
// makes registers of Pinedra's sync_fifo at this size, "unsupported read-during-write behavior".)
module arm_host_fifo #(parameter int W = 64) (
    input  logic         clk, rst,
    input  logic         wr,
    input  logic [W-1:0] din,
    input  logic         pop,
    output logic [W-1:0] dout,
    output logic         dvalid
);
logic [4:0]   wp, rp;
logic [5:0]   n;                        // entries in the memory
logic [W-1:0] q;
wire          rd = n != 6'd0 && (!dvalid || pop);
sharc2_lutram #(.AW(5), .DW(W)) u_mem (.clk, .we(wr), .wa(wp), .wd(din), .ra(rp), .rd(q));
always_ff @(posedge clk) begin
    if (rd) dout <= q;
    if (wr) wp <= wp + 5'd1;
    if (rd) rp <= rp + 5'd1;
    n <= n + 6'(wr) - 6'(rd);
    dvalid <= rd || (dvalid && !pop);
    if (rst) begin wp <= '0; rp <= '0; n <= '0; dvalid <= 1'b0; end
end
endmodule
