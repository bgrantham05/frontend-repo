`timescale 1ns/1ps
module frontend_with_rob_tb;
    import rv32_ooo_pkg::*;
    logic clk = 0, rst_n = 0;
    always #5 clk = !clk;

    instruction_memory_if imem();
    frontend_backend_if backend(clk, rst_n);
    backend_memory_if memory();
    logic [1:0] completion_exception = '0;
    logic trap_valid, retire_ready = 1;
    rob_retire_data_t trap_data;
    rob_tag_t older_tag, branch_tag;

    frontend_with_rob dut (
        .clk_i(clk), .rst_ni(rst_n), .imem(imem), .backend(backend), .memory(memory),
        .completion_exception_i(completion_exception), .retire_ready_i(retire_ready),
        .trap_valid_o(trap_valid), .trap_data_o(trap_data)
    );

    assign imem.error = '0;
    assign memory.disp_ready = 1'b1;
    always_ff @(posedge clk) if (imem.read_enable) begin
        case (imem.address)
            0:  imem.data <= {32'h00c000ef, 32'h00100293}; // addi x5 then jal x1, +12
            8:  imem.data <= {32'h00100313, 32'h00100093}; // wrong path writes x1 and x6
            16: imem.data <= {32'hffffffff, 32'h00008013}; // read x1 then illegal
            default: imem.data <= {32'h00000013, 32'h00000013};
        endcase
    end

    task automatic reject_mispredict(input rob_tag_t tag);
        rob_tag_t saved_tail;
        saved_tail = dut.tail_tag;
        backend.branch_result_tag = tag;
        backend.branch_result_pc = 32'h100;
        backend.branch_resolve_valid = 1;
        backend.branch_mispredict = 1;
        #1;
        if (dut.datapath.redirect)
            $fatal(1, "Invalid branch result redirected fetch");
        @(negedge clk);
        if (dut.tail_tag != saved_tail)
            $fatal(1, "Invalid branch result changed the ROB tail");
        backend.branch_resolve_valid = 0;
        backend.branch_mispredict = 0;
    endtask

    initial begin
        backend.dispatch_capacity = 2;
        backend.completion_valid_0 = 0;
        backend.completion_valid_1 = 0;
        backend.completion_0 = '0;
        backend.completion_1 = '0;
        backend.branch_resolve_valid = 0;
        backend.branch_mispredict = 0;
        backend.branch_result_tag = '0;
        backend.branch_result_pc = '0;
        @(negedge clk);
        rst_n = 1;

        do @(negedge clk); while (backend.dispatch_accept_count != 2);
        older_tag = backend.dispatch_bundle.lane0.rob_tag;
        branch_tag = backend.dispatch_bundle.lane1.rob_tag;
        if (backend.dispatch_bundle.lane1.pdst != 33)
            $fatal(1, "The branch must allocate p33 for its link");
        @(negedge clk);
        if (backend.dispatch_accept_count != 2 || backend.dispatch_bundle.lane0.decoded.pc != 8)
            $fatal(1, "Expected wrong-path bundle to allocate before branch resolution");
        @(negedge clk);
        reject_mispredict(older_tag);
        reject_mispredict('{generation: branch_tag.generation + 1'b1, index: branch_tag.index});
        backend.completion_0.rob_tag = branch_tag;
        backend.completion_valid_0 = 1;
        backend.branch_resolve_valid = 1;
        backend.branch_mispredict = 1;
        backend.branch_result_tag = branch_tag;
        backend.branch_result_pc = 16;
        @(negedge clk);
        backend.completion_valid_0 = 0;
        backend.branch_resolve_valid = 0;
        backend.branch_mispredict = 0;
        if (backend.retire_valid || backend.rob_head_tag != older_tag)
            $fatal(1, "A completed branch may not bypass the incomplete head");
        reject_mispredict(branch_tag);

        // Hold the redirected bundle while checking retirement backpressure.
        backend.dispatch_capacity = 0;
        retire_ready = 0;
        backend.completion_0.rob_tag = older_tag;
        backend.completion_valid_0 = 1;
        @(negedge clk);
        backend.completion_valid_0 = 0;
        repeat (3) begin
            if (backend.retire_valid || backend.rob_head_tag != older_tag)
                $fatal(1, "Retirement advanced while the consumer was stalled");
            @(negedge clk);
        end
        retire_ready = 1;
        #1;
        if (!backend.retire_valid || backend.retire_tag != older_tag)
            $fatal(1, "The older completed instruction must retire first");
        @(negedge clk);
        if (!backend.retire_valid || backend.retire_tag != branch_tag)
            $fatal(1, "The completed branch must retire second");
        backend.dispatch_capacity = 2;
        #1;
        while (backend.dispatch_accept_count == 0) @(negedge clk);
        if (backend.dispatch_bundle.lane0.decoded.pc != 16 ||
            backend.dispatch_bundle.lane0.psrc1 != 33 ||
            backend.dispatch_bundle.lane0.rob_tag != increment_rob_tag(branch_tag, 2'd1))
            $fatal(1, "Recovery must redirect, preserve the link mapping, and rewind the ROB");
        backend.completion_0.rob_tag = backend.dispatch_bundle.lane0.rob_tag;
        @(negedge clk);
        backend.completion_valid_0 = 1;
        @(negedge clk);
        backend.completion_valid_0 = 0;
        if (!backend.retire_valid) $fatal(1, "Target instruction must retire before the fault");
        repeat (2) @(negedge clk);
        if (!trap_valid || trap_data.decoded.pc != 20 ||
            backend.retire_valid || backend.dispatch_accept_count != 0)
            $fatal(1, "An illegal instruction must hold the head and stop dispatch");

        // A second completion in the same cycle must preserve the first port's fault.
        rst_n = 0;
        @(negedge clk);
        rst_n = 1;
        do @(negedge clk); while (backend.dispatch_accept_count != 2);
        older_tag = backend.dispatch_bundle.lane0.rob_tag;
        @(negedge clk);
        backend.completion_0.rob_tag = older_tag;
        backend.completion_1.rob_tag = older_tag;
        backend.completion_valid_0 = 1;
        backend.completion_valid_1 = 1;
        completion_exception = 2'b01;
        @(negedge clk);
        if (!trap_valid || trap_data.rob_tag != older_tag || backend.retire_valid)
            $fatal(1, "A fault on either completion port must trap at the ROB head");

        rst_n = 0;
        backend.completion_valid_0 = 0;
        backend.completion_valid_1 = 0;
        completion_exception = '0;
        @(negedge clk);
        rst_n = 1;
        do @(negedge clk); while (backend.dispatch_accept_count != 2);
        older_tag = backend.dispatch_bundle.lane0.rob_tag;
        branch_tag = backend.dispatch_bundle.lane1.rob_tag;
        @(negedge clk);
        backend.completion_0.rob_tag = older_tag;
        backend.completion_1.rob_tag = branch_tag;
        backend.completion_valid_0 = 1;
        backend.completion_valid_1 = 1;
        @(negedge clk);
        backend.completion_valid_0 = 0;
        backend.completion_valid_1 = 0;
        if (!backend.retire_valid || backend.retire_tag != older_tag)
            $fatal(1, "The older instruction should retire before branch resolution");
        @(negedge clk);
        if (backend.retire_valid || backend.rob_head_tag != branch_tag)
            $fatal(1, "The completed branch must wait for its resolution");
        backend.branch_result_tag = branch_tag;
        backend.branch_resolve_valid = 1;
        @(negedge clk);
        backend.branch_resolve_valid = 0;
        if (!backend.retire_valid || backend.retire_tag != branch_tag)
            $fatal(1, "The branch should retire after a correct resolution");
        $display("frontend_with_rob_tb passed");
        $finish;
    end

    initial begin
        #1000;
        $fatal(1, "Timed out");
    end
endmodule
