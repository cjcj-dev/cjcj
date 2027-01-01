package cjcj::parse

import cjcj::ast.ASTCloner
import cjcj::ast.ASTModalInfo
import cjcj::ast.ASTMode
import cjcj::ast.Node
import cjcj::ast.SortModifierByPos
import cjcj::ast.VisitAction
import cjcj::ast.Walker
import cjcj::utils.FileUtil
import std.collection.*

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
            if (let Some(cloned) <- (ASTCloner.Clone(anno) as Annotation)) {
                if (anno.kind == AnnotationKind.ARKTS) { defaults.add(cloned) } else { members.add(cloned) }
            }
        }
        ParseAnnotations(members)
        defaults.add(all: members)
        return defaults
    }

    func CheckNoDeprecatedAnno(annos: ArrayList<Annotation>, invalidTarget: String): Unit {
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
        if (SeeingPrimaryConstructor(scopeKind) || SeeingFinalizer()) {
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

    func SetDeclBeginPos(decl: Decl): Unit {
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

    func EnableModifierAttrs(decl: Decl, attrs: ArrayList<Attribute>): Unit {
        for (attr in attrs) {
            decl.EnableAttr(attr)
        }
    }
}
