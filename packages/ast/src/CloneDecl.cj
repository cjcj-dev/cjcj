package cjcj::ast

extend ASTCloner {
    private func cloneFuncBody(node: Option<FuncBody>, visitFunc: (Node, Node) -> Unit): Option<FuncBody> {
        if (let Some(value) <- node) {
            return CloneNode(value, visitFunc) as FuncBody
        }
        return None
    }

    func CloneDecl(source: Decl, visitFunc: (Node, Node) -> Unit): Decl {
        let target: Decl = match (source) {
            case _: GenericParamDecl => GenericParamDecl()
            case _: PropDecl => PropDecl()
            case _: MacroExpandParam => MacroExpandParam()
            case _: ThisParam => ThisParam()
            case _: FuncParam => FuncParam()
            case _: VarDecl => VarDecl()
            case _: FuncDecl => FuncDecl()
            case _: StructDecl => StructDecl()
            case _: ClassDecl => ClassDecl()
            case _: InterfaceDecl => InterfaceDecl()
            case _: EnumDecl => EnumDecl()
            case _: PrimaryCtorDecl => PrimaryCtorDecl()
            case _: ExtendDecl => ExtendDecl()
            case _: MacroExpandDecl => MacroExpandDecl()
            case _: VarWithPatternDecl => VarWithPatternDecl()
            case _: TypeAliasDecl => TypeAliasDecl()
            case asmDecl: GlobalAsmDecl => CloneGlobalAsmDecl(asmDecl, visitFunc)
            case _ => InvalidDecl(source.begin)
        }
        CopyNodeField(source, target)
        copyCommon(source, target, visitFunc)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        visitFunc(source, target)
        return target
    }

    func CloneFuncBody(source: FuncBody, visitFunc: (Node, Node) -> Unit): FuncBody {
        let target = FuncBody()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    func CloneClassBody(source: ClassBody, visitFunc: (Node, Node) -> Unit): ClassBody {
        let target = ClassBody()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    func CloneStructBody(source: StructBody, visitFunc: (Node, Node) -> Unit): StructBody {
        let target = StructBody()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    func CloneInterfaceBody(source: InterfaceBody, visitFunc: (Node, Node) -> Unit): InterfaceBody {
        let target = InterfaceBody()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    func CloneFuncParamList(source: FuncParamList, visitFunc: (Node, Node) -> Unit): FuncParamList {
        let target = FuncParamList()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    func copyDecl(source: Node, target: Node, visitFunc: (Node, Node) -> Unit): Unit {
        if (let Some(src) <- (source as InheritableDecl)) {
            if (let Some(dst) <- (target as InheritableDecl)) {
                dst.upperBoundPos = src.upperBoundPos
                for (ty in src.inheritedTypes) { if (let Some(cloned) <- (CloneNode(ty, visitFunc) as Type)) { dst.inheritedTypes.add(cloned) } }
            }
        }
        if (let Some(src) <- (source as BuiltInDecl)) {
            if (let Some(dst) <- (target as BuiltInDecl)) { dst.builtinType = src.builtinType }
        }
        if (let Some(src) <- (source as GenericParamDecl)) {
            if (let Some(dst) <- (target as GenericParamDecl)) { dst.commaPos = src.commaPos }
        }
        if (let Some(src) <- (source as VarDeclAbstract)) {
            if (let Some(dst) <- (target as VarDeclAbstract)) {
                dst.typeNode = cloneType(src.typeNode, visitFunc)
                dst.colonPos = src.colonPos
                dst.initializer = CloneExpr(src.initializer, visitFunc)
                dst.assignPos = src.assignPos
                dst.isVar = src.isVar
                dst.isConst = src.isConst
            }
        }
        if (let Some(src) <- (source as VarDecl)) {
            if (let Some(dst) <- (target as VarDecl)) {
                dst.parentPattern = src.parentPattern
                dst.isIdentifierCompilerAdd = src.isIdentifierCompilerAdd
                dst.isResourceVar = src.isResourceVar
                dst.isMemberParam = src.isMemberParam
            }
        }
        if (let Some(src) <- (source as VarWithPatternDecl)) {
            if (let Some(dst) <- (target as VarWithPatternDecl)) { dst.irrefutablePattern = clonePattern(src.irrefutablePattern, visitFunc) }
        }
        if (let Some(src) <- (source as FuncParam)) {
            if (let Some(dst) <- (target as FuncParam)) {
                dst.notMarkPos = src.notMarkPos
                dst.assignment = CloneExpr(src.assignment, visitFunc)
                dst.commaPos = src.commaPos
                dst.desugarDecl = if (let Some(decl) <- src.desugarDecl) { CloneNode(decl, visitFunc) as FuncDecl } else { None }
                dst.isNamedParam = src.isNamedParam
                dst.hasLetOrVar = src.hasLetOrVar
                dst.isPropSetterValue = src.isPropSetterValue
            }
        }
        if (let Some(src) <- (source as EnumDecl)) {
            if (let Some(dst) <- (target as EnumDecl)) {
                dst.leftCurlPos = src.leftCurlPos
                dst.bodyScope = if (let Some(bodyScope) <- src.bodyScope) { CloneNode(bodyScope, visitFunc) as DummyBody } else { None }
                for (decl in src.constructors) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.constructors.add(cloned) } }
                for (pos in src.bitOrPosVector) { dst.bitOrPosVector.add(pos) }
                for (decl in src.members) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.members.add(cloned) } }
                dst.rightCurlPos = src.rightCurlPos
                dst.hasArguments = src.hasArguments
                dst.hasEllipsis = src.hasEllipsis
                dst.ellipsisPos = src.ellipsisPos
            }
        }
        if (let Some(src) <- (source as TypeAliasDecl)) {
            if (let Some(dst) <- (target as TypeAliasDecl)) {
                dst.assignPos = src.assignPos
                dst.typeNode = cloneType(src.typeNode, visitFunc)
            }
        }
        if (let Some(src) <- (source as FuncParamList)) {
            if (let Some(dst) <- (target as FuncParamList)) {
                dst.leftParenPos = src.leftParenPos
                dst.receiverModal = src.receiverModal
                dst.receiverPos = src.receiverPos
                dst.receiverCommaPos = src.receiverCommaPos
                if (let Some(tp) <- src.thisParam) { dst.thisParam = CloneNode(tp, visitFunc) as ThisParam }
                for (param in src.params) { if (let Some(cloned) <- (CloneNode(param, visitFunc) as FuncParam)) { dst.params.add(cloned) } }
                dst.rightParenPos = src.rightParenPos
                dst.variadicArgIndex = src.variadicArgIndex
                dst.hasVariableLenArg = src.hasVariableLenArg
            }
        }
        if (let Some(src) <- (source as FuncBody)) {
            if (let Some(dst) <- (target as FuncBody)) {
                for (params in src.paramLists) { if (let Some(cloned) <- (CloneNode(params, visitFunc) as FuncParamList)) { dst.paramLists.add(cloned) } }
                dst.doubleArrowPos = src.doubleArrowPos
                dst.colonPos = src.colonPos
                dst.retType = cloneType(src.retType, visitFunc)
                dst.body = cloneBlock(src.body, visitFunc)
                dst.hasSerializedBody = src.hasSerializedBody
                dst.generic = if (let Some(generic) <- src.generic) {
                    CloneGeneric(generic, visitFunc)
                } else {
                    None
                }
                dst.funcDecl = src.funcDecl
                src.CopyCapturedVarsTo(dst)
                dst.outerFunc = src.outerFunc
                dst.parentClassLike = src.parentClassLike
                dst.parentStruct = src.parentStruct
                dst.parentEnum = src.parentEnum
                dst.captureKind = src.captureKind
            }
        }
        if (let Some(src) <- (source as FuncDecl)) {
            if (let Some(dst) <- (target as FuncDecl)) {
                dst.leftParenPos = src.leftParenPos
                dst.rightParenPos = src.rightParenPos
                dst.funcBody = cloneFuncBody(src.funcBody, visitFunc)
                if (let Some(body) <- dst.funcBody) { body.funcDecl = dst }
                dst.ownerFunc = src.ownerFunc
                dst.propDecl = src.propDecl
                dst.modal = src.modal
                dst.overflowStrategy = src.overflowStrategy
                dst.constructorCall = src.constructorCall
                dst.op = src.op
                dst.variadicArgIndex = src.variadicArgIndex
                dst.hasVariableLenArg = src.hasVariableLenArg
                dst.isConst = src.isConst
                dst.isSetter = src.isSetter
                dst.isGetter = src.isGetter
                dst.isInline = src.isInline
                dst.isWasmJsHandleIntrinsic = src.isWasmJsHandleIntrinsic
                dst.isMainInvoke = src.isMainInvoke
                dst.isTestEntry = src.isTestEntry
                dst.isFastNative = src.isFastNative
                dst.isReExportedOrRenamed = src.isReExportedOrRenamed
                dst.isFrozen = src.isFrozen
            }
        }
        if (let Some(src) <- (source as MacroDecl)) {
            if (let Some(dst) <- (target as MacroDecl)) {
                dst.funcBody = cloneFuncBody(src.funcBody, visitFunc)
                dst.desugarDecl = if (let Some(decl) <- src.desugarDecl) { CloneNode(decl, visitFunc) as FuncDecl } else { None }
            }
        }
        if (let Some(src) <- (source as MainDecl)) {
            if (let Some(dst) <- (target as MainDecl)) {
                dst.funcBody = cloneFuncBody(src.funcBody, visitFunc)
                dst.desugarDecl = if (let Some(decl) <- src.desugarDecl) { CloneNode(decl, visitFunc) as FuncDecl } else { None }
                dst.overflowStrategy = src.overflowStrategy
                dst.isFastNative = src.isFastNative
            }
        }
        if (let Some(src) <- (source as PrimaryCtorDecl)) {
            if (let Some(dst) <- (target as PrimaryCtorDecl)) {
                dst.funcBody = cloneFuncBody(src.funcBody, visitFunc)
                dst.overflowStrategy = src.overflowStrategy
                dst.hasVariableLenArg = src.hasVariableLenArg
                dst.isFastNative = src.isFastNative
                dst.isConst = src.isConst
            }
        }
        if (let Some(src) <- (source as PropDecl)) {
            if (let Some(dst) <- (target as PropDecl)) {
                dst.leftCurlPos = src.leftCurlPos
                for (getter in src.getters) { if (let Some(cloned) <- (CloneNode(getter, visitFunc) as FuncDecl)) { dst.getters.add(cloned) } }
                for (setter in src.setters) { if (let Some(cloned) <- (CloneNode(setter, visitFunc) as FuncDecl)) { dst.setters.add(cloned) } }
                dst.rightCurlPos = src.rightCurlPos
            }
        }
        if (let Some(src) <- (source as StructBody)) {
            if (let Some(dst) <- (target as StructBody)) {
                dst.leftCurlPos = src.leftCurlPos
                for (decl in src.decls) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.decls.add(cloned) } }
                dst.rightCurlPos = src.rightCurlPos
            }
        }
        if (let Some(src) <- (source as StructDecl)) {
            if (let Some(dst) <- (target as StructDecl)) { dst.body = if (let Some(body) <- src.body) { CloneNode(body, visitFunc) as StructBody } else { None } }
        }
        if (let Some(src) <- (source as InterfaceBody)) {
            if (let Some(dst) <- (target as InterfaceBody)) {
                dst.leftCurlPos = src.leftCurlPos
                for (decl in src.decls) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.decls.add(cloned) } }
                dst.rightCurlPos = src.rightCurlPos
            }
        }
        if (let Some(src) <- (source as ClassLikeDecl)) {
            if (let Some(dst) <- (target as ClassLikeDecl)) {
                for (decl in src.subDecls) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.subDecls.add(cloned) } }
            }
        }
        if (let Some(src) <- (source as InterfaceDecl)) {
            if (let Some(dst) <- (target as InterfaceDecl)) { dst.body = if (let Some(body) <- src.body) { CloneNode(body, visitFunc) as InterfaceBody } else { None } }
        }
        if (let Some(src) <- (source as ClassBody)) {
            if (let Some(dst) <- (target as ClassBody)) {
                dst.leftCurlPos = src.leftCurlPos
                for (decl in src.decls) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.decls.add(cloned) } }
                dst.rightCurlPos = src.rightCurlPos
            }
        }
        if (let Some(src) <- (source as ClassDecl)) {
            if (let Some(dst) <- (target as ClassDecl)) { dst.body = if (let Some(body) <- src.body) { CloneNode(body, visitFunc) as ClassBody } else { None } }
        }
        if (let Some(src) <- (source as ExtendDecl)) {
            if (let Some(dst) <- (target as ExtendDecl)) {
                dst.extendedType = cloneType(src.extendedType, visitFunc)
                dst.wherePos = src.wherePos
                dst.bodyScope = if (let Some(bodyScope) <- src.bodyScope) { CloneNode(bodyScope, visitFunc) as DummyBody } else { None }
                dst.leftCurlPos = src.leftCurlPos
                for (decl in src.members) { if (let Some(cloned) <- (CloneNode(decl, visitFunc) as Decl)) { dst.members.add(cloned) } }
                dst.rightCurlPos = src.rightCurlPos
            }
        }
    }
}
