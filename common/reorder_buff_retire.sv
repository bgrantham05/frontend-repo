// 16-entry reorder buffer (ROB)
module frontend_rob
    import rv32_ooo_pkg::*;
#(
    parameter int unsigned NUM_WB_PORTS = 2 // number of concurrent completion/writeback ports
) (
    input  logic clk_i,
    input  logic rst_ni,

    // allocation and dispatch
    output rob_tag_t         rob_tail_tag_o,       // next tag to assign to lane 0
    output lane_count_t      rob_admission_count_o,// 0, 1, or 2 free slots available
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
    // flush
    input  logic             flush_all_i,

    // in order retire
    input  logic             retire_ready_i,       // tie to 1'b1 if retirement never stalls
    output logic             retire_valid_o,
    output rob_retire_data_t retire_data_o,
    output logic             retire_exception_o,

    // rename
    output logic             reclaim_valid_o, // For physical register reclamation
    output phys_reg_t        reclaim_pdst_o
);

    typedef struct packed {
        logic            valid;
        logic            complete;
        logic            exception;
        rob_tag_t        rob_tag;
        decoded_uop_t    decoded;
        phys_reg_t       pdst;
        phys_reg_t       old_pdst;
        logic            has_destination;
        logic [XLEN-1:0] value;
    } rob_entry_t;

    rob_entry_t entries_q [0:ROB_ENTRY_COUNT-1];

    // tags and wrapping
    rob_tag_t head_tag_q, tail_tag_q; // head and tail tags of the ROB
    logic [ROB_INDEX_W:0] count_q; // 0..16, valid entries count

    // retirement and allocation
    rob_entry_t head_entry;
    logic       retire_fire; // retirement occurs for head entry this cycle

    assign head_entry = entries_q[head_tag_q.index];

    // stop retire of incomplete instrs
    assign retire_valid_o     = rst_ni && !flush_all_i && (count_q != 0) && head_entry.complete;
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

    // backpressure stuff
    logic [ROB_INDEX_W:0] free_slots_effective; // Calculates free slots available for allocation, accounting for for instructions retiring this cycle

    assign rob_tail_tag_o = tail_tag_q;

    always_comb begin
        // slot free and new alloc in same clock edge
        free_slots_effective = (ROB_INDEX_W+1)'(ROB_ENTRY_COUNT) - count_q + (ROB_INDEX_W+1)'(retire_fire);

        if (!rst_ni || flush_all_i || recover_branch_i) begin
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
    rob_tag_flat_t keep_distance;
    rob_tag_flat_t entry_distance;
    rob_tag_t      lane0_tag, lane1_tag;

    assign next_head_tag    = retire_fire ? increment_rob_tag(head_tag_q, 2'd1) : head_tag_q;
    assign recover_tail_tag = increment_rob_tag(recover_branch_tag_i, 2'd1);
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
            // in flight writebacks not match for full flushes
            head_tag_q <= '{generation: head_tag_q.generation + 2'd1, index: '0};
            tail_tag_q <= '{generation: head_tag_q.generation + 2'd1, index: '0};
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
                        entries_q[wb_idx].complete  <= 1'b1;
                        entries_q[wb_idx].exception <= entries_q[wb_idx].exception || wb_exception_i[p];
                        if (wb_result_i[p].writeback_valid) begin
                            entries_q[wb_idx].value <= wb_result_i[p].value;
                        end
                    end
                end
            end

            // branch mispredict recovery
            if (recover_branch_i) begin
                // squash all entries younger than recover_branch_tag_i
                keep_distance = rob_tag_distance(recover_tail_tag, next_head_tag);
                for (int i = 0; i < ROB_ENTRY_COUNT; i++) begin
                    if (entries_q[i].valid) begin
                        entry_distance = rob_tag_distance(entries_q[i].rob_tag, next_head_tag);
                        if (entry_distance >= keep_distance) begin
                            entries_q[i].valid    <= 1'b0;
                            entries_q[i].complete <= 1'b0;
                        end
                    end
                end
                tail_tag_q <= recover_tail_tag;
                count_q    <= keep_distance[ROB_INDEX_W:0];
            end else begin
                // allocate lane 0
                if (alloc_count_i >= 2'd1) begin
                    entries_q[lane0_tag.index].valid           <= 1'b1;
                    // faulting instructions complete immediately to trap at head
                    entries_q[lane0_tag.index].complete        <= alloc_bundle_i.lane0.decoded.illegal ||
                                                                  alloc_bundle_i.lane0.decoded.fetch_error;
                    entries_q[lane0_tag.index].exception       <= alloc_bundle_i.lane0.decoded.illegal ||
                                                                  alloc_bundle_i.lane0.decoded.fetch_error;
                    entries_q[lane0_tag.index].rob_tag         <= lane0_tag;
                    entries_q[lane0_tag.index].decoded         <= alloc_bundle_i.lane0.decoded;
                    entries_q[lane0_tag.index].pdst            <= alloc_bundle_i.lane0.pdst;
                    entries_q[lane0_tag.index].old_pdst        <= alloc_old_pdst_lane0_i;
                    entries_q[lane0_tag.index].has_destination <= alloc_bundle_i.lane0.has_destination;
                    entries_q[lane0_tag.index].value           <= '0;
                end

                // allocate lane 1
                if (alloc_count_i == 2'd2) begin
                    entries_q[lane1_tag.index].valid           <= 1'b1;
                    entries_q[lane1_tag.index].complete        <= alloc_bundle_i.lane1.decoded.illegal ||
                                                                  alloc_bundle_i.lane1.decoded.fetch_error;
                    entries_q[lane1_tag.index].exception       <= alloc_bundle_i.lane1.decoded.illegal ||
                                                                  alloc_bundle_i.lane1.decoded.fetch_error;
                    entries_q[lane1_tag.index].rob_tag         <= lane1_tag;
                    entries_q[lane1_tag.index].decoded         <= alloc_bundle_i.lane1.decoded;
                    entries_q[lane1_tag.index].pdst            <= alloc_bundle_i.lane1.pdst;
                    entries_q[lane1_tag.index].old_pdst        <= alloc_old_pdst_lane1_i;
                    entries_q[lane1_tag.index].has_destination <= alloc_bundle_i.lane1.has_destination;
                    entries_q[lane1_tag.index].value           <= '0;
                end

                tail_tag_q <= increment_rob_tag(tail_tag_q, alloc_count_i);
                count_q    <= count_q + (ROB_INDEX_W+1)'(alloc_count_i) - (ROB_INDEX_W+1)'(retire_fire);
            end
        end
    end

`ifdef ENABLE_PROTOCOL_ASSERTIONS
    always_ff @(posedge clk_i) if (rst_ni && !flush_all_i && !recover_branch_i) begin
        assert (alloc_count_i <= rob_admission_count_o);
        assert (count_q <= (ROB_INDEX_W+1)'(ROB_ENTRY_COUNT));
        assert (rob_tag_distance(tail_tag_q, head_tag_q) == ROB_TAG_W'(count_q));
    end
`endif
endmodule