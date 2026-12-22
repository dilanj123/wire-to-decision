// WIRE-032 milestone 1b: 4-entry beat ingress FIFO (design spec S0).
// Entry {data[63:0], keep[7:0], last}. Registered head output; push_ready
// is a function of registered occupancy (plus same-cycle pop credit into
// the head register), never of downstream event/book ready directly.
module wire_w1_ingress_fifo #(
    parameter integer DEPTH = 4
) (
    input  logic        clk,
    input  logic        rst,        // flush (rst | rearm from top)
    input  logic [63:0] in_data,
    input  logic [7:0]  in_keep,
    input  logic        in_last,
    input  logic        in_valid,
    output logic        in_ready,
    output logic [63:0] out_data,
    output logic [7:0]  out_keep,
    output logic        out_last,
    output logic        out_valid,
    input  logic        out_ready
);
    logic [72:0] mem_q [0:DEPTH-1];
    logic [1:0] wr_ptr_q, rd_ptr_q;
    logic [2:0] mem_count_q;
    logic       head_valid_q;
    logic [72:0] head_q;

    wire [2:0] total = mem_count_q + {2'd0, head_valid_q};
    wire pop_fire  = head_valid_q && out_ready;
    wire push_fire = in_valid && in_ready;
    wire [72:0] push_word = {in_data, in_keep, in_last};

    assign out_valid = head_valid_q;
    assign out_data  = head_q[72:9];
    assign out_keep  = head_q[8:1];
    assign out_last  = head_q[0];
    assign in_ready  = (total < DEPTH[2:0]) || pop_fire;

    always_ff @(posedge clk) begin
        if (rst) begin
            wr_ptr_q <= '0;
            rd_ptr_q <= '0;
            mem_count_q <= '0;
            head_valid_q <= 1'b0;
            head_q <= '0;
        end else begin
            if (pop_fire) begin
                if (mem_count_q != 0) begin
                    head_q <= mem_q[rd_ptr_q];
                    head_valid_q <= 1'b1;
                    rd_ptr_q <= rd_ptr_q + 2'd1;
                    mem_count_q <= mem_count_q - 3'd1 + {2'd0, push_fire};
                end else if (push_fire) begin
                    head_q <= push_word;
                    head_valid_q <= 1'b1;
                end else begin
                    head_valid_q <= 1'b0;
                end
            end else if (push_fire) begin
                if (!head_valid_q) begin
                    head_q <= push_word;
                    head_valid_q <= 1'b1;
                end else begin
                    mem_count_q <= mem_count_q + 3'd1;
                end
            end
            if (push_fire && head_valid_q &&
                !(pop_fire && mem_count_q == 0)) begin
                mem_q[wr_ptr_q] <= push_word;
                wr_ptr_q <= wr_ptr_q + 2'd1;
            end
        end
    end
endmodule
