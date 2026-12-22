// WIRE-031 milestone 1a: 64-bit wide ITCH decoder.
// Accepts one Mold-framed ITCH message as 64-bit beats (lane 0 = first byte,
// legal keep = contiguous low mask 01/03/07/0f/1f/3f/7f/ff) into a 44-byte
// reservoir, then registered validation emits the same normalized event
// interface/semantics as rtl/arch_a/wire_itch_decoder.sv.
// Event register backpressures the parser (event FIFO is a later milestone).
module wire_wide_itch_decoder (
    input  logic        clk,
    input  logic        rst,
    input  logic        rearm,
    input  logic [15:0] cfg_tracked_stock_locate,
    input  logic        cfg_symbol_check_enable,
    input  logic [63:0] cfg_expected_stock_symbol,

    input  logic        message_valid,
    output logic        message_ready,
    input  logic [63:0] message_sequence,
    input  logic [15:0] message_length,
    input  logic        message_empty,
    input  logic [63:0] in_data,
    input  logic [7:0]  in_keep,
    input  logic        in_valid,
    output logic        in_ready,
    input  logic        in_last,

    output logic        event_valid,
    input  logic        event_ready,
    output logic [2:0]  event_kind,
    output logic [7:0]  source_type,
    output logic [63:0] mold_sequence,
    output logic [47:0] itch_timestamp,
    output logic [15:0] stock_locate,
    output logic [63:0] old_order_reference,
    output logic [63:0] new_order_reference,
    output logic [31:0] quantity,
    output logic [31:0] price,
    output logic        side,
    output logic        old_reference_valid,
    output logic        new_reference_valid,
    output logic        quantity_valid,
    output logic        price_valid,
    output logic        side_valid,

    output logic        reject_valid,
    input  logic        reject_ready,
    output logic        reject_fatal,
    output logic [2:0]  reject_code,
    output logic        decoder_valid,
    output logic        recovery_required
);
    localparam logic [2:0] ERR_EMPTY = 3'd0;
    localparam logic [2:0] ERR_UNSUPPORTED = 3'd1;
    localparam logic [2:0] ERR_LENGTH = 3'd2;
    localparam logic [2:0] ERR_SIDE = 3'd3;
    localparam logic [2:0] ERR_SYMBOL = 3'd4;
    localparam logic [2:0] ERR_BOUNDARY = 3'd5;
    localparam logic [2:0] ADD = 3'd0, EXECUTE = 3'd1,
                           EXECUTE_WITH_PRICE = 3'd2, CANCEL = 3'd3,
                           DELETE = 3'd4, REPLACE = 3'd5;

    typedef enum logic [2:0] {S_IDLE, S_COLLECT, S_VALIDATE, S_EVENT,
                              S_DRAIN_CURRENT, S_DRAIN_MESSAGES} state_t;
    state_t state_q;
    logic [7:0]  bytes_q [0:43];
    logic [6:0]  count_q;              // bytes collected (0..44+)
    logic [15:0] declared_length_q;
    logic [63:0] message_sequence_q;
    logic [15:0] tracked_locate_q;
    logic        symbol_enable_q;
    logic [63:0] expected_symbol_q;
    logic [2:0]  reject_code_q;
    logic        reject_pending_q;

    logic [2:0]  event_kind_q;
    logic [7:0]  source_type_q;
    logic [63:0] mold_sequence_q;
    logic [47:0] timestamp_q;
    logic [15:0] stock_locate_q;
    logic [63:0] old_ref_q, new_ref_q;
    logic [31:0] quantity_q, price_q;
    logic        side_q;
    logic old_valid_q, new_valid_q, quantity_valid_q, price_valid_q, side_valid_q;

    function automatic logic [3:0] keep_count(input logic [7:0] keep);
        case (keep)
            8'h01: keep_count = 4'd1; 8'h03: keep_count = 4'd2;
            8'h07: keep_count = 4'd3; 8'h0f: keep_count = 4'd4;
            8'h1f: keep_count = 4'd5; 8'h3f: keep_count = 4'd6;
            8'h7f: keep_count = 4'd7; 8'hff: keep_count = 4'd8;
            default: keep_count = 4'd0;   // illegal mask
        endcase
    endfunction

    function automatic logic [15:0] required_length(input logic [7:0] t);
        case (t)
            "A": required_length = 16'd36; "F": required_length = 16'd40;
            "E": required_length = 16'd31; "C": required_length = 16'd36;
            "X": required_length = 16'd23; "D": required_length = 16'd19;
            "U": required_length = 16'd35; "P": required_length = 16'd44;
            default: required_length = 16'd0;
        endcase
    endfunction

    function automatic logic [15:0] u16(input integer o);
        u16 = {bytes_q[o], bytes_q[o+1]};
    endfunction
    function automatic logic [31:0] u32(input integer o);
        u32 = {bytes_q[o], bytes_q[o+1], bytes_q[o+2], bytes_q[o+3]};
    endfunction
    function automatic logic [63:0] u64(input integer o);
        u64 = {bytes_q[o], bytes_q[o+1], bytes_q[o+2], bytes_q[o+3],
               bytes_q[o+4], bytes_q[o+5], bytes_q[o+6], bytes_q[o+7]};
    endfunction
    function automatic logic [47:0] u48(input integer o);
        u48 = {bytes_q[o], bytes_q[o+1], bytes_q[o+2],
               bytes_q[o+3], bytes_q[o+4], bytes_q[o+5]};
    endfunction

    wire message_fire = message_valid && message_ready;
    wire beat_fire    = in_valid && in_ready;
    wire event_fire   = event_valid && event_ready;
    wire [3:0] beat_bytes = keep_count(in_keep);
    wire [6:0] count_next = count_q + {3'd0, beat_bytes};
    // first byte of message is lane 0 of first beat
    wire [7:0] first_type = (count_q == 0) ? in_data[7:0] : bytes_q[0];
    wire type_known = required_length(first_type) != 0;
    wire length_ok  = type_known && (declared_length_q == required_length(first_type));

    assign message_ready = (state_q == S_IDLE) || (state_q == S_DRAIN_MESSAGES);
    assign in_ready = (state_q == S_COLLECT) || (state_q == S_DRAIN_CURRENT) ||
                      (state_q == S_DRAIN_MESSAGES);
    assign event_valid = (state_q == S_EVENT);
    assign event_kind = event_kind_q;
    assign source_type = source_type_q;
    assign mold_sequence = mold_sequence_q;
    assign itch_timestamp = timestamp_q;
    assign stock_locate = stock_locate_q;
    assign old_order_reference = old_ref_q;
    assign new_order_reference = new_ref_q;
    assign quantity = quantity_q;
    assign price = price_q;
    assign side = side_q;
    assign old_reference_valid = old_valid_q;
    assign new_reference_valid = new_valid_q;
    assign quantity_valid = quantity_valid_q;
    assign price_valid = price_valid_q;
    assign side_valid = side_valid_q;
    assign reject_valid = reject_pending_q;
    assign reject_fatal = 1'b1;
    assign reject_code = reject_code_q;
    assign decoder_valid = !recovery_required;

    task automatic raise_reject(input logic [2:0] code);
        if (!recovery_required) begin
            recovery_required <= 1'b1;
            reject_code_q <= code;
            reject_pending_q <= 1'b1;
        end
    endtask

    integer i;
    always_ff @(posedge clk) begin
        if (rst || rearm) begin
            state_q <= S_IDLE;
            count_q <= '0;
            declared_length_q <= '0;
            message_sequence_q <= '0;
            tracked_locate_q <= cfg_tracked_stock_locate;
            symbol_enable_q <= cfg_symbol_check_enable;
            expected_symbol_q <= cfg_expected_stock_symbol;
            reject_code_q <= ERR_EMPTY;
            reject_pending_q <= 1'b0;
            recovery_required <= 1'b0;
            event_kind_q <= '0; source_type_q <= '0; mold_sequence_q <= '0;
            timestamp_q <= '0; stock_locate_q <= '0; old_ref_q <= '0; new_ref_q <= '0;
            quantity_q <= '0; price_q <= '0; side_q <= 1'b0;
            old_valid_q <= 1'b0; new_valid_q <= 1'b0; quantity_valid_q <= 1'b0;
            price_valid_q <= 1'b0; side_valid_q <= 1'b0;
        end else begin
            if (reject_pending_q && reject_ready) reject_pending_q <= 1'b0;
            case (state_q)
                S_IDLE: if (message_fire) begin
                    message_sequence_q <= message_sequence;
                    declared_length_q <= message_length;
                    count_q <= '0;
                    if (message_empty || message_length == 0) begin
                        raise_reject(ERR_EMPTY);
                        state_q <= S_DRAIN_MESSAGES;
                    end else state_q <= S_COLLECT;
                end
                S_COLLECT: if (beat_fire) begin
                    for (i = 0; i < 8; i = i + 1)
                        if (in_keep[i] && (count_q + i[6:0]) < 7'd44)
                            bytes_q[count_q[5:0] + i[5:0]] <= in_data[i*8 +: 8];
                    count_q <= count_next;
                    if (beat_bytes == 0) begin
                        raise_reject(ERR_BOUNDARY);
                        state_q <= in_last ? S_DRAIN_MESSAGES : S_DRAIN_CURRENT;
                    end else if (count_q == 0 && !type_known) begin
                        raise_reject(ERR_UNSUPPORTED);
                        state_q <= in_last ? S_DRAIN_MESSAGES : S_DRAIN_CURRENT;
                    end else if (count_q == 0 && !length_ok) begin
                        raise_reject(ERR_LENGTH);
                        state_q <= in_last ? S_DRAIN_MESSAGES : S_DRAIN_CURRENT;
                    end else if (in_last) begin
                        if ({9'd0, count_next} != declared_length_q) begin
                            raise_reject(ERR_BOUNDARY);
                            state_q <= S_DRAIN_MESSAGES;
                        end else state_q <= S_VALIDATE;
                    end else if ({9'd0, count_next} > declared_length_q) begin
                        raise_reject(ERR_BOUNDARY);
                        state_q <= S_DRAIN_CURRENT;
                    end
                end
                S_VALIDATE: begin
                    source_type_q <= bytes_q[0];
                    mold_sequence_q <= message_sequence_q;
                    timestamp_q <= u48(5);
                    stock_locate_q <= u16(1);
                    old_ref_q <= '0; new_ref_q <= '0; quantity_q <= '0; price_q <= '0;
                    side_q <= 1'b0;
                    old_valid_q <= 1'b0; new_valid_q <= 1'b0;
                    quantity_valid_q <= 1'b0; price_valid_q <= 1'b0; side_valid_q <= 1'b0;
                    if (bytes_q[0] == "P") state_q <= S_IDLE;
                    else if (u16(1) != tracked_locate_q) state_q <= S_IDLE;
                    else if (bytes_q[0] == "A" || bytes_q[0] == "F") begin
                        if (symbol_enable_q &&
                            {bytes_q[24],bytes_q[25],bytes_q[26],bytes_q[27],
                             bytes_q[28],bytes_q[29],bytes_q[30],bytes_q[31]} != expected_symbol_q) begin
                            raise_reject(ERR_SYMBOL);
                            state_q <= S_DRAIN_MESSAGES;
                        end else if (bytes_q[19] != "B" && bytes_q[19] != "S") begin
                            raise_reject(ERR_SIDE);
                            state_q <= S_DRAIN_MESSAGES;
                        end else begin
                            event_kind_q <= ADD; new_ref_q <= u64(11);
                            quantity_q <= u32(20); price_q <= u32(32);
                            side_q <= (bytes_q[19] == "S");
                            new_valid_q <= 1'b1; quantity_valid_q <= 1'b1;
                            price_valid_q <= 1'b1; side_valid_q <= 1'b1;
                            state_q <= S_EVENT;
                        end
                    end else begin
                        case (bytes_q[0])
                            "E": begin event_kind_q <= EXECUTE; old_ref_q <= u64(11); quantity_q <= u32(19); old_valid_q <= 1'b1; quantity_valid_q <= 1'b1; state_q <= S_EVENT; end
                            "C": begin event_kind_q <= EXECUTE_WITH_PRICE; old_ref_q <= u64(11); quantity_q <= u32(19); old_valid_q <= 1'b1; quantity_valid_q <= 1'b1; state_q <= S_EVENT; end
                            "X": begin event_kind_q <= CANCEL; old_ref_q <= u64(11); quantity_q <= u32(19); old_valid_q <= 1'b1; quantity_valid_q <= 1'b1; state_q <= S_EVENT; end
                            "D": begin event_kind_q <= DELETE; old_ref_q <= u64(11); old_valid_q <= 1'b1; state_q <= S_EVENT; end
                            "U": begin event_kind_q <= REPLACE; old_ref_q <= u64(11); new_ref_q <= u64(19); quantity_q <= u32(27); price_q <= u32(31); old_valid_q <= 1'b1; new_valid_q <= 1'b1; quantity_valid_q <= 1'b1; price_valid_q <= 1'b1; state_q <= S_EVENT; end
                            default: state_q <= S_IDLE;
                        endcase
                    end
                end
                S_EVENT: if (event_fire) state_q <= S_IDLE;
                S_DRAIN_CURRENT: if (beat_fire && in_last) state_q <= S_DRAIN_MESSAGES;
                S_DRAIN_MESSAGES: begin
                    if (message_fire && !message_empty && message_length != 0)
                        state_q <= S_DRAIN_CURRENT;
                end
                default: state_q <= S_IDLE;
            endcase
        end
    end
endmodule
