// What is in the shader core's program memory, or in its uniform memory: four banks (SPEC_ES2 §3.3).
//
// An entry of 1, 2 or 4 banks' length is named by its address and length (`key`). Two banks are 0 and 1, or 2 and 3.
// `look` asks for one: four clocks later `known` says whether it is there and `bank` where it is, or where it is to go.
// A place may be written only when no state slot with quads still uses it: `free`. `take` then gives the place to the
// key and to the state slot `slot`. Once `flush` has come nothing is known: memory may change between frames.
module sh_banks #(parameter int KW = 38) (
    input  logic          clk, rst, flush,
    input  logic          look, take,
    input  logic [KW-1:0] key,
    input  logic [1:0]    size,         // 0: one bank, 1: two, 2: four
    input  logic [1:0]    slot,
    input  logic [3:0]    slot_free,    // no quad of the state slot is left
    output logic          known, free,
    output logic [1:0]    bank
);
    logic [KW-1:0] k [4];
    logic [3:0]    valid;               // the bank begins an entry: k is its name
    logic [1:0]    len [4];
    logic [3:0]    used [4];            // banks of each state slot
    logic [1:0]    age [4];             // 0: used last. Each value once
    logic [3:0]    hit, span, span_w;
    logic [1:0]    old, at_hit, at_old;
    logic [2:0]    go;

    function automatic logic [3:0] banks(input logic [1:0] b, input logic [1:0] n);
        return n == 2'd0 ? 4'd1 << b : n == 2'd1 ? (b[1] ? 4'b1100 : 4'b0011) : 4'b1111;
    endfunction

    always_comb begin
        old = 2'd0; at_hit = 2'd0;
        for (int i = 0; i < 4; i++) begin
            if (age[i] == 2'd3) old = 2'(i);
            if (hit[i]) at_hit = 2'(i);
        end
        // two banks: the pair without the one that was used last
        at_old = size == 2'd0 ? old : size == 2'd1 ? {!(age[2] == 2'd0 || age[3] == 2'd0), 1'b0} : 2'd0;
        span = banks(bank, size);
    end

    always_ff @(posedge clk) begin
        go <= rst ? 3'd0 : {go[1:0], look};
        for (int i = 0; i < 4; i++) hit[i] <= valid[i] && k[i] == key;
        if (go[0]) begin known <= |hit; bank <= |hit ? at_hit : at_old; end
        span_w <= span;
        free <= 1'b1;
        for (int s = 0; s < 4; s++) if (|(used[s] & span_w) && !slot_free[s]) free <= 1'b0;
        if (take) begin
            used[slot] <= span;
            for (int i = 0; i < 4; i++) begin
                // what it overlaps is gone, also an entry that only began before it
                if (|(banks(2'(i), len[i]) & span)) valid[i] <= 1'b0;
                // its banks become the youngest; those younger than them before age by as much
                if (span[i]) age[i] <= size == 2'd0 ? 2'd0 : size == 2'd1 ? {1'b0, i[0]} : 2'(i);
                else if (size == 2'd1) age[i] <= {1'b1, age[i] > age[2'(i) ^ 2'd1]};
                else if (age[i] < age[bank]) age[i] <= age[i] + 2'd1;
            end
            valid[bank] <= 1'b1; k[bank] <= key; len[bank] <= size;
        end
        if (flush) valid <= 4'd0;
        if (rst) begin
            valid <= 4'd0;
            for (int i = 0; i < 4; i++) begin used[i] <= 4'd0; age[i] <= 2'(i); len[i] <= 2'd0; end
        end
    end
endmodule
