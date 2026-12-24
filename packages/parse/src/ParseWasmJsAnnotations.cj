package cjcj::parse

import cjcj::ast.WasmJsAnnotationInfo
import cjcj::ast.WasmJsGlobal
import cjcj::utils.{IsCJXIDStart, IsXIDContinue}
import std.collection.*

func IsWasmJsAnnotationKind(kind: AnnotationKind): Bool {
    return kind == AnnotationKind.JS || kind == AnnotationKind.JS_EXPORT
}

private func IsWasmJsVisibility(kind: TokenKind): Bool {
    return kind == TokenKind.PUBLIC || kind == TokenKind.PROTECTED || kind == TokenKind.INTERNAL ||
        kind == TokenKind.PRIVATE
}

func OnlyWasmJsVisibilityModifiers(modifiers: ArrayList<Modifier>): Bool {
    for (modifier in modifiers) {
        if (!IsWasmJsVisibility(modifier.modifier)) { return false }
    }
    return true
}

func IsWasmJsForeignVisibilityPair(left: TokenKind, right: TokenKind): Bool {
    return (left == TokenKind.FOREIGN && IsWasmJsVisibility(right)) ||
        (right == TokenKind.FOREIGN && IsWasmJsVisibility(left))
}

private let jsExportReservedWords = [
    "arguments", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "delete", "do",
    "else", "enum", "eval", "export", "extends", "false", "finally", "for", "function", "if", "implements",
    "import", "in", "instanceof", "interface", "let", "new", "null", "package", "private", "protected",
    "public", "return", "static", "super", "switch", "this", "throw", "true", "try", "typeof", "var", "void",
    "while", "with", "yield"
]

private func IsJsIdentifier(name: String): Bool {
    var first = true
    for (rune in name.runes()) {
        let point = UInt32(rune)
        // ECMAScript uses ID_Start/ID_Continue. The lexer tables use the
        // normalization-closed XID properties, which omit these characters.
        let idExtra = point == 0x037au32 || (point >= 0x309bu32 && point <= 0x309cu32) ||
            (point >= 0xfc5eu32 && point <= 0xfc63u32) || (point >= 0xfdfau32 && point <= 0xfdfbu32) ||
            (point >= 0xfe70u32 && point <= 0xfe7eu32 && point % 2u32 == 0u32)
        let allowed = if (first) {
            IsCJXIDStart(point) || point == 0x0e33u32 || point == 0x0eb3u32 ||
                (point >= 0xff9eu32 && point <= 0xff9fu32)
        } else {
            IsXIDContinue(point) || point == 0x200cu32 || point == 0x200du32
        }
        if (point != 36u32 && !idExtra && !allowed) {
            return false
        }
        first = false
    }
    return !first
}

private func WasmJsOptionType(importing: Bool, key: String): String {
    if (key == "name") { return "a string literal" }
    if (key == "async") { return "a boolean literal" }
    if (importing) {
        return match (key) {
            case "module" => "a string literal"
            case "global" => "a string or boolean literal"
            case "property" | "getter" | "setter" => "a boolean literal"
            case _ => ""
        }
    }
    return if (key == "ignore") { "a boolean literal" } else { "" }
}

extend Parser {
    func SeeingWasmJsAnnotation(): Bool {
        if (!wasmJsInteropEnabled || !Seeing(TokenKind.AT)) { return false }
        let ahead = lexer.LookAheadViewsSkipNL(1)
        return !ahead.isEmpty() && IsWasmJsAnnotationKind(NameToAnnotationKind(ahead[0].Value()))
    }

    func ParseWasmJsAnnotation(anno: Annotation): Unit {
        let label = "@" + anno.identifier.Val()
        if (!wasmJsInteropEnabled) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_requires_target, anno, label).Emit()
            anno.isBroken = true
            return
        }

        let haveArguments = Skip(TokenKind.LSQUARE)
        if (!haveArguments && Skip(TokenKind.LPAREN)) {
            DiagnoseWasmJsSyntax(anno, label, "arguments must be enclosed in '[' and ']'")
            let _ = RecoverWasmJsArguments(TokenKind.RPAREN)
            return
        }
        if (haveArguments) {
            anno.lsquarePos = lastView.Begin()
            while (true) {
                if (SeeingAny([TokenKind.COMMA, TokenKind.RSQUARE]) || AtWasmJsArgumentBoundary()) {
                    DiagnoseWasmJsSyntax(anno, label, "expected an option or a string name")
                    RecoverWasmJsArgumentList(anno)
                    return
                }
                let arg = ParseWasmJsArgument(anno, label)
                if (anno.isBroken) {
                    RecoverWasmJsArgumentList(anno)
                    return
                }
                anno.args.add(arg)
                if (Skip(TokenKind.RSQUARE)) {
                    anno.rsquarePos = lastView.Begin()
                    break
                }
                if (!Skip(TokenKind.COMMA)) {
                    DiagnoseWasmJsSyntax(anno, label, "expected ',' or ']' after an option")
                    RecoverWasmJsArgumentList(anno)
                    return
                }
                arg.commaPos = lastView.Begin()
            }
        }
        CheckWasmJsOptions(anno, label)
    }

    private func ParseWasmJsArgument(anno: Annotation, label: String): FuncArg {
        let arg = FuncArg()
        let start = PeekView()
        arg.begin = start.Begin()
        if (SeeingNamedFuncArgs()) {
            arg.name = ParseIdentifierFromToken(start)
            Next()
            arg.colonPos = ExpectView(TokenKind.COLON, "expected ':' after annotation argument name").Begin()
            if (SeeingAny([TokenKind.COMMA, TokenKind.RSQUARE]) || AtWasmJsArgumentBoundary()) {
                DiagnoseWasmJsSyntax(anno, label, "expected a value after ':'")
                return arg
            }
        }
        arg.expr = ParseExpr(ExprKind.EXPR_IN_ANNOTATION)
        MarkEndFromLast(arg)
        return arg
    }

    private func RecoverWasmJsArgumentList(anno: Annotation): Unit {
        if (RecoverWasmJsArguments(TokenKind.RSQUARE)) { anno.rsquarePos = lastView.Begin() }
    }

    private func AtWasmJsArgumentBoundary(): Bool {
        return SeeingAny([TokenKind.END, TokenKind.SEMI, TokenKind.RCURL, TokenKind.AT, TokenKind.AT_EXCL]) ||
            SeeingDeclInScope(ScopeKind.TOPLEVEL)
    }

    private func RecoverWasmJsArguments(close: TokenKind): Bool {
        while (!Seeing(close) && !AtWasmJsArgumentBoundary()) {
            Next()
        }
        return Skip(close)
    }

    private func DiagnoseWasmJsSyntax(anno: Annotation, label: String, reason: String): Unit {
        let previousEnd = lastView.End()
        let pos = if (AtWasmJsArgumentBoundary() && !previousEnd.IsZero()) { previousEnd } else { PeekView().Begin() }
        ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_annotation_syntax, pos, arguments: [label, reason]).Emit()
        anno.isBroken = true
    }

    private func CheckWasmJsOptions(anno: Annotation, label: String): Unit {
        let importing = anno.kind == AnnotationKind.JS
        let keys = HashSet<String>()
        var info = WasmJsAnnotationInfo()
        for (arg in anno.args) {
            let expr = arg.expr.getOrThrow()
            if (expr.isBroken || expr.astKind == ASTKind.INVALID_EXPR) {
                anno.isBroken = true
                continue
            }
            let literal = expr as LitConstExpr
            var key = arg.name.Val()
            var bareFlag = false
            if (key.isEmpty()) {
                if (let Some(reference) <- (expr as RefExpr)) {
                    let name = reference.ref.identifier.Val()
                    bareFlag = if (importing) { ["global", "property", "getter", "setter"].contains(name) } else {
                        name == "ignore" || name == "Invisible"
                    }
                    if (bareFlag) {
                        key = if (importing) { name } else { "ignore" }
                        // Keep bare JS options out of ordinary name resolution (e.g. @JS[global]).
                        arg.name = reference.ref.identifier
                        arg.expr = LitConstExpr(LitConstKind.BOOL, Token(TokenKind.BOOL_LITERAL, "true", expr.begin, expr.end))
                    }
                }
                if (!bareFlag) { key = "name" }
            }

            let expected = WasmJsOptionType(importing, key)
            if (expected.isEmpty()) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_unknown_option, arg, key, label).Emit()
                anno.isBroken = true
                continue
            }
            if (keys.contains(key)) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_duplicate_option, arg, key, label).Emit()
                anno.isBroken = true
                continue
            }
            keys.add(key)
            let stringValue: Option<String> = match (literal) {
                case Some(value) where value.kind == LitConstKind.STRING && value.siExpr.isNone() => Some(value.stringValue)
                case _ => None
            }
            let boolValue: Option<Bool> = match (literal) {
                case Some(value) where value.kind == LitConstKind.BOOL => Some(value.stringValue == "true")
                case _ => if (bareFlag) { Some(true) } else { None }
            }
            let validType = match (key) {
                case "name" | "module" => stringValue.isSome()
                case "global" => stringValue.isSome() || boolValue.isSome()
                case _ => boolValue.isSome()
            }
            if (!validType) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_option_type, arg, key, label, expected).Emit()
                anno.isBroken = true
                continue
            }
            if (let Some(value) <- stringValue) {
                if (value.trimAscii().isEmpty() || value.contains("\u{0}")) {
                    ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_empty_option, arg, key, label).Emit()
                    anno.isBroken = true
                    continue
                }
            }

            let flag = boolValue ?? false
            match (key) {
                case "name" => info.name = stringValue
                case "module" => info.moduleName = stringValue
                case "global" =>
                    if (let Some(object) <- stringValue) {
                        info.globalObject = Some(WasmJsGlobal.OBJECT(object))
                    } else if (flag) {
                        info.globalObject = Some(WasmJsGlobal.ROOT)
                    }
                case "property" => info.property = flag
                case "getter" => info.getter = flag
                case "setter" => info.setter = flag
                case "async" => info.isAsync = flag
                case "ignore" => info.ignore = flag
                case _ => ()
            }
        }
        if (info.ignore && info.name.isSome()) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_option_conflict, anno, "ignore", "name", label).Emit()
            anno.isBroken = true
        }
        if (info.moduleName.isSome() && info.globalObject.isSome()) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_option_conflict, anno, "module", "global", label).Emit()
            anno.isBroken = true
        }
        if (!anno.isBroken) { anno.wasmJsInfo = Some(info) }
    }

    func CheckWasmJsAnnotations(annos: ArrayList<Annotation>, scope: ScopeKind,
        modifiers: ArrayList<Modifier>): Unit {
        for (anno in annos) {
            if (!IsWasmJsAnnotationKind(anno.kind) || anno.isBroken) { continue }
            let label = "@" + anno.identifier.Val()
            if (!wasmJsInteropEnabled) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_requires_target, anno, label).Emit()
                anno.isBroken = true
                continue
            }

            let hasForeignModifier = HasModifier(modifiers, TokenKind.FOREIGN)
            let topLevel = ScopeKindEquals(scope, ScopeKind.TOPLEVEL)
            let unknownScope = ScopeKindEquals(scope, ScopeKind.UNKNOWN_SCOPE)
            let topLevelKind = SeeingAny([TokenKind.FUNC, TokenKind.CLASS, TokenKind.INTERFACE,
                TokenKind.LET, TokenKind.VAR])
            if (anno.kind == AnnotationKind.JS) {
                if (!hasForeignModifier && IsWasmJsMemberAccess(anno, scope)) { continue }
                if ((!topLevel && !unknownScope) || !hasForeignModifier || !topLevelKind) {
                    DiagnoseWasmJsPlacement(anno, "a top-level foreign function, class, interface, let or var")
                }
                continue
            }

            let memberScope = ScopeKindEquals(scope, ScopeKind.CLASS_BODY) ||
                ScopeKindEquals(scope, ScopeKind.INTERFACE_BODY) || ScopeKindEquals(scope, ScopeKind.STRUCT_BODY)
            let variableConst = Seeing(TokenKind.CONST) ||
                (HasModifier(modifiers, TokenKind.CONST) && lastView.kind == TokenKind.CONST)
            let topLevelExport = topLevelKind || variableConst || Seeing(TokenKind.STRUCT)
            let memberExport = SeeingAny([TokenKind.FUNC, TokenKind.PROP, TokenKind.INIT, TokenKind.LET, TokenKind.VAR]) ||
                SeeingPrimaryConstructor(scope) || variableConst
            if (hasForeignModifier || !((topLevel && topLevelExport) || (memberScope && memberExport) || unknownScope)) {
                DiagnoseWasmJsPlacement(anno, "an exportable top-level declaration or a member of an exported aggregate")
            } else if (topLevel && (let Some(info) <- anno.wasmJsInfo)) {
                if (info.ignore) {
                    DiagnoseWasmJsPlacement(anno, "a member of an exported aggregate when using 'ignore'")
                } else if (let Some(name) <- info.name) {
                    if (name == "default") {
                        ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_reserved_export_name, anno, name).Emit()
                        anno.isBroken = true
                    } else if (jsExportReservedWords.contains(name) || !IsJsIdentifier(name)) {
                        ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_invalid_export_name, anno, name).Emit()
                        anno.isBroken = true
                    }
                }
            }
        }
    }

    // property, getter and setter may also map a member of a foreign class or interface.
    private func IsWasmJsMemberAccess(anno: Annotation, scope: ScopeKind): Bool {
        if (!ScopeKindEquals(scope, ScopeKind.CLASS_BODY) && !ScopeKindEquals(scope, ScopeKind.INTERFACE_BODY)) { return false }
        if (!SeeingAny([TokenKind.FUNC, TokenKind.PROP])) { return false }
        // The owner fixes the module or global object, so even a false value has no meaning on a member.
        if (anno.args.toArray().any { arg => ["module", "global", "async"].contains(arg.name.Val()) }) { return false }
        return anno.wasmJsInfo.map({ info => (info.property || info.getter || info.setter) &&
            info.globalObject.isNone() }) ?? false
    }

    func DiagnoseWasmJsPlacement(anno: Annotation, supported: String): Unit {
        if (!anno.isBroken) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_annotation_placement, anno,
                "@" + anno.identifier.Val(), supported).Emit()
            anno.isBroken = true
        }
    }

    func FinalizeWasmJsDecl(decl: Decl): Unit {
        if (!wasmJsInteropEnabled) { return }
        for (anno in decl.annotations) {
            if (!IsWasmJsAnnotationKind(anno.kind) || anno.isBroken) { continue }
            if (let Some(owner) <- decl.outerDecl) {
                if (anno.kind == AnnotationKind.JS_EXPORT && !owner.TestAttr(Attribute.JS_EXPORT)) {
                    DiagnoseWasmJsPlacement(anno, "a member of an exported aggregate")
                    continue
                }
                if (anno.kind == AnnotationKind.JS) {
                    // The owner carries JS_IMPORT; the option only selects how this member is accessed.
                    if (!owner.TestAttr(Attribute.JS_IMPORT)) {
                        DiagnoseWasmJsPlacement(anno, "a member of a @JS foreign class or interface")
                    }
                    continue
                }
            }
            if (decl.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                DiagnoseWasmJsPlacement(anno, "a variable declaration with a single declared name")
                continue
            }
            if (let Some(info) <- anno.wasmJsInfo) {
                if (anno.kind == AnnotationKind.JS) {
                    decl.EnableAttr(Attribute.JS_IMPORT)
                } else if (info.ignore) {
                    decl.EnableAttr(Attribute.JS_EXPORT_IGNORE)
                } else {
                    decl.EnableAttr(Attribute.JS_EXPORT)
                }
                if (info.isAsync) { decl.EnableAttr(Attribute.JS_ASYNC) }
            }
        }

        if (decl.TestAttr(Attribute.JS_IMPORT)) {
            if (let Some(funcDecl) <- (decl as FuncDecl)) {
                CheckWasmJsImportedFuncSignature(funcDecl)
            } else {
                CheckWasmJsImportedVar(decl)
            }
        } else if ((let Some(owner) <- decl.outerDecl) && owner.TestAttr(Attribute.JS_IMPORT)) {
            CheckWasmJsForeignMember(decl)
        }
    }

    private func CheckWasmJsImportedVar(decl: Decl): Unit {
        if (let Some(variable) <- (decl as VarDecl)) {
            if (variable.initializer.isSome() || variable.typeNode.isNone()) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_foreign_definition, variable,
                    "a type and omit the initializer").Emit()
                variable.EnableAttr(Attribute.IS_BROKEN)
            }
        }
    }

    private func CheckWasmJsImportedFuncSignature(decl: FuncDecl): Unit {
        if (decl.TestAttr(Attribute.IS_BROKEN)) { return }
        if (decl.hasVariableLenArg) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_foreign_definition, decl,
                "a fixed parameter list").Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
            return
        }
        if (let Some(body) <- decl.funcBody) {
            for (paramList in body.paramLists) {
                for (param in paramList.params) {
                    if (param.isNamedParam || param.assignment.isSome()) {
                        ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_foreign_definition, param,
                            "only positional parameters without defaults").Emit()
                        decl.EnableAttr(Attribute.IS_BROKEN)
                    }
                }
            }
        }
    }

    private func CheckWasmJsForeignMember(decl: Decl): Unit {
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            CheckWasmJsImportedFuncSignature(funcDecl)
            if ((let Some(body) <- funcDecl.funcBody) && body.body.isSome()) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_foreign_definition, funcDecl,
                    "a member signature without a Cangjie body").Emit()
                funcDecl.EnableAttr(Attribute.IS_BROKEN)
            }
        } else if (let Some(property) <- (decl as PropDecl)) {
            if (!property.getters.isEmpty() || !property.setters.isEmpty()) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_wasm_js_foreign_definition, property,
                    "a property signature without a Cangjie body").Emit()
                property.EnableAttr(Attribute.IS_BROKEN)
            }
        } else {
            CheckWasmJsImportedVar(decl)
        }
    }
}
