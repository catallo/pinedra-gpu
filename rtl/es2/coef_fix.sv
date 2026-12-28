// A plane's coefficient from binary32 to fixed point (SPEC §9.3.7), in front of the renderer: a record keeps the binary32,
// which is a third shorter (SPEC_ES2 §4). 8 fraction bits for Z, 31 for the rest; halves to even, saturated.
// Two registers; `c` is what the caller's register takes, three clocks after `v`
module coef_fix (
    input  logic        clk,
    input  logic [31:0] v,
    input  logic        z,
    output logic signed [47:0] c
);
    logic q1_s, q1_zero, q1_inf, q2_s, q2_sat, q2_g, q2_st; logic [23:0] q1_m; logic signed [10:0] q1_sh, k;
    logic [46:0] q2_mag; logic [71:0] win; logic inc; logic [47:0] x;
    always_comb begin
        k = q1_sh + 11'sd25;
        win = q1_zero || k < 11'sd0 ? 72'd0 : {48'd0, q1_m} << k[5:0];
        inc = q2_g & (q2_st | q2_mag[0]);
        x = q2_s ? ~{1'b0, q2_mag} : {1'b0, q2_mag};
        c = q2_sat ? {q2_s, {47{!q2_s}}} : x + {47'd0, q2_s ^ inc};
    end
    always_ff @(posedge clk) begin
        q1_s <= v[31]; q1_zero <= v[30:23] == 8'd0; q1_inf <= v[30:23] == 8'hFF; q1_m <= {1'b1, v[22:0]};
        q1_sh <= $signed({3'b000, v[30:23]}) - 11'sd150 + (z ? 11'sd8 : 11'sd31);
        q2_s <= q1_s;
        q2_sat <= !q1_zero && (q1_inf || q1_sh >= 11'sd24);
        q2_mag <= win[71:25]; q2_g <= win[24]; q2_st <= |win[23:0] || (!q1_zero && k < 11'sd0);
    end
endmodule
