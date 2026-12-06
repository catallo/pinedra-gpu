// tb_own_snd.sv - Bench of fpga/own/snd_ring.sv and snd_out.sv
//
// Plays Linux's sound driver (a ring in memory, SPI messages at a clock of its own) and the
// memory port, and checks, against doc/FRAMEWORK_INTERFACE.md section 10:
//   - which entries are read: the next one, never one the driver has not announced, around
//     at the ring's end; after a reset and after a change of the ring from the write position;
//   - every output sample: the frames in the order read, unchanged at hurry code 0,
//     interpolated at the place code / 750 of a frame further with every sample otherwise;
//     held when the ring is empty; shifted or muted by the volume;
//   - the hurry code against the unplayed data, rising and falling;
//   - the driver's messages in every shape: sixteen bytes in one, or twelve bytes and a
//     message of four that only reads, in either order; the numbers count with the 96th bit;
//   - every SPI answer: equal copies of four bytes, the read position and the code of that
//     moment;
//   - messages that cannot be (no length, too long, write position beyond the end, cut
//     short of twelve bytes): nothing changes;
//   - I2S and S/PDIF, decoded here as a receiver would, at 48 and 96 kHz: the samples sent,
//     channel status and parity; the two 1-bit streams' mean.

`timescale 1ns/1ps
module tb_own_snd;
    logic clk = 0, rst = 1;
    always #20.345 clk = ~clk;

    logic        spi_clk = 0, spi_ss_n = 1, spi_mosi = 0, spi_miso;
    logic        m_rd, m_busy, m_dout_ready = 0;
    logic [28:0] m_addr;
    logic [63:0] m_dout = 0;
    logic [4:0]  volume = 0;
    logic        rate96 = 0, tick;
    logic [15:0] out_l, out_r;
    logic        i2s_bclk, i2s_lrclk, i2s_data, spdif, dac_l, dac_r;

    snd_ring u_ring (.clk, .rst, .spi_clk, .spi_ss_n, .spi_mosi, .spi_miso, .m_rd, .m_addr, .m_busy,
                     .m_dout, .m_dout_ready, .volume, .tick, .out_l, .out_r);
    snd_out  u_out  (.clk, .rate96, .in_l(out_l), .in_r(out_r), .tick, .i2s_bclk, .i2s_lrclk, .i2s_data,
                     .spdif, .dac_l, .dac_r);

    int errors = 0;
    task automatic err(input string s);
        errors++;
        if (errors < 25) $display("ERROR %0t: %s", $time, s);
    endtask

    // ---- the driver and its ring ----
    int unsigned base = 32'h2234_5600;               // bytes
    int unsigned lenu = 65536;                       // entries
    int unsigned wp = 0;                             // entries
    int unsigned ann_wp = 0;                         // the last announced
    bit          known = 0;                          // the FPGA has been told of a ring
    int unsigned k_base = 0, k_lenu = 1;             // and of which
    logic [63:0] ring [65536];
    longint      nframe = 0;

    function automatic logic [31:0] frame_of(input longint k);
        longint unsigned h = longint'(k) * 64'h9E3779B97F4A7C15;
        h ^= h >> 31;
        return h[31:0];
    endfunction
    task automatic write_entries(input int n);
        for (int i = 0; i < n; i++) begin
            ring[wp] = {frame_of(nframe + 1), frame_of(nframe)};
            nframe += 2;
            wp = (wp + 1) % lenu;
        end
    endtask

    // ---- SPI ----
    real spi_half = 30.0;
    bit  spi_mode3 = 0;
    logic [127:0] spi_ans;
    bit           spi_good = 0;                      // the message under way is one that counts
    int unsigned  rp_seen [2];                       // the read position when the message began
    int           code_seen [2];
    function automatic logic [31:0] le32(input int unsigned v);
        return {v[7:0], v[15:8], v[23:16], v[31:24]};
    endfunction
    function automatic int code_of(input logic [1:0] l);
        return l == 3 ? 4 : int'(l);
    endfunction
    logic [127:0] spi_tail = '0;                     // what a message goes on with behind its sixteen bytes
    // nbits of a message: the three numbers and anything behind them
    task automatic spi_send(input int unsigned a, input int unsigned l, input int unsigned w, input int nbits);
        logic [255:0] m = {le32(a), le32(l), le32(w), 32'($urandom), spi_tail};
        spi_clk = spi_mode3;
        #(spi_half * $urandom_range(1, 4));
        spi_ss_n = 0;
        rp_seen[0] = u_ring.rpos; code_seen[0] = code_of(u_ring.lvl);
        #(spi_half * $urandom_range(1, 3));
        for (int i = 0; i < nbits; i++) begin
            if (spi_mode3) spi_clk = 0;
            spi_mosi = m[255 - i];
            #(spi_half);
            if (i < 128) spi_ans[127 - i] = spi_miso;
            else if (spi_miso !== spi_ans[127 - (i % 32)]) err("SPI answer: it does not go on round behind sixteen bytes");
            spi_clk = 1;                             // the rising edge: both sides take a bit
            if (i == 95 && spi_good) begin           // the FPGA knows from here on
                if (!known || a != k_base || l / 8 != k_lenu) begin
                    exp_rp = w / 8;                  // another ring: read from the write position
                    resynced = 1;
                end
                ann_wp = w / 8; known = 1; k_base = a; k_lenu = l / 8;
            end
            if (i == 2) begin rp_seen[1] = u_ring.rpos; code_seen[1] = code_of(u_ring.lvl); end
            #(spi_half);
            if (!spi_mode3) spi_clk = 0;
        end
        #(spi_half * $urandom_range(1, 3));
        spi_ss_n = 1;
        #(spi_half);
    endtask
    int n_msgs = 0;
    int n_shape [4] = '{0, 0, 0, 0};
    // the answer of the message just sent: whole copies of four bytes, the read position and the code
    task automatic check_answer(input int nbits, input bit steady);
        int unsigned n;
        int unsigned rp;
        int code;
        for (int k = 1; k < nbits / 32; k++)
            if (spi_ans[127 - 32*k -: 32] !== spi_ans[127:96]) err("SPI answer: the copies differ");
        n = {spi_ans[103:96], spi_ans[111:104], spi_ans[119:112], spi_ans[127:120]};
        rp = n[26:11]; code = int'(n[10:8]);
        if (n[7:0] != 0 || n[31:27] != 0) err($sformatf("SPI answer %08x: bits that are to be 0", n));
        if (steady) begin
            // (anywhere from the one to the other: two entries may be read in a message's first bits)
            int unsigned L = k_lenu;
            if ((rp + L - rp_seen[0]) % L > (rp_seen[1] + L - rp_seen[0]) % L)
                err($sformatf("SPI answer: read position %0d, it was %0d then %0d", rp, rp_seen[0], rp_seen[1]));
            if (code != code_seen[0] && code != code_seen[1])
                err($sformatf("SPI answer: code %0d, it was %0d then %0d", code, code_seen[0], code_seen[1]));
        end
    endtask
    task automatic announce();
        bit first = !known;
        bit same  = known && base == k_base && lenu == k_lenu;       // (else the read position jumps meanwhile)
        int how   = $urandom_range(0, 3);            // sixteen bytes; twelve, then four read; four read, then twelve; twelve and some
        int nb    = (how == 0) ? 128 : (how == 3) ? $urandom_range(96, 127) : 96;
        spi_half = real'($urandom_range(12, 200));
        spi_mode3 = 1'($urandom);
        if (how == 2) begin
            spi_send($urandom, $urandom, $urandom, 32);
            check_answer(32, same);
        end
        spi_good = 1;
        spi_send(base, lenu * 8, wp * 8, nb);
        spi_good = 0;
        n_msgs++;
        n_shape[how]++;
        check_answer(nb, !first);
        if (how == 1) begin
            spi_send($urandom, $urandom, $urandom, 32);
            check_answer(32, same);
        end
    endtask

    // ---- the memory port ----
    int unsigned exp_rp = 0;                         // the entry to be read next
    bit          resynced = 0;                       // a ring's first message is on its way
    logic [31:0] got [$];                            // frames given to the FPGA, in order
    int          busy_pct = 30;
    logic        busy_r = 0;
    assign m_busy = busy_r;
    always @(negedge clk) busy_r = int'($urandom_range(0, 99)) < busy_pct;
    int          rd_wait = -1;
    logic [63:0] rd_data;
    bit          rd_stale;
    longint      n_reads = 0;
    always @(posedge clk) begin
        m_dout_ready <= 0;
        if (m_rd && !m_busy && !rst) begin
            int unsigned e = int'(m_addr) - k_base / 8;
            n_reads++;
            if (rd_wait >= 0) err("a second read before the first one's data");
            rd_stale = u_ring.stale || u_ring.resync;
            if (!rd_stale) begin
                if (e != exp_rp) err($sformatf("read of entry %0d, expected %0d", e, exp_rp));
                if (exp_rp == ann_wp) err($sformatf("read of entry %0d, which the driver has not announced", e));
                exp_rp = (exp_rp + 1) % k_lenu;
            end
            rd_data = ring[e % 65536];
            rd_wait = $urandom_range(2, 9);
        end else if (rd_wait > 0) rd_wait--;
        else if (rd_wait == 0) begin
            m_dout_ready <= 1;
            m_dout <= rd_data;
            if (!(rd_stale || u_ring.stale)) begin got.push_back(rd_data[31:0]); got.push_back(rd_data[63:32]); end
            rd_wait = -1;
        end
    end

    // ---- the samples ----
    int          frac = 0;                           // the place between two frames, in 750ths
    logic [31:0] cur = 0, nxt = 0;
    longint      n_out = 0, n_exact = 0, n_mixed = 0, n_held = 0;
    int          chk_at = -1;
    logic [15:0] ex_l, ex_r;
    int          tol;
    function automatic int mix(input logic [15:0] a, input logic [15:0] b, input int f);
        int d = int'($signed(b)) - int'($signed(a));
        return int'($signed(a)) + int'($floor(real'(d) * real'(f) / 750.0 + 0.5));
    endfunction
    function automatic int vol_of(input int s, input logic [4:0] v);
        return v[4] ? 0 : (s >>> v[3:0]);
    endfunction
    logic [4:0] vol_now = 0;
    always @(posedge clk) begin
        if (rst) begin
            frac = 0; cur = 0; nxt = 0; chk_at = -1; got.delete();
        end else begin
            if (tick) begin
                int qn = int'(u_ring.qn);
                int code = code_of(u_ring.lvl);
                int step = code != 0 ? code : (frac != 0 ? 1 : 0);
                int want = 1, take;
                if (qn == 0) begin take = 0; n_held++; end
                else begin
                    frac += step;
                    if (frac >= 750) begin frac -= 750; want = 2; end
                    take = (qn >= want) ? want : 1;
                end
                if (got.size() < take) err("the FPGA has frames that were never read");
                else begin
                    if (take == 1) begin cur = nxt; nxt = got.pop_front(); end
                    if (take == 2) begin cur = got.pop_front(); nxt = got.pop_front(); end
                end
                ex_l = 16'(vol_of(mix(cur[15:0], nxt[15:0], frac), vol_now));
                ex_r = 16'(vol_of(mix(cur[31:16], nxt[31:16], frac), vol_now));
                tol  = (frac == 0) ? 0 : 3;
                chk_at = 8;
                n_out++;
                if (frac == 0) n_exact++; else n_mixed++;
            end else if (chk_at > 0) chk_at--;
            else if (chk_at == 0) begin
                int dl = int'($signed(out_l)) - int'($signed(ex_l));
                int dr = int'($signed(out_r)) - int'($signed(ex_r));
                if (dl > tol || dl < -tol || dr > tol || dr < -tol)
                    err($sformatf("sample %0d: %0d, %0d; expected %0d, %0d (place %0d/750)", n_out,
                                  $signed(out_l), $signed(out_r), $signed(ex_l), $signed(ex_r), frac));
                chk_at = -1;
            end
        end
    end

    // ---- the hurry code against the unplayed data ----
    int lvl_max = 0, n_stale = 0;
    always @(posedge clk) if (!rst && known && !resynced) begin
        int fill = int'((ann_wp + k_lenu - exp_rp) % k_lenu);
        int l = int'(u_ring.lvl);
        if (ann_wp != ann_q) settled = 0; else settled++;
        ann_q = ann_wp;
        if (l > lvl_max) lvl_max = l;
        // a few entries and clocks of slack: the FPGA's own count runs a little behind
        if (fill >= 16384 + 8 && l != 3 && settled > 24) err($sformatf("%0d entries unplayed, level %0d", fill, l));
        if (fill >= 8192 + 8 && l < 2 && settled > 24) err($sformatf("%0d entries unplayed, level %0d", fill, l));
        if (fill >= 2048 + 8 && l < 1 && settled > 24) err($sformatf("%0d entries unplayed, level %0d", fill, l));
        if (fill < 128 - 8 && l != 0 && settled > 24) err($sformatf("%0d entries unplayed, level %0d", fill, l));
        if (fill < 1024 - 8 && l > 1 && settled > 24) err($sformatf("%0d entries unplayed, level %0d", fill, l));
        if (fill < 4096 - 8 && l > 2 && settled > 24) err($sformatf("%0d entries unplayed, level %0d", fill, l));
        if (l == 1 && lvl_q == 0 && fill < 2048 - 8) err("level 1 below 16 KB");
        if (l == 2 && lvl_q < 2 && fill < 8192 - 8) err("level 2 below 64 KB");
        if (l == 3 && lvl_q < 3 && fill < 16384 - 8) err("level 3 below 128 KB");
        lvl_q <= l;
    end
    int lvl_q = 0, settled = 0;
    int unsigned ann_q = 0;

    // ---- a receiver for I2S ----
    // the frame under way and the one before: a word is whole when the next frame has begun
    logic [15:0] f_l = 0, f_r = 0, fp_l = 0, fp_r = 0;
    int          n_first = 0;
    always @(posedge clk) if (u_out.first) begin
        fp_l <= f_l; fp_r <= f_r;
        f_l <= u_out.in_l; f_r <= u_out.in_r;
        n_first <= n_first + 1;
    end
    logic [31:0] i2s_sh = 0;
    logic        bclk_q = 0, lr_q = 0;
    longint      n_i2s = 0;
    always @(posedge clk) begin
        bclk_q <= i2s_bclk;
        if (i2s_bclk && !bclk_q) begin               // a rising bit clock
            lr_q <= i2s_lrclk;
            i2s_sh = {i2s_sh[30:0], i2s_data};
            // the word select has fallen: this was the right word's last bit
            if (lr_q && !i2s_lrclk && n_first > 4 && rate_steady > 3000) begin
                if (i2s_sh !== {fp_l, fp_r}) err($sformatf("I2S: %08x, expected %08x", i2s_sh, {fp_l, fp_r}));
                n_i2s++;
            end
        end
    end

    // ---- I2S's edges (core 1.6.2): data and word select change a clock before the bit clock
    // falls, never on the clock it falls, as MiSTer's framework sends them ----
    logic        d_p = 0, l_p = 0, b_p = 0, chg_p = 0;
    longint      n_lead = 0;
    always @(posedge clk) begin
        automatic logic chg  = (i2s_data !== d_p) || (i2s_lrclk !== l_p);
        automatic logic fall = b_p && !i2s_bclk;
        d_p <= i2s_data; l_p <= i2s_lrclk; b_p <= i2s_bclk; chg_p <= chg;
        if (n_first > 4 && rate_steady > 3000) begin
            if (chg && fall) err("I2S: data or word select changed on the clock the bit clock fell");
            if (chg_p && !fall) err("I2S: the bit clock did not fall a clock after data or word select changed");
            if (chg_p && fall) n_lead++;
        end
    end

    // ---- a receiver for S/PDIF: the times between level changes, in half cells ----
    logic        sp_q = 0;
    int          sp_run = 0;                         // clocks since the last change
    int          runs [$];
    int          n_spdif_sync = 0;
    longint      n_spdif = 0;
    int          sp_frame = -1;
    wire  int    hc = rate96 ? 2 : 4;                // clocks a half cell
    always @(posedge clk) begin
        sp_q <= spdif;
        sp_run <= sp_run + 1;
        if (spdif !== sp_q) begin
            if (sp_run % hc != 0 || sp_run / hc < 1 || sp_run / hc > 3) begin
                if (n_spdif_sync > 4 && rate_steady > 3000 && rate96 === r96_q) err($sformatf("S/PDIF: %0d clocks between two changes", sp_run));
                runs.delete();
            end else runs.push_back(sp_run / hc);
            sp_run <= 1;
            decode_spdif();
        end
    end
    int rate_steady = 0;
    logic r96_q = 0;
    always @(posedge clk) begin
        r96_q <= rate96;
        rate_steady <= (rate96 !== r96_q) ? 0 : rate_steady + 1;
    end
    // a subframe is a preamble (runs 3 1 1 3, 3 3 1 1 or 3 2 1 2) and 28 bits (2, or 1 1)
    task automatic decode_spdif();
        int p, i, typ;
        logic [27:0] b;
        // find a preamble at the queue's head
        while (runs.size() >= 4 && !(runs[0] == 3 && (
                 (runs[1] == 1 && runs[2] == 1 && runs[3] == 3) ||
                 (runs[1] == 3 && runs[2] == 1 && runs[3] == 1) ||
                 (runs[1] == 2 && runs[2] == 1 && runs[3] == 2)))) void'(runs.pop_front());
        if (runs.size() < 4) return;
        typ = runs[1] == 1 ? 0 : runs[1] == 3 ? 1 : 2;       // B, M, W
        p = 4;
        for (i = 0; i < 28; i++) begin
            if (p >= runs.size()) return;                    // not all there yet
            if (runs[p] == 2) begin b[i] = 0; p += 1; end
            else if (runs[p] == 1) begin
                if (p + 1 >= runs.size()) return;
                if (runs[p + 1] != 1) begin runs.delete(); return; end
                b[i] = 1; p += 2;
            end else begin
                // a new preamble inside the bits: this one was none
                void'(runs.pop_front());
                return;
            end
        end
        // the next subframe's first run must be there to know this one is whole
        if (p >= runs.size()) return;
        repeat (p) void'(runs.pop_front());
        n_spdif_sync++;
        if (rate_steady < 3000 || n_spdif_sync < 4 || n_first < 5) begin
            sp_frame = -1;
            return;
        end
        if (b[7:0] != 0) err("S/PDIF: bits below the sample not 0");
        if (b[24] || b[25]) err("S/PDIF: valid or user bit set");
        if (^b) err("S/PDIF: parity");
        if (typ == 0) sp_frame = 0;
        else if (typ == 1 && sp_frame >= 0) sp_frame++;
        // the left subframe is whole within its frame, the right one when the next has begun
        if (typ != 2) begin
            if (sp_frame >= 192) err("S/PDIF: a block longer than 192 frames");
            if (b[23:8] !== f_l) err($sformatf("S/PDIF left: %04x, expected %04x", b[23:8], f_l));
        end else begin
            if (b[23:8] !== fp_r) err($sformatf("S/PDIF right: %04x, expected %04x", b[23:8], fp_r));
            n_spdif++;
        end
        if (sp_frame >= 0) begin
            bit cs = sp_frame == 2 || sp_frame == 25 || (rate96 && sp_frame == 27);
            if (b[26] !== cs) err($sformatf("S/PDIF: channel status bit %0d is %b", sp_frame, b[26]));
        end
    endtask

    // ---- the 1-bit streams: their mean over 65536 clocks while the sample stays ----
    task automatic check_dac();
        int nl = 0, nr = 0;
        logic [15:0] l0 = u_out.sl, r0 = u_out.sr;
        repeat (65536) begin
            @(posedge clk);
            nl += int'(dac_l); nr += int'(dac_r);
            if (u_out.sl !== l0 || u_out.sr !== r0) begin err("check_dac: the sample moved"); return; end
        end
        if (nl - (int'($signed(l0)) + 32768) > 2 || nl - (int'($signed(l0)) + 32768) < -2)
            err($sformatf("1-bit stream left: %0d ones in 65536 for the sample %0d", nl, $signed(l0)));
        if (nr - (int'($signed(r0)) + 32768) > 2 || nr - (int'($signed(r0)) + 32768) < -2)
            err($sformatf("1-bit stream right: %0d ones in 65536 for the sample %0d", nr, $signed(r0)));
    endtask

`ifdef DBG
    always @(posedge clk) begin
        if (u_ring.msg) $display("%0t msg ok=%b dif=%b rxw=%0d rxl=%0d rxa=%h | rpos %0d wpos %0d synced %b", $time, u_ring.rx_ok, u_ring.rx_dif, u_ring.rx_wpos, u_ring.rx_len, u_ring.rx_addr, u_ring.rpos, u_ring.wpos, u_ring.synced);
        if (m_rd && !m_busy && n_reads < 3) $display("%0t read addr %h rpos %0d wpos %0d", $time, m_addr, u_ring.rpos, u_ring.wpos);
    end
`endif
    // ---- the scenes ----
    task automatic ticks(input int n);  repeat (n) @(posedge tick); endtask
    // the driver at its pace: an entry every two samples, announced
    task automatic play(input int entries, input int every);
        for (int i = 0; i < entries; i++) begin
            write_entries(1);
            if (i % every == every - 1) announce();
            ticks(2);
        end
        announce();
    endtask
    task automatic drain();
        int n = 0;
        while (exp_rp != ann_wp || u_ring.qn != 0 || u_ring.pend) begin
            ticks(16);
            if (++n > 20000) begin err("the ring does not empty"); break; end
        end
        ticks(8);
    endtask
    bit verbose = 0;
    task automatic note(input string s);
        if (verbose) $display("%0t: %s (%0d samples, %0d entries read, level %0d, errors %0d)", $time, s, n_out, n_reads, u_ring.lvl, errors);
    endtask
    task automatic new_ring(input int unsigned b, input int unsigned l, input int unsigned w);
        base = b; lenu = l; wp = w;
        announce();
        if (!resynced) err("bench: the ring did not change");
        repeat (8) @(posedge clk);
        resynced = 0;
        if (u_ring.rpos !== 16'(w) && u_ring.rpos !== 16'((w + 1) % l)) err("the read position did not jump to the write position");
    endtask
    task automatic bad_message(input int unsigned a, input int unsigned l, input int unsigned w, input int nbits);
        logic [15:0] w0 = u_ring.wpos;
        logic [16:0] l0 = u_ring.r_len;
        logic [28:0] a0 = u_ring.r_addr;
        spi_send(a, l, w, nbits);
        repeat (8) @(posedge clk);
        if (u_ring.wpos !== w0 || u_ring.r_len !== l0 || u_ring.r_addr !== a0)
            err($sformatf("a message that cannot be was taken (%08x %08x %08x, %0d bits)", a, l, w, nbits));
    endtask

    initial begin
        verbose = $test$plusargs("verbose");
        // the select is high from the start; the simulator needs to see it rise for the slave's reset
        spi_ss_n = 0; #1; spi_ss_n = 1;
        repeat (20) @(posedge clk);
        rst = 0;
        ticks(4);
        if (out_l !== 0 || out_r !== 0) err("sound before anything was said");
        check_dac();

        // the first message: what is in the ring already is not played
        known = 0;
        lenu = 65536;
        write_entries(100 + $urandom_range(0, 3000));
        new_ring(32'h2234_5600, 65536, wp);
        ticks(20);
        if (n_reads != 0) err("entries read that were there before the first message");

        note("first message");
        play(1500, 1);
        note("played");
        busy_pct = 80;
        play(500, 3);
        busy_pct = 20;
        // 17.6 KB at once: code 1; the driver goes on
        note("before 17.6 KB");
        write_entries(2200); announce();
        play(2500, 2);
        note("draining");
        drain();
        note("drained");
        if (lvl_max != 1) err($sformatf("level %0d reached, expected 1", lvl_max));
        check_dac();
        // 67 KB: code 2; 133 KB: code 4
        write_entries(8400); announce();
        play(1200, 2);
        if (lvl_max != 2) err($sformatf("level %0d reached, expected 2", lvl_max));
        write_entries(8300); announce();
        play(1200, 2);
        if (lvl_max != 3) err($sformatf("level %0d reached, expected 3", lvl_max));
        drain();
        if (u_ring.lvl != 0) err("the level did not fall to 0 on an empty ring");

        note("volume");
        // the volume
        vol_now = 5'd3;  volume = 5'd3;  ticks(2); play(200, 1);
        vol_now = 5'd15; volume = 5'd15; ticks(2); play(200, 1);
        vol_now = 5'd16; volume = 5'd16; ticks(2); play(200, 1);
        vol_now = 5'd0;  volume = 5'd0;  ticks(2); play(200, 1);

        note("96 kHz");
        // 96 kHz
        rate96 = 1; play(1500, 1);
        rate96 = 0; play(500, 1);

        note("other rings");
        // another ring: small, so that it runs around; odd sizes
        drain();
        new_ring(32'h3F00_0008, 509, 300);
        play(2600, 1);
        new_ring(32'h2100_0000, 65536, 65530);
        play(600, 4);
        // changes while entries are on their way: the memory stopped, so that a read is waiting
        // when the new ring's message ends; what that read brings is of the old ring
        for (int k = 0; k < 12; k++) begin
            drain();
            busy_pct = 100;                          // the memory takes nothing: the next read waits
            write_entries(40); announce();
            wait (u_ring.m_rd);
            new_ring(32'h2A00_0100 + 32'h1000 * k, 1024 - 8 * k, 17 + k);
            if (u_ring.stale || u_ring.m_rd || u_ring.pend) n_stale++;
            busy_pct = 20;
            play(60, 1);
            drain();
        end
        if (n_stale < 4) err($sformatf("bench: only %0d ring changes met a read on its way", n_stale));
        play(700, 1);

        note("bad messages");
        // messages that cannot be, and messages cut short
        bad_message(base, 0, 0, 128);
        bad_message(base, 32'h0008_0008, 64, 128);
        bad_message(base, lenu * 8, lenu * 8, 128);
        bad_message(base, lenu * 8, 32'h8000_0000 + wp * 8, 128);
        bad_message(base + 4096, lenu * 8, wp * 8, 95);
        bad_message(base + 4096, lenu * 8, wp * 8, 64);
        bad_message(base + 4096, lenu * 8, wp * 8, 32);
        bad_message(base + 4096, lenu * 8, wp * 8, 1);
        // a message that goes on behind its sixteen bytes: what follows is not taken for numbers
        spi_tail = {le32(base), le32(lenu * 8), le32(((wp + 5) % lenu) * 8), 32'd0};
        spi_good = 1;
        spi_send(base, lenu * 8, wp * 8, 256);
        spi_good = 0;
        repeat (8) @(posedge clk);
        if (u_ring.wpos !== 16'(wp)) err("numbers taken from behind a message's sixteen bytes");
        spi_tail = '0;
        play(300, 1);

        note("reset");
        // a reset while it plays
        write_entries(30); announce();
        ticks(5);
        @(negedge clk); rst = 1; known = 0;
        repeat (5) @(negedge clk);
        rst = 0;
        ticks(3);
        if (out_l !== 0 || out_r !== 0) err("sound after a reset");
        rd_wait = -1;
        write_entries(77);
        new_ring(base, lenu, wp);
        play(1200, 1);
        note("largest ring");
        // the largest ring there is, all around it once
        new_ring(32'h2000_0000, 65536, 60000);
        repeat (9) begin write_entries(7000); announce(); drain(); end
        play(200, 1);
        drain();
        check_dac();

        foreach (n_shape[k]) if (n_shape[k] < 20) err($sformatf("bench: only %0d messages of shape %0d", n_shape[k], k));
        $display("tb_own_snd: %0d samples (%0d as read, %0d between two frames, %0d held), %0d entries read, %0d messages, %0d I2S and %0d S/PDIF frames, %0d errors",
                 n_out, n_exact, n_mixed, n_held, n_reads, n_msgs, n_i2s, n_spdif, errors);
        $display("tb_own_snd: %0d changes of I2S data or word select, each a clock before the bit clock fell", n_lead);
        if (errors == 0 && n_exact > 10000 && n_mixed > 10000 && n_i2s > 20000 && n_spdif > 20000 && n_lead > 100000) $display("PASS");
        else begin $display("FAIL"); $fatal(1); end
        $finish;
    end
    initial if ($test$plusargs("verbose")) forever begin
        #1ms; $display("%0t: clocks run, tick count %0d, rst %b", $time, n_out, rst);
    end
    initial begin
        #60s;
        $display("FAIL: timeout");
        $fatal(1);
    end
endmodule
