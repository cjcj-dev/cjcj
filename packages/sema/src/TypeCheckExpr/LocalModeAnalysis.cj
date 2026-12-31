package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.{BindPatternMode, ResultBranches, JoinResultModes, DiagMismatchedTypesWithFoundTy, OwnsThis, GenerateTypeMapping, TypeManager}

// Resolve modes after overload and lambda selection, before AST rewrites lose lexical owners.
class LocalModeAnalysis {
    private let diag: BasicDiagnosticEngine
    private let scopes = ArrayList<FuncBody>()
    private let owners = HashMap<Decl, FuncBody>()
    private let declaredIn = HashMap<Decl, Node>()
    private let patternOrigins = HashMap<Decl, UInt8>()
    private let parents = ArrayList<Node>()

    private let typeManager: TypeManager

    init(diag: BasicDiagnosticEngine, typeManager: TypeManager) { this.diag = diag; this.typeManager = typeManager }

    func Resolve(pkg: Package): Unit {
        let copyReturns = ArrayList<() -> Unit>()
        Walker(pkg, localVisits: true, visitPre: { node: Node =>
            parents.add(node)
            if ((let Some(fd) <- (node as FuncDecl)) && !scopes.isEmpty()) {
                owners[fd] = scopes[scopes.size - 1]
                if (let Some(region) <- ExclaveOwner()) { declaredIn[fd] = region }
                if (let Some(modal) <- fd.modal) {
                    fd.resolvedMode = modal.local
                    if (let Some(body) <- fd.funcBody) { body.resolvedMode = modal.local }
                }
            }
            if (let Some(body) <- (node as FuncBody)) {
                scopes.add(body)
                BindSlots(body)
            }
            if (let Some(call) <- (node as CallExpr)) { ExpectNestedEnumMode(call) }
            if ((let Some(decl) <- (node as VarDecl)) && !scopes.isEmpty()) {
                owners[decl] = scopes[scopes.size - 1]
                if (let Some(region) <- ExclaveOwner()) { declaredIn[decl] = region }
            }
            VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            ResolveValue(node)
            if (let Some(body) <- (node as FuncBody)) {
                if ((let Some(block) <- body.body) && (let Some(ft) <- Signature(body))) {
                    if ((let Some(last) <- block.GetLastExprOrDecl()) && (let Some(expr) <- (last as Expr)) &&
                        !(expr is ReturnExpr || expr is ExclaveExpr) && !ft.retTy.IsUnit()) {
                        CheckReturn(expr, ft)
                        if (NeedsCopyReturnExclave(expr, body, ft)) {
                            copyReturns.add({ =>
                                let captured = CaptureCopyReturn(expr, ft)
                                block.body.remove(at: block.body.size - 1)
                                block.body.add(all: captured.body)
                                block.SetTy(TypeManager.GetNothingTy())
                            })
                        }
                    }
                }
                scopes.remove(at: scopes.size - 1)
            } else if ((let Some(ret) <- (node as ReturnExpr)) && (let Some(value) <- ret.expr) && !scopes.isEmpty()) {
                let body = scopes[scopes.size - 1]
                if (let Some(ft) <- Signature(body)) {
                    CheckReturn(value, ft)
                    if (ret.desugarExpr.isNone() && NeedsCopyReturnExclave(value, body, ft)) {
                        copyReturns.add({ =>
                            ret.expr = None
                            ret.desugarExpr = CaptureCopyReturn(value, ft)
                        })
                    }
                }
            }
            parents.remove(at: parents.size - 1)
            VisitAction.WALK_CHILDREN
        }).Walk()
        if (diag.GetErrorCount() == 0u64) {
            for (rewrite in copyReturns) { rewrite() }
        }
    }

    private func IsEnumCtorCall(call: CallExpr): Bool {
        let decl: Option<Decl> = if (let Some(fd) <- call.resolvedFunction) { fd } else {
            call.baseFunc.flatMap({ b => b.GetTarget() })
        }
        return decl.map({ d => d.TestAttr(Attribute.ENUM_CONSTRUCTOR) }) ?? false
    }

    // An enum value built for a `@local!` slot is built there as a whole: the constructor
    // calls nested in its arguments allocate in the same region.
    private func ExpectNestedEnumMode(call: CallExpr): Unit {
        let mode = call.modal.map({ m => m.local }) ?? (call.expectedLocalMode ?? ASTMode.NOT)
        if (mode != ASTMode.FULL || !IsEnumCtorCall(call)) { return }
        for (arg in call.args) {
            var value = arg.expr ?? continue
            while (let Some(paren) <- (value as ParenExpr)) { value = paren.expr ?? break }
            if ((let Some(inner) <- (value as CallExpr)) && inner.modal.isNone() &&
                inner.expectedLocalMode.isNone() && IsEnumCtorCall(inner)) {
                inner.expectedLocalMode = Some(ASTMode.FULL)
            }
        }
    }

    private func NeedsCopyReturnExclave(value: Expr, body: FuncBody, ft: FuncTy): Bool {
        if (ft.retMode == ASTMode.NOT || !Ty.IsTyCorrect(ft.retTy) || ExclaveOwner().isSome() ||
            (body.funcDecl.map({ f => f.TestAttr(Attribute.CONSTRUCTOR) }) ?? false)) { return false }
        let ty = value.GetTy() ?? return false
        return Ty.IsTyCorrect(ty) && !ty.IsNothing() && !refEq(ty, ft.retTy) && CopyType(ty)
    }

    // Only the copy crosses the boundary. Implicit Some boxing uses the exclave body's
    // expected type later, and CHIR converts interface results when storing the return value.
    private func CaptureCopyReturn(value: Expr, ft: FuncTy): Block {
        let temporary = CreateTmpVarDecl()
        CopyBasicInfo(value, temporary)
        temporary.SetTy(value.GetTy().getOrThrow())
        temporary.initializer = value
        let reference = CreateRefExpr(temporary, value)
        CopyNodeScopeInfo(reference, value)

        let exclaveBody = Block()
        CopyBasicInfo(value, exclaveBody)
        exclaveBody.SetTy(ft.retTy)
        exclaveBody.resolvedMode = ft.retMode
        exclaveBody.body.add(reference)
        let exclave = ExclaveExpr()
        CopyBasicInfo(value, exclave)
        exclave.EnableAttr(Attribute.COMPILER_ADD)
        exclave.SetTy(TypeManager.GetNothingTy())
        exclave.body = exclaveBody

        let captured = Block()
        CopyBasicInfo(value, captured)
        captured.SetTy(TypeManager.GetNothingTy())
        captured.body.add(temporary)
        captured.body.add(exclave)
        let generated: Array<Node> = [captured, temporary, exclave, exclaveBody, reference]
        for (node in generated) { node.curFile = value.curFile }
        return captured
    }

    private func Signature(node: Node): Option<FuncTy> {
        let ty = node.GetTy() ?? return None
        return ty as FuncTy
    }

    private func CopyType(ty: Ty): Bool { return typeManager.IsModalCopyType(ty) }

    private func CopyNode(node: Node): Bool { return node.GetTy().map({ ty => CopyType(ty) }) ?? false }

    private func CheckSlot(node: Node, ty: Ty, mode: ASTMode): Unit {
        if (mode != ASTMode.NOT && (!Ty.IsTyCorrect(ty) || ty.HasQuestTy() || ty.HasIdealTy())) {
            DiagMismatchedTypesWithFoundTy(diag, node, "a resolved local-mode slot", ty.String())
        }
        if (let Some(ft) <- (ty as FuncTy)) {
            for (i in 0..ft.paramTys.size) { CheckSlot(node, ft.paramTys[i], ft.ParamMode(i)) }
            CheckSlot(node, ft.retTy, ft.retMode)
        }
    }

    // The owner stops at a function boundary: a nested lambda starts its own region.
    private func ExclaveOwner(): Option<Node> {
        var i = parents.size
        while (i > 0) {
            i--
            if (parents[i] is ExclaveExpr) { return parents[i] }
            if (let Some(body) <- (parents[i] as FuncBody)) {
                if ((let Some(fd) <- body.funcDecl) && HasLocalModifier(fd, TokenKind.EXCLAVE)) { return fd }
                return None
            }
        }
        return None
    }

    private func AllowsExclave(body: FuncBody, ft: FuncTy): Bool {
        if (let Some(fd) <- body.funcDecl) {
            if (fd.IsFinalizer() || fd.TestAttr(Attribute.MAIN_ENTRY) ||
                (fd.TestAttr(Attribute.STATIC) && fd.TestAttr(Attribute.CONSTRUCTOR))) { return false }
            let mode = GetReceiverMode(fd)
            if (fd.TestAttr(Attribute.CONSTRUCTOR) && mode != ASTMode.NOT) { return true }
            if (mode == ASTMode.FULL && (let Some(owner) <- fd.outerDecl) && !CopyNode(owner)) { return true }
        }
        if (ft.retMode != ASTMode.NOT && !CopyType(ft.retTy)) { return true }
        for (i in 0..ft.paramTys.size) {
            if (ft.ParamMode(i) == ASTMode.FULL && !CopyType(ft.paramTys[i])) { return true }
        }
        return false
    }

    private func CheckExclave(ex: ExclaveExpr): Unit {
        var valid = false
        if (!scopes.isEmpty()) {
            let body = scopes[scopes.size - 1]
            if ((let Some(ft) <- Signature(body)) && AllowsExclave(body, ft)) {
                var j = parents.size - 1
                while (j > 0) {
                    j--
                    if (parents[j] is ExclaveExpr || parents[j] is SpawnExpr) { break }
                    if (let Some(te) <- (parents[j] as TryExpr)) {
                        let child = parents[j + 1]
                        if (!(te.finallyBlock.map({ fb => refEq(fb, child) }) ?? false)) { break }
                    }
                    if (let Some(b) <- body.body) { if (refEq(parents[j], b)) { valid = true } }
                    if (refEq(parents[j], body)) { break }
                }
                if ((let Some(fd) <- body.funcDecl) && HasLocalModifier(fd, TokenKind.EXCLAVE)) { valid = false }
            }
            if ((let Some(block) <- ex.body) && (let Some(ft) <- Signature(body)) && !ft.retTy.IsUnit()) {
                if ((let Some(last) <- block.GetLastExprOrDecl()) && (let Some(value) <- (last as Expr))) {
                    if (!(value is ReturnExpr) && !(value.GetTy().map({ t => t.IsNothing() }) ?? false)) {
                        CheckReturn(value, ft)
                    }
                }
            }
        }
        if (!valid) { DiagMismatchedTypesWithFoundTy(diag, ex, "a local function body permitting exclave", "exclave") }
    }

    private func CheckJump(jump: JumpExpr): Unit {
        let loop = jump.refLoop ?? return;
        var j = parents.size - 1
        while (j > 0) {
            j--
            if (refEq(parents[j], loop)) { return }
            if (parents[j] is ExclaveExpr) {
                DiagMismatchedTypesWithFoundTy(diag, jump, "a loop inside the same exclave",
                    if (jump.isBreak) { "break" } else { "continue" })
                return
            }
            if (parents[j] is FuncBody) { return }
        }
    }

    private func BindSlots(body: FuncBody): Unit {
        let ft = Signature(body) ?? return;
        if (ft.isC || (body.funcDecl.map({ fd => fd.TestAttr(Attribute.C) }) ?? false)) {
            let cParams: ArrayList<FuncParam> = if (body.paramLists.isEmpty()) { ArrayList<FuncParam>() }
                else { body.paramLists[0].params }
            for (i in 0..ft.paramTys.size) {
                if (ft.ParamMode(i) != ASTMode.NOT) {
                    let site: Node = if (i < cParams.size) { cParams[i] } else { body }
                    DiagMismatchedTypesWithFoundTy(diag, site, "@C function parameter with ~local mode",
                        ft.paramTys[i].String() + ft.ParamMode(i).Suffix())
                }
            }
            if (ft.retMode != ASTMode.NOT) {
                let site: Node = body.retType ?? body
                DiagMismatchedTypesWithFoundTy(diag, site, "@C function return with ~local mode",
                    ft.retTy.String() + ft.retMode.Suffix())
            }
        }
        if (body.paramLists.isEmpty()) { return }
        if (let Some(fd) <- body.funcDecl) {
            if (fd.TestAttr(Attribute.HAS_INITIAL) && fd.ownerFunc.isSome() &&
                ft.retMode != ASTMode.NOT && !CopyType(ft.retTy) &&
                !HasLocalModifier(fd, TokenKind.EXCLAVE)) {
                fd.modifiers.add(Modifier(TokenKind.EXCLAVE, fd.begin))
            }
            let whole = HasLocalModifier(fd, TokenKind.EXCLAVE)
            if (whole && (!AllowsExclave(body, ft) || fd.TestAttr(Attribute.ABSTRACT))) {
                DiagMismatchedTypesWithFoundTy(diag, fd, "a concrete local function signature", "exclave")
            }
            if (!whole && fd.TestAttr(Attribute.CONSTRUCTOR) && GetReceiverMode(fd) != ASTMode.NOT &&
                (let Some(block) <- body.body) && !IsExclaveOnlyBody(block)) {
                DiagMismatchedTypesWithFoundTy(diag, fd, "constructor body enclosed in exclave", fd.identifier.Val())
            }
        }
        if (let Some(receiver) <- body.paramLists[0].receiverModal) {
            if ((body.funcDecl.map({ fd => IsInstanceMember(fd) && !fd.TestAttr(Attribute.STATIC) }) ?? false) == false) {
                DiagMismatchedTypesWithFoundTy(diag, body, "an instance receiver", receiver.local.Suffix())
            }
        }
        let params = body.paramLists[0].params
        if (params.size != ft.paramTys.size) { return }
        for (i in 0..params.size) {
            // An unannotated lambda parameter takes its final contextual slot. Without a
            // contextual bound SynLamExpr constructs a NOT slot; generic modal slots stay closed.
            params[i].resolvedMode = ft.ParamMode(i)
            CheckSlot(params[i], ft.paramTys[i], ft.ParamMode(i))
        }
        CheckSlot(body, ft.retTy, ft.retMode)
        if (let Some(ret) <- body.retType) { ret.resolvedMode = ft.retMode }
    }

    // The written body is one `exclave { ... }`; nodes the compiler adds (the implicit `super()`
    // of a class constructor) are not part of it.
    private func IsExclaveOnlyBody(block: Block): Bool {
        var exclaves = 0
        for (node in block.body) {
            if (node.TestAttr(Attribute.COMPILER_ADD)) { continue }
            if (!(node is ExclaveExpr)) { return false }
            exclaves++
        }
        return exclaves == 1
    }

    private func Check(value: Node, expected: ASTMode): Unit {
        let mode = value.resolvedMode
        if (mode.IsSubMode(expected)) { return }
        let ty = value.GetTy() ?? return;
        if (CopyType(ty) || IsNullaryEnumValue(value)) { return }
        DiagMismatchedTypesWithFoundTy(diag, value, ty.String() + expected.Suffix(), ty.String() + mode.Suffix())
    }

    // A nullary enum constructor such as `Option<T>.None` holds no reference, so it fits every slot.
    private func IsNullaryEnumValue(value: Node): Bool {
        if (!(value is RefExpr || value is MemberAccess)) { return false }
        let expr = (value as Expr) ?? return false;
        let target = expr.GetTarget() ?? return false;
        return target.TestAttr(Attribute.ENUM_CONSTRUCTOR) && !(target is FuncDecl)
    }

    // Operands which the result of an operator may be: both sides of `a ?? b`.
    // `a as T` constructs a fresh `Option<T>` in the active region, so it is not an alias.
    private func AliasOperands(value: Expr): ArrayList<Expr> {
        let out = ArrayList<Expr>()
        if ((let Some(binary) <- (value as BinaryExpr)) && binary.op == TokenKind.COALESCING) {
            if (let Some(left) <- binary.leftExpr) { out.add(left) }
            if (let Some(right) <- binary.rightExpr) { out.add(right) }
        }
        return out
    }

    // An operator which only tests its operand, or whose own mode accounts for it.
    private func KeepsOperandMode(parent: Node, child: Node): Bool {
        if (parent is IsExpr) { return true }
        if ((let Some(cast) <- (parent as AsExpr)) && (cast.leftExpr.map({ e => refEq(e, child) }) ?? false)) { return true }
        let expr = (parent as Expr) ?? return false
        for (operand in AliasOperands(expr)) { if (refEq(operand, child)) { return true } }
        return (expr is UnaryExpr || expr is BinaryExpr || expr is AsExpr || expr is OptionalChainExpr) &&
            (expr.desugarExpr.map({ e => refEq(e, child) }) ?? false)
    }

    private func HasExternalBranch(branches: ArrayList<Expr>): Bool {
        for (branch in branches) {
            if (branch.GetTy().map({ t => t.IsNothing() }) ?? false) { continue }
            if (branch.resolvedMode == ASTMode.FULL && !CopyNode(branch) && External(branch)) {
                return true
            }
        }
        return false
    }

    // `synchronized(m) { ... }` and the try expression it lowers to have a single result, so they
    // keep the mode of the body, as CallSiteMode does. There is no other arm to merge with.
    private func IsSynchronized(value: Node): Bool {
        return value is SynchronizedExpr || ((value as TryExpr).map({ t => t.isDesugaredFromSyncBlock }) ?? false)
    }

    private func MergeBranchModes(value: Expr): Unit {
        let branches = ResultBranches(value)
        if (HasExternalBranch(branches)) {
            value.resolvedMode = ASTMode.HALF
        } else {
            value.resolvedMode = JoinResultModes(typeManager, branches, { e => Some(e.resolvedMode) })
        }
    }

    private func IsBranchChild(parent: Node, child: Node): Bool {
        if (let Some(c) <- (parent as MatchCase)) { return c.exprOrDecls.map({ b => refEq(b, child) }) ?? false }
        if (let Some(c) <- (parent as MatchCaseOther)) { return c.exprOrDecls.map({ b => refEq(b, child) }) ?? false }
        if (let Some(e) <- (parent as Expr)) {
            for (result in ResultBranches(e)) { if (refEq(result, child)) { return true } }
        }
        return false
    }

    // Keep both possibilities across control flow. A projection on a conditional
    // receiver can read either region; one external arm cannot justify an escape.
    private func RegionOrigins(value: Expr): UInt8 {
        if (value.GetTy().map({ t => t.IsNothing() }) ?? false) { return 0u8 }
        // A nullary enum value (e.g. `None`) holds no reference, so it lives in no region.
        if (IsNullaryEnumValue(value)) { return 0u8 }
        if (ExclaveOwner().isSome()) { return 1u8 }
        let operands = AliasOperands(value)
        let branches = if (operands.isEmpty()) { ResultBranches(value) } else { operands }
        if (!branches.isEmpty()) {
            var bits = 0u8
            for (branch in branches) { bits = bits | RegionOrigins(branch) }
            return bits
        }
        // Calls return into the caller's current region. Property accesses become
        // getter calls, including those which still carry a PropDecl as target.
        if (value is CallExpr || (value.GetTarget().map({ d => d is PropDecl ||
            d.TestAttr(Attribute.ENUM_CONSTRUCTOR) }) ?? false)) { return 1u8 }
        if (let Some(lowered) <- value.desugarExpr) { return RegionOrigins(lowered) }
        if (let Some(index) <- (value as SubscriptExpr)) {
            return index.baseExpr.map({ b => RegionOrigins(b) }) ?? 1u8
        }
        if (let Some(ma) <- (value as MemberAccess)) {
            if (ma.GetTarget().map({ d => IsGlobalOrStaticVar(d) }) ?? false) { return 2u8 }
            return ma.baseExpr.map({ b => RegionOrigins(b) }) ?? 1u8
        }
        if (let Some(ref) <- (value as RefExpr)) {
            if (ref.isThis || ref.isSuper) { return 2u8 }
            if (let Some(target) <- ref.GetTarget()) {
                if (let Some(bits) <- patternOrigins.get(target)) { return bits }
                if (let Some(param) <- (target as FuncParam)) {
                    if (!scopes.isEmpty() && (let Some(owner) <- owners.get(param)) &&
                        refEq(owner, scopes[scopes.size - 1])) { return 2u8 }
                } else if (target is VarDecl && (IsGlobalOrStaticVar(target) || target.IsMemberDecl())) {
                    return 2u8
                }
            }
        }
        return 1u8
    }

    private func BindProjection(pattern: Pattern, value: Expr): Unit {
        let externalFull = value.resolvedMode == ASTMode.FULL && !CopyNode(value) && External(value)
        let mode = if (externalFull) { ASTMode.HALF } else { value.resolvedMode }
        BindPatternMode(pattern, mode)
        let origin = if (externalFull) { 1u8 } else { RegionOrigins(value) }
        Walker(pattern, visitPre: { n: Node =>
            if (let Some(varPat) <- (n as VarPattern)) {
                if (let Some(v) <- varPat.varDecl) { patternOrigins[v] = origin }
            }
            if (n is Pattern) { VisitAction.WALK_CHILDREN } else { VisitAction.SKIP_CHILDREN }
        }).Walk()
    }

    private func External(value: Expr): Bool { return (RegionOrigins(value) & 2u8) != 0u8 }

    private func UnwrapReturnedExpr(original: Expr): Expr {
        var value = original
        while (true) {
            if ((let Some(paren) <- (value as ParenExpr)) && (let Some(inner) <- paren.expr)) {
                value = inner
            } else if (let Some(lowered) <- value.desugarExpr) {
                value = lowered
            } else {
                return value
            }
        }
        return value
    }

    private func CheckReturn(original: Expr, ft: FuncTy): Unit {
        let value = UnwrapReturnedExpr(original)
        let parts = ResultBranches(value)
        if ((value is IfExpr || value is MatchExpr || value is TryExpr) && !IsSynchronized(value) &&
            HasExternalBranch(parts) &&
            !value.resolvedMode.IsSubMode(ft.retMode) &&
            !(value.GetTy().map({ t => t.IsNothing() || CopyType(t) }) ?? false)) {
            Check(value, ft.retMode)
            return
        }
        if (!parts.isEmpty()) {
            for (part in parts) {
                if (!(part.GetTy().map({ t => t.IsNothing() }) ?? false)) { CheckReturn(part, ft) }
            }
            return
        }
        Check(value, ft.retMode)
        let ty = value.GetTy() ?? return;
        if (ft.retMode != ASTMode.NOT && value.resolvedMode != ASTMode.NOT && Ty.IsTyCorrect(ty) &&
            !CopyType(ty) && ExclaveOwner().isNone() && ((RegionOrigins(value) & 1u8) != 0u8 ||
            !typeManager.IsSubtype(ty, ft.retTy, allowOptionBox: false) || (ft.retTy.IsInterface() && !ty.IsClassLike()))) {
            DiagMismatchedTypesWithFoundTy(diag, value, "an external local return value", "an internal local value")
        }
    }

    // `this`, or a stored field reached from it. Such a value lives at least as long as the receiver.
    private func ReadsOwnReceiver(value: Expr): Bool {
        if (let Some(paren) <- (value as ParenExpr)) { return paren.expr.map({ e => ReadsOwnReceiver(e) }) ?? false }
        if (IsOwnReceiver(value)) { return true }
        if (!(value.GetTarget().map({ target => target is VarDecl && target.IsMemberDecl() &&
            !(target is PropDecl) && !target.TestAttr(Attribute.STATIC) }) ?? false)) { return false }
        if (let Some(ma) <- (value as MemberAccess)) {
            return ma.baseExpr.map({ base => ReadsOwnReceiver(base) }) ?? false
        }
        return value is RefExpr
    }

    private func IsOwnReceiver(value: Expr): Bool {
        if (let Some(paren) <- (value as ParenExpr)) { return paren.expr.map({ e => IsOwnReceiver(e) }) ?? false }
        return (value as RefExpr).map({ r => r.isThis || r.isSuper }) ?? false
    }

    private func CheckStore(left: Expr, right: Expr): Unit {
        if (let Some(paren) <- (left as ParenExpr)) {
            if (let Some(inner) <- paren.expr) { CheckStore(inner, right) }
            return
        }
        if (CopyNode(left)) { return }
        Check(right, left.resolvedMode)
        if (left.resolvedMode == ASTMode.NOT) { return }
        if (left.resolvedMode == ASTMode.HALF && (let Some(index) <- (left as SubscriptExpr)) &&
            index.IsVArrayAccess()) {
            DiagMismatchedTypesWithFoundTy(diag, right, "a VArray element in a known region", "local? destination")
            return
        }
        if (left.resolvedMode == ASTMode.HALF && (left.GetTarget().map({ target => target.IsMemberDecl() }) ?? false)) {
            let fd: Option<FuncDecl> = if (scopes.isEmpty()) { None } else { scopes[scopes.size - 1].funcDecl }
            let allowed = fd.map({ f => f.IsFinalizer() || (f.TestAttr(Attribute.CONSTRUCTOR) &&
                GetReceiverMode(f) == ASTMode.HALF) }) ?? false
            let own = if (let Some(ma) <- (left as MemberAccess)) {
                ma.baseExpr.map({ base => IsOwnReceiver(base) }) ?? false
            } else { left is RefExpr }
            if (!allowed || !own) {
                DiagMismatchedTypesWithFoundTy(diag, right, "a field in the destination region", "local? field")
            } else if ((fd.map({ f => f.IsFinalizer() }) ?? false) && !ReadsOwnReceiver(right)) {
                // `~init(this @local?)` also runs for heap objects, so the field cannot keep a local value.
                // A `@local?` constructor is different: its object is `@local?` at the creation site, and
                // ResolveCall checks `this(...)`/`super(...)` calls from a heap constructor.
                Check(right, ASTMode.NOT)
            }
        }
        if (left.resolvedMode == ASTMode.FULL) {
            let dst = if (left.GetTarget().map({ d => d is PropDecl && IsInstanceMember(d) }) ?? false) {
                if (let Some(ma) <- (left as MemberAccess)) {
                    ma.baseExpr.map({ b => RegionOrigins(b) }) ?? 1u8
                } else if (ExclaveOwner().isSome()) {
                    1u8
                } else {
                    2u8
                }
            } else {
                RegionOrigins(left)
            }
            let src = RegionOrigins(right)
            if (src != 0u8 && dst != 0u8 && (src != dst || src == 3u8)) {
                DiagMismatchedTypesWithFoundTy(diag, right, "the region of the destination", "a possible different region")
            }
            if ((dst & 2u8) != 0u8 && (let Some(lt) <- left.GetTy()) && lt.IsInterface() &&
                (let Some(rt) <- right.GetTy()) && Ty.IsTyCorrect(rt) && !rt.IsNothing() &&
                !(rt.IsClassLike() || ((rt as GenericsTy).map({ g => g.upperBounds.any({ u => u.IsClass() }) }) ?? false))) {
                DiagMismatchedTypesWithFoundTy(diag, right, "a class or interface value", rt.String())
            }
        }
        if ((let Some(target) <- left.GetTarget()) && (let Some(owner) <- owners.get(target)) &&
            !scopes.isEmpty() && !refEq(owner, scopes[scopes.size - 1])) {
            // TypeCheckModal.cpp:1166-1174: a captured non-copy HALF variable only accepts NOT.
            Check(right, ASTMode.NOT)
        }
    }

    private func IsCallTarget(expr: Expr): Bool {
        if (parents.size < 2) { return false }
        let call = (parents[parents.size - 2] as CallExpr) ?? return false;
        return call.baseFunc.map({ base => refEq(base, expr) }) ?? false
    }

    // The instance member whose `this` is in scope, and whether a nested function or lambda captures it.
    private func EnclosingMethod(): Option<(FuncDecl, Bool)> {
        for (i in 0..scopes.size) {
            if ((let Some(fd) <- scopes[scopes.size - 1 - i].funcDecl) && OwnsThis(fd)) { return (fd, i > 0) }
        }
        return None
    }

    // `this` is captured like any other local value: `@local!` never, `@local?` only by a
    // `@local?` closure or `@local? func`. Returns false when the current scope may not capture it.
    private func CaptureReceiver(method: FuncDecl): Bool {
        let mode = GetReceiverMode(method)
        if (mode == ASTMode.NOT || (method.outerDecl.map({ d => CopyNode(d) }) ?? false)) { return true }
        for (i in 0..scopes.size) {
            let body = scopes[scopes.size - 1 - i]
            if (body.funcDecl.map({ f => refEq(f, method) }) ?? false) { break }
            if (mode == ASTMode.FULL) { return false }
            if (body.funcDecl.isSome()) {
                if (body.resolvedMode != ASTMode.HALF) { return false }
            } else {
                body.resolvedMode = ASTMode.HALF
            }
        }
        return true
    }

    private func CheckImplicitCapture(ref: RefExpr): Unit {
        if ((let Some((method, captured)) <- EnclosingMethod()) && captured && !CaptureReceiver(method)) {
            DiagMismatchedTypesWithFoundTy(diag, ref, "a non-local receiver", "captured this" + GetReceiverMode(method).Suffix())
        }
    }

    private func ResolveRef(ref: RefExpr): Unit {
        if ((ref.isThis || ref.isSuper) && !scopes.isEmpty()) {
            if (let Some((fd, captured)) <- EnclosingMethod()) {
                ref.resolvedMode = GetReceiverMode(fd)
                if (captured && !CaptureReceiver(fd)) { Check(ref, ASTMode.NOT) }
                return
            }
        }
        let decl = ref.GetTarget() ?? return;
        if (decl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            ref.resolvedMode = ref.expectedLocalMode ?? ASTMode.NOT
            return
        }
        ref.resolvedMode = decl.resolvedMode
        if (decl is FuncDecl && IsInstanceMember(decl) && !IsCallTarget(ref)) {
            if ((let Some((owner, _)) <- EnclosingMethod()) && GetReceiverMode(owner) != ASTMode.NOT) {
                DiagMismatchedTypesWithFoundTy(diag, ref, "an unbound method or non-local receiver", "bound local receiver")
            }
        }
        if (let Some(pd) <- (decl as PropDecl)) {
            let mode = PropertyMode(pd)
            ref.resolvedMode = mode
            if (IsInstanceMember(pd)) {
                CheckImplicitCapture(ref)
                if (!scopes.isEmpty() && (let Some((owner, _)) <- EnclosingMethod())) {
                    let actual = GetReceiverMode(owner)
                    if (!(owner.outerDecl.map({ d => CopyNode(d) }) ?? false) &&
                        (!actual.IsSubMode(mode) || (mode == ASTMode.FULL && ExclaveOwner().isNone()))) {
                        DiagMismatchedTypesWithFoundTy(diag, ref, "receiver" + mode.Suffix(), "this" + actual.Suffix())
                    }
                }
            }
        } else if (decl is VarDecl && IsInstanceMember(decl)) {
            CheckImplicitCapture(ref)
            if (!HasLocalModifier(decl, TokenKind.DEMODE) && (let Some((fd, _)) <- EnclosingMethod())) {
                ref.resolvedMode = GetReceiverMode(fd)
            }
        }
        if (!(decl is FuncParam) && !decl.IsMemberDecl() && (let Some(ownerBody) <- owners.get(decl)) &&
            !CopyNode(decl) && ref.resolvedMode != ASTMode.NOT) {
            var i = parents.size
            while (i > 0) {
                i--
                let ancestor = parents[i]
                if (ancestor is ExclaveExpr) {
                    if (!(declaredIn.get(decl).map({ owner => refEq(owner, ancestor) }) ?? false)) {
                        DiagMismatchedTypesWithFoundTy(diag, ref, "a value live in the exclave", decl.identifier.Val())
                        break
                    }
                } else if (let Some(body) <- (ancestor as FuncBody)) {
                    if ((let Some(fd) <- body.funcDecl) && HasLocalModifier(fd, TokenKind.EXCLAVE)) {
                        if (!(declaredIn.get(decl).map({ owner => refEq(owner, fd) }) ?? false)) {
                            DiagMismatchedTypesWithFoundTy(diag, ref, "a value live in the exclave", decl.identifier.Val())
                            break
                        }
                    }
                    if (refEq(body, ownerBody)) { break }
                }
            }
        }
        if (decl.resolvedMode == ASTMode.NOT || scopes.isEmpty() ||
            CopyNode(decl)) { return }
        let owner = owners.get(decl) ?? return;
        let body = scopes[scopes.size - 1]
        if (refEq(body, owner)) { return }
        // LambdaExpr.cpp:633-694. FULL is never capturable; HALF requires a HALF
        // closure or `@local? func`. Only a synthesized lambda may infer that mode.
        if (decl.resolvedMode == ASTMode.FULL) {
            Check(ref, ASTMode.NOT)
        } else {
            for (i in 0..scopes.size) {
                let captureBody = scopes[scopes.size - 1 - i]
                if (refEq(captureBody, owner)) { break }
                if (captureBody.funcDecl.isSome()) {
                    if (captureBody.resolvedMode != ASTMode.HALF) { Check(ref, ASTMode.NOT); break }
                } else {
                    captureBody.resolvedMode = ASTMode.HALF
                }
            }
        }
    }

    private func ResolveCall(call: CallExpr): Unit {
        let base = call.baseFunc ?? return;
        if ((let Some(lowered) <- call.desugarExpr) && (let Some(array) <- (lowered as ArrayExpr)) && !array.isValueArray) {
            call.resolvedMode = array.resolvedMode
            for (arg in array.args) {
                if (let Some(value) <- arg.expr) { Check(value, ASTMode.NOT) }
            }
            return
        }
        var decl = call.resolvedFunction
        if (decl.isNone() && (let Some(target) <- base.GetTarget())) { decl = target as FuncDecl }
        let ctor = call.callKind == CallKind.CALL_OBJECT_CREATION || call.callKind == CallKind.CALL_STRUCT_CREATION
        let enumCtor = decl.map({ fd => fd.TestAttr(Attribute.ENUM_CONSTRUCTOR) }) ?? false
        var createdMode = if (ctor) { decl.map({ fd => GetReceiverMode(fd) }) ?? ASTMode.NOT } else { ASTMode.NOT }
        if (let Some(postfix) <- call.modal) {
            if ((!ctor && !enumCtor) || (ctor && createdMode != postfix.local && !CopyNode(call))) {
                DiagMismatchedTypesWithFoundTy(diag, call, "a matching constructor receiver", postfix.local.Suffix())
                return
            }
            createdMode = postfix.local
        }
        if (enumCtor) {
            let values = ArrayList<Expr>()
            for (arg in call.args) { if (let Some(v) <- arg.expr) { values.add(v) } }
            createdMode = call.modal.map({ m => m.local }) ?? (call.expectedLocalMode ??
                JoinResultModes(typeManager, values, { v => Some(v.resolvedMode) }))
            call.resolvedMode = createdMode
            for (value in values) {
                Check(value, createdMode)
                if (createdMode == ASTMode.FULL && !CopyNode(value) && External(value)) {
                    DiagMismatchedTypesWithFoundTy(diag, value, "an internal local argument", "an external local value")
                }
            }
            return
        }
        if (!ctor && !enumCtor && (let Some(fd) <- decl) && IsInstanceMember(fd)) {
            let mode = GetReceiverMode(fd)
            if ((let Some(ma) <- (base as MemberAccess)) && (let Some(receiver) <- ma.baseExpr)) {
                Check(receiver, mode)
                if (mode == ASTMode.FULL && receiver.resolvedMode == ASTMode.FULL && !CopyNode(receiver) &&
                    ExclaveOwner().isNone() && External(receiver)) {
                    DiagMismatchedTypesWithFoundTy(diag, receiver, "an internal local receiver", "an external local value")
                }
            } else if (!scopes.isEmpty() && (let Some((owner, captured)) <- EnclosingMethod())) {
                let actual = GetReceiverMode(owner)
                if (captured && !CaptureReceiver(owner)) {
                    DiagMismatchedTypesWithFoundTy(diag, call, "a non-local receiver", "captured this" + actual.Suffix())
                    return
                }
                // The implicit `super()` (COMPILER_ADD) of a constructor runs before its written
                // `exclave { ... }` body; it is part of the constructor, not a call outside the exclave.
                let prologue = call.TestAttr(Attribute.COMPILER_ADD) && owner.TestAttr(Attribute.CONSTRUCTOR)
                if (!(owner.outerDecl.map({ d => CopyNode(d) }) ?? false) &&
                    (!actual.IsSubMode(mode) || (mode == ASTMode.FULL && ExclaveOwner().isNone() && !prologue))) {
                    DiagMismatchedTypesWithFoundTy(diag, call, "receiver" + mode.Suffix(), "this" + actual.Suffix())
                }
                // `this(...)`/`super(...)` in a heap constructor: a `this @local?` constructor may store
                // its local arguments in fields, and here the object is on the heap.
                if (mode == ASTMode.HALF && actual == ASTMode.NOT &&
                    fd.TestAttr(Attribute.CONSTRUCTOR) && owner.TestAttr(Attribute.CONSTRUCTOR)) {
                    for (arg in call.args) {
                        if (let Some(value) <- arg.expr) { Check(value, ASTMode.NOT) }
                    }
                }
            }
        }
        if (ctor || enumCtor) { call.resolvedMode = createdMode }
        // `a.p = v` lowers to a setter call whose value argument takes the property mode
        // (Types.cj ReadModes), also when the lowered callee still carries the PropDecl.
        if (let Some(pd) <- SetterProperty(call, base, decl)) {
            call.resolvedMode = ASTMode.NOT
            for (arg in call.args) { CheckValue(arg, PropertyMode(pd)) }
            return
        }
        var sig = Signature(base)
        if (sig.isNone() && (let Some(fd) <- call.resolvedFunction)) { sig = Signature(fd) }
        if (sig.isNone()) {
            for (arg in call.args) {
                if (let Some(value) <- arg.expr) { Check(value, ASTMode.NOT) }
            }
            return
        }
        let ft = sig.getOrThrow()
        if (!ctor && !enumCtor) { call.resolvedMode = ft.retMode }
        let ordered = call.desugarArgs
        if (let Some(args) <- ordered) {
            for (i in 0..args.size) {
                if (let Some(arg) <- args[i]) { CheckArgument(ft, i, arg) }
            }
        } else {
            for (i in 0..call.args.size) { CheckArgument(ft, i, call.args[i]) }
        }
    }

    private func SetterProperty(call: CallExpr, base: Expr, decl: Option<FuncDecl>): Option<PropDecl> {
        if (call.args.size != 1) { return None }
        if (let Some(fd) <- decl) {
            return if (fd.isSetter) { fd.propDecl } else { None }
        }
        let target = base.GetTarget() ?? return None;
        let pd = (target as PropDecl) ?? return None;
        // A call through a function-typed property is not a setter.
        if (pd.GetTy().map({ t => t is FuncTy }) ?? true) { return None }
        return Some(pd)
    }

    private func CheckArgument(ft: FuncTy, i: Int64, arg: FuncArg): Unit {
        CheckValue(arg, if (i < ft.paramTys.size) { ft.ParamMode(i) } else { ASTMode.NOT })
    }

    private func CheckValue(arg: FuncArg, mode: ASTMode): Unit {
        if (let Some(value) <- arg.expr) {
            // A plain string literal has no region of its own; in a local parameter slot it is
            // built in the slot's mode, as for `let s: String @local! = "..."` (std.fs utils.cj:81
            // `Path(".") @local!`).
            if ((let Some(lit) <- (value as LitConstExpr)) && lit.siExpr.isNone() && mode != ASTMode.NOT &&
                lit.resolvedMode == ASTMode.NOT && lit.expectedLocalMode.isNone()) {
                lit.expectedLocalMode = Some(mode)
                lit.resolvedMode = mode
                arg.resolvedMode = mode
            }
            Check(value, mode)
            if (mode == ASTMode.FULL && value.resolvedMode == ASTMode.FULL &&
                !CopyNode(value) && ExclaveOwner().isNone() && External(value)) {
                DiagMismatchedTypesWithFoundTy(diag, value, "an internal local argument", "an external local value")
            }
        }
    }

    private func CopyMarkerIn(ty: Ty): Bool {
        if (typeManager.IsCopyInterface(ty)) { return true }
        if (let Some(ft) <- (ty as FuncTy)) {
            for (arg in ft.paramTys) { if (CopyMarkerIn(arg)) { return true } }
            return CopyMarkerIn(ft.retTy)
        }
        for (arg in ty.typeArgs) { if (CopyMarkerIn(arg)) { return true } }
        return false
    }

    private func CheckCopyMarker(t: Type): Unit {
        let ty = t.GetTy() ?? return;
        if (!Ty.IsTyCorrect(ty) || !CopyMarkerIn(ty)) { return }
        if (typeManager.IsCopyInterface(ty) && parents.size > 1) {
            let parent = parents[parents.size - 2]
            if (let Some(gc) <- (parent as GenericConstraint)) {
                for (upper in gc.upperBounds) { if (refEq(upper, t)) { return } }
            }
            if (let Some(id) <- (parent as InheritableDecl)) {
                for (superType in id.inheritedTypes) {
                    if (refEq(superType, t)) {
                        if (id is StructDecl) { return }
                        if ((let Some(ed) <- (id as ExtendDecl)) &&
                            (ed.extendedType.flatMap({ n => n.GetTy() }).map({ v => v.IsStruct() }) ?? false)) { return }
                        break
                    }
                }
            }
        }
        DiagMismatchedTypesWithFoundTy(diag, t, "a data type, or Copyable as a struct conformance or bound", ty.String())
    }

    private func CheckCopyFields(id: InheritableDecl): Unit {
        var copy = false
        for (superType in id.inheritedTypes) {
            if (superType.GetTy().map({ t => typeManager.IsCopyInterface(t) }) ?? false) { copy = true; break }
        }
        if (!copy) { return }
        let ty = if (let Some(ed) <- (id as ExtendDecl)) { ed.extendedType.flatMap({ t => t.GetTy() }) }
            else { id.GetTy() }
        let data = ty ?? return;
        if (!data.IsStruct()) { return }
        let decl = Ty.GetDeclPtrOfTy(ty) ?? return;
        let mapping = GenerateTypeMapping(decl, data.typeArgs)
        for (member in decl.GetMemberDecls()) {
            if (member is VarDecl && !(member is PropDecl) && !member.TestAttr(Attribute.STATIC) &&
                (let Some(ft) <- member.GetTy()) && Ty.IsTyCorrect(ft) &&
                !CopyType(typeManager.GetInstantiatedTy(ft, mapping))) {
                DiagMismatchedTypesWithFoundTy(diag, member, "a copyable stored field", ft.String())
            }
        }
    }

    private func ConstructorModes(owner: Option<Decl>): ArrayList<ASTMode> {
        let modes = ArrayList<ASTMode>()
        let decl = owner ?? return modes
        if (!(decl is ClassDecl || decl is StructDecl)) { return modes }
        for (member in decl.GetMemberDecls()) {
            if ((let Some(fd) <- (member as FuncDecl)) && fd.TestAttr(Attribute.CONSTRUCTOR) &&
                !fd.TestAttr(Attribute.STATIC)) {
                let m = GetReceiverMode(fd)
                if (!modes.contains(m)) { modes.add(m) }
            } else if (member is PrimaryCtorDecl) {
                if (!modes.contains(ASTMode.NOT)) { modes.add(ASTMode.NOT) }
            }
        }
        if (modes.isEmpty()) { modes.add(ASTMode.NOT) }
        return modes
    }

    private func CheckFinalizerMode(cd: ClassDecl): Unit {
        var finalizer: Option<FuncDecl> = None
        for (member in cd.GetMemberDecls()) {
            if ((let Some(fd) <- (member as FuncDecl)) && fd.IsFinalizer()) {
                finalizer = Some(fd)
                break
            }
        }
        let fin = finalizer ?? return;
        let finMode = GetReceiverMode(fin)
        for (ctorMode in ConstructorModes(Some(cd))) {
            if (!ctorMode.IsSubMode(finMode)) {
                DiagMismatchedTypesWithFoundTy(diag, fin,
                    "a finalizer receiver supermode of constructor receiver" + ctorMode.Suffix(),
                    "this" + finMode.Suffix())
                return
            }
        }
    }

    private func ResolveValue(node: Node): Unit {
        if (let Some(id) <- (node as InheritableDecl)) {
            CheckCopyFields(id)
            if (let Some(cd) <- (id as ClassDecl)) { CheckFinalizerMode(cd) }
        } else if (let Some(typeNode) <- (node as Type)) {
            CheckCopyMarker(typeNode)
            if (let Some(ft) <- Signature(typeNode)) {
                CheckSlot(typeNode, ft, ASTMode.NOT)
                if (ft.isC) {
                    for (i in 0..ft.paramTys.size) {
                        if (ft.ParamMode(i) != ASTMode.NOT) {
                            DiagMismatchedTypesWithFoundTy(diag, typeNode, "CFunc parameter with ~local mode",
                                ft.paramTys[i].String() + ft.ParamMode(i).Suffix())
                        }
                    }
                    if (ft.retMode != ASTMode.NOT) {
                        DiagMismatchedTypesWithFoundTy(diag, typeNode, "CFunc return with ~local mode",
                            ft.retTy.String() + ft.retMode.Suffix())
                    }
                }
            }
        } else if (let Some(ref) <- (node as RefExpr)) {
            ResolveRef(ref)
        } else if (let Some(ex) <- (node as ExclaveExpr)) {
            CheckExclave(ex)
        } else if (let Some(jump) <- (node as JumpExpr)) {
            CheckJump(jump)
        } else if (let Some(ma) <- (node as MemberAccess)) {
            if ((let Some(base) <- ma.baseExpr) && ma.GetTarget().isNone()) { Check(base, ASTMode.NOT) }
            if ((let Some(base) <- ma.baseExpr) && (let Some(target) <- ma.GetTarget())) {
                if (let Some(pd) <- (target as PropDecl)) {
                    let mode = PropertyMode(pd)
                    ma.resolvedMode = mode
                    if (IsInstanceMember(pd)) {
                        Check(base, mode)
                        if (mode == ASTMode.FULL && base.resolvedMode == ASTMode.FULL && !CopyNode(base) &&
                            ExclaveOwner().isNone() && External(base)) {
                            DiagMismatchedTypesWithFoundTy(diag, base, "an internal local receiver", "an external local value")
                        }
                    }
                } else if (target is VarDecl && IsInstanceMember(target)) {
                    ma.resolvedMode = if (HasLocalModifier(target, TokenKind.DEMODE)) { ASTMode.NOT } else { base.resolvedMode }
                } else if (!(target is FuncDecl && IsCallTarget(ma))) {
                    Check(base, ASTMode.NOT)
                }
            }
        } else if (let Some(call) <- (node as CallExpr)) {
            ResolveCall(call)
        } else if (let Some(literal) <- (node as LitConstExpr)) {
            literal.resolvedMode = literal.expectedLocalMode ?? ASTMode.NOT
        } else if (let Some(arr) <- (node as ArrayLit)) {
            arr.resolvedMode = arr.expectedLocalMode ?? JoinResultModes(typeManager, arr.children, { v => Some(v.resolvedMode) })
            for (value in arr.children) {
                // A plain string literal has no region of its own; as an element of a local array
                // literal it is built in the array's mode, as for a local parameter slot
                // (HLT local_mode h04: `let a: Array<String> @local! = ["a", "bee", "c"]`).
                if ((let Some(lit) <- (value as LitConstExpr)) && lit.siExpr.isNone() && arr.resolvedMode != ASTMode.NOT &&
                    lit.resolvedMode == ASTMode.NOT && lit.expectedLocalMode.isNone()) {
                    lit.expectedLocalMode = Some(arr.resolvedMode)
                    lit.resolvedMode = arr.resolvedMode
                }
                Check(value, arr.resolvedMode)
                if (arr.resolvedMode == ASTMode.FULL && !CopyNode(value) && External(value)) {
                    DiagMismatchedTypesWithFoundTy(diag, value, "a value in the array's region", "an external local element")
                }
            }
        } else if (let Some(tuple) <- (node as TupleLit)) {
            tuple.resolvedMode = JoinResultModes(typeManager, tuple.children, { e => Some(e.resolvedMode) })
            if (tuple.resolvedMode == ASTMode.FULL) {
                for (value in tuple.children) {
                    if (!CopyNode(value) && External(value)) {
                        DiagMismatchedTypesWithFoundTy(diag, value, "a value in the tuple's region", "an external local element")
                    }
                }
            }
        } else if (let Some(index) <- (node as SubscriptExpr)) {
            if (index.isTupleAccess || index.IsVArrayAccess()) {
                if (let Some(base) <- index.baseExpr) { index.resolvedMode = base.resolvedMode }
            } else if (let Some(call) <- index.desugarExpr) {
                index.resolvedMode = call.resolvedMode
            }
        } else if (let Some(binary) <- (node as BinaryExpr)) {
            // An overloaded operator is lowered to a member call (`a.+(b)`); the operator expression
            // carries the mode of the selected overload's result, as a lowered subscript does
            // (HLT local_mode h02: `s = s + "x"` with `s: String @local!`).
            if (let Some(call) <- binary.desugarExpr) {
                binary.resolvedMode = call.resolvedMode
            } else if (binary.op == TokenKind.COALESCING) {
                binary.resolvedMode = JoinResultModes(typeManager, AliasOperands(binary), { e => Some(e.resolvedMode) })
            }
        } else if (let Some(unary) <- (node as UnaryExpr)) {
            if (let Some(call) <- unary.desugarExpr) { unary.resolvedMode = call.resolvedMode }
        } else if (let Some(chain) <- (node as OptionalChainExpr)) {
            if (let Some(lowered) <- chain.desugarExpr) { chain.resolvedMode = lowered.resolvedMode }
        } else if (let Some(cast) <- (node as AsExpr)) {
            if (let Some(value) <- cast.leftExpr) {
                cast.resolvedMode = if (value.resolvedMode == ASTMode.FULL && !CopyNode(value) && External(value)) {
                    ASTMode.HALF
                } else {
                    value.resolvedMode
                }
            }
        } else if (let Some(paren) <- (node as ParenExpr)) {
            if (let Some(inner) <- paren.expr) { node.resolvedMode = inner.resolvedMode }
        } else if (let Some(arg) <- (node as FuncArg)) {
            if (let Some(value) <- arg.expr) { arg.resolvedMode = value.resolvedMode }
        } else if (IsSynchronized(node)) {
            for (result in ResultBranches((node as Expr).getOrThrow())) { node.resolvedMode = result.resolvedMode }
        } else if (node is IfExpr || node is MatchExpr || node is TryExpr) {
            MergeBranchModes((node as Expr).getOrThrow())
        } else if (let Some(block) <- (node as Block)) {
            if ((let Some(last) <- block.GetLastExprOrDecl()) && last.IsExpr() &&
                block.TyKind() != TypeKind.TYPE_UNIT) { node.resolvedMode = last.resolvedMode }
        } else if (let Some(decl) <- (node as VarDeclAbstract)) {
            if (!(decl is FuncParam) && !(decl is PropDecl) && (decl.IsMemberDecl() ||
                decl.TestAttr(Attribute.GLOBAL) || decl.TestAttr(Attribute.STATIC)) &&
                (let Some(t) <- decl.typeNode) && t.resolvedMode != ASTMode.NOT) {
                DiagMismatchedTypesWithFoundTy(diag, t, "a non-local stored declaration", t.resolvedMode.Suffix())
            }
            if ((let Some(p) <- (decl as FuncParam)) && (let Some(defaultValue) <- p.assignment)) {
                if ((let Some(lit) <- (defaultValue as LitConstExpr)) && lit.siExpr.isNone() &&
                    p.resolvedMode != ASTMode.NOT && lit.resolvedMode == ASTMode.NOT && lit.expectedLocalMode.isNone()) {
                    lit.expectedLocalMode = Some(p.resolvedMode)
                    lit.resolvedMode = p.resolvedMode
                }
                Check(defaultValue, p.resolvedMode)
                if (p.resolvedMode == ASTMode.FULL && !CopyNode(p) && External(defaultValue)) {
                    DiagMismatchedTypesWithFoundTy(diag, defaultValue, "an internal local default value", "an external local value")
                }
            }
            if ((let Some(initExpr) <- decl.initializer) && decl.astKind != ASTKind.FUNC_PARAM) {
                if (!scopes.isEmpty() && (decl.astKind == ASTKind.VAR_DECL || decl is VarWithPatternDecl) &&
                    !decl.IsMemberDecl() && !decl.TestAttr(Attribute.GLOBAL)) {
                    decl.resolvedMode = decl.typeNode.map({ t => t.resolvedMode }) ?? initExpr.resolvedMode
                    if ((let Some(vpd) <- (decl as VarWithPatternDecl)) && (let Some(pat) <- vpd.irrefutablePattern)) {
                        BindPatternMode(pat, decl.resolvedMode)
                    }
                    Check(initExpr, decl.resolvedMode)
                    if (decl.resolvedMode == ASTMode.FULL && !CopyNode(decl) && External(initExpr)) {
                        DiagMismatchedTypesWithFoundTy(diag, initExpr, "an internal local initializer", "an external local value")
                    }
                } else if (decl.IsMemberDecl() && !decl.TestAttr(Attribute.STATIC)) {
                    if (!CopyNode(decl)) {
                        if (HasLocalModifier(decl, TokenKind.DEMODE)) {
                            Check(initExpr, ASTMode.NOT)
                        } else {
                            let modes = ConstructorModes(decl.outerDecl)
                            if (modes.size > 1) {
                                DiagMismatchedTypesWithFoundTy(diag, initExpr,
                                    "no initializer for non-Copyable member with mixed-mode constructors",
                                    decl.identifier.Val())
                            } else {
                                let expected = if (modes.isEmpty()) { ASTMode.NOT } else { modes[0] }
                                if ((let Some(lit) <- (initExpr as LitConstExpr)) && lit.siExpr.isNone() &&
                                    expected != ASTMode.NOT && lit.resolvedMode == ASTMode.NOT && lit.expectedLocalMode.isNone()) {
                                    lit.expectedLocalMode = Some(expected)
                                    lit.resolvedMode = expected
                                }
                                Check(initExpr, expected)
                            }
                        }
                    }
                } else {
                    Check(initExpr, ASTMode.NOT)
                }
            }
        } else if (let Some(assign) <- (node as AssignExpr)) {
            if ((let Some(left) <- assign.leftValue) && (let Some(right) <- assign.rightExpr)) {
                // The walker visits the lowered setter and checks its receiver and value argument.
                // Only a built-in subscript also has an element storage slot at the source node.
                let loweredSetter = left is SubscriptExpr && (assign.desugarExpr.map({ e => e is CallExpr }) ?? false)
                if (!loweredSetter) { CheckStore(left, right) }
            }
        } else if (let Some(lambda) <- (node as LambdaExpr)) {
            if (let Some(body) <- lambda.funcBody) { lambda.resolvedMode = body.resolvedMode }
        }

        // Unsupported modal uses must not discard a non-Copyable mode, e.g. aggregate
        // construction or a store into a global/field. Never infer a region from spelling.
        if (node.resolvedMode == ASTMode.NOT || !(node is Expr) || parents.size < 2) { return }
        let parent = parents[parents.size - 2]
        if (IsBranchChild(parent, node) || KeepsOperandMode(parent, node) || parent is TupleLit || parent is ArrayLit) { return }
        if ((let Some(me) <- (parent as MatchExpr)) && (me.selector.map({ e => refEq(e, node) }) ?? false)) {
            for (arm in me.matchCases) { for (pat in arm.patterns) { BindProjection(pat, (node as Expr).getOrThrow()) } }
            return
        }
        // for-in: elements come from the iterator of the collection, so they take its mode;
        // the body is a statement whose value is discarded.
        if (let Some(forIn) <- (parent as ForInExpr)) {
            if (forIn.inExpression.map({ e => refEq(e, node) }) ?? false) {
                if (let Some(pat) <- forIn.pattern) { BindProjection(pat, (node as Expr).getOrThrow()) }
                return
            }
            if (forIn.body.map({ b => refEq(b, node) }) ?? false) { return }
        }
        if ((let Some(lp) <- (parent as LetPatternDestructor)) && (lp.initializer.map({ e => refEq(e, node) }) ?? false)) {
            for (pat in lp.patterns) { BindProjection(pat, (node as Expr).getOrThrow()) }
            return
        }
        if (let Some(index) <- (parent as SubscriptExpr)) {
            if (index.baseExpr.map({ b => refEq(b, node) }) ?? false) { return }
            if (index.desugarExpr.map({ e => refEq(e, node) }) ?? false) { return }
        }
        // An interpolated value is only read through `toString(this @local?)` or
        // `append(_: String @local?)`, both of which admit every mode (DesugarStrPartExpr).
        if (parent is InterpolationExpr) { return }
        if (!(parent is VarDeclAbstract || parent is Block || parent is FuncBody || parent is FuncArg ||
            parent is MemberAccess || parent is ExclaveExpr || parent is CallExpr || parent is ParenExpr || parent is AssignExpr || parent is ReturnExpr)) {
            Check(node, ASTMode.NOT)
        }
    }
}
