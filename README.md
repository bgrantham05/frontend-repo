# RV32 frontend

This RV32 Frontend design fetches and queues RV32 instructions, decodes up to two instructions per cycle, and renames and dispatches them in program order. The `frontend_with_rob` top level adds a reorder buffer (ROB) that tracks execution completions, retires instructions in order, and coordinates recovery after a branch misprediction. The integration testbenches drive the instruction memory, backend, and load/store unit (LSU) interfaces.

## Code map

| File | Responsibility |
| --- | --- |
| [`common/frontend.sv`](common/frontend.sv) | Connects fetch, the instruction queue, decode, rename, and dispatch. Fetch proceeds sequentially and redirects when the backend reports a valid misprediction. |
| [`common/instr_fetch.sv`](common/instr_fetch.sv), [`common/frontend_ready_buffer.sv`](common/frontend_ready_buffer.sv) | Fetch instruction pairs and buffer them under downstream backpressure. |
| [`common/instr_decode.sv`](common/instr_decode.sv), [`common/reg_rename.sv`](common/reg_rename.sv) | Decode instructions, map architectural registers to physical registers, and manage register allocation and reclamation. |
| [`common/frontend_memory_dispatch.sv`](common/frontend_memory_dispatch.sv) | Limits dispatch based on LSU readiness while preserving instruction order. |
| [`common/frontend_with_rob.sv`](common/frontend_with_rob.sv), [`common/reorder_buff_retire.sv`](common/reorder_buff_retire.sv) | Tie the frontend to the ROB for completion tracking, retirement, branch recovery, and exception reporting. |
| [`common/br_pred.sv`](common/br_pred.sv) | Standalone branch predictor with a branch target buffer and local/global direction prediction. It has its own testbench. |
| [`common/`](common/) | Also contains shared types in `*_pkg.sv` and interface definitions in `*_if.sv`. |
| [`tb/`](tb/), [`run_frontend_demo.sh`](run_frontend_demo.sh) | Self-checking testbenches and the Verilator runner. |

## Run the testbenches

Use Bash on Linux or Ubuntu under WSL on Windows. Install Verilator 5.x with timing support, GNU Make, and a C++ compiler. GTKWave for viewing waveforms.

From the repository root in Bash:

```bash
bash run_frontend_demo.sh

EVIDENCE_DIR="$(mktemp -d)" bash run_frontend_demo.sh --all
```

The runner prints the output directory at the end of a successful run. By default it writes to `frontend-demo-evidence/` and overwrites the logs and waveforms for the benches it runs. Set `VERILATOR=/absolute/path/to/verilator` before invoking the script if Verilator is installed outside your `PATH`.

| Testbench | Coverage |
| --- | --- |
| `frontend_dispatch_integration_tb` | End-to-end dispatch under LSU backpressure, including ROB allocation and load-to-store rename dependencies. |
| `frontend_with_rob_tb` | In-order retirement, retirement stalls, misprediction recovery, and exceptions. |
| `frontend_branch_predictor_tb` | Target-buffer lookup, direction training, counter saturation, and predictor selection. |
| `frontend_decode_tb` | Instruction decoding and illegal encodings. |
| `frontend_fetch_tb` | Instruction pairs, fetch stalls, redirects, and memory error propagation. |
| `frontend_ready_buffer_tb` | Queue ordering, capacity, metadata, and flush behavior. |
| `frontend_reg_rename_tb` | Register mapping, same-cycle dependencies, free-list behavior, and rollback. |
| `frontend_memory_dispatch_tb` | In-order dispatch of loads and stores under LSU backpressure. |

## Read the results

- **Console and logs.** Each simulation writes `<testbench>.txt` and echoes the same output to the terminal. A passing bench prints `PASS: <testbench>` or `<testbench> passed`, followed by Verilog `$finish`. A failed check reports its message and stops the runner with a nonzero exit status. Compilation errors appear in the terminal.
- **Waveforms.** Each simulation writes `<testbench>.vcd` beside its log. Open the file in GTKWave, expand the testbench scope, and add signals to the waveform pane. For the ROB integration test, start with `clk`, `retire_ready`, `trap_valid`, and `backend.retire_valid` to follow retirement stalls and exceptions.

For a default run:

```bash
cat frontend-demo-evidence/frontend_with_rob_tb.txt
gtkwave frontend-demo-evidence/frontend_with_rob_tb.vcd
```

If you set `EVIDENCE_DIR`, use the path printed by the runner in place of `frontend-demo-evidence`.

## Walk through the existing waveforms

The default run generates these two traces. In GTKWave, expand the testbench and interface scopes, select the signals below, and append them to the waveform pane. Fit the full trace, then zoom around the transition you want to inspect. Use unsigned decimal or hexadecimal for PCs, counts, and register numbers.

| Waveform | Signals to add | What to look for |
| --- | --- | --- |
| `frontend_dispatch_integration_tb.vcd` | `clk`, `rst_n`, `memory.disp_ready`, `memory.disp_valid`, `imem.read_enable`, `backend.dispatch_accept_count` | While the LSU is stalled, the load is offered with an accept count of zero. Fetch stops when the queue fills. After LSU readiness goes high, the load at PC 0 is accepted first. The store at PC 4 follows and uses the load's physical register mapping. |
| `frontend_with_rob_tb.vcd` | `clk`, `backend.branch_resolve_valid`, `backend.branch_mispredict`, `dut.datapath.redirect`, `dut.tail_tag`, `retire_ready`, `backend.retire_valid`, `backend.rob_head_tag`, `trap_valid` | Find the redirect to PC 16 and the ROB tail rewind. Retirement holds while `retire_ready` is low, then the older instruction retires before the branch. The illegal instruction at PC 20 raises `trap_valid` when it reaches the head. |

With `--all`, the runner also generates a VCD for each of the six focused benches in the coverage table. For example, open `frontend_fetch_tb.vcd` to inspect fetch stalls and redirects in isolation.

## Create a waveform test case

Start with the closest bench in `tb/`. A test case consists of stimulus and checks. The runner adds VCD tracing to a temporary copy of each bench automatically.

1. Drive an input at a known clock edge. For example, in `frontend_dispatch_integration_tb.sv` increase the initial LSU stall by changing `repeat (5)` to `repeat (8)`.
2. Check the expected result before and after the transition. The existing `check(0, 1, MEM_LOAD, 0)` checks that the load is offered on every stalled cycle with zero accepted instructions. After setting `memory.disp_ready = 1`, the bench waits `#1` for combinational outputs to settle and checks that the load is accepted. Use `$fatal(1, "...")` for a mismatch.
3. Regenerate the traces with `EVIDENCE_DIR="$(mktemp -d)" bash run_frontend_demo.sh`. Open the new dispatch VCD and count the stalled cycles before `memory.disp_ready` rises. Read the matching log to confirm the checks passed.

For a separate bench, create `tb/<name>.sv` with a matching `module <name>;` declaration on its own line starting at column one. Add the module name to the `--all` bench list in `run_frontend_demo.sh`, then run the suite with `--all`. End a successful scenario with a pass message and `$finish`, and add a timeout if the scenario waits for a handshake.
