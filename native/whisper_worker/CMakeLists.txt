cmake_minimum_required(VERSION 3.20)
project(jimaku_whisper_worker C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

enable_testing()
add_executable(test_whisper_worker_protocol tests/test_protocol.cpp)
target_include_directories(test_whisper_worker_protocol PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src")
target_compile_options(test_whisper_worker_protocol PRIVATE -UNDEBUG)
add_test(NAME protocol COMMAND test_whisper_worker_protocol)

add_executable(test_speech_input ../speech_worker/tests/test_input.cpp)
target_include_directories(test_speech_input PRIVATE src ../speech_worker)
target_compile_options(test_speech_input PRIVATE -UNDEBUG)
add_test(NAME speech_input COMMAND test_speech_input)

option(JIMAKU_PROTOCOL_TESTS_ONLY "Build the protocol test without whisper.cpp" OFF)
if(JIMAKU_PROTOCOL_TESTS_ONLY)
    return()
endif()

# WHISPER_SOURCE_DIR must point at the pinned whisper.cpp checkout.
if(NOT DEFINED WHISPER_SOURCE_DIR OR "${WHISPER_SOURCE_DIR}" STREQUAL "")
    message(FATAL_ERROR "WHISPER_SOURCE_DIR must point at the pinned whisper.cpp source")
endif()

# Static build with embedded Metal library so the worker binary is self-contained.
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(GGML_METAL_EMBED_LIBRARY ON CACHE BOOL "" FORCE)
set(WHISPER_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_SERVER OFF CACHE BOOL "" FORCE)

add_subdirectory("${WHISPER_SOURCE_DIR}" whisper_build EXCLUDE_FROM_ALL)

add_executable(jimaku-whisper-worker src/worker.cpp)
target_link_libraries(jimaku-whisper-worker PRIVATE whisper)
target_include_directories(jimaku-whisper-worker PRIVATE
    "${WHISPER_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/src")
