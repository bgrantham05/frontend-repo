#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

benches=(frontend_dispatch_integration_tb frontend_with_rob_tb)
case "$#:${1:-}" in
  0:) ;;
  1:--all)
    benches=(
      frontend_branch_predictor_tb
      frontend_decode_tb
      frontend_fetch_tb
      frontend_ready_buffer_tb
      frontend_reg_rename_tb
      frontend_memory_dispatch_tb
      "${benches[@]}"
    )
    ;;
  *) printf 'Usage: %s [--all]\n' "$0" >&2; exit 2 ;;
esac

verilator_bin="${VERILATOR:-verilator}"
if ! command -v "$verilator_bin" >/dev/null; then
  printf 'Verilator is required. Install it or set VERILATOR to its executable path.\n' >&2
  exit 1
fi

evidence_dir="${EVIDENCE_DIR:-$PWD/frontend-demo-evidence}"
mkdir -p "$evidence_dir"
build_root=$(mktemp -d)
trap 'rm -rf -- "$build_root"' EXIT

sources=(
  common/rv32_ooo_pkg.sv
  common/frontend_local_pkg.sv
  common/instruction_memory_pkg.sv
  common/instruction_memory_if.sv
  common/frontend_backend_if.sv
  common/backend_memory_if.sv
  common/br_pred.sv
  common/instr_fetch.sv
  common/frontend_ready_buffer.sv
  common/instr_decode.sv
  common/reg_rename.sv
  common/frontend_memory_dispatch.sv
  common/frontend.sv
  common/reorder_buff_retire.sv
  common/frontend_with_rob.sv
)

run_tb() {
  local bench="$1"
  local build="$build_root/$bench"
  mkdir -p "$build"
  printf '\nRunning %s\n' "$bench"
  awk -v bench="$bench" '
    /^module / {
      print
      printf "    initial begin $dumpfile(\"%s.vcd\"); $dumpvars(0, %s); end\n", bench, bench
      next
    }
    { print }
  ' "tb/$bench.sv" > "$build/$bench.sv"

  if ! "$verilator_bin" -j 4 --binary --timing --trace --assert \
    -DENABLE_PROTOCOL_ASSERTIONS -Wno-TIMESCALEMOD \
    --top-module "$bench" --Mdir "$build/obj" \
    "${sources[@]}" "$build/$bench.sv" > "$build/build.log" 2>&1; then
    cat "$build/build.log" >&2
    return 1
  fi

  (cd "$evidence_dir"; "$build/obj/V$bench" 2>&1 | tee "$bench.txt")
}

for bench in "${benches[@]}"; do
  run_tb "$bench"
done
printf '\nWaveforms and logs saved in %s\n' "$evidence_dir"
