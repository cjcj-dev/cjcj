package cjcj::parse

import cjcj::utils.CJC_ASSERT
import std.collection.*
import std.sort.*

extend ASTHasherImpl {
    static func IsConsideredInBodyHash(anno: Annotation): Bool {
        match (anno.kind) {
            case AnnotationKind.ATTRIBUTE => return false
            case AnnotationKind.NUMERIC_OVERFLOW | AnnotationKind.FASTNATIVE | AnnotationKind.ANNOTATION |
                AnnotationKind.ARKTS | AnnotationKind.ARKTS_REST_PARAM | AnnotationKind.ARKTS_WRITE_ONLY |
                AnnotationKind.ARKTS_RAW_VALUE | AnnotationKind.ARKTS_HAS_THIS |
                AnnotationKind.JS | AnnotationKind.JS_EXPORT |
                AnnotationKind.CUSTOM | AnnotationKind.DEPRECATED | AnnotationKind.FROZEN |
                AnnotationKind.NO_HEAP_ALLOC | AnnotationKind.NO_WRITE_BARRIER |
                AnnotationKind.NO_WRITE_BARRIER_REC | AnnotationKind.NO_STACK_GROW |
                AnnotationKind.SYSTEM_STACK | AnnotationKind.RUNTIME_FN => return true
            case AnnotationKind.C | AnnotationKind.CALLING_CONV | AnnotationKind.INTRINSIC |
                AnnotationKind.JAVA | AnnotationKind.OBJ_C | AnnotationKind.JAVA_MIRROR | AnnotationKind.JAVA_IMPL |
                AnnotationKind.OBJ_C_MIRROR | AnnotationKind.OBJ_C_IMPL | AnnotationKind.FOREIGN_NAME |
                AnnotationKind.WHEN => return !anno.args.isEmpty()
            case _ =>
                CJC_ASSERT(false)
                return false
        }
    }

    func HashAnnotationsDeclBody(annos: ArrayList<Annotation>): Unit {
        if (annos.isEmpty()) { return }
        let sigAnnos = ArrayList<Annotation>()
        var overflowAnnotationIndex: Option<Int64> = None
        for (anno in annos) {
            if (!ASTHasherImpl.IsConsideredInBodyHash(anno)) {
                continue
            }
            if (anno.kind == AnnotationKind.NUMERIC_OVERFLOW) {
                if (let Some(index) <- overflowAnnotationIndex) {
                    sigAnnos[index] = anno
                    continue
                }
                overflowAnnotationIndex = sigAnnos.size
            }
            sigAnnos.add(anno)
        }
        sort(sigAnnos, by: { left: Annotation, right: Annotation =>
            left.identifier.Val().compare(right.identifier.Val())
        }, stable: true)
        for (anno in sigAnnos) {
            HashAnnotation(anno, mode: NON_POSITION)
        }
    }

    func HashDeclBody(decl: Decl): Unit {
        if (let Some(generic) <- decl.generic && decl.astKind != ASTKind.EXTEND_DECL) {
            // Both passes contribute to the existing declaration hash.
            HashConstraints(generic, passes: 2)
        }
        HashAnnotationsDeclBody(decl.annotations)
    }

    static func SortTypes(upperBounds: ArrayList<Type>): ArrayList<Type> {
        let uppers = upperBounds.clone()
        sort(uppers, by: { left: Type, right: Type =>
            left.ToString().compare(right.ToString())
        }, stable: true)
        return uppers
    }

    func HashGenericConstraints(gc: GenericConstraint): Unit {
        SuperHash(gc.refType, mode: NON_POSITION)
        SuperHash(ASTHasherImpl.SortTypes(gc.upperBounds), mode: NON_POSITION)
    }

    func HashTypeAlias(decl: TypeAliasDecl): Unit {
        HashDeclBody(decl)
        SuperHash(decl.typeNode, mode: NON_POSITION)
    }

    func HashConstraints(g: Generic, passes!: Int64 = 1): Unit {
        if (g.genericConstraints.isEmpty()) { return }
        let constraints = ArrayList<(String, GenericConstraint)>(g.genericConstraints.size)
        for (constraintNode in g.genericConstraints) {
            constraints.add((constraintNode.refType?.ToString() ?? "", constraintNode))
        }
        sort(constraints, by: { left: (String, GenericConstraint), right: (String, GenericConstraint) =>
            left[0].compare(right[0])
        }, stable: true)
        for (_ in 0..passes) {
            for ((_, constraint) in constraints) { HashGenericConstraints(constraint) }
        }
    }

    func HashSpecificModifiers(decl: Decl, kinds: Array<TokenKind>): Unit {
        let mods = ArrayList<Int64>()
        var impliedOpen = false
        var hasOpen = false
        var hashVisibilityModifier = false
        for (mod in decl.modifiers) {
            if (In(kinds, mod.modifier)) {
                mods.add(TokenKindIndex(mod.modifier))
                if (mod.modifier == TokenKind.ABSTRACT) {
                    impliedOpen = true
                } else if (mod.modifier == TokenKind.OPEN) {
                    hasOpen = true
                } else if (mod.modifier == TokenKind.SEALED) {
                    impliedOpen = true
                }
            }
            if (mod.modifier == TokenKind.PUBLIC || mod.modifier == TokenKind.PROTECTED ||
                mod.modifier == TokenKind.PRIVATE || mod.modifier == TokenKind.INTERNAL) {
                hashVisibilityModifier = true
            }
        }
        if (In(kinds, TokenKind.PUBLIC)) {
            if (let Some(outer) <- decl.outerDecl) {
                if (outer.astKind == ASTKind.INTERFACE_DECL) {
                    hashVisibilityModifier = true
                    mods.add(TokenKindIndex(TokenKind.PUBLIC))
                }
            }
        }
        if (In(kinds, TokenKind.INTERNAL) && !hashVisibilityModifier) {
            mods.add(TokenKindIndex(TokenKind.INTERNAL))
        }
        if (In(kinds, TokenKind.OPEN) && impliedOpen && !hasOpen) {
            mods.add(TokenKindIndex(TokenKind.OPEN))
        }
        sort(mods, by: { left: Int64, right: Int64 =>
            left.compare(right)
        }, stable: true)
        for (mod in mods) {
            CombineHash(mod)
        }
    }

    func HashBodyOfFuncLike(funcBody: FuncBody, srcInfo: (Bool, Bool)): Unit {
        let mode = if (srcInfo[0] || srcInfo[1]) { ALL } else { NON_POSITION }
        if (let Some(list) <- funcBody.paramLists.get(0)) {
            HashBodyParameters(list, mode, srcInfo[0])
        }
        if (let Some(body) <- funcBody.body) {
            let _ = CombineTwoHashes(Hash(body, mode: mode))
        }
    }

    private func HashBodyParameters(list: FuncParamList, mode: Int64, includePosition: Bool): Unit {
        HashReceiverModal(list, NON_POSITION)
        for (param in list.params) {
            if (!param.isNamedParam && !param.hasLetOrVar) {
                CombineHash(param.identifier.Val())
            }
            if (let Some(annotations) <- param.GetAnnotationsOrNone()) {
                let considered = ArrayList<Annotation>()
                for (anno in annotations) {
                    if (ASTHasherImpl.IsConsideredInBodyHash(anno)) { considered.add(anno) }
                }
                HashAnnotationsNoOrder(considered)
            }
            let _ = CombineTwoHashes(Hash(param.assignment, mode: mode))
            if (includePosition) {
                CombineHash(param.begin)
            }
        }
    }

    func BodyHashAnnotations(annos: ArrayList<Annotation>): Unit {
        if (annos.isEmpty()) { return }
        let cons = ArrayList<Annotation>()
        var overflowAnnotation: Option<Annotation> = None
        for (anno in annos) {
            if (anno.kind == AnnotationKind.NUMERIC_OVERFLOW) {
                overflowAnnotation = anno
                continue
            }
            if (anno.kind != AnnotationKind.ANNOTATION) {
                cons.add(anno)
            }
        }
        if (let Some(overflowValue) <- overflowAnnotation) {
            cons.add(overflowValue)
        }
        HashAnnotationsNoOrder(cons)
    }

    func HashAnnotationsNoOrder(annos: ArrayList<Annotation>): Unit {
        if (annos.isEmpty()) { return }
        let hashes = ArrayList<UInt64>(annos.size)
        for (anno in annos) {
            let p = ASTHasherImpl()
            p.HashAnnotation(anno, mode: NON_POSITION)
            hashes.add(p.value)
        }
        sort(hashes, by: { left: UInt64, right: UInt64 =>
            left.compare(right)
        }, stable: true)
        for (hashValue in hashes) {
            let _ = CombineTwoHashes(hashValue)
        }
    }

    func SrcUseHashAnnotations(annos: ArrayList<Annotation>): Unit {
        if (annos.isEmpty()) { return }
        let cons = ArrayList<Annotation>()
        for (anno in annos) {
            if (anno.kind == AnnotationKind.ANNOTATION || IsWasmJsAnnotationKind(anno.kind)) {
                cons.add(anno)
            }
        }
        HashAnnotationsNoOrder(cons)
    }

    func HashMemberSignature(decl: Decl, forExport!: Bool = false): Unit {
        if (forExport && (let Some(fd) <- (decl as FuncDecl))) {
            CombineHash(fd.GetHashOrNone()?.sig ?? 0u64)
            HashFunctionInterface(fd)
            return
        }
        SuperHash(decl.identifier.Val(), mode: NON_POSITION)
        SuperHash(decl.generic, mode: NON_POSITION)
        if (let Some(funcDeclValue) <- (decl as FuncDecl)) {
            let body = funcDeclValue.funcBody ?? return ()
            if (let Some(list) <- body.paramLists.get(0)) {
                HashReceiverModal(list, NON_POSITION)
                SuperHash(list.params, mode: NON_POSITION)
            }
            if (let Some(retType) <- body.retType) {
                SuperHash(retType, mode: NON_POSITION)
            } else {
                SuperHash(body.body, mode: NON_POSITION)
            }
        } else if (let Some(propDeclValue) <- (decl as PropDecl)) {
            SuperHash(propDeclValue.typeNode, mode: NON_POSITION)
            HashSpecificModifiers(decl, [TokenKind.MUT])
        } else {
            CJC_ASSERT(false)
        }
    }

    func HashFunctionInterface(decl: FuncDecl): Unit {
        CombineHash(decl.identifier.Val())
        CombineHash(decl.GetTy()?.String() ?? "")
        CombineHash(decl.TestAttr(Attribute.UNSAFE))
        CombineHash(decl.isFastNative)
        if (let Some(body) <- decl.funcBody) {
            for (list in body.paramLists) {
                HashReceiverModal(list, NON_POSITION)
                CombineHash(list.params.size)
                for (param in list.params) {
                    CombineHash(param.isNamedParam)
                    if (param.isNamedParam) { CombineHash(param.identifier.Val()) }
                    CombineHash(param.desugarDecl.isSome())
                }
            }
        }
    }
}

private func In(kinds: Array<TokenKind>, kind: TokenKind): Bool {
    for (value in kinds) {
        if (value == kind) {
            return true
        }
    }
    return false
}
