// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.Interop

import std.collection.HashMap
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::option.{GlobalOptions, EnvironmentType}

public let ARKTS_PRESET_PACKAGE = "std.interop.arkts"
public let arktsSupportRefs = HashMap<Node, Decl>()

private var experimentalEnabled = false
private var targetSupported = false

public func SetExperimentalEnabled(enabled: Bool): Unit { experimentalEnabled = enabled }
public func ExperimentalEnabled(): Bool { experimentalEnabled }
public func SetTargetSupported(supported: Bool): Unit { targetSupported = supported }
public func TargetSupported(): Bool { targetSupported }
public func CapabilityEnabled(): Bool { experimentalEnabled && targetSupported }
public func PassEnabled(pkg: Package): Bool { CapabilityEnabled() && !pkg.TestAttr(Attribute.IMPORTED) }
public func ArkTSTargetSupported(opts: GlobalOptions): Bool { opts.enableArktsInterop && opts.target.env == EnvironmentType.OHOS }
public func IsArkTSInteropEnabled(opts: GlobalOptions): Bool { opts.experimentalMode && ArkTSTargetSupported(opts) }

public func IsArkTSClassWrapper(decl: Decl): Bool { decl.TestAttr(Attribute.ARKTS_CLASS_WRAPPER) }

public func IsArkTSPreparedInterface(decl: Decl): Bool {
    return decl is InterfaceDecl && decl.TestAttr(Attribute.ARKTS_INTERFACE_WRAPPER)
}

public func IsArkTSDecl(decl: Decl): Bool {
    return decl.HasAnno(Anno.ARKTS) || decl.TestAttr(Attribute.ARKTS) ||
        (decl.outerDecl?.HasAnno(Anno.ARKTS) ?? false) || (decl.outerDecl?.TestAttr(Attribute.ARKTS) ?? false)
}

public func IsGatedArkTSDecl(decl: Decl): Bool {
    if (CapabilityEnabled()) { return false }
    if (IsArkTSDecl(decl)) { return true }
    if (let Some(fd) <- (decl as FuncDecl) && let Some(fb) <- fd.funcBody) {
        for (list in fb.paramLists) {
            for (param in list.params) {
                if (param.HasAnno(Anno.ARKTS) || param.HasAnno(Anno.ARKTS_RAW_VALUE) ||
                    param.HasAnno(Anno.ARKTS_REST_PARAM) || param.HasAnno(Anno.ARKTS_WRITE_ONLY)) { return true }
            }
        }
    }
    return false
}

public func ArkTSForeignClassLikeMember(member: Decl): Bool {
    if (let Some(d) <- member.outerDecl && d.IsClassLikeDecl() && d.HasAnno(Anno.ARKTS)) {
        return IsExternalForeign(d) || IsArkTSClassWrapper(d)
    }
    return false
}
