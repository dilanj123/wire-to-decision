cmake_minimum_required(VERSION 3.20)
project(wire_host CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# Reuse the oracle/replay parser from tools/cpp; no copy to drift.
add_executable(wire_host main.cpp ../cpp/checker.cpp)
target_compile_options(wire_host PRIVATE -Wall -Wextra -Wpedantic)

enable_testing()
set(REPLAY ${CMAKE_CURRENT_SOURCE_DIR}/../cpp/replays/canonical.w2d)

add_test(NAME host_mock_loopback
  COMMAND wire_host run --replay ${REPLAY} --transport mock
          --capture ${CMAKE_CURRENT_BINARY_DIR}/mock_capture.log)

# Negative control: a corrupted decision must be detected (nonzero exit).
add_test(NAME host_mock_corrupt_detected
  COMMAND wire_host run --replay ${REPLAY} --transport mock --mock-corrupt)
set_tests_properties(host_mock_corrupt_detected PROPERTIES WILL_FAIL TRUE)

find_package(Python3 COMPONENTS Interpreter REQUIRED)
add_test(NAME host_udp_loopback
  COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_host.py
          $<TARGET_FILE:wire_host> ${REPLAY} ${CMAKE_CURRENT_BINARY_DIR})
set_tests_properties(host_udp_loopback PROPERTIES SKIP_RETURN_CODE 77)
