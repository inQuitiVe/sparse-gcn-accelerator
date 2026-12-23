// Runs the FP16 multiplier and adder alone on the operands of model/gcn_model.py.
`timescale 1ns / 1ps

module tb_fp16;

parameter CASES = 200000;

reg  [31:0] operands [0:CASES-1];
reg  [15:0] a, b;
wire [15:0] product, sum;
integer     i, f;

FP16_multi u_multi (a, b, product);
FP16_add   u_add   (a, b, sum);

initial begin
    $readmemh("operands.mem", operands);
    f = $fopen("results.mem", "w");
    for (i = 0; i < CASES; i = i + 1) begin
        {a, b} = operands[i];
        #1 $fdisplay(f, "%h %h %h %h", a, b, product, sum);
    end
    $finish(0);
end

endmodule
