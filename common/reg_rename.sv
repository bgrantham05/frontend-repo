// rename up to two instructions and save changes only for accepted lanes
module frontend_reg_rename (
    input logic clk_i,
    input logic rst_ni,

    input rv32_ooo_pkg::lane_count_t decoded_count_i,
    input rv32_ooo_pkg::decoded_uop_t decoded_lane0_i,
    input rv32_ooo_pkg::decoded_uop_t decoded_lane1_i,

    // limit how many lanes can go out based on ROB space, checkpoints, and recovery
    input rv32_ooo_pkg::lane_count_t admission_count_i,
    input rv32_ooo_pkg::rob_tag_t rob_tail_tag_i,
    input logic older_branch_pending_i,
    input rv32_ooo_pkg::lane_count_t dispatch_accept_count_i,
    input rv32_ooo_pkg::rob_tag_t rob_head_tag_i,
    input logic branch_resolve_valid_i,
    input logic branch_mispredict_i,
    input rv32_ooo_pkg::rob_tag_t branch_result_tag_i,

    output rv32_ooo_pkg::lane_count_t dispatch_count_o,
    output rv32_ooo_pkg::renamed_bundle_t dispatch_bundle_o,
    output rv32_ooo_pkg::phys_reg_t old_pdst_lane0_o,
    output rv32_ooo_pkg::phys_reg_t old_pdst_lane1_o,

    // return the old physical register when its replacement retires
    input logic reclaim_valid_i,
    input rv32_ooo_pkg::phys_reg_t reclaim_pdst_i,
    output rv32_ooo_pkg::free_count_t free_count_o
);
    import rv32_ooo_pkg::*;

    localparam int FREE_DEPTH = PHYS_REG_COUNT - ARCH_REG_COUNT;
    typedef logic [$clog2(FREE_DEPTH)-1:0] free_ptr_t;

    // the RAT holds the latest physical register for each architectural register
    phys_reg_t rat_q [0:ARCH_REG_COUNT-1];
    // take free registers from the head, return them at the tail
    phys_reg_t free_q [0:FREE_DEPTH-1];
    free_ptr_t head_q, tail_q; // where to take and return registers
    free_count_t free_count_q; // registers available right now
    lane_count_t accepted_count, allocation_count;

    localparam int CHECKPOINT_DEPTH = 4;
    logic [CHECKPOINT_DEPTH-1:0] checkpoint_valid_q;
    rob_tag_t checkpoint_tag_q [CHECKPOINT_DEPTH];
    phys_reg_t checkpoint_rat_q [CHECKPOINT_DEPTH][ARCH_REG_COUNT];
    logic [PHYS_REG_COUNT-1:0] younger_pdst_q [CHECKPOINT_DEPTH];
    logic [PHYS_REG_COUNT-1:0] squash_pending_q, lane0_pdst_mask, lane1_pdst_mask;
    int checkpoint_lane0, checkpoint_lane1, resolved_checkpoint;
    logic lane0_branch, lane1_branch, restore_checkpoint;
    phys_reg_t squashed_pdst;
    logic return_squashed;

    function automatic logic has_destination(input decoded_uop_t uop);
        return uop.writes_rd && uop.rd != 0 && !uop.illegal && !uop.fetch_error;
    endfunction

    // let lane 1 see lane 0's new mapping when they use the same register
    function automatic phys_reg_t lane1_mapping(input arch_reg_t reg_id);
        if (dispatch_bundle_o.lane0.has_destination && reg_id == decoded_lane0_i.rd)
            return dispatch_bundle_o.lane0.pdst;
        return rat_q[reg_id]; // use the saved mapping if lane 0 didn't change it
    endfunction

    assign lane0_branch = is_control_flow(decoded_lane0_i);
    assign lane1_branch = is_control_flow(decoded_lane1_i);
    assign restore_checkpoint = branch_resolve_valid_i && branch_mispredict_i &&
                                resolved_checkpoint >= 0;
    assign return_squashed = !reclaim_valid_i && squash_pending_q != '0;

    always_comb begin
        checkpoint_lane0 = -1;
        checkpoint_lane1 = -1;
        resolved_checkpoint = -1;
        for (int i = 0; i < CHECKPOINT_DEPTH; i++) begin
            if (!checkpoint_valid_q[i]) begin
                if (checkpoint_lane0 < 0) checkpoint_lane0 = i;
                else if (checkpoint_lane1 < 0) checkpoint_lane1 = i;
            end else if (checkpoint_tag_q[i] == branch_result_tag_i) begin
                resolved_checkpoint = i;
            end
        end
        if (!lane0_branch) checkpoint_lane1 = checkpoint_lane0;
    end

    always_comb begin
        lane0_pdst_mask = '0;
        lane1_pdst_mask = '0;
        if (accepted_count >= 1 && dispatch_bundle_o.lane0.has_destination)
            lane0_pdst_mask[dispatch_bundle_o.lane0.pdst] = 1'b1;
        if (accepted_count >= 2 && dispatch_bundle_o.lane1.has_destination)
            lane1_pdst_mask[dispatch_bundle_o.lane1.pdst] = 1'b1;
        squashed_pdst = '0;
        for (int i = PHYS_REG_COUNT - 1; i > 0; i--)
            if (squash_pending_q[i]) squashed_pdst = phys_reg_t'(i);
    end

    assign free_count_o = free_count_q;
    assign accepted_count = dispatch_accept_count_i <= dispatch_count_o
                          ? dispatch_accept_count_i : dispatch_count_o;

    // offer as many lanes as we have room for before the backend decides how many to take
    always_comb begin
        dispatch_count_o = 0; // offer nothing until a lane fits
        dispatch_bundle_o = '0;
        old_pdst_lane0_o = '0;
        old_pdst_lane1_o = '0;

        if (rst_ni && !branch_resolve_valid_i && squash_pending_q == '0 &&
            decoded_count_i >= 1 && admission_count_i >= 1 &&
            (!lane0_branch || checkpoint_lane0 >= 0) &&
            (!has_destination(decoded_lane0_i) || free_count_q >= 1)) begin
            dispatch_count_o = 1; // the older instruction fits
            dispatch_bundle_o.lane0.decoded = decoded_lane0_i;
            dispatch_bundle_o.lane0.rob_tag = rob_tail_tag_i;
            dispatch_bundle_o.lane0.psrc1 = decoded_lane0_i.uses_rs1 ? rat_q[decoded_lane0_i.rs1] : '0;
            dispatch_bundle_o.lane0.psrc2 = decoded_lane0_i.uses_rs2 ? rat_q[decoded_lane0_i.rs2] : '0;
            dispatch_bundle_o.lane0.under_unresolved_branch =
                older_branch_pending_i || (|checkpoint_valid_q);
            dispatch_bundle_o.lane0.has_destination = has_destination(decoded_lane0_i);
            if (dispatch_bundle_o.lane0.has_destination) begin
                dispatch_bundle_o.lane0.pdst = free_q[head_q]; // use the first free register
                old_pdst_lane0_o = rat_q[decoded_lane0_i.rd]; // save the old register to free at retirement
            end

            if (decoded_count_i >= 2 && admission_count_i >= 2 &&
                (!lane1_branch || checkpoint_lane1 >= 0) &&
                (!has_destination(decoded_lane1_i) ||
                 free_count_q > free_count_t'(dispatch_bundle_o.lane0.has_destination))) begin
                dispatch_count_o = 2; // the younger instruction fits too
                dispatch_bundle_o.lane1.decoded = decoded_lane1_i;
                dispatch_bundle_o.lane1.rob_tag = increment_rob_tag(rob_tail_tag_i, 2'd1);
                dispatch_bundle_o.lane1.psrc1 = decoded_lane1_i.uses_rs1
                                             ? lane1_mapping(decoded_lane1_i.rs1) : '0;
                dispatch_bundle_o.lane1.psrc2 = decoded_lane1_i.uses_rs2
                                             ? lane1_mapping(decoded_lane1_i.rs2) : '0;
                dispatch_bundle_o.lane1.under_unresolved_branch =
                    older_branch_pending_i || (|checkpoint_valid_q) || lane0_branch;
                dispatch_bundle_o.lane1.has_destination = has_destination(decoded_lane1_i);
                if (dispatch_bundle_o.lane1.has_destination) begin
                    dispatch_bundle_o.lane1.pdst =
                        free_q[head_q + free_ptr_t'(dispatch_bundle_o.lane0.has_destination)];
                    old_pdst_lane1_o = lane1_mapping(decoded_lane1_i.rd); // lane 0 may have just replaced this mapping
                end
            end
        end
    end

    // only accepted lanes with a destination use a free register
    assign allocation_count =
        lane_count_t'(accepted_count >= 1 && dispatch_bundle_o.lane0.has_destination) +
        lane_count_t'(accepted_count >= 2 && dispatch_bundle_o.lane1.has_destination);

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            checkpoint_valid_q <= '0;
            squash_pending_q <= '0;
            for (int i = 0; i < ARCH_REG_COUNT; i++)
                rat_q[i] <= phys_reg_t'(i); // start with x0 to p0, x1 to p1, and so on
            for (int i = 0; i < FREE_DEPTH; i++)
                free_q[i] <= phys_reg_t'(ARCH_REG_COUNT + i); // start with p32 through p63 free
            head_q <= '0;
            tail_q <= '0;
            free_count_q <= free_count_t'(FREE_DEPTH);
        end else begin
            if (restore_checkpoint) begin
                for (int i = 0; i < ARCH_REG_COUNT; i++)
                    rat_q[i] <= checkpoint_rat_q[resolved_checkpoint][i];
            end else begin
                // If both lanes write the same register, keep the younger mapping.
                if (accepted_count >= 1 && dispatch_bundle_o.lane0.has_destination)
                    rat_q[decoded_lane0_i.rd] <= dispatch_bundle_o.lane0.pdst;
                if (accepted_count >= 2 && dispatch_bundle_o.lane1.has_destination)
                    rat_q[decoded_lane1_i.rd] <= dispatch_bundle_o.lane1.pdst;
            end

            for (int i = 0; i < CHECKPOINT_DEPTH; i++) begin
                if (checkpoint_valid_q[i]) begin
                    if (branch_resolve_valid_i && i == resolved_checkpoint) begin
                        checkpoint_valid_q[i] <= 1'b0;
                    end else if (restore_checkpoint) begin
                        if (rob_tag_distance(checkpoint_tag_q[i], rob_head_tag_i) >
                            rob_tag_distance(branch_result_tag_i, rob_head_tag_i))
                            checkpoint_valid_q[i] <= 1'b0;
                        // Surviving older checkpoints must forget reclaimed allocations.
                        younger_pdst_q[i] <= younger_pdst_q[i] &
                                             ~younger_pdst_q[resolved_checkpoint];
                    end else begin
                        younger_pdst_q[i] <= younger_pdst_q[i] |
                                             lane0_pdst_mask | lane1_pdst_mask;
                    end
                end
            end
            if (accepted_count >= 1 && lane0_branch && checkpoint_lane0 >= 0) begin
                checkpoint_valid_q[checkpoint_lane0] <= 1'b1;
                checkpoint_tag_q[checkpoint_lane0] <= dispatch_bundle_o.lane0.rob_tag;
                younger_pdst_q[checkpoint_lane0] <= lane1_pdst_mask;
                for (int i = 0; i < ARCH_REG_COUNT; i++)
                    checkpoint_rat_q[checkpoint_lane0][i] <= lane1_mapping(arch_reg_t'(i));
            end
            if (accepted_count >= 2 && lane1_branch && checkpoint_lane1 >= 0) begin
                checkpoint_valid_q[checkpoint_lane1] <= 1'b1;
                checkpoint_tag_q[checkpoint_lane1] <= dispatch_bundle_o.lane1.rob_tag;
                younger_pdst_q[checkpoint_lane1] <= '0;
                for (int i = 0; i < ARCH_REG_COUNT; i++)
                    checkpoint_rat_q[checkpoint_lane1][i] <=
                        (dispatch_bundle_o.lane1.has_destination &&
                         decoded_lane1_i.rd == arch_reg_t'(i))
                        ? dispatch_bundle_o.lane1.pdst : lane1_mapping(arch_reg_t'(i));
            end

            // take new registers and return one old register on the same edge
            head_q <= head_q + free_ptr_t'(allocation_count);
            if (reclaim_valid_i || return_squashed) begin
                free_q[tail_q] <= reclaim_valid_i ? reclaim_pdst_i : squashed_pdst;
                tail_q <= tail_q + 1'b1;
            end
            free_count_q <= free_count_q - free_count_t'(allocation_count)
                                          + free_count_t'(reclaim_valid_i || return_squashed);
            // Preserve normal retirement returns, even when recovery is in progress.
            squash_pending_q <= (squash_pending_q &
                ~(return_squashed ? (PHYS_REG_COUNT'(1) << squashed_pdst) : '0)) |
                (restore_checkpoint ? younger_pdst_q[resolved_checkpoint] : '0);
        end
    end

`ifdef ENABLE_PROTOCOL_ASSERTIONS
    always_ff @(posedge clk_i) if (rst_ni) begin
        assert (decoded_count_i <= 2 && admission_count_i <= 2);
        assert (dispatch_accept_count_i <= dispatch_count_o);
        assert (free_count_q <= free_count_t'(FREE_DEPTH));
        if (reclaim_valid_i) begin
            assert (reclaim_pdst_i != 0);
            assert (free_count_q < free_count_t'(FREE_DEPTH));
        end
    end
`endif
endmodule
