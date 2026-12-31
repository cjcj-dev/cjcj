package cjcj::parse

import cjcj::ast.ASTCloner
import cjcj::ast.ASTModalInfo
import cjcj::ast.ASTMode
import cjcj::ast.InsertPropGetterSignature
import cjcj::ast.InsertPropSetterSignature
import cjcj::ast.INVALID_IDENTIFIER
import cjcj::ast.Node
import cjcj::ast.IsMirror
import cjcj::ast.SortModifierByPos
import cjcj::ast.VisitAction
import cjcj::ast.Walker
import cjcj::ast.ConstructorCall
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, FileUtil}
import std.collection.*
import cjcj::lex.{TokenId, TokenView}

extend Parser {
    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:1913-1921
    func HasAnnotation(annos: ArrayList<Annotation>, annotationKind: AnnotationKind): Bool {
        for (anno in annos) {
            if (anno.kind == annotationKind) {
                return true
            }
        }
        return false
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:141-164
    private func ParseIrrefutablePattern(attributes: ArrayList<Attribute>, isVar: Bool, inDecl: Bool): Pattern {
        if (Skip(TokenKind.WILDCARD)) {
            return WildcardPattern(lastView.Begin())
        }
        if (Seeing(TokenKind.LPAREN)) {
            return ParseTuplePattern(false, attributes, isVar, inDecl)
        }
        if (SeeingIdentifierAndTargetOp([TokenKind.LPAREN, TokenKind.DOT, TokenKind.LT])) {
            return ParseEnumPattern(attributes, isVar, inDecl)
        }
        if (Seeing(TokenKind.IDENTIFIER) || SeeingContextualKeyword()) {
            let begin = PeekView().Begin()
            let identifier = ParseIdentifierFromToken(PeekView())
            return ParseVarPattern(attributes, identifier, begin, isVar)
        }
        CJC_ABORT()
        return InvalidPattern(PeekView().Begin())
    }

    public func ParseTopLevel(): File {
        let file = File()
        currentFile = file
        PeekView()
        file.begin = Position(lexer.GetFileID(), 1, 1)
        let source = sourceManager.GetSource(file.begin.fileID)
        file.fileName = FileUtil.GetFileName(source.path)
        file.filePath = source.path
        file.fileHash = source.fileHash
        SkipBlank(TokenKind.NL)
        var annos = ArrayList<Annotation>()
        if (SeeingBuiltinAnnotation()) {
            ParseAnnotations(annos)
        }
        if (SeeingFeatures()) {
            file.feature = ParseTopLvlFeatures(annos)
            annos.clear()
        } else {
            CheckAndHandleUnexpectedTopLevelDeclAfterFeatures()
        }
        if (SeeingBuiltinAnnotation()) {
            ParseAnnotations(annos)
        }
        let scope = ParserScope(this)
        let modifiers = ArrayList<Modifier>()
        ParseModifiers(modifiers)
        if (SeeingPackage() || SeeingMacroPackage()) {
            file.packageSpec = ParsePackageHeader(modifiers)
            if (ParsePackageHeaderEnd()) {
                file.end = lastView.End()
                file.curFile = file
                return file
            }
            SkipBlank(TokenKind.SEMI)
            if (!annos.isEmpty()) {
                if (let Some(packageSpec) <- file.packageSpec) {
                    DiagUnexpectedAnnoOn(annos[0], packageSpec.packagePos, annos[0].identifier.Val(), "package")
                }
                annos.clear()
            }
        } else {
            CheckExpectedTopLevelDeclWhenNoPackage(annos, modifiers)
            scope.ResetParserScope()
        }
        ParseImportSpecInTop(file.imports, annos)
        if (!scanDepPkg) {
            ParseTopLevelDecls(file, annos)
        }
        file.end = lookView.End()
        if (file.end.IsZero()) {
            file.end = file.begin
        }
        if (enableAttachComment) {
            AttachCommentToFile(file)
        }
        let comments = ArrayList<Token>()
        for (comment in lexer.GetComments()) {
            comments.add(comment)
        }
        commentsMap.Put(UInt32(file.begin.fileID), comments)
        AssignCurFile(file)
        return file
    }

    private func ParseTopLevelDecls(file: File, annos: ArrayList<Annotation>): Unit {
        var topLevelCount: Int64 = 0
        while (true) {
            if (!newlineSkipped) {
                if (Seeing(TokenKind.END)) {
                    break
                }
            }
            if (topLevelCount >= 1) {
                if (!newlineSkipped && !Skip(TokenKind.SEMI)) {
                    DiagExpectSemiOrNewline()
                }
                SkipBlank(TokenKind.SEMI)
            }
            if (DetectPrematureEnd()) {
                break
            }
            ParseAnnotations(annos)
            ParseTopLevelDecl(file, annos)
            annos.clear()
            bracketsStack.clear()
            topLevelCount++
        }
    }

    private func ParseTopLevelDecl(file: File, annos: ArrayList<Annotation>): Unit {
        let modifiers = ArrayList<Modifier>()
        ParseModifiers(modifiers)
        if (SeeingWasmJsAnnotation() && OnlyWasmJsVisibilityModifiers(modifiers)) {
            ParseAnnotations(annos)
            ParseModifiers(modifiers)
        }
        if (HasModifier(modifiers, TokenKind.FOREIGN)) {
            let decls = ParseForeignDecls(modifiers, annos)
            if (!decls.isEmpty()) {
                for (decl in decls) {
                    FinalizeDeclTree(decl)
                    file.decls.add(decl)
                }
            }
            return
        }
        let decl = ParseDecl(ScopeKind.TOPLEVEL, modifiers, annos)
        FinalizeDeclTree(decl)
        if (let Some(current) <- currentFile) {
            if (let Some(pkg) <- current.packageSpec) {
                if (HasModifier(decl.modifiers, TokenKind.PUBLIC) && pkg.hasMacro &&
                    decl.astKind != ASTKind.MACRO_DECL) {
                    DiagDeclarationInMacroPackage(decl)
                }
            }
        }
        file.decls.add(decl)
    }

    private func AssignCurFile(file: File): Unit {
        file.curFile = file
        let visitPre = { curNode: Node =>
            curNode.curFile = file
            VisitAction.WALK_CHILDREN
        }
        Walker(file, visitPre: visitPre).Walk()
    }

    func ParseForeignDecls(modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): ArrayList<Decl> {
        let ret = ArrayList<Decl>()
        if (!Skip(TokenKind.LCURL)) {
            ret.add(ParseDecl(ScopeKind.TOPLEVEL, modifiers, annos))
            return ret
        }
        CheckNoDeprecatedAnno(annos, "foreign block")
        ArkTSParserImpl(this).CheckForeignBlockAnnotations(annos)
        let blockAnnotations = ArrayList<Annotation>()
        for (anno in annos) {
            if (IsWasmJsAnnotationKind(anno.kind)) {
                DiagnoseWasmJsPlacement(anno, "an individual declaration")
            } else {
                blockAnnotations.add(anno)
            }
        }
        let leftCurlPos = lastView.Begin()
        SkipBlank(TokenKind.SEMI)
        SetForeignBlockModifiers(modifiers)
        while (true) {
            if (Skip(TokenKind.RCURL)) {
                break
            }
            if (DetectPrematureEnd()) {
                DiagExpectedRightDelimiter("{", leftCurlPos)
                break
            }
            let clonedModifiers = CloneModifiers(modifiers)
            let clonedAnnos = ParseInheritedAnnotations(blockAnnotations)
            ret.add(ParseDecl(ScopeKind.TOPLEVEL, clonedModifiers, clonedAnnos))
            SkipBlank(TokenKind.SEMI)
        }
        foreignBlockModifiers.clear()
        return ret
    }

    private func CloneModifiers(modifiers: ArrayList<Modifier>): ArrayList<Modifier> {
        let ret = ArrayList<Modifier>()
        for (modifier in modifiers) {
            if (let Some(cloned) <- (ASTCloner.Clone(modifier) as Modifier)) {
                ret.add(cloned)
            }
        }
        return ret
    }

    private func ParseInheritedAnnotations(annos: ArrayList<Annotation>): ArrayList<Annotation> {
        let defaults = ArrayList<Annotation>()
        let members = ArrayList<Annotation>()
        for (anno in annos) {
            let cloned = (ASTCloner.Clone(anno) as Annotation).getOrThrow()
            if (anno.kind == AnnotationKind.ARKTS) { defaults.add(cloned) } else { members.add(cloned) }
        }
        ParseAnnotations(members)
        defaults.add(all: members)
        return defaults
    }

    private func CheckNoDeprecatedAnno(annos: ArrayList<Annotation>, invalidTarget: String): Unit {
        for (anno in annos) {
            if (anno.kind == AnnotationKind.DEPRECATED) {
                DiagDeprecatedInvalidTarget(anno, invalidTarget)
            }
        }
    }

    private func ParsePackageHeaderEnd(): Bool {
        var seeingFileEnd = false
        if (newlineSkipped) {
            return seeingFileEnd
        }
        if (Seeing(TokenKind.END)) {
            seeingFileEnd = true
        } else if (!Skip(TokenKind.SEMI)) {
            DiagExpectSemiOrNewline()
        }
        return seeingFileEnd
    }

    private func SeeingPackage(): Bool {
        return Seeing(TokenKind.PACKAGE)
    }

    private func SeeingFeatures(): Bool {
        return Seeing(TokenKind.FEATURES)
    }

    private func SeeingMacroPackage(): Bool {
        return Seeing([TokenKind.MACRO, TokenKind.PACKAGE])
    }

    private func CheckAndHandleUnexpectedTopLevelDeclAfterFeatures(): Unit {
        if (!IsExpectedTokenAfterFeaturesOrPackage(true)) {
            let keywords = ArrayList<String>()
            keywords.add("features")
            keywords.add("macro")
            keywords.add("package")
            keywords.add("import")
            keywords.add("func")
            keywords.add("let")
            keywords.add("var")
            keywords.add("const")
            keywords.add("enum")
            keywords.add("type")
            keywords.add("struct")
            keywords.add("class")
            keywords.add("interface")
            keywords.add("extend")
            keywords.add("main")
            DiagAndSuggestKeywordForExpectedDeclaration(keywords, 1, ScopeKind.TOPLEVEL)
            let consumeTarget = { => IsExpectedTokenAfterFeaturesOrPackage(true) }
            ConsumeUntilAny(consumeTarget, targetTokenConsumed: false)
        }
    }

    private func CheckExpectedTopLevelDeclWhenNoPackage(
        annos: ArrayList<Annotation>,
        modifiers: ArrayList<Modifier>
    ): Unit {
        if (!annos.isEmpty() || !modifiers.isEmpty()) {
            return
        }
        if (!IsExpectedTokenAfterFeaturesOrPackage(false)) {
            let keywords = ArrayList<String>()
            keywords.add("macro")
            keywords.add("package")
            keywords.add("import")
            keywords.add("func")
            keywords.add("let")
            keywords.add("var")
            keywords.add("const")
            keywords.add("enum")
            keywords.add("type")
            keywords.add("struct")
            keywords.add("class")
            keywords.add("interface")
            keywords.add("extend")
            keywords.add("main")
            DiagAndSuggestKeywordForExpectedDeclaration(keywords, 1, ScopeKind.TOPLEVEL)
        }
    }

    private func IsExpectedTokenAfterFeaturesOrPackage(allowPackageKeyword: Bool): Bool {
        if (Seeing(TokenKind.SEMI) || SeeingImport() || SeeingDecl() || SeeingGlobalAsmDecl(ScopeKind.TOPLEVEL) ||
            SeeingMacroCallDecl() || SeeingInitializer() || SeeingFinalizer() || SeeingBuiltinAnnotation() ||
            Seeing(TokenKind.END)) {
            return true
        }
        return allowPackageKeyword && (SeeingPackage() || SeeingMacroPackage())
    }

    func SeeingDecl(): Bool {
        if (SeeingIfAvailable()) {
            return false
        }
        return (SeeingModifier() && !Seeing([TokenKind.UNSAFE, TokenKind.LCURL])) ||
            SeeingAny([TokenKind.FUNC, TokenKind.MACRO, TokenKind.LET, TokenKind.VAR,
            TokenKind.ENUM, TokenKind.TYPE, TokenKind.STRUCT, TokenKind.CLASS,
            TokenKind.INTERFACE, TokenKind.MAIN, TokenKind.EXTEND]) ||
            (SeeingBuiltinAnnotation() && !SeeingAnnotationLambdaExpr()) ||
            SeeingFuncModeSpecifier()
    }

    func SeeingDeclInScope(scopeKind: ScopeKind): Bool {
        if (SeeingIfAvailable()) {
            return false
        }
        let seeingScopedSpecial = (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) && SeeingFinalizer()) ||
            SeeingPrimaryConstructor(scopeKind)
        return seeingScopedSpecial || (SeeingModifier() && !Seeing([TokenKind.UNSAFE, TokenKind.LCURL])) ||
            SeeingAny([TokenKind.FUNC, TokenKind.MACRO, TokenKind.LET, TokenKind.VAR,
            TokenKind.ENUM, TokenKind.TYPE, TokenKind.STRUCT, TokenKind.CLASS,
            TokenKind.INTERFACE, TokenKind.MAIN, TokenKind.EXTEND, TokenKind.PROP, TokenKind.INIT]) ||
            SeeingGlobalAsmDecl(scopeKind) ||
            (SeeingBuiltinAnnotation() && !SeeingAnnotationLambdaExpr()) ||
            SeeingFuncModeSpecifier()
    }

    public func ParseDecl(scopeKind: ScopeKind): Decl {
        let decl = ParseDecl(scopeKind, CopiedForeignBlockModifiers(), ArrayList<Annotation>())
        FinalizeDeclTree(decl)
        return decl
    }

    func ParseDeclWithModifiers(scopeKind: ScopeKind): Decl {
        let annos = ArrayList<Annotation>()
        let modifiers = ArrayList<Modifier>()
        ParseAnnotations(annos)
        ParseModifiers(modifiers)
        return ParseDecl(scopeKind, modifiers, annos)
    }

    func ParseDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): Decl {
        if (SeeingBuiltinAnnotation() && !modifiers.isEmpty() && annos.isEmpty() &&
            !(SeeingWasmJsAnnotation() && OnlyWasmJsVisibilityModifiers(modifiers))) {
            DiagExpectNoModifierBefore(SortModifierByPos(modifiers)[0], "annotation")
        }
        if ((newlineSkipped && Seeing(TokenKind.NL)) || Seeing(TokenKind.SEMI)) {
            SkipNLOrSemi()
        }
        ParseAnnotations(annos)
        ParseModifiers(modifiers)
        var funcModal: Option<ASTModalInfo> = None
        if (SeeingFuncModeSpecifier()) {
            funcModal = ReadLocalModeSuffix()
            if (Seeing(TokenKind.NL)) {
                SkipBlank(TokenKind.NL)
            }
            ParseModifiers(modifiers)
        }
        CheckOverflowAnnotation(annos, scopeKind)
        FFIParserImpl(this).CheckAnnotations(annos, scopeKind)
        CheckWasmJsAnnotations(annos, scopeKind, modifiers)
        CheckAnnotationAnno(annos, modifiers)
        if (Seeing(TokenKind.FUNC)) {
            let decl = ParseFuncDecl(scopeKind, modifiers, annos)
            if (let Some(modal) <- funcModal) {
                decl.modal = Some(modal)
                let isMemberScope = ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) ||
                    ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY) ||
                    ScopeKindEquals(scopeKind, ScopeKind.INTERFACE_BODY) ||
                    ScopeKindEquals(scopeKind, ScopeKind.ENUM_BODY) ||
                    ScopeKindEquals(scopeKind, ScopeKind.EXTEND_BODY)
                let isTopLevel = ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)
                if (compileOptions.enableLocalMode) {
                    if (modal.local == ASTMode.FULL || isMemberScope ||
                        (isTopLevel && modal.local != ASTMode.NOT) ||
                        !compileOptions.IsLocalModeAnalysis()) {
                        DiagnoseUnexpectedLocalMode(modal)
                    }
                }
            }
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            if (HasModifier(modifiers, TokenKind.CONST)) {
                decl.isConst = true
            }
            SetDeclBeginPos(decl)
            if ((let Some(modal) <- funcModal) && (decl.begin.IsZero() || modal.atPos < decl.begin)) {
                decl.begin = modal.atPos
            }
            if (!annos.isEmpty() && (decl.begin.IsZero() || annos[0].begin < decl.begin)) {
                decl.begin = annos[0].begin
            }
            annos.clear()
            return decl
        }
        if ((let Some(modal) <- funcModal) && compileOptions.enableLocalMode) {
            DiagnoseUnexpectedLocalMode(modal)
        }
        if (SeeingEnumConstructor(scopeKind)) {
            return ParseEnumConstructor(modifiers, annos)
        }
        if (SeeingMacroCallDecl()) {
            return ParseMacroCall(scopeKind, modifiers, annos)
        }
        if (SeeingPrimaryConstructor(scopeKind)) { return ParsePrimaryConstructor(scopeKind, modifiers, annos) }
        if (SeeingGlobalAsmDecl(scopeKind)) {
            let decl = ParseGlobalAsmDecl(modifiers, annos)
            annos.clear()
            decl.EnableAttr(Attribute.GLOBAL)
            SetDeclBeginPos(decl)
            return decl
        }
        if (Seeing(TokenKind.MACRO)) {
            let decl = ParseMacroDecl(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.MAIN)) {
            let decl = ParseMainDecl(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.LET) || Seeing(TokenKind.VAR) || Seeing(TokenKind.CONST)) {
            let decl = ParseVarOrLet(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.CLASS)) {
            let decl = ParseClassDecl(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.INTERFACE)) {
            let decl = ParseInterfaceDecl(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.STRUCT)) {
            let decl = ParseStructDecl(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.ENUM)) {
            let decl = ParseEnumDecl(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.EXTEND)) {
            let decl = ParseExtendDecl(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.TYPE)) {
            let decl = ParseTypeAlias(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.PROP)) {
            let decl = ParsePropDecl(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (Seeing(TokenKind.INIT)) {
            let decl = ParseConstructor(scopeKind, modifiers, annos)
            annos.clear()
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            return decl
        }
        if (SeeingConsumedConstModifier(modifiers)) {
            let decl = ParseConstVariable(scopeKind, modifiers, annos)
            SetDeclBeginPos(decl)
            SetBeginToAnnotationsBegin(decl, annos)
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                decl.EnableAttr(Attribute.GLOBAL)
            }
            return decl
        }
        if (SeeingFinalizer()) { return ParseFinalizer(scopeKind, modifiers, annos) }
        let ret = InvalidDecl(lookView.Begin())
        DiagExpectedDeclaration(scopeKind)

        ret.EnableAttr(Attribute.IS_BROKEN)
        ImplementConsumeStrategy(scopeKind)
        SetBeginToAnnotationsBegin(ret, annos)
        ret.end = lastView.End()
        return ret
    }

    private func CheckOverflowAnnotation(annos: ArrayList<Annotation>, scopeKind: ScopeKind): Unit {
        if (annos.isEmpty()) {
            return
        }
        if (SeeingAny([TokenKind.FUNC, TokenKind.MAIN, TokenKind.INIT, TokenKind.AT_EXCL]) || SeeingMacroCall()) {
            return
        }
        if (SeeingPrimaryConstructor(scopeKind)) {
            return
        }
        for (anno in annos) {
            if (anno.kind == AnnotationKind.NUMERIC_OVERFLOW) {
                DiagUnexpectedAnnoOn(anno, PeekView().Begin(), anno.identifier.Val(), PeekView().Value())
                anno.isBroken = true
                break
            }
        }
    }

    func CheckAnnotationAnno(annos: ArrayList<Annotation>, decl: Decl): Unit {
        for (anno in annos) {
            if (anno.kind != AnnotationKind.ANNOTATION) {
                continue
            }
            if (decl.astKind == ASTKind.MACRO_EXPAND_DECL) {
                if (let Some(invocation) <- decl.GetInvocation()) {
                    if (let Some(innerDecl) <- invocation.decl) {
                        CheckAnnotationAnno(annos, innerDecl)
                    }
                }
                return
            }
            if (decl.astKind != ASTKind.CLASS_DECL && decl.astKind != ASTKind.INVALID_DECL) {
                DiagUnexpectedAnnoOnKind(anno, decl.keywordPos, anno.identifier.Val(), decl.astKind)
                return
            }
            for (modifier in decl.modifiers) {
                if (modifier.modifier == TokenKind.ABSTRACT || modifier.modifier == TokenKind.OPEN ||
                    modifier.modifier == TokenKind.SEALED) {
                    DiagUnexpectedAnnoOn(anno, modifier.begin, anno.identifier.Val(), modifier.ToString())
                    return
                }
            }
        }
    }

    private func CheckAnnotationAnno(annos: ArrayList<Annotation>, modifiers: ArrayList<Modifier>): Unit {
        for (anno in annos) {
            if (anno.kind != AnnotationKind.ANNOTATION) {
                continue
            }
            if (!Seeing(TokenKind.CLASS) && !Seeing(TokenKind.AT)) {
                DiagUnexpectedAnnoOn(anno, PeekView().Begin(), anno.identifier.Val(), PeekView().Value())
                return
            }
            for (modifier in modifiers) {
                if (modifier.modifier == TokenKind.ABSTRACT || modifier.modifier == TokenKind.OPEN ||
                    modifier.modifier == TokenKind.SEALED) {
                    DiagUnexpectedAnnoOn(anno, modifier.begin, anno.identifier.Val(), modifier.ToString())
                    return
                }
            }
        }
    }

    func ParseFuncDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): FuncDecl {
        let ret = FuncDecl()
        try (cs = ChainScope(this, ret)) {
            ret.keywordPos = PeekView().Begin()
            ret.begin = PeekView().Begin()
            Next()
            var funcScopeKind = scopeKind
            if (forImport && ScopeKindEquals(funcScopeKind, ScopeKind.CLASS_BODY) &&
                HasModifier(modifiers, TokenKind.MUT)) {
                funcScopeKind = ScopeKind.INTERFACE_BODY
            }
            let arktsAnnotated = HasAnnotation(annos, AnnotationKind.ARKTS)
            let wasmJsImported = wasmJsInteropEnabled && HasAnnotation(annos, AnnotationKind.JS)
            if ((arktsAnnotated || wasmJsImported) && ScopeKindEquals(funcScopeKind, ScopeKind.TOPLEVEL) &&
                HasModifier(modifiers, TokenKind.FOREIGN)) {
                // Preserve source identity even when another modifier fails validation.
                ret.EnableAttr(Attribute.FOREIGN)
            }
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, funcScopeKind, DefKind.FUNC,
                arktsAnnotated: arktsAnnotated, wasmJsImported: wasmJsImported))
            if (ret.TestAttr(Attribute.OPERATOR)) {
                ret.identifier = ExpectOperatorIdentifier(ret)
            } else {
                ret.identifier = ExpectIdentifierWithPos(ret)
            }
            if (ret.identifier.Begin() == INVALID_POSITION) {
                ret.identifier.SetPos(PeekView().Begin(), PeekView().End())
            }
            for (modifier in modifiers) {
                ret.modifiers.add(modifier)
            }
            let body = ParseFuncBody(funcScopeKind)
            ret.funcBody = body
            let hasNoBody = body.body.isNone()
            let hasNoReturnType = body.retType.isNone()
            if (ret.TestAttr(Attribute.COMMON) && hasNoReturnType && hasNoBody) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_common_function_must_have_return_type, ret).Emit()
            }
            if (ret.TestAttr(Attribute.SPECIFIC) && hasNoReturnType && hasNoBody) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_specific_function_must_have_return_type, ret).Emit()
            }
            if (HasModifier(modifiers, TokenKind.UNSAFE) ||
                (HasModifier(modifiers, TokenKind.FOREIGN) && !wasmJsImported &&
                    !HasAnnotation(annos, AnnotationKind.OBJ_C))) {
                SetUnsafe(ret, modifiers: modifiers)
            }
            let ffiParser = FFIParserImpl(this)
            ffiParser.CheckFuncSignature(ret, annos, funcScopeKind)
            ParseFuncDeclAnnos(annos, ret)
            CheckFuncBody(funcScopeKind, ret)
            if (let Some(funcBody) <- ret.funcBody) {
                ret.end = funcBody.end
                if (funcBody.paramLists.size > 1) {
                    ParseDiagnoseRefactor(
                        DiagKindRefactor.parse_expected_left_brace, funcBody.paramLists[1].begin, "(").Emit()
                }
                if (ret.identifier == "main" && !ret.identifier.IsRaw()) {
                    DiagIllegalFunc(ret)
                }
            }
            SetDefaultFunc(funcScopeKind, ret)
            if (!ScopeKindEquals(funcScopeKind, ScopeKind.CLASS_BODY) &&
                !ScopeKindEquals(funcScopeKind, ScopeKind.INTERFACE_BODY)) {
                ffiParser.CheckForeignNameAnnotation(ret)
            }
            if (!ScopeKindEquals(funcScopeKind, ScopeKind.CLASS_BODY)) {
                ffiParser.ObjC().CheckInitAnnotation(ret)
            }
        }
        return ret
    }

    private func ParseFuncDeclAnnos(annos: ArrayList<Annotation>, decl: Decl): Unit {
        decl.annotations.clear()
        for (anno in annos) {
            decl.annotations.add(anno)
            if (anno.kind == AnnotationKind.ARKTS) {
                decl.EnableAttr(Attribute.ARKTS)
            } else if (anno.kind == AnnotationKind.INTRINSIC) {
                decl.EnableAttr(Attribute.INTRINSIC)
            } else if (anno.kind == AnnotationKind.NUMERIC_OVERFLOW) {
                decl.EnableAttr(Attribute.NUMERIC_OVERFLOW)
                if (let Some(fd) <- (decl as FuncDecl)) {
                    fd.overflowStrategy = anno.overflowStrategy
                } else if (let Some(ctor) <- (decl as PrimaryCtorDecl)) {
                    ctor.overflowStrategy = anno.overflowStrategy
                } else {
                    let entry = (decl as MainDecl).getOrThrow()
                    entry.overflowStrategy = anno.overflowStrategy
                }
            } else if (anno.kind == AnnotationKind.FASTNATIVE) {
                if (let Some(fd) <- (decl as FuncDecl)) {
                    fd.isFastNative = true
                } else if (let Some(ctor) <- (decl as PrimaryCtorDecl)) {
                    ctor.isFastNative = true
                } else {
                    let entry = (decl as MainDecl).getOrThrow()
                    entry.isFastNative = true
                }
            }
            if (anno.kind == AnnotationKind.FROZEN && (let Some(fd) <- (decl as FuncDecl))) {
                fd.isFrozen = true
            }
        }
    }

    func ParseMacroDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): MacroDecl {
        let ret = MacroDecl()
        try (cs = ChainScope(this, ret)) {
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            let keywordToken = ExpectView(TokenKind.MACRO, "expected 'macro'")
            ret.keywordPos = keywordToken.Begin()
            ret.begin = keywordToken.Begin()
            CheckDeclarationInScope(scopeKind, DefKind.MACRO)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.MACRO))
            ret.EnableAttr(Attribute.MACRO_FUNC)
            ret.identifier = ExpectIdentifierWithPos(ret)
            if (IsBuiltinAnnotationName(ret.identifier.Val()) || IsBuiltinMacroDeclName(ret.identifier.Val())) {
                let builtinKind = if (IsBuiltinMacroDeclName(ret.identifier.Val())) { "macro" } else { "annotation" }
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_macro_define_conflicted_with_builtin,
                    MakeRange(ret.identifier.Begin(), ret.identifier.End()),
                    ret.identifier.Val(),
                    builtinKind).Emit()
                ret.EnableAttr(Attribute.HAS_BROKEN)
            }
            let body = ParseMacroBody(ret)
            ret.funcBody = body
            ret.end = body.end
            if (!ret.TestAttr(Attribute.PUBLIC) && !ret.TestAttr(Attribute.IS_BROKEN)) {
                DiagExpectPublicBeforeMacroCall(ret)
                ret.EnableAttr(Attribute.IS_BROKEN)
            }
            if (let Some(file) <- currentFile) {
                if ((let None <- file.packageSpec) || !file.packageSpec.getOrThrow().hasMacro) {
                    if (ret.identifier.Begin().IsZero()) {
                        ParseDiagnoseRefactor(
                            DiagKindRefactor.parse_expected_macro_decl_define_in_macro_package,
                            MakeRange(ret.begin, lastView.End())).Emit()
                    } else {
                        ParseDiagnoseRefactor(
                            DiagKindRefactor.parse_expected_macro_decl_define_in_macro_package,
                            MakeRange(ret.identifier.Begin(), ret.identifier.End())).Emit()
                    }
                }
            }
        }
        return ret
    }

    private func ParseMacroBody(macroDecl: MacroDecl): FuncBody {
        let body = FuncBody()
        body.begin = PeekView().Begin()
        body.paramLists.add(ParseMacroParameterList(macroDecl))
        if (Skip(TokenKind.COLON)) {
            body.colonPos = lastView.Begin()
            body.retType = ParseType()
            if (let Some(retType) <- body.retType) {
                CheckMacroParamType(macroDecl, retType, true)
                body.end = retType.end
            }
        }
        if (body.retType.isNone()) {
            let retPos = if (lastView.Begin() == INVALID_POSITION) { PeekView().Begin() } else { lastView.Begin() }
            body.retType = MakeTokensRefType(retPos)
        }
        if (Seeing(TokenKind.LCURL)) {
            body.body = ParseBlock(ScopeKind.MACRO_BODY)
            if (let Some(block) <- body.body) {
                body.end = block.end
            }
        } else {
            let invalidBlock = Block()
            invalidBlock.begin = lastView.End()
            invalidBlock.end = lastView.End()
            invalidBlock.isBroken = true
            body.body = invalidBlock
            body.end = invalidBlock.end
            DiagMissingBody("macro", if (!macroDecl.identifier.Valid()) { "" } else { " '" + macroDecl.identifier.Val() + "'" },
                PeekView().End())
        }
        return body
    }

    private func ParseMacroParameterList(macroDecl: MacroDecl): FuncParamList {
        let paramList = ParseParameterList(ScopeKind.MACRO_BODY)
        if ((paramList.params.isEmpty() || paramList.params.size > 2) &&
            !paramList.TestAttr(Attribute.IS_BROKEN)) {
            let pos = if (paramList.params.isEmpty()) { paramList.begin } else { paramList.params[0].begin }
            let diagKind = if (paramList.params.isEmpty()) {
                DiagKindRefactor.parse_macro_unexpected_empty_parameter
            } else {
                DiagKindRefactor.parse_macro_expected_right_parameter_nums
            }
            ParseDiagnoseRefactor(diagKind, pos).Emit()
        } else {
            for (param in paramList.params) {
                if (let Some(paramType) <- param.typeNode) {
                    CheckMacroParamType(macroDecl, paramType, false)
                } else {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_macro_illegal_param_type, lookView).Emit()
                    macroDecl.EnableAttr(Attribute.HAS_BROKEN)
                }
                if (param.isNamedParam) {
                    DiagMacroUnexpectNamedParam(param)
                    macroDecl.EnableAttr(Attribute.HAS_BROKEN)
                }
            }
        }
        return paramList
    }

    private func CheckMacroParamType(macroDecl: MacroDecl, typeNode: Type, isReturnTy: Bool): Unit {
        if (let Some(modal) <- typeNode.modal) {
            if (modal.local != ASTMode.NOT) {
                DiagnoseUnexpectedLocalMode(modal)
                macroDecl.EnableAttr(Attribute.HAS_BROKEN)
                return
            }
        }
        if (IsTokensRefType(typeNode)) {
            return
        }
        if (isReturnTy) {
            DiagExpectMacroParamType(typeNode)
        } else {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_macro_illegal_param_type, typeNode).Emit()
        }
        macroDecl.EnableAttr(Attribute.HAS_BROKEN)
    }

    private func IsTokensRefType(typeNode: Type): Bool {
        if (let Some(refType) <- (typeNode as RefType)) {
            return refType.ref.identifier.Val() == "Tokens"
        }
        return false
    }

    private func MakeTokensRefType(pos: Position): RefType {
        let typeNode = RefType()
        typeNode.begin = pos
        typeNode.end = pos
        typeNode.ref.identifier = SrcIdentifier("Tokens", "Tokens", pos, pos, false)
        return typeNode
    }

    private func IsBuiltinMacroDeclName(identifier: String): Bool {
        return identifier == "sourcePackage" || identifier == "sourceFile" || identifier == "sourceLine"
    }

    func ParseMainDecl(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): MainDecl {
        let ret = MainDecl()
        try (cs = ChainScope(this, ret)) {
            CheckNoDeprecatedAnno(annos, "main")
            ApplyModifiersAndAnnotations(ret, modifiers, annos)
            let keywordToken = ExpectView(TokenKind.MAIN, "expected function keyword")
            ret.keywordPos = keywordToken.Begin()
            ret.begin = keywordToken.Begin()
            ret.identifier = SrcIdentifier("main", "main", ret.keywordPos, ret.keywordPos + 4, false)
            CheckDeclarationInScope(scopeKind, DefKind.MAIN)
            let body = ParseFuncBody(ScopeKind.MAIN_BODY)
            ret.funcBody = body
            ret.end = body.end
            if (body.paramLists.size > 1) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_expected_left_brace, body.paramLists[1].begin, "(").Emit()
            }
            for (anno in annos) {
                if (IsWasmJsAnnotationKind(anno.kind)) { continue }
                if (!compileOptions.experimentalMode && IsArkTSOnlyAnnotationKind(anno.kind)) { continue }
                if (anno.kind != AnnotationKind.WHEN && anno.kind != AnnotationKind.NUMERIC_OVERFLOW &&
                    anno.kind != AnnotationKind.C) {
                    DiagUnexpectedAnnoOn(annos[0], ret.identifier.Begin(), annos[0].identifier.Val(),
                        ret.identifier.Val())
                }
            }
            if (let None <- body.body) {
                DiagMissingBody("main function", "", lastView.End())
            }
            ParseFuncDeclAnnos(annos, ret)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.MAIN))
            if (ret.TestAttr(Attribute.UNSAFE)) {
                SetUnsafe(ret, modifiers: modifiers)
            }
        }
        return ret
    }

    private func CheckFuncBody(scopeKind: ScopeKind, decl: FuncDecl): Unit {
        if (let Some(funcBody) <- decl.funcBody) {
            if (let Some(_) <- funcBody.generic) {
                decl.EnableAttr(Attribute.GENERIC)
            }
        }
        if (decl.TestAttr(Attribute.INTRINSIC)) {
            if (!ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) && !ScopeKindEquals(scopeKind, ScopeKind.UNKNOWN_SCOPE)) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_intrinsic_function_must_be_toplevel,
                    MakeRange(decl.begin, lastView.End())).Emit()
            }
            if (let Some(funcBody) <- decl.funcBody) {
                if (let Some(block) <- funcBody.body) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_intrinsic_function_cannot_have_body, block).Emit()
                }
            }
        }

        let inClassLikeScope = ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) ||
            ScopeKindEquals(scopeKind, ScopeKind.INTERFACE_BODY)
        if (let Some(funcBody) <- decl.funcBody) {
            if ((let None <- funcBody.body) && !parseDeclFile &&
                !ScopeKindEquals(scopeKind, ScopeKind.UNKNOWN_SCOPE) &&
                !decl.TestAnyAttr(Attribute.FOREIGN, Attribute.INTRINSIC, Attribute.OBJ_C_FOREIGN)) {
                if (CanBeAbstract(decl, scopeKind)) {
                    decl.EnableAttr(Attribute.ABSTRACT)
                } else if (!funcBody.TestAttr(Attribute.HAS_BROKEN) && !inClassLikeScope &&
                    !decl.TestAttr(Attribute.COMMON)) {
                    DiagMissingBody(
                        "function",
                        if (!decl.identifier.Valid()) { "" } else { " '${decl.identifier.Val()}'" },
                        lastView.End())
                }
            }
        }

        if (decl.TestAnyAttr(Attribute.FOREIGN)) {
            let funcBody = decl.funcBody.getOrThrow()
            if (decl.TestAttr(Attribute.GENERIC)) {
                if (let Some(generic) <- funcBody.generic) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_foreign_func_should_not_be_generic, generic).Emit()
                } else {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_foreign_func_should_not_be_generic, decl).Emit()
                }
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (let None <- funcBody.retType) {
                var foreignPos = decl.keywordPos
                for (modifier in decl.modifiers) {
                    if (modifier.modifier == TokenKind.FOREIGN) {
                        foreignPos = modifier.begin
                        break
                    }
                }
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_foreign_func_must_declare_return_type,
                    MakeRange(foreignPos, decl.keywordPos + 4)).Emit()
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (let Some(block) <- funcBody.body) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_foreign_function_with_body, block).Emit()
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
        }
        CheckVariableParams(decl)
    }

    private func CheckInitCtorDeclBody(ctor: FuncDecl): Unit {
        if (let Some(owner) <- ctor.outerDecl && owner.IsClassLikeDecl() &&
            owner.TestAttr(Attribute.FOREIGN) &&
            (owner.HasAnno(AnnotationKind.ARKTS) || (wasmJsInteropEnabled && owner.HasAnno(AnnotationKind.JS)))) {
            return
        }
        let missingBody = match (ctor.funcBody) {
            case Some(funcBody) => funcBody.body.isNone()
            case None => true
        }
        if (missingBody &&
            !ctor.TestAnyAttr(Attribute.COMMON, Attribute.JAVA_FOREIGN, Attribute.OBJ_C_FOREIGN)) {
            DiagMissingBody("constructor", "", ctor.end)
            if (!parseDeclFile) {
                ctor.EnableAttr(Attribute.HAS_BROKEN)
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:492-499
    private func CheckPropDeclJavaMirror(decl: PropDecl): Unit {
        if (let Some(outerDecl) <- decl.outerDecl && outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_java_mirror_prop_is_forbidden, decl).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
            outerDecl.EnableAttr(Attribute.HAS_BROKEN)
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:501-508
    private func CheckPrimaryCtorDeclJavaMirror(ctor: PrimaryCtorDecl): Unit {
        if (let Some(outerDecl) <- ctor.outerDecl && outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
            ctor.EnableAttr(Attribute.JAVA_FOREIGN)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            ParseDiagnoseRefactor(DiagKindRefactor.parse_java_mirror_decl_cannot_have_primary_ctor, ctor).Emit()
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:521-562
    private func CheckJavaInteropMember(decl: Decl): Unit {
        let outerDecl = decl.outerDecl.getOrThrow()
        if (outerDecl.TestAttr(Attribute.JAVA_EXPORT) &&
            !outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
            if (decl.GetGeneric().isSome()) {
                FFIParserImpl(this).Java().DiagJavaImplCannotBeGeneric(decl)
                return
            }
            if (decl.astKind == ASTKind.FUNC_DECL &&
                decl.TestAttr(Attribute.CONSTRUCTOR) && decl.TestAttr(Attribute.STATIC)) {
                FFIParserImpl(this).Java().DiagJavaImplCannotHaveStaticInit(decl)
                return
            }
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
                CheckInitCtorDeclJavaMirror(funcDecl)
            } else if (funcDecl.TestAttr(Attribute.FINALIZER) && outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
                FFIParserImpl(this).Java().DiagJavaMirrorCannotHaveFinalizer(funcDecl)
            } else {
                CheckMemberFuncJavaMirror(funcDecl)
                FFIParserImpl(this).CheckForeignNameAnnotation(funcDecl)
            }
        } else if (let Some(propDecl) <- (decl as PropDecl)) {
            CheckPropDeclJavaMirror(propDecl)
            FFIParserImpl(this).CheckForeignNameAnnotation(propDecl)
        } else if (let Some(primaryCtorDecl) <- (decl as PrimaryCtorDecl)) {
            CheckPrimaryCtorDeclJavaMirror(primaryCtorDecl)
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:564-619
    private func CheckObjCInteropMember(member: Decl): Unit {
        let outerDecl = member.outerDecl.getOrThrow()
        if (outerDecl.TestAttr(Attribute.OBJ_C_EXPORT)) {
            if (member.GetGeneric().isSome()) {
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
                member.EnableAttr(Attribute.IS_BROKEN)
                FFIParserImpl(this).ObjC().DiagObjCImplCannotBeGeneric(member)
                return
            }
            if (member.astKind == ASTKind.FUNC_DECL &&
                member.TestAttr(Attribute.CONSTRUCTOR) && member.TestAttr(Attribute.STATIC)) {
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
                member.EnableAttr(Attribute.IS_BROKEN)
                FFIParserImpl(this).ObjC().DiagObjCImplCannotHaveStaticInit(member)
                return
            }
        }
        if (let Some(funcDecl) <- (member as FuncDecl)) {
            if (funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
                CheckInitCtorDeclObjCMirror(funcDecl)
                FFIParserImpl(this).CheckForeignNameAnnotation(funcDecl)
            } else if (funcDecl.TestAttr(Attribute.FINALIZER) && outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
                funcDecl.EnableAttr(Attribute.IS_BROKEN)
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHaveFinalizer(funcDecl)
            } else {
                CheckMemberFuncObjCMirror(funcDecl)
                FFIParserImpl(this).CheckForeignNameAnnotation(funcDecl)
                FFIParserImpl(this).ObjC().CheckInitAnnotation(funcDecl)
                FFIParserImpl(this).ObjC().CheckOptionalAnnotation(funcDecl)
            }
        } else if (let Some(varDecl) <- (member as VarDecl)) {
            CheckVarDeclObjCMirror(varDecl)
        } else if (let Some(propDecl) <- (member as PropDecl)) {
            CheckPropDeclObjCMirror(propDecl)
            FFIParserImpl(this).CheckForeignNameAnnotation(propDecl)
        } else if (let Some(primaryCtorDecl) <- (member as PrimaryCtorDecl)) {
            CheckPrimaryCtorDeclObjCMirror(primaryCtorDecl)
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:651-674
    private func CheckMemberFuncObjCMirror(funcDecl: FuncDecl): Unit {
        if (let Some(outerDecl) <- funcDecl.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            funcDecl.EnableAttr(Attribute.OBJ_C_FOREIGN)
            if (funcDecl.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHavePrivateMember(funcDecl)
                funcDecl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (HasModifier(funcDecl.modifiers, TokenKind.CONST)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHaveConstMember(funcDecl)
                funcDecl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            FFICheckClassLikeFuncBody(funcDecl,
                DiagKindRefactor.parse_objc_mirror_method_must_have_return_type,
                DiagKindRefactor.parse_objc_mirror_method_cannot_have_body)
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:718-757
    private func CheckInitCtorDeclObjCMirror(ctor: FuncDecl): Unit {
        if (let Some(outerDecl) <- ctor.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            ctor.constructorCall = ConstructorCall.OTHER_INIT
            ctor.EnableAttr(Attribute.OBJ_C_FOREIGN)
            if (ctor.TestAttr(Attribute.STATIC)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHaveStaticInit(ctor)
                ctor.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (HasModifier(ctor.modifiers, TokenKind.CONST)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHaveConstMember(ctor)
                ctor.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (ctor.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHavePrivateMember(ctor)
                ctor.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (let Some(funcBody) <- ctor.funcBody) {
                if (let Some(body) <- funcBody.body) {
                    ctor.EnableAttr(Attribute.IS_BROKEN)
                    ParseDiagnoseRefactor(
                        DiagKindRefactor.parse_objc_mirror_ctor_cannot_have_body, body.begin).Emit()
                } else {
                    let body = Block()
                    body.EnableAttr(Attribute.COMPILER_ADD)
                    body.EnableAttr(Attribute.IMPLICIT_ADD)
                    body.begin = ctor.end
                    body.curFile = ctor.curFile
                    body.end = ctor.end
                    if (let Some(ty) <- ctor.GetTy()) {
                        body.SetTy(ty)
                    }
                    funcBody.body = body
                }
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:759-784
    private func CheckVarDeclObjCMirror(field: VarDecl): Unit {
        if (let Some(outerDecl) <- field.outerDecl) {
            if (!outerDecl.TestAnyAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            field.EnableAttr(Attribute.OBJ_C_FOREIGN)
            if (field.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHavePrivateMember(field)
                field.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (field.TestAttr(Attribute.STATIC)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorFieldCannotBeStatic(field)
                field.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (field.initializer.isSome()) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorFieldCannotHaveInitializer(field)
                field.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:786-816
    private func CheckPropDeclObjCMirror(propDecl: PropDecl): Unit {
        if (let Some(outerDecl) <- propDecl.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            propDecl.EnableAttr(Attribute.OBJ_C_FOREIGN)
            if (!outerDecl.TestAttr(Attribute.ABSTRACT)) {
                propDecl.DisableAttr(Attribute.ABSTRACT)
            }
            if (propDecl.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHavePrivateMember(propDecl)
                propDecl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (!propDecl.getters.isEmpty()) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_objc_mirror_prop_cannot_have_getter, propDecl,
                    propDecl.identifier.Val()).Emit()
                propDecl.EnableAttr(Attribute.IS_BROKEN)
            } else {
                InsertPropGetterSignature(propDecl, Attribute.OBJ_C_FOREIGN)
            }
            if (!propDecl.setters.isEmpty()) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_objc_mirror_prop_cannot_have_setter, propDecl,
                    propDecl.identifier.Val()).Emit()
                propDecl.EnableAttr(Attribute.IS_BROKEN)
            } else if (propDecl.isVar) {
                InsertPropSetterSignature(propDecl, Attribute.OBJ_C_FOREIGN)
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:818-827
    private func CheckPrimaryCtorDeclObjCMirror(ctor: PrimaryCtorDecl): Unit {
        if (let Some(outerDecl) <- ctor.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            ctor.EnableAttr(Attribute.OBJ_C_FOREIGN)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            ParseDiagnoseRefactor(DiagKindRefactor.parse_objc_mirror_cannot_have_primary_ctor, ctor).Emit()
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:621-649
    private func CheckMemberFuncJavaMirror(decl: FuncDecl): Unit {
        if (let Some(outerDecl) <- decl.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
                return
            }
            decl.EnableAttr(Attribute.JAVA_FOREIGN)
            if (decl.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).Java().DiagJavaMirrorCannotHavePrivateMember(decl)
                decl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (HasModifier(decl.modifiers, TokenKind.CONST)) {
                FFIParserImpl(this).Java().DiagJavaMirrorCannotHaveConstMember(decl)
                decl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            FFICheckClassLikeFuncBody(decl,
                DiagKindRefactor.parse_java_mirror_function_must_have_return_type,
                DiagKindRefactor.parse_java_mirror_function_cannot_have_body)
            if (outerDecl.astKind == ASTKind.INTERFACE_DECL &&
                HasAnnotation(decl.annotations, AnnotationKind.JAVA_HAS_DEFAULT)) {
                decl.EnableAttr(Attribute.JAVA_HAS_DEFAULT)
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:676-716
    private func CheckInitCtorDeclJavaMirror(ctor: FuncDecl): Unit {
        if (!ctor.TestAttr(Attribute.JAVA_FOREIGN)) {
            return
        }
        ctor.EnableAttr(Attribute.JAVA_FOREIGN)
        ctor.DisableAttr(Attribute.ABSTRACT)
        ctor.constructorCall = ConstructorCall.OTHER_INIT
        let outerDecl = ctor.outerDecl.getOrThrow()
        if (ctor.TestAttr(Attribute.STATIC)) {
            FFIParserImpl(this).Java().DiagJavaMirrorCannotHaveStaticInit(ctor)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            outerDecl.EnableAttr(Attribute.HAS_BROKEN)
            outerDecl.EnableAttr(Attribute.IS_BROKEN)
        }
        if (HasModifier(ctor.modifiers, TokenKind.CONST)) {
            FFIParserImpl(this).Java().DiagJavaMirrorCannotHaveConstMember(ctor)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            outerDecl.EnableAttr(Attribute.HAS_BROKEN)
            outerDecl.EnableAttr(Attribute.IS_BROKEN)
        }
        if (ctor.TestAttr(Attribute.PRIVATE)) {
            FFIParserImpl(this).Java().DiagJavaMirrorCannotHavePrivateMember(ctor)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            outerDecl.EnableAttr(Attribute.HAS_BROKEN)
            outerDecl.EnableAttr(Attribute.IS_BROKEN)
        }
        if (let Some(funcBody) <- ctor.funcBody) {
            if (let Some(body) <- funcBody.body) {
                ctor.EnableAttr(Attribute.IS_BROKEN)
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_java_mirror_constructor_cannot_have_body, body.begin).Emit()
            } else {
                let body = Block()
                body.EnableAttr(Attribute.COMPILER_ADD)
                body.EnableAttr(Attribute.IMPLICIT_ADD)
                body.begin = ctor.end
                body.curFile = ctor.curFile
                body.end = ctor.end
                if (let Some(ty) <- ctor.GetTy()) {
                    body.SetTy(ty)
                }
                funcBody.body = body
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:2103-2119
    private func FFICheckClassLikeFuncBody(decl: FuncDecl, functionMustHaveReturnType: DiagKindRefactor,
        functionCanNotHaveBody: DiagKindRefactor): Unit {
        if (let None <- decl.funcBody) {
            return
        }
        let funcBody = decl.funcBody.getOrThrow()
        if (funcBody.retType.isNone() && !funcBody.TestAttr(Attribute.HAS_BROKEN)) {
            ParseDiagnoseRefactor(functionMustHaveReturnType, decl, decl.identifier.Val()).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
        if (funcBody.body.isSome()) {
            ParseDiagnoseRefactor(functionCanNotHaveBody, decl, decl.identifier.Val()).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
    }

    func CheckConstructorBody(ctor: FuncDecl, scopeKind: ScopeKind, inMacro!: Bool = false): Unit {
        CJC_ASSERT(ctor.TestAttr(Attribute.CONSTRUCTOR))
        if (let Some(funcBody) <- ctor.funcBody) {
            if (let Some(retType) <- funcBody.retType) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_invalid_return_type, retType, "constructor").Emit()
                ctor.EnableAttr(Attribute.HAS_BROKEN)
            }
        }
        let isInClassLike = ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) ||
            ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY)
        let missingBody = match (ctor.funcBody) {
            case Some(funcBody) => funcBody.body.isNone()
            case None => true
        }
        if ((!isInClassLike || inMacro) && missingBody && !ctor.TestAttr(Attribute.COMMON)) {
            DiagMissingBody("constructor", "", ctor.end)
            ctor.EnableAttr(Attribute.HAS_BROKEN)
        }
    }

    private func CanBeAbstract(decl: Decl, scopeKind: ScopeKind): Bool {
        match (decl.astKind) {
            case ASTKind.FUNC_DECL =>
                if (let Some(funcDecl) <- (decl as FuncDecl)) {
                    if (let Some(funcBody) <- funcDecl.funcBody) {
                        if (let Some(_) <- funcBody.body) {
                            return false
                        }
                    }
                }
            case ASTKind.PROP_DECL =>
                if (let Some(propDecl) <- (decl as PropDecl)) {
                    if (!propDecl.getters.isEmpty() || !propDecl.setters.isEmpty()) {
                        return false
                    }
                }
            case ASTKind.PRIMARY_CTOR_DECL =>
                if (let Some(primaryCtor) <- (decl as PrimaryCtorDecl)) {
                    if (primaryCtor.funcBody.isNone()) {
                        let primaryCtorBody = primaryCtor.funcBody.getOrThrow()
                        if (let Some(_) <- primaryCtorBody.body) {
                            return false
                        }
                    }
                }
            case _ => ()
        }
        if (ScopeKindEquals(scopeKind, ScopeKind.INTERFACE_BODY)) {
            return true
        }
        if (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) && !decl.TestAttr(Attribute.COMMON)) {
            return true
        }
        return false
    }

    private func CheckVariableParams(decl: FuncDecl): Unit {
        if (let None <- decl.funcBody) {
            return
        }
        let body = decl.funcBody.getOrThrow()
        if (body.paramLists.size != 1) {
            return
        }
        let paramList = body.paramLists[0]
        let params = paramList.params
        let ellipsis = TokenKindLiteral(TokenKind.ELLIPSIS)
        var varargIdx: Option<Int64> = None
        var index = 0
        while (index < params.size) {
            if (params[index].identifier.Val() == ellipsis) {
                decl.hasVariableLenArg = true
                decl.variadicArgIndex = UInt64(index)
                paramList.hasVariableLenArg = true
                paramList.variadicArgIndex = UInt64(index)

                if (!decl.TestAttr(Attribute.FOREIGN)) {
                    ParseDiagnoseRefactor(
                        DiagKindRefactor.parse_variable_length_parameter_only_in_the_foreign_function,
                        MakeRange(decl.keywordPos, decl.identifier.End())).Emit()
                    decl.EnableAttr(Attribute.IS_BROKEN)
                    break
                }

                if (index == 0) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_variable_length_parameter_can_not_be_first, params[index]).Emit()
                    decl.EnableAttr(Attribute.IS_BROKEN)
                } else if (index != params.size - 1) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_variable_length_parameter_must_in_the_end, params[index]).Emit()
                    decl.EnableAttr(Attribute.IS_BROKEN)
                } else {
                    varargIdx = Some(index)
                }
            }
            index++
        }
        if (let Some(idx) <- varargIdx) {
            params.remove(at: idx)
        }
    }

    // C++: Parse/ParseDecl.cpp:2264-2284 ParserImpl::CheckVariableParams(AST::PrimaryCtorDecl&).
    private func CheckVariableParams(decl: PrimaryCtorDecl): Unit {
        if (let None <- decl.funcBody) {
            return
        }
        let body = decl.funcBody.getOrThrow()
        if (body.paramLists.size != 1) {
            return
        }
        let paramList = body.paramLists[0]
        let params = paramList.params
        let ellipsis = TokenKindLiteral(TokenKind.ELLIPSIS)
        var index = 0
        while (index < params.size) {
            if (params[index].identifier.Val() == ellipsis) {
                decl.hasVariableLenArg = true
                paramList.hasVariableLenArg = true
                paramList.variadicArgIndex = UInt64(index)
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_variable_length_parameter_only_in_the_foreign_function,
                    MakeRange(decl.keywordPos, decl.identifier.End())).Emit()
                decl.EnableAttr(Attribute.IS_BROKEN)
                break
            }
            index++
        }
    }

    private func SetDefaultFunc(scopeKind: ScopeKind, decl: Decl): Unit {
        if (!ScopeKindEquals(scopeKind, ScopeKind.INTERFACE_BODY)) {
            return
        }
        if (decl.astKind == ASTKind.FUNC_DECL) {
            let defaultFunc = !decl.TestAttr(Attribute.FOREIGN) && !decl.TestAttr(Attribute.ABSTRACT)
            if (defaultFunc) {
                decl.EnableAttr(Attribute.DEFAULT)
            }
        } else if (decl.astKind == ASTKind.PROP_DECL) {
            if (decl.TestAttr(Attribute.ABSTRACT)) {
                return
            }
            decl.EnableAttr(Attribute.DEFAULT)
            if (let Some(propDecl) <- (decl as PropDecl)) {
                for (setter in propDecl.setters) {
                    setter.EnableAttr(Attribute.DEFAULT)
                }
                for (getter in propDecl.getters) {
                    getter.EnableAttr(Attribute.DEFAULT)
                }
            }
        }
    }

    func ExpectOperatorIdentifier(ret: FuncDecl): SrcIdentifier {
        let operatorToken = SkipOverloadingOperatorView()
        if (operatorToken.kind == TokenKind.ILLEGAL) {
            DiagInvalidOverloadedOperator()
            Next()
            return SrcIdentifier("", "", PeekView().Begin(), PeekView().Begin(), false)
        }
        if (!Seeing(TokenKind.LPAREN) && !Seeing(TokenKind.LT)) {
            DiagExpectCharacter("'('")
            Next()
        }
        ret.op = operatorToken.kind
        return SrcIdentifier(operatorToken.Value(), operatorToken.Value(), operatorToken.Begin(), operatorToken.End(), false)
    }

    private func SkipOverloadingOperatorView(): TokenView {
        if (Skip(TokenKind.RSHIFT)) {
            return lastView
        }
        if (Skip(TokenKind.GE)) {
            return lastView
        }
        if (SeeingCombinator([TokenKind.GT, TokenKind.GT])) {
            let start = PeekView().Begin()
            SkipCombinator([TokenKind.GT, TokenKind.GT])
            return lexer.stream.synthetic(TokenKind.RSHIFT, ">>", start, lastView.End())
        }
        if (SeeingCombinator([TokenKind.GT, TokenKind.ASSIGN])) {
            let start = PeekView().Begin()
            SkipCombinator([TokenKind.GT, TokenKind.ASSIGN])
            return lexer.stream.synthetic(TokenKind.GE, ">=", start, lastView.End())
        }
        if (Seeing([TokenKind.LSQUARE, TokenKind.RSQUARE])) {
            let start = PeekView().Begin()
            Skip(TokenKind.LSQUARE)
            Skip(TokenKind.RSQUARE)
            return lexer.stream.synthetic(TokenKind.LSQUARE, "[]", start, lastView.End())
        }
        if (Seeing([TokenKind.LPAREN, TokenKind.RPAREN])) {
            let start = PeekView().Begin()
            Skip(TokenKind.LPAREN)
            Skip(TokenKind.RPAREN)
            return lexer.stream.synthetic(TokenKind.LPAREN, "()", start, lastView.End())
        }
        if (SkipOperator()) {
            return lastView
        }
        var invalid = lexer.stream.view(TokenId())
        invalid.kind = TokenKind.ILLEGAL
        return invalid
    }

    func SkipOperator(): Bool {
        return Skip(TokenKind.NOT) || Skip(TokenKind.ADD) || Skip(TokenKind.SUB) || Skip(TokenKind.EXP) ||
            Skip(TokenKind.MUL) || Skip(TokenKind.DIV) || Skip(TokenKind.MOD) || Skip(TokenKind.LSHIFT) ||
            Skip(TokenKind.LT) || Skip(TokenKind.LE) || Skip(TokenKind.GT) || Skip(TokenKind.EQUAL) ||
            Skip(TokenKind.NOTEQ) || Skip(TokenKind.BITAND) || Skip(TokenKind.BITXOR) || Skip(TokenKind.BITOR)
    }

    func ParseFuncBody(scopeKind: ScopeKind): FuncBody {
        let body = FuncBody()
        body.begin = lastView.Begin()
        try (cs = ChainScope(this, body)) {
            // C++: Parse/ParseDecl.cpp:2304-2307 ParserImpl::ParseFuncBody.
            if (!ScopeKindEquals(scopeKind, ScopeKind.MAIN_BODY) && Skip(TokenKind.LT)) {
                body.generic = ParseGeneric()
            }
            ParseFuncParameters(scopeKind, body)
            let paramsEnd = lastView.End()
            if (ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) ||
                ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY)) {
                ParsePropMemberBody(scopeKind, body)
                return body
            }
            if (Skip(TokenKind.COLON)) {
                body.colonPos = lastView.Begin()
                // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:2327-2341
                if (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) && Seeing(TokenKind.THISTYPE)) {
                    enableThis = true
                }
                if (SeeingAny(GetTypeFirst()) || SeeingContextualKeyword()) {
                    body.retType = ParseType(compileOptions.IsLocalModeAnalysis())
                } else {
                    body.EnableAttr(Attribute.IS_BROKEN)
                    DiagExpectedIdentifierFuncBody(body)
                    TryConsumeUntilAny([TokenKind.LCURL, TokenKind.WHERE])
                }
                if (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY)) {
                    enableThis = false
                }
            }
            ParseFuncGenericConstraints(body)
            if (Seeing(TokenKind.LCURL)) {
                body.body = ParseBlock(ScopeKind.FUNC_BODY)
                if (let Some(block) <- body.body) { body.end = block.end }
            } else if (let Some(generic) <- body.generic && !generic.genericConstraints.isEmpty()) {
                body.end = generic.genericConstraints[0].end
            } else if (let Some(retType) <- body.retType) {
                body.end = retType.end
            } else {
                body.end = paramsEnd
            }
        }
        return body
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:2368-2379
    func ParseFuncGenericConstraints(fb: FuncBody): Unit {
        if (Skip(TokenKind.WHERE)) {
            if (let None <- fb.generic) {
                DiagUnexpectedWhere(MakeRange(lastView.Begin(), lastView.End()))
            } else if (let Some(generic) <- fb.generic) {
                for (constraint in ParseGenericConstraints()) {
                    generic.genericConstraints.add(constraint)
                }
            }
        } else if (fb.generic.isSome() && Seeing(TokenKind.IDENTIFIER)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_where_brace, lookView,
                ConvertToken(lookView)).Emit()
        }
    }

    func ParseFuncParameters(scopeKind: ScopeKind, body: FuncBody): Unit {
        if (Seeing(TokenKind.LPAREN)) {
            do {
                if (ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_CLASS) ||
                    ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_STRUCT) ||
                    ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) ||
                    ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY)) {
                    body.paramLists.add(ParseParameterList(scopeKind))
                } else {
                    body.paramLists.add(ParseParameterList(ScopeKind.UNKNOWN_SCOPE))
                }
            } while (Seeing(TokenKind.LPAREN))
        } else {
            let invalid = FuncParamList()
            invalid.EnableAttr(Attribute.IS_BROKEN)
            invalid.begin = PeekView().Begin()
            invalid.end = PeekView().Begin()
            body.paramLists.add(invalid)
            let kind = if (ScopeKindEquals(scopeKind, ScopeKind.MAIN_BODY)) {
                DiagKindRefactor.parse_expected_left_paren
            } else {
                DiagKindRefactor.parse_expected_lt_paren
            }
            ParseDiagnoseRefactor(kind, Peek(), ConvertToken(Peek())).Emit()
            body.EnableAttr(Attribute.HAS_BROKEN)
        }
    }

    func ParseParameterList(scopeKind: ScopeKind): FuncParamList {
        if (!Skip(TokenKind.LPAREN)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_left_paren, lookView,
                ConvertToken(lookView)).Emit()
            let invalid = FuncParamList()
            invalid.EnableAttr(Attribute.IS_BROKEN)
            invalid.begin = lookView.Begin()
            invalid.end = lookView.Begin()
            return invalid
        }
        let list = FuncParamList()
        try (cs = ChainScope(this, list)) {
            list.begin = lastView.Begin()
            list.leftParenPos = lastView.Begin()
            if (!ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY) &&
                !ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) &&
                Seeing(TokenKind.THIS) && PeekLocalMode(1).isSome()) {
                Next()
                list.receiverPos = lastView.Begin()
                list.receiverModal = ParseLocalModeSuffix(receiverOrCall: true)
                if (Skip(TokenKind.COMMA)) {
                    list.receiverCommaPos = lastView.Begin()
                } else if (!Seeing(TokenKind.RPAREN)) {
                    DiagExpectedRightDelimiter("(", list.leftParenPos)
                    list.end = lastView.End()
                    list.EnableAttr(Attribute.IS_BROKEN)
                    return list
                }
            }
            let namedParameter = Box<Option<FuncParam>>(None)
            let memberParameter = Box<Option<FuncParam>>(None)
            ParseZeroOrMoreSepTrailing(
                { pos: Position => list.params[list.params.size - 1].commaPos = pos },
                { =>
                    let parsed = ParseParamInParamList(scopeKind, namedParameter.value, memberParameter.value)
                    let param = parsed[0]
                    namedParameter.value = parsed[1]
                    memberParameter.value = parsed[2]
                    if (param.identifier.Val() == "...") {
                        list.hasVariableLenArg = true
                        list.variadicArgIndex = UInt64(list.params.size)
                    }
                    list.params.add(param)
                    if (param.TestAttr(Attribute.IS_BROKEN)) {
                        // Preserve the next parameter or the function body when
                        // a broken parameter leaves unconsumed tokens.
                        while (!SeeingAny([TokenKind.COMMA, TokenKind.RPAREN, TokenKind.LCURL, TokenKind.END])) {
                            SkipPairedBrackets()
                            Next()
                        }
                    }
                },
                TokenKind.RPAREN)
            if (!Skip(TokenKind.RPAREN)) {
                DiagExpectedRightDelimiter("(", list.leftParenPos)
                list.end = lookView.End()
                list.EnableAttr(Attribute.IS_BROKEN)
                return list
            }
            if (ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY)) {
                if (list.params.isEmpty()) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_setter_must_contain_one_parameter, list.begin).Emit()
                } else if (list.params.size > 1) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_setter_can_only_accept_one_parameter,
                        list.params[1].begin).Emit()
                }
            }
            list.rightParenPos = lastView.Begin()
            list.end = lastView.End()
        }
        return list
    }

    func ParseFuncParam(): FuncParam {
        // C++: Parse/ParseAtom.cpp:1459-1490 ParserImpl::ParseFuncParam.
        let consumeTarget = { =>
            SeeingAny([TokenKind.DOUBLE_ARROW, TokenKind.COLON, TokenKind.COMMA, TokenKind.NL, TokenKind.SEMI,
                TokenKind.RCURL]) || SeeingCombinator(combinedDoubleArrow)
        }
        let param = FuncParam()
        try (cs = ChainScope(this, param)) {
            if (Skip(TokenKind.WILDCARD)) {
                param.identifier = SrcIdentifier("_", lookView.Begin(), lookView.End(), false)
            } else {
                param.identifier = ExpectIdentifierWithPos(param)
            }
            if (param.identifier.Empty()) {
                chainedAST[chainedAST.size - 1].EnableAttr(Attribute.IS_BROKEN)
                ConsumeUntilAny(consumeTarget, targetTokenConsumed: false)
            }
            param.isVar = false
            param.begin = lookView.Begin()
            if (Skip(TokenKind.COLON)) {
                param.colonPos = lastView.Begin()
                // A lambda parameter is a parameter slot: Sema checks its mode like a function parameter's.
                param.typeNode = ParseType(compileOptions.IsLocalModeAnalysis())
                if (let Some(typeNode) <- param.typeNode) {
                    param.end = typeNode.end
                }
            } else {
                param.end = param.identifier.GetRawEndPos()
            }
        }
        return param
    }

    private func ParseLetOrVarInParamList(scopeKind: ScopeKind, fp: FuncParam): Position {
        let isPrimaryConstructor = ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_CLASS) ||
            ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_STRUCT)
        var memberStartPos = INVALID_POSITION
        if (Skip(TokenKind.LET) || Skip(TokenKind.VAR)) {
            fp.hasLetOrVar = true
            fp.keywordPos = lastView.Begin()
            if (!isPrimaryConstructor) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_expected_parameter_rp,
                    lastView,
                    ConvertToken(lastView)).Emit()
            } else {
                fp.isMemberParam = true
                fp.isVar = lastView.kind == TokenKind.VAR
                memberStartPos = lastView.Begin()
                fp.begin = memberStartPos
            }
        } else if (HasModifier(fp.modifiers, TokenKind.CONST) && lastView.kind == TokenKind.CONST) {
            let scope = if (isPrimaryConstructor) { "primary constructor paramlist" } else { "paramlist" }
            let decl = if (isPrimaryConstructor) {
                "const member variable declaration"
            } else {
                "const variable declaration"
            }
            let builder = ParseDiagnoseRefactor(DiagKindRefactor.parse_unexpected_declaration_in_scope,
                MakeRange(lastView.Begin(), lastView.Begin() + "const".size), decl, scope)
            builder.AddMainHintArguments(decl)
            builder.Emit()
        }
        return memberStartPos
    }

    func ParseParameter(scopeKind: ScopeKind): FuncParam {
        let param = FuncParam()
        try (cs = ChainScope(this, param)) {
            ParseAnnotations(param.annotations)
            for (anno in param.annotations) {
                if (IsWasmJsAnnotationKind(anno.kind)) {
                    DiagnoseWasmJsPlacement(anno, "a JavaScript import or export declaration")
                }
            }
            let mods = ArrayList<Modifier>()
            ParseModifiers(mods)
            for (modifier in mods) { param.modifiers.add(modifier) }
        let memberStart = ParseLetOrVarInParamList(scopeKind, param)
        if (Skip(TokenKind.ELLIPSIS)) {
            param.identifier = SrcIdentifier("...", "...", lastView.Begin(), lastView.End(), false)
            param.begin = if (!param.modifiers.isEmpty()) { param.modifiers[0].begin } else { param.identifier.Begin() }
            param.end = param.identifier.End()
            return param
        }
        if (Skip(TokenKind.WILDCARD)) {
            if (param.hasLetOrVar) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_wildcard_can_not_be_used_as_member_name, lastView).Emit()
                param.EnableAttr(Attribute.IS_BROKEN)
            }
            param.identifier = SrcIdentifier("_", "_", lastView.Begin(), lastView.End(), false)
        } else {
            param.identifier = ExpectIdentifierWithPos(param)
        }
        param.begin = lookView.Begin()
        if (param.identifier.Val() == INVALID_IDENTIFIER) {
            param.begin = PeekView().Begin()
            param.typeNode = InvalidType(PeekView().Begin())
            param.assignment = InvalidExpr(PeekView().Begin())
            param.end = PeekView().End()
            param.EnableAttr(Attribute.HAS_BROKEN)
            param.EnableAttr(Attribute.IS_BROKEN)
            return param
        }
        if (!ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) &&
            !ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY) && Skip(TokenKind.NOT)) {
            if (param.identifier.Val() == "_") {
                let builder = ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_expected_character,
                    lastView,
                    "':'",
                    lastView.Value())
                builder.AddMainHintArguments("':'")
                param.EnableAttr(Attribute.IS_BROKEN)
                builder.Emit()
            }
            param.notMarkPos = lastView.Begin()
            param.isNamedParam = true
        }
        if (ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_SETTER_BODY) ||
            ScopeKindEquals(scopeKind, ScopeKind.PROP_MEMBER_GETTER_BODY)) {
            param.end = param.identifier.End()
            return param
        }
        if (!Skip(TokenKind.COLON)) {
            DiagExpectCharacter("':'")
            let invalidType = InvalidType(PeekView().Begin())
            invalidType.isBroken = true
            param.typeNode = invalidType
            param.end = invalidType.end
            param.EnableAttr(Attribute.HAS_BROKEN)
            param.EnableAttr(Attribute.IS_BROKEN)
            return param
        } else {
            param.colonPos = lastView.Begin()
            param.typeNode = ParseType(ScopeKindEquals(scopeKind, ScopeKind.UNKNOWN_SCOPE))
        }
        if (Skip(TokenKind.ASSIGN)) {
            if (!param.isNamedParam) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_expected_dot_lparen, lastView, ConvertToken(lastView)).Emit()
                param.EnableAttr(Attribute.IS_BROKEN)
            }
            param.assignPos = lastView.Begin()
            param.assignment = ParseExpr()
        }
        if (Skip(TokenKind.ELLIPSIS)) {
            param.identifier = SrcIdentifier("...", "...", lastView.Begin(), lastView.End(), false)
        }
        param.end = if (let Some(expr) <- param.assignment) {
            expr.end
        } else if (let Some(ty) <- param.typeNode) {
            ty.end
        } else {
            param.identifier.End()
        }
        if (param.isMemberParam) {
            param.begin = memberStart
        }
        }
        return param
    }

    func ParseParamInParamList(
        scopeKind: ScopeKind,
        meetNamedParameter: Option<FuncParam>,
        meetMemberParams: Option<FuncParam>
    ): (FuncParam, Option<FuncParam>, Option<FuncParam>) {
        if (SeeingMacroCallDecl() && !enableCustomAnno) {
            return (ParseMacroCall(scopeKind), meetNamedParameter, meetMemberParams)
        }
        let param = ParseParameter(scopeKind)
        var namedParameter = meetNamedParameter
        var memberParameter = meetMemberParams
        try (cs = ChainScope(this, param)) {
            if (let Some(firstNamed) <- meetNamedParameter) {
                if (!param.isNamedParam) {
                    DiagNamedParameterAfterUnnamed(param, firstNamed)
                }
            }
            if (let Some(firstMember) <- meetMemberParams) {
                if (!param.isMemberParam) {
                    DiagMemberParameterAfterRegular(param, firstMember)
                }
            }
            if (param.isNamedParam && namedParameter.isNone()) {
                namedParameter = param
            }
            if (param.isMemberParam && memberParameter.isNone()) {
                memberParameter = param
            }
            CheckModifierInParamList(scopeKind, param.modifiers, param.isMemberParam, param)
            if (Seeing(TokenKind.COMMA)) {
                param.commaPos = PeekView().Begin()
            }
            SetDeclBeginPos(param)
            CheckDeprecationOfFuncParam(param)
        }
        return (param, namedParameter, memberParameter)
    }

    func ParseVarOrLet(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): Decl {
        let key = PeekView()
        let isVar = key.kind == TokenKind.VAR
        let isConst = key.kind == TokenKind.CONST
        Next()
        if (SeeingVarWithPatternStart()) {
            return ParseVarWithPatternDecl(scopeKind, modifiers, annos, key, isVar, isConst)
        }
        if (SeeingIdentifierLike()) {
            return ParseVarDecl(scopeKind, modifiers, annos, key, isVar, isConst)
        }
        DiagExpectedIdentifierOrPattern(isVar, key.Begin(), isConst)
        ConsumeUntil(TokenKind.NL)
        return InvalidDecl(key.Begin())
    }

    private func ParseConstVariable(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        annos: ArrayList<Annotation>
    ): Decl {
        let key = lastView
        let ret: Decl
        if (SeeingVarWithPatternStart()) {
            ret = ParseVarWithPatternDecl(scopeKind, modifiers, annos, key, false, true)
        } else if (SeeingIdentifierLike()) {
            ret = ParseVarDecl(scopeKind, modifiers, annos, key, false, true)
        } else {
            DiagExpectedIdentifierOrPattern(false, key.Begin(), true)
            ConsumeUntil(TokenKind.NL)
            ret = InvalidDecl(key.Begin())
        }
        // C++ ParseDecl.cpp:248-252 moves annos through ParseVarOrLetOrConst into ret.
        annos.clear()
        return ret
    }

    private func SeeingVarWithPatternStart(): Bool {
        return Seeing(TokenKind.WILDCARD) || Seeing(TokenKind.LPAREN) ||
            SeeingIdentifierAndTargetOp([TokenKind.LPAREN, TokenKind.DOT, TokenKind.LT])
    }

    private func CheckDeclarationInScope(sk: ScopeKind, dk: DefKind): Unit {
        if (ScopeKindEquals(sk, ScopeKind.UNKNOWN_SCOPE)) {
            return
        }
        if (!HasScopeRules(dk, sk)) {
            let node = chainedAST[chainedAST.size - 1]
            if (!node.TestAttr(Attribute.HAS_BROKEN)) {
                DiagUnexpectedDeclInScope(sk)
                node.EnableAttr(Attribute.HAS_BROKEN)
            }
        }
    }

    private func ParseVarDecl(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        annos: ArrayList<Annotation>,
        key: TokenView,
        isVar: Bool,
        isConst: Bool
    ): VarDecl {
        let decl = VarDecl()
        try (cs = ChainScope(this, decl)) {
            ApplyModifiersAndAnnotations(decl, modifiers, annos)
            decl.begin = key.Begin()
            decl.isVar = isVar
            decl.isConst = isConst
            decl.keywordPos = key.Begin()
            CheckDeclarationInScope(scopeKind, DefKind.VARIABLE)
            decl.identifier = ExpectIdentifierWithPos(decl)
            ParseTypeAndExpr(decl)
            EnableModifierAttrs(decl, CheckDeclModifiers(modifiers, scopeKind, DefKind.VARIABLE,
                wasmJsImported: wasmJsInteropEnabled && decl.HasAnno(AnnotationKind.JS)))
            if (decl.HasAnno(AnnotationKind.ARKTS)) { decl.EnableAttr(Attribute.ARKTS) }
            CheckVarDeclModifiers(modifiers, decl, scopeKind, key)
            if ((ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) || ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY)) &&
                !HasModifier(modifiers, TokenKind.STATIC)) {
                if (let Some(ty) <- decl.typeNode) {
                    if (let Some(modal) <- ty.modal) {
                        DiagnoseUnexpectedLocalMode(modal)
                    }
                }
            }
        }
        return decl
    }

    private func ParseVarWithPatternDecl(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        annos: ArrayList<Annotation>,
        key: TokenView,
        isVar: Bool,
        isConst: Bool
    ): VarWithPatternDecl {
        let decl = VarWithPatternDecl()
        try (cs = ChainScope(this, decl)) {
            decl.isVar = isVar
            decl.isConst = isConst
            decl.keywordPos = key.Begin()
            decl.begin = key.Begin()
            let attrs = CheckDeclModifiers(modifiers, scopeKind, DefKind.VARIABLE)
            let pattern = ParseIrrefutablePattern(attrs, isVar, true)
            ApplyModifiersAndAnnotations(decl, modifiers, annos)
            EnableModifierAttrs(decl, attrs)
            decl.irrefutablePattern = pattern
            ParseTypeAndExpr(decl)
            if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL)) {
                let setGlobalAttr = { node: Node =>
                    node.EnableAttr(Attribute.GLOBAL)
                    VisitAction.WALK_CHILDREN
                }
                Walker(pattern, visitPre: setGlobalAttr).Walk()
            }
            if (decl.end.IsZero()) {
                decl.end = pattern.end
            }
            if ((pattern.astKind == ASTKind.TUPLE_PATTERN || pattern.astKind == ASTKind.ENUM_PATTERN ||
                    pattern.astKind == ASTKind.WILDCARD_PATTERN) &&
                (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) ||
                    ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY))) {
                DiagParseIllegalDeclarationPattern(decl, scopeKind)
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (!decl.isConst && HasModifier(modifiers, TokenKind.CONST)) {
                DiagUnExpectedModifierOnDeclaration(decl)
                decl.EnableAttr(Attribute.IS_BROKEN)
            } else if (let None <- decl.initializer) {
                if (decl.isConst) {
                    DiagConstVariableExpectedInitializer(decl)
                    decl.EnableAttr(Attribute.IS_BROKEN)
                } else if (!ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) && (let None <- decl.typeNode)) {
                    DiagExpectedTypeOrInitializerInPattern(decl)
                    decl.EnableAttr(Attribute.IS_BROKEN)
                } else if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) && !diag.ignoreScopeCheck) {
                    DiagExpectedInitializerForToplevelVar(decl)
                    decl.EnableAttr(Attribute.IS_BROKEN)
                }
            }
        }
        return decl
    }

    func ParseTypeAndExpr(ret: VarDeclAbstract): Unit {
        if (Skip(TokenKind.COLON)) {
            ret.colonPos = lastView.Begin()
            ret.typeNode = ParseType(compileOptions.IsLocalModeAnalysis())
            if (let Some(typeNode) <- ret.typeNode) {
                if (typeNode.TestAttr(Attribute.IS_BROKEN) || typeNode.TestAttr(Attribute.HAS_BROKEN)) {
                    ret.EnableAttr(Attribute.HAS_BROKEN)
                }
            }
        }
        if (Skip(TokenKind.ASSIGN)) {
            ret.assignPos = lastView.Begin()
            ret.initializer = ParseExpr(ExprKind.VAR_INIT)
        }
        ret.end = if (let Some(expr) <- ret.initializer) {
            expr.end
        } else if (let Some(ty) <- ret.typeNode) {
            ty.end
        } else if (!ret.identifier.Empty()) {
            ret.identifier.End()
        } else {
            ret.end
        }
    }

    private func CheckVarDeclModifiers(
        modifiers: ArrayList<Modifier>,
        varDecl: VarDecl,
        scopeKind: ScopeKind,
        keyToken: TokenView
    ): Unit {
        if (HasModifier(modifiers, TokenKind.UNSAFE) ||
            (HasModifier(modifiers, TokenKind.FOREIGN) && !(wasmJsInteropEnabled && varDecl.HasAnno(AnnotationKind.JS)))) {
            SetUnsafe(varDecl, modifiers: modifiers)
        }
        if (!varDecl.isConst && HasModifier(modifiers, TokenKind.CONST)) {
            DiagUnExpectedModifierOnDeclaration(varDecl)
        } else if (varDecl.isConst &&
            (ScopeKindEquals(scopeKind, ScopeKind.CLASS_BODY) || ScopeKindEquals(scopeKind, ScopeKind.STRUCT_BODY)) &&
            !HasModifier(modifiers, TokenKind.STATIC)) {
            DiagConstVariableExpectedStatic(keyToken.materialize())
        } else if ((let None <- varDecl.initializer) && !varDecl.TestAttr(Attribute.HAS_BROKEN)) {
            if (varDecl.isConst) {
                DiagConstVariableExpectedInitializer(varDecl)
            } else if (!ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) && (let None <- varDecl.typeNode)) {
                DiagExpectedOneOfTypeOrInitializer(varDecl, varDecl.identifier.Val())
            } else if (ScopeKindEquals(scopeKind, ScopeKind.TOPLEVEL) &&
                !HasModifier(modifiers, TokenKind.FOREIGN)) {
                if (let None <- varDecl.typeNode) {
                    DiagExpectedInitializerForToplevelVar(varDecl)
                } else if (!diag.ignoreScopeCheck && !HasModifier(modifiers, TokenKind.COMMON)) {
                    DiagExpectedInitializerForToplevelVar(varDecl)
                }
            }
        }
    }

    func HasModifier(modifiers: ArrayList<Modifier>, tokenKind: TokenKind): Bool {
        for (modifier in modifiers) {
            if (modifier.modifier == tokenKind) {
                return true
            }
        }
        return false
    }

    private func SeeingConsumedConstModifier(modifiers: ArrayList<Modifier>): Bool {
        return HasModifier(modifiers, TokenKind.CONST) && lastView.kind == TokenKind.CONST
    }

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
                if (CheckSkipRcurOrPrematureEnd(interfaceDecl.body.getOrThrow())) {
                    break
                }
            } else if (let Some(structDecl) <- (ret as StructDecl)) {
                SkipBlank(TokenKind.SEMI)
                if (CheckSkipRcurOrPrematureEnd(structDecl.body.getOrThrow())) {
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
        if (let Some(interfaceDecl) <- (ret as InterfaceDecl)) {
            let body = interfaceDecl.body.getOrThrow()
            body.end = body.rightCurlPos + 1
        } else if (let Some(structDecl) <- (ret as StructDecl)) {
            let body = structDecl.body.getOrThrow()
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
                ret.EnableAttr(GetAttributeByModifier(modifiers[0].modifier).getOrThrow())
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
            ParseExtendBody(ret)
            ret.end = lastView.End()
            ret.bodyScope.getOrThrow().end = ret.end
        }
        return ret
    }

    // C++ anchor: cangjie_compiler/src/Parse/Parser.cpp:522-554
    private func ParseExtendBody(ed: ExtendDecl): Unit {
        ed.bodyScope = DummyBody()
        if (!Skip(TokenKind.LCURL)) {
            DiagExpectCharacter("'{'", noteStr: "extend declaration must have body")
            ed.EnableAttr(Attribute.HAS_BROKEN)
            return
        } else {
            ed.leftCurlPos = lookView.Begin()
            ed.bodyScope.getOrThrow().begin = lookView.Begin()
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
    private func CheckClassLikeFuncBodyAbstractness(decl: FuncDecl): Unit {
        let isCommon = decl.TestAttr(Attribute.COMMON)
        let outerDecl = decl.outerDecl.getOrThrow()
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

        if (let Some(funcBody) <- decl.funcBody) {
            if (funcBody.body.isSome()) {
                return
            }
        }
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

        let hasAbstractModifier = HasModifier(decl.modifiers, TokenKind.ABSTRACT)
        if (isJavaMirrorOrJavaMirrorSubtype) {
            let ffiParser = FFIParserImpl(this)
            if (ffiParser.Java().IsAbstractFunction(decl, outerDecl)) {
                decl.EnableAttr(Attribute.ABSTRACT)
                return
            } else if (IsMirror(outerDecl)) {
                decl.DisableAttr(Attribute.ABSTRACT)
            }
        }

        if (hasAbstractModifier && !inAbstractCJMPClass) {
            var abstractModifier: Option<Modifier> = None
            for (modifier in decl.modifiers) {
                if (modifier.modifier == TokenKind.ABSTRACT) {
                    abstractModifier = modifier
                }
            }
            let modifier = abstractModifier.getOrThrow()
            try (cs = ChainScope(this, decl)) {
                DiagIllegalModifierInScope(modifier)
            }
            return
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

        let funcBody = decl.funcBody.getOrThrow()
        if (funcBody.TestAttr(Attribute.HAS_BROKEN)) {
            return
        }
        if (decl.TestAttr(Attribute.ABSTRACT) ||
            (funcBody.body.isNone() && !decl.TestAttr(Attribute.FINALIZER))) {
            if (funcBody.retType.isNone()) {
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
    private func CheckClassLikePropAbstractness(property: PropDecl): Unit {
        let outerDecl = property.outerDecl.getOrThrow()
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

    private func ParsePropMemberBody(scopeKind: ScopeKind, fb: FuncBody): Unit {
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
            ret.funcBody = ParseFuncBody(scopeKind)
            if (let Some(body) <- ret.funcBody) { ret.end = body.end }
            ArkTSParserImpl(this).CheckRestParamPlacement(ret, ret.funcBody, annos, scopeKind)
            EnableModifierAttrs(ret, CheckDeclModifiers(modifiers, scopeKind, DefKind.CONSTRUCTOR))
            CheckVariableParams(ret)
            if (ret.TestAttr(Attribute.STATIC)) {
                ret.EnableAttr(Attribute.PRIVATE)
                let body = ret.funcBody.getOrThrow()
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
            ret.funcBody = ParseFuncBody(bodyScope)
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
            let missingBody = match (ret.funcBody) {
                case Some(funcBody) => funcBody.body.isNone()
                case None => true
            }
            if (missingBody && !ret.TestAttr(Attribute.COMMON)) {
                DiagMissingBody(
                    "main constructor",
                    if (!ret.identifier.Valid()) { "" } else { " '${ret.identifier.Val()}'" },
                    lastView.End())
            }
            ParseFuncDeclAnnos(annos, ret)
            if (let Some(body) <- ret.funcBody) {
                if (let Some(retType) <- body.retType) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_invalid_return_type, retType,
                        "primary constructor").Emit()
                    ret.EnableAttr(Attribute.IS_BROKEN)
                }
                ret.end = body.end
            }
        }
        return ret
    }

    private func SetDeclBeginPos(decl: Decl): Unit {
        if (decl.modifiers.isEmpty()) {
            return
        }
        let modifiers = SortModifierByPos(decl.modifiers)
        var index: Int64 = 0
        if (!foreignBlockModifiers.isEmpty()) {
            while (index < modifiers.size && modifiers[index].modifier != TokenKind.FOREIGN) {
                index++
            }
            if (index < modifiers.size) {
                index++
            }
        }
        if (index < modifiers.size) {
            decl.begin = modifiers[index].begin
        }
    }

    func SetBeginToAnnotationsBegin(node: Node, annos: ArrayList<Annotation>): Unit {
        if (!annos.isEmpty()) {
            node.begin = annos[0].begin
        }
    }

    private func CheckModifierInParamList(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        isMember: Bool,
        fp: FuncParam
    ): Unit {
        if (modifiers.isEmpty()) {
            return
        }
        if (!isMember) {
            if (!fp.TestAttr(Attribute.HAS_BROKEN)) {
                DiagExpectNoModifier(modifiers[0])
            }
        } else {
            if (HasModifier(modifiers, TokenKind.CONST)) {
                DiagUnExpectedModifierOnDeclaration(fp)
            }
            EnableModifierAttrs(fp, CheckDeclModifiers(modifiers, scopeKind, DefKind.VARIABLE))
        }
    }

    private func CheckDeprecationOfFuncParam(param: FuncParam): Unit {
        for (anno in param.annotations) {
            if (anno.kind != AnnotationKind.DEPRECATED) {
                continue
            }
            if (!param.isNamedParam) {
                DiagDeprecatedInvalidTarget(anno, "Not named parameter")
            }
            if (param.assignment.isNone()) {
                DiagDeprecatedInvalidTarget(anno, "Parameter without default value")
            }
        }
    }

    private func EnableModifierAttrs(decl: Decl, attrs: ArrayList<Attribute>): Unit {
        for (attr in attrs) {
            decl.EnableAttr(attr)
        }
    }
}
