// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
public import cjcj::sema.Interop.{SetExperimentalEnabled, ExperimentalEnabled, SetTargetSupported, TargetSupported,
    CapabilityEnabled, PassEnabled, ArkTSTargetSupported, IsArkTSInteropEnabled, IsArkTSClassWrapper, IsArkTSDecl,
    IsGatedArkTSDecl, IsArkTSPreparedInterface, ArkTSForeignClassLikeMember, ARKTS_PRESET_PACKAGE}

public func IsArkTSEntry(fd: FuncDecl): Bool {
    return fd.TestAttr(Attribute.ARKTS) && !fd.TestAnyAttr(Attribute.IMPORTED, Attribute.FOREIGN,
        Attribute.ARKTS_FUNCTION_WRAPPER) && !fd.TestAttr(Attribute.ARKTS_LOWERED)
}

public func IsArkTSForeignFunction(fd: FuncDecl): Bool { fd.HasAnno(Anno.ARKTS) && IsExternalForeign(fd) }

public func IsArkTSForeignClass(decl: ClassDecl): Bool {
    return decl.HasAnno(Anno.ARKTS) && decl.TestAttr(Attribute.FOREIGN) && !IsArkTSClassWrapper(decl) &&
        (decl.generic?.typeParameters.isEmpty() ?? true)
}

public func IsArkTSForeignInterface(decl: InterfaceDecl): Bool {
    return decl.HasAnno(Anno.ARKTS) && decl.TestAttr(Attribute.FOREIGN) && !IsArkTSPreparedInterface(decl) &&
        (decl.generic?.typeParameters.isEmpty() ?? true)
}

public func IsArkTSConversionExceptionSupport(name: String): Bool {
    return name == ARKTS_CONVERSION_EXCEPTION
}
