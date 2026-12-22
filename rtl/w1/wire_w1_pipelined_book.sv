// W1 milestone 1c: pipelined bounded order book.
//
// Drop-in replacement for rtl/common/wire_order_book.sv (same ports, plus two
// diagnostic outputs). Semantics preserved exactly: single tracked symbol
// (locate filtering is upstream), 512 sets x 2 ways = 1,024-entry bounded
// store, frozen 9-bit XOR-fold hash, no eviction, 48-bit bid/ask side totals,
// A/F/E/C/X/D/U normalised events (P and other-locate messages produce no
// event upstream and never reach this module), identical error codes and
// precedence, fail-closed quarantine until rst/rearm, atomic REPLACE.
//
// Pipeline (elastic, in-order, one event per stage):
//   S0 accept + synchronous RAM read issue. The event is registered on
//      accept; the read address is driven from registers only. A cross-set
//      REPLACE issues two reads (primary/old set, then secondary/new set)
//      and occupies S0 for both cycles.
//   S1 registered compare/compute. The synchronous RAM output register is
//      the primary row (the secondary row for cross-set REPLACE, with the
//      primary row copied aside); lookup, error precedence, aggregate
//      arithmetic and the full prospective row image are evaluated from
//      registered state only.
//   S2 validated atomic write plan. Only a fully validated plan reaches S2.
//      On advance it writes the row/valid bits, updates both side totals
//      and loads the commit register in the same cycle; a cross-set
//      REPLACE clears the old way and writes the destination row in that
//      same cycle, so no half-replaced state is ever observable. An error
//      plan writes nothing, loads the error register, quarantines the book
//      and squashes younger in-flight events (see below).
//   Commit/error output registers hold payload stable under backpressure.
//
// Hazards (simplest safe choice: scoreboard stall, no forwarding of rows):
//   - Same-set / same-reference read-after-write: S0 read issue stalls
//     while an older event in S1 or S2 touches any set the S0 event will
//     read or write (primary set, plus secondary set for cross-set
//     REPLACE). The younger event therefore always reads the row image
//     after the older write has committed. Independent-set events sustain
//     one accept per cycle; same-set back-to-back events take bubbles.
//   - Aggregates: S1 evaluates against the S2 plan's next totals when S2
//     holds a successful plan (forwarding), otherwise the committed
//     totals, so back-to-back independent events accumulate exactly once.
//   - Error ordering: an error plan in S2 squashes S1/S0 events accepted
//     behind it; they never mutate state and produce no commit or second
//     error. event_ready also deasserts while S2 holds an error plan.
//     This matches the Python oracle, which stops at the first failure.
//   - Upstream fatal: event_ready deasserts immediately; events already
//     accepted (the valid prefix ahead of the fatal token) drain and
//     commit in order, then a single ERR_UPSTREAM_FATAL is emitted and
//     the book stays quarantined. If an in-flight event itself errors,
//     that error code wins and no upstream error follows (as in the
//     serial book). book_valid/recovery_required assert when the upstream
//     fatal is first latched, before the prefix has drained.
//   - Backpressure: a stalled commit register stalls S2, then S1, then
//     S0 read issue, then event_ready. Nothing is dropped or reordered;
//     the risk-budget decision engine downstream therefore sees each
//     commit exactly once, in order, and spends budget at most once.
//   - Reset/rearm while busy flushes every stage, the commit/error
//     registers, totals and all valid bits in one synchronous edge; RAM
//     data is not reset and is guarded by the valid bits.
//
// Debug lookup is a synchronous read available only while the pipeline is
// empty (including after an error, so replace-failure atomicity is
// observable); debug_found is 0 while any stage is occupied.
module wire_w1_pipelined_book #(
    parameter integer NUM_SETS = 512
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        rearm,
    input  logic        upstream_recovery_required,
    input  logic        event_valid,
    output logic        event_ready,
    input  logic [2:0]  event_kind,
    input  logic [7:0]  source_type,
    input  logic [63:0] mold_sequence,
    input  logic [47:0] itch_timestamp,
    input  logic [15:0] stock_locate,
    input  logic [63:0] old_order_reference,
    input  logic [63:0] new_order_reference,
    input  logic [31:0] quantity,
    input  logic [31:0] price,
    input  logic        side,
    input  logic        old_reference_valid,
    input  logic        new_reference_valid,
    input  logic        quantity_valid,
    input  logic        price_valid,
    input  logic        side_valid,
    output logic        commit_valid,
    input  logic        commit_ready,
    output logic [63:0] commit_mold_sequence,
    output logic [47:0] commit_itch_timestamp,
    output logic [47:0] commit_bid_total,
    output logic [47:0] commit_ask_total,
    output logic        book_valid,
    output logic        recovery_required,
    output logic [47:0] bid_total,
    output logic [47:0] ask_total,
    output logic        error_valid,
    input  logic        error_ready,
    output logic [3:0]  error_code,
    input  logic [63:0] debug_reference,
    output logic        debug_found,
    output logic [31:0] debug_price,
    output logic [31:0] debug_remaining_quantity,
    output logic        debug_side,
    output logic [15:0] last_accepted_stock_locate,
    output logic [8:0]  debug_set_index,
    output logic        debug_way,
    // Diagnostics (added outputs; named-port instantiation stays compatible).
    output logic        pipeline_busy,
    output logic        hazard_stall
);
    localparam integer SET_BITS = $clog2(NUM_SETS);
    localparam integer ROW_BITS = 258; // two {ref64, price32, qty32, side1} entries
    localparam logic [3:0] ERR_EVENT_CONTRACT = 4'd0;
    localparam logic [3:0] ERR_DUPLICATE_REFERENCE = 4'd1;
    localparam logic [3:0] ERR_COLLISION_CAPACITY = 4'd2;
    localparam logic [3:0] ERR_UNKNOWN_REFERENCE = 4'd3;
    localparam logic [3:0] ERR_OVER_EXECUTE = 4'd4;
    localparam logic [3:0] ERR_OVER_CANCEL = 4'd5;
    localparam logic [3:0] ERR_NEW_REFERENCE_CONFLICT = 4'd6;
    localparam logic [3:0] ERR_AGGREGATE_RANGE = 4'd7;
    localparam logic [3:0] ERR_UPSTREAM_FATAL = 4'd8;

    // Order data RAM: simple dual port (one write port for the S2 plan, one
    // synchronous read port for S0/debug) so ECP5 synthesis can map it to
    // EBR. Valid bits are a resettable register array guarding stale data.
    logic [ROW_BITS-1:0] order_row_mem [0:NUM_SETS-1];
    logic [1:0] order_valid_mem [0:NUM_SETS-1];
    logic [ROW_BITS-1:0] ram_rd_q;
    logic [1:0] rd_valid_q;

    // ---- S0: accepted event awaiting read issue ----
    logic        s0_valid_q, s0_phase_q; // phase 1 = cross-set secondary read
    logic [2:0]  s0_kind_q;
    logic [63:0] s0_seq_q, s0_old_q, s0_new_q;
    logic [47:0] s0_ts_q;
    logic [15:0] s0_locate_q;
    logic [31:0] s0_qty_q, s0_price_q;
    logic        s0_side_q, s0_contract_q, s0_cross_q;
    logic [8:0]  s0_primary_q, s0_secondary_q;

    // ---- S1: event + registered row(s), compare/compute ----
    logic        s1_valid_q;
    logic [2:0]  s1_kind_q;
    logic [63:0] s1_seq_q, s1_old_q, s1_new_q;
    logic [47:0] s1_ts_q;
    logic [15:0] s1_locate_q;
    logic [31:0] s1_qty_q, s1_price_q;
    logic        s1_side_q, s1_contract_q, s1_cross_q;
    logic [8:0]  s1_primary_q, s1_secondary_q;
    // Cross-set REPLACE only: primary row copied aside while ram_rd_q holds
    // the secondary row. Non-cross: primary row is ram_rd_q itself.
    logic [ROW_BITS-1:0] s1_primary_row_q;
    logic [1:0]  s1_primary_valid_q;

    // ---- S2: validated atomic write plan (or error plan) ----
    logic        s2_valid_q, s2_error_q, s2_cross_q, s2_old_way_q;
    logic [3:0]  s2_error_code_q;
    logic [ROW_BITS-1:0] s2_row_q;
    logic [1:0]  s2_valid_bits_q;
    logic [47:0] s2_next_bid_q, s2_next_ask_q;
    logic [63:0] s2_seq_q;
    logic [47:0] s2_ts_q;
    logic [8:0]  s2_primary_q, s2_secondary_q;

    // ---- Committed state and outputs ----
    logic [47:0] bid_total_q, ask_total_q;
    logic book_valid_q, recovery_q, upstream_pending_q;
    logic commit_valid_q, error_valid_q;
    logic [3:0] error_code_q;
    logic [63:0] commit_sequence_q;
    logic [47:0] commit_timestamp_q, commit_bid_q, commit_ask_q;
    logic [15:0] accepted_stock_locate_q;

    // ---- Debug lookup capture ----
    logic debug_armed_q;
    logic [63:0] debug_reference_q;

    function automatic logic [8:0] order_hash(input logic [63:0] order_ref);
        order_hash = order_ref[8:0] ^ order_ref[17:9] ^ order_ref[26:18] ^
                     order_ref[35:27] ^ order_ref[44:36] ^ order_ref[53:45] ^
                     order_ref[62:54] ^ {8'b0, order_ref[63]};
    endfunction

    function automatic logic event_fields_valid(
        input logic [2:0] kind, input logic [7:0] source,
        input logic old_v, input logic new_v, input logic qty_v,
        input logic price_v, input logic side_v, input logic [31:0] qty
    );
        case (kind)
            3'd0: event_fields_valid = ((source == 8'h41) || (source == 8'h46)) &&
                !old_v && new_v && qty_v && price_v && side_v && (qty != 0);
            3'd1: event_fields_valid = source == 8'h45 && old_v && !new_v && qty_v && !price_v && !side_v && qty != 0;
            3'd2: event_fields_valid = source == 8'h43 && old_v && !new_v && qty_v && !price_v && !side_v && qty != 0;
            3'd3: event_fields_valid = source == 8'h58 && old_v && !new_v && qty_v && !price_v && !side_v && qty != 0;
            3'd4: event_fields_valid = source == 8'h44 && old_v && !new_v && !qty_v && !price_v && !side_v;
            3'd5: event_fields_valid = source == 8'h55 && old_v && new_v && qty_v && price_v && !side_v && qty != 0;
            default: event_fields_valid = 1'b0;
        endcase
    endfunction

    function automatic logic [63:0] row_reference(input logic [ROW_BITS-1:0] row, input integer way);
        row_reference = 64'(row >> (way * 129 + 65));
    endfunction
    function automatic logic [31:0] row_price(input logic [ROW_BITS-1:0] row, input integer way);
        row_price = 32'(row >> (way * 129 + 33));
    endfunction
    function automatic logic [31:0] row_quantity(input logic [ROW_BITS-1:0] row, input integer way);
        row_quantity = 32'(row >> (way * 129 + 1));
    endfunction
    function automatic logic row_side(input logic [ROW_BITS-1:0] row, input integer way);
        row_side = 1'(row >> (way * 129));
    endfunction
    function automatic logic [128:0] make_entry(
        input logic [63:0] ref_value, input logic [31:0] price_value,
        input logic [31:0] qty_value, input logic side_value
    );
        make_entry = {ref_value, price_value, qty_value, side_value};
    endfunction

    // Set-overlap scoreboard: does the S0 event touch any set an older
    // in-flight event touches? Conservative on error plans (they write
    // nothing, but the younger event is squashed behind them anyway).
    function automatic logic sets_overlap(
        input logic [8:0] a_primary, input logic a_cross, input logic [8:0] a_secondary,
        input logic [8:0] b_primary, input logic b_cross, input logic [8:0] b_secondary
    );
        sets_overlap = (a_primary == b_primary) ||
                       (b_cross && a_primary == b_secondary) ||
                       (a_cross && a_secondary == b_primary) ||
                       (a_cross && b_cross && a_secondary == b_secondary);
    endfunction

    logic [8:0] old_input_hash, new_input_hash, debug_hash_comb;
    assign old_input_hash = order_hash(old_order_reference);
    assign new_input_hash = order_hash(new_order_reference);
    assign debug_hash_comb = order_hash(debug_reference);

    // ---- Pipeline advance / hazard control (registered state only) ----
    logic s2_advance, s2_error_commit, s1_advance, hazard_block, s0_issue;
    logic s0_to_s1, s0_primary_issue, pipe_empty, debug_capture;
    logic [8:0] rd_addr;

    assign s2_advance = s2_valid_q && (s2_error_q ?
                        (!error_valid_q || error_ready) :
                        (!commit_valid_q || commit_ready));
    assign s2_error_commit = s2_advance && s2_error_q;
    assign s1_advance = s1_valid_q && (!s2_valid_q || s2_advance) &&
                        !s2_error_commit;
    assign hazard_block = s0_valid_q &&
        ((s1_valid_q && sets_overlap(s0_primary_q, s0_cross_q, s0_secondary_q,
                                     s1_primary_q, s1_cross_q, s1_secondary_q)) ||
         (s2_valid_q && sets_overlap(s0_primary_q, s0_cross_q, s0_secondary_q,
                                     s2_primary_q, s2_cross_q, s2_secondary_q)));
    // Any S0 read overwrites ram_rd_q, which is S1's row storage, so issue
    // requires S1 empty or advancing this cycle.
    assign s0_issue = s0_valid_q && !hazard_block && !s2_error_commit &&
                      (!s1_valid_q || s1_advance);
    assign s0_primary_issue = s0_issue && s0_cross_q && !s0_phase_q;
    assign s0_to_s1 = s0_issue && !s0_primary_issue;
    assign pipe_empty = !s0_valid_q && !s1_valid_q && !s2_valid_q;
    assign debug_capture = pipe_empty && !rst && !rearm;
    assign rd_addr = s0_issue ? (s0_phase_q ? s0_secondary_q : s0_primary_q)
                              : debug_hash_comb;

    assign event_ready = (!s0_valid_q || s0_to_s1) && book_valid_q &&
                         !recovery_q && !upstream_recovery_required &&
                         !(s2_valid_q && s2_error_q) && !rst && !rearm;
    assign pipeline_busy = !pipe_empty;
    assign hazard_stall = hazard_block && (!s1_valid_q || s1_advance);

    assign commit_valid = commit_valid_q;
    assign commit_mold_sequence = commit_sequence_q;
    assign commit_itch_timestamp = commit_timestamp_q;
    assign commit_bid_total = commit_bid_q;
    assign commit_ask_total = commit_ask_q;
    assign book_valid = book_valid_q;
    assign recovery_required = recovery_q;
    assign bid_total = bid_total_q;
    assign ask_total = ask_total_q;
    assign error_valid = error_valid_q;
    assign error_code = error_code_q;
    assign last_accepted_stock_locate = accepted_stock_locate_q;
    assign debug_set_index = debug_hash_comb;

    // Debug result from the captured synchronous read, idle pipeline only.
    logic debug_match0, debug_match1;
    assign debug_match0 = rd_valid_q[0] &&
                          row_reference(ram_rd_q, 0) == debug_reference_q;
    assign debug_match1 = rd_valid_q[1] &&
                          row_reference(ram_rd_q, 1) == debug_reference_q;
    always_comb begin
        debug_found = 1'b0;
        debug_price = 32'd0;
        debug_remaining_quantity = 32'd0;
        debug_side = 1'b0;
        debug_way = 1'b0;
        if (pipe_empty && debug_armed_q) begin
            if (debug_match0) begin
                debug_found = 1'b1;
                debug_price = row_price(ram_rd_q, 0);
                debug_remaining_quantity = row_quantity(ram_rd_q, 0);
                debug_side = row_side(ram_rd_q, 0);
            end else if (debug_match1) begin
                debug_found = 1'b1;
                debug_price = row_price(ram_rd_q, 1);
                debug_remaining_quantity = row_quantity(ram_rd_q, 1);
                debug_side = row_side(ram_rd_q, 1);
                debug_way = 1'b1;
            end
        end
    end

    // ---- S1 compare/compute from registered rows ----
    logic [ROW_BITS-1:0] primary_row, candidate_row, replacement_row;
    logic [1:0] primary_valid, candidate_valid, replacement_valid;
    logic old_found, new_found, old_side;
    logic [31:0] old_remaining, new_remaining;
    integer old_way, free_way;
    logic eval_error;
    logic [3:0] eval_error_code;
    logic [47:0] base_bid, base_ask, next_bid_total, next_ask_total;
    logic signed [48:0] aggregate_candidate, aggregate_delta;
    logic aggregate_on_bid;

    always_comb begin
        primary_row = s1_cross_q ? s1_primary_row_q : ram_rd_q;
        primary_valid = s1_cross_q ? s1_primary_valid_q : rd_valid_q;
        candidate_row = s1_cross_q ? ram_rd_q : primary_row;
        candidate_valid = s1_cross_q ? rd_valid_q : primary_valid;

        old_found = 1'b0;
        new_found = 1'b0;
        old_way = -1;
        free_way = -1;
        old_remaining = 32'd0;
        old_side = 1'b0;
        for (integer way = 0; way < 2; way = way + 1) begin
            if (primary_valid[way] &&
                row_reference(primary_row, way) == s1_old_q) begin
                old_found = 1'b1;
                old_way = way;
                old_remaining = row_quantity(primary_row, way);
                old_side = row_side(primary_row, way);
            end
            if (candidate_valid[way] &&
                row_reference(candidate_row, way) == s1_new_q)
                new_found = 1'b1;
            if (!candidate_valid[way] && free_way == -1)
                free_way = way;
        end

        // Aggregate forwarding: a successful S2 plan ahead of S1 has not
        // yet updated the committed totals.
        base_bid = (s2_valid_q && !s2_error_q) ? s2_next_bid_q : bid_total_q;
        base_ask = (s2_valid_q && !s2_error_q) ? s2_next_ask_q : ask_total_q;

        eval_error = 1'b0;
        eval_error_code = ERR_EVENT_CONTRACT;
        next_bid_total = base_bid;
        next_ask_total = base_ask;
        aggregate_candidate = 49'sd0;
        aggregate_delta = 49'sd0;
        aggregate_on_bid = 1'b0;
        new_remaining = 32'd0;
        replacement_row = candidate_row;
        replacement_valid = candidate_valid;

        if (!s1_contract_q) begin
            eval_error = 1'b1;
            eval_error_code = ERR_EVENT_CONTRACT;
        end else begin
            case (s1_kind_q)
                3'd0: begin // ADD (A/F)
                    if (new_found) begin
                        eval_error = 1'b1;
                        eval_error_code = ERR_DUPLICATE_REFERENCE;
                    end else if (free_way == -1) begin
                        eval_error = 1'b1;
                        eval_error_code = ERR_COLLISION_CAPACITY;
                    end else begin
                        aggregate_delta = $signed({17'b0, s1_qty_q});
                        aggregate_on_bid = s1_side_q == 1'b0;
                    end
                end
                3'd1, 3'd2, 3'd3, 3'd4: begin // EXECUTE / WITH_PRICE / CANCEL / DELETE
                    if (!old_found) begin
                        eval_error = 1'b1;
                        eval_error_code = ERR_UNKNOWN_REFERENCE;
                    end else if (s1_kind_q != 3'd4 && s1_qty_q > old_remaining) begin
                        eval_error = 1'b1;
                        eval_error_code = s1_kind_q == 3'd3 ?
                                          ERR_OVER_CANCEL : ERR_OVER_EXECUTE;
                    end else begin
                        aggregate_delta = s1_kind_q == 3'd4 ?
                            -$signed({17'b0, old_remaining}) :
                            -$signed({17'b0, s1_qty_q});
                        aggregate_on_bid = old_side == 1'b0;
                        new_remaining = s1_kind_q == 3'd4 ? 32'd0 :
                                        old_remaining - s1_qty_q;
                    end
                end
                3'd5: begin // REPLACE (U)
                    if (!old_found) begin
                        eval_error = 1'b1;
                        eval_error_code = ERR_UNKNOWN_REFERENCE;
                    end else if (new_found && s1_new_q != s1_old_q) begin
                        eval_error = 1'b1;
                        eval_error_code = ERR_NEW_REFERENCE_CONFLICT;
                    end else if (free_way == -1 &&
                                 !(s1_primary_q == s1_secondary_q && old_way >= 0)) begin
                        eval_error = 1'b1;
                        eval_error_code = ERR_COLLISION_CAPACITY;
                    end else begin
                        aggregate_delta = $signed({17'b0, s1_qty_q}) -
                                          $signed({17'b0, old_remaining});
                        aggregate_on_bid = old_side == 1'b0;
                    end
                end
                default: begin
                    eval_error = 1'b1;
                    eval_error_code = ERR_EVENT_CONTRACT;
                end
            endcase
        end

        if (!eval_error) begin
            aggregate_candidate =
                $signed({1'b0, aggregate_on_bid ? base_bid : base_ask}) +
                aggregate_delta;
            if (aggregate_candidate < 0 ||
                aggregate_candidate > 49'sh0FFFFFFFFFFFF) begin
                eval_error = 1'b1;
                eval_error_code = ERR_AGGREGATE_RANGE;
            end else if (aggregate_on_bid)
                next_bid_total = aggregate_candidate[47:0];
            else
                next_ask_total = aggregate_candidate[47:0];
        end

        if (!eval_error) begin
            case (s1_kind_q)
                3'd0: begin
                    if (free_way == 0)
                        replacement_row[128:0] = make_entry(
                            s1_new_q, s1_price_q, s1_qty_q, s1_side_q);
                    else
                        replacement_row[257:129] = make_entry(
                            s1_new_q, s1_price_q, s1_qty_q, s1_side_q);
                    replacement_valid[free_way] = 1'b1;
                end
                3'd1, 3'd2, 3'd3, 3'd4: begin
                    if (new_remaining == 0)
                        replacement_valid[old_way] = 1'b0;
                    else if (old_way == 0)
                        replacement_row[128:0] = make_entry(
                            s1_old_q, row_price(primary_row, 0),
                            new_remaining, old_side);
                    else
                        replacement_row[257:129] = make_entry(
                            s1_old_q, row_price(primary_row, 1),
                            new_remaining, old_side);
                end
                3'd5: begin
                    if (!s1_cross_q)
                        free_way = old_way;  // reuse vacated way (full set too)
                    // Same-set: removal and insertion in one row image.
                    // Cross-set: destination row image here; the old way's
                    // valid bit is cleared in the same S2 commit cycle.
                    if (!s1_cross_q)
                        replacement_valid[old_way] = 1'b0;
                    if (free_way == 0)
                        replacement_row[128:0] = make_entry(
                            s1_new_q, s1_price_q, s1_qty_q, old_side);
                    else
                        replacement_row[257:129] = make_entry(
                            s1_new_q, s1_price_q, s1_qty_q, old_side);
                    replacement_valid[free_way] = 1'b1;
                end
                default: begin end
            endcase
        end
    end

    logic upstream_error_emit;
    assign upstream_error_emit = upstream_pending_q && pipe_empty &&
                                 (!error_valid_q || error_ready);

    always_ff @(posedge clk) begin
        if (rst || rearm) begin
            s0_valid_q <= 1'b0;
            s0_phase_q <= 1'b0;
            s1_valid_q <= 1'b0;
            s2_valid_q <= 1'b0;
            s2_error_q <= 1'b0;
            bid_total_q <= 48'd0;
            ask_total_q <= 48'd0;
            book_valid_q <= 1'b1;
            recovery_q <= 1'b0;
            upstream_pending_q <= 1'b0;
            commit_valid_q <= 1'b0;
            error_valid_q <= 1'b0;
            error_code_q <= ERR_EVENT_CONTRACT;
            commit_sequence_q <= 64'd0;
            commit_timestamp_q <= 48'd0;
            commit_bid_q <= 48'd0;
            commit_ask_q <= 48'd0;
            accepted_stock_locate_q <= 16'd0;
            debug_armed_q <= 1'b0;
            debug_reference_q <= 64'd0;
            ram_rd_q <= '0;
            rd_valid_q <= 2'b0;
            for (integer set_index = 0; set_index < NUM_SETS;
                 set_index = set_index + 1)
                order_valid_mem[set_index] <= 2'b0;
        end else begin
            // Synchronous read port (S0 issue or idle debug capture).
            if (s0_issue || debug_capture) begin
                ram_rd_q <= order_row_mem[rd_addr[SET_BITS-1:0]];
                rd_valid_q <= order_valid_mem[rd_addr[SET_BITS-1:0]];
            end
            if (debug_capture) begin
                debug_armed_q <= 1'b1;
                debug_reference_q <= debug_reference;
            end else if (!pipe_empty) begin
                debug_armed_q <= 1'b0;
            end

            // Output register handshakes (loads below take priority).
            if (commit_valid_q && commit_ready) commit_valid_q <= 1'b0;
            if (error_valid_q && error_ready) error_valid_q <= 1'b0;

            // S2 commit: the single atomic state-transition point.
            if (s2_advance) begin
                s2_valid_q <= 1'b0;
                if (s2_error_q) begin
                    error_valid_q <= 1'b1;
                    error_code_q <= s2_error_code_q;
                    book_valid_q <= 1'b0;
                    recovery_q <= 1'b1;
                    upstream_pending_q <= 1'b0;
                end else begin
                    if (s2_cross_q) begin
                        order_row_mem[s2_secondary_q[SET_BITS-1:0]] <= s2_row_q;
                        order_valid_mem[s2_secondary_q[SET_BITS-1:0]] <=
                            s2_valid_bits_q;
                        order_valid_mem[s2_primary_q[SET_BITS-1:0]][s2_old_way_q]
                            <= 1'b0;
                    end else begin
                        order_row_mem[s2_primary_q[SET_BITS-1:0]] <= s2_row_q;
                        order_valid_mem[s2_primary_q[SET_BITS-1:0]] <=
                            s2_valid_bits_q;
                    end
                    bid_total_q <= s2_next_bid_q;
                    ask_total_q <= s2_next_ask_q;
                    commit_sequence_q <= s2_seq_q;
                    commit_timestamp_q <= s2_ts_q;
                    commit_bid_q <= s2_next_bid_q;
                    commit_ask_q <= s2_next_ask_q;
                    commit_valid_q <= 1'b1;
                end
            end

            // S1 -> S2: register the validated plan (or error plan).
            if (s1_advance) begin
                s2_valid_q <= 1'b1;
                s2_error_q <= eval_error;
                s2_error_code_q <= eval_error_code;
                s2_row_q <= replacement_row;
                s2_valid_bits_q <= replacement_valid;
                s2_next_bid_q <= next_bid_total;
                s2_next_ask_q <= next_ask_total;
                s2_seq_q <= s1_seq_q;
                s2_ts_q <= s1_ts_q;
                s2_primary_q <= s1_primary_q;
                s2_secondary_q <= s1_secondary_q;
                s2_cross_q <= s1_cross_q;
                s2_old_way_q <= old_way[0];
                s1_valid_q <= 1'b0;
            end else if (s2_error_commit) begin
                s1_valid_q <= 1'b0; // squash younger event behind the error
            end

            // S0 -> S1 (row data arrives via ram_rd_q / rd_valid_q).
            if (s0_to_s1) begin
                s1_valid_q <= 1'b1;
                s1_kind_q <= s0_kind_q;
                s1_seq_q <= s0_seq_q;
                s1_ts_q <= s0_ts_q;
                s1_locate_q <= s0_locate_q;
                s1_old_q <= s0_old_q;
                s1_new_q <= s0_new_q;
                s1_qty_q <= s0_qty_q;
                s1_price_q <= s0_price_q;
                s1_side_q <= s0_side_q;
                s1_contract_q <= s0_contract_q;
                s1_cross_q <= s0_cross_q;
                s1_primary_q <= s0_primary_q;
                s1_secondary_q <= s0_secondary_q;
                if (s0_cross_q) begin
                    // ram_rd_q currently holds the primary row; copy it
                    // aside as the secondary read lands in ram_rd_q.
                    s1_primary_row_q <= ram_rd_q;
                    s1_primary_valid_q <= rd_valid_q;
                end
                s0_valid_q <= 1'b0;
                s0_phase_q <= 1'b0;
            end else if (s0_primary_issue) begin
                s0_phase_q <= 1'b1;
            end else if (s2_error_commit) begin
                s0_valid_q <= 1'b0; // squash
                s0_phase_q <= 1'b0;
            end

            // Accept into S0 (flush on error commit wins over accept).
            if (event_valid && event_ready && !s2_error_commit) begin
                s0_valid_q <= 1'b1;
                s0_phase_q <= 1'b0;
                s0_kind_q <= event_kind;
                s0_seq_q <= mold_sequence;
                s0_ts_q <= itch_timestamp;
                s0_locate_q <= stock_locate;
                s0_old_q <= old_order_reference;
                s0_new_q <= new_order_reference;
                s0_qty_q <= quantity;
                s0_price_q <= price;
                s0_side_q <= side;
                s0_contract_q <= event_fields_valid(
                    event_kind, source_type, old_reference_valid,
                    new_reference_valid, quantity_valid, price_valid,
                    side_valid, quantity);
                s0_primary_q <= event_kind == 3'd0 ? new_input_hash
                                                   : old_input_hash;
                s0_secondary_q <= new_input_hash;
                s0_cross_q <= event_kind == 3'd5 &&
                    old_input_hash[SET_BITS-1:0] !=
                    new_input_hash[SET_BITS-1:0];
                accepted_stock_locate_q <= stock_locate;
            end

            // Upstream fatal: latch quarantine at once, drain the accepted
            // prefix, then emit one upstream error. An in-flight eval error
            // committing this cycle wins (handled above; do not re-pend).
            if (upstream_recovery_required && !recovery_q &&
                !s2_error_commit) begin
                recovery_q <= 1'b1;
                book_valid_q <= 1'b0;
                upstream_pending_q <= 1'b1;
            end else if (upstream_error_emit && !s2_error_commit) begin
                error_valid_q <= 1'b1;
                error_code_q <= ERR_UPSTREAM_FATAL;
                upstream_pending_q <= 1'b0;
            end
        end
    end
endmodule
