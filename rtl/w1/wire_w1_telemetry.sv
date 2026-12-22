// WIRE-035: W2 embedded telemetry. Passive, parameterised counter /
// timestamp / latency-histogram block with an atomic snapshot register
// read port. No output feeds the datapath: functional behaviour is
// bit-identical with enable=0 or 1 (acceptance gate in tb/w1_telemetry).
//
// Counters saturate at 2**COUNTER_W-1; saturation_flags bit i is sticky
// once counter i has saturated (bit order = snapshot map order below,
// counters only). Latency is event-accept -> commit-handshake cycles,
// matched in order through a 16-entry timestamp queue; an error
// handshake flushes the queue (epoch end: squashed/uncommitted events
// produce no sample). Queue overflow drops the sample and increments
// latency_queue_overflow; it never backpressures. Histogram bins are
// <=4, <=8, <=16, <=32, <=64, <=128, <=256, >256 cycles; consecutive
// same-bin updates are ordinary counter increments. Timestamp is a
// 48-bit cycle counter in this clock domain only (no ns claim).
// rst clears everything including epoch/timestamp. rearm clears
// counters/histogram/queue, preserves epoch and timestamp. enable=0
// freezes counters and timestamp (snapshot still readable).
//
// Snapshot map (snap_addr -> snap_data, shadow copy, epoch in [0]):
//  0 epoch            1 timestamp[31:0]   2 timestamp[47:32]
//  3 rx_beats         4 rx_frames         5 rx_stall_cycles
//  6 events_accepted  7 event_stall_cycles
//  8 commits          9 decisions        10 decision_stall_cycles
// 11 errors          12 reject_cycles    13 hazard_stall_cycles
// 14 pipeline_busy_cycles
// 15 fifo_occupancy  16 fifo_high_water
// 17 latency_samples 18 latency_min (0 if none) 19 latency_max
// 20 latency_sum[31:0] 21 latency_sum[47:32]
// 22 latency_queue_overflow 23 saturation_flags
// 24..31 histogram bins 0..7
module wire_w1_telemetry #(
    parameter integer COUNTER_W = 32,
    parameter integer LAT_QUEUE_DEPTH = 16
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        rearm,
    input  logic        enable,

    // Passive event taps (pulses / levels, sampled on clk).
    input  logic        rx_accept,
    input  logic        rx_frame_accept,
    input  logic        rx_stall,
    input  logic        event_accept,
    input  logic        event_stall,
    input  logic        commit_hs,
    input  logic        decision_hs,
    input  logic        decision_stall,
    input  logic        error_hs,
    input  logic        reject_cycle,
    input  logic        hazard_stall,
    input  logic        pipeline_busy,
    input  logic [3:0]  fifo_occupancy,
    input  logic [3:0]  fifo_high_water,

    // Snapshot control / register read port.
    input  logic        snap_req,
    input  logic [5:0]  snap_addr,
    output logic [31:0] snap_data,
    output logic [31:0] epoch,
    output logic        snap_valid
);
    localparam integer NCOUNT = 12;  // saturating event counters
    // Counter indices.
    localparam integer C_RX_BEATS = 0, C_RX_FRAMES = 1, C_RX_STALL = 2,
                       C_EVENTS = 3, C_EVENT_STALL = 4, C_COMMITS = 5,
                       C_DECISIONS = 6, C_DEC_STALL = 7, C_ERRORS = 8,
                       C_REJECTS = 9, C_HAZARD = 10, C_BUSY = 11;

    logic [47:0] timestamp_q;
    logic [COUNTER_W-1:0] count_q [NCOUNT];
    logic [COUNTER_W-1:0] hist_q [8];
    logic [COUNTER_W-1:0] lat_samples_q, lat_overflow_q;
    logic [31:0] lat_min_q, lat_max_q;
    logic [47:0] lat_sum_q;
    logic [NCOUNT+9-1:0] sat_flags_q;  // counters + hist(8) + samples

    // Latency timestamp queue (circular, in-order matching).
    localparam integer QAW = $clog2(LAT_QUEUE_DEPTH);
    logic [47:0] lat_queue_q [LAT_QUEUE_DEPTH];
    logic [QAW-1:0] lat_head_q, lat_tail_q;
    logic [QAW:0] lat_occ_q;

    // Shadow snapshot.
    logic [31:0] snap_epoch_q;
    logic [47:0] snap_timestamp_q;
    logic [COUNTER_W-1:0] snap_count_q [NCOUNT];
    logic [COUNTER_W-1:0] snap_hist_q [8];
    logic [COUNTER_W-1:0] snap_lat_samples_q, snap_lat_overflow_q;
    logic [31:0] snap_lat_min_q, snap_lat_max_q;
    logic [47:0] snap_lat_sum_q;
    logic [NCOUNT+9-1:0] snap_sat_flags_q;
    logic [3:0] snap_occ_q, snap_hw_q;
    logic snap_valid_q;

    assign epoch = snap_epoch_q;
    assign snap_valid = snap_valid_q;

    function automatic logic [2:0] hist_bin(input logic [47:0] lat);
        if (lat <= 48'd4)        hist_bin = 3'd0;
        else if (lat <= 48'd8)   hist_bin = 3'd1;
        else if (lat <= 48'd16)  hist_bin = 3'd2;
        else if (lat <= 48'd32)  hist_bin = 3'd3;
        else if (lat <= 48'd64)  hist_bin = 3'd4;
        else if (lat <= 48'd128) hist_bin = 3'd5;
        else if (lat <= 48'd256) hist_bin = 3'd6;
        else                     hist_bin = 3'd7;
    endfunction

    logic [NCOUNT-1:0] inc;
    assign inc[C_RX_BEATS]    = rx_accept;
    assign inc[C_RX_FRAMES]   = rx_frame_accept;
    assign inc[C_RX_STALL]    = rx_stall;
    assign inc[C_EVENTS]      = event_accept;
    assign inc[C_EVENT_STALL] = event_stall;
    assign inc[C_COMMITS]     = commit_hs;
    assign inc[C_DECISIONS]   = decision_hs;
    assign inc[C_DEC_STALL]   = decision_stall;
    assign inc[C_ERRORS]      = error_hs;
    assign inc[C_REJECTS]     = reject_cycle;
    assign inc[C_HAZARD]      = hazard_stall;
    assign inc[C_BUSY]        = pipeline_busy;

    // Latency sample completing this cycle.
    logic lat_sample;
    logic [47:0] lat_value;
    assign lat_sample = enable && commit_hs && (lat_occ_q != 0);
    assign lat_value = timestamp_q - lat_queue_q[lat_head_q];

    integer i;
    always_ff @(posedge clk) begin
        if (rst) begin
            timestamp_q <= '0;
            for (i = 0; i < NCOUNT; i++) count_q[i] <= '0;
            for (i = 0; i < 8; i++) hist_q[i] <= '0;
            lat_samples_q <= '0;
            lat_overflow_q <= '0;
            lat_min_q <= '1;
            lat_max_q <= '0;
            lat_sum_q <= '0;
            sat_flags_q <= '0;
            lat_head_q <= '0;
            lat_tail_q <= '0;
            lat_occ_q <= '0;
            snap_epoch_q <= '0;
            snap_timestamp_q <= '0;
            for (i = 0; i < NCOUNT; i++) snap_count_q[i] <= '0;
            for (i = 0; i < 8; i++) snap_hist_q[i] <= '0;
            snap_lat_samples_q <= '0;
            snap_lat_overflow_q <= '0;
            snap_lat_min_q <= '0;
            snap_lat_max_q <= '0;
            snap_lat_sum_q <= '0;
            snap_sat_flags_q <= '0;
            snap_occ_q <= '0;
            snap_hw_q <= '0;
            snap_valid_q <= 1'b0;
        end else if (rearm) begin
            // New epoch of traffic: counters clear, epoch/timestamp run on.
            for (i = 0; i < NCOUNT; i++) count_q[i] <= '0;
            for (i = 0; i < 8; i++) hist_q[i] <= '0;
            lat_samples_q <= '0;
            lat_overflow_q <= '0;
            lat_min_q <= '1;
            lat_max_q <= '0;
            lat_sum_q <= '0;
            sat_flags_q <= '0;
            lat_head_q <= '0;
            lat_tail_q <= '0;
            lat_occ_q <= '0;
            if (enable) timestamp_q <= timestamp_q + 48'd1;
            if (snap_req) begin
                snap_epoch_q <= snap_epoch_q + 32'd1;
                snap_timestamp_q <= timestamp_q;
                for (i = 0; i < NCOUNT; i++) snap_count_q[i] <= '0;
                for (i = 0; i < 8; i++) snap_hist_q[i] <= '0;
                snap_lat_samples_q <= '0;
                snap_lat_overflow_q <= '0;
                snap_lat_min_q <= '0;
                snap_lat_max_q <= '0;
                snap_lat_sum_q <= '0;
                snap_sat_flags_q <= '0;
                snap_occ_q <= fifo_occupancy;
                snap_hw_q <= fifo_high_water;
                snap_valid_q <= 1'b1;
            end
        end else begin
            if (enable) begin
                timestamp_q <= timestamp_q + 48'd1;
                for (i = 0; i < NCOUNT; i++) begin
                    if (inc[i]) begin
                        if (count_q[i] == {COUNTER_W{1'b1}})
                            sat_flags_q[i] <= 1'b1;
                        else
                            count_q[i] <= count_q[i] + 1'b1;
                    end
                end
                // Latency queue push/pop/flush.
                if (error_hs) begin
                    lat_head_q <= '0;
                    lat_tail_q <= '0;
                    lat_occ_q <= '0;
                end else begin
                    case ({event_accept, commit_hs && (lat_occ_q != 0)})
                        2'b10: begin
                            if (lat_occ_q == LAT_QUEUE_DEPTH[QAW:0]) begin
                                if (lat_overflow_q != {COUNTER_W{1'b1}})
                                    lat_overflow_q <= lat_overflow_q + 1'b1;
                                else
                                    sat_flags_q[NCOUNT+8] <= 1'b1;
                            end else begin
                                lat_queue_q[lat_tail_q] <= timestamp_q;
                                lat_tail_q <= lat_tail_q + 1'b1;
                                lat_occ_q <= lat_occ_q + 1'b1;
                            end
                        end
                        2'b01: begin
                            lat_head_q <= lat_head_q + 1'b1;
                            lat_occ_q <= lat_occ_q - 1'b1;
                        end
                        2'b11: begin
                            lat_queue_q[lat_tail_q] <= timestamp_q;
                            lat_tail_q <= lat_tail_q + 1'b1;
                            lat_head_q <= lat_head_q + 1'b1;
                        end
                        default: ;
                    endcase
                end
                if (lat_sample) begin
                    if (lat_samples_q == {COUNTER_W{1'b1}})
                        sat_flags_q[NCOUNT+8] <= 1'b1;
                    else
                        lat_samples_q <= lat_samples_q + 1'b1;
                    if (hist_q[hist_bin(lat_value)] == {COUNTER_W{1'b1}})
                        sat_flags_q[NCOUNT + 32'(hist_bin(lat_value))] <= 1'b1;
                    else
                        hist_q[hist_bin(lat_value)] <=
                            hist_q[hist_bin(lat_value)] + 1'b1;
                    if (lat_value[31:0] < lat_min_q)
                        lat_min_q <= lat_value[31:0];
                    if (lat_value[31:0] > lat_max_q)
                        lat_max_q <= lat_value[31:0];
                    lat_sum_q <= lat_sum_q + lat_value;
                end
            end
            if (snap_req) begin
                // Atomic shadow copy of pre-increment values this cycle;
                // documented epoch boundary is the snap_req cycle.
                snap_epoch_q <= snap_epoch_q + 32'd1;
                snap_timestamp_q <= timestamp_q;
                for (i = 0; i < NCOUNT; i++) snap_count_q[i] <= count_q[i];
                for (i = 0; i < 8; i++) snap_hist_q[i] <= hist_q[i];
                snap_lat_samples_q <= lat_samples_q;
                snap_lat_overflow_q <= lat_overflow_q;
                snap_lat_min_q <= (lat_samples_q == 0) ? 32'd0 : lat_min_q;
                snap_lat_max_q <= lat_max_q;
                snap_lat_sum_q <= lat_sum_q;
                snap_sat_flags_q <= sat_flags_q;
                snap_occ_q <= fifo_occupancy;
                snap_hw_q <= fifo_high_water;
                snap_valid_q <= 1'b1;
            end
        end
    end

    always_comb begin
        snap_data = 32'd0;
        case (snap_addr)
            6'd0:  snap_data = snap_epoch_q;
            6'd1:  snap_data = snap_timestamp_q[31:0];
            6'd2:  snap_data = {16'd0, snap_timestamp_q[47:32]};
            6'd15: snap_data = {28'd0, snap_occ_q};
            6'd16: snap_data = {28'd0, snap_hw_q};
            6'd17: snap_data = 32'(snap_lat_samples_q);
            6'd18: snap_data = snap_lat_min_q;
            6'd19: snap_data = snap_lat_max_q;
            6'd20: snap_data = snap_lat_sum_q[31:0];
            6'd21: snap_data = {16'd0, snap_lat_sum_q[47:32]};
            6'd22: snap_data = 32'(snap_lat_overflow_q);
            6'd23: snap_data = 32'(snap_sat_flags_q);
            default: begin
                if (snap_addr >= 6'd3 && snap_addr <= 6'd14)
                    snap_data = 32'(snap_count_q[4'(snap_addr - 6'd3)]);
                else if (snap_addr >= 6'd24 && snap_addr <= 6'd31)
                    snap_data = 32'(snap_hist_q[3'(snap_addr - 6'd24)]);
            end
        endcase
    end
endmodule
