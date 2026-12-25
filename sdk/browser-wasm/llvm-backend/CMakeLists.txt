cmake_minimum_required(VERSION 3.20)
project(cangjie_llvm_wasm_backend LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(NOT DEFINED LLVM_BUILD_DIR)
  message(FATAL_ERROR "Pass -DLLVM_BUILD_DIR=<emscripten-llvm-build-dir>")
endif()
if(NOT DEFINED LLVM_SRC_DIR)
  message(FATAL_ERROR "Pass -DLLVM_SRC_DIR=<llvm-project-root>")
endif()
if(NOT DEFINED CJCJ_PASSES_DIR)
  set(CJCJ_PASSES_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../llvm_passes")
endif()

get_filename_component(CJCJ_PASSES_DIR "${CJCJ_PASSES_DIR}" ABSOLUTE)
get_filename_component(LLVM_BUILD_DIR "${LLVM_BUILD_DIR}" ABSOLUTE)
get_filename_component(LLVM_SRC_DIR "${LLVM_SRC_DIR}" ABSOLUTE)

set(LLVM_DIR "${LLVM_BUILD_DIR}/lib/cmake/llvm")
find_package(LLVM 23.1.8 CONFIG REQUIRED)

set(CJCJ_SOURCES
  ${CJCJ_PASSES_DIR}/lib/CangjieDemangle.cpp
  ${CJCJ_PASSES_DIR}/lib/CJPassRegistration.cpp
  ${CJCJ_PASSES_DIR}/lib/CJAllocationSizeCheck.cpp
  ${CJCJ_PASSES_DIR}/lib/PlaceSafepoints.cpp
  ${CJCJ_PASSES_DIR}/lib/CJGCLiveAnalysis.cpp
  ${CJCJ_PASSES_DIR}/lib/CJRewriteStatepoint.cpp
  ${CJCJ_PASSES_DIR}/lib/CJRuntimeLowering.cpp
  ${CJCJ_PASSES_DIR}/lib/CJSimpleGraphColoring.cpp
  ${CJCJ_PASSES_DIR}/lib/CJSupport.cpp
  ${CJCJ_PASSES_DIR}/lib/CJBarrierSplit.cpp
  ${CJCJ_PASSES_DIR}/lib/CJBarrierOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/CJScalarizeGCPtrVectors.cpp
  ${CJCJ_PASSES_DIR}/lib/CJFillMetadata.cpp
  ${CJCJ_PASSES_DIR}/lib/InsertCJTBAA.cpp
  ${CJCJ_PASSES_DIR}/lib/ManagedABIGateVerifier.cpp
  ${CJCJ_PASSES_DIR}/lib/CJIRVerifier.cpp
  ${CJCJ_PASSES_DIR}/lib/CJIRInvariantVerifier.cpp
  ${CJCJ_PASSES_DIR}/lib/CJWasmRoots.cpp
  ${CJCJ_PASSES_DIR}/lib/CJWasmLowerAddrSpace.cpp
  ${CJCJ_PASSES_DIR}/lib/CJAliasAnalysis.cpp
  ${CJCJ_PASSES_DIR}/lib/CJPipeline.cpp
  ${CJCJ_PASSES_DIR}/lib/Analysis/ObfConfig.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Obfuscator/ControlFlowObfuscator.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Obfuscator/DataObfuscator.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Obfuscator/LayoutObfuscator.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/CJCFI/PtrAuthBackwardCFI.cpp
  ${CJCJ_PASSES_DIR}/lib/Analysis/CJFunctionVarLifeTime.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/IPO/CJPartialEscapeAnalysis.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJSimpleOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJBoolSlotOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJWideMulOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJEndianLoadOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJSpecificOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJFinalFieldCSE.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJDevirtualOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJObjectReuseOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJGenericIntrinsicOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJSimpleRangeAnalysis.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJRSSCE.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJFrontendLoopOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJLoopFloatOpt.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJExceptionTailOutline.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJAnnotationOutline.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Scalar/CJInsertRemoveLocalFinalizer.cpp
  ${CJCJ_PASSES_DIR}/lib/Transforms/Instrumentation/CJThreadSanitizer.cpp
)

add_library(cjcj-llvm-passes-wasm STATIC ${CJCJ_SOURCES})
target_include_directories(cjcj-llvm-passes-wasm
  PUBLIC
    "${CJCJ_PASSES_DIR}/include"
  SYSTEM PRIVATE
    ${LLVM_INCLUDE_DIRS}
    "${LLVM_SRC_DIR}/llvm/include"
    "${LLVM_BUILD_DIR}/include"
)
target_compile_definitions(cjcj-llvm-passes-wasm PRIVATE ${LLVM_DEFINITIONS_LIST})
target_compile_options(cjcj-llvm-passes-wasm PRIVATE -fno-exceptions -fno-rtti -Oz)

llvm_map_components_to_libnames(LLVM_BACKEND_LIBS
  WebAssembly
  Passes
  IRReader
  AsmParser
  BitReader
  BitWriter
  CodeGen
  Core
  MC
  Object
  Option
  Support
  Target
  TargetParser
  LTO
  Analysis
  ScalarOpts
  IPO
  Instrumentation
  Vectorize
  TransformUtils
  AggressiveInstCombine
  InstCombine
  ObjCARCOpts
  Coroutines
  ProfileData
  Demangle
  BinaryFormat
)

add_executable(llvm-wasm-backend llvm_wasm_driver.cpp)
target_include_directories(llvm-wasm-backend
  PRIVATE
    "${CJCJ_PASSES_DIR}/include"
    "${LLVM_SRC_DIR}/lld/include"
    "${LLVM_BUILD_DIR}/tools/lld/include"
  SYSTEM PRIVATE
    ${LLVM_INCLUDE_DIRS}
    "${LLVM_SRC_DIR}/llvm/include"
    "${LLVM_BUILD_DIR}/include"
)
target_compile_definitions(llvm-wasm-backend PRIVATE ${LLVM_DEFINITIONS_LIST})
target_compile_options(llvm-wasm-backend PRIVATE -fno-exceptions -fno-rtti -Oz)

target_link_libraries(llvm-wasm-backend PRIVATE
  cjcj-llvm-passes-wasm
  "${LLVM_BUILD_DIR}/lib/liblldWasm.a"
  "${LLVM_BUILD_DIR}/lib/liblldCommon.a"
  ${LLVM_BACKEND_LIBS}
)

set_target_properties(llvm-wasm-backend PROPERTIES
  OUTPUT_NAME "llvm-wasm-backend"
  SUFFIX ".mjs"
)

if(EMSCRIPTEN)
  set(EXPORTED_FUNCS
    "_malloc,_free,_cj_llvm_wasm_init,_cj_llvm_wasm_version,_cj_llvm_wasm_last_stderr,_cj_llvm_wasm_last_stdout,_cj_llvm_wasm_last_opt_ms,_cj_llvm_wasm_last_codegen_ms,_cj_llvm_wasm_cleanup_lld,_cj_llvm_wasm_compile_ir,_cj_llvm_wasm_link"
  )
  target_link_options(llvm-wasm-backend PRIVATE
    -Oz
    -sMODULARIZE=1
    -sEXPORT_ES6=1
    -sUSE_ES6_IMPORT_META=1
    -sEXPORT_NAME=createLlvmWasmModule
    -sENVIRONMENT=web,worker,node
    -sALLOW_MEMORY_GROWTH=1
    -sINITIAL_MEMORY=67108864
    -sMAXIMUM_MEMORY=2147483648
    -sSTACK_SIZE=8388608
    -sFORCE_FILESYSTEM=1
    -sEXIT_RUNTIME=0
    -sEXPORTED_RUNTIME_METHODS=FS,UTF8ToString
    -sEXPORTED_FUNCTIONS=${EXPORTED_FUNCS}
    --post-js "${CMAKE_CURRENT_SOURCE_DIR}/llvm_wasm_post.js"
    --extern-post-js "${CMAKE_CURRENT_SOURCE_DIR}/llvm_wasm_extern_post.mjs"
  )
  set_property(TARGET llvm-wasm-backend APPEND PROPERTY LINK_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/llvm_wasm_post.js"
    "${CMAKE_CURRENT_SOURCE_DIR}/llvm_wasm_extern_post.mjs"
  )
endif()
