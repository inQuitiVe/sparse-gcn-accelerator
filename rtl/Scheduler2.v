// Second stage, aggregation: A * XW for two output columns.
//
// The rows of XW arrive from Scheduler1 and wait in a buffer. For each buffered row k,
// the scheduler walks through the 100 output rows, one per cycle, and adds the row to
// output row b when adj[b][k] is 1. PE_3 and PE_4 do the additions, one per column.
// Rows whose two values are zero change nothing and are not stored.
`define INPUT_DATA_BITS 16
`define INPUT_DATA_SIZE 100
`define OUTPUT_ROW_BITS 7 // 2^7=128>100

module Scheduler2 (
    input                           clk,
    input                           rst,
    input                           i_clear,      // start a new pair of columns
    input                           i_valid,      // one row of XW, for one cycle
    input                           i_last,       // no more rows will come
    input  [`INPUT_DATA_BITS-1:0]   i_data_1,     // from PE_1
    input  [`INPUT_DATA_BITS-1:0]   i_data_2,     // from PE_2
    input  [`OUTPUT_ROW_BITS-1:0]   i_row_idx,
    output [`INPUT_DATA_BITS-1:0]   o_data_1,     // to PE_3
    output [`INPUT_DATA_BITS-1:0]   o_data_2,     // to PE_4
    output                          o_adj,        // to PE_3 and PE_4
    output [`INPUT_DATA_BITS-1:0]   o_pe1_psum,
    output [`INPUT_DATA_BITS-1:0]   o_pe2_psum,
    input  [`INPUT_DATA_BITS-1:0]   i_col_data_1, // from PE_3
    input  [`INPUT_DATA_BITS-1:0]   i_col_data_2, // from PE_4
    input  [`OUTPUT_ROW_BITS-1:0]   i_rd_row,     // output buffer read port
    input                           i_rd_col,
    output [`INPUT_DATA_BITS-1:0]   o_rd_data,
    output                          o_done
);

    // Row i holds the neighbors of node i. The matrix is symmetric.
    wire [`INPUT_DATA_SIZE-1:0] adj [0:`INPUT_DATA_SIZE-1];
`include "adjacency.vh"

    reg [`INPUT_DATA_BITS-1:0]  s1_data_buffer_1 [0:`INPUT_DATA_SIZE-1];
    reg [`INPUT_DATA_BITS-1:0]  s1_data_buffer_2 [0:`INPUT_DATA_SIZE-1];
    reg [`OUTPUT_ROW_BITS-1:0]  s1_row_buffer    [0:`INPUT_DATA_SIZE-1];
    reg [`INPUT_DATA_BITS-1:0]  out_buffer_1     [0:`INPUT_DATA_SIZE-1];
    reg [`INPUT_DATA_BITS-1:0]  out_buffer_2     [0:`INPUT_DATA_SIZE-1];

    reg [`OUTPUT_ROW_BITS-1:0]  input_cnt;  // rows stored
    reg [`OUTPUT_ROW_BITS-1:0]  row_cnt;    // rows finished
    reg [`OUTPUT_ROW_BITS-1:0]  buf_cnt;    // output row of this cycle
    reg                         last;
    integer                     i;

    wire busy  = (row_cnt != input_cnt);
    wire store = i_valid && (i_data_1[14:0] != 0 || i_data_2[14:0] != 0);

    assign o_data_1   = s1_data_buffer_1[row_cnt];
    assign o_data_2   = s1_data_buffer_2[row_cnt];
    assign o_adj      = busy && adj[buf_cnt][s1_row_buffer[row_cnt]];
    assign o_pe1_psum = out_buffer_1[buf_cnt];
    assign o_pe2_psum = out_buffer_2[buf_cnt];
    assign o_rd_data  = i_rd_col ? out_buffer_2[i_rd_row] : out_buffer_1[i_rd_row];
    assign o_done     = last && !busy;

    always @(posedge clk) begin
        if (store) begin
            s1_data_buffer_1[input_cnt] <= i_data_1;
            s1_data_buffer_2[input_cnt] <= i_data_2;
            s1_row_buffer[input_cnt]    <= i_row_idx;
        end
    end

    always @(posedge clk or negedge rst) begin
        if (!rst) begin
            input_cnt <= 0;
            row_cnt   <= 0;
            buf_cnt   <= 0;
            last      <= 0;
            for (i = 0; i < `INPUT_DATA_SIZE; i = i + 1) begin
                out_buffer_1[i] <= 0;
                out_buffer_2[i] <= 0;
            end
        end
        else if (i_clear) begin
            input_cnt <= 0;
            row_cnt   <= 0;
            buf_cnt   <= 0;
            last      <= 0;
            for (i = 0; i < `INPUT_DATA_SIZE; i = i + 1) begin
                out_buffer_1[i] <= 0;
                out_buffer_2[i] <= 0;
            end
        end
        else begin
            if (store)  input_cnt <= input_cnt + 1;
            if (i_last) last <= 1;
            if (busy) begin
                out_buffer_1[buf_cnt] <= i_col_data_1;
                out_buffer_2[buf_cnt] <= i_col_data_2;
                if (buf_cnt == `INPUT_DATA_SIZE - 1) begin
                    buf_cnt <= 0;
                    row_cnt <= row_cnt + 1;
                end
                else buf_cnt <= buf_cnt + 1;
            end
        end
    end

endmodule
