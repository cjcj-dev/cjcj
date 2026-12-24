#ifndef CJCJ_LLVM_UTILS_CJ_STRING_ATTRS_H
#define CJCJ_LLVM_UTILS_CJ_STRING_ATTRS_H
#include "llvm/ADT/StringRef.h"
namespace llvm { inline bool isCJStringGlobalName(StringRef Name) { return Name.contains("CJString"); } }
#endif
