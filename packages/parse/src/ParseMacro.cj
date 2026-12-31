package cjcj::parse

import std.collection.*
import cjcj::ast.AddMacroAttr
import cjcj::ast.Identifier as AstIdentifier
import cjcj::ast.INVALID_IDENTIFIER
import cjcj::ast.ScopeKind as AstScopeKind
import cjcj::ast.SortModifierByPos
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::utils.{CJC_ASSERT, CJC_NULLPTR_CHECK}

private let G_EXPRS_CONNECTED_BY_COMMA_LIST: Array<ASTKind> = [
    ASTKind.ARRAY_LIT, ASTKind.TUPLE_LIT, ASTKind.FUNC_ARG
]

extend Parser {
    private func IsBuiltinMacro(identifier: String): Bool {
        return identifier == "sourcePackage" || identifier == "sourceFile" || identifier == "sourceLine"
    }

    func SeeingParamInMacroCallExpr(): Bool {
        if (SeeingContextualKeyword() || Seeing(TokenKind.IDENTIFIER) || Seeing(TokenKind.WILDCARD)) {
            let tokens = lexer.LookAheadViewsSkipNL(1)
            if (tokens[0].kind == TokenKind.COLON || tokens[0].kind == TokenKind.NOT) {
                return true
            }
        }
        return false
    }

    func SeeingMacroCall(): Bool {
        if (SeeingFuncModeSpecifier()) {
            return false
        }
        if (!Seeing(TokenKind.AT)) {
            return false
        }
        let ahead = lexer.LookAheadViewsSkipNL(1)
        let kind = ahead[0].kind
        let idx = TokenKindIndex(kind)
        if (kind != TokenKind.IDENTIFIER &&
            (idx < TokenKindIndex(TokenKind.PUBLIC) || idx > TokenKindIndex(TokenKind.OPEN))) {
            return false
        }
        return !IsBuiltinAnnotationName(ahead[0].Value())
    }

    func SeeingMacroCallDecl(): Bool {
        if (SeeingFuncModeSpecifier()) {
            return false
        }
        if (!Seeing(TokenKind.AT) && !Seeing(TokenKind.AT_EXCL)) {
            return false
        }
        let ahead = lexer.LookAheadViewsSkipNL(1)
        let kind = ahead[0].kind
        let idx = TokenKindIndex(kind)
        if (kind != TokenKind.IDENTIFIER &&
            (idx < TokenKindIndex(TokenKind.PUBLIC) || idx > TokenKindIndex(TokenKind.OPEN))) {
            return false
        }
        return !IsBuiltinAnnotationName(ahead[0].Value())
    }

    func ParseAnnotationLambdaExpr(): LambdaExpr {
        return ParseAnnotationLambdaExpr(false)
    }

    func ParseAnnotationLambdaExpr(isTailClosure: Bool): LambdaExpr {
        let annos = ArrayList<Annotation>()
        ParseAnnotations(annos)
        // C++ ParseAtom.cpp:1427-1432 ParseAnnotationLambdaExpr.
        Next()
        let expr = if (isTailClosure) { ParseLambdaExprWithTrailingClosure() } else { ParseLambdaExpr() }
        for (anno in annos) {
            if (anno.kind == AnnotationKind.NUMERIC_OVERFLOW) {
                expr.EnableAttr(Attribute.NUMERIC_OVERFLOW)
                expr.overflowStrategy = anno.overflowStrategy
            } else if (anno.kind == AnnotationKind.ENSURE_PREPARED_TO_MOCK) {
                expr.EnableAttr(Attribute.MOCK_SUPPORTED)
            } else if (IsWasmJsAnnotationKind(anno.kind)) {
                DiagnoseWasmJsPlacement(anno, "a JavaScript import or export declaration")
            } else {
                DiagExpectedDeclaration(expr.begin, "lambda expression")
            }
        }
        SetBeginToAnnotationsBegin(expr, annos)
        return expr
    }

    func ParseMacroExprOrLambdaExpr(): Expr {
        if (SeeingAnnotationLambdaExpr()) {
            return ParseAnnotationLambdaExpr()
        }
        if (SeeingBuiltinAnnotation()) {
            DiagExpectedExpression()
            return InvalidExpr(lastView.End())
        }
        CJC_ASSERT(SeeingMacroCall())
        let expr = MacroExpandExpr()
        try (cs = ChainScope(this, expr)) {
            if (let Some(file) <- currentFile) {
                expr.curFile = file
                file.hasMacro = true
            }
            expr.begin = PeekView().Begin()
            if (!ParseMacroCallIdentifier(expr.invocation, expr)) {
                expr.EnableAttr(Attribute.IS_BROKEN)
                expr.end = lastView.End()
                return expr
            }
            expr.identifier = AstIdentifier(
                expr.invocation.macroCallDiagInfo.identifier,
                expr.invocation.macroCallDiagInfo.identifierPos,
                expr.invocation.macroCallDiagInfo.identifierPos + expr.invocation.macroCallDiagInfo.identifier.size)
            ParseMacroInvocation(ScopeKind.UNKNOWN_SCOPE, ArrayList<Modifier>(), expr.invocation)
            expr.end = if (let Some(inputDecl) <- expr.invocation.decl) { inputDecl.end } else { lastView.End() }
        }
        return expr
    }

    func ParseMacroCall(scopeKind: ScopeKind): MacroExpandParam {
        CJC_ASSERT(SeeingMacroCallDecl())
        let macroCall = MacroExpandParam()
        try (cs = ChainScope(this, macroCall)) {
            if (let Some(file) <- currentFile) {
                macroCall.curFile = file
                file.hasMacro = true
            }
            macroCall.begin = PeekView().Begin()
            if (!ParseMacroCallIdentifier(macroCall.invocation, macroCall)) {
                macroCall.EnableAttr(Attribute.IS_BROKEN)
                macroCall.end = lastView.End()
                return macroCall
            }
            macroCall.identifier = SrcIdentifier(
                macroCall.invocation.macroCallDiagInfo.identifier,
                macroCall.invocation.macroCallDiagInfo.identifier,
                macroCall.invocation.macroCallDiagInfo.identifierPos,
                macroCall.invocation.macroCallDiagInfo.identifierPos + macroCall.invocation.macroCallDiagInfo.identifier.size,
                false)
            ParseMacroInvocation(scopeKind, ArrayList<Modifier>(), macroCall.invocation)
            macroCall.end = if (let Some(inputDecl) <- macroCall.invocation.decl) { inputDecl.end } else { lastView.End() }
            let inputIsEnumConstructor = if (let Some(inputDecl) <- macroCall.invocation.decl) {
                inputDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)
            } else {
                false
            }
            if (ScopeKindEquals(scopeKind, ScopeKind.ENUM_CONSTRUCTOR) &&
                (macroCall.invocation.hasParenthesis || inputIsEnumConstructor)) {
                macroCall.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
            }
        }
        return macroCall
    }

    private func ToAstScopeKind(kind: ScopeKind): AstScopeKind {
        return match (kind) {
            case ScopeKind.TOPLEVEL => AstScopeKind.TOPLEVEL
            case ScopeKind.CLASS_BODY => AstScopeKind.CLASS_BODY
            case ScopeKind.INTERFACE_BODY => AstScopeKind.INTERFACE_BODY
            case ScopeKind.STRUCT_BODY => AstScopeKind.STRUCT_BODY
            case ScopeKind.EXTEND_BODY => AstScopeKind.EXTEND_BODY
            case ScopeKind.FUNC_BODY => AstScopeKind.FUNC_BODY
            case ScopeKind.MACRO_BODY => AstScopeKind.MACRO_BODY
            case ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_CLASS => AstScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_CLASS
            case ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_STRUCT => AstScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_STRUCT
            case ScopeKind.PROP_MEMBER_SETTER_BODY => AstScopeKind.PROP_MEMBER_SETTER_BODY
            case ScopeKind.PROP_MEMBER_GETTER_BODY => AstScopeKind.PROP_MEMBER_GETTER_BODY
            case ScopeKind.ENUM_BODY => AstScopeKind.ENUM_BODY
            case ScopeKind.ENUM_CONSTRUCTOR => AstScopeKind.ENUM_CONSTRUCTOR
            case ScopeKind.PRIMARY_CONSTRUCTOR_FUNC_PARAM => AstScopeKind.PRIMARY_CONSTRUCTOR_FUNC_PARAM
            case ScopeKind.MAIN_BODY => AstScopeKind.MAIN_BODY
            case ScopeKind.UNKNOWN_SCOPE => AstScopeKind.UNKNOWN_SCOPE
        }
    }

    func ParseMacroCall(scopeKind: ScopeKind, modifiers: ArrayList<Modifier>, annos: ArrayList<Annotation>): MacroExpandDecl {
        let decl = MacroExpandDecl()
        try (cs = ChainScope(this, decl)) {
            if (let Some(file) <- currentFile) {
                decl.curFile = file
                file.hasMacro = true
            }
            decl.begin = PeekView().Begin()
            let explicitModifiers = ArrayList<Modifier>()
            for (modifier in modifiers) {
                if (IsInheritedForeignBlockModifier(modifier)) {
                    decl.modifiers.add(modifier)
                } else {
                    explicitModifiers.add(modifier)
                }
            }
            if (!explicitModifiers.isEmpty()) {
                let firstModifier = SortModifierByPos(explicitModifiers)[0]
                DiagExpectNoModifierBefore(firstModifier, "macro call")
                decl.begin = firstModifier.begin
            }
            if (!ParseMacroCallIdentifier(decl.invocation, decl)) {
                decl.EnableAttr(Attribute.IS_BROKEN)
                decl.end = lastView.End()
                return decl
            }
            decl.identifier = SrcIdentifier(
                decl.invocation.macroCallDiagInfo.identifier,
                decl.invocation.macroCallDiagInfo.identifier,
                decl.invocation.macroCallDiagInfo.identifierPos,
                decl.invocation.macroCallDiagInfo.identifierPos + decl.invocation.macroCallDiagInfo.identifier.size,
                false)
            if (!annos.isEmpty()) {
                for (anno in annos) {
                    decl.annotations.add(anno)
                }
                SetBeginToAnnotationsBegin(decl, decl.annotations)
            }
            ParseMacroInvocation(scopeKind, modifiers, decl.invocation)
            if (!decl.invocation.hasParenthesis && decl.invocation.decl.isNone() &&
                (SeeingDeclInScope(scopeKind) || SeeingMacroCallDecl())) {
                ParseMacroCallArgsWithoutParen(scopeKind, modifiers, decl.invocation)
            }
            if (let Some(innerDecl) <- decl.invocation.decl) {
                CheckAnnotationAnno(decl.annotations, innerDecl)
            }
            decl.end = if (let Some(inputDecl) <- decl.invocation.decl) { inputDecl.end } else { lastView.End() }
            let inputIsEnumConstructor = if (let Some(inputDecl) <- decl.invocation.decl) {
                inputDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)
            } else {
                false
            }
            if (ScopeKindEquals(scopeKind, ScopeKind.ENUM_CONSTRUCTOR) &&
                (decl.invocation.hasParenthesis || inputIsEnumConstructor)) {
                decl.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
            }
        }
        return decl
    }

    func ParseMacroInvocation(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        invocation: MacroInvocation
    ): Unit {
        if (Skip(TokenKind.LSQUARE)) {
            if (IsBuiltinMacro(invocation.macroCallDiagInfo.identifier)) {
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_macro_call_illegal_with_builtin,
                    lookView,
                    invocation.macroCallDiagInfo.identifier).Emit()
            }
            invocation.hasAttr = true
            ParseMacroCallAttr(invocation)
        }

        invocation.scopeKind = Some(ToAstScopeKind(scopeKind))
        invocation.exprKind = None
        ParseMacroCallArg(scopeKind, modifiers, invocation)
        if (!curPrimaryDeclIdent.isEmpty()) {
            invocation.outerDeclIdent = curPrimaryDeclIdent
        }
        PopulateMacroOriginPositions(invocation)
        invocation.macroCallDiagInfo.macroCallEnd = lastView.End()
    }

    private func ParseMacroCallArg(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        invocation: MacroInvocation
    ): Unit {
        if (Skip(TokenKind.LPAREN)) {
            ParseMacroCallArgsWithParen(invocation)
        } else {
            ParseMacroCallArgsWithoutParen(scopeKind, modifiers, invocation)
        }
    }

    private func ParseMacroCallArgsWithoutParen(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        invocation: MacroInvocation
    ): Unit {
        ParseMacroCallDeclInput(scopeKind, modifiers, invocation)
        invocation.hasParenthesis = false
    }

    private func ParseMacroCallDeclInput(
        scopeKind: ScopeKind,
        modifiers: ArrayList<Modifier>,
        invocation: MacroInvocation
    ): Unit {
        let beginToken = Peek()
        let collectStarted = lexer.StartCollectTokens()
        let collectStartIdx = lexer.GetCollectTokenCount()
        var parsedDecl: Decl = InvalidDecl(beginToken.Begin())
        if (invocation.isFuncParam || SeeingParamInMacroCallExpr() ||
            ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_FUNC_PARAM)) {
            let scope = if (ScopeKindEquals(scopeKind, ScopeKind.PRIMARY_CONSTRUCTOR_FUNC_PARAM)) {
                ScopeKind.PRIMARY_CONSTRUCTOR_BODY_FOR_CLASS
            } else {
                scopeKind
            }
            let parsedParam = ParseParamInParamList(scope, None, None)
            parsedDecl = parsedParam[0]
        } else {
            parsedDecl = ParseDecl(scopeKind, modifiers, ArrayList<Annotation>())
        }
        if (parsedDecl.TestAttr(Attribute.IS_BROKEN)) {
            chainedAST[chainedAST.size - 1].EnableAttr(Attribute.HAS_BROKEN)
        }
        lexer.StopCollectTokens(collectStarted)
        if (IsValidMacroInputDeclKind(parsedDecl.astKind) && parsedDecl.astKind != ASTKind.MACRO_DECL) {
            ParseNodeToTokens(parsedDecl, beginToken, invocation.args, collectStartIdx)
        } else {
            ParseDiagnoseRefactor(
                DiagKindRefactor.parse_illegal_macro_expand_input_args_without_paren, parsedDecl.begin).Emit()
        }
        invocation.decl = parsedDecl
    }

    private func IsValidMacroInputDeclKind(kind: ASTKind): Bool {
        return kind == ASTKind.FUNC_DECL || kind == ASTKind.STRUCT_DECL || kind == ASTKind.CLASS_DECL ||
            kind == ASTKind.MAIN_DECL || kind == ASTKind.VAR_DECL || kind == ASTKind.ENUM_DECL ||
            kind == ASTKind.INTERFACE_DECL || kind == ASTKind.EXTEND_DECL || kind == ASTKind.PROP_DECL ||
            kind == ASTKind.PRIMARY_CTOR_DECL || kind == ASTKind.VAR_WITH_PATTERN_DECL ||
            kind == ASTKind.MACRO_EXPAND_DECL || kind == ASTKind.FUNC_PARAM || kind == ASTKind.MACRO_EXPAND_PARAM
    }

    private func ParseNodeToTokens(
        node: Node,
        beginToken: Token,
        tokens: ArrayList<Token>,
        collectStartIdx: Int64
    ): Unit {
        tokens.add(beginToken)
        let collectEndIdx = lexer.GetCollectTokenCount()
        if (collectStartIdx >= collectEndIdx || beginToken.End() == node.end) {
            return
        }
        var startIndex = collectStartIdx
        var endIndex = collectEndIdx
        var index = collectStartIdx
        while (index < collectEndIdx) {
            let token = lexer.GetCollectToken(index)
            if (token.Begin() == beginToken.Begin()) {
                startIndex = index
            }
            if (token.Begin() == node.end) {
                endIndex = index
                break
            }
            if (token.End() == node.end) {
                endIndex = index + 1
                break
            }
            index++
        }
        if (lexer.GetCollectToken(startIndex).Begin() == beginToken.Begin()) {
            startIndex++
        }
        index = startIndex
        while (index < endIndex) {
            tokens.add(lexer.GetCollectToken(index))
            index++
        }
        if (!tokens.isEmpty() && (tokens[tokens.size - 1].kind == TokenKind.NL ||
            tokens[tokens.size - 1].kind == TokenKind.END)) {
            tokens.remove(at: tokens.size - 1)
        }
    }

    func ParseMacroCallTokens(left: TokenKind, right: TokenKind, tokens: ArrayList<Token>, isAttr: Bool): Bool {
        let oldSkipNL = skipNL
        skipNL = false
        var leftDepth: Int64 = 1
        while (!Seeing(TokenKind.END)) {
            if (Seeing(right)) {
                leftDepth--
                if (leftDepth == 0) {
                    break
                }
            }
            let token = Peek()
            if (token.kind == left) {
                leftDepth++
            }
            if (Seeing(TokenKind.ILLEGAL) && token.Value() == "\\") {
                if (!ParseMacroCallEscapeTokens(left, tokens, isAttr)) {
                    skipNL = oldSkipNL
                    return false
                }
            } else {
                tokens.add(token)
            }
            Next()
        }
        skipNL = oldSkipNL
        return true
    }

    func ParseMacroCallIdentifier(invocation: MacroInvocation, node: Node): Bool {
        let atToken = PeekView()
        if (!Skip(TokenKind.AT)) {
            Skip(TokenKind.AT_EXCL)
            invocation.isCompileTimeVisible = true
        }
        invocation.macroCallDiagInfo.fullName = PeekView().Value()
        invocation.atPos = atToken.Begin()
        if (newlineSkipped) {
            ParseDiagnoseRefactor(
                DiagKindRefactor.parse_unexpected_newline_between_at_and_mc,
                atToken.Begin(),
                PeekView().Value()).Emit()
        }
        var item = ParseIdentifierFromName(invocation.macroCallDiagInfo.fullName, lookView.Begin(), lookView.End(),
            invocation.macroCallDiagInfo.fullName.size)
        invocation.macroCallDiagInfo.identifierPos = item.Begin()
        Next()
        while (Skip(TokenKind.DOT)) {
            invocation.macroCallDiagInfo.fullName += "."
            invocation.fullNameDotPos.add(lastView.Begin())
            item = ExpectIdentifierWithPos(node)
            if (item.Val() == INVALID_IDENTIFIER) {
                if (node.astKind == ASTKind.MACRO_EXPAND_EXPR) {
                    ConsumeUntilAny([TokenKind.NL, TokenKind.SEMI])
                } else {
                    ConsumeUntilDecl()
                }
                return false
            }
            invocation.macroCallDiagInfo.fullName += item.Val()
        }
        invocation.macroNamePos = lastView.Begin()
        invocation.macroCallDiagInfo.identifier = item.Val()
        return true
    }

    private func ParseMacroCallAttr(invocation: MacroInvocation): Unit {
        invocation.leftSquarePos = lookView.Begin()
        let leftSquarePos = lookView.Begin()
        if (!ParseMacroCallTokens(TokenKind.LSQUARE, TokenKind.RSQUARE, invocation.attrs, true)) {
            return
        }
        if (!Skip(TokenKind.RSQUARE)) {
            DiagExpectedRightDelimiter("[", leftSquarePos)
            invocation.attrs.clear()
            return
        }
        invocation.rightSquarePos = lookView.Begin()
    }

    private func ParseMacroCallArgsWithParen(invocation: MacroInvocation): Unit {
        invocation.leftParenPos = lastView.Begin()
        if (ParseMacroCallTokens(TokenKind.LPAREN, TokenKind.RPAREN, invocation.args, false)) {
            invocation.rightParenPos = ExpectView(TokenKind.RPAREN, "expected ')' after macro call input").Begin()
        }
        invocation.hasParenthesis = true
        SyncMacroArgTokens(invocation)
    }

    private func ParseMacroCallEscapeTokens(left: TokenKind, tokens: ArrayList<Token>, isAttr: Bool): Bool {
        let slashToken = PeekView()
        Next()
        if ((Seeing(TokenKind.LSQUARE, TokenKind.RSQUARE) && left == TokenKind.LSQUARE) ||
            (Seeing(TokenKind.LPAREN, TokenKind.RPAREN) && left == TokenKind.LPAREN)) {
            let bracketToken = PeekView()
            tokens.add(Token(bracketToken.kind, bracketToken.Value(), bracketToken.Begin(), bracketToken.End()))
            return true
        }
        if (Seeing(TokenKind.AT) && (left == TokenKind.LPAREN || left == TokenKind.LSQUARE)) {
            let atToken = PeekView()
            tokens.add(Token(slashToken.kind, slashToken.Value(), slashToken.Begin(), slashToken.End()))
            tokens.add(Token(atToken.kind, atToken.Value(), atToken.Begin(), atToken.End()))
            return true
        }
        let token = Peek()
        while (SeeingAny([TokenKind.LSQUARE, TokenKind.LPAREN, TokenKind.DOT])) {
            Next()
        }
        let diagKind = if (isAttr) {
            DiagKindRefactor.parse_illegal_macro_expand_attr_args
        } else {
            DiagKindRefactor.parse_illegal_macro_expand_input_args
        }
        ParseDiagnoseRefactor(diagKind, token).Emit()
        return false
    }

    private func SyncMacroArgTokens(invocation: MacroInvocation): Unit {
        let _ = invocation
    }

    private func PopulateMacroOriginPositions(invocation: MacroInvocation): Unit {
        for (attrToken in invocation.attrs) {
            invocation.macroCallDiagInfo.originPosMap.put(attrToken.Begin().Hash32(), attrToken.Begin())
        }
        for (argToken in invocation.args) {
            invocation.macroCallDiagInfo.originPosMap.put(argToken.Begin().Hash32(), argToken.Begin())
            if (argToken.kind == TokenKind.STRING_LITERAL || argToken.kind == TokenKind.MULTILINE_STRING) {
                ParseInterplationString2OriginPosMap(argToken, invocation)
            }
        }
    }

    private func ParseInterplationString2OriginPosMap(strToken: Token, invocation: MacroInvocation): Unit {
        if (!strToken.Value().contains("\${")) {
            return
        }
        let basicDiag = BasicDiagnosticEngine()
        basicDiag.SetSourceManager(sourceManager)
        let lexerForString = Lexer([strToken], basicDiag, sourceManager)
        let strParts = lexerForString.GetStrParts(strToken)
        for (strPart in strParts) {
            if (strPart.strKind != StringPartKind.EXPR) {
                continue
            }
            CJC_ASSERT(strPart.begin != INVALID_POSITION)
            let lexerForExpr = Lexer(strPart.begin.fileID, strPart.value, basicDiag, sourceManager, strPart.begin)
            let tokens = lexerForExpr.GetTokens()
            CJC_ASSERT(!tokens.isEmpty())
            var index: Int64 = 2
            while (index < tokens.size - 1) {
                var token = tokens[index]
                if (token.kind != TokenKind.COMMENT) {
                    var begin = token.Begin()
                    begin.isCurFile = strToken.Begin().isCurFile
                    token.SetValuePos(token.Value(), begin, token.End())
                    invocation.macroCallDiagInfo.originPosMap.put(token.Begin().Hash32(), begin)
                }
                index++
            }
        }
    }

    private func IsInheritedForeignBlockModifier(modifier: Modifier): Bool {
        for (inherited in foreignBlockModifiers) {
            if (inherited.modifier == modifier.modifier) {
                return inherited.begin == modifier.begin
            }
        }
        return false
    }

    private func ParseForeignNodes(
        modifiers: ArrayList<Modifier>,
        annos: ArrayList<Annotation>,
        nodes: ArrayList<Node>
    ): Unit {
        let declMods = ArrayList<Modifier>()
        for (modifier in modifiers) {
            declMods.add(modifier)
        }
        ParseModifiers(declMods)
        let decls = ParseForeignDecls(declMods, annos)
        for (decl in decls) {
            decl.curFile = currentFile
            decl.curMacroCall = curMacroCall
            AddMacroAttr(decl)
            nodes.add(decl)
        }
    }

    public func ParseNodes(
        scope: ScopeKind,
        currentMacroCall: Node,
        modifiers!: ArrayList<Modifier> = ArrayList<Modifier>(),
        annos!: ArrayList<Annotation> = ArrayList<Annotation>()
    ): ArrayList<Node> {
        return ParseNodesImpl(Some(scope), None, currentMacroCall, modifiers, annos)
    }

    public func ParseNodes(
        scope: ExprKind,
        currentMacroCall: Node,
        modifiers!: ArrayList<Modifier> = ArrayList<Modifier>(),
        annos!: ArrayList<Annotation> = ArrayList<Annotation>()
    ): ArrayList<Node> {
        return ParseNodesImpl(None, Some(scope), currentMacroCall, modifiers, annos)
    }

    // Mirrors ParseMacro.cpp:57-125; split only to represent C++'s std::variant<ScopeKind, ExprKind>.
    private func ParseNodesImpl(
        scopeKind: Option<ScopeKind>,
        exprKind: Option<ExprKind>,
        currentMacroCall: Node,
        modifiers: ArrayList<Modifier>,
        annos: ArrayList<Annotation>
    ): ArrayList<Node> {
        currentFile = currentMacroCall.curFile
        curMacroCall = currentMacroCall
        if (currentMacroCall.astKind == ASTKind.MACRO_EXPAND_DECL && HasModifier(modifiers, TokenKind.FOREIGN)) {
            SetForeignBlockModifiers(modifiers)
        }
        let invocationOption = currentMacroCall.GetConstInvocation()
        CJC_NULLPTR_CHECK(invocationOption)
        let invocation = invocationOption.getOrThrow()
        var isConnectedByComma = false
        var isParamMacro = false
        var namedParameter: Option<FuncParam> = None
        var memberParam: Option<FuncParam> = None
        if (let Some(parent) <- invocation.parent) {
            if (G_EXPRS_CONNECTED_BY_COMMA_LIST.contains(parent.astKind)) {
                isConnectedByComma = true
            }
            if (parent.astKind == ASTKind.FUNC_PARAM_LIST) {
                isParamMacro = true
            }
        }
        let nodes = ArrayList<Node>()
        while (!Seeing(TokenKind.END) && !DetectPrematureEnd()) {
            let hasNode = !nodes.isEmpty()
            if (hasNode && isConnectedByComma) {
                if (!Skip(TokenKind.COMMA)) {
                    DiagExpectCharacter("','")
                    break
                }
            } else if (isParamMacro) {
                isConnectedByComma = Skip(TokenKind.COMMA)
            }
            if (scopeKind.isSome() || hasNode) {
                let hasNLorSEMI = SkipNLOrSemi()
                if (hasNode && !isConnectedByComma && !hasNLorSEMI) {
                    DiagExpectSemiOrNewline()
                    break
                }
            }
            if (Seeing(TokenKind.END)) {
                break
            }
            var node: Node
            if (let Some(scope) <- scopeKind) {
                if (isParamMacro) {
                    let (param, nextNamedParameter, nextMemberParam) =
                        ParseParamInParamList(scope, namedParameter, memberParam)
                    node = param
                    namedParameter = nextNamedParameter
                    memberParam = nextMemberParam
                } else if (ScopeKindEquals(scope, ScopeKind.TOPLEVEL) && Seeing(TokenKind.FOREIGN)) {
                    ParseForeignNodes(modifiers, annos, nodes)
                    continue
                } else if (CheckIfSeeingDecl(scope)) {
                    node = if (nodes.isEmpty()) {
                        ParseDecl(scope, modifiers, annos)
                    } else {
                        ParseDecl(scope, CopiedForeignBlockModifiers(), ArrayList<Annotation>())
                    }
                } else {
                    node = ParseExpr()
                }
                if (let Some(ctor) <- (node as FuncDecl)) {
                    if (ctor.TestAttr(Attribute.CONSTRUCTOR)) {
                        CheckConstructorBody(ctor, scope, inMacro: true)
                    }
                }
            } else {
                if (let Some(parent) <- invocation.parent) {
                    if (let Some(funcArg) <- (parent as FuncArg)) {
                        if (Seeing(TokenKind.INOUT)) {
                            funcArg.withInout = true
                            Next()
                        }
                    }
                }
                node = ParseExpr(exprKind.getOrThrow())
            }
            node.curFile = currentFile
            node.curMacroCall = curMacroCall
            AddMacroAttr(node)
            nodes.add(node)
        }
        AttachCommentToNodes(nodes)
        for (node in nodes) {
            if (let Some(decl) <- (node as Decl)) { FinalizeDeclTree(decl) }
        }
        return nodes
    }
}
