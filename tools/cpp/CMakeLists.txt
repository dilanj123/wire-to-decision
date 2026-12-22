cmake_minimum_required(VERSION 3.20)
project(w2d_checker CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
add_executable(w2d_checker main.cpp checker.cpp)
target_compile_options(w2d_checker PRIVATE -Wall -Wextra -Wpedantic)
# test_checker.py locates the binary at tools/cpp/build/w2d_checker
set_target_properties(w2d_checker PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}/build)
enable_testing()
find_package(Python3 COMPONENTS Interpreter REQUIRED)
add_test(NAME checker_fixtures
  COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_checker.py)
# Includes negative control test_corrupt_actual_decision_is_detected:
# a corrupted decision log must be detected (checker exits nonzero).
