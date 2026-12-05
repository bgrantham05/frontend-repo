// CPU integration entry point. Share the backend and memory interfaces with
// the backend and LSU. The execution side must suppress squashed completions
// and register writes before ROB tags or physical destinations can be reused.
module frontend_with_rob (
    input logic clk_i,
    input logic rst_ni,
    instruction_memory_if.frontend imem,
    frontend_backend_if.frontend backend,
    backend_memory_if.dispatch memory,
    input logic [1:0] completion_exception_i,
    input logic retire_ready_i,
    output logic trap_valid_o,
    output rv32_ooo_pkg::rob_retire_data_t trap_data_o
);
    import rv32_ooo_pkg::*;

    lane_count_t admission_count, allocation_count;
    rob_tag_t head_tag, tail_tag;
    renamed_bundle_t allocation_bundle;
    phys_reg_t old_pdst_lane0, old_pdst_lane1, reclaim_pdst;
    logic retire_valid, retire_exception, reclaim_valid, recover_branch, branch_pending;
    rob_retire_data_t retire_data;
    execution_result_t [1:0] completion;

    assign completion = {backend.completion_1, backend.completion_0};
    assign recover_branch = backend.branch_resolve_valid && backend.branch_mispredict;
    // Expose the faulting head and hold it until reset. System trap redirect
    // requires a coordinated ROB, rename, and execution-side flush.
    assign trap_valid_o = retire_valid && retire_exception;
    assign trap_data_o = retire_data;

    frontend datapath (
        .clk_i(clk_i), .rst_ni(rst_ni), .imem(imem), .backend(backend), .memory(memory),
        .rob_admission_count_i(trap_valid_o ? lane_count_t'(0) : admission_count),
        .rob_tail_tag_i(tail_tag), .rob_head_tag_i(head_tag),
        .older_branch_pending_i(1'b0),
        .branch_pending_i(branch_pending),
        .retire_valid_i(retire_valid && !retire_exception && retire_ready_i),
        .retire_tag_i(retire_data.rob_tag),
        .reclaim_valid_i(reclaim_valid), .reclaim_pdst_i(reclaim_pdst),
        .rob_allocate_count_o(allocation_count), .rob_allocate_bundle_o(allocation_bundle),
        .old_pdst_lane0_o(old_pdst_lane0), .old_pdst_lane1_o(old_pdst_lane1)
    );

    frontend_rob rob (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .rob_tail_tag_o(tail_tag), .rob_head_tag_o(head_tag),
        .rob_admission_count_o(admission_count),
        .alloc_count_i(allocation_count), .alloc_bundle_i(allocation_bundle),
        .alloc_old_pdst_lane0_i(old_pdst_lane0), .alloc_old_pdst_lane1_i(old_pdst_lane1),
        .wb_valid_i({backend.completion_valid_1, backend.completion_valid_0}),
        .wb_result_i(completion), .wb_exception_i(completion_exception_i),
        .recover_branch_i(recover_branch), .recover_branch_tag_i(backend.branch_result_tag),
        .resolve_branch_i(backend.branch_resolve_valid), .branch_pending_o(branch_pending),
        .flush_all_i(1'b0), .retire_ready_i(retire_ready_i && !trap_valid_o),
        .retire_valid_o(retire_valid), .retire_data_o(retire_data),
        .retire_exception_o(retire_exception),
        .reclaim_valid_o(reclaim_valid), .reclaim_pdst_o(reclaim_pdst)
    );
endmodule
