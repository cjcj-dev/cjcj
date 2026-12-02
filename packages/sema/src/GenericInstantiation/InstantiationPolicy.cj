package cjcj::sema.GenericInstantiation

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::option.{GlobalOptions, OptimizationLevel, OutputMode, enumIndex}
import cjcj::sema.*

private var currentPolicy = InstantiationPolicy()

public func SetOptLevel(opts: GlobalOptions): Unit {
    currentPolicy = InstantiationPolicy(opts)
}

public func GetOptLevel(): OptimizationLevel { return currentPolicy.optimizationLevel }

public func RequireInstantiation(decl: Decl, eager!: Bool = false): Bool {
    return currentPolicy.RequireInstantiation(decl, eager: eager)
}

func IsDeferredLocalFrozenMember(decl: Decl): Bool {
    return currentPolicy.IsDeferredLocalFrozenMember(decl)
}

func CurrentInstantiationPolicy(): InstantiationPolicy { return currentPolicy }

private func IsCPointerFrozenMember(decl: Decl): Bool {
    if (decl.fullPackageName != "std.core" || decl.astKind != ASTKind.FUNC_DECL ||
        !decl.HasAnno(AstAnnotationKind.FROZEN)) {
        return false
    }
    if (let Some(outer) <- decl.outerDecl) {
        if (let Some(extendDecl) <- (outer as ExtendDecl)) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                if (let Some(extendedTy) <- extendedType.GetTy()) {
                    return extendedTy.IsPointer()
                }
            }
        }
    }
    return false
}

// One compilation's reachability rules, shared by the worklist and clone paths.
public struct InstantiationPolicy {
    let optimizationLevel: OptimizationLevel
    private let outputMode: OutputMode
    private let enableLocalMode: Bool

    public init() {
        optimizationLevel = OptimizationLevel.O0
        outputMode = OutputMode.EXECUTABLE
        enableLocalMode = false
    }

    public init(opts: GlobalOptions) {
        optimizationLevel = opts.optimizationLevel
        outputMode = opts.outputMode
        enableLocalMode = opts.enableLocalMode
    }

    // A non-local compilation does not need unreferenced local-mode overloads.
    func IsDeferredLocalFrozenMember(decl: Decl): Bool {
        if (enableLocalMode || !decl.IsFuncOrProp() || !decl.HasAnno(AstAnnotationKind.FROZEN) ||
            !IsInDeclWithAttribute(decl, Attribute.IMPORTED)) {
            return false
        }
        if (HasModalInputs(decl) || HasLocalModifier(decl, TokenKind.EXCLAVE)) {
            return true
        }
        if (let Some(ty) <- decl.GetTy()) {
            return HasLocalSignature(ty)
        }
        return false
    }

    public func RequireInstantiation(decl: Decl, eager!: Bool = false): Bool {
        if (outputMode == OutputMode.CHIR || decl.IsCommonMatchedWithSpecific()) {
            return false
        }
        if (eager && IsDeferredLocalFrozenMember(decl)) {
            return false
        }
        if (IsCPointerFrozenMember(decl)) {
            return true
        }
        if (decl.astKind == ASTKind.INTERFACE_DECL) {
            return false
        }
        if (decl.IsNominalDecl()) {
            if (enumIndex(optimizationLevel) >= enumIndex(OptimizationLevel.O2) && !decl.TestAttr(Attribute.IMPORTED)) {
                return true
            }
            if (decl.TestAttr(Attribute.GENERIC)) {
                for (member in decl.GetMemberDecls()) {
                    if (RequireInstantiation(member, eager: eager)) {
                        return true
                    }
                }
            }
            return false
        }
        if (IsVirtualMember(decl)) {
            return false
        }
        if (decl.IsConst()) {
            return true
        }
        if (decl.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL) && decl.HasAnno(AstAnnotationKind.FROZEN)) {
            return true
        }
        if (enumIndex(optimizationLevel) < enumIndex(OptimizationLevel.O2)) {
            return false
        }
        if (!IsInDeclWithAttribute(decl, Attribute.IMPORTED)) {
            return true
        }
        return decl.HasAnno(AstAnnotationKind.FROZEN)
    }
}
