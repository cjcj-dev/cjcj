// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.BeforeBodyTypeCheck

import std.collection.HashMap
import cjcj::ast.*

public func BindArkTSRefTypePlaceholder(rt: RefType, classRefs: HashMap<String, Decl>,
    pending: HashMap<Node, Decl>): Unit {
    if (let Some(decl) <- classRefs.get(rt.ref.identifier.Val())) {
        rt.ref.identifier = decl.identifier
        rt.ref.target = decl
        rt.ref.targets.clear()
        rt.ref.targets.add(decl)
        if (let Some(ty) <- decl.GetTy()) { rt.SetTy(ty) }
        pending[rt] = decl
    }
}
