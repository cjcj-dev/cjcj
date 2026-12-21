// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.

#include "cjcj/CangjieDemangle.h"

namespace Cangjie {

std::string DemangleData::GetPkgName() const { return pkgName; }
std::string DemangleData::GetFullName() const { return fullName; }
bool DemangleData::IsFunctionLike() const { return isFunctionLike; }
bool DemangleData::IsValid() const { return isValid; }
void DemangleData::SetPrivateDeclaration(bool isPrivate) { isPrivateDeclaration = isPrivate; }
bool DemangleData::IsPrivateDeclaration() const { return isPrivateDeclaration; }

static DemangleData unavailable(const std::string &mangled) {
    return DemangleData({}, mangled, false, false);
}

DemangleData Demangle(const std::string &mangled, const std::vector<std::string> &) {
    return unavailable(mangled);
}

DemangleData Demangle(const std::string &mangled, const std::string &,
                     const std::vector<std::string> &genericVec) {
    return Demangle(mangled, genericVec);
}

DemangleData Demangle(const std::string &mangled) { return unavailable(mangled); }

DemangleData Demangle(const std::string &mangled, const std::string &) {
    return unavailable(mangled);
}

DemangleData DemangleType(const std::string &mangled) { return unavailable(mangled); }

DemangleData DemangleType(const std::string &mangled, const std::string &) {
    return unavailable(mangled);
}

} // namespace Cangjie
