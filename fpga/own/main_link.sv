// main_link.sv - The word bus between MiSTer's main program and the FPGA
// (doc/FRAMEWORK_INTERFACE.md section 1)
//
// Main talks through the HPS's two general-purpose words. OUT carries a data word, a clock bit
// and three select lines; IN carries the answer and an acknowledge. Neither is clocked by
// anything the FPGA sees, and the bits of each travel over wires of different lengths, so:
//
//   - every bit of OUT goes through two flip-flops, and the clock bit through two more: when its
//     rising edge is seen here, data and selects have been steady behind their two flip-flops
//     for a clock or more, whichever of them main changed with the clock;
//   - the answer is on IN a clock before the acknowledge, so a read of IN that finds the
//     acknowledge finds the whole answer with it.
//
// A word's way, in clocks from the one that sees the edge (T0):
//
//   T1  stb with word and the selects; for the control target ctl_stb with ctl_cmd, ctl_idx
//   T4  the parts' answers are taken: a part registers its answer by then and keeps it
//   T6  the answer is on IN
//   T7  the acknowledge is on IN, unless `hold` keeps it back; it falls once main has lowered
//       the clock bit
//
// A rising edge gives one stb however long main keeps the clock bit up.
//
// A transaction is everything between a target's select going active and inactive. For the
// control target the link counts it: ctl_cmd is its first word, ctl_idx the number of the word
// at hand (0 the command, staying at 2047), ctl_end one clock when the select is released after
// at least one word. The other targets get stb and their select and count for themselves.
//
// While OUT bit 31 is 0, IN shows the identity word instead (IN is the one output here that is
// not a register: main must find that word, or a status without an acknowledge, before the
// clock runs). Bits 31:30 are also main's reset request for the core: the code 1 sets it, the
// code 2 coming after the code 0 clears it. A code counts once two samples running show it, so
// the two bits may arrive a little apart: a change from 1 to 2 is never taken for one by way
// of 0. The request is set when the FPGA has been loaded and whenever the HPS is in reset
// (hps_rst): the core waits until main, once started, has shown the code 0 and then 2 (which
// is how it reads the identity word). A code 2 left on OUT from before does not count.
//
// `rst` is for the time the clock cannot be trusted yet (the PLL not locked). It is not the
// core's reset: this link is what releases that one. A word main began meanwhile is not lost:
// its clock bit is still up when `rst` ends and gives its stb then.

module main_link #(
    parameter logic [7:0] CORE_TYPE = 8'hA4          // an ordinary core
) (
    input  logic        clk,
    input  logic        rst,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] gp_out,                      // the HPS's word to the FPGA: plain wires
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [31:0] gp_in,                       // and the one it reads

    output logic        stb,                         // a word, for one clock
    output logic [15:0] word,                        // kept until the next
    output logic        sel_file, sel_ctl, sel_osd_hdmi, sel_osd_analog,

    output logic        ctl_stb,                     // a word of a control transaction
    output logic [15:0] ctl_cmd,
    output logic [10:0] ctl_idx,
    output logic        ctl_end,

    input  logic [15:0] ans_sys, ans_core,           // the two parts' answers, 0 for "nothing"
    input  logic        hold,                        // keep the acknowledge back

    input  logic        btn_osd, btn_user,           // IN bits 29, 30
    input  logic        sw_dio,                      // IN bit 28
    input  logic        hps_rst,                     // the HPS is in reset (in this clock)
    output logic        rst_req,                     // main's reset request for the core
    output logic        led_req                      // main's LED request (OUT bit 29)
);
    localparam logic [31:0] IDENT = {24'h5CA623, CORE_TYPE};

    // OUT's bits in use, through two flip-flops: [15:0] data, [16] the clock bit (OUT 17),
    // [19:17] the selects S0, S1, S2 (OUT 18 to 20), [20] the LED request (29), [22:21] the
    // reset code (31:30)
    logic [22:0] o1, o2;
    always_ff @(posedge clk) begin
        o1 <= {gp_out[31:29], gp_out[20:17], gp_out[15:0]};
        o2 <= o1;
    end
    wire [15:0] o_data = o2[15:0];
    wire        o_ck   = o2[16];
    wire        o_s0   = o2[17];
    wire        o_s1   = o2[18];
    wire        o_s2   = o2[19];
    wire [1:0]  o_code = o2[22:21];
    wire        now_ctl = ~o_s1 & o_s2;

    logic        c3, c4, c5;                         // the clock bit, behind the data
    wire         rise = c4 & ~c5;
    logic [4:0]  ph;                                 // ph[n]: T(n+1) of the word at hand
    logic        ctl_open;                           // a control transaction has had its command
    logic [15:0] data_q;
    logic        armed;                              // the answer is on IN: the acknowledge may follow

    always_ff @(posedge clk) begin
        c3 <= o_ck;
        c4 <= c3;
        c5 <= c4;
        ph <= {ph[3:0], rise};

        stb <= rise;
        if (rise) word <= o_data;
        sel_file       <= ~o_s1 & o_s0;
        sel_ctl        <= now_ctl;
        sel_osd_hdmi   <= o_s1 & ~o_s0;
        sel_osd_analog <= o_s1 & ~o_s2;

        ctl_stb <= rise & now_ctl;
        ctl_end <= 1'b0;
        if (rise && now_ctl) begin
            ctl_open <= 1'b1;
            if (!ctl_open) begin
                ctl_cmd <= o_data;
                ctl_idx <= 11'd0;
            end else if (ctl_idx != 11'h7FF)
                ctl_idx <= ctl_idx + 11'd1;
        end
        if (!now_ctl && ctl_open) begin
            ctl_open <= 1'b0;
            ctl_end  <= 1'b1;
        end

        if (ph[3]) data_q <= sel_ctl ? (ans_sys | ans_core) : 16'd0;
        if (ph[4]) armed <= 1'b1;
        if (!c4)   armed <= 1'b0;

        if (rst) begin
            c3 <= 1'b0; c4 <= 1'b0; c5 <= 1'b0;
            ph <= 5'd0;
            stb <= 1'b0;
            ctl_stb <= 1'b0; ctl_end <= 1'b0; ctl_open <= 1'b0;
            armed <= 1'b0;
        end
    end

    // IN. OUT bit 31 chooses as it comes, with no clock in the way: the identity word is there
    // from the first moment, and so is a status without an acknowledge, whatever the clock does.
    logic [31:0] status;
    always_ff @(posedge clk)
        status <= {1'b0, btn_user, btn_osd, sw_dio, 8'd0, 2'd1, armed & c4 & ~hold, 1'b0, data_q};
    assign gp_in = gp_out[31] ? status : IDENT;

    // the reset request and the LED request
    logic [1:0] code_d, code_acc;                    // the code a clock ago, the last one that counted
    always_ff @(posedge clk) begin
        led_req <= o2[20];
        code_d <= o_code;
        if (o_code == code_d && code_d != code_acc) begin
            code_acc <= code_d;
            if (code_d == 2'd1) rst_req <= 1'b1;
            if (code_d == 2'd2 && code_acc == 2'd0) rst_req <= 1'b0;
        end
        if (rst || hps_rst) begin
            code_acc <= 2'd1;                        // as after main's own request: 0, then 2 ends it
            rst_req  <= 1'b1;
        end
    end
endmodule
