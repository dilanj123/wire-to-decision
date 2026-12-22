// WIRE-032 milestone 1b: wide Ethernet/IPv4/UDP/MoldUDP64 outer-header
// parser + normalised event FIFO, feeding the milestone-1a wide ITCH
// decoder (wire_wide_itch_decoder). Drop-in replacement for
// wire_arch_a_parser_top (same ports) plus quarantine/FIFO diagnostics.
//
// Architecture (w1-parser-design.md sections 6-7, adapted to feed the
// existing decoder serially): 4-beat ingress FIFO -> beat-register
// reservoir (variable lane consumption, so Mold blocks may start at any
// lane offset and length fields may split across beats) -> fixed-offset
// outer classification of the 62-byte fixed profile header (registered
// verdict in S_EVAL) -> per-message assembly into a 44-byte buffer
// (bytes beyond 44 of an over-long block are counted, not stored; the
// decoder rejects on type/length from the first beat and drains) ->
// replay to the wide decoder as aligned beats -> normalised events into
// the 8-entry event FIFO. Fatal errors enqueue an in-order fatal token
// behind any prefix events already in the FIFO; recovery_required
// asserts only when the token reaches the FIFO head, so a complete
// valid prefix message is always delivered before recovery (spec 7.3).
// parser_quarantine asserts at fatal detection: the open frame is
// drained, no next frame is accepted until rearm. Sequence advances by
// message count on structural packet success even if an ITCH semantic
// fatal quarantined the packet; structural failure does not advance.
// Non-fatal outer filters drop the frame and mutate nothing; an
// IP-destination/protocol/UDP filter upgrades to fatal IPv4-length if
// the declared datagram turns out longer than the physical frame
// (Python-oracle precedence, spec 7.4). Illegal keep is fatal Eth/3.
// All parser config is latched on rst/rearm. No timing/line-rate claim:
// classification checksum fold and assembly byte-enable decode are
// named critical-path candidates for a later milestone.
module wire_w1_parser_top (
    input  logic        clk,
    input  logic        rst,
    input  logic        rearm,

    input  logic [31:0] cfg_destination_ipv4,
    input  logic [15:0] cfg_destination_udp_port,
    input  logic [79:0] cfg_active_session,
    input  logic [63:0] cfg_expected_sequence,
    input  logic [15:0] cfg_tracked_stock_locate,
    input  logic        cfg_symbol_check_enable,
    input  logic [63:0] cfg_expected_stock_symbol,

    input  logic [63:0] rx_data,
    input  logic [7:0]  rx_keep,
    input  logic        rx_valid,
    output logic        rx_ready,
    input  logic        rx_last,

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

    output logic        parser_valid,
    output logic        recovery_required,
    output logic [3:0]  recovery_stage,
    output logic [63:0] current_expected_sequence,
    output logic        parser_quarantine,
    output logic [3:0]  event_fifo_occupancy,
    output logic [3:0]  event_fifo_high_water,

    output logic        eth_reject_observed,
    output logic        eth_reject_fatal,
    output logic [1:0]  eth_reject_code,
    output logic        ipv4_reject_observed,
    output logic        ipv4_reject_fatal,
    output logic [3:0]  ipv4_reject_code,
    output logic        udp_reject_observed,
    output logic        udp_reject_fatal,
    output logic [2:0]  udp_reject_code,
    output logic        mold_reject_observed,
    output logic [2:0]  mold_reject_code,
    output logic        framer_reject_observed,
    output logic [1:0]  framer_reject_code,
    output logic        itch_reject_observed,
    output logic [2:0]  itch_reject_code
);
    localparam logic [3:0] REC_NONE = 4'd0, REC_ETH = 4'd1,
        REC_IPV4 = 4'd2, REC_UDP = 4'd3, REC_MOLD = 4'd4,
        REC_FRAMER = 4'd5, REC_ITCH = 4'd6;

    typedef enum logic [3:0] {
        S_HDR, S_EVAL, S_BLOCK_LEN, S_MSG, S_REPLAY_META, S_REPLAY,
        S_WAIT_DEC, S_DRAIN, S_DISCARD
    } state_t;
    state_t state_q;

    // Latched config / epoch state
    logic [31:0] dest_ipv4_q;
    logic [15:0] dest_port_q;
    logic [79:0] session_q;
    logic [63:0] expected_seq_q;
    logic        quarantine_q;
    logic        recovery_q;
    logic [3:0]  recovery_stage_q;
    logic        fatal_pending_q;   // fatal detected, token not yet enqueued
    logic        token_pending_q;   // fatal token ready to enqueue
    logic        frame_open_rx_q;   // producer-side frame open

    // Beat reservoir
    logic        beat_valid_q;
    logic [63:0] beat_data_q;
    logic [7:0]  beat_keep_q;
    logic        beat_last_q;
    logic [3:0]  beat_pos_q;
    logic        frame_end_seen_q;
    logic [31:0] frame_bytes_q;

    // Header capture / packet context
    logic [7:0]  hdr_q [0:61];
    logic [6:0]  hdr_count_q;
    logic [15:0] ip_total_q;
    logic        pending_upgrade_q;
    logic [15:0] body_remaining_q;
    logic [15:0] msgs_remaining_q;
    logic [15:0] packet_count_q;
    logic [63:0] packet_seq_q;
    logic [15:0] msg_index_q;
    logic [1:0]  len_count_q;
    logic [7:0]  len_hi_q;
    logic [15:0] msg_len_q;
    logic [15:0] msg_remaining_q;
    logic [15:0] msg_offset_q;
    logic [7:0]  buf_q [0:43];
    logic [15:0] replay_offset_q;

    // Reject diagnostic pulses/codes
    logic eth_pulse_q, ipv4_pulse_q, udp_pulse_q;
    logic mold_pulse_q, framer_pulse_q, itch_pulse_q;
    logic eth_fatal_q, ipv4_fatal_q, udp_fatal_q;
    logic [1:0] eth_code_q;
    logic [3:0] ipv4_code_q;
    logic [2:0] udp_code_q, mold_code_q, itch_code_q;
    logic [1:0] framer_code_q;

    assign eth_reject_observed = eth_pulse_q;
    assign eth_reject_fatal = eth_fatal_q;
    assign eth_reject_code = eth_code_q;
    assign ipv4_reject_observed = ipv4_pulse_q;
    assign ipv4_reject_fatal = ipv4_fatal_q;
    assign ipv4_reject_code = ipv4_code_q;
    assign udp_reject_observed = udp_pulse_q;
    assign udp_reject_fatal = udp_fatal_q;
    assign udp_reject_code = udp_code_q;
    assign mold_reject_observed = mold_pulse_q;
    assign mold_reject_code = mold_code_q;
    assign framer_reject_observed = framer_pulse_q;
    assign framer_reject_code = framer_code_q;
    assign itch_reject_observed = itch_pulse_q;
    assign itch_reject_code = itch_code_q;
    assign parser_quarantine = quarantine_q;
    assign recovery_required = recovery_q;
    assign recovery_stage = recovery_stage_q;
    assign current_expected_sequence = expected_seq_q;
    assign parser_valid = !quarantine_q && !recovery_q;

    function automatic logic [3:0] keep_count(input logic [7:0] keep);
        case (keep)
            8'h01: keep_count = 4'd1; 8'h03: keep_count = 4'd2;
            8'h07: keep_count = 4'd3; 8'h0f: keep_count = 4'd4;
            8'h1f: keep_count = 4'd5; 8'h3f: keep_count = 4'd6;
            8'h7f: keep_count = 4'd7; 8'hff: keep_count = 4'd8;
            default: keep_count = 4'd0;
        endcase
    endfunction

    function automatic logic [3:0] popcount8(input logic [7:0] v);
        integer k;
        popcount8 = 4'd0;
        for (k = 0; k < 8; k = k + 1) popcount8 = popcount8 + {3'd0, v[k]};
    endfunction

    // ---- Ingress FIFO ----
    logic [63:0] ing_data;
    logic [7:0]  ing_keep;
    logic        ing_last, ing_valid, ing_ready, ing_out_ready;
    wire epoch_rst = rst | rearm;
    wire rx_gate = !epoch_rst && (!quarantine_q || frame_open_rx_q);
    assign rx_ready = ing_ready && rx_gate;
    wire rx_fire = rx_valid && rx_ready;

    wire_w1_ingress_fifo #(.DEPTH(4)) ingress (
        .clk(clk), .rst(epoch_rst),
        .in_data(rx_data), .in_keep(rx_keep), .in_last(rx_last),
        .in_valid(rx_valid && rx_gate), .in_ready(ing_ready),
        .out_data(ing_data), .out_keep(ing_keep), .out_last(ing_last),
        .out_valid(ing_valid), .out_ready(ing_out_ready));

    // ---- Current beat (reservoir register, else ingress head) ----
    wire        cur_valid = beat_valid_q || ing_valid;
    wire [63:0] cur_data  = beat_valid_q ? beat_data_q : ing_data;
    wire [7:0]  cur_keep  = beat_valid_q ? beat_keep_q : ing_keep;
    wire        cur_last  = beat_valid_q ? beat_last_q : ing_last;
    wire [3:0]  cur_pos   = beat_valid_q ? beat_pos_q : 4'd0;
    wire [3:0]  cur_count = keep_count(cur_keep);
    wire [3:0]  avail     = cur_count - cur_pos;
    wire        illegal_keep = cur_valid && cur_pos == 0 &&
                    (cur_count == 0 || (cur_keep != 8'hff && !cur_last));
    wire        consuming_state = (state_q == S_HDR) ||
                    (state_q == S_BLOCK_LEN) || (state_q == S_MSG) ||
                    (state_q == S_DRAIN);
    wire        illegal_fire = illegal_keep && consuming_state && !epoch_rst;

    wire [6:0] hdr_room = 7'd62 - hdr_count_q;
    wire [3:0] take_hdr = (hdr_room < {3'd0, avail}) ? hdr_room[3:0] : avail;
    wire [3:0] take_len = ((4'd2 - {2'd0, len_count_q}) < avail) ?
                          (4'd2 - {2'd0, len_count_q}) : avail;
    wire [3:0] take_msg = (msg_remaining_q < {12'd0, avail}) ?
                          msg_remaining_q[3:0] : avail;
    logic [3:0] take;
    always_comb begin
        case (state_q)
            S_HDR:       take = take_hdr;
            S_BLOCK_LEN: take = take_len;
            S_MSG:       take = take_msg;
            S_DRAIN:     take = avail;
            default:     take = 4'd0;
        endcase
    end
    wire consume_fire = cur_valid && consuming_state && take != 0 &&
                        !illegal_fire && !epoch_rst;
    assign ing_out_ready = ((consume_fire || illegal_fire) && !beat_valid_q) ||
                           (state_q == S_DISCARD && ing_valid && !epoch_rst);

    // ---- Outer classification (combinational from captured header) ----
    localparam logic [1:0] OUT_ACCEPT = 2'd0, OUT_FILTER = 2'd1,
                           OUT_FATAL = 2'd2, OUT_HEARTBEAT = 2'd3;
    logic [1:0]  eval_outcome;
    logic [3:0]  eval_stage;
    logic [3:0]  eval_code;
    logic        eval_upgrade;
    logic [15:0] eval_ip_total, eval_body, eval_count;
    logic [63:0] eval_seq;

    always_comb begin
        logic [15:0] ethertype, ip_total, udp_len, udp_payload, count;
        logic [31:0] cksum;
        integer k;
        ethertype = {hdr_q[12], hdr_q[13]};
        ip_total  = {hdr_q[16], hdr_q[17]};
        udp_len   = {hdr_q[38], hdr_q[39]};
        udp_payload = udp_len - 16'd8;
        count     = {hdr_q[60], hdr_q[61]};
        cksum = 32'd0;
        for (k = 0; k < 10; k = k + 1)
            cksum = cksum + {16'd0, hdr_q[14 + 2*k], hdr_q[15 + 2*k]};
        cksum = (cksum & 32'hffff) + (cksum >> 16);
        cksum = (cksum & 32'hffff) + (cksum >> 16);

        eval_outcome = OUT_FATAL;
        eval_stage = REC_ETH;
        eval_code = 4'd1;
        eval_upgrade = 1'b0;
        eval_ip_total = ip_total;
        eval_body = udp_payload - 16'd20;
        eval_count = count;
        eval_seq = {hdr_q[52], hdr_q[53], hdr_q[54], hdr_q[55],
                    hdr_q[56], hdr_q[57], hdr_q[58], hdr_q[59]};

        if (frame_end_seen_q && frame_bytes_q < 32'd14) begin
            eval_stage = REC_ETH; eval_code = 4'd1;              // truncated
        end else if (ethertype != 16'h0800) begin
            eval_outcome = OUT_FILTER; eval_stage = REC_ETH; eval_code = 4'd0;
        end else if (frame_end_seen_q && frame_bytes_q == 32'd14) begin
            eval_stage = REC_ETH; eval_code = 4'd2;              // empty IP
        end else if (frame_end_seen_q && frame_bytes_q < 32'd34) begin
            eval_stage = REC_IPV4; eval_code = 4'd7;             // truncated
        end else if (hdr_q[14][7:4] != 4'd4) begin
            eval_outcome = OUT_FILTER; eval_stage = REC_IPV4; eval_code = 4'd0;
        end else if (hdr_q[14][3:0] != 4'd5) begin
            eval_outcome = OUT_FILTER; eval_stage = REC_IPV4; eval_code = 4'd1;
        end else if (ip_total < 16'd20 ||
                     (frame_end_seen_q &&
                      {16'd0, ip_total} > frame_bytes_q - 32'd14)) begin
            eval_stage = REC_IPV4; eval_code = 4'd2;             // length
        end else if (cksum[15:0] != 16'hffff) begin
            eval_stage = REC_IPV4; eval_code = 4'd3;             // checksum
        end else if (hdr_q[20][5] || hdr_q[20][4:0] != 5'd0 ||
                     hdr_q[21] != 8'd0) begin
            eval_stage = REC_IPV4; eval_code = 4'd4;             // fragmented
        end else if ({hdr_q[30], hdr_q[31], hdr_q[32], hdr_q[33]} != dest_ipv4_q) begin
            eval_outcome = OUT_FILTER; eval_stage = REC_IPV4; eval_code = 4'd5;
            eval_upgrade = 1'b1;
        end else if (hdr_q[23] != 8'd17) begin
            eval_outcome = OUT_FILTER; eval_stage = REC_IPV4; eval_code = 4'd6;
            eval_upgrade = 1'b1;
        end else if (ip_total == 16'd20) begin
            eval_stage = REC_IPV4; eval_code = 4'd8;             // empty payload
        end else if (ip_total < 16'd28) begin
            eval_stage = REC_UDP; eval_code = 4'd0;              // UDP truncated
        end else if (udp_len != ip_total - 16'd20 || udp_len < 16'd8) begin
            eval_stage = REC_UDP; eval_code = 4'd1;              // UDP length
        end else if ({hdr_q[36], hdr_q[37]} != dest_port_q) begin
            eval_outcome = OUT_FILTER; eval_stage = REC_UDP; eval_code = 4'd2;
            eval_upgrade = 1'b1;
        end else if ({hdr_q[40], hdr_q[41]} != 16'd0) begin
            eval_outcome = OUT_FILTER; eval_stage = REC_UDP; eval_code = 4'd3;
            eval_upgrade = 1'b1;
        end else if (udp_payload == 16'd0) begin
            eval_stage = REC_UDP; eval_code = 4'd4;              // empty payload
        end else if (udp_payload < 16'd20) begin
            eval_stage = REC_MOLD; eval_code = 4'd0;             // Mold truncated
        end else if ({hdr_q[42], hdr_q[43], hdr_q[44], hdr_q[45], hdr_q[46],
                      hdr_q[47], hdr_q[48], hdr_q[49], hdr_q[50], hdr_q[51]}
                     != session_q) begin
            eval_stage = REC_MOLD; eval_code = 4'd1;             // session
        end else if (eval_seq != expected_seq_q) begin
            eval_stage = REC_MOLD; eval_code = 4'd2;             // sequence
        end else if (count == 16'd0) begin
            if (udp_payload != 16'd20) begin
                eval_stage = REC_MOLD; eval_code = 4'd3;         // trailing
            end else begin
                eval_outcome = OUT_HEARTBEAT;
            end
        end else if (count == 16'hffff) begin
            eval_stage = REC_MOLD;
            eval_code = (udp_payload != 16'd20) ? 4'd3 : 4'd4;   // trailing / EOS
        end else if (udp_payload == 16'd20) begin
            eval_stage = REC_FRAMER; eval_code = 4'd0;           // empty body
        end else begin
            eval_outcome = OUT_ACCEPT;
        end
    end

    // ---- Wide ITCH decoder ----
    logic        dec_message_valid, dec_message_ready;
    logic [63:0] dec_in_data;
    logic [7:0]  dec_in_keep;
    logic        dec_in_valid, dec_in_ready, dec_in_last;
    logic        dec_event_valid, dec_event_ready;
    logic [2:0]  dec_event_kind;
    logic [7:0]  dec_source_type;
    logic [63:0] dec_mold_sequence, dec_old_ref, dec_new_ref;
    logic [47:0] dec_timestamp;
    logic [15:0] dec_stock_locate;
    logic [31:0] dec_quantity, dec_price;
    logic        dec_side, dec_old_v, dec_new_v, dec_qty_v, dec_price_v, dec_side_v;
    logic        dec_reject_valid;
    logic [2:0]  dec_reject_code;
    logic        dec_decoder_valid, dec_recovery;

    assign dec_message_valid = (state_q == S_REPLAY_META) && !epoch_rst;
    assign dec_in_valid = (state_q == S_REPLAY) && !epoch_rst;

    always_comb begin
        logic [15:0] chunk;
        integer k;
        chunk = msg_len_q - replay_offset_q;
        if (chunk > 16'd8) chunk = 16'd8;
        dec_in_data = 64'd0;
        for (k = 0; k < 8; k = k + 1) begin
            if (k < chunk && (replay_offset_q + k[15:0]) < 16'd44)
                dec_in_data[k*8 +: 8] = buf_q[replay_offset_q[5:0] + k[5:0]];
        end
        dec_in_keep = (chunk >= 16'd8) ? 8'hff :
                      (8'd1 << chunk[2:0]) - 8'd1;
        dec_in_last = (replay_offset_q + chunk == msg_len_q);
    end

    wire_wide_itch_decoder decoder (
        .clk(clk), .rst(rst), .rearm(rearm),
        .cfg_tracked_stock_locate(cfg_tracked_stock_locate),
        .cfg_symbol_check_enable(cfg_symbol_check_enable),
        .cfg_expected_stock_symbol(cfg_expected_stock_symbol),
        .message_valid(dec_message_valid), .message_ready(dec_message_ready),
        .message_sequence(packet_seq_q + {48'd0, msg_index_q}),
        .message_length(msg_len_q), .message_empty(msg_len_q == 16'd0),
        .in_data(dec_in_data), .in_keep(dec_in_keep),
        .in_valid(dec_in_valid), .in_ready(dec_in_ready),
        .in_last(dec_in_last),
        .event_valid(dec_event_valid), .event_ready(dec_event_ready),
        .event_kind(dec_event_kind), .source_type(dec_source_type),
        .mold_sequence(dec_mold_sequence), .itch_timestamp(dec_timestamp),
        .stock_locate(dec_stock_locate),
        .old_order_reference(dec_old_ref), .new_order_reference(dec_new_ref),
        .quantity(dec_quantity), .price(dec_price), .side(dec_side),
        .old_reference_valid(dec_old_v), .new_reference_valid(dec_new_v),
        .quantity_valid(dec_qty_v), .price_valid(dec_price_v),
        .side_valid(dec_side_v),
        .reject_valid(dec_reject_valid), .reject_ready(1'b1),
        .reject_fatal(), .reject_code(dec_reject_code),
        .decoder_valid(dec_decoder_valid), .recovery_required(dec_recovery));

    // ---- Event FIFO: events and fatal tokens in stream order ----
    wire [336:0] event_word = {dec_event_kind, dec_source_type,
        dec_mold_sequence, dec_timestamp, dec_stock_locate, dec_old_ref,
        dec_new_ref, dec_quantity, dec_price, dec_side, dec_old_v,
        dec_new_v, dec_qty_v, dec_price_v, dec_side_v};
    wire [341:0] event_entry = {1'b0, REC_NONE, event_word};
    wire [341:0] token_entry = {1'b1, recovery_stage_q, 337'd0};
    logic        fifo_push_valid, fifo_push_ready;
    logic [341:0] fifo_push_data, fifo_pop_data;
    logic        fifo_pop_valid, fifo_pop_ready;
    wire         head_is_token = fifo_pop_valid && fifo_pop_data[341];

    assign fifo_push_valid = (dec_event_valid || token_pending_q) && !epoch_rst;
    assign fifo_push_data = dec_event_valid ? event_entry : token_entry;
    assign dec_event_ready = fifo_push_ready && dec_event_valid && !epoch_rst;
    wire token_push_fire = token_pending_q && !dec_event_valid &&
                           fifo_push_ready && !epoch_rst;
    assign fifo_pop_ready = head_is_token ? 1'b1 :
                            (event_ready && !epoch_rst);
    assign event_valid = fifo_pop_valid && !fifo_pop_data[341] && !epoch_rst;
    assign {event_kind, source_type, mold_sequence, itch_timestamp,
            stock_locate, old_order_reference, new_order_reference,
            quantity, price, side, old_reference_valid,
            new_reference_valid, quantity_valid, price_valid,
            side_valid} = fifo_pop_data[336:0];

    wire_w1_event_fifo #(.DEPTH(8), .WIDTH(342)) event_fifo (
        .clk(clk), .rst(epoch_rst),
        .push_valid(fifo_push_valid), .push_ready(fifo_push_ready),
        .push_data(fifo_push_data),
        .pop_valid(fifo_pop_valid), .pop_ready(fifo_pop_ready),
        .pop_data(fifo_pop_data),
        .occupancy(event_fifo_occupancy),
        .high_water(event_fifo_high_water));

    // Raise first fatal: latch stage/code/pulse, quarantine. Later fatals
    // do not overwrite; token timing is the caller's decision.
    task automatic raise_fatal(input logic [3:0] stage,
                               input logic [3:0] code,
                               input logic token_now);
        if (!fatal_pending_q) begin
            fatal_pending_q <= 1'b1;
            recovery_stage_q <= stage;
            case (stage)
                REC_ETH: begin
                    eth_pulse_q <= 1'b1; eth_fatal_q <= 1'b1;
                    eth_code_q <= code[1:0];
                end
                REC_IPV4: begin
                    ipv4_pulse_q <= 1'b1; ipv4_fatal_q <= 1'b1;
                    ipv4_code_q <= code;
                end
                REC_UDP: begin
                    udp_pulse_q <= 1'b1; udp_fatal_q <= 1'b1;
                    udp_code_q <= code[2:0];
                end
                REC_MOLD: begin
                    mold_pulse_q <= 1'b1; mold_code_q <= code[2:0];
                end
                REC_FRAMER: begin
                    framer_pulse_q <= 1'b1; framer_code_q <= code[1:0];
                end
                default: begin
                    itch_pulse_q <= 1'b1; itch_code_q <= code[2:0];
                end
            endcase
        end
        quarantine_q <= 1'b1;
        if (token_now) token_pending_q <= 1'b1;
    endtask

    integer i;
    always_ff @(posedge clk) begin
        if (epoch_rst) begin
            state_q <= S_HDR;
            dest_ipv4_q <= cfg_destination_ipv4;
            dest_port_q <= cfg_destination_udp_port;
            session_q <= cfg_active_session;
            expected_seq_q <= cfg_expected_sequence;
            quarantine_q <= 1'b0;
            recovery_q <= 1'b0;
            recovery_stage_q <= REC_NONE;
            fatal_pending_q <= 1'b0;
            token_pending_q <= 1'b0;
            frame_open_rx_q <= 1'b0;
            beat_valid_q <= 1'b0;
            beat_data_q <= '0; beat_keep_q <= '0; beat_last_q <= 1'b0;
            beat_pos_q <= '0;
            frame_end_seen_q <= 1'b0;
            frame_bytes_q <= '0;
            hdr_count_q <= '0;
            ip_total_q <= '0;
            pending_upgrade_q <= 1'b0;
            body_remaining_q <= '0;
            msgs_remaining_q <= '0;
            packet_count_q <= '0;
            packet_seq_q <= '0;
            msg_index_q <= '0;
            len_count_q <= '0;
            len_hi_q <= '0;
            msg_len_q <= '0;
            msg_remaining_q <= '0;
            msg_offset_q <= '0;
            replay_offset_q <= '0;
            eth_pulse_q <= 1'b0; ipv4_pulse_q <= 1'b0; udp_pulse_q <= 1'b0;
            mold_pulse_q <= 1'b0; framer_pulse_q <= 1'b0; itch_pulse_q <= 1'b0;
            eth_fatal_q <= 1'b0; ipv4_fatal_q <= 1'b0; udp_fatal_q <= 1'b0;
            eth_code_q <= '0; ipv4_code_q <= '0; udp_code_q <= '0;
            mold_code_q <= '0; framer_code_q <= '0; itch_code_q <= '0;
        end else begin
            eth_pulse_q <= 1'b0; ipv4_pulse_q <= 1'b0; udp_pulse_q <= 1'b0;
            mold_pulse_q <= 1'b0; framer_pulse_q <= 1'b0; itch_pulse_q <= 1'b0;
            if (token_push_fire) token_pending_q <= 1'b0;
            if (head_is_token) recovery_q <= 1'b1;
            if (rx_fire) frame_open_rx_q <= !rx_last;

            // ITCH semantic fatal: record now, token at packet resolution.
            if (dec_reject_valid)
                raise_fatal(REC_ITCH, {1'b0, dec_reject_code}, 1'b0);

            // Beat reservoir consumption.
            if (illegal_fire) begin
                beat_valid_q <= 1'b0;
                beat_pos_q <= '0;
                frame_bytes_q <= frame_bytes_q + {28'd0, popcount8(cur_keep)};
                if (cur_last) frame_end_seen_q <= 1'b1;
                raise_fatal(REC_ETH, 4'd3, 1'b1);
                state_q <= S_DRAIN;
            end else if (consume_fire) begin
                frame_bytes_q <= frame_bytes_q + {28'd0, take};
                if (cur_pos + take >= cur_count) begin
                    beat_valid_q <= 1'b0;
                    beat_pos_q <= '0;
                    if (cur_last) frame_end_seen_q <= 1'b1;
                end else begin
                    beat_valid_q <= 1'b1;
                    beat_data_q <= cur_data;
                    beat_keep_q <= cur_keep;
                    beat_last_q <= cur_last;
                    beat_pos_q <= cur_pos + take;
                end
            end

            case (state_q)
                S_HDR: if (!illegal_fire) begin
                    if (consume_fire) begin
                        for (i = 0; i < 8; i = i + 1)
                            if (i[3:0] >= cur_pos && i[3:0] < cur_pos + take)
                                hdr_q[hdr_count_q[5:0] + {2'd0, i[3:0] - cur_pos}]
                                    <= cur_data[i*8 +: 8];
                        hdr_count_q <= hdr_count_q + {3'd0, take};
                        if (hdr_count_q + {3'd0, take} == 7'd62 ||
                            (cur_last && cur_pos + take >= cur_count))
                            state_q <= S_EVAL;
                    end
                end
                S_EVAL: begin
                    ip_total_q <= eval_ip_total;
                    pending_upgrade_q <= 1'b0;
                    case (eval_outcome)
                        OUT_ACCEPT: begin
                            body_remaining_q <= eval_body;
                            msgs_remaining_q <= eval_count;
                            packet_count_q <= eval_count;
                            packet_seq_q <= eval_seq;
                            msg_index_q <= '0;
                            len_count_q <= '0;
                            state_q <= S_BLOCK_LEN;
                        end
                        OUT_HEARTBEAT: state_q <= S_DRAIN;
                        OUT_FILTER: begin
                            pending_upgrade_q <= eval_upgrade;
                            case (eval_stage)
                                REC_ETH: begin
                                    eth_pulse_q <= 1'b1; eth_fatal_q <= 1'b0;
                                    eth_code_q <= eval_code[1:0];
                                end
                                REC_IPV4: begin
                                    ipv4_pulse_q <= 1'b1; ipv4_fatal_q <= 1'b0;
                                    ipv4_code_q <= eval_code;
                                end
                                default: begin
                                    udp_pulse_q <= 1'b1; udp_fatal_q <= 1'b0;
                                    udp_code_q <= eval_code[2:0];
                                end
                            endcase
                            state_q <= S_DRAIN;
                        end
                        default: begin
                            raise_fatal(eval_stage, eval_code, 1'b1);
                            state_q <= S_DRAIN;
                        end
                    endcase
                end
                S_BLOCK_LEN: if (!illegal_fire) begin
                    if (body_remaining_q < 16'd2) begin
                        raise_fatal(REC_FRAMER, 4'd0, 1'b1);
                        state_q <= S_DRAIN;
                    end else if (!cur_valid && frame_end_seen_q) begin
                        raise_fatal(REC_FRAMER, 4'd0, 1'b1);
                        state_q <= S_DRAIN;
                    end else if (consume_fire) begin
                        if (len_count_q == 2'd0)
                            len_hi_q <= cur_data[cur_pos*8 +: 8];
                        body_remaining_q <= body_remaining_q - {12'd0, take};
                        len_count_q <= len_count_q + take[1:0];
                        if ({1'b0, len_count_q} + {1'b0, take[1:0]} == 3'd2) begin
                            // Length field complete this cycle.
                            msg_len_q <= (len_count_q == 2'd0) ?
                                {cur_data[cur_pos*8 +: 8],
                                 cur_data[(cur_pos + 4'd1)*8 +: 8]} :
                                {len_hi_q, cur_data[cur_pos*8 +: 8]};
                            len_count_q <= '0;
                            msg_offset_q <= '0;
                            replay_offset_q <= '0;
                            if (((len_count_q == 2'd0) ?
                                 {cur_data[cur_pos*8 +: 8],
                                  cur_data[(cur_pos + 4'd1)*8 +: 8]} :
                                 {len_hi_q, cur_data[cur_pos*8 +: 8]})
                                > body_remaining_q - {12'd0, take}) begin
                                raise_fatal(REC_FRAMER, 4'd1, 1'b1);
                                state_q <= S_DRAIN;
                            end else begin
                                msg_remaining_q <= (len_count_q == 2'd0) ?
                                    {cur_data[cur_pos*8 +: 8],
                                     cur_data[(cur_pos + 4'd1)*8 +: 8]} :
                                    {len_hi_q, cur_data[cur_pos*8 +: 8]};
                                state_q <= (((len_count_q == 2'd0) ?
                                    {cur_data[cur_pos*8 +: 8],
                                     cur_data[(cur_pos + 4'd1)*8 +: 8]} :
                                    {len_hi_q, cur_data[cur_pos*8 +: 8]}) == 16'd0)
                                    ? S_REPLAY_META : S_MSG;
                            end
                        end
                    end
                end
                S_MSG: if (!illegal_fire) begin
                    if (!cur_valid && frame_end_seen_q) begin
                        raise_fatal(REC_FRAMER, 4'd1, 1'b1);
                        state_q <= S_DRAIN;
                    end else if (consume_fire) begin
                        for (i = 0; i < 8; i = i + 1)
                            if (i[3:0] >= cur_pos && i[3:0] < cur_pos + take &&
                                (msg_offset_q + {12'd0, i[3:0] - cur_pos})
                                    < 16'd44)
                                buf_q[msg_offset_q[5:0] + i[5:0]
                                      - {2'd0, cur_pos}]
                                    <= cur_data[i*8 +: 8];
                        msg_offset_q <= msg_offset_q + {12'd0, take};
                        msg_remaining_q <= msg_remaining_q - {12'd0, take};
                        body_remaining_q <= body_remaining_q - {12'd0, take};
                        if (msg_remaining_q == {12'd0, take})
                            state_q <= S_REPLAY_META;
                    end
                end
                S_REPLAY_META: begin
                    if (dec_message_ready)
                        state_q <= (msg_len_q == 16'd0) ? S_WAIT_DEC : S_REPLAY;
                end
                S_REPLAY: begin
                    if (dec_in_ready) begin
                        replay_offset_q <= replay_offset_q +
                            ((msg_len_q - replay_offset_q > 16'd8) ?
                             16'd8 : (msg_len_q - replay_offset_q));
                        if (dec_in_last) state_q <= S_WAIT_DEC;
                    end
                end
                S_WAIT_DEC: begin
                    if (dec_message_ready) begin
                        msgs_remaining_q <= msgs_remaining_q - 16'd1;
                        msg_index_q <= msg_index_q + 16'd1;
                        if (msgs_remaining_q == 16'd1) begin
                            // Packet structural resolution.
                            if (body_remaining_q != 16'd0) begin
                                raise_fatal(REC_FRAMER, 4'd2, 1'b1);
                            end else begin
                                expected_seq_q <= expected_seq_q +
                                    {48'd0, packet_count_q};
                                if (fatal_pending_q || dec_reject_valid)
                                    token_pending_q <= 1'b1;
                            end
                            state_q <= S_DRAIN;
                        end else begin
                            state_q <= S_BLOCK_LEN;
                        end
                    end
                end
                S_DRAIN: if (!illegal_fire) begin
                    if (!cur_valid && frame_end_seen_q) begin
                        if (pending_upgrade_q && frame_bytes_q >= 32'd14 &&
                            {16'd0, ip_total_q} > frame_bytes_q - 32'd14) begin
                            raise_fatal(REC_IPV4, 4'd2, 1'b1);
                            pending_upgrade_q <= 1'b0;
                            state_q <= S_DISCARD;
                        end else if (quarantine_q) begin
                            state_q <= S_DISCARD;
                        end else begin
                            // Next frame.
                            hdr_count_q <= '0;
                            frame_bytes_q <= '0;
                            frame_end_seen_q <= 1'b0;
                            pending_upgrade_q <= 1'b0;
                            state_q <= S_HDR;
                        end
                    end
                end
                S_DISCARD: begin
                    beat_valid_q <= 1'b0;
                    beat_pos_q <= '0;
                end
                default: state_q <= S_HDR;
            endcase
        end
    end
endmodule
