// WIRE-032 milestone 1b: normalised event FIFO (design spec section 6.6).
// Depth 8, entry 342 bits: {is_fatal_token, recovery_stage[3:0],
// event_word[336:0]}. Registered head output: pop_valid/pop_data are
// registers, stable while pop_valid && !pop_ready, never combinationally
// derived from pop_ready. Overflow is backpressure (push_ready low),
// never a drop. Synchronous flush on rst/rearm (epoch change).
module wire_w1_event_fifo #(
    parameter integer DEPTH = 8,
    parameter integer WIDTH = 342
) (
    input  logic             clk,
    input  logic             rst,        // flush (rst | rearm from top)
    input  logic             push_valid,
    output logic             push_ready,
    input  logic [WIDTH-1:0] push_data,
    output logic             pop_valid,
    input  logic             pop_ready,
    output logic [WIDTH-1:0] pop_data,
    output logic [3:0]       occupancy,
    output logic [3:0]       high_water
);
    // DEPTH is frozen at 8 for milestone 1b; pointers are 3-bit.
    logic [WIDTH-1:0] mem_q [0:DEPTH-1];
    logic [2:0] wr_ptr_q, rd_ptr_q;
    logic [3:0] mem_count_q;            // entries in mem (excl. head reg)
    logic       head_valid_q;
    logic [WIDTH-1:0] head_q;
    logic [3:0] high_water_q;

    wire [3:0] total = mem_count_q + {3'd0, head_valid_q};
    wire pop_fire  = head_valid_q && pop_ready;
    wire push_fire = push_valid && push_ready;

    assign pop_valid  = head_valid_q;
    assign pop_data   = head_q;
    assign occupancy  = total;
    assign high_water = high_water_q;
    // No same-cycle pop credit is needed for correctness here because the
    // head register is part of the counted capacity; credit is still safe:
    // a popping head frees its slot for a bypass push in the same cycle.
    assign push_ready = (total < DEPTH[3:0]) || pop_fire;

    // Total after this cycle's transfers, for the high-water mark.
    wire [3:0] total_next = total + {3'd0, push_fire} - {3'd0, pop_fire};

    always_ff @(posedge clk) begin
        if (rst) begin
            wr_ptr_q <= '0;
            rd_ptr_q <= '0;
            mem_count_q <= '0;
            head_valid_q <= 1'b0;
            head_q <= '0;
            high_water_q <= '0;
        end else begin
            if (total_next > high_water_q) high_water_q <= total_next;

            if (pop_fire) begin
                if (mem_count_q != 0) begin
                    head_q <= mem_q[rd_ptr_q];
                    head_valid_q <= 1'b1;
                    rd_ptr_q <= rd_ptr_q + 3'd1;
                    mem_count_q <= mem_count_q - 4'd1 + {3'd0, push_fire};
                end else if (push_fire) begin
                    head_q <= push_data;   // bypass into freed head
                    head_valid_q <= 1'b1;
                end else begin
                    head_valid_q <= 1'b0;
                end
            end else if (push_fire) begin
                if (!head_valid_q) begin
                    head_q <= push_data;   // first-word fall-through to head reg
                    head_valid_q <= 1'b1;
                end else begin
                    mem_count_q <= mem_count_q + 4'd1;
                end
            end

            // Memory write whenever a push does not bypass to the head.
            if (push_fire && head_valid_q &&
                !(pop_fire && mem_count_q == 0)) begin
                mem_q[wr_ptr_q] <= push_data;
                wr_ptr_q <= wr_ptr_q + 3'd1;
            end
        end
    end
endmodule
