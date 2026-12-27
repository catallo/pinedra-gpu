// SPDX-License-Identifier: GPL-3.0-or-later
//
// Konami Hornet's CG board for gradius4: ADSP-21062 and Voodoo 1 with the glue between them, from
// MAME's hornet.cpp and konppc.cpp, and the picture (hornet_video.sv: the Voodoo's displayed buffer
// under the K037122 tilemap). The PPC403GA and everything only it reaches (work RAM, ROMs, inputs,
// M48T58, K056800) are outside, on the ARM: what the PPC writes to the CG board comes in on the host
// port, and what it reads goes out as status (docs/HOST_PORT.md).
//
// Memories too large for block RAM are outside, on request/acknowledge ports, 32-bit words:
//   port A (host):  K037122 character RAM, write only
//   port B (SHARC): RAM at 0x500000, RAM at 0x1400000, CG ROM
//   port C (video): K037122 character RAM, read only
//   port S (video): the Voodoo's frame buffer, read only, for the displayed picture
// a_req/b_req are held until a_ack/b_ack; data with the acknowledge. The Voodoo's six Avalon
// masters are passed through (v_*). Block RAM here: shared RAM (128 KB, hornet_shram), K037122 SRAM
// (96 KB), K033906 (1 KB).
//
// Clocks: clk is clk_sys; the Voodoo runs every clock (the ratio to the real clock is not
// modelled). The SHARC runs on clk_dsp: its shared-RAM port is on that clock, and its other accesses
// cross to the board's decode here through a command FIFO (writes answered as they are queued, reads
// when the board has answered them).
//
// Video timing comes from the Voodoo's hSync/vSync/backPorch/videoDimensions registers, taken
// from the SHARC's writes to them, as MAME's recompute_video_timing does (voodoo.cpp:2746): a
// frame is vSync.off + vSync.on lines; vertical blank runs from line vSync.off to line 0
// (vblank_start/vblank_stop, voodoo.cpp:2545-2603). The line rate is MAME's pick of 15.75 or
// 25 kHz (HACKS.md).

module hornet_board #(
    parameter RECIP_HEX = "rtl/raster/vraster_recip.hex"   // vraster's seed ROM, from the project
) (
    input  logic        clk,
    input  logic        clk_dsp,       // the SHARC's clock (asynchronous to clk; hornet_cdc)
    input  logic        reset,

    // host port, writes: taken in order, one a clock at most, when hw_valid && hw_ready
    input  logic        hw_valid,
    output logic        hw_ready,
    input  logic [2:0]  hw_sel,        // 0 shared RAM (the host's bank), 1 comm, 2 K037122 register,
                                       // 3 K037122 SRAM, 4 character RAM (the bank in register 0x30)
    input  logic [15:0] hw_addr,       // word address in the target's window
    input  logic [3:0]  hw_be,         // hw_be[3] = bits 31:24 (the PPC's byte 0)
    input  logic [31:0] hw_wdata,
    // host port, shared RAM reads (the host's bank): data with hr_rvalid, the clock after the read is
    // taken. A read sees the writes taken before it.
    input  logic        hr_valid,
    output logic        hr_ready,
    input  logic [13:0] hr_addr,
    output logic        hr_rvalid,
    output logic [31:0] hr_rdata,
    // status to the host
    output logic [31:0] st_comm,       // 0x780C0000 as the PPC reads it: comm_sharc[0], dsp_state in 23:16
    output logic [15:0] st_dsp_wr,     // the SHARC's writes of comm_sharc[0] since reset
    output logic [15:0] st_vblanks,    // vblanks started since reset (the PPC's IRQ0)
    output logic [15:0] st_swaps,      // swapbufferCMDs the Voodoo was given since reset

    // port A: character RAM writes (word address)
    output logic        a_req,
    output logic [18:0] a_addr,
    output logic [3:0]  a_be,          // a_be[3] = bits 31:24
    output logic [31:0] a_wdata,
    input  logic        a_ack,

    // port B: SHARC memories (word address: 0 RAM 0x500000, 1 RAM 0x1400000, 2-5 CG ROM)
    output logic        b_req,
    output logic        b_we,
    output logic [22:0] b_addr,
    output logic [31:0] b_wdata,
    output logic [2:0]  b_left,         // a line read: its words still to come after this one
    input  logic        b_ack,
    input  logic [31:0] b_rdata,

    // port C: K037122 character RAM reads, a tile row of four words (word address as port A,
    // 4-aligned; word k of the row in c_rdata[32k+31:32k])
    output logic        c_req,
    output logic [18:0] c_addr,
    input  logic        c_ack,
    input  logic [127:0] c_rdata,

    // port S: Voodoo frame-buffer reads, an Avalon-MM read master (bursts; byte address of a
    // 32-bit word, relative to the frame buffer as the v_* ports' offsets)
    output logic        s_read,
    output logic [25:0] s_addr,
    output logic [10:0] s_burst,
    input  logic        s_waitn,
    input  logic        s_rvalid,
    input  logic [31:0] s_rdata,
    input  logic [31:0] s_rdata_hi,

    // picture: 512 x videoDimensions.y, a pixel every 4 clocks (25 kHz lines) or 5 (15.75 kHz)
    output logic        vid_ce,
    output logic        vid_de,
    output logic [9:0]  vid_x, vid_y,
    output logic [7:0]  vid_r, vid_g, vid_b,
    output logic        vid_hb, vid_vb, vid_hs, vid_vs,
    output logic        vid_overrun,

    // Voodoo memory masters (vraster's Avalon ports)
    output logic        v_fbw_read, v_fbw_write, v_fbcw_read, v_fbcw_write, v_fbaw_read, v_fbaw_write,
    output logic        v_fbcr_read, v_fbcr_write, v_fbar_read, v_fbar_write, v_tex_read, v_tex_write,
    input  logic        v_fbw_waitn, v_fbcw_waitn, v_fbaw_waitn, v_fbcr_waitn, v_fbar_waitn, v_tex_waitn,
    output logic [31:0] v_fbw_addr, v_fbcw_addr, v_fbaw_addr, v_fbcr_addr, v_fbar_addr, v_tex_addr,
    output logic [10:0] v_fbw_burst, v_fbcw_burst, v_fbaw_burst, v_fbcr_burst, v_fbar_burst, v_tex_burst,
    output logic [3:0]  v_fbw_be, v_fbcw_be, v_fbaw_be, v_fbcr_be, v_fbar_be, v_tex_be,
    output logic [31:0] v_fbw_wdata, v_fbcw_wdata, v_fbaw_wdata, v_fbcr_wdata, v_fbar_wdata, v_tex_wdata,
    // wide masters (hornet_ddr3 WIDE): the beat's odd word beside wdata/be
    output logic [31:0] v_fbw_wdata_hi, v_fbcw_wdata_hi, v_fbaw_wdata_hi, v_mf_wdata_hi,
    output logic [3:0]  v_fbw_be_hi, v_fbcw_be_hi, v_fbaw_be_hi, v_mf_be_hi,
    input  logic [31:0] v_fbcr_rdata_hi, v_fbar_rdata_hi, v_mf_rdata_hi,
    output logic        v_fbcr_rready, v_fbar_rready, v_tex_rready,  // read data may come the next clock
    input  logic [31:0] v_tex_rdata_hi,
    output logic [31:0] v_tex_wdata_hi,
    output logic [3:0]  v_tex_be_hi,
    input  logic        v_fbw_rvalid, v_fbcw_rvalid, v_fbaw_rvalid, v_fbcr_rvalid, v_fbar_rvalid, v_tex_rvalid,
    input  logic [31:0] v_fbw_rdata, v_fbcw_rdata, v_fbaw_rdata, v_fbcr_rdata, v_fbar_rdata, v_tex_rdata,
    // ... and its memory FIFO's ring (vraster io_memFifo)
    output logic        v_mf_read, v_mf_write,
    input  logic        v_mf_waitn,
    output logic [31:0] v_mf_addr,
    output logic [10:0] v_mf_burst,
    output logic [3:0]  v_mf_be,
    output logic [31:0] v_mf_wdata,
    input  logic        v_mf_rvalid,
    input  logic [31:0] v_mf_rdata,

    // video state (the harness samples the front buffer at vblank)
    output logic        vblank,
    output logic [9:0]  vpos,
    output logic [1:0]  v_displayed,
    output logic [25:0] v_base0, v_base1,
    output logic [25:0] v_shown,         // the buffer the picture's last line came from
    output logic [15:0] v_dbg,           // vraster's io_dbg
    input  logic        v_ring_off,      // debug: vraster's io_ring_off
    output logic        v_ring_bad,      // debug: vraster's io_ring_bad

    // state load (benches, savestates), written with the SHARC held (run low)
    input  logic        run,
    input  logic        ld_we,
    input  logic [3:0]  ld_sel,        // see the ld block
    input  logic [16:0] ld_addr,
    input  logic [31:0] ld_data,
    // Voodoo register writes while loading, through the SHARC's path (snooped like the SHARC's)
    input  logic        ld_v_we,
    input  logic [21:0] ld_v_addr,
    input  logic [31:0] ld_v_data,
    output logic        ld_v_busy,

    // SHARC debug port (sim/sharc_tb numbering)
    output logic        dsp_dbg_exec,
    output logic [23:0] dsp_dbg_pc,
    output logic [47:0] dsp_dbg_op,
    input  logic [5:0]  dsp_dbg_sel,
    output logic [31:0] dsp_dbg_val,
    input  logic        dsp_dbg_pm_we,
    input  logic [14:0] dsp_dbg_pm_addr,
    input  logic [47:0] dsp_dbg_pm_wdata,
    input  logic        dsp_dbg_dm_we,
    input  logic [14:0] dsp_dbg_dm_addr,
    input  logic [31:0] dsp_dbg_dm_wdata,
    input  logic        dsp_dbg_we,
    input  logic [7:0]  dsp_dbg_wsel,
    input  logic [5:0]  dsp_dbg_widx,
    input  logic [63:0] dsp_dbg_wdata,

    // board events for the harness
    output logic        ev_dsp_reset,      // the host released the SHARC's RESET: it boots
    output logic        ev_swapcmd,        // swapbufferCMD written to the Voodoo
    output logic        ev_dsp_idle,       // the SHARC is idle
    output logic        ev_dsp_unsup,      // the SHARC ran an instruction outside its subset (sticky, clk_dsp)
    output logic        ev_dsp_comm,       // the SHARC writes a comm register
    output logic [31:0] ev_dsp_comm_addr,
    output logic [31:0] ev_dsp_comm_data,
    output logic        ev_v_wait,         // the SHARC waits on the Voodoo's register port
    output logic        ev_v_write,        // a SHARC write to the Voodoo taken
    output logic        ev_dsp_acc,        // a SHARC access to a board device or port B ends this clock
    output logic        ev_dsp_acc_we,
    output logic [31:0] ev_dsp_acc_addr,
    output logic [31:0] ev_dsp_acc_data
);

// ------------------------------------------------------------------------------------------
// Board registers (konppc, K033906, K037122)
// ------------------------------------------------------------------------------------------

logic        sh_bank;           // konppc m_dsp_shared_ram_bank: the host's bank; the SHARC's is ^1
logic [7:0]  dsp_state;         // konppc m_dsp_state (0x80, |= 0x10 by comm bit 31)
logic        enable_3d;
logic [31:0] comm_ppc [2];      // konppc m_dsp_comm_ppc: host to SHARC
logic [31:0] comm_sharc [2];    // m_dsp_comm_sharc: SHARC to host
logic        dsp_run;           // comm bit 28 (reset released)
logic        cg_bank;           // CG ROM bank, SHARC comm offset 1 bit 3
logic        k033906_regs;      // m_reg_set: K033906 window shows its PCI registers
logic [31:0] k033906_membase, k033906_intline, k033906_r14;
logic [31:0] k037122_reg [64];

typedef enum logic [1:0] { XS_IDLE, XS_ONE, XS_VRD } xs_t;
xs_t         xs_state;          // SHARC access to a board device
logic [31:0] xs_rdata;
logic        vb_start;

// ------------------------------------------------------------------------------------------
// Block RAMs
// ------------------------------------------------------------------------------------------

// shared RAM (hornet_shram, below), the host's side
logic [14:0] shp_addr;
logic [31:0] shp_q, shp_wdata;
logic [3:0]  shp_we;

// K037122 SRAM: tilemap and palette, 32K words; port B is the video's. Built as its first three
// quarters (8K words each): gradius4 keeps the palette at 0 and the tilemap at 0x2000-0x5FFF
// (control bit 2 clear) and writes only zeros to the fourth, which reads as 0 here (HACKS.md)
logic [14:0] ks_addr, kv_addr;
logic [31:0] kv_q, ks_wdata;
logic [3:0]  ks_we;
logic [31:0] kv_qb [3];
logic [1:0]  kv_qs;                // the quarter the read is from
genvar gk;
generate for (gk = 0; gk < 3; gk++) begin : g_ksram
    hornet_dpram #(.AW(13), .DW(32)) u_ksram (
        .clk,
        .a_addr(ks_addr[12:0]), .a_be(ks_addr[14:13] == 2'(gk) ? ks_we : 4'b0), .a_wdata(ks_wdata), .a_rdata(),
        .b_addr(kv_addr[12:0]), .b_be(4'b0), .b_wdata(32'h0), .b_rdata(kv_qb[gk])
    );
end endgenerate
always_ff @(posedge clk) kv_qs <= kv_addr[14:13];
assign kv_q = (kv_qs == 2'd3) ? 32'h0 : kv_qb[kv_qs];

// K033906 RAM: 256 words, the SHARC's; read the clock after its address (XS_ONE)
logic [31:0] kram [256];
logic [31:0] kram_q;
logic        kram_we;
logic [7:0]  kram_a;
logic [31:0] kram_wd;
always_ff @(posedge clk) begin
    if (kram_we) kram[kram_a] <= kram_wd;
    kram_q <= kram[kram_a];
end

// ------------------------------------------------------------------------------------------
// Host port: the PPC's side of the CG board (hornet.cpp:950-955, konppc.cpp:131-222)
// ------------------------------------------------------------------------------------------

typedef enum logic [2:0] { HS_SHRAM, HS_COMM, HS_KREG, HS_KSRAM, HS_CHAR } hs_t;

// a write waits while a character RAM write is out on port A, so all targets stay in order
wire hw_go   = hw_valid && hw_ready;
wire hw_shr  = hw_go && hw_sel == HS_SHRAM;
wire hw_comm = hw_go && hw_sel == HS_COMM && hw_addr == 16'h0;
wire hw_kreg = hw_go && hw_sel == HS_KREG;
assign hw_ready = run && !(a_req && !a_ack);
assign hr_ready = run && !(hw_valid && hw_sel == HS_SHRAM);
assign hr_rdata = shp_q;
assign st_comm  = comm_sharc[0] | {8'h0, dsp_state, 16'h0};

always_comb begin
    shp_addr  = {sh_bank, (hw_valid && hw_sel == HS_SHRAM) ? hw_addr[13:0] : hr_addr};
    shp_wdata = hw_wdata;
    shp_we    = hw_shr ? hw_be : 4'b0;
    ks_addr   = hw_addr[14:0];
    ks_wdata  = hw_wdata;
    ks_we     = (hw_go && hw_sel == HS_KSRAM) ? hw_be : 4'b0;
    // state load: the same ports, the SHARC held
    if (!run && ld_we) begin
        shp_addr = ld_addr[14:0]; shp_wdata = ld_data; shp_we = {4{ld_sel == 4'd0}};
        ks_addr  = ld_addr[14:0]; ks_wdata  = ld_data; ks_we  = {4{ld_sel == 4'd1}};
    end
end

always_ff @(posedge clk) begin
    hr_rvalid <= hr_valid && hr_ready && !reset;
    if (a_ack) a_req <= 1'b0;
    if (hw_go && hw_sel == HS_CHAR) begin
        a_req <= 1'b1; a_addr <= {k037122_reg[12][2:0], hw_addr}; a_be <= hw_be; a_wdata <= hw_wdata;
    end
    if (vb_start) st_vblanks <= st_vblanks + 16'd1;
    if (ev_swapcmd) st_swaps <= st_swaps + 16'd1;
    if (reset) begin a_req <= 1'b0; st_vblanks <= 16'd0; st_swaps <= 16'd0; end
end

// SHARC IRQ requests from the host (comm bits 25, 26): set the SHARC's pending bits
wire [1:0] dsp_irq_assert = (hw_comm && hw_be[3]) ? hw_wdata[26:25] : 2'b0;

// ------------------------------------------------------------------------------------------
// SHARC
// ------------------------------------------------------------------------------------------

logic        x_req, x_we, x_ack;
logic [31:0] x_addr, x_wdata, x_rdata;

// ---------------------------------------------------------------- the SHARC's clock domain
logic        dx_req /*verilator public_flat_rd*/, dx_we /*verilator public_flat_rd*/, dx_ack /*verilator public_flat_rd*/;
logic        dx_x;                    // the access is an instruction's, not the DMA engine's
logic        dx_post;                 // the SHARC's external write next clock is taken then
logic        shx_rd;                  // X's reads of the shared RAM
logic [16:0] shx_addr;
logic [15:0] shx_rdata;
logic [31:0] dx_addr, dx_wdata, dx_rdata;
logic        dsp_reset, dsp_ce, dsp_ce1, dsp_boot;
logic [1:0]  dsp_irq;
// reset and run into clk_dsp; the enable a flop later, so that it rises with
// the boot pulse (three flops through hornet_pulse)
hornet_sync u_srst (.clk(clk_dsp), .d(reset), .q(dsp_reset));
hornet_sync u_sce  (.clk(clk_dsp), .d(run && dsp_run), .q(dsp_ce1));
always_ff @(posedge clk_dsp) dsp_ce <= dsp_ce1;
hornet_pulse u_sboot (.clk_a(clk), .a(ev_dsp_reset), .clk_b(clk_dsp), .b(dsp_boot));
hornet_pulse u_sirq0 (.clk_a(clk), .a(dsp_irq_assert[0]), .clk_b(clk_dsp), .b(dsp_irq[0]));
hornet_pulse u_sirq1 (.clk_a(clk), .a(dsp_irq_assert[1]), .clk_b(clk_dsp), .b(dsp_irq[1]));

sharc2_core #(.DM_WORDS(16384), .DMA_LOCK(0), .DMA_PACK(0), .SUBSET(1), .ONE_FADD(1), .SH_FAST(1)) dsp (  // docs/HACKS.md
    .clk(clk_dsp), .reset(dsp_reset), .ce(dsp_ce), .boot(dsp_boot), .serial(1'b0),
    .ext_req(dx_req), .ext_we(dx_we), .ext_x(dx_x), .ext_addr(dx_addr), .ext_wdata(dx_wdata),
    .ext_ack(dx_ack), .ext_rdata(dx_rdata), .ext_post(dx_post),
    .sh_rd(shx_rd), .sh_addr(shx_addr), .sh_rdata({16'h0, shx_rdata}),
    .irq_in(3'b0), .irq_assert({1'b0, dsp_irq}), .irq_check_en(1'b1), .dbg_irq_set(32'h0),
    .dbg_iop_ovr(1'b0), .dbg_iop_val(32'h0),
    .dbg_exec(dsp_dbg_exec), .dbg_pc(dsp_dbg_pc), .dbg_op(dsp_dbg_op), .dbg_sel(dsp_dbg_sel),
    .dbg_val(dsp_dbg_val), .dbg_idle(ev_dsp_idle), .unsup(ev_dsp_unsup),
    .dbg_pm_we(dsp_dbg_pm_we), .dbg_pm_addr(dsp_dbg_pm_addr), .dbg_pm_wdata(dsp_dbg_pm_wdata),
    .dbg_dm_we(dsp_dbg_dm_we), .dbg_dm_addr(dsp_dbg_dm_addr), .dbg_dm_wdata(dsp_dbg_dm_wdata),
    .dbg_we(dsp_dbg_we), .dbg_wsel(dsp_dbg_wsel), .dbg_widx(dsp_dbg_widx), .dbg_wdata(dsp_dbg_wdata)
);

// the shared RAM (konppc.cpp:291-313), answered by hornet_shram on this clock
wire  dx_sh = dx_addr >= 32'h0040_0000 && dx_addr < 32'h0042_0000;
logic        sh_ack;
logic [15:0] sh_rdata;
hornet_shram u_shram (
    .clk, .bank(sh_bank), .h_addr(shp_addr), .h_we(shp_we), .h_wdata(shp_wdata), .h_rdata(shp_q),
    .clk_s(clk_dsp), .rst_s(dsp_reset), .ce_s(dsp_ce), .s_req(dx_req && dx_sh), .s_we(dx_we),
    .s_addr(dx_addr[14:0]), .s_wdata(dx_wdata[15:0]), .s_ack(sh_ack), .s_rdata(sh_rdata),
    .x_rd(shx_rd), .x_addr(shx_addr[14:0]), .x_rdata(shx_rdata)
);

// The Voodoo's status register, read in clk_dsp from a snapshot (hornet_snap, some six clocks old
// at the most) once the queue holds no write of the SHARC's before it: the game polls it before
// each triangle's registers (16,736 reads in one frame of 44400, each a round trip through the
// queue otherwise).
logic [31:0] v_status, vst_dsp;
hornet_snap #(.DW(32)) u_vst (.clk_a(clk), .d(v_status), .clk_b(clk_dsp), .q(vst_dsp));
wire  dx_vst = dx_req && !dx_we && dx_addr >= 32'h0240_0000 && dx_addr < 32'h0280_0000 && dx_addr[7:0] == 8'h00;
// everything else: queued for the board ({we, word address, data}); a write is answered as it is
// queued, a single read when the board's answer has crossed back (cr_*). Port B's regions (the
// SHARC's DMA streams from RAM 0x1400000) are read through two lines of 8 words on this side: a
// miss queues a line read (data bit 0 set), whose words come back in order through rq_*, and the
// line after the one in use is fetched behind it. The instructions' own reads (the display list's
// tables and headers, which the program returns to) have 16 lines beside those, direct mapped,
// without the fetch ahead. A write into a line drops it; a comm write (it may switch the CG ROM
// bank) drops all.
typedef enum logic [1:0] { DB_IDLE, DB_RD, DB_RDY } db_t;
db_t         dbs;
logic        cq_full, cq_empty, cq_pop, cq_push, cq_room2, cq_wempty;
// a write the SHARC asks for next clock is taken then (posted DMA writes): two free in the queue and
// no single read under way
assign       dx_post = cq_room2 && dbs == DB_IDLE;
logic [58:0] cq_head, cq_in;
logic        cr_t, cr_new;
logic [31:0] cr_data, cr_dsp;
logic        rq_full, rq_empty, rq_pop, rq_push;
logic [31:0] rq_head;
hornet_afifo #(.AW(3), .DW(59)) u_cq (
    .clk_w(clk_dsp), .rst_w(dsp_reset), .w_push(cq_push), .w_data(cq_in), .w_full(cq_full), .w_room2(cq_room2),
    .w_empty(cq_wempty), .clk_r(clk), .rst_r(reset), .r_pop(cq_pop), .r_data(cq_head), .r_empty(cq_empty));
hornet_afifo #(.AW(4), .DW(32)) u_rq (
    .clk_w(clk), .rst_w(reset), .w_push(rq_push), .w_data(x_rdata), .w_full(rq_full), .w_empty(),
    .clk_r(clk_dsp), .rst_r(dsp_reset), .r_pop(rq_pop), .r_data(rq_head), .r_empty(rq_empty));
hornet_pulse u_cr (.clk_a(clk), .a(cr_t), .clk_b(clk_dsp), .b(cr_new));

// the lines: tag (word address bits 25:3), allocated, words in (in order), dropped while filling
wire         dx_b = (dx_addr >= 32'h0050_0000 && dx_addr < 32'h0060_0000) ||
                    (dx_addr >= 32'h0140_0000 && dx_addr < 32'h0150_0000) ||
                    (dx_addr >= 32'h0360_0000 && dx_addr < 32'h0380_0000);
wire         dx_cm = dx_addr >= 32'h0340_0000 && dx_addr < 32'h0340_0100;
logic [22:0] lt [2];
logic [1:0]  la, ls;                    // allocated, stale
logic [3:0]  lw [2];                    // words in
logic [1:0]  fq [3];                    // fills queued: fq[0] the one receiving; 2: an instruction's line
logic [1:0]  fq_n /*verilator public_flat_rd*/;                      // ... and how many
wire         f_any = fq_n != 2'd0;
logic        l_mru;
logic [31:0] lq;
wire  [22:0] dl = dx_addr[25:3];
wire         lh0 = la[0] && !ls[0] && lt[0] == dl, lh1 = la[1] && !ls[1] && lt[1] == dl;
wire         lhs = lh1;
wire         lhit /*verilator public_flat_rd*/ = lh0 || lh1;
wire         lword = lw[lhs] > {1'b0, dx_addr[2:0]};
logic [2:0]  lfilling;                  // a fill is queued for the line (2: the instructions')
always_comb begin
    lfilling = 3'b000;
    for (int k = 0; k < 3; k++) if (fq_n > 2'(k)) lfilling[fq[k]] = 1'b1;
end
sharc2_lutram #(.AW(4), .DW(32)) u_lines (.clk(clk_dsp), .we(rq_pop && !fq[0][1]), .wa({fq[0][0], lw[fq[0][0]][2:0]}),
    .wd(rq_head), .ra({lhs, dx_addr[2:0]}), .rd(lq));

// the instructions' lines
logic [15:0] xl_v;                      // valid (or filling)
logic [18:0] xl_t;
logic [3:0]  xf_i, xf_w;                // the line filling, its words in
logic        xf_s;                      // ... written since it was asked for
logic [31:0] xlq;
wire  [3:0]  xi = dx_addr[6:3];
wire         xhit = xl_v[xi] && xl_t == dx_addr[25:7];
wire         xword = !(lfilling[2] && xf_i == xi) || (xf_w > {1'b0, dx_addr[2:0]} && !xf_s);
logic        dq_go;                     // a push of the request itself (below)
wire         d_xrd = dx_req && !dx_we && dx_b && dx_x;
wire         xl_ack = dsp_ce && d_xrd && xhit && xword && dbs == DB_IDLE;
wire         xmiss_go = d_xrd && !xhit && !lfilling[2] && !cq_full && !dq_go;
sharc2_lutram #(.AW(4), .DW(19)) u_xltag (.clk(clk_dsp), .we(xmiss_go), .wa(xi), .wd(dx_addr[25:7]), .ra(xi), .rd(xl_t));
sharc2_lutram #(.AW(7), .DW(32)) u_xline (.clk(clk_dsp), .we(rq_pop && fq[0][1]), .wa({xf_i, xf_w[2:0]}),
    .wd(rq_head), .ra({xi, dx_addr[2:0]}), .rd(xlq));

wire         d_brd /*verilator public_flat_rd*/ = dx_req && !dx_we && dx_b && !dx_x;
wire         l_ack /*verilator public_flat_rd*/ = dsp_ce && d_brd && lhit && lword && dbs == DB_IDLE;
// a push this clock: the request itself (a write, or a single read), else a miss's line, else
// the line after the one in use
assign       dq_go = dsp_ce && dx_req && !dx_sh && !d_brd && !d_xrd && !dx_vst && dbs == DB_IDLE && !cq_full;
wire         v_ack = dsp_ce && dx_vst && cq_wempty && dbs == DB_IDLE;
wire         lv    = !l_mru;            // a miss's slot: the one not used last
wire         miss_go /*verilator public_flat_rd*/ = d_brd && !lhit && !lfilling[lv] && fq_n < 2'd2 && !cq_full && !dq_go;
wire  [22:0] nl = dl + 23'd1;
wire         nv = !lhs;
wire         pf_go /*verilator public_flat_rd*/ = d_brd && lhit && !(la[nv] && lt[nv] == nl) && !lfilling[nv] && fq_n < 2'd2 &&
                     !cq_full && !dq_go && !miss_go;
assign cq_push = dq_go || miss_go || pf_go || xmiss_go;
assign cq_in   = dq_go ? {dx_we, dx_addr[25:0], dx_wdata} :
                 {1'b0, ((miss_go || xmiss_go) ? dl : nl), 3'b000, 32'h1};
assign rq_pop  = !rq_empty && f_any;
wire         f_last = rq_pop && (fq[0][1] ? xf_w == 4'd7 : lw[fq[0][0]] == 4'd7);

always_ff @(posedge clk_dsp) begin
    case (dbs)
    DB_IDLE: if (dq_go && !dx_we) dbs <= DB_RD;
    DB_RD: if (cr_new) begin cr_dsp <= cr_data; dbs <= DB_RDY; end
    DB_RDY: if (dsp_ce) dbs <= DB_IDLE;
    default: dbs <= DB_IDLE;
    endcase
    if (l_ack) l_mru <= lhs;
    // a line's words as they come
    if (rq_pop) begin
        if (fq[0][1]) xf_w <= xf_w + 4'd1; else lw[fq[0][0]] <= lw[fq[0][0]] + 4'd1;
        if (f_last) begin
            if (fq[0][1]) begin if (xf_s) xl_v[xf_i] <= 1'b0; end
            else if (ls[fq[0][0]]) la[fq[0][0]] <= 1'b0;
        end
    end
    // a new fill
    if (miss_go || pf_go) begin
        logic sl;
        sl = miss_go ? lv : nv;
        lt[sl] <= miss_go ? dl : nl; la[sl] <= 1'b1; ls[sl] <= 1'b0; lw[sl] <= 4'd0;
    end
    if (xmiss_go) begin xl_v[xi] <= 1'b1; xf_i <= xi; xf_w <= 4'd0; xf_s <= 1'b0; end
    begin
        logic [1:0] f [3];
        logic [1:0] n;
        f = fq; n = fq_n;
        if (f_last) begin f[0] = f[1]; f[1] = f[2]; n = n - 2'd1; end
        if (miss_go || pf_go || xmiss_go) begin f[n] = xmiss_go ? 2'd2 : {1'b0, miss_go ? lv : nv}; n = n + 2'd1; end
        fq <= f; fq_n <= n;
    end
    // writes into a line drop it; a comm write drops both
    if (dq_go && dx_we && (dx_b || dx_cm))
        for (int k = 0; k < 2; k++)
            if (dx_cm || (la[k] && lt[k] == dl)) begin
                if (lfilling[k]) ls[k] <= 1'b1; else la[k] <= 1'b0;
            end
    if (dq_go && dx_we && (dx_b || dx_cm)) begin
        for (int k = 0; k < 16; k++)
            if ((dx_cm || (xhit && xi == 4'(k))) && !(lfilling[2] && xf_i == 4'(k))) xl_v[k] <= 1'b0;
        if (lfilling[2] && (dx_cm || (xhit && xi == xf_i))) begin
            xf_s <= 1'b1;
            if (f_last && fq[0][1]) xl_v[xf_i] <= 1'b0;
        end
    end
    if (dsp_reset) begin dbs <= DB_IDLE; la <= 2'b00; xl_v <= 16'h0; fq_n <= 2'd0; end
end
always_comb begin
    dx_ack = sh_ack || (dq_go && dx_we) || dbs == DB_RDY || l_ack || xl_ack || v_ack;
    dx_rdata = sh_ack ? {16'h0, sh_rdata} : l_ack ? lq : xl_ack ? xlq : v_ack ? vst_dsp : cr_dsp;
end

// ---------------------------------------------------------------- the board's side
// the queue's head is the request the board's decode below answers (x_*): a single access, or a
// line's eight reads (lk), whose words go back through rq; a single read's answer through cr_data
logic [2:0]  lk;
wire         c_line = !cq_head[58] && cq_head[0];
assign x_req   = !cq_empty && !(c_line && rq_full);
assign x_we    = cq_head[58];
assign x_addr  = {6'h0, cq_head[57:35], c_line ? lk : cq_head[34:32]};
assign x_wdata = cq_head[31:0];
assign cq_pop  = x_req && x_ack && (!c_line || lk == 3'd7);
assign rq_push = x_req && x_ack && c_line;
always_ff @(posedge clk) begin
    cr_t <= 1'b0;
    if (x_req && x_ack && !x_we && !c_line) begin cr_data <= x_rdata; cr_t <= 1'b1; end
    if (x_req && x_ack && c_line) lk <= lk + 3'd1;
    if (reset) lk <= 3'd0;
end

// SHARC data map (hornet.cpp:1057-1066), word addresses
wire xs_r500 = x_addr >= 32'h0050_0000 && x_addr < 32'h0060_0000;
wire xs_r14  = x_addr >= 32'h0140_0000 && x_addr < 32'h0150_0000;
wire xs_vd   = x_addr >= 32'h0240_0000 && x_addr < 32'h0280_0000;
wire xs_comm = x_addr >= 32'h0340_0000 && x_addr < 32'h0340_0100;
wire xs_k33  = x_addr >= 32'h0350_0000 && x_addr < 32'h0350_0100;
wire xs_cg   = x_addr >= 32'h0360_0000 && x_addr < 32'h0380_0000;
wire xs_b    = xs_r500 || xs_r14 || xs_cg;

assign ev_dsp_comm = x_req && x_we && xs_comm && xs_state == XS_IDLE;
assign ev_dsp_comm_addr = x_addr;
assign ev_dsp_comm_data = x_wdata;
assign ev_v_wait  = run && x_req && xs_vd && !x_ack;
assign ev_v_write = run && x_req && xs_vd && x_we && x_ack;
assign ev_dsp_acc      = x_req && x_ack;
assign ev_dsp_acc_we   = x_we;
assign ev_dsp_acc_addr = x_addr;
assign ev_dsp_acc_data = x_we ? x_wdata : x_rdata;

// port B
assign b_req   = x_req && xs_b;
assign b_we    = x_we;
assign b_wdata = x_wdata;
assign b_left  = (c_line && !x_we) ? 3'd7 - lk : 3'd0;
always_comb
    if (xs_r500)     b_addr = {3'd0, x_addr[19:0]};
    else if (xs_r14) b_addr = {3'd1, x_addr[19:0]};
    else             b_addr = 23'h20_0000 + {1'b0, cg_bank, x_addr[20:0]};  // from region 2, 2M words a bank

always_comb begin
    kram_a = x_addr[7:0];
    kram_wd = x_wdata;
    kram_we = run && x_req && x_we && xs_k33 && !k033906_regs && xs_state == XS_IDLE;
    if (!run && ld_we && ld_sel == 4'd3) begin kram_a = ld_addr[7:0]; kram_wd = ld_data; kram_we = 1'b1; end
end


// Voodoo register port (vraster h2fLw)
logic        h_read, h_write, h_wait, h_rvalid;
logic [21:0] h_addr;
logic [31:0] h_wdata, h_rdata;

// the Voodoo port is the SHARC's, or the loader's while the SHARC is held
wire         vp_sharc = x_req && xs_vd && (xs_state == XS_IDLE);
assign h_read  = vp_sharc && !x_we;
assign h_write = (vp_sharc && x_we) || (!run && ld_v_we);
assign h_addr  = run ? x_addr[21:0] : ld_v_addr;
assign h_wdata = run ? x_wdata : ld_v_data;
assign ld_v_busy = h_wait;

always_comb begin
    x_ack = 1'b0;
    x_rdata = xs_rdata;
    if (xs_b) begin
        x_ack = b_ack;
        x_rdata = xs_r500 ? {16'h0, b_rdata[15:0]} : b_rdata;    // hornet.cpp:1060
    end else if (xs_vd) begin
        if (xs_state == XS_IDLE && x_we) x_ack = x_req && !h_wait;
        else if (xs_state == XS_VRD) begin x_ack = h_rvalid; x_rdata = h_rdata; end
    end else if (xs_state == XS_ONE) begin
        x_ack = 1'b1;
        x_rdata = (xs_k33 && !k033906_regs) ? kram_q : xs_rdata;
    end
end

// ------------------------------------------------------------------------------------------
// State load
// ------------------------------------------------------------------------------------------
//   0 shared RAM word (ld_addr[14:0])       1 K037122 SRAM word
//   3 K033906 RAM word (ld_addr[7:0])       4 K037122 register (ld_addr[5:0])
//   5 comm: addr 0/1 comm_ppc, 2/3 comm_sharc, 4 {bank, dsp_run, k033906_regs, cg_bank,
//     enable_3d} in bits 4..0, 5 dsp_state
//   6 K033906 registers: addr 0 membase, 1 intline, 2 reg 0x14
//   8 video: vpos in bits 9:0, vblank in bit 16 (above)
//   9 Voodoo CLUT entry ld_addr[5:0] (0-32), 0x00RRGGBB (above)
task automatic ld_regs();
    case (ld_sel)
    4'd4: k037122_reg[ld_addr[5:0]] <= ld_data;
    4'd5: case (ld_addr[2:0])
        3'd0: comm_ppc[0] <= ld_data;
        3'd1: comm_ppc[1] <= ld_data;
        3'd2: comm_sharc[0] <= ld_data;
        3'd3: comm_sharc[1] <= ld_data;
        3'd4: {sh_bank, dsp_run, k033906_regs, cg_bank, enable_3d} <= ld_data[4:0];
        3'd5: dsp_state <= ld_data[7:0];
        default: ;
        endcase
    4'd6: case (ld_addr[1:0])
        2'd0: k033906_membase <= ld_data;
        2'd1: k033906_intline <= ld_data;
        default: k033906_r14 <= ld_data;
        endcase
    default: ;
    endcase
endtask

// Board registers: the host's writes, the SHARC's accesses to comm and K033906, state loads
always_ff @(posedge clk) begin
    if (reset) begin
        ev_dsp_reset <= 1'b0;
        xs_state <= XS_IDLE;
        // power-on: konppc's init (konppc.cpp:49-58), the SHARC held in reset (hornet.cpp:1352)
        sh_bank <= 1'b0; dsp_state <= 8'h80; enable_3d <= 1'b0; dsp_run <= 1'b0;
        comm_ppc[0] <= 32'h0; comm_ppc[1] <= 32'h0; comm_sharc[0] <= 32'h0; comm_sharc[1] <= 32'h0;
        cg_bank <= 1'b0; k033906_regs <= 1'b0; st_dsp_wr <= 16'd0;
        k033906_membase <= 32'h0; k033906_intline <= 32'h0; k033906_r14 <= 32'h0;
        for (int i = 0; i < 64; i++) k037122_reg[i] <= 32'h0;
    end else begin
        ev_dsp_reset <= 1'b0;
        if (hw_comm) begin
            // konppc.cpp cgboard_dsp_comm_w_ppc
            if (hw_be[3]) begin
                sh_bank <= hw_wdata[24];
                if (hw_wdata[31]) dsp_state <= dsp_state | 8'h10;
                k033906_regs <= hw_wdata[29];
                dsp_run <= hw_wdata[28];
                // RESET released: MAME resets the SHARC then (diexec.cpp:717-729), with its
                // EPROM boot from shared RAM
                if (hw_wdata[28] && !dsp_run) ev_dsp_reset <= 1'b1;
            end
            if (hw_be[1] || hw_be[2]) enable_3d <= hw_wdata[22];
            if (hw_be[0]) comm_ppc[0] <= {24'h0, hw_wdata[7:0]};
        end
        if (hw_kreg)
            for (int b = 0; b < 4; b++)
                if (hw_be[b]) k037122_reg[hw_addr[5:0]][b*8 +: 8] <= hw_wdata[b*8 +: 8];

        case (xs_state)
        XS_IDLE: if (x_req && !xs_b) begin
            if (xs_vd) begin
                if (!x_we && !h_wait) xs_state <= XS_VRD;
            end else begin
                xs_state <= XS_ONE;
                xs_rdata <= 32'h0;
                if (xs_comm) begin
                    if (!x_we) xs_rdata <= comm_ppc[x_addr[0]];
                    else begin
                        // konppc.cpp dsp_comm_sharc_w, CGBOARD_TYPE_HORNET
                        comm_sharc[x_addr[0]] <= x_wdata;
                        if (!x_addr[0]) st_dsp_wr <= st_dsp_wr + 16'd1;
                        if (x_addr[0]) cg_bank <= x_wdata[3];
                    end
                end else if (xs_k33) begin
                    // k033906.cpp: PCI registers or 256 words of RAM
                    if (!k033906_regs) ;        // kram_*, below
                    else if (!x_we) case (x_addr[7:0])
                        8'h00: xs_rdata <= 32'h0001_121A;
                        8'h02: xs_rdata <= 32'h0400_0000;
                        8'h04: xs_rdata <= k033906_membase;
                        8'h0F: xs_rdata <= k033906_intline;
                        8'h14: xs_rdata <= k033906_r14;
                        default: xs_rdata <= 32'h0;
                    endcase else case (x_addr[7:0])
                        8'h04: k033906_membase <= (x_wdata == 32'hFFFF_FFFF) ? 32'hFF00_0000 : {x_wdata[31:24], 24'h0};
                        8'h0F: k033906_intline <= x_wdata;
                        8'h14: k033906_r14 <= x_wdata;
                        default: ;      // 0x10 initEnable: vraster has no init-enable gate (HACKS.md)
                    endcase
                end
            end
        end
        XS_ONE: xs_state <= XS_IDLE;
        XS_VRD: if (h_rvalid) xs_state <= XS_IDLE;
        default: xs_state <= XS_IDLE;
        endcase

        if (ld_we) ld_regs();
    end
end

// ------------------------------------------------------------------------------------------
// Voodoo
// ------------------------------------------------------------------------------------------

vraster #(.RECIP_HEX(RECIP_HEX)) voodoo (
    .clk, .reset,
    .io_h2fLw_address(h_addr), .io_h2fLw_read(h_read), .io_h2fLw_write(h_write),
    .io_h2fLw_byteenable(4'hF), .io_h2fLw_writedata(h_wdata), .io_h2fLw_waitrequest(h_wait),
    .io_h2fLw_readdata(h_rdata), .io_h2fLw_readdatavalid(h_rvalid),
    .io_memFbWrite_read(v_fbw_read), .io_memFbWrite_write(v_fbw_write),
    .io_memFbWrite_waitRequestn(v_fbw_waitn), .io_memFbWrite_address(v_fbw_addr),
    .io_memFbWrite_burstCount(v_fbw_burst), .io_memFbWrite_byteEnable(v_fbw_be),
    .io_memFbWrite_writeData(v_fbw_wdata), .io_memFbWrite_readDataValid(v_fbw_rvalid),
    .io_memFbWrite_writeDataHi(v_fbw_wdata_hi), .io_memFbWrite_byteEnableHi(v_fbw_be_hi),
    .io_memFbColorWrite_writeDataHi(v_fbcw_wdata_hi), .io_memFbColorWrite_byteEnableHi(v_fbcw_be_hi),
    .io_memFbAuxWrite_writeDataHi(v_fbaw_wdata_hi), .io_memFbAuxWrite_byteEnableHi(v_fbaw_be_hi),
    .io_memFbColorRead_readDataHi(v_fbcr_rdata_hi), .io_memFbAuxRead_readDataHi(v_fbar_rdata_hi),
    .io_memFbWrite_readData(v_fbw_rdata),
    .io_memFbColorWrite_read(v_fbcw_read), .io_memFbColorWrite_write(v_fbcw_write),
    .io_memFbColorWrite_waitRequestn(v_fbcw_waitn), .io_memFbColorWrite_address(v_fbcw_addr),
    .io_memFbColorWrite_burstCount(v_fbcw_burst), .io_memFbColorWrite_byteEnable(v_fbcw_be),
    .io_memFbColorWrite_writeData(v_fbcw_wdata), .io_memFbColorWrite_readDataValid(v_fbcw_rvalid),
    .io_memFbColorWrite_readData(v_fbcw_rdata),
    .io_memFbAuxWrite_read(v_fbaw_read), .io_memFbAuxWrite_write(v_fbaw_write),
    .io_memFbAuxWrite_waitRequestn(v_fbaw_waitn), .io_memFbAuxWrite_address(v_fbaw_addr),
    .io_memFbAuxWrite_burstCount(v_fbaw_burst), .io_memFbAuxWrite_byteEnable(v_fbaw_be),
    .io_memFbAuxWrite_writeData(v_fbaw_wdata), .io_memFbAuxWrite_readDataValid(v_fbaw_rvalid),
    .io_memFbAuxWrite_readData(v_fbaw_rdata),
    .io_memFbColorRead_read(v_fbcr_read), .io_memFbColorRead_write(v_fbcr_write),
    .io_memFbColorRead_waitRequestn(v_fbcr_waitn), .io_memFbColorRead_address(v_fbcr_addr),
    .io_memFbColorRead_burstCount(v_fbcr_burst), .io_memFbColorRead_byteEnable(v_fbcr_be),
    .io_memFbColorRead_writeData(v_fbcr_wdata), .io_memFbColorRead_readDataValid(v_fbcr_rvalid),
    .io_memFbColorRead_readData(v_fbcr_rdata), .io_memFbColorRead_readReady(v_fbcr_rready),
    .io_memFbAuxRead_read(v_fbar_read), .io_memFbAuxRead_write(v_fbar_write),
    .io_memFbAuxRead_waitRequestn(v_fbar_waitn), .io_memFbAuxRead_address(v_fbar_addr),
    .io_memFbAuxRead_burstCount(v_fbar_burst), .io_memFbAuxRead_byteEnable(v_fbar_be),
    .io_memFbAuxRead_writeData(v_fbar_wdata), .io_memFbAuxRead_readDataValid(v_fbar_rvalid),
    .io_memFbAuxRead_readData(v_fbar_rdata), .io_memFbAuxRead_readReady(v_fbar_rready),
    .io_memTex_read(v_tex_read), .io_memTex_write(v_tex_write),
    .io_memTex_waitRequestn(v_tex_waitn), .io_memTex_address(v_tex_addr),
    .io_memTex_burstCount(v_tex_burst), .io_memTex_byteEnable(v_tex_be),
    .io_memTex_writeData(v_tex_wdata), .io_memTex_readDataValid(v_tex_rvalid),
    .io_memTex_readData(v_tex_rdata), .io_memTex_readDataHi(v_tex_rdata_hi), .io_memTex_readReady(v_tex_rready),
    .io_memTex_writeDataHi(v_tex_wdata_hi), .io_memTex_byteEnableHi(v_tex_be_hi),
    .io_memFifo_read(v_mf_read), .io_memFifo_write(v_mf_write), .io_memFifo_waitRequestn(v_mf_waitn),
    .io_memFifo_address(v_mf_addr), .io_memFifo_burstCount(v_mf_burst), .io_memFifo_byteEnable(v_mf_be),
    .io_memFifo_writeData(v_mf_wdata), .io_memFifo_writeDataHi(v_mf_wdata_hi), .io_memFifo_byteEnableHi(v_mf_be_hi),
    .io_memFifo_readDataHi(v_mf_rdata_hi), .io_memFifo_readDataValid(v_mf_rvalid), .io_memFifo_readData(v_mf_rdata),
    .io_vRetrace(vblank),
    .io_displayedBuffer(v_displayed), .io_buffer0Base(v_base0), .io_buffer1Base(v_base1),
    .io_pixelStride(v_stride), .io_dbg(v_dbg), .io_status(v_status), .io_ring_off(v_ring_off), .io_ring_bad(v_ring_bad)
);

// The frame buffer keeps the last game's picture over a reset; the buffer in front is the game's own from
// its first swap, or a state load, on
logic v_live;
always_ff @(posedge clk)
    if (reset) v_live <= 1'b0;
    else if (v_displayed != 2'd0 || ld_v_we) v_live <= 1'b1;

hornet_video video (
    .clk, .reset,
    .run, .lclk, .hpix, .pph, .vpos, .vtotal(vtotal),
    .k_scroll(k037122_reg[8]), .k_incy(k037122_reg[9]), .k_incx(k037122_reg[10]),
    .k_ctl(k037122_reg[12]), .k_ctl2(k037122_reg[13]),
    .k_raddr(kv_addr), .k_rdata(kv_q),
    .c_req, .c_addr, .c_ack, .c_rdata,
    .s_read, .s_addr, .s_burst, .s_waitn, .s_rvalid, .s_rdata, .s_rdata_hi,
    .v_live, .v_base(v_base0), .v_shown, .v_stride, .v_xoffs, .v_yoffs, .v_height, .hs_start, .vs_start,
    .clut_we, .clut_idx, .clut_data,
    .vid_ce, .vid_de, .vid_x, .vid_y, .vid_r, .vid_g, .vid_b, .vid_hb, .vid_vb, .vid_hs, .vid_vs,
    .overrun(vid_overrun)
);

// ------------------------------------------------------------------------------------------
// Video timing, from the Voodoo's timing registers
// ------------------------------------------------------------------------------------------

logic [11:0] vsync_on, vsync_off;      // vSync (0x224): on in bits 11:0, off in bits 27:16
logic [7:0]  hsync_on;                 // hSync (0x220) bits 7:0: the sync pulse, hsync_on + 1 pixels
logic [15:0] lclk;
logic [9:0]  hpix;                     // pixel within the line, and the clock within the pixel
logic [2:0]  pph;
logic        vb_restart;
// until the Voodoo's vSync is written, MAME's screen keeps hornet.cpp's 428 lines and the
// Voodoo's vblank starts and stops at line 0 (m_vsyncstart 0, voodoo.cpp:2527-2603)
wire  [11:0] vtotal = (vsync_on + vsync_off == 12'd0) ? 12'd428 : vsync_on + vsync_off;
logic [9:0]  v_xoffs, v_yoffs;         // backPorch (0x208): horizontal + 2, vertical
logic [9:0]  v_height;                 // videoDimensions (0x20C) bits 25:16
// MAME takes the line rate whose frame is nearest its current one, hornet.cpp's 58.05 Hz when the
// game writes the timing (voodoo.cpp:2759-2790): under 333 lines 15.75 kHz, else 25 kHz (31.5 kHz
// from 480 lines; no set asks for it). 15.75 kHz: 813 pixels of 5 clocks (15.744 kHz); 25 kHz:
// 640 of 4.
wire         slow = vtotal < 12'd333;
wire  [15:0] line_clocks = slow ? 16'd4065 : 16'd2560;
wire  [2:0]  pdiv_m1 = slow ? 3'd4 : 3'd3;
// sync from the Voodoo's registers: the hSync pulse ends the line, the window at backPorch after
// it; vSync from line vSync.off to the frame's end (hornet.cpp's 428 lines' last 6 until written)
wire  [9:0]  hs_start = (slow ? 10'd813 : 10'd640) - {2'b0, hsync_on} - 10'd1;
wire  [11:0] vs_start = (vsync_off == 12'd0) ? vtotal - 12'd6 : vsync_off;
logic        clut_we;
logic [5:0]  clut_idx;
logic [23:0] clut_data;
logic [15:0] v_stride;

// the SHARC's (or loader's) writes to hSync, vSync, backPorch, videoDimensions and clutData
// (voodoo.cpp:2403-2445)
wire v_fbi_wr = h_write && !h_wait && h_addr < 22'h10_0000 && (h_addr[11:8] == 4'd0 || h_addr[8]);
assign ev_swapcmd = v_fbi_wr && h_addr[7:0] == 8'h4A;

always_ff @(posedge clk) begin
    clut_we <= 1'b0;
    if (reset) begin
        // hornet.cpp's screen until the Voodoo's timing is written: 512 x 384 from (41, 27); the
        // sync pulse gradius4's
        vsync_on <= 12'd0; vsync_off <= 12'd0; v_xoffs <= 10'd41; v_yoffs <= 10'd27;
        v_height <= 10'd384; hsync_on <= 8'h27;
    end else if (v_fbi_wr && h_addr[7:0] == 8'h89) begin
        vsync_on  <= h_wdata[11:0];
        vsync_off <= h_wdata[27:16];
    end
    if (v_fbi_wr && h_addr[7:0] == 8'h88) hsync_on <= h_wdata[7:0];
    if (v_fbi_wr && h_addr[7:0] == 8'h83) v_height <= h_wdata[25:16];
    if (v_fbi_wr && h_addr[7:0] == 8'h82) begin
        v_xoffs <= {2'b0, h_wdata[7:0]} + 10'd2;
        v_yoffs <= {2'b0, h_wdata[23:16]};
    end
    // clutData: index in bits 31:24; MAME ignores it while fbiInit1 holds video timing reset
    if (v_fbi_wr && h_addr[7:0] == 8'h8A) begin
        clut_we <= 1'b1; clut_idx <= h_wdata[29:24]; clut_data <= h_wdata[23:0];
    end
    if (ld_we && ld_sel == 4'd9) begin
        clut_we <= 1'b1; clut_idx <= ld_addr[5:0]; clut_data <= ld_data[23:0];
    end
end

always_ff @(posedge clk) begin
    vb_start <= 1'b0;
    if (reset) begin
        vpos <= 10'd0; vblank <= 1'b0; lclk <= 16'd0; hpix <= 10'd0; pph <= 3'd0; vb_restart <= 1'b0;
    end else if (ld_we && ld_sel == 4'd8) begin
        vpos <= ld_data[9:0];
        vblank <= ld_data[16];
        lclk <= 16'd0; hpix <= 10'd0; pph <= 3'd0;
    end else if (run) begin
        if (vb_restart) begin
            // vblank_stop then vblank_start at line 0 (vSync.off 0): the line falls and rises
            vblank <= 1'b1; vb_start <= 1'b1; vb_restart <= 1'b0;
        end
        if (lclk + 16'd1 >= line_clocks) begin
            lclk <= 16'd0; hpix <= 10'd0; pph <= 3'd0;
            if ({2'b0, vpos} + 12'd1 >= vtotal) vpos <= 10'd0;
            else vpos <= vpos + 10'd1;
            // vblank_start at line vSync.off, vblank_stop at line 0
            if ({2'b0, vpos} + 12'd1 == vsync_off) begin vblank <= 1'b1; vb_start <= 1'b1; end
            if ({2'b0, vpos} + 12'd1 >= vtotal) begin
                vblank <= 1'b0;
                if (vsync_off == 12'd0) vb_restart <= 1'b1;
            end
        end else begin
            lclk <= lclk + 16'd1;
            if (pph == pdiv_m1) begin pph <= 3'd0; hpix <= hpix + 10'd1; end
            else pph <= pph + 3'd1;
        end
    end
end

endmodule
