// depth_copy.sv - The tile buffers' depth as the quad walker's early depth
// test reads it (SPEC §9.10.8, TIMING.md §3.4): per pixel the deepest of its
// samples (sample 0 alone without MSAA) and the generation of the tile that
// wrote it, beside the lanes' banks.
//
// Every write of a lane's banks (pixels, tile loads, clears, the frame's
// invalidation) is mirrored: the lane's registered write, the deepest sample
// in two stages (pairs, then the pair maxima), the entry three clocks after
// the lane's own. Four banks, one per
// lane and pixel row parity, so the four pixels of a quad are read at one
// address {buffer, quad row, quad column}; bank {row parity, lane} is pixel
// 2 * row parity + lane of the quad (quad_coverage's pixel order).
//
// A read is the copy as it stands: pixels in flight behind the walker have
// not written it yet, and a read in the clock of a write sees the old entry.
// Both are older, never shallower, values as long as every write in between
// can only lower the depth (the walker's caller turns the test off in a tile
// where a depth function could raise it); a write of the direct path (load,
// clear) is reported by `dpend` until it is in, and no record starts meanwhile.

module depth_copy #(parameter int BW = 1) (  // bits of a buffer's number
    input  logic        clk,
    input  logic        rst,
    input  logic        msaa,               // four samples per pixel; else sample 0 alone
    // ---- the lanes' bank writes ----
    input  logic        zw_v [2],
    input  logic        zw_px [2],          // a pixel's write (else the direct path)
    input  logic [BW+8:0] zw_addr [2],      // {buffer, row, pixel pair}
    input  logic [127:0] zw_zs [2],         // per sample {stencil, depth}
    input  logic [9:0]  zw_gen [2],
    output logic        dpend,              // a direct write is not in the copy yet
    // ---- read: the address is taken at the clock edge, the entries follow in the next clock ----
    input  logic [BW+7:0] ra,                 // {buffer, quad row, quad column}
    output logic [9:0]  rd_gen [4],
    output logic [23:0] rd_z [4]
);
    function automatic logic [23:0] zmax2(input logic [23:0] a, input logic [23:0] b);
        return (a > b) ? a : b;
    endfunction

    // the deepest sample of each lane's write: the larger of each pair, then of the two
    logic        p_v [2], p_px [2], p_row [2], w_v [2], w_px [2], w_row [2];
    logic [BW+7:0] p_a [2], w_a [2];
    logic [9:0]  p_g [2], w_g [2];
    logic [23:0] p_z01 [2], p_z23 [2], w_z [2];
    always_ff @(posedge clk) begin
        for (int l = 0; l < 2; l++) begin
            logic [23:0] z0, z1, z2, z3;
            z0 = zw_zs[l][23:0]; z1 = zw_zs[l][55:32]; z2 = zw_zs[l][87:64]; z3 = zw_zs[l][119:96];
            p_v[l]   <= zw_v[l];
            p_px[l]  <= zw_px[l];
            p_row[l] <= zw_addr[l][4];
            p_a[l]   <= {zw_addr[l][BW+8:9], zw_addr[l][8:5], zw_addr[l][3:0]};
            p_g[l]   <= zw_gen[l];
            p_z01[l] <= msaa ? zmax2(z0, z1) : z0;
            p_z23[l] <= msaa ? zmax2(z2, z3) : 24'd0;
            w_v[l] <= p_v[l]; w_px[l] <= p_px[l]; w_row[l] <= p_row[l]; w_a[l] <= p_a[l]; w_g[l] <= p_g[l];
            w_z[l] <= zmax2(p_z01[l], p_z23[l]);
        end
        if (rst) begin p_v[0] <= 1'b0; p_v[1] <= 1'b0; w_v[0] <= 1'b0; w_v[1] <= 1'b0; end
    end
    assign dpend = (zw_v[0] && !zw_px[0]) || (zw_v[1] && !zw_px[1]) || (p_v[0] && !p_px[0]) || (p_v[1] && !p_px[1]) ||
                   (w_v[0] && !w_px[0]) || (w_v[1] && !w_px[1]);

    // banks: written and read in one block, so a read of the entry being written sees the old one
    genvar r, l;
    generate
        for (r = 0; r < 2; r++) begin : g_row
            for (l = 0; l < 2; l++) begin : g_lane
                logic [33:0] mem [256 << BW];
                logic [33:0] q;
                always_ff @(posedge clk) begin
                    if (w_v[l] && w_row[l] == r[0]) mem[w_a[l]] <= {w_g[l], w_z[l]};
                    q <= mem[ra];
                end
                assign rd_gen[2*r + l] = q[33:24];
                assign rd_z[2*r + l]   = q[23:0];
            end
        end
    endgenerate
endmodule
