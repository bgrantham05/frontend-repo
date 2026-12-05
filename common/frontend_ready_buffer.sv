module frontend_ready_buffer (
    input logic clk_i,
    input logic rst_ni,
    input logic flush_i,
    input rv32_ooo_pkg::lane_count_t input_count_i,
    input frontend_local_pkg::fetch_slot_t input_lane0_i,
    input frontend_local_pkg::fetch_slot_t input_lane1_i,
    output logic input_ready_o,
    output rv32_ooo_pkg::lane_count_t output_count_o,
    output frontend_local_pkg::fetch_slot_t output_lane0_o,
    output frontend_local_pkg::fetch_slot_t output_lane1_o,
    input rv32_ooo_pkg::lane_count_t output_accept_count_i
);
    import rv32_ooo_pkg::*;
    import frontend_local_pkg::*;

    localparam int DEPTH = 4;
    localparam int FETCH_WIDTH = 2;
    typedef logic [$clog2(DEPTH + 1)-1:0] count_t;

    // Slot zero is the oldest instruction.
    fetch_slot_t slots_q [DEPTH], slots_d [DEPTH];
    count_t count_q, count_d;
    int unsigned pop_count, push_count, remaining_count;

    always_comb begin
        output_count_o = '0;
        output_lane0_o = '0;
        output_lane1_o = '0;
        if (rst_ni && !flush_i) begin
            output_count_o = count_q >= count_t'(FETCH_WIDTH) ? lane_count_t'(FETCH_WIDTH)
                                                    : lane_count_t'(count_q);
            if (count_q != 0) output_lane0_o = slots_q[0];
            if (count_q >= 2) output_lane1_o = slots_q[1];
        end
    end

    always_comb begin
        pop_count = int'(output_accept_count_i);
        if (pop_count > int'(output_count_o)) pop_count = int'(output_count_o);
        remaining_count = int'(count_q) - pop_count;

        // Reserve room for a full fetch pair after this cycle's dequeue.
        input_ready_o = rst_ni && !flush_i && remaining_count <= DEPTH - FETCH_WIDTH;
        push_count = 0;
        if (input_ready_o && int'(input_count_i) <= FETCH_WIDTH)
            push_count = int'(input_count_i);

        slots_d = '{default: '0};
        for (int i = 0; i < DEPTH; i++) begin
            if (i < remaining_count) slots_d[i] = slots_q[i + pop_count];
        end
        if (push_count >= 1) slots_d[remaining_count] = input_lane0_i;
        if (push_count == 2) slots_d[remaining_count + 1] = input_lane1_i;
        count_d = count_t'(remaining_count + push_count);
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            count_q <= '0;
            slots_q <= '{default: '0};
        end else if (flush_i) begin
            count_q <= '0;
            slots_q <= '{default: '0};
        end else begin
            count_q <= count_d;
            slots_q <= slots_d;
        end
    end

`ifdef ENABLE_PROTOCOL_ASSERTIONS
    always_ff @(posedge clk_i) if (rst_ni && !flush_i) begin
        assert (int'(input_count_i) <= FETCH_WIDTH);
        assert (output_accept_count_i <= output_count_o);
        assert (count_q <= count_t'(DEPTH));
    end
`endif
endmodule
