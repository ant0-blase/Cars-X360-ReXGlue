# cars_x360 - ReXGlue Recompiled Project
#
# SDK boilerplate lives in generated/rexglue.cmake.

cmake_minimum_required(VERSION 3.25)
project(cars_x360 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

include(generated/rexglue.cmake)

# Sources
set(CARSX360_SOURCES
    src/main.cpp
)

if(WIN32)
    add_executable(cars_x360 WIN32 ${CARSX360_SOURCES})
else()
    add_executable(cars_x360 ${CARSX360_SOURCES})
endif()

rexglue_setup_target(cars_x360 GPU_PLUGINS xenos)

# Installed Linux SDKs expose a shared runtime, while the generated helper only
# stages it automatically on Windows/macOS. Keep the executable, runtime and
# GPU plugin from the same SDK build instead of falling through to /usr/lib.
if(UNIX AND NOT APPLE)
    add_custom_command(TARGET cars_x360 POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_FILE:rex::runtime>
            $<TARGET_FILE_DIR:cars_x360>
        VERBATIM
    )
endif()
