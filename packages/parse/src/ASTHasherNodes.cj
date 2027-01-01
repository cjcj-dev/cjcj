package cjcj::parse

import cjcj::utils.{CJC_ASSERT, OverflowStrategyIndex}

extend ASTHasherImpl {
    func HashVarDeclAbstract(vda: VarDeclAbstract, mode!: Int64 = ALL): Unit {
        HashDecl(vda, mode: mode)
        SuperHash(vda.typeNode, mode: mode)
        SuperHash(vda.initializer, mode: mode)
        SuperHash(vda.isVar, mode: mode)
    }

    func HashNode(node: Node, mode!: Int64 = ALL): Unit {
        SuperHash(Int64(ASTKindIndex(node.astKind)), mode: mode)
        SuperHash(node.scopeName, mode: mode)
        SuperHash(node.exportId, mode: mode)
        SuperHash(node.scopeLevel, mode: mode)

        let nonSemaAttr: Array<Attribute> = [
            Attribute.ABSTRACT, Attribute.CONSTRUCTOR, Attribute.DEFAULT, Attribute.ENUM_CONSTRUCTOR,
            Attribute.INTERNAL, Attribute.FOREIGN, Attribute.COMMON, Attribute.SPECIFIC, Attribute.GENERIC,
            Attribute.GLOBAL, Attribute.INTRINSIC, Attribute.JAVA_FOREIGN,
            Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT, Attribute.MACRO_FUNC, Attribute.MUT,
            Attribute.NUMERIC_OVERFLOW, Attribute.OPERATOR, Attribute.PRIVATE, Attribute.PUBLIC, Attribute.PROTECTED,
            Attribute.STATIC, Attribute.TOOL_ADD, Attribute.UNSAFE
        ]
        for (attr in nonSemaAttr) {
            SuperHash(node.TestAttr(attr))
        }
    }

    private func HashSourceFile(node: Node, mode: Int64): Unit {
        if (mode == NON_POSITION) { return }
        match (node.begin.GetStatus()) {
            case PositionStatus.IGNORE => ()
            case _ =>
                if (let Some(file) <- node.curFile) {
                    SuperHash(TrimPackagePath(file.filePath), mode: mode)
                } else {
                    CJC_ASSERT(false)
                    throw NoneValueException()
                }
        }
    }

    func HashTarget(target: Option<Decl>, mode: Int64): Unit {
        let decl = target ?? (return)
        SuperHash(decl.rawMangleName, mode: mode)
        if (let Some(ty) <- decl.GetTy()) {
            SuperHash(ty.String(), mode: mode)
        } else {
            CJC_ASSERT(false)
            throw NoneValueException()
        }
    }

    func HashExpr(expr: Expr, mode!: Int64 = ALL): Unit {
        SuperHash(expr.begin, mode: mode)
        SuperHash(expr.end, mode: mode)
        HashSourceFile(expr, mode)
        HashNode(expr, mode: mode)
        SuperHash(expr.semiPos, mode: mode)
        SuperHash(expr.hasSemi, mode: mode)
    }

    func HashAnnotation(anno: Annotation, mode!: Int64 = ALL): Unit {
        HashNode(anno, mode: mode)
        SuperHash(anno.kind, mode: NON_POSITION)
        SuperHash(anno.identifier.Val(), mode: NON_POSITION)
        SuperHash(anno.args, mode: NON_POSITION)
        SuperHash(Int64(OverflowStrategyIndex(anno.overflowStrategy)), mode: NON_POSITION)
        SuperHash(anno.definedPackage, mode: NON_POSITION)
        SuperHash(anno.condExpr, mode: NON_POSITION)
        SuperHash(anno.isCompileTimeVisible, mode: NON_POSITION)
        SuperHash(anno.attrCommas, mode: NON_POSITION)
        for (att in anno.attrs) {
            CombineHash(att)
        }
    }

    func HashDecl(decl: Decl, mode!: Int64 = ALL): Unit {
        HashNode(decl, mode: mode)
        SuperHash(decl.modifiers, mode: mode)
        SuperHash(decl.annotations, mode: mode)
        SuperHash(decl.identifier.Val(), mode: mode)
        SuperHash(decl.generic, mode: mode)
        HashSourceFile(decl, mode)
    }

    func HashFuncArg(funcArg: FuncArg, mode!: Int64 = ALL): Unit {
        HashNode(funcArg, mode: mode)
        SuperHash(funcArg.name, mode: mode)
        SuperHash(funcArg.expr, mode: mode)
        SuperHash(funcArg.withInout, mode: mode)
    }

    func HashFuncBody(funcBody: FuncBody, mode!: Int64 = ALL): Unit {
        HashNode(funcBody, mode: mode)
        SuperHash(funcBody.paramLists, mode: mode)
        SuperHash(funcBody.retType, mode: mode)
        SuperHash(funcBody.body, mode: mode)
        SuperHash(funcBody.generic, mode: mode)
    }

    func HashReceiverModal(list: FuncParamList, mode: Int64): Unit {
        if (let Some(modal) <- list.receiverModal) {
            SuperHash(modal.local.WireValue(), mode: mode)
        }
    }

    func HashFuncParamList(fpl: FuncParamList, mode!: Int64 = ALL): Unit {
        HashNode(fpl, mode: mode)
        HashReceiverModal(fpl, mode)
        SuperHash(fpl.params, mode: mode)
        SuperHash(fpl.variadicArgIndex, mode: mode)
        SuperHash(fpl.hasVariableLenArg, mode: mode)
    }

    func HashGeneric(ge: Generic, mode!: Int64 = ALL): Unit {
        HashNode(ge, mode: mode)
        SuperHash(ge.typeParameters, mode: mode)
        SuperHash(ge.genericConstraints, mode: mode)
    }

    func HashGenericConstraint(gc: GenericConstraint, mode!: Int64 = ALL): Unit {
        HashNode(gc, mode: mode)
        SuperHash(gc.refType, mode: mode)
        SuperHash(gc.upperBounds, mode: mode)
    }

    func HashImportSpec(importSpecValue: ImportSpec, mode!: Int64 = ALL): Unit {
        HashNode(importSpecValue, mode: mode)
        let im = importSpecValue.content
        if (im.kind != ImportKind.IMPORT_MULTI) {
            SuperHash(im.kind, mode: mode)
            SuperHash(im.prefixPaths, mode: mode)
            SuperHash(im.identifier.Val(), mode: mode)
            SuperHash(im.aliasName, mode: mode)
        } else {
            SuperHash(im.kind, mode: mode)
            SuperHash(im.prefixPaths, mode: mode)
            SuperHash(im.leftCurlPos, mode: mode)
            SuperHash(im.rightCurlPos, mode: mode)
            for (item in im.items) {
                SuperHash(item.kind, mode: mode)
                SuperHash(item.prefixPaths, mode: mode)
                SuperHash(item.identifier.Val(), mode: mode)
                SuperHash(item.aliasName.Val(), mode: mode)
            }
        }
        SuperHash(im.hasDoubleColon, mode: mode)
    }

    func HashPackageSpec(ps: PackageSpec, mode!: Int64 = ALL): Unit {
        HashNode(ps, mode: mode)
        SuperHash(ps.prefixPaths, mode: mode)
        SuperHash(ps.packageName, mode: mode)
        SuperHash(ps.hasMacro, mode: mode)
        SuperHash(ps.hasDoubleColon, mode: mode)
    }

    func HashMatchCase(mc: MatchCase, mode!: Int64 = ALL): Unit {
        HashNode(mc, mode: mode)
        SuperHash(mc.patterns, mode: mode)
        SuperHash(mc.patternGuard, mode: mode)
        SuperHash(mc.wherePos, mode: mode)
        SuperHash(mc.arrowPos, mode: mode)
        SuperHash(mc.exprOrDecls, mode: mode)
    }

    func HashMatchCaseOther(mco: MatchCaseOther, mode!: Int64 = ALL): Unit {
        HashNode(mco, mode: mode)
        SuperHash(mco.matchExpr, mode: mode)
        SuperHash(mco.arrowPos, mode: mode)
        SuperHash(mco.exprOrDecls, mode: mode)
    }

    func HashPackage(p: Package, mode!: Int64 = ALL): Unit {
        for (file in p.files) {
            var hasExplicitImport = false
            for (importSpec in file.imports) {
                if (!importSpec.TestAttr(Attribute.IMPLICIT_ADD)) {
                    if (!hasExplicitImport) {
                        SuperHash(TrimPackagePath(file.filePath), mode: mode)
                        hasExplicitImport = true
                    }
                    HashImportSpec(importSpec, mode: mode)
                }
            }
            if (let Some(pkgSpec) <- file.packageSpec) {
                HashPackageSpec(pkgSpec, mode: NON_POSITION)
            }
        }
    }

    func HashFuncDecl(fd: FuncDecl, mode!: Int64 = ALL): Unit {
        HashDecl(fd, mode: mode)
        SuperHash(fd.funcBody, mode: mode)
        SuperHash(Int64(TokenKindIndex(fd.op)), mode: mode)
    }

    func HashVarWithPatternDecl(vwp: VarWithPatternDecl, mode!: Int64 = ALL): Unit {
        HashVarDeclAbstract(vwp, mode: mode)
        SuperHash(vwp.irrefutablePattern, mode: mode)
    }

    func HashFuncParam(fp: FuncParam, mode!: Int64 = ALL): Unit {
        HashVarDecl(fp, mode: mode)
        SuperHash(fp.assignment, mode: mode)
        SuperHash(fp.isNamedParam, mode: mode)
        SuperHash(fp.hasLetOrVar, mode: mode)
    }

    func HashVarDecl(vd: VarDecl, mode!: Int64 = ALL): Unit {
        HashVarDeclAbstract(vd, mode: mode)
        SuperHash(vd.isIdentifierCompilerAdd, mode: mode)
        SuperHash(vd.isResourceVar, mode: mode)
        SuperHash(vd.isMemberParam, mode: mode)
    }

    func HashGenericParamDecl(gpd: GenericParamDecl, mode!: Int64 = ALL): Unit {
        HashDecl(gpd, mode: mode)
    }
}
