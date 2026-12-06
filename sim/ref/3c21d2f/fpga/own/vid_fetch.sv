// vid_fetch.sv - Reads the framebuffer's lines for the HDMI output
// (doc/FRAMEWORK_INTERFACE.md section 9.3, "Reading the memory")
//
// The output (vid_scale.sv) names the framebuffer line it will need at the top of the output
// line after the one being shown: `want`, with a toggle of `wt`. This keeps that line and the
// two after it in the four line memories, line L in memory L mod 4: it reads those of the
// three that are not there yet, the wanted one first, through the video memory port in
// bursts of BURST beats of 16 bytes (the GPU and the ARM use the memory heavily, and a line
// read in short bursts comes too late: 2 KB a burst is what the existing output needed at
// 1280 and 1920 pixels a line). The output is told nothing back: a line that is late is
// shown as far as it has come.
//
// A line more than three beyond the one wanted before would land in a memory still being
// shown, and is left alone.
//
// A frame begins with a toggle of `fl`: the framebuffer's address, bytes a row and size are
// taken (they are steady then, vid_geom.sv) and no line counts as being there.
//
// The memory holds pixels of four bytes, blue first; a row may begin anywhere in a beat. A
// line memory's word holds a beat's four pixels and the next beat's first, {the fifth, ...,
// the first}, each {R, G, B}: whoever reads it finds any two neighbours in one word, and adds
// the row's offset in its beat ((address / 4) mod 4) to the pixel's number.
//
// The clock is the memory port's (the HPS's 100 MHz). `rst` is the port's user reset: the
// stage in front (mem_guard.sv) ends what was under way.

module vid_fetch #(
    parameter int BURST = 128
) (
    input  logic         clk,
    input  logic         rst,

    input  logic [31:0]  f_base,                     // any clock, steady when fl toggles
    input  logic [13:0]  f_stride,
    input  logic [11:0]  f_w, f_h,
    input  logic         fl,
    input  logic [10:0]  want,                       // any clock, steady when wt toggles
    input  logic         wt,

    output logic         m_rd,
    output logic [27:0]  m_addr,
    output logic [7:0]   m_bcnt,
    input  logic         m_busy,
    input  logic [127:0] m_dout,
    input  logic         m_dout_ready,

    output logic [3:0]   lb_we,                      // the line memories' write side
    output logic [8:0]   lb_wa,
    output logic [119:0] lb_wd
);
    typedef enum logic [2:0] { S_IDLE, S_SCAN, S_MUL, S_CMD, S_DATA, S_LAST } st_t;
    st_t         st;
    logic [2:0]  fl_s, wt_s;
    logic        fl_pend, wt_pend;
    logic        live;                               // a frame's values and a first wanted line are there

    logic [31:0] base;
    logic [13:0] stride;
    logic [11:0] w, h;
    logic [10:0] cur, prev;
    logic [10:0] held [4];
    logic [3:0]  held_ok;

    logic [1:0]  k;                                  // which of the three lines
    logic [10:0] line;                               // the one being read
    logic [10:0] mul_l;
    logic [31:0] acc;
    logic [24:0] sh;
    logic [9:0]  left;                               // beats still to ask for
    logic [9:0]  beats, got;                         // of the line; that have come
    logic [95:0] keep;                               // the beat before

    wire  [11:0] cand  = {1'b0, cur} + {10'd0, k};
    wire  [11:0] ahead = cand - {1'b0, prev};
    wire         there = held_ok[cand[1:0]] && held[cand[1:0]] == cand[10:0];
    wire         need  = cand < h && ahead <= 12'd3 && !there;
    /* verilator lint_off UNUSEDSIGNAL */
    wire  [12:0] span  = {11'd0, acc[3:2]} + {1'b0, w} + 13'd3;       // pixels from the beat's start, rounded up to beats
    /* verilator lint_on UNUSEDSIGNAL */
    wire  [10:0] nb    = span[12:2];
    wire  [7:0]  bc    = (left > 10'(BURST)) ? 8'(BURST) : left[7:0];

    function automatic logic [23:0] px(input logic [127:0] d, input int i);
        px = d[i*32 +: 24];                          // {R, G, B}: bytes 2, 1, 0
    endfunction
    wire [95:0] now4 = {px(m_dout, 3), px(m_dout, 2), px(m_dout, 1), px(m_dout, 0)};

    always_ff @(posedge clk) begin
        fl_s <= {fl_s[1:0], fl};
        wt_s <= {wt_s[1:0], wt};
        if (fl_s[2] != fl_s[1]) fl_pend <= 1'b1;
        if (wt_s[2] != wt_s[1]) wt_pend <= 1'b1;
        lb_we <= 4'd0;

        case (st)
        S_IDLE: begin
            if (fl_pend) begin                       // a frame's values first
                fl_pend <= 1'b0;
                base <= f_base; stride <= f_stride; w <= f_w; h <= f_h;
                held_ok <= 4'd0;
                live <= 1'b0;
            end else if (wt_pend) begin
                wt_pend <= 1'b0;
                cur  <= want;
                prev <= live ? cur : want;
                live <= 1'b1;
                k    <= 2'd0;
                st   <= S_SCAN;
            end
        end
        S_SCAN: begin
            if (fl_pend || wt_pend)
                st <= S_IDLE;                        // something newer
            else if (need) begin
                line  <= cand[10:0];
                mul_l <= cand[10:0];
                acc   <= base;
                sh    <= {11'd0, stride};
                held_ok[cand[1:0]] <= 1'b0;
                st    <= S_MUL;
            end else if (k == 2'd2)
                st <= S_IDLE;
            else
                k <= k + 2'd1;
        end
        S_MUL: begin                                 // the row's address: base + line * bytes a row
            if (mul_l[0]) acc <= acc + {7'd0, sh};
            sh    <= {sh[23:0], 1'b0};
            mul_l <= {1'b0, mul_l[10:1]};
            if (mul_l == 11'd0) begin
                m_addr <= acc[31:4];
                beats  <= (nb > 11'd512) ? 10'd512 : nb[9:0];
                left   <= (nb > 11'd512) ? 10'd512 : nb[9:0];
                got    <= 10'd0;
                st     <= S_CMD;
            end
        end
        S_CMD, S_DATA: begin
            if (st == S_CMD) begin
                if (!m_rd) begin
                    m_rd   <= 1'b1;
                    m_bcnt <= bc;
                end else if (!m_busy) begin
                    m_rd   <= 1'b0;
                    m_addr <= m_addr + {20'd0, m_bcnt};
                    left   <= left - {2'd0, m_bcnt};
                    if (left == {2'd0, m_bcnt}) st <= S_DATA;
                end
            end
            if (m_dout_ready) begin
                keep <= now4;
                got  <= got + 10'd1;
                if (got != 10'd0) begin
                    lb_we[line[1:0]] <= 1'b1;
                    lb_wa <= 9'(got - 10'd1);
                    lb_wd <= {now4[23:0], keep};
                end
                if (got + 10'd1 == beats) st <= S_LAST;
            end
        end
        S_LAST: begin                                // the last beat's word; there is no pixel behind it
            lb_we[line[1:0]] <= 1'b1;
            lb_wa <= 9'(got - 10'd1);
            lb_wd <= {24'd0, keep};
            held[line[1:0]] <= line;
            held_ok[line[1:0]] <= !fl_pend;          // a line of the frame before is not one of this
            st <= S_SCAN;
        end
        default: st <= S_IDLE;
        endcase

        if (rst) begin
            st <= S_IDLE;
            m_rd <= 1'b0;
            fl_pend <= 1'b0; wt_pend <= 1'b0;
            live <= 1'b0;
            held_ok <= 4'd0;
            lb_we <= 4'd0;
        end
    end
endmodule
