// A program's own OSD lines (identity level 22): the command processor copies the 928 characters a program wrote at CTRL + 0x3000
// into the framework's string (conf_rom.sv) from character 96 on, at a new number in +0x60 [23:16], and at nothing else.
//   after reset            nothing is copied, whatever an earlier session left in memory: the string is the compiled one
//   a new number           928 characters, each once, in order, while the control words are still polled in between
//   the same number        nothing
//   a number during a copy the copy starts again: the string is the newer text
//   number 0, no tag       nothing: the string stays, the mask follows the tag as before; a 0 does not end a copy
//                          either, and the number taken last stays the one taken
// The memory is busy now and then, as in the other benches of the command processor.
`timescale 1ns/1ps
module tb_osd_lines;
    localparam logic [31:0] CTRL = 32'h3100_0000;
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    int errors = 0, checks = 0;
    task automatic chk(input logic ok, input string what);
        checks++;
        if (!ok) begin errors++; if (errors < 20) $display("FAIL: %s (at %0t)", what, $time); end
    endtask

    // ---- memory: 64-bit words, one read at a time, random wait requests
    logic [63:0] mem [logic [28:0]];
    logic m_rd, m_we, m_busy = 0, m_ready = 0; logic [28:0] m_addr; logic [7:0] m_bcnt, m_be;
    logic [63:0] m_din, m_dout = '0;
    logic [28:0] wa, ra; int wn = 0, rn = 0, rwait = 0, hold = 0;
    int polls = 0;                                   // reads of the control words
    function automatic logic [63:0] rd(input logic [31:0] a);
        return mem.exists(a[31:3]) ? mem[a[31:3]] : 64'd0;
    endfunction
    always @(posedge clk) begin
        if (hold > 0) hold--; else if ($urandom_range(300) == 0) hold = $urandom_range(200);
        m_busy <= hold > 0 || $urandom_range(3) == 0; m_ready <= 1'b0;
        if (m_we && !m_busy) begin
            logic [28:0] a; logic [63:0] x;
            a = (wn == 0) ? m_addr : wa;
            x = rd({a, 3'd0});
            for (int b = 0; b < 8; b++) if (m_be[b]) x[8*b +: 8] = m_din[8*b +: 8];
            mem[a] = x;
            wa = a + 29'd1; wn = (wn == 0) ? int'(m_bcnt) - 1 : wn - 1;
        end
        if (m_rd && !m_busy) begin
            ra = m_addr; rn = int'(m_bcnt); rwait = 9;
            if (m_addr == 29'(CTRL >> 3)) polls++;
        end
        else if (rwait > 0) rwait--;
        else if (rn > 0) begin m_ready <= 1'b1; m_dout <= rd({ra, 3'd0}); ra = ra + 29'd1; rn--; end
    end

    logic        str_we;
    logic [9:0]  str_wa;
    logic [7:0]  str_wd;
    logic [15:0] osd_hide;
    logic        d_valid, fe_req, fe_done = 0, r_start; logic [5:0] frame = '0;
    always @(posedge clk) begin fe_done <= fe_req; frame <= {frame[4:0], r_start}; end
    cmd_proc #(.CTRL(CTRL), .VERSION(32'd22), .IFACE(16'd22), .POLL(64), .POLL_BUSY(64)) u (.clk, .rst,
        .m_rd, .m_we, .m_addr, .m_bcnt, .m_din, .m_be, .m_busy, .m_dout, .m_dout_ready(m_ready),
        .r_start, .r_desc(), .r_done(frame[5]), .r_bad(1'b0), .r_cycles(32'd0),
        .v_we(), .v_i(), .v_w(), .v_start(), .v_w0(), .v_vsize(), .v_done(1'b0),
        .d_valid, .d_ready(1'b1), .d_vbase(), .d_count(), .d_ibase(), .d_fmt(),
        .x_flags(), .x_fmt(), .x_comps(), .x_sx0(), .x_sy0(), .x_sx1(), .x_sy1(), .x_cull(), .x_pof(), .x_pou(), .x_fbw(), .x_fbh(),
        .x_state(), .f_idle(1'b1), .s_idle(1'b1), .b_idle(1'b1), .bin_base(), .bin_lines(), .tiles_x(), .tiles_y(),
        .clr_valid(), .clr_ready(1'b1), .clr_x0(), .clr_y0(), .clr_x1(), .clr_y1(), .clr_mask(), .clr_state(),
        .fe_req, .fe_done, .table_base(32'd0), .b_overflow(1'b0), .b_ovf_clear(), .st_stall(32'd0), .st_underrun(16'd0),
        .st_held(16'd0), .frame_fb(), .fb_hold(1'b0), .fb_waited(), .in_order(), .alive(), .analog_h(), .analog_v(),
        .analog_mix(), .analog_set(), .wait_max(), .osd_hide, .hold_v(), .hold_m(), .str_we, .str_wa, .str_wd,
        .scan_cfg(), .frame_busy());

    // ---- the framework's string, read as main reads it: a character two clocks after its address
    logic [9:0] s_addr = 10'd0;
    logic [7:0] s_q;
    conf_rom #(.HEX("cfgstr.hex")) u_str (.clk, .addr(s_addr), .q(s_q), .we(str_we), .wa(str_wa), .wd(str_wd));
    logic [7:0] ref_s [0:1023];
    initial $readmemh("cfgstr.hex", ref_s);

    // ---- what the copy did
    int nwr = 0, next_a = 96, out_of_order = 0;
    always @(posedge clk) if (str_we) begin
        nwr++;
        if (int'(str_wa) != next_a) out_of_order++;
        next_a = (str_wa == 10'd1023) ? 96 : int'(str_wa) + 1;
    end

    task automatic text(input int seed);             // 928 characters with rubbish above them in each word
        for (int i = 0; i < 928; i++)
            mem[29'((CTRL + 32'h3000) >> 3) + 29'(i)] = {56'($urandom) << 8, 32'($urandom)} & ~64'hFF
                | 64'((i == 831) ? 0 : 32 + (i * 7 + seed * 13 + $urandom_range(3)) % 95);
    endtask
    task automatic expect_text();                    // the string is the compiled part and the text in memory
        for (int i = 0; i < 1024; i++) begin
            logic [7:0] want;
            @(posedge clk); s_addr <= 10'(i);
            @(posedge clk); @(posedge clk); @(posedge clk);
            want = (i < 96) ? ref_s[i] : mem[29'((CTRL + 32'h3000) >> 3) + 29'(i - 96)][7:0];
            chk(s_q == want, $sformatf("character %0d is %02x, not %02x", i, s_q, want));
        end
    endtask
    task automatic expect_file();
        for (int i = 0; i < 1024; i++) begin
            @(posedge clk); s_addr <= 10'(i);
            @(posedge clk); @(posedge clk); @(posedge clk);
            chk(s_q == ref_s[i], $sformatf("character %0d is the compiled one", i));
        end
    endtask
    task automatic word60(input logic [31:0] tag, input logic [7:0] gen, input logic [15:0] mask);
        mem[29'((CTRL + 32'h60) >> 3)] = {tag, 8'd0, gen, mask};
    endtask
    task automatic polls_more(input int n);
        int p0;
        p0 = polls;
        while (polls < p0 + n) @(posedge clk);
        repeat (40) @(posedge clk);
    endtask
    task automatic copy_done(input int n0, input int more);
        int t;
        t = 0;
        while (nwr < n0 + more && t < 400000) begin @(posedge clk); t++; end
        repeat (400) @(posedge clk);
    endtask

    initial begin
        int n0, p0;
        // an earlier session's text and number are still in memory when the core starts
        text(1);
        word60(32'h4544_4948, 8'd7, 16'h0003);
        repeat (20) @(posedge clk); #1; rst = 0;      // start values as the other benches of the core: not random
        polls_more(30);
        chk(nwr == 0, "nothing is copied after reset");
        chk(rd(CTRL + 32'h60) == 64'd0, "the core wrote 0 to +0x60 after reset");
        chk(rd(CTRL + 32'hC0) == 64'h5244_4E50_0016_0016, "the interface level at +0xC0: the tag, the level, 22");
        chk(osd_hide == 16'd0, "no line hidden after reset");
        expect_file();

        // a program's lines
        text(2);
        n0 = nwr; p0 = polls;
        word60(32'h4544_4948, 8'd1, 16'h0003);
        copy_done(n0, 928);
        chk(nwr == n0 + 928, $sformatf("928 characters copied (%0d)", nwr - n0));
        chk(out_of_order == 0, "in order from character 96 to 1023");
        chk(polls - p0 >= 50, $sformatf("the control words are polled between the groups (%0d polls)", polls - p0));
        chk(osd_hide == 16'h0003, "the mask is taken as before");
        expect_text();
        polls_more(40);
        chk(nwr == n0 + 928, "the same number: nothing more");

        // other lines
        text(3);
        n0 = nwr;
        word60(32'h4544_4948, 8'd2, 16'h0001);
        copy_done(n0, 928);
        chk(nwr == n0 + 928 && out_of_order == 0, "a new number: 928 characters again");
        expect_text();

        // a new number during a copy
        text(4);
        n0 = nwr;
        word60(32'h4544_4948, 8'd3, 16'h0001);
        while (nwr < n0 + 300) @(posedge clk);
        text(5);
        word60(32'h4544_4948, 8'd4, 16'h0001);
        copy_done(n0, 300 + 928);
        polls_more(60);
        chk(nwr >= n0 + 300 + 928 && nwr <= n0 + 320 + 928 + 16, $sformatf("the copy started again (%0d characters)", nwr - n0));
        expect_text();

        // number 0, and no tag
        n0 = nwr;
        word60(32'h4544_4948, 8'd0, 16'h0001);
        polls_more(40);
        chk(nwr == n0, "number 0: nothing copied");
        expect_text();
        word60(32'h1234_5678, 8'd9, 16'h00FF);
        polls_more(40);
        chk(nwr == n0 && osd_hide == 16'd0, "no tag: nothing copied, nothing hidden");
        word60(32'h4544_4948, 8'd0, 16'h0002);
        polls_more(40);
        chk(nwr == n0 && osd_hide == 16'h0002, "the tag again with number 0: the mask alone");
        expect_text();

        // number 0 is no number: one who writes the mask alone (the word's lower half, [23:16] zero) changes
        // nothing of the lines, neither between two texts nor during a copy
        word60(32'h4544_4948, 8'd4, 16'h0002);
        polls_more(40);
        chk(nwr == n0, "the number taken last, after a 0: nothing copied");
        text(6);
        n0 = nwr;
        word60(32'h4544_4948, 8'd5, 16'h0001);
        while (nwr < n0 + 300) @(posedge clk);
        word60(32'h4544_4948, 8'd0, 16'h0003);
        copy_done(n0, 928);
        polls_more(60);
        chk(nwr == n0 + 928 && osd_hide == 16'h0003, $sformatf("a 0 during a copy: the copy goes on to its end (%0d characters)", nwr - n0));
        expect_text();
        word60(32'h4544_4948, 8'd5, 16'h0003);
        polls_more(40);
        chk(nwr == n0 + 928, "and its number is still the one taken");

        $display("tb_osd_lines: %0d checks, %0d errors", checks, errors);
        if (errors == 0) $display("PASS"); else $display("FAILED");
        $finish;
    end
    initial begin #400ms; $display("FAILED: timeout"); $finish; end
endmodule
