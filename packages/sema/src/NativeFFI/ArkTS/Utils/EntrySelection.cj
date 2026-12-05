// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::option.{GlobalOptions, EnvironmentType}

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

public func IsArkTSEntry(fd: FuncDecl): Bool {
    return fd.TestAttr(Attribute.ARKTS) && !fd.TestAnyAttr(Attribute.IMPORTED, Attribute.FOREIGN,
        Attribute.ARKTS_FUNCTION_WRAPPER) && !fd.TestAttr(Attribute.ARKTS_LOWERED)
}

public func IsArkTSForeignFunction(fd: FuncDecl): Bool { fd.HasAnno(Anno.ARKTS) && IsExternalForeign(fd) }

public func IsArkTSClassWrapper(decl: Decl): Bool { decl.TestAttr(Attribute.ARKTS_CLASS_WRAPPER) }

public func IsArkTSForeignClass(decl: ClassDecl): Bool {
    return decl.HasAnno(Anno.ARKTS) && decl.TestAttr(Attribute.FOREIGN) && !IsArkTSClassWrapper(decl) &&
        (decl.generic?.typeParameters.isEmpty() ?? true)
}

public func IsArkTSForeignInterface(decl: InterfaceDecl): Bool {
    return decl.HasAnno(Anno.ARKTS) && decl.TestAttr(Attribute.FOREIGN) && !IsArkTSPreparedInterface(decl) &&
        (decl.generic?.typeParameters.isEmpty() ?? true)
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

public func IsArkTSConversionExceptionSupport(name: String): Bool {
    return name == ARKTS_CONVERSION_EXCEPTION
}
