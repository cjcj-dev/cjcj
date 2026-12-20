cmake_minimum_required(VERSION 3.20)
project(cjcj_llvm_passes LANGUAGES C CXX)

if(NOT TARGET LibEdit::LibEdit)
  add_library(LibEdit::LibEdit INTERFACE IMPORTED)
endif()
find_package(LLVM 21.1.8 CONFIG REQUIRED)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

include_directories(SYSTEM
  ${LLVM_INCLUDE_DIRS}
  ${LLVM_MAIN_INCLUDE_DIR}
)
include_directories(${CMAKE_CURRENT_SOURCE_DIR}/include)
include_directories(${CMAKE_CURRENT_SOURCE_DIR}/include/cjcj)
add_definitions(${LLVM_DEFINITIONS})

set(CJCJ_SOURCES
  lib/CJPlugin.cpp
  lib/CJPasses.cpp
  lib/CJAllocationSizeCheck.cpp
  lib/PlaceSafepoints.cpp
  lib/CJGCLiveAnalysis.cpp
  lib/CJRewriteStatepoint.cpp
  lib/CJRuntimeLowering.cpp
  lib/CJSimpleGraphColoring.cpp
  lib/CJSupport.cpp
  lib/CJBarrierSplit.cpp
  lib/CJBarrierOpt.cpp
  lib/CJFillMetadata.cpp
  lib/InsertCJTBAA.cpp
  lib/ManagedABIGateVerifier.cpp
  lib/CJIRVerifier.cpp
  lib/CJWasmRoots.cpp
  lib/CJAliasAnalysis.cpp
  lib/CJPipeline.cpp
  lib/Analysis/CJFunctionVarLifeTime.cpp
  lib/Transforms/IPO/CJPartialEscapeAnalysis.cpp
  lib/Transforms/Scalar/CJSimpleOpt.cpp
  lib/Transforms/Scalar/CJSpecificOpt.cpp
  lib/Transforms/Scalar/CJDevirtualOpt.cpp
  lib/Transforms/Scalar/CJObjectReuseOpt.cpp
  lib/Transforms/Scalar/CJGenericIntrinsicOpt.cpp
  lib/Transforms/Scalar/CJSimpleRangeAnalysis.cpp
  lib/Transforms/Scalar/CJRSSCE.cpp
  lib/Transforms/Scalar/CJFrontendLoopOpt.cpp
  lib/Transforms/Scalar/CJLoopFloatOpt.cpp
  lib/Transforms/Scalar/CJExceptionTailOutline.cpp
  lib/Transforms/Scalar/CJAnnotationOutline.cpp
  lib/Transforms/Scalar/CJInsertRemoveLocalFinalizer.cpp
)

add_library(cjcj-llvm-passes SHARED ${CJCJ_SOURCES})
target_include_directories(cjcj-llvm-passes PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/include ${CMAKE_CURRENT_SOURCE_DIR}/include/cjcj)
target_compile_options(cjcj-llvm-passes PRIVATE -fno-rtti)
target_link_libraries(cjcj-llvm-passes PRIVATE LLVM)
set_target_properties(cjcj-llvm-passes PROPERTIES OUTPUT_NAME cjcj-llvm-passes)
