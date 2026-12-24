// Runs one test case of model/gcn_model.py: four passes, 8 output columns, 800 values.
// Run it in the folder that holds input.mem and golden.mem.
`timescale 1ns / 1ps

module tb_gcn;

parameter PERIOD = 10;
parameter WORDS  = 1;      // words in input.mem, for all four passes

reg         clk = 0, rst = 0, i_req = 0, i_cmd = 0;
reg  [15:0] i_data = 0;
wire        o_rdy, o_result;
wire [15:0] o_data;

reg  [16:0] in_mem [0:WORDS-1];   // {i_cmd, word}
reg  [15:0] golden [0:799];       // column by column
integer     idx = 0, right = 0, wrong = 0, cycles = 0;
integer     load = 0, aggregate = 0, send = 0;
integer     pass, n, col;
reg  [15:0] cols;

GCN u_gcn (
    .clk(clk), .rst(rst), .i_req(i_req), .i_cmd(i_cmd), .o_rdy(o_rdy), .o_result(o_result),
    .i_p0(i_data[0]),   .i_p1(i_data[1]),   .i_p2(i_data[2]),   .i_p3(i_data[3]),
    .i_p4(i_data[4]),   .i_p5(i_data[5]),   .i_p6(i_data[6]),   .i_p7(i_data[7]),
    .i_p8(i_data[8]),   .i_p9(i_data[9]),   .i_p10(i_data[10]), .i_p11(i_data[11]),
    .i_p12(i_data[12]), .i_p13(i_data[13]), .i_p14(i_data[14]), .i_p15(i_data[15]),
    .o_p0(o_data[0]),   .o_p1(o_data[1]),   .o_p2(o_data[2]),   .o_p3(o_data[3]),
    .o_p4(o_data[4]),   .o_p5(o_data[5]),   .o_p6(o_data[6]),   .o_p7(o_data[7]),
    .o_p8(o_data[8]),   .o_p9(o_data[9]),   .o_p10(o_data[10]), .o_p11(o_data[11]),
    .o_p12(o_data[12]), .o_p13(o_data[13]), .o_p14(o_data[14]), .o_p15(o_data[15])
);

always #(PERIOD/2) clk = ~clk;

// Cycles by phase, seen from the pins
always @(posedge clk) if (rst) begin
    cycles <= cycles + 1;
    if (o_rdy)            send      <= send + 1;
    else if (!o_result)   load      <= load + 1;
    else                  aggregate <= aggregate + 1;
    if (cycles > 300000) begin
        $display("FAIL timeout: right=%0d wrong=%0d", right, wrong);
        $finish(0);
    end
end

// The host drives after the rising edge and moves on when o_result is 0.
task host_cycle;
    begin
        @(posedge clk); #1;
        i_cmd  = (idx < WORDS) ? in_mem[idx][16] : 1'b0;
        i_data = (idx < WORDS) ? in_mem[idx][15:0] : 16'b0;
        @(negedge clk);
    end
endtask

initial begin
`ifdef DUMP_VCD
    $dumpfile("waves.vcd");
    $dumpvars(0, tb_gcn);
`endif
    $readmemh("input.mem", in_mem);
    $readmemh("golden.mem", golden);
    #(PERIOD*2) rst = 1;
    for (pass = 0; pass < 4; pass = pass + 1) begin
        while (o_result !== 1'b1) @(negedge clk);
        i_req = 1;
        host_cycle;
        while (o_result !== 1'b0) begin i_req = 0; host_cycle; end
        begin : words
            forever begin
                if (o_result !== 1'b0) disable words;
                idx = idx + 1;
                host_cycle;
            end
        end
        while (o_rdy !== 1'b1) @(negedge clk);
        cols = o_data;
        if (cols !== {8'd1 + 8'd2 * pass[7:0], 8'd2 * pass[7:0]}) begin
            $display("FAIL pass %0d: column indices %h", pass, cols);
            wrong = wrong + 1;
        end
        for (n = 0; n < 200; n = n + 1) begin
            @(negedge clk);
            col = (n < 100) ? cols[7:0] : cols[15:8];
            if (o_rdy === 1'b1 && o_data === golden[col * 100 + n % 100]) right = right + 1;
            else wrong = wrong + 1;
        end
        @(negedge clk);
        if (o_rdy !== 1'b0) wrong = wrong + 1;
    end
    if (idx != WORDS) begin
        $display("FAIL: %0d of %0d words were read", idx, WORDS);
        wrong = wrong + 1;
    end
    $display("%s right=%0d wrong=%0d cycles=%0d load=%0d aggregate=%0d send=%0d",
             (right == 800 && wrong == 0) ? "PASS" : "FAIL", right, wrong, cycles, load, aggregate, send);
    $finish(0);
end

endmodule
