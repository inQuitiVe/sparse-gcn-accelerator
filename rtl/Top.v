// Sparse GCN accelerator: computes A * X * W, two output columns per pass.
//
// One pass, on the 16-bit input port, one word per cycle while o_result is 0:
//   1. i_req = 1 starts the pass
//   2. index of the first weight column, then 32 + 32 weights of the two columns
//   3. for each non-zero feature: {row[7:0], column[7:0]}, then the value;
//      i_cmd = 1 marks the last value
// The result leaves while o_rdy is 1: one word with the two column indices, then the
// 100 values of the first column and the 100 values of the second.
`define WEIGHT_ROW_SIZE 32
`define WEIGHT_ROW_BITS 5
`define INPUT_ADDR_BITS 8
`define DATA_BITS 16
`define INPUT_ROW_SIZE 100
`define INPUT_ROW_BITS 7 // 2^7=128>100
`define INPUT_COL_BITS 5 // 2^5=32
`define OUTPUT_ROW_BITS 7 // 2^7=128>100
`define OUTPUT_COL_BITS 3 // 2^3=8
`define WEIGHT_COL_BITS 3 // 2^3=8
`define WEIGHT_ADDR_BITS 16
`define INPUT_DATA_SIZE 100

module GCN(clk, rst,
        i_req, i_cmd, o_rdy, o_result,
        i_p0, i_p1, i_p2, i_p3, i_p4, i_p5, i_p6, i_p7,
        i_p8, i_p9, i_p10, i_p11, i_p12, i_p13, i_p14, i_p15,
        o_p0, o_p1, o_p2, o_p3, o_p4, o_p5, o_p6, o_p7,
        o_p8, o_p9, o_p10, o_p11, o_p12, o_p13, o_p14, o_p15);
input clk, rst;
input i_req, i_cmd;
output o_rdy, o_result;
input i_p0, i_p1, i_p2, i_p3, i_p4, i_p5, i_p6, i_p7;
input i_p8, i_p9, i_p10, i_p11, i_p12, i_p13, i_p14, i_p15;
output o_p0, o_p1, o_p2, o_p3, o_p4, o_p5, o_p6, o_p7;
output o_p8, o_p9, o_p10, o_p11, o_p12, o_p13, o_p14, o_p15;

localparam IDLE              = 0;
localparam READ_WEIGHT_ADDR  = 1;
localparam READ_WEIGHT_DATA  = 2;
localparam READ_INPUT        = 3;
localparam WAIT              = 4; // the last row of XW leaves stage 1
localparam S2_COMPUTE        = 5;
localparam OUTPUT_COL        = 6; // column indices
localparam OUTPUT_DATA       = 7;

// Wait after the last feature until its row of XW is stored in Scheduler2 (1 is enough)
localparam S1_LATENCY        = 3;

reg  [2:0]                    state_r, state_w;
reg  [5:0]                    w_cnt_r, w_cnt_w;
reg                           i_word_r, i_word_w;       // 0: row and column, 1: value
reg  [2:0]                    wait_cnt_r, wait_cnt_w;
reg  [`OUTPUT_ROW_BITS-1:0]   o_row_r, o_row_w;
reg                           o_col_r, o_col_w;
reg  [`DATA_BITS-1:0]         o_buf_r, o_buf_w;
reg                           o_rdy_r, o_rdy_w;
reg                           o_result_r, o_result_w;
reg  [`WEIGHT_COL_BITS-1:0]   w_col_idx_r, w_col_idx_w;
reg  [`INPUT_ROW_BITS-1:0]    s1_row_ptr, s1_row_ptr_buffer;
reg  [`INPUT_COL_BITS-1:0]    s1_col_idx, s1_col_idx_buffer;

wire [`DATA_BITS-1:0]         i_word = {i_p15, i_p14, i_p13, i_p12, i_p11, i_p10, i_p9, i_p8,
                                        i_p7, i_p6, i_p5, i_p4, i_p3, i_p2, i_p1, i_p0};

wire [`DATA_BITS-1:0]         s1_data      = i_word;
wire [`DATA_BITS-1:0]         s1_w_data    = i_word;
wire [`WEIGHT_COL_BITS-1:0]   s1_w_col_idx = w_col_idx_r;
wire                          i_s1_rdy     = (state_r == READ_INPUT) && i_word_r;
wire                          s1_switch    = (state_r == READ_WEIGHT_ADDR);

wire [`DATA_BITS-1:0]         s1_pe1_input, s1_pe2_input, s1_pe1_weight, s1_pe2_weight;
wire [`DATA_BITS-1:0]         s1_pe1_result, s1_pe2_result;
wire                          s1_pe1_done, s1_pe2_done;
wire                          s1_pe1_ctrl, s1_pe2_ctrl; // ctrl = 1 ==> sum, ctrl = 0 ==> reset
wire [`DATA_BITS-1:0]         s1_result_1, s1_result_2;
wire [`OUTPUT_COL_BITS-1:0]   s1_col_idx_1, s1_col_idx_2;
wire [`OUTPUT_ROW_BITS-1:0]   s1_row_idx_1, s1_row_idx_2;
wire                          s1_valid, s1_w_switch;

wire [`DATA_BITS-1:0]         s2_data_1, s2_data_2, s2_psum1, s2_psum2;
wire [`DATA_BITS-1:0]         s2_pe1_result, s2_pe2_result;
wire [`DATA_BITS-1:0]         s2_rd_data;
wire                          s2_adj, s2_done;

Scheduler1 Scheduler_1(
    .clk(clk),
    .rst(rst),
    .i_rdy(i_s1_rdy), // weight data must also be ready
    .i_data(s1_data),
    .i_row_ptr(s1_row_ptr),
    .i_col_idx(s1_col_idx),
    .i_done(i_cmd),   // last word of the feature matrix
    .i_switch(s1_switch),
    .i_w_data(s1_w_data), // Read first column ,done all rows, switch to second column
    .i_w_col_idx(s1_w_col_idx), //
    .i_pe1_result(s1_pe1_result),
    .i_pe2_result(s1_pe2_result),
    .i_pe1_done(s1_pe1_done),
    .i_pe2_done(s1_pe2_done),
    .o_pe1_input(s1_pe1_input),
    .o_pe2_input(s1_pe2_input),
    .o_pe1_weight(s1_pe1_weight),
    .o_pe2_weight(s1_pe2_weight),
    .o_pe1_ctrl(s1_pe1_ctrl), // ctrl = 1 ==> sum, ctrl = 0 ==> reset
    .o_pe2_ctrl(s1_pe2_ctrl),
    .o_result_1(s1_result_1),
    .o_result_2(s1_result_2),
    .o_col_idx_1(s1_col_idx_1),
    .o_col_idx_2(s1_col_idx_2),
    .o_row_idx_1(s1_row_idx_1),
    .o_row_idx_2(s1_row_idx_2),
    .o_valid(s1_valid),
    .o_w_switch(s1_w_switch)
);

// Scheduler1 holds o_valid for two cycles per row. The second one carries zeros, which
// Scheduler2 does not store.
Scheduler2 Scheduler_2(
    .clk(clk),
    .rst(rst),
    .i_clear(state_r == IDLE),
    .i_valid(s1_valid),
    .i_last(state_r == WAIT && wait_cnt_r == S1_LATENCY),
    .i_data_1(s1_result_1),
    .i_data_2(s1_result_2),
    .i_row_idx(s1_row_idx_1),
    .o_data_1(s2_data_1),
    .o_data_2(s2_data_2),
    .o_adj(s2_adj),
    .o_pe1_psum(s2_psum1),
    .o_pe2_psum(s2_psum2),
    .i_col_data_1(s2_pe1_result),
    .i_col_data_2(s2_pe2_result),
    .i_rd_row(o_row_r),
    .i_rd_col(o_col_r),
    .o_rd_data(s2_rd_data),
    .o_done(s2_done)
);

PE  PE_1(
    .clk(clk),
    .rst(rst),
    .InnerAccum_ctr(s1_pe1_ctrl),    
    .i_wgt(s1_pe1_weight),
    .i_ipt(s1_pe1_input),
    .i_psum(16'd0),
    .o_result(s1_pe1_result),
    .o_finish(s1_pe1_done)
);

PE  PE_2(
    .clk(clk),
    .rst(rst),
    .InnerAccum_ctr(s1_pe2_ctrl),    
    .i_wgt(s1_pe2_weight),
    .i_ipt(s1_pe2_input),
    .i_psum(16'd0),
    .o_result(s1_pe2_result),
    .o_finish(s1_pe2_done)
);

PE2  PE_3(
    .i_wgt(s2_data_1),
    .i_ipt(s2_adj),
    .i_psum(s2_psum1),
    .o_result(s2_pe1_result)
);

PE2  PE_4(
    .i_wgt(s2_data_2),
    .i_ipt(s2_adj),
    .i_psum(s2_psum2),
    .o_result(s2_pe2_result)
);

assign o_p0 = o_buf_r[0];
assign o_p1 = o_buf_r[1];
assign o_p2 = o_buf_r[2];
assign o_p3 = o_buf_r[3];
assign o_p4 = o_buf_r[4];
assign o_p5 = o_buf_r[5];
assign o_p6 = o_buf_r[6];
assign o_p7 = o_buf_r[7];
assign o_p8 = o_buf_r[8];
assign o_p9 = o_buf_r[9];
assign o_p10 = o_buf_r[10];
assign o_p11 = o_buf_r[11];
assign o_p12 = o_buf_r[12];
assign o_p13 = o_buf_r[13];
assign o_p14 = o_buf_r[14];
assign o_p15 = o_buf_r[15];
assign o_rdy = o_rdy_r;
assign o_result = o_result_r;


always @(*) begin
    state_w     = state_r;
    w_cnt_w     = w_cnt_r;
    i_word_w    = i_word_r;
    wait_cnt_w  = wait_cnt_r;
    o_row_w     = o_row_r;
    o_col_w     = o_col_r;
    o_buf_w     = o_buf_r;
    o_rdy_w     = o_rdy_r;
    o_result_w  = o_result_r;
    w_col_idx_w = w_col_idx_r;
    s1_row_ptr  = s1_row_ptr_buffer;
    s1_col_idx  = s1_col_idx_buffer;
    case (state_r)
        IDLE: begin
            o_result_w = 1'b1;
            w_cnt_w    = 0;
            i_word_w   = 0;
            wait_cnt_w = 0;
            if (i_req) state_w = READ_WEIGHT_ADDR;
        end
        READ_WEIGHT_ADDR: begin
            o_result_w  = 1'b0;
            w_col_idx_w = i_word[`WEIGHT_COL_BITS-1:0];
            state_w     = READ_WEIGHT_DATA;
        end
        READ_WEIGHT_DATA: begin
            // The first word is still the column index, so the first column takes 33 cycles.
            if (w_col_idx_r[0] == 1'b0 && w_cnt_r == `WEIGHT_ROW_SIZE) begin
                w_cnt_w     = 0;
                w_col_idx_w = w_col_idx_r + 1;
            end
            else if (w_col_idx_r[0] == 1'b1 && w_cnt_r == `WEIGHT_ROW_SIZE-1) begin
                w_cnt_w = 0;
                state_w = READ_INPUT;
            end
            else w_cnt_w = w_cnt_r + 1;
        end
        READ_INPUT: begin
            i_word_w = !i_word_r;
            if (!i_word_r) begin
                s1_row_ptr = i_word[8 +: `INPUT_ROW_BITS];
                s1_col_idx = i_word[0 +: `INPUT_COL_BITS];
            end
            if (i_cmd) begin
                state_w    = WAIT;
                o_result_w = 1'b1;
            end
        end
        WAIT: begin
            wait_cnt_w = wait_cnt_r + 1;
            if (wait_cnt_r == S1_LATENCY) state_w = S2_COMPUTE;
        end
        S2_COMPUTE: begin
            o_row_w = 0;
            o_col_w = 0;
            if (s2_done) state_w = OUTPUT_COL;
        end
        OUTPUT_COL: begin
            o_buf_w    = {5'b0, s1_col_idx_2, 5'b0, s1_col_idx_1};
            o_rdy_w    = 1'b1;
            o_result_w = 1'b0;
            state_w    = OUTPUT_DATA;
        end
        OUTPUT_DATA: begin
            if (o_col_r && o_row_r == `INPUT_ROW_SIZE) begin
                o_buf_w    = 0;
                o_rdy_w    = 1'b0;
                o_result_w = 1'b1;
                state_w    = IDLE;
            end
            else begin
                o_buf_w = s2_rd_data;
                if (!o_col_r && o_row_r == `INPUT_ROW_SIZE-1) begin
                    o_row_w = 0;
                    o_col_w = 1'b1;
                end
                else o_row_w = o_row_r + 1;
            end
        end
    endcase
end

always @(posedge clk or negedge rst) begin
    if (!rst) begin
        state_r           <= IDLE;
        w_cnt_r           <= 0;
        i_word_r          <= 0;
        wait_cnt_r        <= 0;
        o_row_r           <= 0;
        o_col_r           <= 0;
        o_buf_r           <= 0;
        o_rdy_r           <= 0;
        o_result_r        <= 0;
        w_col_idx_r       <= 0;
        s1_row_ptr_buffer <= 0;
        s1_col_idx_buffer <= 0;
    end
    else begin
        state_r           <= state_w;
        w_cnt_r           <= w_cnt_w;
        i_word_r          <= i_word_w;
        wait_cnt_r        <= wait_cnt_w;
        o_row_r           <= o_row_w;
        o_col_r           <= o_col_w;
        o_buf_r           <= o_buf_w;
        o_rdy_r           <= o_rdy_w;
        o_result_r        <= o_result_w;
        w_col_idx_r       <= w_col_idx_w;
        s1_row_ptr_buffer <= s1_row_ptr;
        s1_col_idx_buffer <= s1_col_idx;
    end
end

endmodule
