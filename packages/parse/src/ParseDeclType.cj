package cjcj::parse

import cjcj::ast.Node
import cjcj::ast.SortModifierByPos
import std.collection.*

extend Parser {
    func ParseClassDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): ClassDecl {
        let ret = ClassDecl()
        try (cs = ChainScope(this, ret)) {
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            if (ret.HasAnno(AnnotationKind.ARKTS)) { ret.EnableAttr(Attribute.ARKTS) }
            let key = ExpectView(TokenKind.CLASS, "expected declaration keyword")
            ret.keywordPos = key.Begin()
            ret.begin = key.Begin()
            ret.identifier = ExpectIdentifierWithPos(ret)
            ParseInterfaceDeclOrClassDeclGeneric(ret)
            CheckDeclarationInScope(scopeKind, DefKind.CLASS)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.CLASS,
                arktsAnnotated: HasAnnotation(annos, AnnotationKind.ARKTS)))
            FFIParserImpl(this).CheckClassLikeSignature(ret, annos)
            SetPrimaryDecl(ret.identifier.Val(), isRawId: ret.identifier.IsRaw())
            ret.body = ParseClassBody(ret)
            RevertPrimaryDecl()
            ret.end = lastView.End()
        }
        return ret
    }

    func ParseInterfaceDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): InterfaceDecl {
        let ret = InterfaceDecl()
        try (cs = ChainScope(this, ret)) {
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            if (ret.HasAnno(AnnotationKind.ARKTS)) { ret.EnableAttr(Attribute.ARKTS) }
            let key = ExpectView(TokenKind.INTERFACE, "expected declaration keyword")
            ret.keywordPos = key.Begin()
            ret.begin = key.Begin()
            ret.identifier = ExpectIdentifierWithPos(ret)
            ParseInterfaceDeclOrClassDeclGeneric(ret)
            CheckDeclarationInScope(scopeKind, DefKind.INTERFACE)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.INTERFACE,
                arktsAnnotated: HasAnnotation(annos, AnnotationKind.ARKTS)))
            FFIParserImpl(this).CheckClassLikeSignature(ret, annos)
            ParseClassLikeBody(ret, ScopeKind.INTERFACE_BODY)
            ret.end = lastView.End()
        }
        return ret
    }

    func ParseStructDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): StructDecl {
        let ret = StructDecl()
        try (cs = ChainScope(this, ret)) {
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            // C++ src/Parse/ParseDecl.cpp:1646 moves annos into ret, leaving the caller's vector empty.
            annos.clear()
            let key = ExpectView(TokenKind.STRUCT, "expected declaration keyword")
            ret.keywordPos = key.Begin()
            ret.begin = key.Begin()
            CheckDeclarationInScope(scopeKind, DefKind.STRUCT)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.STRUCT))
            ret.identifier = ExpectIdentifierWithPos(ret)
            if (Skip(TokenKind.LT)) {
                ret.generic = ParseGeneric()
                ret.EnableAttr(Attribute.GENERIC)
            }
            if (Skip(TokenKind.UPPERBOUND)) {
                ret.upperBoundPos = lastView.Begin()
                ParseStructInheritedTypes(ret)
            }
            if (Skip(TokenKind.WHERE)) {
                ParseConstraints(ret)
            }
            SetPrimaryDecl(ret.identifier.Val(), isRawId: ret.identifier.IsRaw())
            ParseClassLikeBody(ret, ScopeKind.STRUCT_BODY)
            RevertPrimaryDecl()
            ret.end = lastView.End()
        }
        return ret
    }

    func ParseEnumDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): EnumDecl {
        let ret = EnumDecl()
        try (cs = ChainScope(this, ret)) {
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            if (ret.HasAnno(AnnotationKind.ARKTS)) { ret.EnableAttr(Attribute.ARKTS) }
            let key = ExpectView(TokenKind.ENUM, "expected declaration keyword")
            ret.keywordPos = key.Begin()
            ret.begin = key.Begin()
            CheckDeclarationInScope(scopeKind, DefKind.ENUM)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.ENUM))
            ret.identifier = ExpectIdentifierWithPos(ret)
            if (Skip(TokenKind.LT)) {
                ret.EnableAttr(Attribute.GENERIC)
                ret.generic = ParseGeneric()
            }
            if (Skip(TokenKind.UPPERBOUND)) {
                ParseInheritedTypes(ret)
            }
            if (Skip(TokenKind.WHERE)) {
                ParseConstraints(ret)
            }
            if (!Skip(TokenKind.LCURL)) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_brace, lookView,
                    ConvertToken(lookView)).Emit()
                ConsumeUntilDeclOrNL(TokenKind.LCURL)
                if (!Skip(TokenKind.LCURL)) {
                    ret.EnableAttr(Attribute.IS_BROKEN)
                    ret.bodyScope = DummyBody()
                    ret.end = lastView.End()
                    return ret
                }
            }
            ret.leftCurlPos = lastView.Begin()
            ret.bodyScope = DummyBody()
            if (let Some(bodyScope) <- ret.bodyScope) {
                bodyScope.begin = ret.leftCurlPos
            }
            if (Seeing(TokenKind.BITOR)) {
                Next()
            }
            do {
                if (lastView.kind == TokenKind.BITOR) {
                    ret.bitOrPosVector.add(lastView.Begin())
                }
                let seeingEllipse = Seeing(TokenKind.ELLIPSIS)
                if ((!seeingEllipse && !Seeing(TokenKind.IDENTIFIER) && !SeeingMacroCallDecl() &&
                    !SeeingContextualKeyword() && !SeeingAtWhen()) || SeeingKeywordWithDecl()) {
                    if (!ret.TestAttr(Attribute.IS_BROKEN)) {
                        DiagExpectedIdentifierEnumDecl(ret)
                    }
                    TryConsumeUntilAny([TokenKind.BITOR])
                    ret.EnableAttr(Attribute.IS_BROKEN)
                } else if (seeingEllipse) {
                    Next()
                    if (ret.constructors.isEmpty()) {
                        DiagExpectedIdentifierEnumDecl(ret)
                    }
                    ret.hasEllipsis = true
                    ret.ellipsisPos = lastView.Begin()
                    break
                } else {
                    ParseCaseBody(ret)
                }
                SkipBlank(TokenKind.SEMI)
            } while (Skip(TokenKind.BITOR))
            while (true) {
                SkipBlank(TokenKind.SEMI)
                if (Skip(TokenKind.RCURL)) {
                    ret.rightCurlPos = lastView.Begin()
                    break
                }
                if (DetectPrematureEnd()) {
                    DiagExpectedRightDelimiter("{", ret.leftCurlPos)
                    break
                }
                let member = ParseDeclWithModifiers(ScopeKind.ENUM_BODY)
                if (member.IsInvalid()) {
                    continue
                }
                if (member.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_decl,
                        MakeRange(member.identifier.Begin(), member.identifier.End()), member.identifier.Val()).Emit()
                }
                SetMemberParentInheritableDecl(ret, member)
                ret.members.add(member)
            }
            ret.end = ret.rightCurlPos + 1
        }
        return ret
    }

    func ParseCaseBody(enumDecl: EnumDecl): Unit {
        let caseBody = ParseDeclWithModifiers(ScopeKind.ENUM_CONSTRUCTOR)
        if (caseBody.astKind == ASTKind.FUNC_DECL) {
            enumDecl.hasArguments = true
        }
        if (!caseBody.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_unknown_enum_constructor, caseBody).Emit()
        }
        SetMemberParentInheritableDecl(enumDecl, caseBody)
        if (enumDecl.TestAttr(Attribute.SPECIFIC)) {
            caseBody.EnableAttr(Attribute.SPECIFIC)
        } else if (enumDecl.TestAttr(Attribute.COMMON)) {
            caseBody.EnableAttr(Attribute.COMMON)
        }
        enumDecl.constructors.add(caseBody)
    }

    func SetMemberParentInheritableDecl(ret: InheritableDecl, decl: Decl): Unit {
        decl.outerDecl = ret
        if (let Some(macroExpandDecl) <- (decl as MacroExpandDecl)) {
            if (let Some(inputDecl) <- macroExpandDecl.invocation.decl) {
                SetMemberParentInheritableDecl(ret, inputDecl)
            }
        } else if (let Some(primaryCtorDecl) <- (decl as PrimaryCtorDecl)) {
            if (let Some(funcBody) <- primaryCtorDecl.funcBody) {
                if (!funcBody.paramLists.isEmpty()) {
                    for (param in funcBody.paramLists[0].params) {
                        if (param.isMemberParam) {
                            param.outerDecl = ret
                        }
                    }
                }
            }
        } else if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (let Some(funcBody) <- funcDecl.funcBody) {
                if (ret.IsClassLikeDecl()) {
                    if (let Some(classLikeDecl) <- (ret as ClassLikeDecl)) {
                        funcBody.parentClassLike = classLikeDecl
                    }
                } else if (let Some(enumDecl) <- (ret as EnumDecl)) {
                    funcBody.parentEnum = enumDecl
                }
            }
        }
    }

    func ParseEnumConstructor(modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): Decl {
        let identifier = ExpectIdentifierWithPos(Node())
        let decl: Decl = if (Skip(TokenKind.LPAREN)) {
            let funcDecl = FuncDecl()
            ApplyModifiersAndAnnotations(funcDecl, modifiers, annos)
            annos.clear()
            funcDecl.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
            funcDecl.identifier = identifier
            funcDecl.begin = if (funcDecl.begin.IsZero()) { identifier.Begin() } else { funcDecl.begin }
            let paramList = FuncParamList()
            paramList.leftParenPos = lastView.Begin()
            paramList.begin = paramList.leftParenPos
            // C++: Parse/ParseDecl.cpp:1227-1250 ParserImpl::ParseEnumConstructorWithArgs.
            ParseOneOrMoreWithSeparator(
                TokenKind.COMMA,
                { commaPos: Position =>
                    paramList.params[paramList.params.size - 1].commaPos = commaPos
                },
                { =>
                    let param = FuncParam()
                    let ty = ParseType()
                    let name = "p${paramList.params.size + 1}"
                    param.identifier = SrcIdentifier(name, name, ty.begin, ty.begin, false)
                    param.isIdentifierCompilerAdd = true
                    param.typeNode = ty
                    param.begin = ty.begin
                    param.end = ty.end
                    paramList.params.add(param)
                })
            if (!Skip(TokenKind.RPAREN)) {
                DiagExpectedRightDelimiter("(", paramList.leftParenPos)
            }
            paramList.rightParenPos = lastView.Begin()
            paramList.end = paramList.rightParenPos + 1
            let body = FuncBody()
            body.begin = paramList.begin
            body.paramLists.add(paramList)
            body.end = paramList.end
            funcDecl.funcBody = body
            funcDecl.end = body.end
            funcDecl
        } else {
            let varDecl = VarDecl()
            ApplyModifiersAndAnnotations(varDecl, modifiers, annos)
            annos.clear()
            varDecl.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
            varDecl.identifier = identifier
            varDecl.begin = if (varDecl.begin.IsZero()) { varDecl.identifier.Begin() } else { varDecl.begin }
            varDecl.end = varDecl.identifier.End()
            varDecl
        }
        try (cs = ChainScope(this, decl)) {
            if (!modifiers.isEmpty()) {
                let firstMod = SortModifierByPos(modifiers)[0]
                DiagExpectNoModifier(firstMod)
            }
            for (anno in decl.annotations) {
                if (IsWasmJsAnnotationKind(anno.kind)) { continue }
                if (!compileOptions.experimentalMode && IsArkTSOnlyAnnotationKind(anno.kind)) { continue }
                if (anno.kind != AnnotationKind.WHEN && anno.kind != AnnotationKind.DEPRECATED &&
                    anno.kind != AnnotationKind.CUSTOM && anno.kind != AnnotationKind.ARKTS_RAW_VALUE) {
                    DiagUnexpectedAnnoOn(anno, identifier.Begin(), anno.identifier.Val(), identifier.Val())
                }
            }
        }
        return decl
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:1282-1289
    func ParseConstraints(decl: Decl): Unit {
        if (let None <- decl.generic) {
            DiagUnexpectedWhere(MakeRange(lastView.Begin(), lastView.End()))
        } else if (let Some(generic) <- decl.generic) {
            for (constraint in ParseGenericConstraints()) {
                generic.genericConstraints.add(constraint)
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:1312-1330
    func ParseInterfaceDeclOrClassDeclGeneric(ret: InheritableDecl): Unit {
        if (Skip(TokenKind.LT)) {
            ret.EnableAttr(Attribute.GENERIC)
            ret.generic = ParseGeneric()
        }
        if (SeeingAny([TokenKind.IDENTIFIER, TokenKind.COLON]) || SeeingContextualKeyword()) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_lt_brace, lookView,
                ConvertToken(lookView)).Emit()
            ConsumeUntilDecl(TokenKind.LCURL)
        }
        if (Skip(TokenKind.UPPERBOUND)) {
            ParseInheritedTypes(ret)
        }
        if (Skip(TokenKind.WHERE)) {
            ParseConstraints(ret)
        }
    }

    func ParseInheritedTypes(decl: InheritableDecl): Unit {
        decl.upperBoundPos = lastView.Begin()
        while (true) {
            let inheritedType = ParseNonModalBound(decl)
            // C++: Parse/ParseDecl.cpp:1295-1304 ParserImpl::ParseInheritedTypes.
            if (let Some(refType) <- (inheritedType as RefType) &&
                refType.ref.identifier == decl.identifier) {
                DiagDeclCannotInheritTheirSelf(decl, refType)
            } else if (IsValidInheritedType(inheritedType)) {
                decl.inheritedTypes.add(inheritedType)
            } else if (!inheritedType.TestAttr(Attribute.IS_BROKEN)) {
                DiagInvalidInheritType(inheritedType)
            }
            if (!Skip(TokenKind.BITAND)) {
                break
            }
            if (!decl.inheritedTypes.isEmpty()) {
                decl.inheritedTypes[decl.inheritedTypes.size - 1].bitAndPos = lastView.Begin()
            }
        }
    }

    func ParseStructInheritedTypes(structDecl: StructDecl): Unit {
        while (true) {
            let interfaceType = ParseNonModalBound(structDecl)
            if (interfaceType.astKind == ASTKind.REF_TYPE || interfaceType.astKind == ASTKind.QUALIFIED_TYPE) {
                structDecl.inheritedTypes.add(interfaceType)
            } else if (!interfaceType.TestAttr(Attribute.IS_BROKEN)) {
                DiagInvalidInheritType(interfaceType)
            }
            if (!Skip(TokenKind.BITAND)) {
                break
            }
            if (!structDecl.inheritedTypes.isEmpty()) {
                structDecl.inheritedTypes[structDecl.inheritedTypes.size - 1].bitAndPos = lastView.Begin()
            }
        }
    }

    private func IsValidInheritedType(ty: Type): Bool {
        return ty.astKind == ASTKind.REF_TYPE || ty.astKind == ASTKind.QUALIFIED_TYPE
    }

    // Upstream 293cf32a, src/Parse/ParseDecl.cpp:1079.
    private func ParseClassBody(cd: ClassDecl): ClassBody {
        let ret = ClassBody()
        let brokenHeader = !Skip(TokenKind.LCURL)
        if (brokenHeader) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_brace, lookView,
                ConvertToken(lookView)).Emit()
            ConsumeUntilDecl(TokenKind.LCURL)
            if (!Skip(TokenKind.LCURL)) {
                ret.EnableAttr(Attribute.HAS_BROKEN)
                ret.EnableAttr(Attribute.IS_BROKEN)
                return ret
            }
        }
        // Parse a recovered body in class scope, including its matching closing brace.
        ret.leftCurlPos = lastView.Begin()
        ret.begin = lookView.Begin()
        while (true) {
            let hasNLorSEMI = SkipNLOrSemi()
            if (CheckSkipRcurOrPrematureEnd(ret)) {
                break
            }
            if (!ret.decls.isEmpty() && !hasNLorSEMI) {
                DiagExpectSemiOrNewline()
            }
            let decl = ParseDeclWithModifiers(ScopeKind.CLASS_BODY)
            if (decl.IsInvalid()) {
                continue
            }
            SetMemberParentInheritableDecl(cd, decl)
            if (let Some(ctor) <- (decl as FuncDecl)) {
                if (ctor.TestAttr(Attribute.CONSTRUCTOR)) {
                    if (cd.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                        ctor.EnableAttr(Attribute.OBJ_C_FOREIGN)
                    }
                    if (cd.TestAttr(Attribute.JAVA_FOREIGN)) {
                        ctor.EnableAttr(Attribute.JAVA_FOREIGN)
                    }
                    CheckInitCtorDeclBody(ctor)
                }
            }
            if (let Some(fd) <- (decl as FuncDecl)) {
                CheckClassLikeFuncBodyAbstractness(fd)
            } else if (let Some(pd) <- (decl as PropDecl)) {
                CheckClassLikePropAbstractness(pd)
            }
            CheckJavaInteropMember(decl)
            CheckObjCInteropMember(decl)
            if (decl.astKind == ASTKind.PRIMARY_CTOR_DECL && decl.identifier != cd.identifier) {
                ret.decls.add(InvalidDecl(decl.begin))
                continue
            }
            ret.decls.add(decl)
        }
        if (brokenHeader) {
            // Delay HAS_BROKEN so a genuinely missing closing brace is still diagnosed.
            ret.EnableAttr(Attribute.HAS_BROKEN)
            ret.EnableAttr(Attribute.IS_BROKEN)
        }
        ret.end = lastView.End()
        return ret
    }

    func ParseClassLikeBody(ret: InheritableDecl, scopeKind: ScopeKind): Unit {
        if (!Skip(TokenKind.LCURL)) {
            if (let Some(interfaceDecl) <- (ret as InterfaceDecl)) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_brace, lookView,
                    ConvertToken(lookView)).Emit()
                let body = InterfaceBody()
                body.EnableAttr(Attribute.IS_BROKEN)
                body.begin = lastView.End()
                body.end = lastView.End()
                interfaceDecl.body = body
            } else if (let Some(structDecl) <- (ret as StructDecl)) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_brace, lookView,
                    ConvertToken(lookView)).Emit()
                let body = StructBody()
                body.EnableAttr(Attribute.IS_BROKEN)
                body.begin = lastView.End()
                body.end = lastView.End()
                structDecl.body = body
            } else if (let Some(extendDecl) <- (ret as ExtendDecl)) {
                DiagExpectCharacter("'{'", noteStr: "extend declaration must have body")
                extendDecl.EnableAttr(Attribute.HAS_BROKEN)
            }
            return
        }
        let leftCurl = lastView.Begin()
        SetDeclBodyLeftCurl(ret, leftCurl)
        while (true) {
            if (let Some(interfaceDecl) <- (ret as InterfaceDecl)) {
                SkipBlank(TokenKind.SEMI)
                let body = interfaceDecl.body ?? return ()
                if (CheckSkipRcurOrPrematureEnd(body)) {
                    break
                }
            } else if (let Some(structDecl) <- (ret as StructDecl)) {
                SkipBlank(TokenKind.SEMI)
                let body = structDecl.body ?? return ()
                if (CheckSkipRcurOrPrematureEnd(body)) {
                    break
                }
            } else if (let Some(extendDecl) <- (ret as ExtendDecl)) {
                if (Skip(TokenKind.RCURL)) {
                    extendDecl.rightCurlPos = lastView.Begin()
                    break
                }
                if (DetectPrematureEnd()) {
                    extendDecl.EnableAttr(Attribute.IS_BROKEN)
                    DiagExpectedRightDelimiter("{", extendDecl.leftCurlPos)
                    break
                }
            }
            let member = ParseDeclWithModifiers(scopeKind)
            if (let Some(ctor) <- (member as FuncDecl)) {
                if (ctor.TestAttr(Attribute.CONSTRUCTOR)) {
                    if (let Some(structDecl) <- (ret as StructDecl)) {
                        if (structDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
                            ctor.EnableAttr(Attribute.JAVA_FOREIGN)
                        }
                        CheckInitCtorDeclBody(ctor)
                    }
                }
            }
            if (!member.IsInvalid()) {
                SetMemberParentInheritableDecl(ret, member)
                if (ScopeKindEquals(scopeKind, ScopeKind.INTERFACE_BODY)) {
                    if (let Some(funcDecl) <- (member as FuncDecl)) {
                        CheckClassLikeFuncBodyAbstractness(funcDecl)
                    } else if (let Some(propDecl) <- (member as PropDecl)) {
                        CheckClassLikePropAbstractness(propDecl)
                    }
                    CheckJavaInteropMember(member)
                    CheckObjCInteropMember(member)
                }
                // C++: Parse/ParseDecl.cpp:1150-1153 / 1602-1605
                if (member.astKind == ASTKind.PRIMARY_CTOR_DECL) {
                    if (let Some(structDecl) <- (ret as StructDecl)) {
                        if (member.identifier != structDecl.identifier) {
                            AddBodyMember(ret, InvalidDecl(member.begin))
                            continue
                        }
                    }
                }
                AddBodyMember(ret, member)
            }
        }
        if (let Some(interfaceDecl) <- (ret as InterfaceDecl) && let Some(body) <- interfaceDecl.body) {
            body.end = body.rightCurlPos + 1
        } else if (let Some(structDecl) <- (ret as StructDecl) && let Some(body) <- structDecl.body) {
            body.rightCurlPos = lastView.Begin()
            body.end = lastView.End()
        } else if (let Some(extendDecl) <- (ret as ExtendDecl)) {
            extendDecl.end = lastView.End()
        }
    }

    private func CheckSkipRcurOrPrematureEnd(ret: ClassBody): Bool {
        if (Skip(TokenKind.RCURL)) {
            ret.rightCurlPos = lastView.Begin()
            return true
        }
        if (DetectPrematureEnd() && !ret.TestAttr(Attribute.HAS_BROKEN)) {
            ret.EnableAttr(Attribute.IS_BROKEN)
            DiagExpectedRightDelimiter("{", ret.leftCurlPos)
            return true
        }
        return false
    }

    private func CheckSkipRcurOrPrematureEnd(ret: InterfaceBody): Bool {
        if (Skip(TokenKind.RCURL)) {
            ret.rightCurlPos = lastView.Begin()
            return true
        }
        if (DetectPrematureEnd() && !ret.TestAttr(Attribute.HAS_BROKEN)) {
            ret.EnableAttr(Attribute.IS_BROKEN)
            DiagExpectedRightDelimiter("{", ret.leftCurlPos)
            return true
        }
        return false
    }

    private func CheckSkipRcurOrPrematureEnd(ret: StructBody): Bool {
        if (Skip(TokenKind.RCURL)) {
            ret.rightCurlPos = lastView.Begin()
            return true
        }
        if (DetectPrematureEnd() && !ret.TestAttr(Attribute.HAS_BROKEN)) {
            ret.EnableAttr(Attribute.IS_BROKEN)
            DiagExpectedRightDelimiter("{", ret.leftCurlPos)
            return true
        }
        return false
    }

    private func SetDeclBodyLeftCurl(ret: InheritableDecl, pos: Position): Unit {
        if (let Some(interfaceDecl) <- (ret as InterfaceDecl)) {
            let body = InterfaceBody()
            body.leftCurlPos = pos
            body.begin = pos
            interfaceDecl.body = body
        } else if (let Some(structDecl) <- (ret as StructDecl)) {
            let body = StructBody()
            body.leftCurlPos = pos
            body.begin = pos
            structDecl.body = body
        } else if (let Some(extendDecl) <- (ret as ExtendDecl)) {
            extendDecl.leftCurlPos = pos
        }
    }

    private func AddBodyMember(ret: InheritableDecl, member: Decl): Unit {
        if (let Some(interfaceDecl) <- (ret as InterfaceDecl)) {
            if (let Some(body) <- interfaceDecl.body) {
                body.decls.add(member)
            }
        } else if (let Some(structDecl) <- (ret as StructDecl)) {
            if (let Some(body) <- structDecl.body) {
                body.decls.add(member)
            }
        } else if (let Some(extendDecl) <- (ret as ExtendDecl)) {
            extendDecl.members.add(member)
        }
    }

    func ParseExtendDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): ExtendDecl {
        let ret = ExtendDecl()
        try (cs = ChainScope(this, ret)) {
            CheckNoDeprecatedAnno(annos, "extend")
            for (anno in annos) {
                ret.annotations.add(anno)
            }
            let key = ExpectView(TokenKind.EXTEND, "expected 'extend'")
            ret.keywordPos = key.Begin()
            ret.begin = lookView.Begin()
            ret.identifier.SetPos(lookView.Begin(), lookView.Begin())
            CheckDeclarationInScope(scopeKind, DefKind.EXTEND)
            var hasOneModifierKind = !modifiers.isEmpty()
            for (modifier in modifiers) {
                if (modifier.modifier != modifiers[0].modifier) {
                    hasOneModifierKind = false
                    break
                }
            }
            if (hasOneModifierKind && MPParserImpl(this).HasCJMPModifiers(modifiers[0])) {
                MPParserImpl(this).CheckCJMPModifiers(modifiers)
                if (let Some(attr) <- GetAttributeByModifier(modifiers[0].modifier)) {
                    ret.EnableAttr(attr)
                }
            } else if (!modifiers.isEmpty() && !ret.TestAttr(Attribute.IS_BROKEN)) {
                DiagExpectNoModifier(modifiers[0])
            }
            ParseExtendedType(ret)
            if (Skip(TokenKind.UPPERBOUND)) {
                ret.upperBoundPos = lastView.Begin()
                while (true) {
                    if (lastView.kind == TokenKind.BITAND && !ret.inheritedTypes.isEmpty()) {
                        ret.inheritedTypes[ret.inheritedTypes.size - 1].bitAndPos = lastView.Begin()
                    }
                    ret.inheritedTypes.add(ParseNonModalBound(ret))
                    if (!Skip(TokenKind.BITAND)) {
                        break
                    }
                }
            }
            if (Skip(TokenKind.WHERE)) {
                ParseConstraints(ret)
            }
            let body = DummyBody()
            ret.bodyScope = body
            ParseExtendBody(ret, body)
            ret.end = lastView.End()
            body.end = ret.end
        }
        return ret
    }

    // C++ anchor: cangjie_compiler/src/Parse/Parser.cpp:522-554
    private func ParseExtendBody(ed: ExtendDecl, body: DummyBody): Unit {
        if (!Skip(TokenKind.LCURL)) {
            DiagExpectCharacter("'{'", noteStr: "extend declaration must have body")
            ed.EnableAttr(Attribute.HAS_BROKEN)
            return
        } else {
            ed.leftCurlPos = lookView.Begin()
            body.begin = lookView.Begin()
        }
        SkipBlank(TokenKind.SEMI)
        while (true) {
            SkipBlank(TokenKind.SEMI)
            if (Skip(TokenKind.RCURL)) {
                ed.rightCurlPos = lastView.Begin()
                break
            }
            if (DetectPrematureEnd()) {
                ed.EnableAttr(Attribute.IS_BROKEN)
                DiagExpectedRightDelimiter("{", ed.leftCurlPos)
                break
            }
            let decl = ParseDeclWithModifiers(ScopeKind.EXTEND_BODY)
            if (decl.IsInvalid()) {
                continue
            }
            SetMemberParentInheritableDecl(ed, decl)
            ed.members.add(decl)
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/Parser.cpp:505-516
    private func ParseExtendedType(extendDecl: ExtendDecl): Unit {
        if (Skip(TokenKind.LT)) {
            extendDecl.EnableAttr(Attribute.GENERIC)
            extendDecl.generic = Some(ParseGeneric())
        }
        let extendedType = ParseType()
        extendDecl.extendedType = extendedType
        if (extendedType.astKind == ASTKind.PAREN_TYPE) {
            DiagUnexpectedTypeIn(extendedType, extendDecl.keywordPos, "extend",
                "Extend declaration cannot extend paren type")
        }
    }

    func ParseTypeAlias(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): TypeAliasDecl {
        let ret = TypeAliasDecl()
        try (cs = ChainScope(this, ret)) {
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            let key = ExpectView(TokenKind.TYPE, "expected 'type'")
            ret.keywordPos = key.Begin()
            ret.begin = key.Begin()
            CheckDeclarationInScope(scopeKind, DefKind.TYPE)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.TYPE))
            while (SeeingOperator()) {
                DiagExpectedName("type", "after 'type'")
                Next()
            }
            ret.identifier = ExpectIdentifierWithPos(ret)
            if (let Some(generic) <- ParseOptionalGeneric()) { ret.generic = generic }
            if (Skip(TokenKind.ASSIGN)) {
                ret.assignPos = lookView.Begin()
            } else {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_assignment,
                    lookView, ConvertToken(lookView)).Emit()
                ConsumeUntilDecl()
            }
            ret.typeNode = ParseType()
            ret.end = if (let Some(ty) <- ret.typeNode) { ty.end } else { ret.identifier.End() }
        }
        return ret
    }
}
