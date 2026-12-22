// wire_host: replay synthetic frames at a board (or a mock) and check the
// decision records that come back against the expected ones.
//
// Expected decisions come from the existing C++ oracle in ../cpp (same code
// as w2d_checker), or from an --expected log file. Captured records are
// written in the WIRE_RTL_LOG_V1 format, so w2d_checker compare can re-check
// a capture offline.
//
// Transports:
//   mock  in-process loopback. The "DUT" is the oracle itself, so this only
//         proves the host plumbing (parse, send, capture, compare, report).
//         It is not board evidence.
//   udp   send each frame's UDP payload (MoldUDP64) to --host:--port; the
//         board is expected to reply with one text datagram per decision:
//           DECISION action=BUY mold_sequence=N itch_timestamp=N imbalance=N
//         and optionally a final STATE line (same fields as the RTL log).
//         The OS builds the Ethernet/IP/UDP headers, so the board config
//         (cfg_destination_ipv4/port) must match the address we send to.
//
// serve-mock is a tiny UDP stand-in for the board, for loopback testing the
// udp transport without hardware. It replies with the oracle's decisions.
#include "../cpp/checker.hpp"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include <chrono>
#include <cerrno>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <optional>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace {

struct Options {
    std::string replay_path;
    std::string transport = "mock";
    std::string host = "127.0.0.1";
    int port = 0;         // board UDP port (udp transport / serve-mock bind)
    int listen_port = 0;  // local port for decision replies; 0 = ephemeral
    std::string capture_path;
    std::string expected_path;
    int pace_us = 0;      // gap between frames; the core is slow, pace it
    int timeout_ms = 2000;
    bool mock_corrupt = false;  // negative control for tests
};

struct Counters {
    size_t frames_sent = 0;
    size_t bytes_sent = 0;
    size_t records_received = 0;
    size_t mismatches = 0;
};

std::string decision_line(const w2d::Decision& d) {
    std::ostringstream out;
    out << "DECISION action=" << d.action << " mold_sequence=" << d.mold_sequence
        << " itch_timestamp=" << d.itch_timestamp << " imbalance=" << d.imbalance
        << " cycle=" << d.cycle;
    return out.str();
}

// Parse one DECISION/STATE text record (board reply datagram).
bool parse_record(const std::string& text, w2d::ActualLog& log) {
    std::istringstream row(text);
    std::string command, field;
    row >> command;
    std::map<std::string, std::string> fields;
    while (row >> field) {
        const auto split = field.find('=');
        if (split != std::string::npos)
            fields[field.substr(0, split)] = field.substr(split + 1);
    }
    auto get = [&fields](const char* key) -> std::optional<uint64_t> {
        const auto it = fields.find(key);
        if (it == fields.end()) return std::nullopt;
        return std::stoull(it->second, nullptr, 0);
    };
    if (command == "DECISION") {
        const auto action = fields.find("action");
        const auto seq = get("mold_sequence");
        const auto ts = get("itch_timestamp");
        const auto imb = fields.find("imbalance");
        if (action == fields.end() || !seq || !ts || imb == fields.end()) return false;
        log.decisions.push_back({action->second, *seq, *ts,
                                 static_cast<int64_t>(std::stoll(imb->second)), 0,
                                 get("cycle").value_or(0)});
        return true;
    }
    if (command == "STATE") {
        log.bid_total = get("bid_total");
        log.ask_total = get("ask_total");
        log.expected_sequence = get("expected_sequence");
        if (const auto q = get("quarantined")) log.quarantined = *q != 0;
        return true;
    }
    return false;
}

// UDP payload of a post-MAC frame: Eth(14) + IPv4(20, no options) + UDP(8).
// Anything else is rejected rather than guessed at.
std::vector<uint8_t> udp_payload(const std::vector<uint8_t>& frame) {
    if (frame.size() < 42 || frame[12] != 0x08 || frame[13] != 0x00 ||
        (frame[14] & 0x0f) != 5 || frame[23] != 17)
        throw std::runtime_error("frame is not plain Eth/IPv4/UDP, cannot extract payload");
    return {frame.begin() + 42, frame.end()};
}

int udp_socket(int bind_port) {
    const int fd = ::socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) throw std::runtime_error(std::string("socket() failed: ") + std::strerror(errno));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(static_cast<uint16_t>(bind_port));
    if (::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        ::close(fd);
        throw std::runtime_error("bind() failed on port " + std::to_string(bind_port));
    }
    return fd;
}

sockaddr_in address(const std::string& host, int port) {
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(port));
    if (::inet_pton(AF_INET, host.c_str(), &addr.sin_addr) != 1)
        throw std::runtime_error("bad IPv4 address: " + host);
    return addr;
}

// Send every frame, then collect decision records until we have as many as
// expected (plus a short grace period for a STATE record) or we time out.
w2d::ActualLog run_udp(const Options& opt, const w2d::Replay& replay,
                       size_t expected_decisions, Counters& counters) {
    const int fd = udp_socket(opt.listen_port);
    const sockaddr_in board = address(opt.host, opt.port);
    for (const auto& frame : replay.frames) {
        const auto payload = udp_payload(frame);
        if (::sendto(fd, payload.data(), payload.size(), 0,
                     reinterpret_cast<const sockaddr*>(&board), sizeof(board)) < 0) {
            ::close(fd);
            throw std::runtime_error(std::string("sendto() failed: ") + std::strerror(errno));
        }
        ++counters.frames_sent;
        counters.bytes_sent += payload.size();
        if (opt.pace_us > 0)
            std::this_thread::sleep_for(std::chrono::microseconds(opt.pace_us));
    }
    // Tell a mock server we are done; a real board just ignores this payload
    // (it is not a valid MoldUDP64 packet for the configured session).
    const char end[] = "END";
    ::sendto(fd, end, sizeof(end) - 1, 0,
             reinterpret_cast<const sockaddr*>(&board), sizeof(board));

    w2d::ActualLog log;
    const auto deadline = std::chrono::steady_clock::now() +
                          std::chrono::milliseconds(opt.timeout_ms);
    while (std::chrono::steady_clock::now() < deadline) {
        if (log.decisions.size() >= expected_decisions && log.bid_total) break;
        timeval tv{0, 100000};
        ::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        char buffer[2048];
        const ssize_t n = ::recv(fd, buffer, sizeof(buffer) - 1, 0);
        if (n <= 0) continue;
        buffer[n] = '\0';
        // One record per datagram, but tolerate newline-separated records.
        std::istringstream lines(buffer);
        std::string line;
        while (std::getline(lines, line))
            if (!line.empty() && parse_record(line, log)) ++counters.records_received;
    }
    ::close(fd);
    return log;
}

// UDP stand-in for the board: count payloads until END, then reply with the
// oracle's decision records and final state. Loopback test aid only.
int serve_mock(const Options& opt) {
    const auto replay = w2d::read_replay(opt.replay_path);
    const auto expected = w2d::run_replay(replay);
    const int fd = udp_socket(opt.port);
    std::cout << "serve-mock listening port=" << opt.port << std::endl;
    size_t received = 0;
    for (;;) {
        char buffer[4096];
        sockaddr_in from{};
        socklen_t from_len = sizeof(from);
        const ssize_t n = ::recvfrom(fd, buffer, sizeof(buffer), 0,
                                     reinterpret_cast<sockaddr*>(&from), &from_len);
        if (n < 0) continue;
        if (n == 3 && std::memcmp(buffer, "END", 3) == 0) {
            for (const auto& d : expected.decisions) {
                const auto line = decision_line(d);
                ::sendto(fd, line.data(), line.size(), 0,
                         reinterpret_cast<const sockaddr*>(&from), from_len);
            }
            std::ostringstream state;
            state << "STATE bid_total=" << expected.bid_total
                  << " ask_total=" << expected.ask_total
                  << " expected_sequence=" << expected.expected_sequence
                  << " quarantined=" << (expected.quarantined ? 1 : 0);
            const auto line = state.str();
            ::sendto(fd, line.data(), line.size(), 0,
                     reinterpret_cast<const sockaddr*>(&from), from_len);
            std::cout << "serve-mock frames_received=" << received
                      << " decisions_sent=" << expected.decisions.size() << '\n';
            ::close(fd);
            return received == replay.frames.size() ? 0 : 1;
        }
        ++received;
    }
}

int run(const Options& opt) {
    const auto replay = w2d::read_replay(opt.replay_path);
    const auto oracle = w2d::run_replay(replay);

    // Expected: oracle by default, or an explicit log file.
    std::vector<w2d::Decision> expected = oracle.decisions;
    if (!opt.expected_path.empty())
        expected = w2d::read_actual_log(opt.expected_path).decisions;

    Counters counters;
    w2d::ActualLog actual;
    if (opt.transport == "mock") {
        for (const auto& frame : replay.frames) {
            ++counters.frames_sent;
            counters.bytes_sent += udp_payload(frame).size();
        }
        actual.decisions = oracle.decisions;  // mock DUT = oracle, see header
        if (opt.mock_corrupt && !actual.decisions.empty())
            actual.decisions[0].imbalance += 1;
        actual.bid_total = oracle.bid_total;
        actual.ask_total = oracle.ask_total;
        actual.expected_sequence = oracle.expected_sequence;
        actual.quarantined = oracle.quarantined;
        counters.records_received = actual.decisions.size() + 1;
    } else if (opt.transport == "udp") {
        if (opt.port == 0) throw std::runtime_error("udp transport needs --port");
        actual = run_udp(opt, replay, expected.size(), counters);
    } else {
        throw std::runtime_error("unknown transport: " + opt.transport);
    }

    if (!opt.capture_path.empty()) {
        std::ofstream capture(opt.capture_path);
        if (!capture) throw std::runtime_error("cannot write capture: " + opt.capture_path);
        capture << "WIRE_RTL_LOG_V1\n";
        for (const auto& d : actual.decisions) capture << decision_line(d) << '\n';
        if (actual.bid_total && actual.ask_total && actual.expected_sequence &&
            actual.quarantined)
            capture << "STATE bid_total=" << *actual.bid_total
                    << " ask_total=" << *actual.ask_total
                    << " expected_sequence=" << *actual.expected_sequence
                    << " quarantined=" << (*actual.quarantined ? 1 : 0) << '\n';
    }

    if (actual.decisions.size() != expected.size()) {
        std::cerr << "MISMATCH: decision count expected=" << expected.size()
                  << " actual=" << actual.decisions.size() << '\n';
        ++counters.mismatches;
    }
    const size_t shared = std::min(expected.size(), actual.decisions.size());
    for (size_t i = 0; i < shared; ++i) {
        const auto& e = expected[i];
        const auto& a = actual.decisions[i];
        if (e.action != a.action || e.mold_sequence != a.mold_sequence ||
            e.itch_timestamp != a.itch_timestamp || e.imbalance != a.imbalance) {
            std::cerr << "MISMATCH: decision[" << i << "] expected={" << e.action
                      << ",seq=" << e.mold_sequence << ",ts=" << e.itch_timestamp
                      << ",imb=" << e.imbalance << "} actual={" << a.action
                      << ",seq=" << a.mold_sequence << ",ts=" << a.itch_timestamp
                      << ",imb=" << a.imbalance << "}\n";
            ++counters.mismatches;
        }
    }
    // Final state is checked when the DUT reported it; missing STATE on the
    // udp path is a mismatch (board firmware must send it), mock always has it.
    if (!actual.bid_total || !actual.ask_total || !actual.expected_sequence ||
        !actual.quarantined) {
        std::cerr << "MISMATCH: no STATE record received\n";
        ++counters.mismatches;
    } else if (*actual.bid_total != oracle.bid_total ||
               *actual.ask_total != oracle.ask_total ||
               *actual.expected_sequence != oracle.expected_sequence ||
               *actual.quarantined != oracle.quarantined) {
        std::cerr << "MISMATCH: final state differs from oracle\n";
        ++counters.mismatches;
    }

    std::cout << "transport=" << opt.transport
              << " frames_sent=" << counters.frames_sent
              << " bytes_sent=" << counters.bytes_sent
              << " messages=" << oracle.messages_checked
              << " decisions_expected=" << expected.size()
              << " decisions_received=" << actual.decisions.size()
              << " records_received=" << counters.records_received
              << " mismatches=" << counters.mismatches
              << " result=" << (counters.mismatches == 0 ? "PASS" : "FAIL") << '\n';
    if (actual.bid_total)
        std::cout << "final_state bid=" << *actual.bid_total
                  << " ask=" << *actual.ask_total
                  << " expected_sequence=" << *actual.expected_sequence
                  << " quarantined=" << (*actual.quarantined ? 1 : 0) << '\n';
    return counters.mismatches == 0 ? 0 : 1;
}

void usage() {
    std::cerr <<
        "Usage:\n"
        "  wire_host run --replay FILE [--transport mock|udp]\n"
        "                [--host IP --port N] [--listen-port N]\n"
        "                [--capture FILE] [--expected FILE]\n"
        "                [--pace-us N] [--timeout-ms N] [--mock-corrupt]\n"
        "  wire_host serve-mock --replay FILE --port N\n";
}

}  // namespace

int main(int argc, char** argv) {
    try {
        if (argc < 2) { usage(); return 2; }
        const std::string command = argv[1];
        Options opt;
        for (int i = 2; i < argc; ++i) {
            const std::string arg = argv[i];
            auto value = [&]() -> std::string {
                if (i + 1 >= argc) throw std::runtime_error("missing value for " + arg);
                return argv[++i];
            };
            if (arg == "--replay") opt.replay_path = value();
            else if (arg == "--transport") opt.transport = value();
            else if (arg == "--host") opt.host = value();
            else if (arg == "--port") opt.port = std::stoi(value());
            else if (arg == "--listen-port") opt.listen_port = std::stoi(value());
            else if (arg == "--capture") opt.capture_path = value();
            else if (arg == "--expected") opt.expected_path = value();
            else if (arg == "--pace-us") opt.pace_us = std::stoi(value());
            else if (arg == "--timeout-ms") opt.timeout_ms = std::stoi(value());
            else if (arg == "--mock-corrupt") opt.mock_corrupt = true;
            else throw std::runtime_error("unknown option: " + arg);
        }
        if (opt.replay_path.empty()) { usage(); return 2; }
        if (command == "run") return run(opt);
        if (command == "serve-mock") {
            if (opt.port == 0) throw std::runtime_error("serve-mock needs --port");
            return serve_mock(opt);
        }
        usage();
        return 2;
    } catch (const std::exception& error) {
        std::cerr << "wire_host: " << error.what() << '\n';
        return 2;
    }
}
