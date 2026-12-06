// snd_ring.sv - Linux's sound: the ring in the HPS's memory, read and played
// (doc/FRAMEWORK_INTERFACE.md sections 10.2, 10.3 and 13.5)
//
// Linux's sound driver keeps a ring of samples in memory and says over the HPS's SPI master
// where it is and how far it has written. This reads the ring through a memory port, an
// entry of 8 bytes (two stereo frames) at a time, plays the frames at 48 kHz and tells the
// driver, in the same SPI message, how far it has read.
//
// An SPI message (the select low for its length): bytes in order, each byte's top bit first.
// Its first twelve bytes are three numbers, low byte first: the ring's address, its length
// (512 KB at most) and the write position, all in bytes and all multiples of 8. They count
// once the 96th bit is in, whatever follows; a shorter message changes nothing (the driver
// reads the answer in a message of four bytes). Both sides take a bit on the clock's rising
// edge (the clock rests high); this side's next bit follows that edge. The answer, for as
// long as the driver clocks: four bytes again and again, 0, then {read position [4:0], hurry
// code}, read position [12:5], {00000, read position [15:13]}, the read position counted in
// entries. It crosses to the SPI clock in Gray code and is taken at a message's first two
// edges; its first byte being 0, it is there in time at any clock rate.
//
// The ring: nothing is played while the read position equals the write position (the output
// stays where it is). With the first message after a reset, and whenever the ring's address
// or length changes, the read position jumps to the write position: what was there before is
// not played. A message whose numbers cannot be (no length, more than 512 KB, a write
// position beyond the length) is left alone.
//
// Rate matching: the fuller the ring, the faster it is read: 48,000 Hz plus 64 Hz times the
// hurry code 0, 1, 2 or 4. The code rises at 16, 64 and 128 KB of unplayed data and falls
// below 32 KB (to 2 at most), 8 KB (1 at most) and 1 KB (0). The output itself stays at
// 48 kHz: the frames read faster are laid onto it by interpolating between two neighbours,
// at a place that moves on by code / 750 of a frame with every output sample. At code 0 the
// place runs on to the next whole frame and stays there: the samples then leave unchanged.
//
// Then the volume (section 2, command 0x26): bit 4 mutes, bits 3:0 shift the sample right.
//
// One clock, the audio clock (24.576 MHz), except the SPI's own flip-flops. `tick` is one
// clock in 512 (48 kHz). out_l, out_r change a few clocks after it and stay until the next.

module snd_ring (
    input  logic        clk,
    input  logic        rst,

    input  logic        spi_clk, spi_ss_n, spi_mosi,
    output logic        spi_miso,

    output logic        m_rd,                        // one entry: a single 64-bit read
    output logic [28:0] m_addr,
    input  logic        m_busy,
    input  logic [63:0] m_dout,
    input  logic        m_dout_ready,

    input  logic [4:0]  volume,                      // any clock, steady
    input  logic        tick,
    output logic [15:0] out_l, out_r
);
    // ---- the SPI's side ----
    logic [6:0]  sn;                                 // bits taken; beyond 127 round in 96 to 127
    logic [94:0] sh;
    logic [95:0] rx;
    logic        rx_new;                             // toggles with every message's numbers
    logic [17:0] ans_g;                              // the answer as it stands, Gray: {level, read position}
    logic [17:0] ag1, ag2;
    logic [15:0] ans_pos;
    logic [2:0]  ans_code;

    always_ff @(posedge spi_clk or posedge spi_ss_n)
        if (spi_ss_n) sn <= 7'd0;
        else          sn <= (sn == 7'd127) ? 7'd96 : sn + 7'd1;

    always_ff @(posedge spi_clk) begin
        if (sn < 7'd95) sh <= {sh[93:0], spi_mosi};
        if (sn == 7'd95) begin
            rx     <= {sh, spi_mosi};
            rx_new <= ~rx_new;
        end
        if (sn == 7'd0) ag1 <= ans_g;
        if (sn == 7'd1) ag2 <= ag1;
    end

    // Gray to binary, and the level 0 to 3 to the code 0, 1, 2, 4
    always_comb begin
        for (int i = 0; i < 16; i++) ans_pos[i] = ^(ag2[15:0] >> i);
        case (ag2[17:16])
        2'b00:   ans_code = 3'd0;
        2'b01:   ans_code = 3'd1;
        2'b11:   ans_code = 3'd2;
        default: ans_code = 3'd4;
        endcase
    end
    wire [31:0] ans = {5'd0, ans_pos, ans_code, 8'd0};
    // the bit on the line after this edge: the stream's bit sn + 1; byte (i / 8) mod 4, top bit first
    wire [4:0]  si = sn[4:0] + 5'd1;
    always_ff @(posedge spi_clk or posedge spi_ss_n)
        if (spi_ss_n) spi_miso <= 1'b0;
        else          spi_miso <= ans[{si[4:3], ~si[2:0]}];

    /* verilator lint_off UNUSEDSIGNAL */
    wire [31:0] rx_addr = {rx[71:64], rx[79:72], rx[87:80], rx[95:88]};
    wire [31:0] rx_len  = {rx[39:32], rx[47:40], rx[55:48], rx[63:56]};
    wire [31:0] rx_wpos = {rx[7:0],   rx[15:8],  rx[23:16], rx[31:24]};
    /* verilator lint_on UNUSEDSIGNAL */

    // ---- the ring ----
    logic [2:0]  nw;                                 // rx_new, brought in
    logic        msg;                                // a message's numbers are there
    logic [28:0] r_addr;                             // in entries of 8 bytes, as all below
    logic [16:0] r_len;
    logic [15:0] wpos, rpos;
    logic        synced;                             // the ring is known

    wire         rx_ok  = rx_len[31:20] == 12'd0 && rx_len[19:3] != 17'd0 && rx_len[19:3] <= 17'h10000
                       && rx_wpos[31:19] == 13'd0 && {1'b0, rx_wpos[18:3]} < rx_len[19:3];
    wire         rx_dif = !synced || rx_addr[31:3] != r_addr || rx_len[19:3] != r_len;

    // unplayed data, and the hurry level 0 to 3
    logic [16:0] fill;
    logic [1:0]  lvl;
    wire  [16:0] gap  = {1'b0, wpos} - {1'b0, rpos};
    wire  [1:0]  up   = (fill >= 17'd16384) ? 2'd3 : (fill >= 17'd8192) ? 2'd2 : (fill >= 17'd2048) ? 2'd1 : 2'd0;
    wire  [1:0]  cap  = (fill < 17'd128) ? 2'd0 : (fill < 17'd1024) ? 2'd1 : (fill < 17'd4096) ? 2'd2 : 2'd3;
    wire  [1:0]  lvl_u = (lvl > up) ? lvl : up;

    // frames read and not yet played
    logic [31:0] q [4];                              // {right, left}
    logic [2:0]  qn;
    logic        pend;                               // an entry is asked for
    logic        stale;                              // and is of a ring that is no longer the one
    logic [1:0]  take;                               // frames this sample moves on
    logic        take_stb;
    wire         resync = msg && rx_ok && rx_dif;
    wire  [2:0]  qp = qn - (take_stb ? {1'b0, take} : 3'd0);      // after what leaves in this clock

    // ---- playing ----
    logic [9:0]  ph;                                 // the place between two frames, in 750ths
    logic [31:0] cur, nxt;
    logic [3:0]  seq;                                // the steps after a tick
    logic [16:0] dl, dr;
    logic [15:0] wt;
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [33:0] pl, pr;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [4:0]  vol1, vol;

    wire  [2:0]  code = (lvl == 2'd3) ? 3'd4 : {1'b0, lvl};
    wire  [2:0]  step = (code != 3'd0) ? code : {2'd0, ph != 10'd0};
    wire  [10:0] ph_n = {1'b0, ph} + {8'd0, step};
    wire         wrap = ph_n >= 11'd750;
    wire  [2:0]  want = wrap ? 3'd2 : 3'd1;
    /* verilator lint_off UNUSEDSIGNAL */
    // ph / 750 of 65536: ph * 87.383, as ph * 87 + ph * 49 / 128
    wire  [15:0] wt_f = {1'b0, ph, 5'd0} + {2'd0, ph, 4'd0} + {6'd0, ph};                // ph * (32 + 16 + 1)
    wire  [16:0] wt_n = {1'b0, ph, 6'd0} + {3'd0, ph, 4'd0} + {4'd0, ph, 3'd0} - {7'd0, ph} // ph * (64 + 16 + 8 - 1)
                      + {8'd0, wt_f[15:7]};
    // twice (cur + (nxt - cur) * wt / 65536), and one for the rounding
    wire signed [18:0] ml = $signed({cur[15], cur[15], cur[15:0], 1'b0}) + $signed(pl[33:15]) + 19'sd1;
    wire signed [18:0] mr = $signed({cur[31], cur[31], cur[31:16], 1'b0}) + $signed(pr[33:15]) + 19'sd1;
    /* verilator lint_on UNUSEDSIGNAL */

    function automatic logic [15:0] shr(input logic [15:0] s, input logic [4:0] v);
        shr = v[4] ? 16'd0 : 16'($signed(s) >>> v[3:0]);
    endfunction

    always_ff @(posedge clk) begin
        nw  <= {nw[1:0], rx_new};
        msg <= nw[2] != nw[1];
        vol1 <= volume;
        vol  <= vol1;

        // the driver's message
        if (msg && rx_ok) begin
            wpos <= rx_wpos[18:3];
            if (rx_dif) begin
                r_addr <= rx_addr[31:3];
                r_len  <= rx_len[19:3];
                rpos   <= rx_wpos[18:3];
                synced <= 1'b1;
            end
        end

        fill <= gap[16] ? gap + r_len : gap;
        lvl  <= (lvl_u < cap) ? lvl_u : cap;
        ans_g <= {lvl[1], lvl[1] ^ lvl[0], rpos ^ {1'b0, rpos[15:1]}};

        // reading: an entry whenever two frames have room and the ring has one
        if (!pend && !m_rd && synced && rpos != wpos && qn <= 3'd2 && !resync) begin
            m_rd   <= 1'b1;
            m_addr <= r_addr + {13'd0, rpos};
        end
        if (m_rd && !m_busy) begin
            m_rd <= 1'b0;
            pend <= 1'b1;
            if (!stale && !resync)
                rpos <= ({1'b0, rpos} + 17'd1 == r_len) ? 16'd0 : rpos + 16'd1;
        end
        if (resync) stale <= m_rd | (pend & ~m_dout_ready);

        // the frames' queue: out at its head, in at its end
        take_stb <= 1'b0;
        if (take_stb) begin
            if (take == 2'd1) begin q[0] <= q[1]; q[1] <= q[2]; q[2] <= q[3]; end
            if (take == 2'd2) begin q[0] <= q[2]; q[1] <= q[3]; end
        end
        qn <= qp;
        if (m_dout_ready && pend) begin
            pend  <= 1'b0;
            stale <= 1'b0;
            if (!stale) begin
                q[qp[1:0]]        <= m_dout[31:0];
                q[qp[1:0] + 2'd1] <= m_dout[63:32];
                qn <= qp + 3'd2;
            end
        end

        // a sample: how far to move on (one frame, two when the place passes a whole one, and
        // no further than there are frames), the two frames, their difference and the place's
        // weight, the product, the sum
        seq <= {seq[2:0], tick};
        if (tick && qn != 3'd0) begin
            ph   <= wrap ? 10'(ph_n - 11'd750) : ph_n[9:0];
            take <= (qn >= want) ? want[1:0] : 2'd1;
        end
        if (tick && qn == 3'd0) take <= 2'd0;
        if (seq[0]) begin
            if (take == 2'd1) begin cur <= nxt;  nxt <= q[0]; end
            if (take == 2'd2) begin cur <= q[0]; nxt <= q[1]; end
            take_stb <= take != 2'd0;
        end
        if (seq[1]) begin
            dl <= {nxt[15], nxt[15:0]}  - {cur[15], cur[15:0]};
            dr <= {nxt[31], nxt[31:16]} - {cur[31], cur[31:16]};
            wt <= wt_n[15:0];
        end
        if (seq[2]) begin
            pl <= $signed(dl) * $signed({1'b0, wt});
            pr <= $signed(dr) * $signed({1'b0, wt});
        end
        if (seq[3]) begin
            out_l <= shr(ml[16:1], vol);
            out_r <= shr(mr[16:1], vol);
        end

        if (rst) begin
            m_rd <= 1'b0; pend <= 1'b0; stale <= 1'b0;
            synced <= 1'b0;
            wpos <= 16'd0; rpos <= 16'd0; r_len <= 17'd0;
            qn <= 3'd0;
            lvl <= 2'd0;
            ph <= 10'd0;
            cur <= 32'd0; nxt <= 32'd0;
            seq <= 4'd0; take <= 2'd0; take_stb <= 1'b0;
            msg <= 1'b0;
            out_l <= 16'd0; out_r <= 16'd0;
        end
    end
endmodule
