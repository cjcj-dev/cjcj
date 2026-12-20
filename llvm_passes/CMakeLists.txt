cmake_minimum_required(VERSION 3.20)
project(cjcj_llvm_passes LANGUAGES C CXX)

find_package(LLVM 21.1.8 CONFIG REQUIRED)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

include_directories(SYSTEM
  ${LLVM_INCLUDE_DIRS}
  ${LLVM_MAIN_INCLUDE_DIR}
)
include_directories(${CMAKE_CURRENT_SOURCE_DIR}/include/cjcj)
add_definitions(${LLVM_DEFINITIONS})

set(CJCJ_SOURCES
  lib/CJPlugin.cpp
  lib/CJPasses.cpp
  lib/CJAllocationSizeCheck.cpp
)

add_library(cjcj-llvm-passes SHARED ${CJCJ_SOURCES})
target_include_directories(cjcj-llvm-passes PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/include/cjcj ${CMAKE_CURRENT_SOURCE_DIR}/include)
target_link_libraries(cjcj-llvm-passes PRIVATE LLVM)
set_target_properties(cjcj-llvm-passes PROPERTIES OUTPUT_NAME cjcj-llvm-passes)
