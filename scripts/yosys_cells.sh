#!/usr/bin/env bash
#
# Cell count of the cache as a SoC instantiates it (M4b, 2026-11-27).
#
#   scripts/yosys_cells.sh [REF]      # REF: a git ref; default = working tree
#
# Synthesizes with sv2v + yosys `synth_gowin` (flattened, like
# `make lint-yosys`) for TWO tops and prints one table each:
#
#   cache_soc    the cache as the Linux SoC instantiates it (yarv-uc
#                sim/soc/sim_soc.sv): a generated wrapper that brings every
#                FUNCTIONAL port of cache_cntrl out as a pin -- both CPU
#                ports, fence.i, the SDRAM pins -- and leaves the dbg_*
#                outputs open, so the bring-up probes are pruned exactly as
#                they are in the SoC. Nothing is tied off: the fence.i
#                flush, bypass, bootrom and CSR paths are all counted.
#                Includes what cache_cntrl instantiates: the SDRAM
#                controller, the bootrom, the tag/data macros (BSRAM) and
#                the round-robin LUT-RAMs. THIS is the figure for the SoC
#                budget.
#   fpga_top     the board top `make lint-yosys` builds: the cache plus the
#                bring-up blocks (cache_bist, dbg_reporter, dbg_uart_tx) and
#                with fencei_req_i tied to 0 (synthesis may prune the flush).
#                Not the cache figure; kept for continuity with lint-yosys.
#
# "logic cells" = LUT1-4 + MUX2_LUT5-8 + ALU (carry cells), the convention
# of the M4 tables. FF = every DFF* variant. BSRAM = SP/SPX9/SDP*/DP*/pROM*.
# yosys is not GowinSynthesis: trust BSRAM and FF, read LUTs as a range.
#
# cache_soc is mapped TWICE (M4b finding, 2026-11-27):
#   default      synth_gowin as lint-yosys runs it. Its wide-LUT packing
#                (MUX2_LUT5-8) is NOT stable on this design: deleting a
#                64-bit byte merger moved it from 3029 to 5755 cells, and
#                routing the same store data through a different (equal)
#                mux moved it by +1.3k. Kept for continuity with the M4
#                tables; do not judge a small RTL change by it.
#   -nowidelut   every function in LUT1-4 (+ALU), no wide-LUT muxes. Stable:
#                the same merger deletion moved it by -6. Use THIS column to
#                judge a change; it is a LUT4-equivalent count, so it is an
#                upper bound on LUT usage, not a count of slices.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REF="${1:-}"
OUT="${OUT_DIR:-${TMPDIR:-/tmp}/yarv32-yosys-cells}"
rm -rf "$OUT"
mkdir -p "$OUT"

SRC="$ROOT"
if [ -n "$REF" ]; then
    SRC="$OUT/src"
    mkdir -p "$SRC"
    git -C "$ROOT" archive "$REF" | tar -x -C "$SRC"
    sub_rev=$(git -C "$ROOT" ls-tree "$REF" src/ips/sdram-controller | awk '{print $3}')
    mkdir -p "$SRC/src/ips/sdram-controller"
    git -C "$ROOT/src/ips/sdram-controller" archive "$sub_rev" | tar -x -C "$SRC/src/ips/sdram-controller"
fi

SOURCES=(
    "$SRC/src/rtl/pkg/yarv32_cache_pkg.sv"
    "$SRC/src/rtl/native_ram.sv"
    "$SRC/src/rtl/cache_cntrl.sv"
    "$SRC/src/rtl/cache_bist.sv"
    "$SRC/src/rtl/dbg_uart_tx.sv"
    "$SRC/src/rtl/dbg_reporter.sv"
    "$SRC/src/rtl/fpga_top.sv"
)
CTRL="$SRC/src/ips/sdram-controller/rtl/sdram_controller.v"

cat > "$OUT/cache_soc.sv" <<'SV'
import yarv32_cache_pkg::*;
module cache_soc (
    input  wire        clk_i,
    input  wire        rstn_i,
    input  mem_req_t   icache_req_i,
    output mem_rsp_t   icache_rsp_o,
    output wire        icache_wready_c_o,
    output wire        icache_wready_nc_o,
    input  mem_req_t   dcache_req_i,
    output mem_rsp_t   dcache_rsp_o,
    input  wire        fencei_req_i,
    output wire        fencei_ack_o,
    output wire        sdram_clk_o,
    output wire        sdram_cke_o,
    output wire        sdram_cs_n_o,
    output wire        sdram_cas_n_o,
    output wire        sdram_ras_n_o,
    output wire        sdram_wen_n_o,
    output wire [ 3:0] sdram_dqm_o,
    output wire [10:0] sdram_addr_o,
    output wire [ 1:0] sdram_ba_o,
    inout  wire [31:0] sdram_dq_io
);
    // The SoC's parameters (50 MHz core clock, no bootrom image).
    cache_cntrl #(.CLK_FREQ_MHZ(50)) u_cache (
        .clk_i, .rstn_i, .sdram_clk_i(clk_i),
        .icache_req_i, .icache_rsp_o, .icache_wready_c_o, .icache_wready_nc_o,
        .dcache_req_i, .dcache_rsp_o,
        .fencei_req_i, .fencei_ack_o,
        .sdram_clk_o, .sdram_cke_o, .sdram_cs_n_o, .sdram_cas_n_o, .sdram_ras_n_o,
        .sdram_wen_n_o, .sdram_dqm_o, .sdram_addr_o, .sdram_ba_o, .sdram_dq_io,
        .dbg_state_o(), .dbg_dport_o(), .dbg_cnt_o(), .dbg_acc_o(), .dbg_go_o(),
        .dbg_rsp_o(), .dbg_tick_o(), .dbg_hb_o()
    );
endmodule
SV

# CACHE_PARAMS: extra cache_cntrl parameter overrides for an A/B, e.g.
# CACHE_PARAMS=".HIT_LAT2(2'b11)" or ".CACHE_SIZE(14)".
if [ -n "${CACHE_PARAMS:-}" ]; then
    sed -i "s|cache_cntrl #(.CLK_FREQ_MHZ(50))|cache_cntrl #(.CLK_FREQ_MHZ(50), ${CACHE_PARAMS})|" \
        "$OUT/cache_soc.sv"
fi

# A ref older than the fence.i port (M7) has no fencei_* pins.
grep -q fencei_req_i "$SRC/src/rtl/cache_cntrl.sv" ||
    sed -i '/fencei_/d' "$OUT/cache_soc.sv"
# Nor does one older than the region-split I-port readies (soc-r9v).
grep -q icache_wready_c_o "$SRC/src/rtl/cache_cntrl.sv" ||
    sed -i 's/ \.icache_wready_c_o, \.icache_wready_nc_o,//;/icache_wready_n\?c_o/d' "$OUT/cache_soc.sv"

sv2v -DVERILATOR -DNO_SIM_PLUSARGS --write="$OUT/design.v" "${SOURCES[@]}" "$OUT/cache_soc.sv"

for run in "cache_soc:" "cache_soc:-nowidelut" "fpga_top:"; do
    top=${run%%:*}
    opts=${run#*:}
    tag="$top${opts:+ $opts}"
    log="$OUT/$top${opts}.log"
    yosys -p "read_verilog $OUT/design.v $CTRL; synth_gowin $opts -top $top; stat" \
        > "$log" 2>&1 || { tail -20 "$log"; exit 1; }
    # The last statistics section is the final, flattened netlist.
    last=$(grep -n "Printing statistics" "$log" | tail -1 | cut -d: -f1)
    tail -n +"$last" "$log" | awk -v top="$tag" '
        $2 ~ /^LUT[1-4]$/               { lut += $1 }
        $2 ~ /^MUX2_LUT[5-8]$/          { mux += $1 }
        $2 == "ALU"                     { alu += $1 }
        $2 ~ /^DFF/                     { ff  += $1 }
        $2 ~ /^(SP|SPX9|SDP|SDPX9B|SDPB|DP|DPX9B|DPB|pROM|pROMX9)$/ { bsram += $1 }
        $2 ~ /^RAM16/                   { lram += $1 }
        END {
            printf "%-22s logic %5d (LUT %5d  MUX %4d  ALU %4d)  FF %5d  BSRAM %2d  LUT-RAM %d\n",
                   top, lut + mux + alu, lut, mux, alu, ff, bsram, lram
        }'
done
