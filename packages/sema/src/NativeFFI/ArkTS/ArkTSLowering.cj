// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS

import std.collection.*
import std.convert.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor, SourceManager}
import cjcj::lex.Lexer
import cjcj::lex.TokenKind as LexKind
import cjcj::modules.{CJO_MAJOR_VERSION, SemaImportManager}
import cjcj::utils.{FileUtil, Stod}
import cjcj::sema.NativeFFI.ArkTS.Utils.*
import cjcj::sema.NativeFFI.ArkTS.BeforeBodyTypeCheck.{GetArkTSLocator, InstallArkTSBody}

private class EnumMapping {
    let ctor: Decl
    let kind: ArkTSEnumValueKind
    let value: String
    let payload: Option<FuncParam>
    init(ctor: Decl, kind: ArkTSEnumValueKind, value: String, payload!: Option<FuncParam> = None) {
        this.ctor = ctor
        this.kind = kind
        this.value = value
        this.payload = payload
    }
}

private let enumTables = HashMap<Decl, ArrayList<EnumMapping>>()
private let attaching = HashSet<Decl>()
public let arktsSupportRefs = HashMap<Node, Decl>()

public func ResetState(): Unit {
    enumTables.clear()
    attaching.clear()
    arktsSupportRefs.clear()
}

private class NumberCounter {
    var valid = true
    var negative = true
    var magnitude = 1u64
    var floating = false
    var number = 0.0

    func Read(literal: LitConstExpr): Bool {
        let text = literal.stringValue
        let unsigned = if (text.startsWith("+") || text.startsWith("-")) { text[1..] } else { text }
        if (unsigned.isEmpty()) { return false }
        let lexer = Lexer(unsigned, DiagnosticEngine(), SourceManager())
        let isFloat = literal.kind == LitConstKind.FLOAT
        let token = lexer.Next()
        if (token.kind != (if (isFloat) { LexKind.FLOAT_LITERAL } else { LexKind.INTEGER_LITERAL }) ||
            lexer.Next().kind != LexKind.END) { return false }
        if (isFloat) {
            let copy = LitConstExpr(literal.kind, text)
            copy.SetTy(PrimitiveTy(TypeKind.TYPE_IDEAL_FLOAT))
            InitializeLitConstValue(copy)
            let n = copy.constNumValue.asFloat
            let normal = match (n.flowStatus) { case FlowStatus.NORMAL => true; case _ => false }
            if (!normal || !(n.value >= -Float64.Max && n.value <= Float64.Max) ||
                (n.value != 0.0 && n.value > -2.2250738585072014e-308 && n.value < 2.2250738585072014e-308)) { return false }
            number = n.value
        } else {
            let value = IntLiteral()
            value.InitIntLiteral(if (text.startsWith("+")) { unsigned } else { text }, TypeKind.TYPE_IDEAL_INT)
            if (value.IsOutOfRange()) { return false }
            negative = value.IsNegativeNum()
            magnitude = if (negative) { UInt64.Max - value.Uint64() + 1 } else { value.Uint64() }
        }
        floating = isFloat
        valid = true
        return true
    }

    func Next(): Bool {
        if (floating) { number += 1.0; return number >= -Float64.Max && number <= Float64.Max }
        if (negative) { magnitude--; negative = magnitude != 0; return true }
        if (magnitude == UInt64.Max) { return false }
        magnitude++
        return true
    }

    func Spelling(): String {
        if (floating) {
            for (i in 1..=17) {
                let spelling = number.format("." + i.toString() + "g").replace("e+", "e")
                if (Stod(spelling) == number) { return spelling }
            }
            return number.format(".17g").replace("e+", "e")
        }
        return (if (negative) { "-" } else { "" }) + magnitude.toString() +
            (if (magnitude > UInt64(Int64.Max)) { ".0" } else { "" })
    }
}

private func RawAnnotation(ctor: Decl): Option<Annotation> {
    for (a in ctor.annotations) { if (a.kind == Anno.ARKTS_RAW_VALUE) { return a } }
    return None
}

private func RawLiteral(ctor: Decl): Option<LitConstExpr> {
    if (let Some(a) <- RawAnnotation(ctor) && a.args.size == 1 && let Some(e) <- a.args[0].expr) { return e as LitConstExpr }
    return None
}

private func ValueMismatch(diag: Option<DiagnosticEngine>, at: Decl, expected: String, actual: String): Unit {
    if (let Some(d) <- diag) { DiagnoseRefactor(d, DiagKindRefactor.sema_arkts_enum_value_type_mismatch, at, expected, actual).Emit() }
}

private func BuildValue(ctor: VarDecl, counter: NumberCounter, diag: Option<DiagnosticEngine>): Option<EnumMapping> {
    if (let Some(lit) <- RawLiteral(ctor)) {
        if (lit.kind == LitConstKind.STRING) {
            counter.valid = false
            return EnumMapping(ctor, ArkTSEnumValueKind.STRING, lit.stringValue)
        }
        if (lit.kind == LitConstKind.BOOL) {
            counter.valid = false
            if (lit.stringValue == "true" || lit.stringValue == "false") { return EnumMapping(ctor, ArkTSEnumValueKind.BOOLEAN, lit.stringValue) }
            ValueMismatch(diag, ctor, "Boolean", "true or false")
            return None
        }
        if (lit.kind == LitConstKind.FLOAT || lit.kind == LitConstKind.INTEGER) {
            if (counter.Read(lit)) { return EnumMapping(ctor, ArkTSEnumValueKind.NUMBER, counter.Spelling()) }
            ValueMismatch(diag, ctor, if (lit.kind == LitConstKind.FLOAT) { "Float64" } else { "Integer" }, "out of range")
            return None
        }
    }
    if (!counter.valid) { ValueMismatch(diag, ctor, "an explicit '@RawValue'", "a value after a non-numeric member"); return None }
    if (!counter.Next()) { ValueMismatch(diag, ctor, "Integer", "out of range"); return None }
    return EnumMapping(ctor, ArkTSEnumValueKind.NUMBER, counter.Spelling())
}

private func BuildEnum(ed: EnumDecl, diag: Option<DiagnosticEngine>, foreignEnum: Bool): Option<ArrayList<EnumMapping>> {
    var problem: Option<DiagKindRefactor> = None
    if (ed.GetGeneric().isSome()) { problem = DiagKindRefactor.sema_arkts_enum_generic }
    else if (!ed.inheritedTypes.isEmpty()) { problem = DiagKindRefactor.sema_arkts_enum_super }
    else if (ed.hasEllipsis) { problem = DiagKindRefactor.sema_arkts_enum_non_exhaustive }
    else if (foreignEnum && !ed.members.isEmpty()) { problem = DiagKindRefactor.sema_arkts_enum_member }
    if (let Some(kind) <- problem) {
        if (let Some(d) <- diag) { DiagnoseRefactor(d, kind, ed, ed.identifier.Val()).Emit() }
        return None
    }
    if (!foreignEnum && let Some(d) <- diag) {
        for (ctor in ed.constructors) {
            if (!(ctor is VarDecl)) {
                DiagnoseRefactor(d, DiagKindRefactor.sema_arkts_enum_payload, ctor, ctor.identifier.Val()).Emit()
                return None
            }
        }
        for (ctor in ed.constructors) {
            if (let Some(lit) <- RawLiteral(ctor) && lit.kind == LitConstKind.BOOL) {
                ValueMismatch(diag, ctor, "number or string", "Boolean")
                return None
            }
        }
    }
    let members = ArrayList<EnumMapping>()
    let counter = NumberCounter()
    for (ctor in ed.constructors) {
        if (let Some(v) <- (ctor as VarDecl)) {
            if (let Some(m) <- BuildValue(v, counter, diag)) { members.add(m) }
            continue
        }
        if (let Some(f) <- (ctor as FuncDecl)) {
            if (RawAnnotation(f).isSome()) { continue }
            let params = ArrayList<FuncParam>()
            if (let Some(fb) <- f.funcBody) { for (list in fb.paramLists) { params.add(all: list.params) } }
            if (params.size == 1 && (params[0].typeNode.isSome() || params[0].GetTy().isSome())) {
                members.add(EnumMapping(f, ArkTSEnumValueKind.PAYLOAD, "", payload: params[0]))
                continue
            }
        }
        if (let Some(d) <- diag) { DiagnoseRefactor(d, DiagKindRefactor.sema_arkts_enum_payload_arity, ctor, ctor.identifier.Val()).Emit() }
    }
    return if (!members.isEmpty() && members.size == ed.constructors.size) { Some(members) } else { None }
}

public func PrepareVariablesAndEnums(pkg: Package, diag: DiagnosticEngine): Unit {
    if (!PassEnabled(pkg)) { return }
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (decl.outerDecl.isSome()) { continue }
            if (IsGlobalVar(decl)) {
                if (!(decl is FuncDecl) || !decl.TestAttr(Attribute.FOREIGN)) {
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_global_var_not_foreign_func, decl, decl.identifier.Val()).Emit()
                }
            } else if (decl is VarDecl && decl.HasAnno(Anno.ARKTS) && decl.TestAttr(Attribute.FOREIGN)) {
                DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_var_unsupported, decl, decl.identifier.Val()).Emit()
            }
            if (let Some(ed) <- (decl as EnumDecl) && ed.HasAnno(Anno.ARKTS) &&
                !ed.TestAnyAttr(Attribute.IS_BROKEN, Attribute.ARKTS_LOWERED)) {
                let options = HashMap<String, String>()
                let status = ArkTSDeclOptions(ed, options)
                if (status.problem != ArkTSOptionProblem.NONE) {
                    DiagnoseArkTSOptionProblem(diag, ed, options, status)
                    ed.EnableAttr(Attribute.IS_BROKEN)
                    continue
                }
                let foreignEnum = ed.TestAttr(Attribute.FOREIGN)
                if (foreignEnum) {
                    ed.EnableAttr(Attribute.ARKTS_LOWERED)
                    ed.DisableAttr(Attribute.FOREIGN)
                    ed.DisableAttr(Attribute.C)
                    ed.DisableAttr(Attribute.NO_MANGLE)
                    for (i in ed.modifiers.size - 1..-1 : -1) {
                        if (ed.modifiers[i].modifier == TokenKind.FOREIGN) { ed.modifiers.remove(at: i) }
                    }
                }
                if (let Some(table) <- BuildEnum(ed, diag, foreignEnum) && foreignEnum) { enumTables[ed] = table }
            }
        }
    }
}

public func AttachEnumMembers(desc: ArkTSTypeDesc, classify: (Option<Type>) -> ArkTSTypeDesc,
    classifyTy: (Option<Ty>) -> ArkTSTypeDesc, imports: Option<SemaImportManager>): Unit {
    if (desc.kind != ArkTSTypeKind.ENUM) {
        for (child in desc.elements) { AttachEnumMembers(child, classify, classifyTy, imports) }
        return
    }
    let decl = desc.reference ?? return;
    let ed = (decl as EnumDecl) ?? return;
    if (!attaching.add(ed)) { return }
    try {
        if (!enumTables.contains(ed) && ed.TestAttr(Attribute.IMPORTED) && let Some(mgr) <- imports) {
            let pkg = ed.curFile?.curPackage ?? None
            let (major, minor) = mgr.GetCjoManager().GetPackageCjoVersion(pkg?.fullPackageName ?? "")
            // CJO 2.2 introduced RawValue records in this compiler.
            if (major == CJO_MAJOR_VERSION && minor >= 2 && let Some(table) <- BuildEnum(ed, None, true)) { enumTables[ed] = table }
        }
        if (let Some(table) <- enumTables.get(ed)) {
            desc.enumMembers.clear()
            for (m in table) {
                var name = m.ctor.identifier.Val()
                if (!FileUtil.IsIdentifier(name)) {
                    name = "`" + name + "`"
                    if (!FileUtil.IsIdentifier(name)) { desc.enumMembers.clear(); return }
                }
                let member = ArkTSEnumMember(name, m.kind, m.value)
                if (let Some(p) <- m.payload) {
                    member.payload.add(if (p.typeNode.isSome()) { classify(p.typeNode) } else { classifyTy(p.GetTy()) })
                }
                desc.enumMembers.add(member)
            }
        }
    } finally { attaching.remove(ed) }
}

public func ArkTSClassifyValuePosition(ty: Option<Ty>, imports: SemaImportManager, resolve: (Type) -> Unit,
    allowNestedOptional!: Bool = false): ArkTSTypeDesc {
    return ArkTSClassifyValuePosition(ty, imports, allowNestedOptional, { t => ArkTSClassifyPosition(t, imports, resolve) })
}

private func ArkTSClassifyValuePosition(ty: Option<Ty>, imports: SemaImportManager, allowNestedOptional: Bool,
    classify: (Option<Type>) -> ArkTSTypeDesc): ArkTSTypeDesc {
    let desc = ArkTSClassifyType(ty, imports: imports, allowNestedOptional: allowNestedOptional)
    AttachEnumMembers(desc, classify, { t => ArkTSClassifyValuePosition(t, imports, false, classify) }, imports)
    return desc
}

public func ArkTSClassifyPosition(written: Option<Type>, imports: SemaImportManager, resolve: (Type) -> Unit,
    allowNestedOptional!: Bool = false): ArkTSTypeDesc {
    let t = written ?? return ArkTSTypeDesc()
    resolve(t)
    return ArkTSClassifyValuePosition(t.GetTy(), imports, resolve, allowNestedOptional: allowNestedOptional)
}

private func Exported(v: VarDecl): Bool {
    return v.outerDecl.isNone() && v.HasAnno(Anno.ARKTS) && v.TestAttr(Attribute.PUBLIC) &&
        !v.TestAnyAttr(Attribute.FOREIGN, Attribute.ARKTS_LOWERED, Attribute.IS_BROKEN)
}

private func CheckExported(desc: ArkTSTypeDesc, vd: VarDecl, ty: Option<Ty>, diag: DiagnosticEngine): Unit {
    if (!ArkTSTypeDescGeneratable(desc, allowNestedOptional: true)) {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_exported_var_unsupported_type, vd,
            if (ty.isSome()) { Ty.ToString(ty) } else { vd.identifier.Val() }).Emit()
        vd.EnableAttr(Attribute.IS_BROKEN)
    }
}

public func CheckArkTSExportedVariables(lower: ArkTSLoweringContext): Unit {
    let pkg = lower.ctx.curPackage ?? return;
    if (!PassEnabled(pkg)) { return }
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (let Some(v) <- (decl as VarDecl) && Exported(v) && v.typeNode.isNone() && Ty.IsTyCorrect(v.GetTy())) {
                let desc = ArkTSClassifyValuePosition(v.GetTy(), lower.imports, true, { t => lower.classify(t, false) })
                CheckExported(desc, v, v.GetTy(), lower.diag)
            }
        }
    }
}

public func LowerArkTSVariables(lower: ArkTSLoweringContext): Unit {
    let pkg = lower.ctx.curPackage ?? return;
    if (!PassEnabled(pkg)) { return }
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (let Some(v) <- (decl as VarDecl) && Exported(v) && let Some(t) <- v.typeNode) {
                CheckExported(lower.classify(t, true), v, t.GetTy(), lower.diag)
            }
            if (let Some(fd) <- (decl as FuncDecl) && let Some(fb) <- fd.funcBody && fb.body.isNone() && IsGlobalVar(fd)) {
                var hasParams = false
                for (list in fb.paramLists) { if (!list.params.isEmpty()) { hasParams = true } }
                if (hasParams) {
                    DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_global_var_has_params, fd, fd.identifier.Val()).Emit()
                    continue
                }
                let t = fb.retType ?? continue
                if (lower.imports.GetImportedDecl<Decl>(ARKTS_CONTEXT_ABI_PACKAGE, ARKTS_CONTEXT_CURRENT).isNone()) {
                    DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_bridge_pending, fd).Emit()
                    continue
                }
                let desc = lower.classify(t, false)
                if (!ArkTSTypeDescGeneratable(desc)) {
                    DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_ret_type_unsupported, t, Ty.ToString(t.GetTy()), fd.identifier.Val()).Emit()
                    continue
                }
                let loc = GetArkTSLocator(fd, pkg, lower.diag) ?? continue
                let refs = HashMap<String, Decl>()
                let code = ArkTSGlobalVariableGetterSource(desc, loc.depth, ARKTS_GENERATED_PREFIX, loc.receiver, refs)
                if (code.isEmpty() || !InstallArkTSBody(lower, fd, code, loc.literals, refs, variableGetter: true)) {
                    if (!fd.TestAttr(Attribute.IS_BROKEN)) {
                        DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_wrapper_unavailable, fd, fd.identifier.Val()).Emit()
                    }
                    fd.EnableAttr(Attribute.IS_BROKEN)
                }
            }
        }
    }
}
