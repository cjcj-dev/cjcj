package cjcj::sema.LegalityOfUsage

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::utils.JAVA_REF_FIELD_NAME

private class CollectDeclsInfo {
    public let nonFuncDecls: ArrayList<Decl> = ArrayList<Decl>()
    public let funcDecls: ArrayList<FuncDecl> = ArrayList<FuncDecl>()
    public let staticFuncDecls: ArrayList<FuncDecl> = ArrayList<FuncDecl>()
    public let initFuncDecls: ArrayList<FuncDecl> = ArrayList<FuncDecl>()
    public let annotations: ArrayList<ArrayLit> = ArrayList<ArrayLit>()

    public init() {}
}

class CtorUninitVars {
    public var ctor: FuncDecl
    public let decls: ArrayList<Decl> = ArrayList<Decl>()
    public let initializedDecls: ArrayList<Decl> = ArrayList<Decl>()

    public init(ctor: FuncDecl) {
        this.ctor = ctor
    }
}

private func ContainsInitDecl(values: ArrayList<Decl>, decl: Decl): Bool {
    values.any({ value => SameDecl(value, decl) })
}

func AddUniqueDecl(values: ArrayList<Decl>, decl: Decl): Unit {
    if (!ContainsInitDecl(values, decl)) { values.add(decl) }
}

private func IsOtherInit(call: ConstructorCall): Bool {
    match (call) {
        case ConstructorCall.OTHER_INIT => true
        case _ => false
    }
}

func FindCtorUninitVars(entries: ArrayList<CtorUninitVars>, ctor: FuncDecl): Option<CtorUninitVars> {
    for (entry in entries) {
        if (SameDecl(entry.ctor, ctor)) {
            return entry
        }
    }
    return None
}

func RemoveCtorUninitVars(entries: ArrayList<CtorUninitVars>, ctor: FuncDecl): Unit {
    var idx: Int64 = 0
    while (idx < entries.size) {
        if (SameDecl(entries[idx].ctor, ctor)) {
            entries.remove(at: idx)
        } else {
            idx++
        }
    }
}

extend InitializationChecker {
    func CheckStaticInitForTypeDecl(decl: InheritableDecl): Unit {
        var staticInit: Option<FuncDecl> = None
        let staticMembers = ArrayList<Decl>()
        for (member in decl.GetMemberDeclPtrs()) {
            if (!member.TestAttr(Attribute.STATIC)) {
                continue
            }
            if (member.astKind == ASTKind.VAR_DECL || member.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                CheckInitialization(member)
                staticMembers.add(member)
            } else if (let Some(funcDecl) <- (member as FuncDecl)) {
                if (IsStaticInitializer(funcDecl)) {
                    staticInit = funcDecl
                }
            }
        }
        if (let Some(initFunc) <- staticInit) {
            CheckInitialization(initFunc)
            let body = initFunc.funcBody ?? return;
            if (let Some(terminated) <- terminatedScopes.get(body.scopeName)) {
                if (terminated.terminationKind == ASTKind.THROW_EXPR) {
                    return
                }
            }
        }
        for (member in staticMembers) {
            if (member.TestAnyAttr(Attribute.INITIALIZED, Attribute.TOOL_ADD, Attribute.COMMON) || opts.compileCjd) {
                continue
            }
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_type_uninitialized_static_field,
                member, arguments: [member.identifier.Val()])
            let note = "you may add an initializer inline or "
            if (let Some(initFunc) <- staticInit) {
                builder.AddNote(note + "initialize the variable in the 'static init'")
                AddNote(builder, initFunc, MakeRange(initFunc.identifier.Begin(), initFunc.identifier.End()),
                    "static init defined here")
            } else {
                builder.AddNote(note + "define a 'static init' to perform initialization")
            }
            builder.Emit()
        }
    }

    func CheckInitInClassDecl(classDecl: ClassDecl): Unit {
        let superClassNonFuncDecls = ArrayList<Decl>()
        let superClasses = HashSet<Decl>()
        for (typeNode in classDecl.inheritedTypes) {
            if (let Some(target) <- typeNode.GetTarget()) {
                if (let Some(superClass) <- (target as ClassDecl)) {
                    if (IsSameFile(classDecl, superClass)) {
                        CheckStaticInitForTypeDecl(classDecl)
                    }
                    CheckInitialization(superClass)
                    GetNonFuncDeclsInSuperClass(superClass, superClassNonFuncDecls, superClasses)
                } else if (let Some(superInterface) <- (target as InterfaceDecl)) {
                    CheckInitialization(superInterface)
                }
            }
        }
        CheckStaticInitForTypeDecl(classDecl)
        CheckInitInTypeDecl(classDecl, superClassNonFuncDecls)
    }

    func CheckInitInExtendDecl(extendDecl: ExtendDecl): Unit {
        let temporarilyInitialized = ArrayList<Decl>()
        if (let Some(extendedType) <- extendDecl.extendedType) {
            if (let Some(typeDecl) <- Ty.GetDeclPtrOfTy(extendedType.GetTy())) {
                if (typeDecl.IsStructOrClassDecl()) {
                    for (member in typeDecl.GetMemberDecls()) {
                        if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(Attribute.INITIALIZED)) {
                            temporarilyInitialized.add(member)
                            member.EnableAttr(Attribute.INITIALIZED)
                        }
                    }
                }
            }
        }
        CheckInitInTypeDecl(extendDecl)
        for (member in temporarilyInitialized) {
            member.DisableAttr(Attribute.INITIALIZED)
        }
    }

    func CheckInitInTypeDecl(inheritDecl: Decl): Unit {
        CheckInitInTypeDecl(inheritDecl, ArrayList<Decl>())
    }

    func CheckNonCommonVariablesInitInCommonDecl(inheritDecl: InheritableDecl): Unit {
        if (!inheritDecl.TestAttr(Attribute.COMMON)) {
            return
        }
        let info = CollectDecls(inheritDecl)
        if (!info.initFuncDecls.isEmpty()) {
            return
        }
        for (decl in info.nonFuncDecls) {
            if (let Some(varDecl) <- (decl as VarDecl)) {
                if (!varDecl.TestAttr(Attribute.COMMON) && (let None <- varDecl.initializer)) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_class_uninitialized_field, decl, arguments: [decl.identifier.Val()]).Emit()
                }
            }
        }
    }

    func CheckInitInTypeDecl(inheritDecl: Decl, superClassNonFuncDecls: ArrayList<Decl>): Unit {
        let info = CollectDecls(inheritDecl)
        for (nonFunc in info.nonFuncDecls) {
            CheckInitialization(nonFunc)
        }
        let uninitNonFuncDecls = ArrayList<Decl>()
        for (decl in info.nonFuncDecls) {
            if (let Some(varDecl) <- (decl as VarDecl)) {
                if (IsInitializedButUnreachable(varDecl)) {
                    uninitNonFuncDecls.add(decl)
                } else if (!decl.TestAttr(Attribute.INITIALIZED)) {
                    uninitNonFuncDecls.add(decl)
                    decl.EnableAttr(Attribute.INITIALIZED)
                }
            } else if (!decl.TestAttr(Attribute.INITIALIZED)) {
                uninitNonFuncDecls.add(decl)
                decl.EnableAttr(Attribute.INITIALIZED)
            }
        }
        for (decl in superClassNonFuncDecls) {
            if (!decl.TestAttr(Attribute.INITIALIZED)) {
                uninitNonFuncDecls.add(decl)
                decl.EnableAttr(Attribute.INITIALIZED)
            }
        }
        for (funcDecl in info.staticFuncDecls) {
            CheckInitialization(funcDecl)
        }
        for (initFunc in info.initFuncDecls) {
            if (initFunc.TestAttr(Attribute.INITIALIZATION_CHECKED) ||
                (initFunc.TestAttr(Attribute.COMMON) && !initFunc.TestAttr(Attribute.COMMON_WITH_DEFAULT))) {
                continue
            }
            CheckInitInConstructors(initFunc, uninitNonFuncDecls)
            RemoveCtorUninitVars(ctorUninitVars, initFunc)
        }
        for (funcDecl in info.funcDecls) {
            CheckInitialization(funcDecl)
        }
        for (annotationArray in info.annotations) {
            CheckInitInExpr(annotationArray)
        }
    }

    private func CheckInitInConstructors(fd: FuncDecl, uninitNonFuncDecls: ArrayList<Decl>): Unit {
        for (decl in uninitNonFuncDecls) {
            decl.DisableAttr(Attribute.INITIALIZED)
        }
        let prevDelegating = currentDelegatingCtorUninitDecls
        if (IsOtherInit(fd.constructorCall)) {
            currentDelegatingCtorUninitDecls = Some(uninitNonFuncDecls)
        }
        try {
            CheckInitialization(fd)
        } finally {
            currentDelegatingCtorUninitDecls = prevDelegating
        }
        if (let None <- fd.funcBody) {
            return
        }
        if (opts.compileCjd) {
            return
        }
        if (IsOtherInit(fd.constructorCall)) {
            for (decl in uninitNonFuncDecls) {
                decl.EnableAttr(Attribute.INITIALIZED)
            }
            return
        }
        if (let Some(body) <- fd.funcBody) {
            if (HasForeignParent(body)) {
                for (decl in uninitNonFuncDecls) {
                    decl.EnableAttr(Attribute.INITIALIZED)
                }
                return
            }
            if ((let Some(parentClassLike) <- body.parentClassLike) &&
                (let Some(classDecl) <- (parentClassLike as ClassDecl)) &&
                (let Some(superClass) <- classDecl.GetSuperClassDecl()) &&
                superClass.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) {
                for (decl in uninitNonFuncDecls) {
                    if (decl.astKind != ASTKind.VAR_DECL || !decl.TestAttr(Attribute.COMPILER_ADD)) {
                        continue
                    }
                    if (decl.identifier.Val() != JAVA_REF_FIELD_NAME) {
                        continue
                    }
                    decl.EnableAttr(Attribute.INITIALIZED)
                }
            }
        }
        let completion = FindCtorUninitVars(ctorUninitVars, fd)
        for (decl in uninitNonFuncDecls) {
            // The constructor records its normal completions before restoring
            // the enclosing flow. That restoration can include these fields
            // when an earlier global initializer references them; its flags
            // describe that enclosing point, not this constructor's result.
            let initialized = if (let Some(state) <- completion) {
                ContainsInitDecl(state.initializedDecls, decl)
            } else { false }
            let uninitialized = if (let Some(state) <- completion) {
                ContainsInitDecl(state.decls, decl)
            } else { false }
            if (decl.TestAttr(Attribute.COMMON) ||
                ((initialized || decl.TestAttr(Attribute.INITIALIZED)) && !uninitialized)) {
                decl.EnableAttr(Attribute.INITIALIZED)
                continue
            }
            if (fd.TestAttr(Attribute.COMPILER_ADD) && fd.TestAttr(Attribute.PRIMARY_CONSTRUCTOR)) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_class_uninitialized_field, fd, arguments: [decl.identifier.Val()]).Emit()
            } else {
                let diagNode: Node = if (fd.TestAttr(Attribute.COMPILER_ADD)) { decl } else { fd }
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_class_uninitialized_field, diagNode, arguments: [decl.identifier.Val()]).Emit()
            }
        }
    }

    private func CollectToDeclsInfo(decl: Decl, info: CollectDeclsInfo): Unit {
        if (decl.astKind == ASTKind.PRIMARY_CTOR_DECL || decl.astKind == ASTKind.MACRO_EXPAND_DECL) {
            return
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            funcDecl.EnableAttr(Attribute.INITIALIZED)
            if (funcDecl.TestAttr(Attribute.STATIC)) {
                info.staticFuncDecls.add(funcDecl)
            } else if (funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
                info.initFuncDecls.add(funcDecl)
            } else {
                info.funcDecls.add(funcDecl)
            }
        } else if (let Some(propDecl) <- (decl as PropDecl)) {
            propDecl.EnableAttr(Attribute.INITIALIZED)
            for (getter in propDecl.getters) {
                if (propDecl.TestAttr(Attribute.STATIC)) {
                    info.staticFuncDecls.add(getter)
                } else {
                    info.funcDecls.add(getter)
                }
            }
            for (setter in propDecl.setters) {
                if (propDecl.TestAttr(Attribute.STATIC)) {
                    info.staticFuncDecls.add(setter)
                } else {
                    info.funcDecls.add(setter)
                }
            }
        } else if (decl.TestAttr(Attribute.STATIC)) {
            CheckInitialization(decl)
        }
        if (let Some(annotationArray) <- decl.annotationsArray) {
            info.annotations.add(annotationArray)
        }
    }

    private func CollectDecls(decl: Decl): CollectDeclsInfo {
        let info = CollectDeclsInfo()
        if (let Some(annotationArray) <- decl.annotationsArray) {
            info.annotations.add(annotationArray)
        }
        if (let Some(enumDecl) <- (decl as EnumDecl)) {
            for (constructor in enumDecl.constructors) {
                if (let Some(annotationArray) <- constructor.annotationsArray) {
                    info.annotations.add(annotationArray)
                }
            }
        }
        for (member in decl.GetMemberDecls()) {
            CollectToDeclsInfo(member, info)
        }
        for (entry in GetVarsInitializationOrderWithPositions(decl)) {
            if (let Some(member) <- entry.decl) {
                info.nonFuncDecls.add(member)
            }
        }
        return info
    }

    // C++ src/Sema/LegalityOfUsage/InitializationChecker.cpp:1721-1741.
    private func GetNonFuncDeclsInSuperClass(classDecl: ClassDecl, out: ArrayList<Decl>,
        superClasses: HashSet<Decl>): Unit {
        for (decl in classDecl.GetMemberDecls()) {
            if (let Some(varDecl) <- (decl as VarDecl)) {
                if (!varDecl.TestAttr(Attribute.PRIVATE) && varDecl.astKind != ASTKind.PROP_DECL) {
                    out.add(varDecl)
                }
            }
        }
        for (inheritedType in classDecl.inheritedTypes) {
            if ((let Some(target) <- inheritedType.GetTarget()) &&
                (let Some(superClass) <- (target as ClassDecl))) {
                if (!superClasses.contains(superClass)) {
                    superClasses.add(superClass)
                    GetNonFuncDeclsInSuperClass(superClass, out, superClasses)
                } else {
                    return
                }
            }
        }
    }
}
