// snd_out.sv - The three sound outputs (doc/FRAMEWORK_INTERFACE.md section 10.1)
//
// A stereo stream of 16-bit signed samples, at 48 kHz or 96 kHz, on
//
//   I2S, for the HDMI transmitter and an I/O board's DAC: 32 bit clocks a frame, the word select
//   low for the left channel, each word's top bit one bit clock after the word select's edge, the
//   data and the word select changing one clock before the bit clock falls (as MiSTer's i2s.v,
//   whose bit clock follows its own toggle a clock late): 40.7 ns between the edges, where on the
//   same clock the three adjacent pins switched at once and the DAC of an I/O board (MiSTer Pi's
//   AV board, the A/V Pro 9.2) played static with the sound (core 1.6.1), or nothing (1.6.0);
//   S/PDIF, the consumer format: two subframes a frame, each a preamble and 28 bits in
//   biphase-mark code (the sample in the 16 bits below "valid", "user", "channel status" and
//   the parity), 192 frames a block, the channel status saying "copy allowed" and the rate;
//   one pin a channel with a 1-bit stream whose mean is the sample (made unsigned by turning
//   its top bit), for the board's low-pass.
//
// The clock is the audio clock, 24.576 MHz: 512 clocks a sample at 48 kHz. `tick` says where
// a 48 kHz sample begins; whoever makes the samples changes in_l, in_r soon after it (within
// 200 clocks) and keeps them. At 96 kHz each is sent twice.

module snd_out (
    input  logic        clk,
    input  logic        rate96,                      // any clock, steady
    input  logic [15:0] in_l, in_r,
    output logic        tick,
    output logic        i2s_bclk, i2s_lrclk, i2s_data,
    output logic        spdif,
    output logic        dac_l, dac_r
);
    logic [8:0]  c;                                  // the clock in the 48 kHz sample
    logic [1:0]  r96;
    logic [15:0] sl, sr;                             // the sample being sent
    initial begin c = 9'd0; spdif = 1'b0; end

    wire        fast  = r96[1];
    wire [8:0]  cf    = fast ? {c[7:0], 1'b0} : c;   // the clock in the frame, as if at 48 kHz
    wire        first = cf == 9'd0;                  // a frame's first clock

    // ---- I2S: a bit slot is 16 clocks of cf ----
    logic [30:0] ish;
    wire  [4:0]  islot = cf[8:4];
    wire         inew  = cf[3:0] == 4'd0;            // a slot's first clock

    // ---- S/PDIF: a half cell is 4 clocks of cf, 64 of them a subframe ----
    logic [7:0]  fr;                                 // the frame in its block of 192
    wire         sub   = cf[8];                      // 0 left, 1 right
    wire  [5:0]  hh    = cf[7:2];
    wire         hnew  = cf[1:0] == 2'd0;
    wire  [4:0]  sslot = hh[5:1];
    wire  [15:0] ss    = sub ? sr : sl;
    wire         cs    = fr == 8'd2 || fr == 8'd25 || (fast && fr == 8'd27);
    logic        sbit, strans;
    logic [7:0]  pre;                                // a preamble's level changes, first at [7]
    always_comb begin
        case (sslot)
        5'd28, 5'd29: sbit = 1'b0;                   // valid, no user data
        5'd30:        sbit = cs;
        5'd31:        sbit = ^ss ^ cs;               // even parity
        default:      sbit = (sslot >= 5'd12) ? ss[sslot[3:0] - 4'd12] : 1'b0;
        endcase
        pre = sub ? 8'b1001_0110 : (fr == 8'd0) ? 8'b1001_1100 : 8'b1001_0011;
        if (hh < 6'd8)   strans = pre[3'd7 - hh[2:0]];
        else if (!hh[0]) strans = 1'b1;              // every bit begins with a change
        else             strans = sbit;              // and a 1 has one in its middle
    end

    // ---- the 1-bit streams ----
    logic [16:0] al, ar;
    logic        bclk_q;                             // the bit clock a clock before it goes out

    always_ff @(posedge clk) begin
        r96  <= {r96[0], rate96};
        c    <= c + 9'd1;
        tick <= c == 9'd511;

        if (first) begin
            sl <= in_l;
            sr <= in_r;
            fr <= (fr >= 8'd191) ? 8'd0 : fr + 8'd1;
        end

        bclk_q    <= cf[3];
        i2s_bclk  <= bclk_q;                         // a clock after the data and the word select
        i2s_lrclk <= cf[8];
        if (inew) begin
            if (islot == 5'd1) begin
                ish      <= {sl[14:0], sr};
                i2s_data <= sl[15];
            end else begin
                ish      <= {ish[29:0], 1'b0};
                i2s_data <= ish[30];
            end
        end
        if (hnew) spdif <= spdif ^ strans;

        al <= {1'b0, al[15:0]} + {1'b0, ~sl[15], sl[14:0]};
        ar <= {1'b0, ar[15:0]} + {1'b0, ~sr[15], sr[14:0]};
        dac_l <= al[16];
        dac_r <= ar[16];
    end
endmodule
