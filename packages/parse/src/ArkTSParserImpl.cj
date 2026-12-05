package cjcj::parse

import std.collection.*

// cangjie_compiler 0ea00df1, src/Parse/NativeFFI/ArkTS/ArkTSParserImpl.cpp:38-115.
class ArkTSParserImpl {
    let parser: ParserImpl

    init(parser: ParserImpl) { this.parser = parser }

    // Constructors and accessor declarations are checked before their outerDecl is installed.
    private func EnclosingClass(decl: Decl, scope: ScopeKind): Option<ClassLikeDecl> {
        let accessor = ScopeKindEquals(scope, ScopeKind.PROP_MEMBER_GETTER_BODY) ||
            ScopeKindEquals(scope, ScopeKind.PROP_MEMBER_SETTER_BODY)
        if (!accessor && !ScopeKindEquals(scope, ScopeKind.CLASS_BODY) &&
            !ScopeKindEquals(scope, ScopeKind.INTERFACE_BODY) && !ScopeKindEquals(scope, ScopeKind.STRUCT_BODY)) {
            return None
        }
        var throughProp = false
        var index = parser.chainedAST.size
        while (index > 0) {
            index--
            let node = parser.chainedAST[index]
            if (refEq(node, decl)) { continue }
            if (accessor && !throughProp) {
                if (node.astKind != ASTKind.PROP_DECL) { return None }
                throughProp = true
                continue
            }
            if (let Some(owner) <- (node as ClassLikeDecl)) { return owner }
            if (accessor) { return None }
        }
        return None
    }

    func CheckRestParamPlacement(decl: Decl, body: Option<FuncBody>, annos: ArrayList<Annotation>,
        scope: ScopeKind): Unit {
        if (!parser.compileOptions.experimentalMode) { return }
        if (body.isNone()) { return }
        let fb = body.getOrThrow()
        if (fb.paramLists.isEmpty()) { return }
        let params = fb.paramLists[0].params
        var carriesRest = false
        var firstNamed: Option<FuncParam> = None
        for (param in params) {
            if (param.HasAnno(AnnotationKind.ARKTS_REST_PARAM)) { carriesRest = true }
            if (param.isNamedParam && firstNamed.isNone()) { firstNamed = param }
        }
        if (!carriesRest) { return }
        let owner = EnclosingClass(decl, scope)
        let arktsOwner = if (let Some(cd) <- owner) { cd.HasAnno(AnnotationKind.ARKTS) } else { false }
        let arktsForeignOwner = if (let Some(cd) <- owner) {
            arktsOwner && cd.TestAttr(Attribute.FOREIGN)
        } else { false }
        let inTypeBody = ScopeKindEquals(scope, ScopeKind.CLASS_BODY) ||
            ScopeKindEquals(scope, ScopeKind.INTERFACE_BODY) || ScopeKindEquals(scope, ScopeKind.STRUCT_BODY)
        let arktsOuter = if (let Some(outer) <- decl.outerDecl) { outer.HasAnno(AnnotationKind.ARKTS) } else { false }
        let hasArkTS = parser.HasAnnotation(annos, AnnotationKind.ARKTS) || decl.HasAnno(AnnotationKind.ARKTS) ||
            arktsOuter || (inTypeBody && arktsOwner)
        let arktsForeign = (hasArkTS && decl.TestAttr(Attribute.FOREIGN)) ||
            (arktsForeignOwner && !ScopeKindEquals(scope, ScopeKind.STRUCT_BODY))
        var reportedMix = false
        for (i in 0..params.size) {
            let param = params[i]
            for (anno in param.annotations) {
                if (anno.kind != AnnotationKind.ARKTS_REST_PARAM) { continue }
                FFIParserImpl(parser).CheckNoArgAnnotation(anno, "@RestParam")
                if (!arktsForeign) {
                    if (hasArkTS) {
                        parser.ParseDiagnoseRefactor(DiagKindRefactor.parse_arkts_rest_param_non_foreign_not_supported,
                            anno, decl.identifier.Val()).Emit()
                    } else {
                        parser.DiagUnexpectedAnnoOn(anno, decl.identifier.Begin(), anno.identifier.Val(), decl.identifier.Val())
                    }
                } else if (let Some(named) <- firstNamed) {
                    if (!reportedMix) {
                        let builder = parser.ParseDiagnoseRefactor(DiagKindRefactor.parse_rest_param_function_has_named_params, anno)
                        builder.AddHint(MakeRange(named.begin, named.end))
                        builder.Emit()
                        reportedMix = true
                    }
                } else if (i + 1 != params.size) {
                    parser.DiagUnexpectedAnnoOn(anno, param.identifier.Begin(), anno.identifier.Val(), param.identifier.Val())
                }
            }
        }
    }

    func CheckForeignBlockAnnotations(annos: ArrayList<Annotation>): Unit {
        if (!parser.compileOptions.experimentalMode) { return }
        var i: Int64 = 0
        while (i < annos.size) {
            let anno = annos[i]
            match (anno.kind) {
                case AnnotationKind.ARKTS_WRITE_ONLY =>
                    parser.ParseDiagnoseRefactor(DiagKindRefactor.sema_arkts_write_only_placement_invalid, anno,
                        "'@WriteOnly' cannot be applied to a foreign block; annotate a 'mut prop' member instead").Emit()
                case AnnotationKind.ARKTS_REST_PARAM =>
                    parser.ParseDiagnoseRefactor(DiagKindRefactor.parse_arkts_rest_param_on_block, anno).Emit()
                case AnnotationKind.ARKTS_RAW_VALUE =>
                    parser.ParseDiagnoseRefactor(DiagKindRefactor.parse_arkts_raw_value_on_block, anno).Emit()
                case AnnotationKind.ARKTS_HAS_THIS =>
                    parser.ParseDiagnoseRefactor(DiagKindRefactor.parse_arkts_has_this_on_block, anno).Emit()
                case _ =>
                    if (anno.kind == AnnotationKind.ARKTS) { FilterBlockOptions(anno) }
                    i++
                    continue
            }
            annos.remove(at: i)
        }
    }

    private func FilterBlockOptions(anno: Annotation): Unit {
        let seen = HashSet<String>()
        var i: Int64 = 0
        while (i < anno.args.size) {
            if (AcceptBlockOption(anno, anno.args[i], seen)) {
                i++
            } else {
                anno.args.remove(at: i)
            }
        }
    }

    private func AcceptBlockOption(anno: Annotation, arg: FuncArg, seen: HashSet<String>): Bool {
        let name = arg.name.Val()
        let literal: Option<LitConstExpr> = if (let Some(expr) <- arg.expr) { expr as LitConstExpr } else { None }
        if (name == "globalVar") {
            if (literal.isNone() || literal.getOrThrow().kind != LitConstKind.BOOL) {
                let at: Node = if (let Some(expr) <- arg.expr) { expr } else { anno }
                parser.ParseDiagnoseRefactor(DiagKindRefactor.sema_arkts_global_var_value_invalid, at).Emit()
                return false
            }
        } else if ((name != "module" && name != "namespace" && name != "foreignName") ||
            literal.isNone() || literal.getOrThrow().kind != LitConstKind.STRING) {
            parser.ParseDiagnoseRefactor(DiagKindRefactor.sema_arkts_option_invalid, anno).Emit()
            return false
        }
        if (!seen.add(name)) {
            parser.ParseDiagnoseRefactor(DiagKindRefactor.sema_arkts_option_duplicated, anno, name).Emit()
            return false
        }
        if (name == "globalVar") { return true }
        let value = literal.getOrThrow().stringValue
        if (value.trimAscii().isEmpty()) {
            parser.ParseDiagnoseRefactor(DiagKindRefactor.sema_arkts_option_empty, anno, name).Emit()
            return false
        }
        if (name == "namespace" && (value.startsWith(".") || value.endsWith(".") || value.contains(".."))) {
            parser.ParseDiagnoseRefactor(DiagKindRefactor.sema_arkts_namespace_invalid, literal.getOrThrow(), value).Emit()
            return false
        }
        return true
    }
}
