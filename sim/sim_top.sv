`resetall
`timescale 1ns / 1ps
`default_nettype none

import yarv32_cache_pkg::*;

/**
 * Verilator testbench / top for the yarv32 cache subsystem.
 *
 * Classic bit-slice geometry: addr = {tag, set_idx, offset}, 11-bit tag,
 * 16-bit tag word, one tag word per set (TAG_ADDR_W = NBIT_SET_IDX +
 * TAG_BYTES_W in the DUT). Tag/data macro preloads below use the same
 * split, so a preload lands in the word the DUT actually looks up.
 *
 * Self-checking phases:
 *   A: I-cache hit  at ADDR_I_HIT (set 13, tag 0x3CD) with expected-rdata
 *      check
 *   D: I-port response-queue behavior: a read issued with rready=0 must be
 *      HELD (not lost), a second read must be accepted while the first is
 *      unconsumed (2 outstanding, I-port only), and both responses must
 *      come back in accept order.
 *   B: I-cache miss at ADDR_I_MISS (set 0 preloaded with a VALID tag of a
 *      different value, so the phase exercises the tag comparator, not
 *      just the valid bit)
 *   M: the Phase-B miss must COMPLETE: the unstall pushes the response
 *      (refilled SDRAM data), and a re-request of the same address must
 *      HIT with identical data (line commit + tag write).
 *   C: D-cache hit  at ADDR_D_HIT with expected-rdata check
 *   E: I-cache hit on WAY 1 alone (per-way comparator + hit-way data mux)
 *   F: simultaneous I+D hits in the same cycle (per-cache independence)
 *   H: D-cache miss with BOTH ways valid (neither tag matches)
 *   S: D-cache store hit (posted, no response): data-macro write into the
 *      hit way + dirty bit; a following load returns the stored value and
 *      the line's other doublewords are untouched (byte-strobe positioning)
 *   V: full dirty eviction (set 77, both ways valid): a store makes way
 *      0's line dirty, a miss to the same set evicts it (round-robin
 *      victim, both ways valid) and the writeback must land at the VICTIM's
 *      SDRAM address — re-loading the evicted address returns the stored
 *      value via the writeback round-trip. V4: a store MISS (tag 0x444,
 *      same set) is write-allocated — only the low 4 bytes of doubleword 0
 *      are strobed, so the merged line must keep SDRAM's high 4 bytes.
 *   FI: fence.i (M7): code stored through D into a line I has cached is
 *      seen by I only after fencei_req/ack; dirty lines written back,
 *      D lines kept valid and clean, a miss in flight drained first.
 *   W: idle tail (40 us) so the SDRAM model checks the refresh interval.
 */

module sim_top #(
    // Forwarded to cache_cntrl, one bit per port, [0] = I, [1] = D
    // (make VPARAMS=-GHIT_LAT2=3 for both).
    parameter int HIT_LAT2 = 0
);

    logic clk;
    logic rstn;

    initial clk = 1'b0;
    initial forever #5 clk = ~clk;

    mem_req_t        icache_req;
    mem_rsp_t        icache_rsp;
    mem_req_t        dcache_req;
    mem_rsp_t        dcache_rsp;
    logic            fencei_req;
    wire             fencei_ack;

    wire             sdram_clk_o;
    wire             sdram_cke_o;
    wire             sdram_cs_n_o;
    wire             sdram_cas_n_o;
    wire             sdram_ras_n_o;
    wire             sdram_wen_n_o;
    wire      [ 3:0] sdram_dqm_o;
    wire      [10:0] sdram_addr_o;
    wire      [ 1:0] sdram_ba_o;
    wire      [31:0] sdram_dq_io;

    cache_cntrl #(
        .BOOTROM_FILE("bootrom.hex"),
        .HIT_LAT2    (2'(HIT_LAT2))
    ) u_dut (
        .clk_i             (clk),
        .rstn_i            (rstn),
        .sdram_clk_i       (clk),
        .icache_req_i      (icache_req),
        .icache_rsp_o      (icache_rsp),
        .icache_wready_c_o (),               // region-split readies: CPU-side timing only
        .icache_wready_nc_o(),
        .dcache_req_i      (dcache_req),
        .dcache_rsp_o      (dcache_rsp),
        .fencei_req_i      (fencei_req),
        .fencei_ack_o      (fencei_ack),
        .sdram_clk_o       (sdram_clk_o),
        .sdram_cke_o       (sdram_cke_o),
        .sdram_cs_n_o      (sdram_cs_n_o),
        .sdram_cas_n_o     (sdram_cas_n_o),
        .sdram_ras_n_o     (sdram_ras_n_o),
        .sdram_wen_n_o     (sdram_wen_n_o),
        .sdram_dqm_o       (sdram_dqm_o),
        .sdram_addr_o      (sdram_addr_o),
        .sdram_ba_o        (sdram_ba_o),
        .sdram_dq_io       (sdram_dq_io),
        .dbg_state_o       (),               // board-only debug taps (see fpga_top)
        .dbg_dport_o       (),
        .dbg_cnt_o         (),
        .dbg_acc_o         (),
        .dbg_go_o          (),
        .dbg_rsp_o         (),
        .dbg_tick_o        (),
        .dbg_hb_o          ()
    );

    // Behavioral GW2AR embedded-SDRAM model on the raw pins: the real
    // sdram_controller RTL (inside u_dut) drives it, so the command
    // encoding, ACT/auto-precharge sequencing, and CL=3 read timing are
    // all exercised end-to-end (the old sdram_stub only mirrored the
    // FSM's own placeholder encodings).
    sdram_model u_sdram (
        .clk  (sdram_clk_o),
        .cke  (sdram_cke_o),
        .cs_n (sdram_cs_n_o),
        .ras_n(sdram_ras_n_o),
        .cas_n(sdram_cas_n_o),
        .we_n (sdram_wen_n_o),
        .dqm  (sdram_dqm_o),
        .addr (sdram_addr_o),
        .ba   (sdram_ba_o),
        .dq   (sdram_dq_io)
    );

    // Geometry, derived exactly like cache_cntrl's localparams. Keep in
    // sync with the DUT (a hierarchical u_dut.<localparam> reference is not
    // usable in a constant context here).
    localparam int MEM_SIZE = 23;
    localparam int NBIT_OFFSET = 5;
    localparam int NBIT_SET_IDX = 7;
    localparam int NBIT_WAY = 1;
    localparam int TAG_FIELD_W = MEM_SIZE - NBIT_SET_IDX - NBIT_OFFSET;
    localparam int NBIT_TAG = TAG_FIELD_W + 2;
    localparam int TAG_DATA_W = ((NBIT_TAG + 7) / 8) * 8;

    localparam logic [22:0] ADDR_I_HIT = 23'h3C_D1A5;
    localparam logic [22:0] ADDR_I_MISS = 23'h00_2000;
    localparam logic [22:0] ADDR_D_HIT = 23'h00_0000;

    localparam logic [255:0] LINE_PATTERN =
        256'h8778_7667_6556_5445_4334_3223_2112_1001_DDEE_DDCC_BBAA_9988_7766_5544_3322_1100;

    // Both hit addresses have addr[4:3]=0, so the expected 64-bit response
    // is always doubleword 0 of the preloaded line.
    localparam logic [63:0] EXP_DW0 = LINE_PATTERN[63:0];

    // Phase-D second read: same line as ADDR_I_HIT, doubleword 1.
    localparam logic [22:0] ADDR_I_HIT_DW1 = ADDR_I_HIT + 23'd8;
    localparam logic [63:0] EXP_DW1 = LINE_PATTERN[127:64];

    // Phase-E way-1 hit: way 1 alone is valid in set 40 (tag 0x1AB), with
    // its own line pattern so a stuck-at-way-0 data mux is caught.
    localparam logic [22:0] ADDR_I_WAY1 = 23'h1AB500;
    localparam logic [255:0] LINE_PATTERN_W1 =
        256'hF0E1D2C3B4A5968778695A4B3C2D1E0FDEADBEEFCAFEBABE0123456789ABCDEF;
    localparam logic [63:0] EXP_W1_DW0 = LINE_PATTERN_W1[63:0];

    // Phase-H D-miss with BOTH ways valid: the requested tag (0x300) differs
    // from way 0's (0x111) and way 1's (0x222) in set 41 — only the tag
    // equality can rule out a hit on either way.
    localparam logic [22:0] ADDR_D_MISS2 = 23'h300520;

    localparam int DATA_WORD_I_WAY1 = int'(ADDR_I_WAY1[NBIT_OFFSET+:NBIT_SET_IDX]);

    // Phase-S store value (posted store hit at ADDR_D_HIT, doubleword 0).
    localparam logic [63:0] STORE_VAL = 64'h1234_5678_9ABC_DEF0;

    // Phase S3: partial-strobe store hit (bytes 4 and 5 only) over the
    // STORE_VAL written by Phase S, and the merged value it must produce.
    localparam logic [63:0] PARTIAL_VAL = 64'hFFFF_A5A5_FFFF_FFFF;
    localparam logic [63:0] EXP_PARTIAL = {STORE_VAL[63:48], PARTIAL_VAL[47:32], STORE_VAL[31:0]};

    // Phase-V dirty eviction, set 77 (0x4D): way 0 holds line A (tag 0x111),
    // way 1 holds a valid filler line (tag 0x333), so a miss on tag 0x222
    // forces a round-robin victim (both ways valid). Both addresses are
    // offset 0, so doubleword 0 is the first two SDRAM words of each line.
    localparam logic [22:0] ADDR_A_EV = 23'h1119A0;  // set 77, tag 0x111
    localparam logic [22:0] ADDR_B_EV = 23'h2229A0;  // set 77, tag 0x222
    localparam logic [22:0] ADDR_A_EV_DW1 = ADDR_A_EV + 23'd8;

    // V4/V5 write-allocate test: store-miss into a non-resident line (tag
    // 0x444, same set), strobing only the low 4 bytes of doubleword 0 —
    // the merged line must keep SDRAM's high 4 bytes of that doubleword.
    localparam logic [22:0] ADDR_C_EV = 23'h4449A0;  // set 77, tag 0x444

    // Data-macro line index (addr[NBIT_OFFSET +: NBIT_SET_IDX]). The data
    // macros are 64 bits wide since 2026-11-22: a line occupies LINE_BEATS
    // consecutive words starting at set * LINE_BEATS (see load_line).
    localparam int DATA_WORD_I_HIT = int'(ADDR_I_HIT[NBIT_OFFSET+:NBIT_SET_IDX]);
    localparam int DATA_WORD_D_HIT = int'(ADDR_D_HIT[NBIT_OFFSET+:NBIT_SET_IDX]);

    localparam int LINE_BEATS = 256 / 64;  // 64-bit beats per 32-byte line

    function automatic logic [NBIT_SET_IDX-1:0] set_of(input logic [22:0] addr);
        set_of = addr[NBIT_OFFSET+:NBIT_SET_IDX];
    endfunction

    function automatic logic [TAG_FIELD_W-1:0] tag_of(input logic [22:0] addr);
        tag_of = addr[MEM_SIZE-1:NBIT_OFFSET+NBIT_SET_IDX];
    endfunction

    function automatic logic [TAG_DATA_W-1:0] tag_word(input logic [22:0] addr);
        tag_word = {{(TAG_DATA_W - TAG_FIELD_W - 2) {1'b0}}, tag_of(addr), 1'b0, 1'b1};
    endfunction

    function automatic logic [TAG_DATA_W-1:0] tag_word_v(input logic [TAG_FIELD_W-1:0] t);
        tag_word_v = {{(TAG_DATA_W - TAG_FIELD_W - 2) {1'b0}}, t, 1'b0, 1'b1};
    endfunction

    // SDRAM stub backing-store pattern: mem[i] = 32'hCAFE0000 | i[15:0],
    // i = byte address >> 2. Expected doubleword 0 of the line at a
    // line-aligned address = {word(addr+4), word(addr)}.
    function automatic logic [31:0] sdram_word(input logic [22:0] byte_addr);
        sdram_word = {16'hCAFE, byte_addr[17:2]};
    endfunction

    function automatic logic [63:0] sdram_line_dw0(input logic [22:0] line_addr);
        sdram_line_dw0 = {sdram_word(line_addr + 23'd4), sdram_word(line_addr)};
    endfunction

    // V4/V5: expected doubleword 0 of the write-allocated line — the store
    // strobes only the low 4 bytes, so the high 4 stay the SDRAM pattern.
    localparam logic [63:0] MERGE_VAL = {sdram_word(ADDR_C_EV + 23'd4), STORE_VAL[31:0]};

    initial begin
        $display("[sim_top] TAG_FIELD_W=%0d TAG_DATA_W=%0d", TAG_FIELD_W, TAG_DATA_W);
        $display("[sim_top] I-hit  addr=0x%0h set=%0d tag=0x%0h tagword=0x%0h data_word=%0d",
                 ADDR_I_HIT, set_of(ADDR_I_HIT), tag_of(ADDR_I_HIT), tag_word(ADDR_I_HIT),
                 DATA_WORD_I_HIT);
        $display("[sim_top] I-miss addr=0x%0h set=%0d tag=0x%0h", ADDR_I_MISS, set_of(ADDR_I_MISS),
                 tag_of(ADDR_I_MISS));
        $display("[sim_top] D-hit  addr=0x%0h set=%0d tag=0x%0h tagword=0x%0h data_word=%0d",
                 ADDR_D_HIT, set_of(ADDR_D_HIT), tag_of(ADDR_D_HIT), tag_word(ADDR_D_HIT),
                 DATA_WORD_D_HIT);
    end

    // Tag macro preload: one tag word per set, indexed by the plain set
    // index (the DUT shifts by TAG_BYTES_W itself; native_ram drops those
    // low bits as the intra-word byte select).
    initial begin
        // AFTER the DUT's tag invalidation sweep: cache_cntrl clears every
        // valid bit at reset (it may not trust the state its tag memory
        // wakes up in), so a preload at time 0 would simply be wiped.
        wait (u_dut.tag_init_done);
        @(posedge clk);

        // Way 0 holds a valid tag for the hit addresses, way 1 stays invalid.
        u_dut.gen_way[0].u_itag.mem[set_of(ADDR_I_HIT)] = tag_word(ADDR_I_HIT);
        u_dut.gen_way[1].u_itag.mem[set_of(ADDR_I_HIT)] = {TAG_DATA_W{1'b0}};
        for (int b = 0; b < LINE_BEATS; b++)
        u_dut.gen_way[0].u_icache.mem[(DATA_WORD_I_HIT)*LINE_BEATS+b] = LINE_PATTERN[b*64+:64];

        u_dut.gen_way[0].u_dtag.mem[set_of(ADDR_D_HIT)] = tag_word(ADDR_D_HIT);
        u_dut.gen_way[1].u_dtag.mem[set_of(ADDR_D_HIT)] = {TAG_DATA_W{1'b0}};
        for (int b = 0; b < LINE_BEATS; b++)
        u_dut.gen_way[0].u_dcache.mem[(DATA_WORD_D_HIT)*LINE_BEATS+b] = LINE_PATTERN[b*64+:64];

        // Phase-B miss set: a VALID tag whose value differs from the
        // requested one, so only the tag equality can rule out a hit.
        u_dut.gen_way[0].u_itag.mem[set_of(ADDR_I_MISS)] = {{(TAG_DATA_W - TAG_FIELD_W - 2) {1'b0}},
                                                            11'h555, 1'b0, 1'b1};
        u_dut.gen_way[1].u_itag.mem[set_of(ADDR_I_MISS)] = {TAG_DATA_W{1'b0}};

        // Phase-E way-1 hit set: way 1 valid with its own tag and line,
        // way 0 invalid.
        u_dut.gen_way[0].u_itag.mem[set_of(ADDR_I_WAY1)] = {TAG_DATA_W{1'b0}};
        u_dut.gen_way[1].u_itag.mem[set_of(ADDR_I_WAY1)] = tag_word(ADDR_I_WAY1);
        for (int b = 0; b < LINE_BEATS; b++)
        u_dut.gen_way[1].u_icache.mem[(DATA_WORD_I_WAY1)*LINE_BEATS+b] = LINE_PATTERN_W1[b*64+:64];

        // Phase-H D-miss set: BOTH ways valid, neither matching the
        // requested tag.
        u_dut.gen_way[0].u_dtag.mem[set_of(ADDR_D_MISS2)] = tag_word_v(11'h111);
        u_dut.gen_way[1].u_dtag.mem[set_of(ADDR_D_MISS2)] = tag_word_v(11'h222);

        // Phase-V eviction set 77: way 0 = line A (tag 0x111), way 1 = a
        // valid filler line (tag 0x333, clean). Both valid, so the eviction
        // victim is the round-robin pointer (way 0 first — line A).
        u_dut.gen_way[0].u_dtag.mem[set_of(ADDR_A_EV)]    = tag_word_v(11'h111);
        u_dut.gen_way[1].u_dtag.mem[set_of(ADDR_A_EV)]    = tag_word_v(11'h333);
        for (int b = 0; b < LINE_BEATS; b++)
        u_dut.gen_way[0].u_dcache.mem[(set_of(ADDR_A_EV))*LINE_BEATS+b] = LINE_PATTERN[b*64+:64];
        for (int b = 0; b < LINE_BEATS; b++)
        u_dut.gen_way[1].u_dcache.mem[(set_of(ADDR_A_EV))*LINE_BEATS+b] = LINE_PATTERN_W1[b*64+:64];
    end

    // Watchdog budget: the 200 us SDRAM power-up wait (20 000 cycles at
    // this 100 MHz clock) plus the test itself.
    localparam int N_CYCLES = 80000;
    integer error_count;
    integer wait_rsp;
    integer wait_fsm;
    logic   saw_fsm;

    // Scratch for the handshaking phases (R/X/Y/Z) below.
    logic [63:0] rd_d, rd_i;
    logic ok_d, ok_i;

    // Bootrom image (sim/bootrom.hex): word i = {B007_0000+i, C0DE_0000+i}.
    function automatic logic [63:0] boot_word(input int i);
        boot_word = {32'hB007_0000 + 32'(i), 32'hC0DE_0000 + 32'(i)};
    endfunction

    // SDRAM byte address of a doubleword, as the CPU sees it.
    function automatic logic [63:0] a64(input logic [23:0] a);
        a64 = {{(64 - 24) {1'b0}}, a};
    endfunction

    // -----------------------------------------------------------------
    // Port drivers. The phases below mix cached, uncached and bypassed
    // accesses whose latencies differ by two orders of magnitude, so they
    // handshake instead of counting cycles: assert until wready, one edge
    // to be accepted, then wait for the response (a load) or for the port
    // to go idle again (a posted store).
    // -----------------------------------------------------------------
    task automatic d_access(input logic [63:0] addr, input logic we, input logic [63:0] wdata,
                            input logic [7:0] wstrb, output logic [63:0] rdata, output logic ok);
        int guard;
        dcache_req.valid  = 1'b1;
        dcache_req.we     = we;
        dcache_req.addr   = addr;
        dcache_req.wdata  = wdata;
        dcache_req.wstrb  = wstrb;
        dcache_req.rready = 1'b1;
        guard             = 0;
        while (!dcache_rsp.wready && guard < 2000) begin
            @(posedge clk);
            guard = guard + 1;
        end
        @(posedge clk);  // accepted at this edge
        dcache_req.valid = 1'b0;
        dcache_req.we    = 1'b0;
        rdata            = '0;
        ok               = 1'b0;
        guard            = 0;
        if (we) begin
            while (!dcache_rsp.wready && guard < 2000) begin
                @(posedge clk);
                guard = guard + 1;
            end
            ok = dcache_rsp.wready;
        end else begin
            while (!dcache_rsp.rvalid && guard < 2000) begin
                @(posedge clk);
                guard = guard + 1;
            end
            ok    = dcache_rsp.rvalid;
            rdata = dcache_rsp.rdata;
            @(posedge clk);  // rready is high: the head pops here
        end
    endtask

    task automatic i_load(input logic [63:0] addr, output logic [63:0] rdata, output logic ok);
        int guard;
        icache_req.valid  = 1'b1;
        icache_req.we     = 1'b0;
        icache_req.addr   = addr;
        icache_req.rready = 1'b1;
        guard             = 0;
        while (!icache_rsp.wready && guard < 2000) begin
            @(posedge clk);
            guard = guard + 1;
        end
        @(posedge clk);
        icache_req.valid = 1'b0;
        rdata            = '0;
        ok               = 1'b0;
        guard            = 0;
        while (!icache_rsp.rvalid && guard < 2000) begin
            @(posedge clk);
            guard = guard + 1;
        end
        ok    = icache_rsp.rvalid;
        rdata = icache_rsp.rdata;
        @(posedge clk);
    endtask

    // -----------------------------------------------------------------
    // I-port in-order checking (Phase O). The native protocol is in order:
    // the CPU's fetch matches responses to requests by COUNT (it even drops
    // the responses of killed requests that way), so every accepted read
    // must come back in accept order. The monitor logs every I response
    // popped while o_mon is set; i_stream issues back-to-back reads with
    // rready held high, the way the fetch stage does.
    // -----------------------------------------------------------------
    bit          o_mon;
    logic [63:0] o_rsp   [8];
    int          o_rsp_n;
    always @(posedge clk) begin
        if (o_mon && icache_rsp.rvalid && icache_req.rready) begin
            if (o_rsp_n < 8) o_rsp[o_rsp_n] = icache_rsp.rdata;
            o_rsp_n = o_rsp_n + 1;
        end
    end

    task automatic i_stream(input logic [22:0] a0, input logic [22:0] a1, input logic [22:0] a2,
                            input logic [22:0] a3, input int n);
        logic [22:0] addrs[4];
        int guard;
        addrs             = '{a0, a1, a2, a3};
        icache_req.rready = 1'b1;
        icache_req.we     = 1'b0;
        for (int i = 0; i < n; i++) begin
            icache_req.valid = 1'b1;
            icache_req.addr  = {{(64 - 23) {1'b0}}, addrs[i]};
            guard            = 0;
            while (!icache_rsp.wready && guard < 4000) begin
                @(posedge clk);
                guard = guard + 1;
            end
            @(posedge clk);  // accepted at this edge
        end
        icache_req.valid = 1'b0;
        guard            = 0;
        while (o_rsp_n < n && guard < 4000) begin
            @(posedge clk);
            guard = guard + 1;
        end
        repeat (2) @(posedge clk);
    endtask

    // Expected doubleword at any SDRAM address (the model's backing pattern).
    function automatic logic [63:0] sdram_dw(input logic [22:0] a);
        sdram_dw = {sdram_word({a[22:3], 3'b100}), sdram_word({a[22:3], 3'b000})};
    endfunction

    task automatic o_check(input string tag, input logic [22:0] a0, input logic [22:0] a1,
                           input logic [22:0] a2, input logic [22:0] a3, input int n);
        logic [22:0] addrs[4];
        logic ok;
        addrs = '{a0, a1, a2, a3};
        ok    = (o_rsp_n == n);
        for (int i = 0; i < n; i++) if (o_rsp[i] !== sdram_dw(addrs[i])) ok = 1'b0;
        if (!ok) begin
            error_count = error_count + 1;
            $display("FAIL  %s: I responses out of order or wrong (%0d of %0d):", tag, o_rsp_n, n);
            for (int i = 0; i < n; i++)
            $display("        req %06h expect %h got %h", addrs[i], sdram_dw(addrs[i]), o_rsp[i]);
        end else begin
            $display("PASS  %s: %0d I responses in accept order", tag, n);
        end
    endtask

    // -----------------------------------------------------------------
    // fence.i (Phase FI). Raise the level request, hold it until the
    // one-cycle ack, drop it the next cycle (what the CPU's EX_FENCEI
    // does). Reports the ack width, whether both ports held wready low
    // while the request was pending, and the cycles it took.
    // -----------------------------------------------------------------
    task automatic fence_i(output logic ok, output int cycles, output bit ports_held);
        int guard;
        fencei_req = 1'b1;
        ports_held = 1'b1;
        guard      = 0;
        @(posedge clk);
        while (!fencei_ack && guard < 20000) begin
            if (icache_rsp.wready || dcache_rsp.wready) ports_held = 1'b0;
            @(posedge clk);
            guard = guard + 1;
        end
        ok     = fencei_ack;
        cycles = guard;
        // Still high in the ack cycle, as the CPU leaves it: the ack must
        // be a single pulse and must not start a second flush.
        @(posedge clk);
        if (fencei_ack) ok = 1'b0;
        fencei_req = 1'b0;
        @(posedge clk);
        if (fencei_ack || (u_dut.state_q != 0)) ok = 1'b0;
    endtask

    task automatic fi_expect(input string tag, input logic [63:0] got, input logic [63:0] exp,
                             input logic ok);
        if (!ok || got !== exp) begin
            error_count = error_count + 1;
            $display("FAIL  %s (ok=%0d expected %h got %h)", tag, ok, exp, got);
        end else begin
            $display("PASS  %s (%h)", tag, got);
        end
    endtask

    // Phase-FI addresses: sets no other phase touches.
    localparam logic [22:0] ADDR_FI_CODE = 23'h06ADC0;  // set 110: I-cached, then rewritten via D
    localparam logic [22:0] ADDR_FI_DIRTY = 23'h07BDE0;  // set 111: dirty D line, D only
    localparam logic [22:0] ADDR_FI_MISS = 23'h08CE00;  // set 112: I miss in flight at the fence
    localparam logic [22:0] ADDR_FI_DW0 = ADDR_FI_DIRTY + 23'd16;  // its SDRAM words
    localparam logic [22:0] ADDR_FI_DW1 = ADDR_FI_DIRTY + 23'd20;
    localparam logic [63:0] FI_NEW0 = 64'h0000_0013_0010_0093;  // "new code" doublewords
    localparam logic [63:0] FI_NEW1 = 64'h0080_0067_00A5_0513;
    localparam logic [63:0] FI_NEW2 = 64'hD1D7_D1D7_5EED_F00D;

    // Phase-O addresses: lines in sets no other phase touches.
    localparam logic [22:0] ADDR_O_HIT = 23'h1A0CA0;  // set 101, primed into the cache
    localparam logic [22:0] ADDR_O_M1 = 23'h2B0C80;  // set 100, misses (O1)
    localparam logic [22:0] ADDR_O_M2 = 23'h3C0CC0;  // set 102, misses (O2)
    localparam logic [22:0] ADDR_O_M3 = 23'h4D0CE0;  // set 103, misses (O3)
    localparam logic [22:0] ADDR_O_DM = 23'h5E0D00;  // set 104, D-port miss traffic

    initial begin
        error_count = 0;
        o_mon       = 1'b0;
        o_rsp_n     = 0;
        rstn        = 1'b0;
        icache_req  = '0;
        dcache_req  = '0;
        fencei_req  = 1'b0;

        repeat (2) @(posedge clk);
        rstn = 1'b1;
        repeat (2) @(posedge clk);

        // SDRAM power-up wait: cache_cntrl holds the controller in reset
        // for SDRAM_INIT_US (200 us) so the device sees the NOP-only
        // window a real part requires. Nothing that touches the SDRAM can
        // work before that, and the model now flags any command issued
        // early, so the test waits it out rather than starting into a
        // device that would have ignored everything.
        wait (u_dut.init_done);
        repeat (4) @(posedge clk);

        // ---- Phase A: I-cache hit. Poll the CPU-facing rvalid (the internal
        // hit signal is a one-cycle pulse per lookup, not a steady level).
        // ----
        icache_req.valid  = 1'b1;
        icache_req.we     = 1'b0;
        icache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_I_HIT};
        icache_req.rready = 1'b1;

        wait_rsp          = 0;
        while (!icache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!icache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  A: no icache rvalid at 0x%0h within %0d cycles", ADDR_I_HIT, wait_rsp);
        end else if (icache_rsp.rdata !== EXP_DW0) begin
            error_count = error_count + 1;
            $display("FAIL  A: icache rdata at 0x%0h expected %h, got %h", ADDR_I_HIT, EXP_DW0,
                     icache_rsp.rdata);
        end else begin
            $display("PASS  A: icache HIT at 0x%0h (set=%0d rdata=%h, %0d cycles)", ADDR_I_HIT,
                     set_of(ADDR_I_HIT), icache_rsp.rdata, wait_rsp);
        end

        // ---- Phase D: I-port held response + 2 outstanding reads.
        // A is issued with rready=0: its response must be HELD in the
        // response queue, not lost. B (same line, next doubleword) is
        // issued while A is unconsumed — 2 outstanding reads, I-port only.
        // Both responses must arrive in order (A first, then B), and wready
        // must drop once both units are in flight.
        // ----
        // (Historically ran before the miss phases because a miss wedged
        // the I-port until the Phase-4 unstall existed; the ordering is now
        // only conventional.)
        icache_req.valid = 1'b0;  // drain Phase A's in-flight duplicates
        repeat (4) @(posedge clk);

        icache_req.valid  = 1'b1;
        icache_req.we     = 1'b0;
        icache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_I_HIT};
        icache_req.rready = 1'b0;  // hold A's response
        @(posedge clk);  // A accepted
        icache_req.addr = {{(64 - 23) {1'b0}}, ADDR_I_HIT_DW1};
        @(posedge clk);  // B accepted while A is unconsumed
        icache_req.valid = 1'b0;  // stop issuing; A and B are in flight

        wait_rsp         = 0;
        while (!icache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        repeat (3) @(posedge clk);  // rready still 0: response must be held
        if (!icache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  D1: icache response not held with rready=0");
        end else if (icache_rsp.rdata !== EXP_DW0) begin
            error_count = error_count + 1;
            $display("FAIL  D1: held icache rdata expected %h, got %h", EXP_DW0, icache_rsp.rdata);
        end else begin
            $display("PASS  D1: icache response held with rready=0 (rdata=%h)", icache_rsp.rdata);
        end
        if (icache_rsp.wready) begin
            error_count = error_count + 1;
            $display("FAIL  D2: wready high with 2 outstanding I-port reads");
        end else begin
            $display("PASS  D2: wready low with 2 outstanding I-port reads");
        end

        // Consume both, in accept order (A is held at the head).
        icache_req.rready = 1'b1;
        @(posedge clk);  // pops A; B must now be at the head
        if (!icache_rsp.rvalid || icache_rsp.rdata !== EXP_DW1) begin
            error_count = error_count + 1;
            $display(
                "FAIL  D3: second outstanding response missing/out of order (rvalid=%b rdata=%h)",
                icache_rsp.rvalid, icache_rsp.rdata);
        end else begin
            $display("PASS  D3: 2 outstanding reads returned in order (A=%h B=%h)", EXP_DW0,
                     EXP_DW1);
        end
        @(posedge clk);  // pops B; the queue must drain
        if (icache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  D4: rvalid stuck after both responses consumed");
        end else begin
            $display("PASS  D4: response queue empty after both consumed");
        end
        repeat (2) @(posedge clk);

        // ---- Phase E: I-cache hit on WAY 1 (way 1 alone is valid in set
        // 40, with its own line pattern). Exercises the per-way tag
        // comparator and the hit-way data mux — a stuck-at-way-0 mux or a
        // comparator that ignores way 1 is caught by the rdata check.
        // ----
        icache_req.valid  = 1'b1;
        icache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_I_WAY1};
        icache_req.rready = 1'b1;
        wait_rsp          = 0;
        while (!icache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!icache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  E: no icache rvalid at 0x%0h (way-1 hit)", ADDR_I_WAY1);
        end else if (icache_rsp.rdata !== EXP_W1_DW0) begin
            error_count = error_count + 1;
            $display("FAIL  E: way-1 icache rdata at 0x%0h expected %h, got %h", ADDR_I_WAY1,
                     EXP_W1_DW0, icache_rsp.rdata);
        end else begin
            $display("PASS  E: icache WAY-1 HIT at 0x%0h (set=%0d tag=%0h rdata=%h)", ADDR_I_WAY1,
                     set_of(ADDR_I_WAY1), tag_of(ADDR_I_WAY1), icache_rsp.rdata);
        end
        icache_req.valid = 1'b0;
        repeat (4) @(posedge clk);  // drain in-flight duplicates

        // ---- Phase F: simultaneous I+D hits — one request per cache in
        // the same cycle. Both must be accepted and both responses must
        // carry their own cache's data (per-cache independence).
        // ----
        icache_req.valid  = 1'b1;
        icache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_I_HIT};
        icache_req.rready = 1'b1;
        dcache_req.valid  = 1'b1;
        dcache_req.we     = 1'b0;
        dcache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_D_HIT};
        dcache_req.rready = 1'b1;

        wait_rsp          = 0;
        while (!icache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        wait_fsm = 0;
        while (!dcache_rsp.rvalid && wait_fsm < 20) begin
            @(posedge clk);
            wait_fsm = wait_fsm + 1;
        end
        if (!icache_rsp.rvalid || icache_rsp.rdata !== EXP_DW0) begin
            error_count = error_count + 1;
            $display("FAIL  F: simultaneous I response wrong (rvalid=%b rdata=%h)",
                     icache_rsp.rvalid, icache_rsp.rdata);
        end else if (!dcache_rsp.rvalid || dcache_rsp.rdata !== EXP_DW0) begin
            error_count = error_count + 1;
            $display("FAIL  F: simultaneous D response wrong (rvalid=%b rdata=%h)",
                     dcache_rsp.rvalid, dcache_rsp.rdata);
        end else begin
            $display("PASS  F: simultaneous I+D hits both served (I rdata=%h D rdata=%h)",
                     icache_rsp.rdata, dcache_rsp.rdata);
        end
        icache_req.valid = 1'b0;
        dcache_req.valid = 1'b0;
        repeat (4) @(posedge clk);  // drain

        // ---- Phase B: I-cache miss. The set is preloaded with a VALID tag
        // of a different value, so a broken comparator yields a hit loop
        // and the FSM never leaves S_IDLE (caught by the timeout).
        // ----
        icache_req.valid = 1'b1;  // Phase F cleared it; re-issue
        icache_req.we    = 1'b0;
        icache_req.addr  = {{(64 - 23) {1'b0}}, ADDR_I_MISS};
        wait_fsm         = 0;
        while (u_dut.state_q == 0 && wait_fsm < 30) begin
            @(posedge clk);
            wait_fsm = wait_fsm + 1;
        end
        if (u_dut.state_q == 0) begin
            error_count = error_count + 1;
            $display("FAIL  B: miss at 0x%0h never reached the FSM (S_IDLE for %0d cycles)",
                     ADDR_I_MISS, wait_fsm);
        end else begin
            $display("PASS  B: icache MISS at 0x%0h (FSM state=%0s after %0d cycles)", ADDR_I_MISS,
                     u_dut.state_q.name(), wait_fsm);
        end

        icache_req.valid = 1'b0;
        repeat (2) @(posedge clk);

        // ---- Phase M: the Phase-B miss must COMPLETE (Phase 4 unstall):
        // the response pushed at the unstall carries the refilled SDRAM
        // data, and a re-request of the same address must HIT with
        // identical data (line commit + tag write into the victim way),
        // without re-entering the miss FSM.
        // ----
        wait_fsm = 0;
        while ((u_dut.state_q != 0 || u_dut.slot_miss_wait[0]) && wait_fsm < 400) begin
            @(posedge clk);  // let the Phase-B transit (and any duplicate
            // re-accepted request while valid was held) finish: the FSM
            // parks in S_IDLE for a cycle between back-to-back transits,
            // so state_q==0 alone is not "settled"
            wait_fsm = wait_fsm + 1;
        end
        repeat (4) @(posedge clk);  // drain leftover queue entries (rready=1)

        icache_req.valid  = 1'b1;
        icache_req.we     = 1'b0;
        icache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_I_MISS};
        icache_req.rready = 1'b1;
        wait_rsp          = 0;
        saw_fsm           = 0;
        while (!icache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
            if (u_dut.state_q != 0) saw_fsm = 1;
        end
        if (!icache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  M: no icache rvalid at 0x%0h within %0d cycles", ADDR_I_MISS, wait_rsp);
        end else if (icache_rsp.rdata !== sdram_line_dw0(ADDR_I_MISS)) begin
            error_count = error_count + 1;
            $display("FAIL  M: refilled icache rdata at 0x%0h expected %h, got %h", ADDR_I_MISS,
                     sdram_line_dw0(ADDR_I_MISS), icache_rsp.rdata);
        end else if (saw_fsm) begin
            error_count = error_count + 1;
            $display("FAIL  M: re-request of refilled line re-entered the miss FSM");
        end else begin
            $display("PASS  M: icache miss completed, refill served then HIT (rdata=%h)",
                     icache_rsp.rdata);
        end
        icache_req.valid = 1'b0;
        repeat (2) @(posedge clk);

        // ---- Phase C: D-cache hit ----
        dcache_req.valid  = 1'b1;
        dcache_req.we     = 1'b0;
        dcache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_D_HIT};
        dcache_req.rready = 1'b1;
        wait_rsp          = 0;
        while (!dcache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!dcache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  C: no dcache rvalid at 0x%0h within %0d cycles", ADDR_D_HIT, wait_rsp);
        end else if (dcache_rsp.rdata !== EXP_DW0) begin
            error_count = error_count + 1;
            $display("FAIL  C: dcache rdata at 0x%0h expected %h, got %h", ADDR_D_HIT, EXP_DW0,
                     dcache_rsp.rdata);
        end else begin
            $display("PASS  C: dcache HIT at 0x%0h (set=%0d rdata=%h, %0d cycles)", ADDR_D_HIT,
                     set_of(ADDR_D_HIT), dcache_rsp.rdata, wait_rsp);
        end
        dcache_req.valid = 1'b0;

        // ---- Phase H: D-cache miss with BOTH ways valid (set 41: way 0
        // tag 0x111, way 1 tag 0x222, requested 0x300) — the miss-detection
        // half of an eviction: neither valid-but-different tag may produce
        // a false hit, and the FSM must take the miss (which now completes
        // and unstalls the port; the completion datapath is checked in M/V).
        // ----
        wait_fsm         = 0;
        while (u_dut.state_q != 0 && wait_fsm < 400) begin
            @(posedge clk);  // let any in-flight FSM transit settle
            wait_fsm = wait_fsm + 1;
        end
        repeat (4) @(posedge clk);  // drain Phase-C leftovers (rready=1 pops them)
        dcache_req.valid  = 1'b1;
        dcache_req.we     = 1'b0;
        dcache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_D_MISS2};
        dcache_req.rready = 1'b1;
        wait_fsm          = 0;
        while (u_dut.state_q == 0 && !dcache_rsp.rvalid && wait_fsm < 30) begin
            @(posedge clk);
            wait_fsm = wait_fsm + 1;
        end
        if (dcache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  H: FALSE HIT at 0x%0h (both ways valid, neither tag matches; rdata=%h)",
                     ADDR_D_MISS2, dcache_rsp.rdata);
        end else if (u_dut.state_q == 0) begin
            error_count = error_count + 1;
            $display("FAIL  H: miss at 0x%0h never reached the FSM (S_IDLE for %0d cycles)",
                     ADDR_D_MISS2, wait_fsm);
        end else begin
            $display("PASS  H: dcache MISS with both ways valid at 0x%0h (FSM state=%0s)",
                     ADDR_D_MISS2, u_dut.state_q.name());
        end
        dcache_req.valid = 1'b0;

        // ---- Phase S: D-cache store hit (posted). The store must NOT
        // produce a response; the data-macro write into the hit way and the
        // dirty-bit tag write land at the tag-answer pulse. A following
        // load of the same doubleword must return the stored value, and the
        // line's other doublewords must be untouched (byte-strobe
        // positioning at cmp_dw_sel_q).
        // ----
        wait_fsm         = 0;
        while ((u_dut.state_q != 0 || u_dut.slot_miss_wait[1]) && wait_fsm < 400) begin
            @(posedge clk);  // let the Phase-H transit (and any duplicate
            // re-accepted request while valid was held) finish
            wait_fsm = wait_fsm + 1;
        end
        repeat (4) @(posedge clk);  // drain Phase-H leftovers (rready=1 pops them)

        dcache_req.valid  = 1'b1;
        dcache_req.we     = 1'b1;
        dcache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_D_HIT};
        dcache_req.wdata  = STORE_VAL;
        dcache_req.wstrb  = 8'hFF;  // all 8 bytes of doubleword 0
        dcache_req.rready = 1'b1;
        repeat (4) @(posedge clk);  // accept -> lookup -> pulse/write (posted)
        dcache_req.valid = 1'b0;
        dcache_req.we    = 1'b0;
        repeat (2) @(posedge clk);
        if (dcache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  S0: posted store produced a response (rdata=%h)", dcache_rsp.rdata);
        end else begin
            $display("PASS  S0: posted store hit, no response");
        end

        // Load back the stored doubleword.
        dcache_req.valid = 1'b1;
        dcache_req.addr  = {{(64 - 23) {1'b0}}, ADDR_D_HIT};
        wait_rsp         = 0;
        while (!dcache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!dcache_rsp.rvalid || dcache_rsp.rdata !== STORE_VAL) begin
            error_count = error_count + 1;
            $display("FAIL  S1: stored doubleword not read back (rvalid=%b expected %h got %h)",
                     dcache_rsp.rvalid, STORE_VAL, dcache_rsp.rdata);
        end else begin
            $display("PASS  S1: stored doubleword read back (rdata=%h)", dcache_rsp.rdata);
        end
        dcache_req.valid = 1'b0;
        repeat (2) @(posedge clk);

        // Load the next doubleword: must be untouched by the store above.
        dcache_req.valid = 1'b1;
        dcache_req.addr  = {{(64 - 23) {1'b0}}, ADDR_D_HIT + 23'd8};
        wait_rsp         = 0;
        while (!dcache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!dcache_rsp.rvalid || dcache_rsp.rdata !== EXP_DW1) begin
            error_count = error_count + 1;
            $display("FAIL  S2: store clobbered the next doubleword (rvalid=%b expected %h got %h)",
                     dcache_rsp.rvalid, EXP_DW1, dcache_rsp.rdata);
        end else begin
            $display("PASS  S2: next doubleword untouched by store (rdata=%h)", dcache_rsp.rdata);
        end
        dcache_req.valid = 1'b0;
        repeat (2) @(posedge clk);

        // ---- Phase S3: PARTIAL-strobe store hit. The data macros take
        // whole-word writes only (native_ram BYTE_WRITE=0 — Gowin BSRAM
        // has no byte write enable, and inferring one costs 4x the
        // blocks), so a partial store is a read-modify-write of the line
        // the hit way already has on its output. Bytes 4-5 of doubleword 0
        // must change and every other byte of the line must survive.
        // ----
        dcache_req.valid  = 1'b1;
        dcache_req.we     = 1'b1;
        dcache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_D_HIT};
        dcache_req.wdata  = PARTIAL_VAL;
        dcache_req.wstrb  = 8'h30;  // bytes 4 and 5 only
        dcache_req.rready = 1'b1;
        repeat (4) @(posedge clk);
        dcache_req.valid = 1'b0;
        dcache_req.we    = 1'b0;
        repeat (2) @(posedge clk);

        dcache_req.valid = 1'b1;
        dcache_req.addr  = {{(64 - 23) {1'b0}}, ADDR_D_HIT};
        wait_rsp         = 0;
        while (!dcache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!dcache_rsp.rvalid || dcache_rsp.rdata !== EXP_PARTIAL) begin
            error_count = error_count + 1;
            $display(
                "FAIL  S3: partial-strobe store hit merged wrong (rvalid=%b expected %h got %h)",
                dcache_rsp.rvalid, EXP_PARTIAL, dcache_rsp.rdata);
        end else begin
            $display("PASS  S3: partial-strobe store hit merged (rdata=%h)", dcache_rsp.rdata);
        end
        dcache_req.valid = 1'b0;
        repeat (2) @(posedge clk);

        // Neighbouring doubleword must still be untouched after the
        // read-modify-write of doubleword 0.
        dcache_req.valid = 1'b1;
        dcache_req.addr  = {{(64 - 23) {1'b0}}, ADDR_D_HIT + 23'd8};
        wait_rsp         = 0;
        while (!dcache_rsp.rvalid && wait_rsp < 20) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!dcache_rsp.rvalid || dcache_rsp.rdata !== EXP_DW1) begin
            error_count = error_count + 1;
            $display("FAIL  S4: partial store clobbered the next doubleword (expected %h got %h)",
                     EXP_DW1, dcache_rsp.rdata);
        end else begin
            $display("PASS  S4: next doubleword untouched by the partial store");
        end
        dcache_req.valid = 1'b0;
        repeat (2) @(posedge clk);

        // ---- Phase V: full dirty eviction (D-cache, set 77, both ways
        // valid). Way 0 holds line A (tag 0x111); a store makes it dirty,
        // then a miss on tag 0x222 (same set) evicts it — victim = way 0
        // (round-robin, both ways valid). The writeback must land at the
        // VICTIM's address: re-loading A must miss again and return the
        // STORED value through the writeback round-trip. A writeback to the
        // wrong address (e.g. the missing line's) fails V2; a clobbered
        // refill fails V1.
        // ----
        // 1. Store to A (way-0 hit in set 77): dw0 = STORE_VAL, dirty=1.
        dcache_req.valid  = 1'b1;
        dcache_req.we     = 1'b1;
        dcache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_A_EV};
        dcache_req.wdata  = STORE_VAL;
        dcache_req.wstrb  = 8'hFF;
        dcache_req.rready = 1'b1;
        repeat (4) @(posedge clk);
        dcache_req.valid = 1'b0;
        dcache_req.we    = 1'b0;
        repeat (2) @(posedge clk);

        // 2. Load B (set 77, tag 0x222): miss; victim way 0 is dirty ->
        //    writeback + refill; response must be B's own SDRAM pattern.
        dcache_req.valid = 1'b1;
        dcache_req.addr  = {{(64 - 23) {1'b0}}, ADDR_B_EV};
        wait_rsp         = 0;
        while (!dcache_rsp.rvalid && wait_rsp < 400) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!dcache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  V1: evicting miss at 0x%0h never completed", ADDR_B_EV);
        end else if (dcache_rsp.rdata !== sdram_line_dw0(ADDR_B_EV)) begin
            error_count = error_count + 1;
            $display("FAIL  V1: B's refill data wrong after eviction (expected %h got %h)",
                     sdram_line_dw0(ADDR_B_EV), dcache_rsp.rdata);
        end else begin
            $display("PASS  V1: dirty eviction completed, B served (rdata=%h)", dcache_rsp.rdata);
        end
        dcache_req.valid = 1'b0;
        repeat (2) @(posedge clk);

        // 3. Load A again: it was evicted in step 2, so this misses again
        //    (victim = way 1, the clean filler — no writeback) and must
        //    read back the line written back in step 2: dw0 = STORE_VAL.
        dcache_req.valid = 1'b1;
        dcache_req.addr  = {{(64 - 23) {1'b0}}, ADDR_A_EV};
        wait_rsp         = 0;
        while (!dcache_rsp.rvalid && wait_rsp < 400) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!dcache_rsp.rvalid) begin
            error_count = error_count + 1;
            $display("FAIL  V2: re-load of evicted address 0x%0h never completed", ADDR_A_EV);
        end else if (dcache_rsp.rdata !== STORE_VAL) begin
            error_count = error_count + 1;
            $display("FAIL  V2: evicted line lost/corrupted by writeback (expected %h got %h)",
                     STORE_VAL, dcache_rsp.rdata);
        end else begin
            $display("PASS  V2: evicted line survived the writeback round-trip (rdata=%h)",
                     dcache_rsp.rdata);
        end
        dcache_req.valid = 1'b0;
        repeat (2) @(posedge clk);

        // 4. dw1 of A: the store only touched dw0, so the rest of the line
        //    must still be the preloaded pattern after both round-trips.
        dcache_req.valid = 1'b1;
        dcache_req.addr  = {{(64 - 23) {1'b0}}, ADDR_A_EV_DW1};
        wait_rsp         = 0;
        while (!dcache_rsp.rvalid && wait_rsp < 400) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!dcache_rsp.rvalid || dcache_rsp.rdata !== EXP_DW1) begin
            error_count = error_count + 1;
            $display(
                "FAIL  V3: line's second doubleword wrong after round-trip (expected %h got %h)",
                EXP_DW1, dcache_rsp.rdata);
        end else begin
            $display("PASS  V3: rest of line intact after round-trip (rdata=%h)", dcache_rsp.rdata);
        end
        dcache_req.valid  = 1'b0;

        // 5. Store MISS (write-allocate): storing to a non-resident line
        //    (tag 0x444, set 77) must refill, merge the store into the
        //    line, and commit it DIRTY; a re-load returns the stored value.
        dcache_req.valid  = 1'b1;
        dcache_req.we     = 1'b1;
        dcache_req.addr   = {{(64 - 23) {1'b0}}, ADDR_C_EV};
        dcache_req.wdata  = STORE_VAL;
        dcache_req.wstrb  = 8'h0F;  // only the low 4 bytes of doubleword 0
        dcache_req.rready = 1'b1;
        repeat (4) @(posedge clk);
        dcache_req.valid = 1'b0;
        dcache_req.we    = 1'b0;
        wait_fsm         = 0;
        while ((u_dut.state_q != 0 || u_dut.slot_miss_wait[1]) && wait_fsm < 400) begin
            @(posedge clk);  // let the write-allocate refill finish
            wait_fsm = wait_fsm + 1;
        end
        repeat (4) @(posedge clk);  // drain leftovers (rready=1 pops them)

        dcache_req.valid = 1'b1;
        dcache_req.addr  = {{(64 - 23) {1'b0}}, ADDR_C_EV};
        wait_rsp         = 0;
        while (!dcache_rsp.rvalid && wait_rsp < 400) begin
            @(posedge clk);
            wait_rsp = wait_rsp + 1;
        end
        if (!dcache_rsp.rvalid || dcache_rsp.rdata !== MERGE_VAL) begin
            error_count = error_count + 1;
            $display("FAIL  V4: write-allocated store-merge wrong (rvalid=%b expected %h got %h)",
                     dcache_rsp.rvalid, MERGE_VAL, dcache_rsp.rdata);
        end else begin
            $display("PASS  V4: store miss write-allocated + merged (rdata=%h)", dcache_rsp.rdata);
        end
        dcache_req.valid = 1'b0;

        // ---- Phase R: bootrom (0x80_0000, read-only, both ports).
        // The image is sim/bootrom.hex; word i sits at BOOTROM_BASE + 8*i.
        // ----
        d_access(a64(24'h80_0000 + 24'd16), 1'b0, '0, 8'h00, rd_d, ok_d);
        if (!ok_d || rd_d !== boot_word(2)) begin
            error_count = error_count + 1;
            $display("FAIL  R1: bootrom D-port read (ok=%b expected %h got %h)", ok_d, boot_word(2
                     ), rd_d);
        end else begin
            $display("PASS  R1: bootrom read on the D port (rdata=%h)", rd_d);
        end

        i_load(a64(24'h80_0000 + 24'd40), rd_i, ok_i);
        if (!ok_i || rd_i !== boot_word(5)) begin
            error_count = error_count + 1;
            $display("FAIL  R2: bootrom I-port read (ok=%b expected %h got %h)", ok_i, boot_word(5
                     ), rd_i);
        end else begin
            $display("PASS  R2: bootrom read on the I port (rdata=%h)", rd_i);
        end

        // Both ports at once: the bootrom is ONE macro, so the two
        // requests are arbitrated. Both answers must still be right.
        fork
            i_load(a64(24'h80_0000 + 24'd8), rd_i, ok_i);
            d_access(a64(24'h80_0000 + 24'd2040), 1'b0, '0, 8'h00, rd_d, ok_d);
        join
        if (!ok_i || rd_i !== boot_word(1) || !ok_d || rd_d !== boot_word(255)) begin
            error_count = error_count + 1;
            $display("FAIL  R3: arbitrated bootrom reads (I ok=%b %h, D ok=%b %h)", ok_i, rd_i,
                     ok_d, rd_d);
        end else begin
            $display("PASS  R3: simultaneous bootrom reads arbitrated (I=%h D=%h)", rd_i, rd_d);
        end

        // A store to the ROM must retire without changing it.
        d_access(a64(24'h80_0000 + 24'd16), 1'b1, 64'hDEAD_BEEF_DEAD_BEEF, 8'hFF, rd_d, ok_d);
        d_access(a64(24'h80_0000 + 24'd16), 1'b0, '0, 8'h00, rd_d, ok_d);
        if (!ok_d || rd_d !== boot_word(2)) begin
            error_count = error_count + 1;
            $display("FAIL  R4: store to the bootrom changed it (got %h)", rd_d);
        end else begin
            $display("PASS  R4: store to the bootrom is a posted no-op");
        end

        // ---- Phase X: control register (0x80_1000, 8 bit, RW). ----
        d_access(a64(24'h80_1000), 1'b0, '0, 8'h00, rd_d, ok_d);
        if (!ok_d || rd_d !== 64'd0) begin
            error_count = error_count + 1;
            $display("FAIL  X1: control register reset value (ok=%b got %h)", ok_d, rd_d);
        end else begin
            $display("PASS  X1: control register reads 0 out of reset");
        end

        d_access(a64(24'h80_1000), 1'b1, 64'h0000_0000_0000_00A5, 8'h01, rd_d, ok_d);
        d_access(a64(24'h80_1000), 1'b0, '0, 8'h00, rd_d, ok_d);
        if (!ok_d || rd_d !== 64'h0000_0000_0000_00A5) begin
            error_count = error_count + 1;
            $display("FAIL  X2: control register write/read back (got %h)", rd_d);
        end else begin
            $display("PASS  X2: control register write/read back (%h)", rd_d);
        end

        // ---- Phase Y: cache bypass, loads.
        // Address 0 is DIRTY in the D-cache (Phase S stored STORE_VAL into
        // it and nothing has evicted set 0 since), so SDRAM still holds the
        // power-on pattern there. With CACHE_BYPASS set the load must
        // return what the DEVICE holds, not what the cache holds — which
        // is exactly the distinction the bit exists to make.
        // ----
        d_access(a64(24'h80_1000), 1'b1, 64'd1, 8'h01, rd_d, ok_d);  // bypass on

        d_access(a64(24'h00_0000), 1'b0, '0, 8'h00, rd_d, ok_d);
        if (!ok_d || rd_d !== sdram_line_dw0(23'h00_0000)) begin
            error_count = error_count + 1;
            $display("FAIL  Y1: bypass load (ok=%b expected %h got %h)", ok_d, sdram_line_dw0(
                     23'h00_0000), rd_d);
        end else begin
            $display("PASS  Y1: bypass load read the device, not the dirty line (%h)", rd_d);
        end

        // ---- Phase Z: cache bypass, stores.
        // Z1 strobes all 8 bytes (the FSM skips the read-modify-write),
        // Z2 strobes one byte of the upper word (it cannot: the controller
        // drives dqm itself, so the word is read back, merged, rewritten).
        // ----
        d_access(a64(24'h60_0000), 1'b1, 64'h0011_2233_4455_6677, 8'hFF, rd_d, ok_d);
        d_access(a64(24'h60_0000), 1'b0, '0, 8'h00, rd_d, ok_d);
        if (!ok_d || rd_d !== 64'h0011_2233_4455_6677) begin
            error_count = error_count + 1;
            $display("FAIL  Z1: bypass full-word store round-trip (got %h)", rd_d);
        end else begin
            $display("PASS  Z1: bypass store round-tripped through the device (%h)", rd_d);
        end

        d_access(a64(24'h60_0000), 1'b1, 64'h00EE_0000_0000_0000, 8'h40, rd_d, ok_d);
        d_access(a64(24'h60_0000), 1'b0, '0, 8'h00, rd_d, ok_d);
        if (!ok_d || rd_d !== 64'h00EE_2233_4455_6677) begin
            error_count = error_count + 1;
            $display("FAIL  Z2: bypass partial store merge (expected %h got %h)",
                     64'h00EE_2233_4455_6677, rd_d);
        end else begin
            $display("PASS  Z2: bypass partial store read-modify-wrote the word (%h)", rd_d);
        end

        // Bypass off again: the same address 0 must go back to answering
        // out of the (still dirty) cache line.
        d_access(a64(24'h80_1000), 1'b1, 64'd0, 8'h01, rd_d, ok_d);
        d_access(a64(24'h00_0000), 1'b0, '0, 8'h00, rd_d, ok_d);
        if (!ok_d || rd_d !== EXP_PARTIAL) begin
            error_count = error_count + 1;
            $display("FAIL  Z3: cached load after clearing bypass (expected %h got %h)",
                     EXP_PARTIAL, rd_d);
        end else begin
            $display("PASS  Z3: clearing bypass restores the cached path (%h)", rd_d);
        end

        // ---- Phase O: I-port response ORDER across misses (2026-11-27).
        // Found by the SoC integration: with two reads outstanding the
        // I-port answered out of order, because skid slots are a free list
        // (a younger request can sit in slot 0) and the miss FSM took the
        // lowest-INDEX missed slot instead of the oldest. Every case below
        // is checked against accept order, with rready held high.
        // ----
        // Prime a line so ADDR_O_HIT is a hit.
        i_load({41'd0, ADDR_O_HIT[22:5], 5'd0}, rd_d, ok_d);
        repeat (4) @(posedge clk);

        // O1: hit (slot 0, frees at once), miss on line M1 dw0 (slot 1),
        // then M1 dw1 -- which lands in slot 0, i.e. the YOUNGER request in
        // the LOWER slot. A concurrent D-port miss keeps the FSM busy so
        // both I misses are waiting when it comes back.
        o_rsp_n = 0;
        o_mon   = 1'b1;
        fork
            d_access({41'd0, ADDR_O_DM}, 1'b0, '0, 8'h00, rd_d, ok_d);
            begin
                repeat (2) @(posedge clk);
                i_stream(ADDR_O_HIT, ADDR_O_M1, ADDR_O_M1 + 23'd8, 23'd0, 3);
            end
        join
        o_mon = 1'b0;
        o_check("O1 miss + same-line miss behind D traffic", ADDR_O_HIT, ADDR_O_M1,
                ADDR_O_M1 + 23'd8, 23'd0, 3);

        // O2: a hit to another line queued behind a miss must not overtake.
        o_rsp_n = 0;
        o_mon   = 1'b1;
        i_stream(ADDR_O_HIT, ADDR_O_M2, ADDR_O_HIT + 23'd8, 23'd0, 3);
        o_mon = 1'b0;
        o_check("O2 hit queued behind a miss", ADDR_O_HIT, ADDR_O_M2, ADDR_O_HIT + 23'd8, 23'd0, 3);

        // O3: the CoreMark rotation -- a leading hit puts the miss in slot 1,
        // its same-line follower lands in slot 0 (younger, lower index),
        // then a hit to a different line follows, all in flight in that
        // order, with the FSM held busy by D traffic.
        o_rsp_n = 0;
        o_mon   = 1'b1;
        fork
            d_access({41'd0, ADDR_O_DM + 23'h1000}, 1'b0, '0, 8'h00, rd_d, ok_d);
            begin
                repeat (2) @(posedge clk);
                i_stream(ADDR_O_HIT + 23'd24, ADDR_O_M3, ADDR_O_M3 + 23'd8, ADDR_O_HIT + 23'd16, 4);
            end
        join
        o_mon = 1'b0;
        o_check("O3 miss + same-line follower + other-line hit", ADDR_O_HIT + 23'd24, ADDR_O_M3,
                ADDR_O_M3 + 23'd8, ADDR_O_HIT + 23'd16, 4);

        // ---- Phase FI: fence.i (M7). Code is written through the D port
        // into a line the I port has already cached; without the flush the
        // I port keeps returning the old words (FI2 shows it), with it the
        // re-fetch sees the new ones (FI4). A second dirty D line in a set
        // the I port never touched must be written back too (FI5), the D
        // lines must stay valid and become clean (FI6), and a fence raised
        // while an I miss is in flight must wait for it (FI7).
        begin
            logic ok_f;
            int fcyc;
            bit held;
            logic [15:0] fmiss;
            // FI0: the I port caches the line (miss, then a hit).
            i_load(a64({1'b0, ADDR_FI_CODE}), rd_i, ok_i);
            fi_expect("FI0a: I port caches the code line (refill)", rd_i, sdram_dw(ADDR_FI_CODE),
                      ok_i);
            i_load(a64({1'b0, ADDR_FI_CODE + 23'd8}), rd_i, ok_i);
            fi_expect("FI0b: second doubleword of it (hit)", rd_i, sdram_dw(ADDR_FI_CODE + 23'd8),
                      ok_i);
            // FI1: new code written through the D port (store miss ->
            // write-allocate, then a store hit), plus an unrelated dirty line.
            d_access(a64({1'b0, ADDR_FI_CODE}), 1'b1, FI_NEW0, 8'hFF, rd_d, ok_d);
            d_access(a64({1'b0, ADDR_FI_CODE + 23'd8}), 1'b1, FI_NEW1, 8'hFF, rd_d, ok_d);
            d_access(a64({1'b0, ADDR_FI_DIRTY + 23'd16}), 1'b1, FI_NEW2, 8'hFF, rd_d, ok_d);
            // FI2: before the fence the I port still hits the stale line.
            i_load(a64({1'b0, ADDR_FI_CODE}), rd_i, ok_i);
            fi_expect("FI2: before fence.i the I port returns the stale words", rd_i, sdram_dw(
                      ADDR_FI_CODE), ok_i);
            // FI3: the fence itself.
            fence_i(ok_f, fcyc, held);
            if (!ok_f || !held) begin
                error_count = error_count + 1;
                $display("FAIL  FI3: fence.i handshake (acked=%0d ports held=%0d, %0d cycles)",
                         ok_f, held, fcyc);
            end else begin
                $display("PASS  FI3: fence.i acked with a 1-cycle pulse after %0d cycles, %s",
                         fcyc, "ports held throughout");
            end
            // FI4: the re-fetch sees the new code.
            i_load(a64({1'b0, ADDR_FI_CODE}), rd_i, ok_i);
            fi_expect("FI4a: after fence.i the I port sees the new word 0", rd_i, FI_NEW0, ok_i);
            i_load(a64({1'b0, ADDR_FI_CODE + 23'd8}), rd_i, ok_i);
            fi_expect("FI4b: after fence.i the I port sees the new word 1", rd_i, FI_NEW1, ok_i);
            // FI5: the other dirty line reached the device.
            fi_expect("FI5: unrelated dirty D line written back to SDRAM", {
                      u_sdram.mem[ADDR_FI_DW1[22:2]], u_sdram.mem[ADDR_FI_DW0[22:2]]}, FI_NEW2,
                      1'b1);
            // FI6: the D lines are still there, and clean: a fence with
            // nothing dirty is just the 2-cycles-per-set scan.
            fmiss = u_dut.clean_cnt_q;
            d_access(a64({1'b0, ADDR_FI_DIRTY + 23'd16}), 1'b0, '0, 8'h00, rd_d, ok_d);
            fi_expect("FI6a: D line still valid after the fence (load hit)", rd_d, FI_NEW2,
                      ok_d && (u_dut.clean_cnt_q == fmiss));
            fence_i(ok_f, fcyc, held);
            if (!ok_f || !held || fcyc > 2 * 128 + 4) begin
                error_count = error_count + 1;
                $display("FAIL  FI6b: second fence.i (acked=%0d held=%0d, %0d cycles: %s)", ok_f,
                         held, fcyc, "dirty lines left behind?");
            end else begin
                $display("PASS  FI6b: second fence.i, nothing left dirty (%0d cycles)", fcyc);
            end
            // FI7: a fence raised while an I miss is in flight waits for it.
            fork
                i_load(a64({1'b0, ADDR_FI_MISS}), rd_i, ok_i);
                begin
                    repeat (2) @(posedge clk);
                    fence_i(ok_f, fcyc, held);
                end
            join
            fi_expect("FI7a: I miss in flight at the fence completes", rd_i, sdram_dw(ADDR_FI_MISS),
                      ok_i);
            if (!ok_f) begin
                error_count = error_count + 1;
                $display("FAIL  FI7b: fence.i with a miss in flight was not acked");
            end else begin
                $display("PASS  FI7b: fence.i with a miss in flight acked (%0d cycles)", fcyc);
            end
        end

        // ---- Phase Q: the I port's input register (in_q, soc-r15v). An
        // accepted I request spends one cycle in in_q before it reaches a
        // skid slot, and two rules must see it there. Every sample and
        // every stimulus change is made at the falling edge, so the
        // combinational readies are settled when read and the accept edge
        // is exactly the next rising one.
        begin
            int guard;
            bit seen_inq, fi_early, got_rsp, wr_low;
            logic [63:0] q_rsp;
            // Q1: an I request accepted in the cycle before fencei_req
            // rises. In that cycle it is in in_q and in no slot, so the
            // flush must not start until it has drained (fi_drained), or it
            // would run with a request in flight. ADDR_FI_CODE holds
            // FI_NEW0 (FI4 re-cached it): a hit.
            @(negedge clk);
            icache_req.valid  = 1'b1;
            icache_req.we     = 1'b0;
            icache_req.addr   = a64({1'b0, ADDR_FI_CODE});
            icache_req.rready = 1'b1;
            #1;
            guard = 0;
            while (!icache_rsp.wready && guard < 2000) begin
                @(negedge clk);
                guard = guard + 1;
            end
            @(posedge clk);  // accepted at this edge
            @(negedge clk);
            icache_req.valid = 1'b0;
            fencei_req       = 1'b1;  // high in the cycle after the accept
            seen_inq         = u_dut.in_v_q && !(|u_dut.skid_valid_q[0]);
            fi_early         = 1'b0;
            got_rsp          = 1'b0;
            q_rsp            = '0;
            guard            = 0;
            while (!fencei_ack && guard < 20000) begin
                // The flush must find the port drained when it starts.
                if (u_dut.fi_q && (u_dut.in_v_q || (|u_dut.skid_valid_q[0]))) fi_early = 1'b1;
                if (icache_rsp.rvalid && !got_rsp) begin
                    got_rsp = 1'b1;
                    q_rsp   = icache_rsp.rdata;
                end
                @(negedge clk);
                guard = guard + 1;
            end
            @(negedge clk);
            fencei_req = 1'b0;
            @(negedge clk);
            if (!seen_inq || fi_early || !got_rsp || q_rsp !== FI_NEW0 || guard >= 20000) begin
                error_count = error_count + 1;
                $display(
                    "FAIL  Q1: I accept before fence.i (in_q=%0d early=%0d rsp=%0d %h, %0d cyc)",
                    seen_inq, fi_early, got_rsp, q_rsp, guard);
            end else begin
                $display(
                    "PASS  Q1: I accept the cycle before fence.i drains first (%h, ack %0d cyc)",
                    q_rsp, guard);
            end

            // Q2: a CACHED I request offered in the cycle right after an
            // UNCACHED (bootrom) accept. The uncached one is in in_q, not
            // in a slot, so nc_busy cannot see it: in_nc must hold wready
            // low, or the cached request would share the port with it.
            o_rsp_n          = 0;
            o_mon            = 1'b1;
            icache_req.valid = 1'b1;
            icache_req.addr  = a64(24'h80_0000 + 24'd48);
            #1;
            guard = 0;
            while (!icache_rsp.wready && guard < 2000) begin
                @(negedge clk);
                guard = guard + 1;
            end
            @(posedge clk);  // the bootrom read is accepted at this edge
            @(negedge clk);
            icache_req.addr = a64({1'b0, ADDR_FI_CODE + 23'd8});  // FI_NEW1, a hit
            #1;
            wr_low = !icache_rsp.wready && !u_dut.icache_wready_c_o && u_dut.in_nc;
            guard  = 0;
            while (!icache_rsp.wready && guard < 2000) begin
                @(negedge clk);
                guard = guard + 1;
            end
            @(posedge clk);  // the cached read is accepted at this edge
            @(negedge clk);
            icache_req.valid = 1'b0;
            guard            = 0;
            while (o_rsp_n < 2 && guard < 2000) begin
                @(negedge clk);
                guard = guard + 1;
            end
            repeat (4) @(negedge clk);
            o_mon = 1'b0;
            if (!wr_low || o_rsp_n != 2 || o_rsp[0] !== boot_word(6) || o_rsp[1] !== FI_NEW1) begin
                error_count = error_count + 1;
                $display("FAIL  Q2: cached I after uncached accept (held=%0d n=%0d %h %h)", wr_low,
                         o_rsp_n, o_rsp[0], o_rsp[1]);
            end else begin
                $display(
                    "PASS  Q2: cached I offer after a bootrom accept held, then in order (%h %h)",
                    o_rsp[0], o_rsp[1]);
            end
        end

        // ---- Phase W: idle tail. The phases above run for only a few
        // microseconds after the 200 us power-up hold, about one refresh
        // period, so the model's refresh-interval check (tREFI, 15.6 us)
        // would never see two refreshes. Sitting idle for 40 us lets it
        // check the controller's refresh cadence (verified non-vacuous: a
        // controller refreshing every 24 us fails here).
        repeat (4000) @(posedge clk);

        // The SDRAM model counts protocol violations (power-up window, MRS
        // before access, tRCD / tRAS / tRP / tRC / tRFC / tREFI, commands
        // during a burst). They are failures: a run that
        // passes its data checks while abusing the device proves nothing
        // about the device.
        if (u_sdram.protocol_errors != 0) begin
            error_count = error_count + u_sdram.protocol_errors;
            $display("FAIL  SDRAM: %0d protocol violation(s)", u_sdram.protocol_errors);
        end else begin
            $display("PASS  SDRAM: no protocol violations");
        end

        // Clean-miss latency probe (cache_cntrl, M4): FSM latch -> unstall,
        // in clk cycles of THIS testbench (100 MHz here; bist_tb runs the
        // board's 50 MHz).
        $display("INFO  clean-miss latency: %0d misses, min %0d / avg %0d / max %0d cycles",
                 u_dut.clean_cnt_q, u_dut.clean_lat_min_q,
                 (u_dut.clean_cnt_q != 0) ? u_dut.clean_lat_sum_q / 32'(u_dut.clean_cnt_q) : 0,
                 u_dut.clean_lat_max_q);

        if (error_count == 0) $display("\n[sim_top] ALL CHECKS PASSED");
        else $display("\n[sim_top] %0d CHECK(S) FAILED", error_count);

        $finish;
    end

    initial begin
        repeat (N_CYCLES) @(posedge clk);
        $display("[sim_top] watchdog timeout after %0d cycles (response path is a TODO)", N_CYCLES);
        $finish;
    end

    initial begin
        $dumpfile("sim_top.vcd");
        $dumpvars(0, sim_top);
    end

endmodule

`resetall
