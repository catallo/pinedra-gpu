module tb_es2_request;
    localparam int N = 40000;                   // quads
    logic clk = 0; always #5 clk = ~clk;
    logic [198:0] in [0:2*N-1]; logic [188:0] want [0:3*N-1]; logic [31:0] cb [0:0];
    logic rst = 1, tq_v = 0, tq_rdy, tq_row, tq_bias, room = 1, out_v, out_step, out_row; logic [31:0] cube;
    logic [1:0] tq_slot, out_slot; logic [2:0] tq_samp, out_samp; logic [1:0][95:0] tq_c;
    logic signed [32:0] out_s [2], out_t [2]; logic [2:0] out_face [2]; logic signed [21:0] out_bias [2];
    tex_request d (.*);
    logic [188:0] got; int bad = 0, nout = 0, i = 0, cyc = 0, cubes = 0, steps = 0;
    always_comb begin
        got = {out_step, out_row, out_slot, out_samp, out_s[0], out_t[0], out_face[0], out_bias[0], out_s[1], out_t[1], out_face[1], out_bias[1]};
        // of a step only s of pixel 0 counts
        if (out_step) got = {1'b1, 1'b0, out_slot, out_samp, out_s[0], 149'd0};
    end
    always @(posedge clk) begin
        cyc <= cyc + 1;
        if (out_v) begin
            if (got !== want[nout]) begin
                if (bad < 8) $display("row %0d: want %h got %h", nout, want[nout], got);
                bad++;
            end
            if (out_step) steps++;
            if (!out_step && !out_row && cube[{out_slot, out_samp}]) cubes++;
            nout++;
        end
    end
    initial begin
        $readmemh("in.hex", in); $readmemh("out.hex", want); $readmemh("cube.hex", cb); cube = cb[0];
        repeat (4) @(posedge clk); #1; rst = 0;
        while (i < 2 * N) begin
            tq_v = $urandom_range(7) != 0; room = $urandom_range(7) != 0;
            {tq_row, tq_slot, tq_samp, tq_bias, tq_c} = in[i];
            @(negedge clk); if (tq_v && tq_rdy) i++;
            @(posedge clk); #1;
        end
        tq_v = 0; repeat (100) @(posedge clk);
        if (nout < 2 * N || nout != 2 * N + steps) begin $display("%0d rows, %0d steps", nout, steps); bad++; end
        $display("request: %0d quads, %0d on cube maps, %0d of them on several faces, %0d clocks, %0d wrong", N, cubes, steps, cyc, bad);
        if (bad != 0) $fatal; $finish;
    end
endmodule
