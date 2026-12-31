package cjcj::parse

import cjcj::ast.Node
import cjcj::ast.IsMirror
import cjcj::ast.SortModifierByPos
import std.collection.*

extend Parser {
    func ParsePropDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): PropDecl {
        let ret = PropDecl()
        try (cs = ChainScope(this, ret)) {
            let key = ExpectView(TokenKind.PROP, "expected 'prop'")
            ret.keywordPos = key.Begin()
            ret.begin = key.Begin()
            CheckDeclarationInScope(scopeKind, DefKind.PROPERTY)
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            ret.begin = key.Begin()
            ret.identifier = ExpectIdentifierWithPos(ret)
            if (Skip(TokenKind.COLON)) {
                ret.colonPos = lastView.Begin()
                ret.typeNode = ParseType(compileOptions.IsLocalModeAnalysis())
            } else {
                // C++ anchor: cangjie_compiler/src/Parse/Parser.cpp:416-419
                ret.typeNode = InvalidType(PeekView().Begin())
                DiagExpectCharacter("':'", noteStr: "property declaration must declare type explicitly")
            }
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.PROPERTY))
            if (ret.TestAttr(Attribute.MUT)) {
                ret.isVar = true
            }
            let inClassLikeScope = ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) ||
                ScopeKindEquals(scopeKind, ScopeKind.INTERFACE_BODY)
            if (Skip(TokenKind.LCURL)) {
                ParsePropBody(modifiers, ret)
            } else if (inClassLikeScope || ScopeKindEquals(scopeKind, ScopeKind.UNKNOWN_SCOPE) ||
                ret.TestAttr(Attribute.COMMON)) {
                if (CanBeAbstract(ret, scopeKind)) {
                    ret.EnableAttr(Attribute.ABSTRACT)
                }
                if (let Some(typeNode) <- ret.typeNode) {
                    ret.end = typeNode.end
                }
            } else {
                if (!parseDeclFile) {
                    let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_character, Peek(), "'{'",
                        ConvertToken(Peek()))
                    builder.AddMainHintArguments("'{'")
                    builder.AddNote("property declaration must have body")
                    builder.Emit()
                    ret.EnableAttr(Attribute.HAS_BROKEN)
                }
                ret.end = if (let Some(expr) <- ret.initializer) {
                    expr.end
                } else if (let Some(ty) <- ret.typeNode) {
                    ty.end
                } else {
                    ret.identifier.End()
                }
            }
            SetDefaultFunc(scopeKind, ret)
        }
        return ret
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:2129-2221
    func CheckClassLikeFuncBodyAbstractness(decl: FuncDecl): Unit {
        let isCommon = decl.TestAttr(Attribute.COMMON)
        let outerDecl = decl.outerDecl ?? return ()
        let outerModifiers = outerDecl.modifiers
        let inAbstract = HasModifier(outerModifiers, TokenKind.ABSTRACT)
        let inCJMP = HasModifier(outerModifiers, TokenKind.SPECIFIC) ||
            HasModifier(outerModifiers, TokenKind.COMMON)
        let inAbstractCJMP = inAbstract && inCJMP
        let inObjCMirror = outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)
        let isJavaMirrorOrJavaMirrorSubtype =
            outerDecl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)

        if (HasModifier(decl.modifiers, TokenKind.ABSTRACT) && !isCommon && !inAbstractCJMP &&
            !isJavaMirrorOrJavaMirrorSubtype) {
            ParseDiagnoseRefactor(
                DiagKindRefactor.parse_explicitly_abstract_only_for_cjmp_abstract_class,
                decl, "function").Emit()
        }

        let funcBody = decl.funcBody ?? return ()
        if (let Some(_) <- funcBody.body) { return }
        if (decl.TestAttr(Attribute.CONSTRUCTOR)) {
            return
        }
        if (inObjCMirror) {
            decl.DisableAttr(Attribute.ABSTRACT)
            return
        }

        let inClass = outerDecl.astKind == ASTKind.CLASS_DECL
        let inAbstractCJMPClass = inAbstractCJMP && inClass
        if (inAbstractCJMP && !HasModifier(decl.modifiers, TokenKind.ABSTRACT)) {
            if (HasModifier(decl.modifiers, TokenKind.OPEN) && inAbstractCJMP &&
                !HasModifier(decl.modifiers, TokenKind.COMMON)) {
                DiagMissingBody(
                    "function",
                    if (!decl.identifier.Valid()) { "" } else { " '${decl.identifier.Val()}'" },
                    lastView.End())
            }
            decl.DisableAttr(Attribute.ABSTRACT)
        }

        if (isJavaMirrorOrJavaMirrorSubtype) {
            let ffiParser = FFIParserImpl(this)
            if (ffiParser.Java().IsAbstractFunction(decl, outerDecl)) {
                decl.EnableAttr(Attribute.ABSTRACT)
                return
            } else if (IsMirror(outerDecl)) {
                decl.DisableAttr(Attribute.ABSTRACT)
            }
        }

        if (!inAbstractCJMPClass) {
            var abstractModifier: Option<Modifier> = None
            for (modifier in decl.modifiers) {
                if (modifier.modifier == TokenKind.ABSTRACT) {
                    abstractModifier = modifier
                }
            }
            if (let Some(modifier) <- abstractModifier) {
                try (cs = ChainScope(this, decl)) {
                    DiagIllegalModifierInScope(modifier)
                }
                return
            }
        }

        if (isJavaMirrorOrJavaMirrorSubtype) {
            return
        }
        if (isCommon && outerDecl.astKind == ASTKind.INTERFACE_DECL) {
            decl.EnableAttr(Attribute.ABSTRACT)
            return
        }
        if (decl.TestAnyAttr(Attribute.FOREIGN, Attribute.INTRINSIC)) {
            return
        }

        if (funcBody.TestAttr(Attribute.HAS_BROKEN)) {
            return
        }
        if (decl.TestAttr(Attribute.ABSTRACT) || !decl.TestAttr(Attribute.FINALIZER)) {
            if (let None <- funcBody.retType) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_abstract_func_must_have_return_type, lastView.End()).Emit()
            }
        } else if (!isCommon) {
            decl.DisableAttr(Attribute.ABSTRACT)
            DiagMissingBody(
                "function",
                if (!decl.identifier.Valid()) { "" } else { " '${decl.identifier.Val()}'" },
                lastView.End())
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/Parser.cpp:444-490
    func CheckClassLikePropAbstractness(property: PropDecl): Unit {
        let outerDecl = property.outerDecl ?? return ()
        if (outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
            property.DisableAttr(Attribute.ABSTRACT)
            return
        }
        let isJavaMirrorOrJavaMirrorSubtype =
            outerDecl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)
        let isCommon = property.TestAttr(Attribute.COMMON)
        let outerModifiers = outerDecl.modifiers
        let inAbstract = HasModifier(outerModifiers, TokenKind.ABSTRACT)
        let inCJMP = HasModifier(outerModifiers, TokenKind.SPECIFIC) ||
            HasModifier(outerModifiers, TokenKind.COMMON)
        let inAbstractCJMP = inAbstract && inCJMP
        let inClass = outerDecl.astKind == ASTKind.CLASS_DECL
        let inAbstractCJMPClass = inAbstractCJMP && inClass
        let inObjCMirror = outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)

        if (HasModifier(property.modifiers, TokenKind.ABSTRACT) && !isCommon && !inAbstractCJMP &&
            !isJavaMirrorOrJavaMirrorSubtype) {
            ParseDiagnoseRefactor(
                DiagKindRefactor.parse_explicitly_abstract_only_for_cjmp_abstract_class,
                lastView.End(), "property").Emit()
        }
        if (inObjCMirror) {
            property.DisableAttr(Attribute.ABSTRACT)
            return
        }
        if (inAbstractCJMPClass && property.TestAttr(Attribute.ABSTRACT) &&
            !HasModifier(property.modifiers, TokenKind.ABSTRACT)) {
            property.DisableAttr(Attribute.ABSTRACT)
            return
        }
        if (HasModifier(property.modifiers, TokenKind.ABSTRACT) && !inAbstractCJMPClass) {
            var abstractModifier: Option<Modifier> = None
            for (modifier in property.modifiers) {
                if (modifier.modifier == TokenKind.ABSTRACT) {
                    abstractModifier = modifier
                }
            }
            if (let Some(modifier) <- abstractModifier) {
                try (cs = ChainScope(this, property)) {
                    DiagIllegalModifierInScope(modifier)
                }
            }
        }
    }

    private func CheckGetterAnnotations(annos: ArrayList<Annotation>, getter: Node): Unit {
        for (anno in annos) {
            if (!compileOptions.experimentalMode && IsArkTSOnlyAnnotationKind(anno.kind)) { continue }
            if (IsWasmJsAnnotationKind(anno.kind)) {
                DiagnoseWasmJsPlacement(anno, "a JavaScript import or export declaration")
            } else {
                DiagUnexpectedAnnoOn(anno, getter.begin, anno.identifier.Val(), "get")
            }
        }
    }

    private func CheckSetterAnnotations(annos: ArrayList<Annotation>, setter: Node): Unit {
        for (anno in annos) {
            if (!compileOptions.experimentalMode && IsArkTSOnlyAnnotationKind(anno.kind)) { continue }
            if (IsWasmJsAnnotationKind(anno.kind)) {
                DiagnoseWasmJsPlacement(anno, "a JavaScript import or export declaration")
            } else if (anno.kind != AnnotationKind.DEPRECATED) {
                DiagUnexpectedAnnoOn(anno, setter.begin, anno.identifier.Val(), "set")
            }
        }
    }

    private func SeeingPropMember(): Bool {
        return Seeing(TokenKind.IDENTIFIER) && (PeekView().Value() == "get" || PeekView().Value() == "set")
    }

    private func ParsePropBody(modifiers: ArrayList<Modifier>, propDecl: PropDecl): Unit {
        propDecl.leftCurlPos = lastView.Begin()
        var setter: Option<Node> = None
        var getter: Option<Node> = None
        while (true) {
            if (Skip(TokenKind.RCURL)) {
                propDecl.rightCurlPos = lastView.Begin()
                break
            }
            if (DetectPrematureEnd()) {
                DiagExpectedRightDelimiter("{", propDecl.leftCurlPos)
                break
            }
            let annos = ArrayList<Annotation>()
            ParseAnnotations(annos)
            let modis = ArrayList<Modifier>()
            ParseModifiers(modis)
            if (SeeingPropMember()) {
                if (PeekView().Value() == "get") {
                    if (let Some(prevGetter) <- getter) {
                        DiagDuplicatedGetOrSet(prevGetter, propDecl)
                    }
                    let res = ParsePropMemberDecl(modis)
                    CheckGetterAnnotations(annos, res)
                    for (anno in annos) { res.annotations.add(anno) }
                    res.outerDecl = propDecl
                    propDecl.getters.add(res)
                    getter = res
                    SkipSemi()
                    SetBeginToAnnotationsBegin(res, annos)
                } else {
                    if (let Some(prevSetter) <- setter) {
                        DiagDuplicatedGetOrSet(prevSetter, propDecl)
                    }
                    let res = ParsePropMemberDecl(modis)
                    CheckSetterAnnotations(annos, res)
                    for (anno in annos) { res.annotations.add(anno) }
                    res.outerDecl = propDecl
                    propDecl.setters.add(res)
                    setter = res
                    SkipSemi()
                    SetBeginToAnnotationsBegin(res, annos)
                }
            } else {
                DiagExpectedGetOrSetInProp(propDecl.begin)
                ConsumeUntilAny([TokenKind.NL, TokenKind.SEMI])
            }
        }
        propDecl.rightCurlPos = lastView.Begin()
        for (modifier in modifiers) {
            if (!HasModifier(propDecl.modifiers, modifier.modifier)) {
                propDecl.modifiers.add(modifier)
            }
        }
        propDecl.end = lastView.End()
    }

    private func ParsePropMemberDecl(modifiers: ArrayList<Modifier>): FuncDecl {
        let ret = FuncDecl()
        try (cs = ChainScope(this, ret)) {
            ret.identifier = ParseIdentifierFromToken(PeekView())
            ret.keywordPos = PeekView().Begin()
            ret.begin = PeekView().Begin()
            let isGetter = PeekView().Value() == "get"
            if (isGetter) {
                ret.isGetter = true
            } else {
                ret.isSetter = true
            }
            Next()
            ret.begin = lastView.Begin()
            if (!modifiers.isEmpty()) {
                var firstModifier = modifiers[0]
                for (modifier in modifiers) {
                    if (modifier < firstModifier) {
                        firstModifier = modifier
                    }
                }
                DiagExpectNoModifier(firstModifier)
                ret.begin = SortModifierByPos(modifiers)[0].begin
            }
            let scope = if (isGetter) { ScopeKind.PROP_MEMBER_GETTER_BODY } else { ScopeKind.PROP_MEMBER_SETTER_BODY }
            ret.funcBody = ParseFuncBody(scope)
            ArkTSParserImpl(this).CheckRestParamPlacement(ret, ret.funcBody, ret.annotations, scope)
            if (let Some(funcBody) <- ret.funcBody) {
                if (let None <- funcBody.body) {
                    DiagMissingBody(if (!ret.identifier.Valid()) { "" } else { "function" },
                        " '" + ret.identifier.Val() + "'", lastView.End())
                }
                ret.end = funcBody.end
            }
        }
        return ret
    }

    func ParsePropMemberBody(scopeKind: ScopeKind, fb: FuncBody): Unit {
        if (let Some(generic) <- fb.generic) {
            if (ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY)) {
                DiagGetOrSetCannotBeGeneric("getter", generic)
            }
            if (ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY)) {
                DiagGetOrSetCannotBeGeneric("setter", generic)
            }
        }
        if (!Seeing(TokenKind.LCURL)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_brace, Peek(), ConvertToken(Peek())).Emit()
            ConsumeUntilDecl(TokenKind.LCURL)
            if (!Seeing(TokenKind.LCURL)) {
                return
            }
        }
        fb.body = ParseBlock(ScopeKind.FUNC_BODY)
        if (let Some(block) <- fb.body) {
            fb.end = block.end
        }
    }

    func ParseConstructor(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): FuncDecl {
        let ret = FuncDecl()
        try (cs = ChainScope(this, ret)) {
            if (HasModifier(modifiers, TokenKind.STATIC)) {
                CheckNoDeprecatedAnno(annos, "static constructor")
            }
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            let key = ExpectView(TokenKind.INIT, "expected 'init'")
            ret.keywordPos = key.Begin()
            ret.begin = key.Begin()
            ret.identifier = SrcIdentifier("init", "init", key.Begin(), key.End(), false)
            ret.EnableAttr(Attribute.CONSTRUCTOR)
            if (HasModifier(modifiers, TokenKind.CONST)) {
                ret.isConst = true
            }
            ret.begin = if (ret.begin.IsZero()) { key.Begin() } else { ret.begin }
            CheckDeclarationInScope(scopeKind, DefKind.CONSTRUCTOR)
            let body = ParseFuncBody(scopeKind)
            ret.funcBody = body
            ret.end = body.end
            ArkTSParserImpl(this).CheckRestParamPlacement(ret, ret.funcBody, annos, scopeKind)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.CONSTRUCTOR))
            CheckVariableParams(ret)
            if (ret.TestAttr(Attribute.STATIC)) {
                ret.EnableAttr(Attribute.PRIVATE)
                if (!body.paramLists.isEmpty() && !body.paramLists[0].params.isEmpty()) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_static_init_can_not_accept_any_parameter,
                        body.paramLists[0]).Emit()
                }
            }
            ParseFuncDeclAnnos(annos, ret)
        }
        CheckConstructorBody(ret, scopeKind)
        return ret
    }

    func ParseFinalizer(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): FuncDecl {
        let ret = FuncDecl()
        try (cs = ChainScope(this, ret)) {
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            let tilde = ExpectView(TokenKind.BITNOT, "expected '~' before finalizer")
            let initTok = ExpectView(TokenKind.INIT, "expected 'init' after '~'")
            ret.keywordPos = initTok.Begin()
            ret.identifier = SrcIdentifier("~init", "~init", tilde.Begin(), initTok.End(), false)
            ret.EnableAttr(Attribute.FINALIZER)
            ret.begin = if (ret.begin.IsZero()) { tilde.Begin() } else { ret.begin }
            CheckDeclarationInScope(scopeKind, DefKind.FINALIZER)
            ret.funcBody = ParseFuncBody(scopeKind)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.FINALIZER))
            if (let Some(body) <- ret.funcBody) {
                if (!body.paramLists.isEmpty() && !body.paramLists[0].params.isEmpty()) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_finalizer_can_not_accept_any_parameter,
                        body.paramLists[0]).Emit()
                    ret.EnableAttr(Attribute.IS_BROKEN)
                }
                ret.end = body.end
                if (let None <- body.body) {
                    DiagMissingBody("finalizer", "", ret.end)
                    if (!parseDeclFile) {
                        ret.EnableAttr(Attribute.HAS_BROKEN)
                    }
                }
                if (let Some(retType) <- body.retType) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_invalid_return_type, retType, "finalizer").Emit()
                    ret.EnableAttr(Attribute.IS_BROKEN)
                }
            } else {
                DiagMissingBody("finalizer", "", ret.end)
                if (!parseDeclFile) {
                    ret.EnableAttr(Attribute.HAS_BROKEN)
                }
            }
            CheckNoDeprecatedAnno(annos, "~init")
            if (HasModifier(modifiers, TokenKind.UNSAFE)) {
                SetUnsafe(ret, modifiers: modifiers)
            }
        }
        return ret
    }

    func ParsePrimaryConstructor(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): PrimaryCtorDecl {
        if (HasModifier(modifiers, TokenKind.STATIC)) {
            CheckNoDeprecatedAnno(annos, "static constructor")
        }
        let ret = PrimaryCtorDecl()
        try (cs = ChainScope(this, ret)) {
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            let id = ParseIdentifierFromToken(PeekView())
            ret.keywordPos = id.Begin()
            ret.begin = if (ret.begin.IsZero()) { id.Begin() } else { ret.begin }
            if (!curPrimaryDeclIdent.isEmpty() && id.Val() != curPrimaryDeclIdent) {
                DiagUnknownPrimaryConstructor(curPrimaryDeclIdent)
                ret.EnableAttr(Attribute.IS_BROKEN)
            }
            ret.identifier = id
            Next()
            let bodyScope = if (ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY)) {
                ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_STRUCT
            } else {
                ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_CLASS
            }
            let body = ParseFuncBody(bodyScope)
            ret.funcBody = body
            // C++: Parse/ParseDecl.cpp:1051-1057 ParserImpl::ParsePrimaryConstructor.
            ArkTSParserImpl(this).CheckRestParamPlacement(ret, ret.funcBody, annos, scopeKind)
            CheckVariableParams(ret)
            ret.EnableAttr(Attribute.CONSTRUCTOR)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.PRIMARY_CONSTRUCTOR))
            if (ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY)) {
                ret.EnableAttr(Attribute.IN_STRUCT)
            } else {
                ret.EnableAttr(Attribute.IN_CLASSLIKE)
            }
            if (HasModifier(modifiers, TokenKind.CONST)) {
                ret.isConst = true
            }
            if (let None <- body.body && !ret.TestAttr(Attribute.COMMON)) {
                DiagMissingBody(
                    "main constructor",
                    if (!ret.identifier.Valid()) { "" } else { " '${ret.identifier.Val()}'" },
                    lastView.End())
            }
            ParseFuncDeclAnnos(annos, ret)
            if (let Some(retType) <- body.retType) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_invalid_return_type, retType,
                    "primary constructor").Emit()
                ret.EnableAttr(Attribute.IS_BROKEN)
            }
            ret.end = body.end
        }
        return ret
    }
}
