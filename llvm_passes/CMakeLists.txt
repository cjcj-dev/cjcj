cmake_minimum_required(VERSION 3.20)
project(cjcj_llvm_passes LANGUAGES C CXX)

if(NOT TARGET LibEdit::LibEdit)
  add_library(LibEdit::LibEdit INTERFACE IMPORTED)
endif()
find_package(LLVM 23.1.8 CONFIG REQUIRED)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

include_directories(SYSTEM
  ${LLVM_INCLUDE_DIRS}
  ${LLVM_MAIN_INCLUDE_DIR}
)
include_directories(${CMAKE_CURRENT_SOURCE_DIR}/include)
add_definitions(${LLVM_DEFINITIONS})

set(CJCJ_SOURCES
  lib/CangjieDemangle.cpp
  lib/CJPassRegistration.cpp
  lib/CJAllocationSizeCheck.cpp
  lib/PlaceSafepoints.cpp
  lib/CJGCLiveAnalysis.cpp
  lib/CJRewriteStatepoint.cpp
  lib/CJRuntimeLowering.cpp
  lib/CJSimpleGraphColoring.cpp
  lib/CJSupport.cpp
  lib/CJBarrierSplit.cpp
  lib/CJBarrierOpt.cpp
  lib/CJScalarizeGCPtrVectors.cpp
  lib/CJFillMetadata.cpp
  lib/InsertCJTBAA.cpp
  lib/ManagedABIGateVerifier.cpp
  lib/CJIRVerifier.cpp
  lib/CJIRInvariantVerifier.cpp
  lib/CJWasmRoots.cpp
  lib/CJWasmLowerAddrSpace.cpp
  lib/CJAliasAnalysis.cpp
  lib/CJPipeline.cpp
  lib/Analysis/ObfConfig.cpp
  lib/Transforms/Obfuscator/ControlFlowObfuscator.cpp
  lib/Transforms/Obfuscator/DataObfuscator.cpp
  lib/Transforms/Obfuscator/LayoutObfuscator.cpp
  lib/Transforms/CJCFI/PtrAuthBackwardCFI.cpp
  lib/Analysis/CJFunctionVarLifeTime.cpp
  lib/Transforms/IPO/CJPartialEscapeAnalysis.cpp
  lib/Transforms/Scalar/CJSimpleOpt.cpp
  lib/Transforms/Scalar/CJBoolSlotOpt.cpp
  lib/Transforms/Scalar/CJWideMulOpt.cpp
  lib/Transforms/Scalar/CJEndianLoadOpt.cpp
  lib/Transforms/Scalar/CJSpecificOpt.cpp
  lib/Transforms/Scalar/CJFinalFieldCSE.cpp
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
  lib/Transforms/Instrumentation/CJThreadSanitizer.cpp
)

add_library(cjcj-llvm-passes STATIC ${CJCJ_SOURCES})
target_include_directories(cjcj-llvm-passes PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/include)
target_compile_options(cjcj-llvm-passes PRIVATE -fno-exceptions -fno-rtti)
target_link_libraries(cjcj-llvm-passes PRIVATE LLVM)
if(MINGW)
  # Keep LLVM 23's Windows support libraries on links consuming the pass archive.
  target_link_libraries(cjcj-llvm-passes PRIVATE psapi shell32 ole32 uuid advapi32 ws2_32 ntdll)
endif()
set_target_properties(cjcj-llvm-passes PROPERTIES OUTPUT_NAME cjcj-llvm-passes)

add_library(cjcj-llvm-passes-plugin MODULE lib/CJPlugin.cpp)
target_include_directories(cjcj-llvm-passes-plugin PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/include)
target_compile_options(cjcj-llvm-passes-plugin PRIVATE -fno-exceptions -fno-rtti)
target_link_libraries(cjcj-llvm-passes-plugin PRIVATE cjcj-llvm-passes LLVM)
set_target_properties(cjcj-llvm-passes-plugin PROPERTIES
  OUTPUT_NAME cjcj-llvm-passes-plugin)
if(APPLE)
  # The Darwin driver loads libcjcj-llvm-passes-plugin.dylib; CMake MODULEs default to .so.
  set_property(TARGET cjcj-llvm-passes-plugin PROPERTY SUFFIX ".dylib")
  set_property(TARGET cjcj-llvm-passes-plugin PROPERTY INSTALL_RPATH "@loader_path")
elseif(UNIX)
  set_property(TARGET cjcj-llvm-passes-plugin PROPERTY INSTALL_RPATH "$ORIGIN")
endif()

include(GNUInstallDirs)
install(TARGETS cjcj-llvm-passes cjcj-llvm-passes-plugin
  ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR}
  LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}
  RUNTIME DESTINATION ${CMAKE_INSTALL_LIBDIR})
