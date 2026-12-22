// WIRE-034: W1 full-top integration. The milestone-1b wide parser
// (wire_w1_parser_top: Eth/IPv4/UDP/Mold classification, beat reservoir,
// wide ITCH decoder, normalised event FIFO with in-order fatal token)
// feeds the milestone-1c pipelined book + preserved risk-budget decision
// engine (wire_w1_book_decision_top). This module is wiring only: no
// semantics are added, dropped or reordered here.
//
// Fatal ordering: parser events and the fatal token share one FIFO, so
// every complete prefix event is accepted by the book before
// parser_recovery_required asserts at the token head. That signal drives
// the book's upstream_recovery_required: the book drains the accepted
// prefix in order (commits/decisions still emit), then raises exactly
// one upstream error (code 8) and stays quarantined until rst/rearm.
// parser_quarantine asserts earlier, at fatal detection, and rx_ready
// refuses any new frame while quarantined. A book semantic error
// quarantines the book (book_valid=0, book_recovery_required=1) and
// backpressures the event FIFO and ultimately rx; it does not assert
// parser_quarantine. recovery_required/quarantine are the OR of the
// parser and book views; the separate signals are exposed so the
// originating stage is always observable. Decision backpressure
// (decision_ready=0) holds the created decision stable, stalls the
// commit register and book pipeline, fills the event FIFO and finally
// deasserts rx_ready; nothing is dropped, duplicated or reordered, and
// the risk budget is spent at most once per commit. All config is
// latched by the submodules on rst/rearm. No timing/line-rate claim.
module wire_w1_top #(
    parameter integer BOOK_NUM_SETS = 512,
    parameter integer TELEM_COUNTER_W = 32
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        rearm,

    // Parser configuration (latched on rst/rearm).
    input  logic [31:0] cfg_destination_ipv4,
    input  logic [15:0] cfg_destination_udp_port,
    input  logic [79:0] cfg_active_session,
    input  logic [63:0] cfg_expected_sequence,
    input  logic [15:0] cfg_tracked_stock_locate,
    input  logic        cfg_symbol_check_enable,
    input  logic [63:0] cfg_expected_stock_symbol,
    // Decision configuration (latched on rst/rearm; enable is live).
    input  logic [47:0] cfg_decision_threshold,
    input  logic [31:0] cfg_initial_budget,
    input  logic        decision_enable,

    // Post-MAC 64-bit native stream ingress.
    input  logic [63:0] rx_data,
    input  logic [7:0]  rx_keep,
    input  logic        rx_valid,
    output logic        rx_ready,
    input  logic        rx_last,

    // Commit stream (book -> decision engine handshake, observed).
    output logic        commit_valid,
    output logic        commit_ready,
    output logic [63:0] commit_mold_sequence,
    output logic [47:0] commit_itch_timestamp,
    output logic [47:0] commit_bid_total,
    output logic [47:0] commit_ask_total,

    // Decision stream.
    output logic        decision_valid,
    input  logic        decision_ready,
    output logic        decision_action,
    output logic [63:0] decision_mold_sequence,
    output logic [47:0] decision_itch_timestamp,
    output logic signed [48:0] decision_signed_imbalance,

    // Book error stream (semantic errors and upstream fatal, code 8).
    output logic        error_valid,
    input  logic        error_ready,
    output logic [3:0]  error_code,

    // Recovery / quarantine status.
    output logic        parser_valid,
    output logic        parser_quarantine,
    output logic        parser_recovery_required,
    output logic [3:0]  parser_recovery_stage,
    output logic        book_valid,
    output logic        book_recovery_required,
    output logic        recovery_required,
    output logic        quarantine,
    output logic [63:0] current_expected_sequence,

    // Book totals and decision state.
    output logic [47:0] bid_total,
    output logic [47:0] ask_total,
    output logic signed [48:0] previous_imbalance,
    output logic [31:0] remaining_budget,
    output logic [31:0] decision_count,

    // FIFO / pipeline diagnostics.
    output logic [3:0]  event_fifo_occupancy,
    output logic [3:0]  event_fifo_high_water,
    output logic        pipeline_busy,
    output logic        hazard_stall,
    output logic        event_valid_observed,
    output logic        event_ready_observed,
    output logic [2:0]  event_kind_observed,
    output logic [63:0] event_mold_sequence_observed,

    // Parser stage reject diagnostics (observed pulses, fatal, code).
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
    output logic [2:0]  itch_reject_code,

    // Book debug lookup (synchronous, idle pipeline only).
    input  logic [63:0] debug_reference,
    output logic        debug_found,
    output logic [31:0] debug_price,
    output logic [31:0] debug_remaining_quantity,
    output logic        debug_side,
    output logic [15:0] last_accepted_stock_locate,
    output logic [8:0]  debug_set_index,
    output logic        debug_way,

    // W2 embedded telemetry (WIRE-035): passive taps, snapshot read port.
    // No telemetry output feeds the datapath.
    input  logic        telem_enable,
    input  logic        telem_snap_req,
    input  logic [5:0]  telem_snap_addr,
    output logic [31:0] telem_snap_data,
    output logic [31:0] telem_epoch,
    output logic        telem_snap_valid
);
    // Normalised event stream: parser FIFO head -> book accept.
    logic        event_valid, event_ready;
    logic [2:0]  event_kind;
    logic [7:0]  source_type;
    logic [63:0] mold_sequence;
    logic [47:0] itch_timestamp;
    logic [15:0] stock_locate;
    logic [63:0] old_order_reference, new_order_reference;
    logic [31:0] quantity, price;
    logic        side;
    logic        old_reference_valid, new_reference_valid;
    logic        quantity_valid, price_valid, side_valid;

    assign event_valid_observed = event_valid;
    assign event_ready_observed = event_ready;
    assign event_kind_observed = event_kind;
    assign event_mold_sequence_observed = mold_sequence;
    assign recovery_required = parser_recovery_required ||
                               book_recovery_required;
    assign quarantine = parser_quarantine || !book_valid;

    wire_w1_parser_top u_parser (
        .clk(clk), .rst(rst), .rearm(rearm),
        .cfg_destination_ipv4(cfg_destination_ipv4),
        .cfg_destination_udp_port(cfg_destination_udp_port),
        .cfg_active_session(cfg_active_session),
        .cfg_expected_sequence(cfg_expected_sequence),
        .cfg_tracked_stock_locate(cfg_tracked_stock_locate),
        .cfg_symbol_check_enable(cfg_symbol_check_enable),
        .cfg_expected_stock_symbol(cfg_expected_stock_symbol),
        .rx_data(rx_data), .rx_keep(rx_keep), .rx_valid(rx_valid),
        .rx_ready(rx_ready), .rx_last(rx_last),
        .event_valid(event_valid), .event_ready(event_ready),
        .event_kind(event_kind), .source_type(source_type),
        .mold_sequence(mold_sequence), .itch_timestamp(itch_timestamp),
        .stock_locate(stock_locate),
        .old_order_reference(old_order_reference),
        .new_order_reference(new_order_reference),
        .quantity(quantity), .price(price), .side(side),
        .old_reference_valid(old_reference_valid),
        .new_reference_valid(new_reference_valid),
        .quantity_valid(quantity_valid), .price_valid(price_valid),
        .side_valid(side_valid),
        .parser_valid(parser_valid),
        .recovery_required(parser_recovery_required),
        .recovery_stage(parser_recovery_stage),
        .current_expected_sequence(current_expected_sequence),
        .parser_quarantine(parser_quarantine),
        .event_fifo_occupancy(event_fifo_occupancy),
        .event_fifo_high_water(event_fifo_high_water),
        .eth_reject_observed(eth_reject_observed),
        .eth_reject_fatal(eth_reject_fatal),
        .eth_reject_code(eth_reject_code),
        .ipv4_reject_observed(ipv4_reject_observed),
        .ipv4_reject_fatal(ipv4_reject_fatal),
        .ipv4_reject_code(ipv4_reject_code),
        .udp_reject_observed(udp_reject_observed),
        .udp_reject_fatal(udp_reject_fatal),
        .udp_reject_code(udp_reject_code),
        .mold_reject_observed(mold_reject_observed),
        .mold_reject_code(mold_reject_code),
        .framer_reject_observed(framer_reject_observed),
        .framer_reject_code(framer_reject_code),
        .itch_reject_observed(itch_reject_observed),
        .itch_reject_code(itch_reject_code)
    );

    wire_w1_telemetry #(.COUNTER_W(TELEM_COUNTER_W)) u_telemetry (
        .clk(clk), .rst(rst), .rearm(rearm), .enable(telem_enable),
        .rx_accept(rx_valid && rx_ready),
        .rx_frame_accept(rx_valid && rx_ready && rx_last),
        .rx_stall(rx_valid && !rx_ready),
        .event_accept(event_valid && event_ready),
        .event_stall(event_valid && !event_ready),
        .commit_hs(commit_valid && commit_ready),
        .decision_hs(decision_valid && decision_ready),
        .decision_stall(decision_valid && !decision_ready),
        .error_hs(error_valid && error_ready),
        .reject_cycle(eth_reject_observed || ipv4_reject_observed ||
                      udp_reject_observed || mold_reject_observed ||
                      framer_reject_observed || itch_reject_observed),
        .hazard_stall(hazard_stall),
        .pipeline_busy(pipeline_busy),
        .fifo_occupancy(event_fifo_occupancy),
        .fifo_high_water(event_fifo_high_water),
        .snap_req(telem_snap_req), .snap_addr(telem_snap_addr),
        .snap_data(telem_snap_data), .epoch(telem_epoch),
        .snap_valid(telem_snap_valid)
    );

    wire_w1_book_decision_top #(.NUM_SETS(BOOK_NUM_SETS)) u_book_decision (
        .clk(clk), .rst(rst), .rearm(rearm),
        .upstream_recovery_required(parser_recovery_required),
        .cfg_decision_threshold(cfg_decision_threshold),
        .cfg_initial_budget(cfg_initial_budget),
        .decision_enable(decision_enable),
        .event_valid(event_valid), .event_ready(event_ready),
        .event_kind(event_kind), .source_type(source_type),
        .mold_sequence(mold_sequence), .itch_timestamp(itch_timestamp),
        .stock_locate(stock_locate),
        .old_order_reference(old_order_reference),
        .new_order_reference(new_order_reference),
        .quantity(quantity), .price(price), .side(side),
        .old_reference_valid(old_reference_valid),
        .new_reference_valid(new_reference_valid),
        .quantity_valid(quantity_valid), .price_valid(price_valid),
        .side_valid(side_valid),
        .commit_valid(commit_valid), .commit_ready(commit_ready),
        .commit_mold_sequence(commit_mold_sequence),
        .commit_itch_timestamp(commit_itch_timestamp),
        .commit_bid_total(commit_bid_total),
        .commit_ask_total(commit_ask_total),
        .book_valid(book_valid),
        .recovery_required(book_recovery_required),
        .bid_total(bid_total), .ask_total(ask_total),
        .error_valid(error_valid), .error_ready(error_ready),
        .error_code(error_code),
        .debug_reference(debug_reference), .debug_found(debug_found),
        .debug_price(debug_price),
        .debug_remaining_quantity(debug_remaining_quantity),
        .debug_side(debug_side),
        .last_accepted_stock_locate(last_accepted_stock_locate),
        .debug_set_index(debug_set_index), .debug_way(debug_way),
        .pipeline_busy(pipeline_busy), .hazard_stall(hazard_stall),
        .decision_valid(decision_valid), .decision_ready(decision_ready),
        .decision_action(decision_action),
        .decision_mold_sequence(decision_mold_sequence),
        .decision_itch_timestamp(decision_itch_timestamp),
        .decision_signed_imbalance(decision_signed_imbalance),
        .previous_imbalance(previous_imbalance),
        .remaining_budget(remaining_budget),
        .decision_count(decision_count)
    );
endmodule
