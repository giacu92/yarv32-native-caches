`resetall
`timescale 1ns / 1ps
`default_nettype none

/**
 * Behavioral model of the GW2AR-18 embedded SDRAM as seen by the
 * sdram_controller (src/ips/sdram-controller): 32-bit data, 11-bit row,
 * 8-bit column, 2-bit bank (8 MiB), CAS latency 3, burst length 1,
 * auto-precharge on READ/WRITE (A10 high).
 *
 * Unlike the old sdram_stub.sv (a transactional model of the Gowin HS IP's
 * host interface that merely mirrored the FSM's placeholder command
 * encodings), this model sits on the RAW SDRAM pins — the real controller
 * RTL runs in the Verilator sim, so a wrong command encoding, a missing
 * ACTIVATE, or a bad burst/auto-precharge sequence is caught here, not
 * hidden by a stub that agreed with the DUT by construction.
 *
 * Timing modeled (m6-burst, 2026-11-27):
 *   - Mode register: CL=3, sequential bursts, write burst mode "single
 *     location" (A9=1), burst length 1/2/4/8 from A2:A0. Anything else is
 *     a protocol error.
 *   - READ sampled at edge t: the first word is driven from edge t+2 and
 *     sampled by the controller at edge t+3 (CL=3), then one word per
 *     clock for the burst length, in sequential order wrapping inside the
 *     BL-aligned column block. Any command while a burst is still on the
 *     bus is an error (the controller never truncates).
 *   - WRITE: one word, data captured on the same edge as the command,
 *     byte-masked by dqm.
 *   - Row tracking: ACT opens a bank's row, PALL closes all rows, and an
 *     A10-high READ/WRITE closes it by AUTO-PRECHARGE, which starts BL
 *     clocks after a READ and tWR (2 clocks) after a WRITE. ACT to a bank
 *     with a row open or still auto-precharging, and READ/WRITE to a
 *     closed bank, are errors.
 *   - Checked in nanoseconds, so they hold at any clock rate: tRCD
 *     (ACT->READ/WRITE), tRAS (ACT->precharge, explicit or auto), tRP
 *     (precharge, explicit or auto -> ACT/REF), tRC (ACT->ACT, same bank),
 *     tRFC (REF->ACT/REF), and the refresh interval tREFI (15.6 us between
 *     REFs once the mode register is set: data retention).
 *   - REF needs no storage action (no retention in sim) but every bank
 *     must be precharged.
 *   - Power-up: no command other than NOP is legal for the first 100 us,
 *     and no ACT/READ/WRITE is legal before MRS. Every violation
 *     increments protocol_errors, which the testbenches treat as a
 *     failure — a controller that skips the power-up wait used to
 *     simulate perfectly here and do nothing at all on a device.
 *   - Not modeled: tWTR/tCCD/tRRD (one bank in use at a time, single
 *     accesses), self refresh, power-down, clock-enable timing.
 *
 * The backing array is preloaded with a recognizable pattern so refills
 * return non-zero data: word value = 32'hCAFE0000 | word_index[15:0],
 * word_index = {bank, row, col} = byte_addr[22:2] (sim_top's sdram_word
 * expectation matches this).
 *
 * Naming: ports named after the SDRAM pin they model; internals no prefix;
 * flops _q.
 */

module sdram_model (
    input wire        clk,
    input wire        cke,
    input wire        cs_n,
    input wire        ras_n,
    input wire        cas_n,
    input wire        we_n,
    input wire [ 3:0] dqm,
    input wire [10:0] addr,
    input wire [ 1:0] ba,
    inout wire [31:0] dq
);

    // -----------------------------------------------------------------
    // Backing store: 4 banks x 2^11 rows x 2^8 cols x 32 bits = 2^21
    // words = 8 MiB, indexed by the linear word address {bank, row, col}.
    // -----------------------------------------------------------------
    localparam int MEM_WORDS = 1 << 21;

    logic [31:0] mem[0:MEM_WORDS-1];

    integer mi;
    initial begin
        for (mi = 0; mi < MEM_WORDS; mi = mi + 1) begin
            mem[mi] = {16'hCAFE, mi[15:0]};
        end
    end

    // -----------------------------------------------------------------
    // Command decode (sampled on posedge clk when cke; cs_n high = NOP).
    //   ACT : ras=0 cas=1 we=1   READ  : ras=1 cas=0 we=1
    //   PALL: ras=0 cas=1 we=0   WRITE : ras=1 cas=0 we=0
    //   REF : ras=0 cas=0 we=1   MRS   : ras=0 cas=0 we=0
    // -----------------------------------------------------------------
    wire cmd_sampled = cke && !cs_n;
    wire is_act = cmd_sampled && !ras_n && cas_n && we_n;
    wire is_read = cmd_sampled && ras_n && !cas_n && we_n;
    wire is_write = cmd_sampled && ras_n && !cas_n && !we_n;
    wire is_pall = cmd_sampled && !ras_n && cas_n && !we_n;
    wire is_ref = cmd_sampled && !ras_n && !cas_n && we_n;
    wire is_mrs = cmd_sampled && !ras_n && !cas_n && !we_n;

    // -----------------------------------------------------------------
    // Row-bank state + read pipeline.
    // -----------------------------------------------------------------
    // Power-up rules. A real SDRAM ignores every command until it has seen
    // stable clock and NOPs for at least 100 us, and it will not behave
    // predictably until its mode register has been programmed. The model
    // enforces both: without them a controller that starts issuing after a
    // few hundred nanoseconds — which is what the stffrdhrn core does on
    // its own, 15 cycles — simulates perfectly and does nothing at all on
    // a device.
    localparam time INIT_MIN = 100us;

    localparam time T_RP = 20ns;  // PRECHARGE (incl. auto) -> ACT / REF
    localparam time T_RFC = 66ns;  // REFRESH -> next command
    localparam time T_RCD = 18ns;  // ACTIVATE -> READ/WRITE on that bank
    localparam time T_RAS = 42ns;  // ACTIVATE -> PRECHARGE (incl. auto), minimum
    localparam time T_RC = 60ns;  // ACTIVATE -> ACTIVATE, same bank
    // REFRESH interval. 64 ms / 4096 rows = 15.6 us is the device's average
    // limit (the controller targets 3.9 us); a gap longer than this between
    // two REFRESH commands after initialisation is a retention failure.
    localparam time T_REFI = 15600ns;
    localparam int WR_CLK = 2;  // tWR: last write data -> auto-precharge (clocks)
    localparam int CL = 3;

    logic mrs_done_q;
    time last_ref_time, last_act_time[4], last_pre_time[4];

    logic          row_open_q                                                 [4];
    logic   [10:0] row_q                                                      [4];
    logic   [ 9:0] mode_q;
    // Auto-precharge in progress per bank: clocks until it starts (0 = none).
    int            ap_cnt_q                                                   [4];
    // Read burst in flight (column order: sequential, wrapping inside the
    // BL-aligned block). rd_lat_q counts down CL-1 edges after READ, then
    // rd_beats_q words are driven, one per clock.
    int            rd_lat_q;
    int            rd_beats_q;
    logic   [20:0] rd_base_q;  // {bank, row, burst-block column} of the burst
    logic   [ 7:0] rd_col_q;  // column of the next word
    logic          dq_oe_q;  // driving dq this cycle (read data window)
    logic   [31:0] dq_q;  // driven read data
    integer        protocol_errors = 0;

    // Burst length from the mode register (A2:A0): 1/2/4/8.
    wire    [ 3:0] mode_bl = 4'd1 << mode_q[1:0];

    // The word index of a bank access: the open row (latched at ACT) plus
    // the column presented at READ/WRITE (addr[7:0]; addr[10] is A10).
    wire    [20:0] rw_idx = {ba, row_q[ba], addr[7:0]};

    assign dq = dq_oe_q ? dq_q : 32'bz;

    initial begin
        for (integer b = 0; b < 4; b++) begin
            row_open_q[b] = 1'b0;
            row_q[b]      = '0;
            ap_cnt_q[b]   = 0;
        end
        mode_q        = '0;
        mrs_done_q    = 1'b0;
        last_ref_time = 0;
        for (integer b2 = 0; b2 < 4; b2++) begin
            last_act_time[b2] = 0;
            last_pre_time[b2] = 0;
        end
        rd_lat_q   = 0;
        rd_beats_q = 0;
        rd_base_q  = '0;
        rd_col_q   = '0;
        dq_oe_q    = 1'b0;
        dq_q       = '0;
    end

    task automatic proto_err(input string msg);
        protocol_errors <= protocol_errors + 1;
        $display("SDRAM MODEL ERROR at %0t: %s", $time, msg);
    endtask

    // Precharge (explicit or auto) of bank b at the current time.
    task automatic precharge(input int b);
        if (row_open_q[b] && ($time - last_act_time[b] < T_RAS))
            proto_err($sformatf("tRAS violated on bank %0d (%0t)", b, $time - last_act_time[b]));
        row_open_q[b]    <= 1'b0;
        last_pre_time[b] <= $time;
    endtask

    always_ff @(posedge clk) begin
        // Read data window: CL edges after the READ was sampled, then one
        // word per clock for the burst length.
        dq_oe_q <= 1'b0;
        if (rd_lat_q != 0) begin
            rd_lat_q <= rd_lat_q - 1;
        end else if (rd_beats_q != 0) begin
            dq_q <= mem[{rd_base_q[20:8], rd_col_q}];
            dq_oe_q <= 1'b1;
            // Sequential order, wrapping inside the burst block.
            rd_col_q <= (rd_col_q & ~(8'(mode_bl) - 8'd1)) |
                ((rd_col_q + 8'd1) & (8'(mode_bl) - 8'd1));
            rd_beats_q <= rd_beats_q - 1;
        end

        // Auto-precharge countdowns.
        for (int b = 0; b < 4; b++) begin
            if (ap_cnt_q[b] != 0) begin
                if (ap_cnt_q[b] == 1) precharge(b);
                ap_cnt_q[b] <= ap_cnt_q[b] - 1;
            end
        end

        // Power-up window: NOP only. Anything else is a command the device
        // would have ignored.
        if ((is_act || is_read || is_write || is_pall || is_ref || is_mrs) && ($time < INIT_MIN))
            proto_err($sformatf("command before the %0t power-up wait", INIT_MIN));

        // Accesses before the mode register is programmed have undefined
        // burst length and CAS latency on a real part.
        if ((is_act || is_read || is_write) && !mrs_done_q) proto_err("access before MRS");

        // A command while a read burst is still on the bus would truncate
        // (READ/WRITE/PALL) or is undefined (ACT/REF to a precharging bank,
        // checked below); the controller never overlaps, so flag any.
        if ((is_act || is_read || is_write || is_pall || is_ref || is_mrs) &&
            (rd_lat_q != 0 || rd_beats_q > 1))
            proto_err("command issued during a read burst");

        if (is_act) begin
            if (row_open_q[ba] || ap_cnt_q[ba] != 0)
                proto_err($sformatf("ACT to bank %0d with a row open", ba));
            if ($time - last_pre_time[ba] < T_RP)
                proto_err($sformatf(
                          "tRP violated (ACT %0t after precharge)", $time - last_pre_time[ba]));
            if ($time - last_act_time[ba] < T_RC)
                proto_err($sformatf("tRC violated (ACT %0t after ACT)", $time - last_act_time[ba]));
            if ($time - last_ref_time < T_RFC)
                proto_err($sformatf("tRFC violated (ACT %0t after REF)", $time - last_ref_time));
            last_act_time[ba] <= $time;
            row_open_q[ba]    <= 1'b1;
            row_q[ba]         <= addr;
        end

        if (is_read || is_write) begin
            if ($time - last_act_time[ba] < T_RCD)
                proto_err($sformatf(
                          "tRCD violated (%s %0t after ACT)",
                          is_read ? "READ" : "WRITE",
                          $time - last_act_time[ba]
                          ));
            if (!row_open_q[ba] || ap_cnt_q[ba] != 0)
                proto_err($sformatf("%s to closed bank %0d", is_read ? "READ" : "WRITE", ba));
        end

        if (is_read) begin
            // Sampled at edge t: first word driven from edge t+CL-1, so the
            // controller samples it at edge t+CL.
            rd_lat_q   <= CL - 2;
            rd_beats_q <= int'(mode_bl);
            rd_base_q  <= rw_idx;
            rd_col_q   <= addr[7:0];
            // Auto-precharge starts BL clocks after the READ.
            if (addr[10]) ap_cnt_q[ba] <= int'(mode_bl);
        end else if (is_write) begin
            // Write burst mode "single location" (A9=1): one word, data
            // coincident with the command, byte-masked by dqm.
            for (int byi = 0; byi < 4; byi++) begin
                if (!dqm[byi]) mem[rw_idx][byi*8+:8] <= dq[byi*8+:8];
            end
            // Auto-precharge starts tWR after the write data.
            if (addr[10]) ap_cnt_q[ba] <= WR_CLK;
        end else if (is_pall) begin
            if (addr[10]) begin
                for (int b = 0; b < 4; b++) begin
                    if (ap_cnt_q[b] != 0)
                        proto_err($sformatf("PALL during bank %0d auto-precharge", b));
                    if (row_open_q[b]) precharge(b);
                end
            end else begin
                proto_err("single-bank PRECHARGE not expected from this controller");
            end
        end else if (is_mrs) begin
            mode_q     <= addr[9:0];
            mrs_done_q <= 1'b1;
            // Accepted: CL=3, sequential, write burst mode single location,
            // burst length 1/2/4/8.
            if (addr[9:3] != 7'b1000110 || addr[2])
                proto_err($sformatf("unexpected mode word %b", addr[9:0]));
        end else if (is_ref) begin
            for (int b = 0; b < 4; b++) begin
                if (row_open_q[b] || ap_cnt_q[b] != 0)
                    proto_err($sformatf("REF with bank %0d not precharged", b));
                if ($time - last_pre_time[b] < T_RP)
                    proto_err($sformatf(
                              "tRP violated (REF %0t after bank %0d precharge)",
                              $time - last_pre_time[b],
                              b
                              ));
            end
            if ($time - last_ref_time < T_RFC)
                proto_err($sformatf("tRFC violated (REF %0t after REF)", $time - last_ref_time));
            // Refresh interval, from the second REFRESH after MRS on (the
            // init sequence's two REFs precede MRS).
            if (mrs_done_q && last_ref_time != 0 && ($time - last_ref_time > T_REFI))
                proto_err($sformatf("tREFI violated (%0t between REFs)", $time - last_ref_time));
            last_ref_time <= $time;
        end
    end

    final begin
        if (protocol_errors != 0) begin
            $display("SDRAM MODEL: %0d protocol error(s)", protocol_errors);
        end
    end

endmodule

`resetall
