// vid_mode.sv - The HDMI mode in use and the change to another
// (doc/FRAMEWORK_INTERFACE.md sections 2.2 and 8)
//
// Main sends a mode as its timing and a list of writes for the pixel clock's PLL (ctl_system's
// vm_* and pll_wr), then the configuration word. When a mode begins to arrive, Intel's PLL
// Reconfig block is first told its way of working (address 0, data 0: it holds its wait
// signal up while it works). The PLL's writes go on to the block as they come, one after
// another; when the mode is whole and the configuration word has followed it, this adds the
// write that starts the reconfiguration (address 2, data 0): at HDMI's next vertical sync, so
// that the old picture ends with a frame (or after 84 ms if there is no sync). From that
// write on the output is stopped (`run` 0) and the new timing stands in t_*; when the block's
// wait signal has fallen again, which is when the PLL has locked on the new clock, the output
// runs again.
//
// A mode main begins to send (vm_start) takes back a start not yet written.
//
// Before main has said anything the mode is 1920 x 1080 at 60 Hz, which is also what the PLL
// makes of itself: the output runs as soon as the PLL has locked.
//
// If the PLL does not lock on what main sent, the block would wait for ever and take no
// further write. After TRY clocks without it the block and the PLL are reset, and the output
// runs with the timing main asked for as soon as the PLL has locked again.
//
// The block is on a clock of its own (mclk, the board's 50 MHz): its Avalon port is driven
// from there, a write at a time handed over from `clk`, and it tells back when the block is
// at rest.
//
// With pixel repetition (vm_rep) the timing is still in pixels of one clock each: it is the
// HDMI transmitter that sends every pixel twice, at main's word. t_rep only tells the
// picture's place that the screen is twice as wide as the mode says.
//
// `rst` as in main_link.sv; mrst is the same for mclk. `run` is in `clk`; t_* change only
// while it is 0.

module vid_mode #(
    parameter int VS_WAIT = 8_388_608,               // clocks to wait for a vertical sync
    parameter int TRY     = 50_000_000,              // clocks a reconfiguration may take
    parameter int LOCKED  = 65_536                   // clocks the PLL has to stay locked before the output runs
) (
    input  logic        clk,
    input  logic        rst,

    input  logic        vm_start, vm_done, cfg_set,
    input  logic        pll_wr,
    input  logic [5:0]  pll_addr,
    input  logic [31:0] pll_data,
    input  logic [11:0] vm_w, vm_hfp, vm_hs, vm_hbp,
    input  logic [11:0] vm_h, vm_vfp, vm_vs, vm_vbp,
    input  logic        vm_rep, vm_hpol, vm_vpol,

    input  logic        hdmi_vs,                     // HDMI's vertical sync, any clock
    input  logic        pll_locked,                  // any clock

    output logic        run,
    output logic [12:0] t_hact, t_hfp, t_hs, t_hbp,  // in pixels
    output logic [11:0] t_vact, t_vfp, t_vs, t_vbp,
    output logic        t_hpol, t_vpol, t_rep,
    output logic [11:0] m_w,                         // t_hact again (the height is t_vact)

    input  logic        mclk,
    input  logic        mrst,
    output logic        m_write,
    output logic [5:0]  m_addr,
    output logic [31:0] m_data,
    input  logic        m_wait,                      // the block's waitrequest
    output logic        m_reset                      // for the block and the PLL
);
    // ---- the writes, in their order ----
    (* ramstyle = "MLAB, no_rw_check" *) logic [37:0] wq [32];
    logic [5:0]  wp, rp;                             // a bit more than the address: full is not empty
    logic [37:0] q_in, q_out;
    logic        q_we;
    logic [4:0]  q_ra;
    always_ff @(posedge clk) begin
        if (q_we) wq[wp[4:0]] <= q_in;
        q_ra  <= rp[4:0];
        q_out <= wq[q_ra];
    end

    // ---- handing a write to mclk and hearing of the block there ----
    logic        req;                                // toggles with a write ready in x_*
    logic [37:0] x_w;
    logic [2:0]  ack_s, rest_s;                      // mclk's answers, brought in
    logic        m_ack, m_rest;                      // in mclk: the write is done; the block is at rest
    logic        kick;                               // toggles to ask for a reset of block and PLL
    logic [1:0]  hand;                               // 0 nothing, 1 the memory is read, 2 handed over
    logic [1:0]  hand_w;

    // ---- the sequence ----
    logic        armed, go;                          // the mode is whole; and the configuration word has followed
    logic        start_q;                            // the start is to be written
    logic        way_q;                              // the block's way of working is to be written
    logic        chg;                                // a reconfiguration is under way
    localparam int WB = $clog2(VS_WAIT + 1), TB = $clog2(TRY + 1), LB = $clog2(LOCKED + 1);
    logic [WB-1:0] vs_n;
    logic [TB-1:0] try_n;
    logic [LB-1:0] lock_n;
    logic [2:0]  vs_s, lk_s;
    logic [3:0]  rest_n;                             // the block at rest for some clocks running
    wire         vs_rise = vs_s[1] & ~vs_s[2];
    wire         empty   = rp == wp;
    wire         full    = rp[4:0] == wp[4:0] && rp[5] != wp[5];
    wire         at_rest = empty && !q_we && hand == 2'd0 && rest_n == 4'd15;

    initial begin
        t_hact = 13'd1920; t_hfp = 13'd88; t_hs = 13'd44; t_hbp = 13'd148;
        t_vact = 12'd1080; t_vfp = 12'd4;  t_vs = 12'd5;  t_vbp = 12'd36;
        t_hpol = 1'b1; t_vpol = 1'b1; t_rep = 1'b0; m_w = 12'd1920;
    end

    always_ff @(posedge clk) begin
        vs_s   <= {vs_s[1:0], hdmi_vs};
        lk_s   <= {lk_s[1:0], pll_locked};
        ack_s  <= {ack_s[1:0], m_ack};
        rest_s <= {rest_s[1:0], m_rest};
        rest_n <= !rest_s[2] ? 4'd0 : (rest_n != 4'd15) ? rest_n + 4'd1 : rest_n;
        lock_n <= !lk_s[2] ? '0 : (lock_n != LB'(LOCKED)) ? lock_n + 1'b1 : lock_n;

        // main's writes into the queue; the start behind them
        q_we <= 1'b0;
        if (pll_wr && !full) begin
            q_we <= 1'b1;
            q_in <= {pll_addr, pll_data};
        end else if (start_q && !full && !q_we) begin
            q_we <= 1'b1;
            q_in <= {6'd2, 32'd0};
            start_q <= 1'b0;
        end else if (way_q && !full && !q_we) begin
            q_we <= 1'b1;
            q_in <= {6'd0, 32'd0};
            way_q <= 1'b0;
        end
        if (q_we) wp <= wp + 6'd1;

        // out of the queue, one at a time
        hand_w <= {hand_w[0], 1'b0};
        case (hand)
        2'd0: if (!empty && !q_we && hand_w == 2'd0) begin
            hand   <= 2'd1;
            hand_w <= 2'b01;                         // two clocks for the memory
        end
        2'd1: if (hand_w[1]) begin
            x_w  <= q_out;
            req  <= ~req;
            rp   <= rp + 6'd1;
            hand <= 2'd2;
        end
        default: if (ack_s[2] == req) hand <= 2'd0;
        endcase

        // the mode
        if (vm_done) armed <= 1'b1;
        if (cfg_set && armed) begin
            armed <= 1'b0;
            go    <= 1'b1;
            vs_n  <= '0;
        end
        if (go && !rst) begin                        // (not in reset: the timing below has no reset of its own)
            vs_n <= vs_n + 1'b1;
            if (!run || vs_rise || vs_n == WB'(VS_WAIT - 1)) begin
                go      <= 1'b0;
                start_q <= 1'b1;
                chg     <= 1'b1;
                run     <= 1'b0;
                try_n   <= '0;
                t_hact <= {1'b0, vm_w};
                t_hfp  <= {1'b0, vm_hfp};
                t_hs   <= {1'b0, vm_hs};
                t_hbp  <= {1'b0, vm_hbp};
                t_vact <= vm_h; t_vfp <= vm_vfp; t_vs <= vm_vs; t_vbp <= vm_vbp;
                t_hpol <= vm_hpol; t_vpol <= vm_vpol; t_rep <= vm_rep;
                m_w    <= vm_w;
            end
        end
        if (vm_start) begin
            armed <= 1'b0;
            go    <= 1'b0;
            way_q <= 1'b1;
        end

        // the output runs once the block is at rest and the PLL has been locked for a while
        if (!run && !go && !start_q && !way_q && at_rest && lock_n == LB'(LOCKED)) begin
            run <= 1'b1;
            chg <= 1'b0;
        end
        // a reconfiguration that does not end: reset the block and the PLL, and run
        if (chg) begin
            try_n <= try_n + 1'b1;
            if (try_n == TB'(TRY - 1)) begin
                kick <= ~kick;
                chg  <= 1'b0;
            end
        end

        if (rst) begin
            wp <= 6'd0; rp <= 6'd0; q_we <= 1'b0;
            hand <= 2'd0; hand_w <= 2'd0;
            armed <= 1'b0; go <= 1'b0; start_q <= 1'b0; way_q <= 1'b0; chg <= 1'b0;
            run <= 1'b0;
            rest_n <= 4'd0; lock_n <= '0;
        end
    end

    // ---- mclk: the block's Avalon port ----
    logic [2:0] req_m, kick_m;
    logic [1:0] ms;                                  // 0 idle, 1 writing, 2 a pause behind the write
    logic [3:0] mn;
    logic [7:0] rn;                                  // clocks of reset left
    // The block gets only the writes that main and this module make: 0 the way of working, 2 start, 3 N, 4 M, 5 a C
    // counter, 7 K, 8 bandwidth, 9 charge pump. The address stands here as one of eight codes, so that no other can come
    // out, and only K has more than 18 bits (above them: a C counter's number, main's is 0): Quartus then leaves out what
    // the block has for the rest (phase steps, the VCO's divider, direct access), some of its many ALMs
    logic [2:0]  m_code;
    logic [31:0] m_word;
    always_comb begin
        case (m_code)
        3'd0:    m_addr = 6'd0;
        3'd1:    m_addr = 6'd9;
        3'd2:    m_addr = 6'd2;
        3'd3:    m_addr = 6'd3;
        3'd4:    m_addr = 6'd4;
        3'd5:    m_addr = 6'd5;
        3'd6:    m_addr = 6'd8;
        default: m_addr = 6'd7;
        endcase
        m_data = {(m_code == 3'd7) ? m_word[31:18] : 14'd0, m_word[17:0]};
    end
    initial begin rn = 8'd255; m_reset = 1'b1; end

    always_ff @(posedge mclk) begin
        req_m  <= {req_m[1:0], req};
        kick_m <= {kick_m[1:0], kick};
        m_rest <= ms == 2'd0 && req_m[2] == m_ack && !m_wait && !m_reset;

        case (ms)
        2'd0: if (req_m[2] != m_ack) begin
            m_word  <= x_w[31:0];
            m_write <= 1'b1;
            case (x_w[37:32])
            6'd0:    m_code <= 3'd0;
            6'd9:    m_code <= 3'd1;
            6'd2:    m_code <= 3'd2;
            6'd3:    m_code <= 3'd3;
            6'd4:    m_code <= 3'd4;
            6'd5:    m_code <= 3'd5;
            6'd8:    m_code <= 3'd6;
            6'd7:    m_code <= 3'd7;
            default: m_write <= 1'b0;                // none of them: not written
            endcase
            ms      <= 2'd1;
        end
        2'd1: if (!m_wait) begin
            m_write <= 1'b0;
            mn      <= 4'd0;
            ms      <= 2'd2;
        end
        default: begin                               // the block raises its wait signal behind a start
            mn <= mn + 4'd1;
            if (mn == 4'd7) begin
                m_ack <= req_m[2];
                ms    <= 2'd0;
            end
        end
        endcase

        if (rn != 8'd0) rn <= rn - 8'd1;
        m_reset <= rn != 8'd0;
        if (kick_m[2] != kick_m[1]) begin
            rn <= 8'd255;
            // a write the block does not take is given up
            if (ms == 2'd1) begin
                m_write <= 1'b0;
                mn      <= 4'd0;
                ms      <= 2'd2;
            end
        end

        if (mrst) begin
            ms <= 2'd0;
            m_write <= 1'b0;
            m_ack <= req_m[2];
            rn <= 8'd255;
            m_reset <= 1'b1;
        end
    end
endmodule
