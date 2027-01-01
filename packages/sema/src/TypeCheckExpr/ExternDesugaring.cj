package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as Diag
import cjcj::sema.*
import cjcj::sema.Desugar.GetCompoundAssignBaseOp
import cjcj::sema.FFI.CheckUnsafeInvoke

// Bind against the ForeignRuntime contract after overload resolution. In particular,
// the type of an operand passed to Any is still its original type for CHIR boxing.
internal class ExternDesugaring {
    private let tm: TypeManager
    private var unsafeDepth = 0

    public ExternDesugaring(private let impl: TypeCheckerImpl, private let ctx: ASTContext) {
        tm = impl.typeManager
    }

    private func InstantiateMethod(ty: Ty, mapping: TypeSubst): FuncTy {
        return (tm.GetInstantiatedTy(ty, mapping) as FuncTy) ??
            throw NoneValueException("Expected a ForeignRuntime method type")
    }

    private func MemberType(runtime: Ty, fd: FuncDecl): FuncTy {
        let parent = fd.outerDecl.getOrThrow().GetTy().getOrThrow()
        let mapping = GenerateTypeMappingByTy(parent, Promote(tm, runtime, parent))
        return InstantiateMethod(fd.GetTy().getOrThrow(), mapping)
    }

    private func Resolve(runtime: Ty, name: String, source: Expr): FuncDecl {
        let iface = impl.importManager.getOrThrow().GetCoreDecl<InterfaceDecl>("ForeignRuntime").getOrThrow()
        let method = iface.GetMemberDeclPtrs().iterator().filter({ d => d.identifier == name })
            .next().flatMap({ d => d as FuncDecl }) ?? throw NoneValueException("Missing ForeignRuntime.${name}")
        if (runtime.IsGeneric()) { return method }
        let required = MemberType(runtime, method)
        let info = LookupInfo(baseTy: runtime, file: source.curFile)
        for (decl in impl.FieldLookup(ctx, Ty.GetDeclOfTy(runtime), name, info: info)) {
            if (let Some(fd) <- (decl as FuncDecl) && fd.TestAttr(Attribute.STATIC) &&
                !fd.TestAttr(Attribute.ABSTRACT) && fd.TestAttr(Attribute.GENERIC) == method.TestAttr(Attribute.GENERIC)) {
                let mapping = tm.GenerateGenericMappingFromGeneric(method, fd)
                let expected = InstantiateMethod(required, mapping)
                if (tm.IsFuncParameterTypesIdentical(expected, MemberType(runtime, fd))) { return fd }
            }
        }
        DiagnoseRefactor(impl.diag.getOrThrow(), Diag.sema_interface_call_with_unimplemented_call,
            source, arguments: ["function", name]).Emit()
        return method
    }

    private func Call(source: Expr, handle: Ty, name: String, operands: Array<Expr>,
        field!: Option<String> = None, arguments!: Option<ArrayList<Expr>> = None): CallExpr {
        let runtime = handle.TypeArgAt(0)
        let fd = Resolve(runtime, name, source)
        let decl: Decl = if (let Some(g) <- (runtime as GenericsTy)) {
            g.decl.getOrThrow()
        } else { Ty.GetDeclOfTy(runtime).getOrThrow() }
        let ref = CreateRefExpr(decl, source)
        ref.SetTy(runtime)
        ref.isAlone = false
        if (!runtime.IsGeneric()) { ref.instTys.add(all: runtime.typeArgs) }
        let member = CreateMemberAccess(ref, fd)
        member.EnableAttr(Attribute.IMPLICIT_ADD)
        let owner = fd.outerDecl.getOrThrow()
        if (owner is InterfaceDecl) {
            member.matchedParentTy = Promote(tm, runtime, owner.GetTy().getOrThrow())
        }
        var ty = MemberType(runtime, fd)
        if (name == "toExtern") {
            member.instTys.add(operands[0].GetTy().getOrThrow())
            ty = InstantiateMethod(ty, GenerateTypeMapping(fd, member.instTys))
        }
        member.SetTy(ty)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(operands[0]))
        if (let Some(key) <- field) {
            let literal = CreateLitConstExpr(LitConstKind.STRING, key, ty.paramTys[1], true)
            CopyBasicInfo(source, literal)
            args.add(CreateFuncArg(literal))
        }
        if (let Some(values) <- arguments) {
            let array = CreateArrayLit(values, ty.paramTys[1])
            AddArrayLitConstructor(array)
            CopyBasicInfo(source, array)
            array.EnableAttr(Attribute.IMPLICIT_ADD)
            args.add(CreateFuncArg(array))
        }
        for (i in 1..operands.size) { args.add(CreateFuncArg(operands[i])) }
        let call = CreateCallExpr(member, args, fd, ty.retTy, CallKind.CALL_DECLARED_FUNCTION)
        CopyBasicInfo(source, call)
        call.EnableAttr(Attribute.IMPLICIT_ADD)
        if (unsafeDepth > 0) { call.EnableAttr(Attribute.UNSAFE) }
        CheckUnsafeInvoke(call, impl.diag.getOrThrow())
        return call
    }

    private func Innermost(expr: Expr): Expr {
        var value = expr
        while (let Some(next) <- value.desugarExpr) { value = next }
        return value
    }

    private func Convert(expr: Expr, target: Ty): Bool {
        // Setter and getter clones share the original index value before either conversion.
        if (let Some(shared) <- expr.mapExpr && shared != expr &&
            let Some(operand) <- ImplicitToExternOperand(shared)) {
            expr.mapExpr = Innermost(operand)
        }
        if (!IsCoreExternType(target)) { return false }
        let ty = expr.GetTy() ?? return false
        if (!Ty.IsTyCorrect(ty) || ty.IsNothing() || tm.IsSubtype(ty, target)) { return false }
        if (let Some(base) <- DynamicExternReceiver(expr)) { expr.desugarExpr = Operation(expr, base) }
        let value = expr.desugarExpr ?? ((ASTCloner.Clone(expr) as Expr) ??
            throw NoneValueException("Expected a cloned extern operand"))
        if (let Some(mapped) <- expr.mapExpr) {
            let shared = Innermost(value)
            shared.mapExpr = if (mapped == expr) { shared } else { mapped }
        }
        let call = Call(expr, target, "toExtern", [value])
        if (expr is Block) {
            let block = Block()
            block.SetTy(target)
            block.body.add(call)
            expr.desugarExpr = block
        } else {
            expr.desugarExpr = call
        }
        AddCurFile(expr.desugarExpr.getOrThrow(), file: expr.curFile)
        expr.SetTy(target)
        return true
    }

    private func ConvertLast(block: Block, target: Ty): Unit {
        if (let Some(last) <- block.GetLastExprOrDecl() && let Some(expr) <- (last as Expr) &&
            Convert(expr, target)) { block.SetTy(target) }
    }

    private func ConvertArguments(ce: CallExpr): Unit {
        let base = ce.baseFunc ?? return ()
        let ty = base.GetTy() ?? return ()
        let fn = (ty as FuncTy) ?? return ()
        for (i in 0..fn.paramTys.size) {
            let arg = ExternArgumentAt(ce, i) ?? continue
            if (let Some(value) <- arg.expr && Convert(value, fn.paramTys[i])) { arg.SetTy(fn.paramTys[i]) }
        }
    }

    private func ConvertOperands(node: Node): Unit {
        let ty = node.GetTy() ?? return ()
        match (node) {
            case vd: VarDeclAbstract =>
                if (let Some(value) <- vd.initializer) { let _ = Convert(value, ty) }
            case fb: FuncBody =>
                if (!(fb.funcDecl?.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.PRIMARY_CONSTRUCTOR) ?? false) &&
                    let Some(fn) <- (ty as FuncTy) && IsCoreExternType(fn.retTy) && let Some(body) <- fb.body) {
                    ConvertLast(body, fn.retTy)
                }
            case re: ReturnExpr =>
                if (let Some(fb) <- re.refFuncBody &&
                    !(fb.funcDecl?.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.PRIMARY_CONSTRUCTOR) ?? false) &&
                    let Some(ft) <- fb.GetTy() && let Some(fn) <- (ft as FuncTy) && let Some(value) <- re.expr) {
                    let _ = Convert(re.desugarExpr ?? value, fn.retTy)
                }
            case ee: ExclaveExpr =>
                if (let Some(body) <- ee.body &&
                    let Some(fb) <- GetCurFuncBody(ctx, ee.scopeName) &&
                    !(fb.funcDecl?.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.PRIMARY_CONSTRUCTOR) ?? false) &&
                    !(fb.funcDecl?.IsFinalizer() ?? false) &&
                    let Some(ft) <- fb.GetTy() && let Some(fn) <- (ft as FuncTy) && IsCoreExternType(fn.retTy)) {
                    ConvertLast(body, fn.retTy)
                }
            case ce: CallExpr => ConvertArguments(ce)
            case ae: AssignExpr where !ae.isCompound =>
                if (let Some(left) <- ae.leftValue && let Some(target) <- left.GetTy() &&
                    let Some(right) <- ae.rightExpr) { let _ = Convert(right, target) }
            case al: ArrayLit where ty.IsStructArray() && ty.TypeArgCount() == 1 =>
                for (child in al.children) { let _ = Convert(child, ty.TypeArgAt(0)) }
            case tl: TupleLit where ty.IsTuple() && ty.TypeArgCount() == tl.children.size =>
                for (i in 0..tl.children.size) { let _ = Convert(tl.children[i], ty.TypeArgAt(i)) }
            case me: MatchExpr where IsCoreExternType(ty) =>
                if (let SugarKind.QUEST <- me.sugarKind && me.matchCases.size == 2 &&
                    let Some(block) <- me.matchCases[1].exprOrDecls) {
                    ConvertLast(block, ty)
                    me.matchCases[1].SetTy(block.GetTy().getOrThrow())
                }
            case _ => ()
        }
    }

    private func Temp(nodes: ArrayList<Node>, name: String, value: Expr): VarDecl {
        let decl = CreateVarDecl(name, value, None)
        nodes.add(decl)
        return decl
    }

    private func Update(ae: AssignExpr, left: Expr, receiver: Expr): Expr {
        let index = (left as SubscriptExpr).map({ se => se.indexExprs[0] })
        let field = (left as MemberAccess).map({ ma => ma.field.Val() })
        if (index.isNone() && field.isNone()) { throw NoneValueException("Expected an extern update target") }
        let ty = receiver.GetTy().getOrThrow()
        let rhs = ae.rightExpr.getOrThrow()
        let nodes = ArrayList<Node>()
        var base = receiver
        var key = index
        var value = rhs
        if (ae.isCompound) {
            // Evaluate the receiver, index and operator lookup exactly once, before the RHS.
            let tmp = Temp(nodes, "$externReceiver", base)
            base = CreateRefExpr(tmp)
            let current = if (let Some(idx) <- key) {
                let idxTmp = Temp(nodes, "$externIndex", idx)
                key = CreateRefExpr(idxTmp)
                Call(left, ty, "indexedAccess", [CreateRefExpr(tmp), CreateRefExpr(idxTmp)])
            } else {
                Call(left, ty, "memberAccess", [CreateRefExpr(tmp)], field: field)
            }
            let op = TokenKindLiteral(GetCompoundAssignBaseOp(ae.op))
            let fn = Temp(nodes, "$externOp", Call(ae, ty, "memberAccess", [current], field: op))
            let args = ArrayList<Expr>()
            args.add(rhs)
            value = Call(ae, ty, "functionCall", [CreateRefExpr(fn)], arguments: args)
        }
        let update = if (let Some(idx) <- key) {
            Call(ae, ty, "indexedUpdate", [base, idx, value])
        } else {
            Call(ae, ty, "memberUpdate", [base, value], field: field)
        }
        if (!ae.isCompound) {
            update.sourceExpr = ae
            return update
        }
        nodes.add(update)
        return CreateBlock(nodes, ae.GetTy())
    }

    private func Operation(expr: Expr, base: Expr): Expr {
        let ty = base.GetTy().getOrThrow()
        match (expr) {
            case ae: AssignExpr =>
                let left = ae.leftValue.getOrThrow()
                return Update(ae, left, base)
            case ma: MemberAccess => return Call(ma, ty, "memberAccess", [base], field: ma.field.Val())
            case se: SubscriptExpr => return Call(se, ty, "indexedAccess", [base, se.indexExprs[0]])
            case ce: CallExpr =>
                let args = ArrayList<Expr>()
                for (arg in ce.args) { args.add(arg.expr.getOrThrow()) }
                return Call(ce, ty, "functionCall", [base], arguments: args)
            case _ => throw NoneValueException("Expected an extern operation")
        }
    }

    public func Run(root: Node): Unit {
        Walker(root, visitPre: { node =>
            if ((node is Decl || node is Block) && node.TestAttr(Attribute.UNSAFE)) { unsafeDepth++ }
            if (let Some(expr) <- (node as Expr)) {
                if (expr.desugarExpr.isSome()) { return VisitAction.WALK_CHILDREN }
                if (let Some(base) <- DynamicExternReceiver(expr)) {
                    let call = Operation(expr, base)
                    call.mapExpr = expr.mapExpr
                    expr.desugarExpr = call
                    AddCurFile(call, file: expr.curFile)
                    Run(call)
                    return VisitAction.SKIP_CHILDREN
                }
            }
            ConvertOperands(node)
            VisitAction.WALK_CHILDREN
        }, visitPost: { node =>
            if ((node is Decl || node is Block) && node.TestAttr(Attribute.UNSAFE)) { unsafeDepth-- }
            VisitAction.KEEP_DECISION
        }).Walk()
    }
}
