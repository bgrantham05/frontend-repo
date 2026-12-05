// 16-entry reorder buffer (ROB)
module frontend_rob
    import rv32_ooo_pkg::*;
#(
    parameter int unsigned NUM_WB_PORTS = 2 // number of concurrent completion/writeback ports
) (
    input  logic clk_i,
    input  logic rst_ni,

    // allocation and dispatch
    output rob_tag_t         rob_tail_tag_o,        // next tag to assign to lane 0
    output lane_count_t      rob_admission_count_o, // 0, 1, or 2 free slots available
    input  lane_count_t      alloc_count_i,        // accepted lanes (0, 1, or 2)
    input  renamed_bundle_t  alloc_bundle_i,       // instructions to allocate
    input  phys_reg_t        alloc_old_pdst_lane0_i, // old physical dests
    input  phys_reg_t        alloc_old_pdst_lane1_i,

    // completion and writeback (from LSU)
    input  logic [NUM_WB_PORTS-1:0]              wb_valid_i, // completion valid
    input  execution_result_t [NUM_WB_PORTS-1:0] wb_result_i,
    input  logic [NUM_WB_PORTS-1:0]              wb_exception_i, // exception such as a fault encountered during load/store

    // recovery and branch mispredict
    input  logic             recover_branch_i,
    input  rob_tag_t         recover_branch_tag_i,
    input  logic             resolve_branch_i,
    output logic             branch_pending_o,
    // flush
    input  logic             flush_all_i,

    // in order retire
    input  logic             retire_ready_i,       // tie to 1'b1 if retirement never stalls
    output logic             retire_valid_o,
    output rob_retire_data_t retire_data_o,
    output logic             retire_exception_o,

    // rename
    output logic             reclaim_valid_o, // For physical register reclamation
    output phys_reg_t        reclaim_pdst_o,
    output rob_tag_t         rob_head_tag_o
);

    typedef struct packed {
        logic            valid;
        logic            complete;
        logic            exception;
        logic            branch_pending;
        rob_tag_t        rob_tag;
        decoded_uop_t    decoded;
        phys_reg_t       pdst;
        phys_reg_t       old_pdst;
        logic            has_destination;
        logic [XLEN-1:0] value;
    } rob_entry_t;

    function automatic rob_entry_t allocate_entry(
        input renamed_uop_t uop,
        input rob_tag_t tag,
        input phys_reg_t old_pdst
    );
        logic fault;
        // Faulting instructions are ready to trap when they reach the head.
        fault = uop.decoded.illegal || uop.decoded.fetch_error;
        return '{
            valid: 1'b1,
            complete: fault,
            exception: fault,
            branch_pending: !fault && is_control_flow(uop.decoded),
            rob_tag: tag,
            decoded: uop.decoded,
            pdst: uop.pdst,
            old_pdst: old_pdst,
            has_destination: uop.has_destination,
            value: '0
        };
    endfunction

    rob_entry_t entries_q [0:ROB_ENTRY_COUNT-1];

    // tags and wrapping
    rob_tag_t head_tag_q, tail_tag_q; // head and tail tags of the ROB
    logic [ROB_INDEX_W:0] count_q; // 0..16, valid entries count

    // retirement and allocation
    rob_entry_t head_entry;
    rob_entry_t resolving_entry;
    logic       retire_fire; // retirement occurs for head entry this cycle
    logic       recover_branch;

    assign head_entry = entries_q[head_tag_q.index];
    assign rob_head_tag_o = head_tag_q;
    assign resolving_entry = entries_q[recover_branch_tag_i.index];
    assign branch_pending_o = rst_ni && !flush_all_i && resolving_entry.valid &&
                              resolving_entry.branch_pending &&
                              resolving_entry.rob_tag == recover_branch_tag_i;
    assign recover_branch = recover_branch_i && branch_pending_o;

    // Completion may arrive before the branch result, so keep its tag live until resolution.
    assign retire_valid_o     = rst_ni && !flush_all_i && (count_q != 0) && head_entry.complete &&
                                (!head_entry.branch_pending || head_entry.exception);
    assign retire_exception_o = retire_valid_o && head_entry.exception;
    assign retire_fire        = retire_valid_o && retire_ready_i;

    always_comb begin
        retire_data_o                 = '0;
        retire_data_o.rob_tag         = head_entry.rob_tag;
        retire_data_o.decoded         = head_entry.decoded;
        retire_data_o.pdst            = head_entry.pdst;
        retire_data_o.old_pdst        = head_entry.old_pdst;
        retire_data_o.has_destination = head_entry.has_destination;
        retire_data_o.value           = head_entry.value;
    end

    // free old p regs
    assign reclaim_valid_o = retire_fire && !head_entry.exception &&
                             head_entry.has_destination && (head_entry.old_pdst != '0);
    assign reclaim_pdst_o  = head_entry.old_pdst;

    logic [ROB_INDEX_W:0] free_slots_effective;

    assign rob_tail_tag_o = tail_tag_q;

    always_comb begin
        // slot free and new alloc in same clock edge
        free_slots_effective = (ROB_INDEX_W+1)'(ROB_ENTRY_COUNT) - count_q + (ROB_INDEX_W+1)'(retire_fire);

        if (!rst_ni || flush_all_i || recover_branch) begin
            rob_admission_count_o = 2'd0;
        end else if (free_slots_effective >= 2) begin
            rob_admission_count_o = 2'd2;
        end else if (free_slots_effective == 1) begin
            rob_admission_count_o = 2'd1;
        end else begin
            rob_admission_count_o = 2'd0;
        end
    end

    // flush, recovery, completion, allocation, retirement
    rob_tag_t      next_head_tag;
    rob_tag_t      recover_tail_tag;
    rob_tag_flat_t recovery_count;
    rob_tag_t      lane0_tag, lane1_tag;

    assign next_head_tag    = retire_fire ? increment_rob_tag(head_tag_q, 2'd1) : head_tag_q;
    assign recover_tail_tag = increment_rob_tag(recover_branch_tag_i, 2'd1);
    assign recovery_count   = rob_tag_distance(recover_tail_tag, next_head_tag);
    assign lane0_tag        = tail_tag_q;
    assign lane1_tag        = increment_rob_tag(tail_tag_q, 2'd1);

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            head_tag_q <= '0;
            tail_tag_q <= '0;
            count_q    <= '0;
            for (int i = 0; i < ROB_ENTRY_COUNT; i++) begin
                entries_q[i] <= '0;
            end
        end else if (flush_all_i) begin
            // Skip past the generation of every tag allocated before the flush.
            head_tag_q <= '{generation: tail_tag_q.generation + 1'b1, index: '0};
            tail_tag_q <= '{generation: tail_tag_q.generation + 1'b1, index: '0};
            count_q    <= '0;
            for (int i = 0; i < ROB_ENTRY_COUNT; i++) begin
                entries_q[i].valid    <= 1'b0;
                entries_q[i].complete <= 1'b0;
            end
        end else begin
            // in order retire
            if (retire_fire) begin
                entries_q[head_tag_q.index].valid    <= 1'b0;
                entries_q[head_tag_q.index].complete <= 1'b0;
            end
            head_tag_q <= next_head_tag;

            // writeback
            for (int p = 0; p < NUM_WB_PORTS; p++) begin
                if (wb_valid_i[p]) begin
                    automatic logic [ROB_INDEX_W-1:0] wb_idx = wb_result_i[p].rob_tag.index;
                    if (entries_q[wb_idx].valid &&
                        entries_q[wb_idx].rob_tag == wb_result_i[p].rob_tag) begin
                        entries_q[wb_idx].complete <= 1'b1;
                        // Either completion port can latch an exception for this entry.
                        if (wb_exception_i[p]) entries_q[wb_idx].exception <= 1'b1;
                        if (wb_result_i[p].writeback_valid) begin
                            entries_q[wb_idx].value <= wb_result_i[p].value;
                        end
                    end
                end
            end

            // branch mispredict recovery
            if (branch_pending_o && (resolve_branch_i || recover_branch_i))
                entries_q[recover_branch_tag_i.index].branch_pending <= 1'b0;

            if (recover_branch) begin
                // squash all entries younger than recover_branch_tag_i
                for (int i = 0; i < ROB_ENTRY_COUNT; i++) begin
                    if (entries_q[i].valid &&
                        rob_tag_distance(entries_q[i].rob_tag, next_head_tag) >= recovery_count) begin
                        entries_q[i].valid    <= 1'b0;
                        entries_q[i].complete <= 1'b0;
                    end
                end
                tail_tag_q <= recover_tail_tag;
                count_q    <= recovery_count[ROB_INDEX_W:0];
            end else begin
                if (alloc_count_i >= 2'd1)
                    entries_q[lane0_tag.index] <= allocate_entry(
                        alloc_bundle_i.lane0, lane0_tag, alloc_old_pdst_lane0_i);
                if (alloc_count_i == 2'd2)
                    entries_q[lane1_tag.index] <= allocate_entry(
                        alloc_bundle_i.lane1, lane1_tag, alloc_old_pdst_lane1_i);

                tail_tag_q <= increment_rob_tag(tail_tag_q, alloc_count_i);
                count_q    <= count_q + (ROB_INDEX_W+1)'(alloc_count_i) - (ROB_INDEX_W+1)'(retire_fire);
            end
        end
    end

`ifdef ENABLE_PROTOCOL_ASSERTIONS
    always_ff @(posedge clk_i) if (rst_ni && !flush_all_i && !recover_branch) begin
        assert (alloc_count_i <= rob_admission_count_o);
        assert (count_q <= (ROB_INDEX_W+1)'(ROB_ENTRY_COUNT));
        assert (rob_tag_distance(tail_tag_q, head_tag_q) == ROB_TAG_W'(count_q));
    end
`endif
endmodule
