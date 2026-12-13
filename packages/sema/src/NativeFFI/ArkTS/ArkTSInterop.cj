// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS

public import cjcj::sema.Interop.{arktsSupportRefs, CheckAnnoRawValue, ArkTSWriteOnlyProp, ArkTSWriteOnlyTargetProp,
    CheckArkTSWriteOnlyCompoundTarget, CheckArkTSWriteOnlyRead, CheckArkTSWriteOnlyUsage, ApplyArkTSHasThisType,
    IsArkTSWrapperDesugarReturn, RejectArkTSDeclExtend}
public import cjcj::sema.NativeFFI.ArkTS.Utils.{IsArkTSInteropEnabled, SetExperimentalEnabled, ExperimentalEnabled,
    ArkTSTargetSupported, SetTargetSupported, TargetSupported, CapabilityEnabled, PassEnabled, IsArkTSDecl,
    IsGatedArkTSDecl, IsArkTSClassWrapper, IsArkTSForeignClass, IsArkTSForeignInterface, IsArkTSReferenceDecl,
    IsArkTSPreparedInterface, IsArkTSInterfaceImpl, ArkTSInterfaceImpl, IsArkTSConversionExceptionSupport,
    ArkTSClassifyType, ArkTSTypeDescGeneratable, ArkTSTypeDescName}
public import cjcj::sema.NativeFFI.ArkTS.BeforeTypeCheck.{AddArkTSInteropImports, PrepareTypeCheck, PrepareClasses,
    PrepareInterfaces, DiagnoseCapabilityGate, DiagnoseArkTSDeclarations, DiagnoseArkTSHasThis,
    DiagnoseArkTSWriteOnlyPlacement, ValidateArkTSHasThisTypes}
public import cjcj::sema.NativeFFI.ArkTS.Utils.{ArkTSEntryWrapperSource, ArkTSDeclOptions, IsGlobalVar}
public import cjcj::sema.NativeFFI.ArkTS.BeforeBodyTypeCheck.{ArkTSLoweringContext, LowerArkTSFunctions, BindArkTSSupportReferences}
public import cjcj::sema.NativeFFI.ArkTS.BeforeBodyTypeCheck.{LowerArkTSClasses, RejectArkTSForeignInterfaceExtend}

public import cjcj::sema.NativeFFI.ArkTS.Utils.{IsArkTSEntry, IsArkTSForeignFunction, ArkTSDeclOptionsDiagnose,
    ArkTSForeignClassLikeMember, ArkTSRestPosition, ArkTSBodyHasRestParam, ArkTSDefaultedNamedParamIsNotOption,
    ArkTSParamIsBroken, DiagnoseArkTSDefaultedNamedParamNotOption, ArkTSTypeIsSourceOption, ArkTSOptionValueEmpty,
    ResolveArkTSModule, ArkTSInterfaceImplName, ArkTSScalarName, ArkTSDeferredExternalTypeName,
    ArkTSTypeDescContainsNothing, ArkTSTypeDescContainsReference, ArkTSTypeDescContainsInterfaceReference,
    ArkTSTypeDescImportedEnumName}

import std.collection.HashMap
import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::modules.SemaImportManager

public func CreateArkTSLoweringContext(ctx: ASTContext, diag: DiagnosticEngine, sources: SourceManager,
    imports: SemaImportManager, resolve: (Type) -> Unit, collect: (Node) -> Unit,
    references!: HashMap<Node, Decl> = arktsSupportRefs): ArkTSLoweringContext {
    return ArkTSLoweringContext(ctx, diag, sources, imports, { written, nested =>
        ArkTSClassifyPosition(written, imports, resolve, allowNestedOptional: nested)
    }, collect, references)
}

public func LowerArkTSForeignFunctions(lower: ArkTSLoweringContext): Unit { LowerArkTSFunctions(lower) }
