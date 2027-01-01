package cjcj::ast

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::lex.*

@Test
class CloneTest {
    @TestCase
    func refTypeCloneKeepsNodeSpanAndIndependentReference(): Unit {
        let id = SrcIdentifier("T", Position(1, 2, 3), Position(1, 2, 4), true)
        let source = RefType(id)
        source.begin = Position(1, 1, 1)
        let decl = GenericParamDecl()
        source.ref.target = decl
        source.ref.targets.add(decl)
        let clone = (ASTCloner.Clone(source) as RefType).getOrThrow()
        @Expect(clone.begin, source.begin)
        @Expect(clone.ref.identifier.Begin(), id.Begin())
        @Expect(clone.ref.identifier.IsRaw())
        @Expect(refEq(clone.ref.target.getOrThrow(), decl))
        @Expect(refEq(clone.ref.targets[0].getOrThrow(), decl))
        clone.ref.identifier.SetValue("U")
        clone.ref.targets.clear()
        @Expect(id.Val(), "T")
        @Expect(source.ref.targets.size, 1)
    }

    @TestCase
    func ifAvailableLambdaIndexSkipsNamedArgument(): Unit {
        let expr = MacroExpandExpr()
        expr.invocation.macroCallDiagInfo.fullName = "IfAvailable"
        expr.invocation.nodes.add(FuncArg())
        @Expect(expr.GetLambda(0).isNone())
        let first = LambdaExpr()
        let second = LambdaExpr()
        expr.invocation.nodes.add(first)
        expr.invocation.nodes.add(second)
        @Expect(expr.GetLambda(-1).isNone())
        @Expect(refEq(expr.GetLambda(0).getOrThrow(), first))
        @Expect(refEq(expr.GetLambda(1).getOrThrow(), second))
        @Expect(expr.GetLambda(2).isNone())
        @Expect(expr.GetLambda(Int64.Max).isNone())
    }

    @TestCase
    func cloneKeepsExpressionSemicolonPosition(): Unit {
        let literal = CreateLitConstExpr(LitConstKind.INTEGER, "1", PrimitiveTy(TypeKind.TYPE_INT64))
        literal.hasSemi = true
        literal.semiPos = Position(1, 1, 2)
        let cloned = (ASTCloner.Clone(literal) as LitConstExpr).getOrThrow()
        @Expect(cloned.hasSemi)
        @Expect(cloned.semiPos, literal.semiPos)
    }

    @TestCase
    func clonePreservesIndependentEntryFlags(): Unit {
        let decl = FuncDecl()
        for (mainEntry in [true, false]) {
            decl.isMainInvoke = mainEntry
            decl.isTestEntry = !mainEntry
            let cloned = (ASTCloner.Clone(decl) as FuncDecl).getOrThrow()
            @Expect(cloned.isMainInvoke, mainEntry)
            @Expect(cloned.isTestEntry, !mainEntry)
        }
    }

    @TestCase
    func cloneKeepsUnexpandedMacroParameterAndInvocation(): Unit {
        let params = FuncParamList()
        let param = MacroExpandParam()
        param.invocation.outerDeclIdent = "owner"
        params.params.add(param)
        let cloned = (ASTCloner.Clone(params) as FuncParamList).getOrThrow()
        @Assert(cloned.params.size, 1)
        let macroParam = (cloned.params[0] as MacroExpandParam).getOrThrow()
        @Expect(!refEq(macroParam.invocation, param.invocation))
        @Expect(macroParam.invocation.outerDeclIdent, "owner")
        @Expect(macroParam.invocation.isFuncParam)
    }

    @TestCase
    func bodyWorkerClonesExpressionAndTypeIntoPrivateSyntax(): Unit {
        let ctx = ASTContext(Package("clone"))
        let expr = RefExpr()
        let typeArg = RefType("Int64")
        let foreignTarget = VarDecl()
        expr.typeArguments.add(typeArg)
        expr.ref.targets.add(Some(foreignTarget))
        expr.instTys.add(PrimitiveTy(TypeKind.TYPE_INT64))
        expr.curFile = Some(File())
        ctx.AssignNodeId(expr)
        ctx.AssignNodeId(typeArg)
        let slots = [0i32, 1i32]
        let nodes: Array<Node> = [expr, typeArg]
        let table = ctx.AttachPackageSemaTable(nodes, slots, 2)
        let results = BodyTypeckResults(expr, 0, 1, 0, slots)
        let mark = expr.visitedByWalkerID
        let typeMark = typeArg.visitedByWalkerID
        let checked = PrimitiveTy(TypeKind.TYPE_INT32)
        let completed = [false]

        table.RunBodyWorkers({ =>
            try (guard = table.BeginSlotWrite(0)) {
                results.Run<Unit>({ =>
                    expr.SetTy(checked)
                    let cloned = (ASTCloner.Clone(expr, SetIsClonedSourceCode) as RefExpr).getOrThrow()
                    let clonedType = (ASTCloner.Clone(typeArg) as RefType).getOrThrow()
                    @Expect(results.IsFresh(cloned) && results.IsFresh(clonedType))
                    @Expect(results.IsFresh(cloned.typeArguments[0]))
                    @Expect(refEq(cloned.GetTy().getOrThrow(), checked))
                    @Expect(refEq(cloned.curFile.getOrThrow(), expr.curFile.getOrThrow()))
                    @Expect(cloned.TestAttr(Attribute.IS_CLONED_SOURCE_CODE))
                    cloned.ClearTypeArguments()
                    cloned.ref.ClearTargets()
                    cloned.ClearInstantiationTypes()
                    clonedType.typeArguments.add(PrimitiveType())
                    completed[0] = true
                })
                table.ClearRange(0, 0, 1, nodes)
            }
        })

        @Expect(completed[0])
        @Expect(!expr.TestAttr(Attribute.COMPILER_ADD))
        @Expect(!expr.TestAttr(Attribute.IS_CLONED_SOURCE_CODE))
        @Expect(expr.TyKind(), TypeKind.TYPE_INITIAL)
        @Assert(expr.typeArguments.size, 1)
        @Expect(refEq(expr.typeArguments[0], typeArg))
        @Assert(expr.ref.targets.size, 1)
        @Expect(refEq(expr.ref.targets[0].getOrThrow(), foreignTarget))
        @Expect(expr.instTys.size, 1)
        @Expect(typeArg.GetTypeArgumentsOrNone().isNone())
        @Expect(typeArg.ref.GetTargetsOrNone().isNone())
        @Expect(expr.visitedByWalkerID, mark)
        @Expect(typeArg.visitedByWalkerID, typeMark)
    }

    @TestCase
    func bodyWorkerMemberAccessCloneKeepsUpperBoundsPrivateAfterDefer(): Unit {
        let ctx = ASTContext(Package("clone"))
        let source = CreateMemberAccess(CreateRefExpr("value"), "member")
        let decl = VarDecl()
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let saved = ArrayList<Ty>([ty])
        source.foundUpperBoundMap.add((decl, saved))
        ctx.AssignNodeId(source)
        let results = BodyTypeckResults(source, 0, 1, 0, [0i32])

        WithParallelBodySema({ =>
            var deferred = false
            try {
                results.Run<Unit>({ =>
                    let cloned = (ASTCloner.Clone(source) as MemberAccess).getOrThrow()
                    let (clonedDecl, clonedBounds) = cloned.foundUpperBoundMap[0]
                    @Expect(refEq(clonedDecl, decl))
                    @Assert(clonedBounds.size, 1)
                    @Expect(refEq(clonedBounds[0], ty))
                    cloned.foundUpperBoundMap[0][1].clear()
                    RequirePrivateBodySyntax(source)
                })
            } catch (_: ForeignBodyWriteException) { deferred = true }
            @Expect(deferred)
        })
        @Assert(saved.size, 1)
        @Expect(refEq(saved[0], ty))
    }

    @TestCase
    func bodyWorkerRejectsCloningTopLevelBodyRoots(): Unit {
        let ctx = ASTContext(Package("clone"))
        let body = FuncBody()
        let decl = CreateFuncDecl("scheduled", body, None)
        ctx.AssignNodeId(decl)
        ctx.AssignNodeId(body)
        let results = BodyTypeckResults(decl, 0, 2, 0, [0i32, 0i32])
        WithParallelBodySema({ =>
            results.Run<Unit>({ =>
                let roots: Array<Node> = [decl, body]
                for (root in roots) {
                    var rejected = false
                    try { let _ = ASTCloner.Clone(root) } catch (_: BodySemaCloneException) { rejected = true }
                    @Expect(rejected)
                }
            })
        })
    }

    @TestCase
    func bodyWorkerGuardsScheduledRootsDuringRecursiveCloning(): Unit {
        let ctx = ASTContext(Package("clone"))
        let body = FuncBody()
        let decl = CreateFuncDecl("scheduled", body, None)
        let file = File()
        file.decls.add(decl)
        let scheduledLambda = LambdaExpr(body)
        let nestedBody = FuncBody()
        let captured = RefExpr()
        nestedBody.AddCapturedVar(captured)
        let nestedLambda = LambdaExpr(nestedBody)
        ctx.AssignNodeId(decl)
        ctx.AssignNodeId(body)
        let results = BodyTypeckResults(decl, 0, 2, 0, [0i32, 0i32])

        WithParallelBodySema({ =>
            results.Run<Unit>({ =>
                let containers: Array<Node> = [file, scheduledLambda]
                for (container in containers) {
                    var rejected = false
                    try { let _ = ASTCloner.Clone(container) } catch (_: BodySemaCloneException) { rejected = true }
                    @Expect(rejected)
                }
                let cloned = (ASTCloner.Clone(nestedLambda) as LambdaExpr).getOrThrow().funcBody.getOrThrow()
                @Expect(results.IsFresh(cloned))
                @Assert(cloned.capturedVars.size, 1)
                @Expect(refEq(cloned.capturedVars[0], captured))
            })
        })
    }

    @TestCase
    func emptyCommentsStayUnallocatedThroughCloneAndPrint(): Unit {
        let source = CreateRefExpr("value")
        let clone = ASTCloner.Clone(source)
        let copy = CreateRefExpr("other")
        CopyBasicInfo(source, copy)
        let dump = PrintNode(source)
        @Expect(dump.contains("comments:"), false)
        @Expect(source.GetCommentsOrNone().isNone(), true)
        @Expect(clone.GetCommentsOrNone().isNone(), true)
        @Expect(copy.GetCommentsOrNone().isNone(), true)

        let _ = source.comments
        @Expect(source.GetCommentsOrNone().isSome(), true)
        @Expect(ASTCloner.Clone(source).GetCommentsOrNone().isNone(), true)
    }

    @TestCase
    func attachedCommentsAreDeepCopied(): Unit {
        let source = CreateRefExpr("value")
        let group = CommentGroup()
        group.cms.add(Comment())
        source.comments.leadingComments.add(group)
        let clone = ASTCloner.Clone(source)
        let copied = clone.GetCommentsOrNone().getOrThrow()
        @Expect(copied.ToString(), source.comments.ToString())
        @Expect(PrintNode(clone).contains("comments:"), true)
        copied.leadingComments[0].cms.clear()
        @Expect(source.comments.leadingComments[0].cms.size, 1)
    }

    @TestCase
    func cloneExpr(): Unit {
        let binaryExpr = CreateBinaryExpr(CreateRefExpr("clockPort"), CreateRefExpr("dataPort"), TokenKind.ADD)
        let binaryClone = ASTCloner.Clone(binaryExpr)
        @Expect(binaryClone.astKind == ASTKind.BINARY_EXPR)
        @Expect(binaryClone.ToString(), binaryExpr.ToString())
        @Expect(binaryClone != binaryExpr)

        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(CreateLitConstExpr(LitConstKind.INTEGER, "50")))
        let callExpr = CreateCallExpr(CreateRefExpr("sleep"), args)
        let callClone = ASTCloner.Clone(callExpr)
        @Expect(callClone.astKind == ASTKind.CALL_EXPR)
        @Expect(callClone.ToString(), callExpr.ToString())
        @Expect(callClone != callExpr)
    }

    @TestCase
    func cloneDecl(): Unit {
        let varDecl = CreateVarDecl("pos", CreateLitConstExpr(LitConstKind.INTEGER, "0"), CreateRefType("Int"))
        let varClone = ASTCloner.Clone(varDecl)
        @Expect(varClone.astKind == ASTKind.VAR_DECL)
        @Expect(varClone.ToString(), varDecl.ToString())
        @Expect(varClone != varDecl)

        let params = ArrayList<FuncParamList>()
        params.add(CreateFuncParamList(ArrayList<FuncParam>()))
        let body = CreateBlock(ArrayList<Node>())
        let funcBody = CreateFuncBody(params, CreateRefType("Unit"), body, None)
        let funcDecl = CreateFuncDecl("print", funcBody, None)
        let funcClone = ASTCloner.Clone(funcDecl)
        @Expect(funcClone.astKind == ASTKind.FUNC_DECL)
        @Expect(funcClone.ToString(), funcDecl.ToString())
        @Expect(funcClone != funcDecl)
    }

    @TestCase
    func cloneBlock(): Unit {
        let nodes = ArrayList<Node>()
        nodes.add(CreateVarDecl("ledNum", CreateLitConstExpr(LitConstKind.INTEGER, "64"), None))
        nodes.add(CreateReturnExpr(CreateLitConstExpr(LitConstKind.INTEGER, "0")))
        let block = CreateBlock(nodes)
        let cloned = ASTCloner.Clone(block)
        @Expect(cloned.astKind == ASTKind.BLOCK)
        @Expect(cloned.ToString(), block.ToString())
        @Expect(cloned != block)
    }

    @TestCase
    func cloneTypePreservesExplicitModal(): Unit {
        let prim = PrimitiveType()
        prim.str = "Int64"
        prim.kind = TypeKind.TYPE_INT64
        prim.resolvedMode = ASTMode.FULL
        let modal = ASTModalInfo(ASTMode.FULL, Position(1, 1, 7), Position(1, 1, 8), Position(1, 1, 14))
        prim.modal = Some(modal)

        let clonedPrim = (ASTCloner.Clone(prim) as PrimitiveType).getOrThrow()
        @Expect(clonedPrim.resolvedMode, ASTMode.FULL)
        @Assert(clonedPrim.modal.isSome())
        let clonedModal = clonedPrim.modal.getOrThrow()
        @Expect(clonedModal.local, ASTMode.FULL)
        @Expect(clonedModal.atPos, modal.atPos)
        @Expect(clonedModal.localPos, modal.localPos)
        @Expect(clonedModal.end, modal.end)

        let refTy = CreateRefType("Box")
        refTy.modal = Some(ASTModalInfo(ASTMode.HALF, Position(1, 2, 5), Position(1, 2, 6), Position(1, 2, 12)))
        let clonedRef = (ASTCloner.Clone(refTy) as RefType).getOrThrow()
        @Assert(clonedRef.modal.isSome())
        @Expect(clonedRef.modal.getOrThrow().local, ASTMode.HALF)
    }

    @TestCase
    func cloneInvalidExprPreservesRecoverySpan(): Unit {
        let invalid = InvalidExpr(Position(1, 1, 1))
        invalid.end = Position(1, 1, 4)
        invalid.value = "bad"
        let cloned = (ASTCloner.Clone(invalid) as InvalidExpr).getOrThrow()
        @Expect(cloned.begin, Position(1, 1, 1))
        @Expect(cloned.end, Position(1, 1, 4))
        @Expect(cloned.value, "bad")
    }

    @TestCase
    func cloneRebindsForwardReferencesAndKeepsExternalTargets(): Unit {
        let local = VarDecl()
        let external = VarDecl()
        let first = RefExpr()
        let second = RefExpr()
        first.ref.target = local
        second.ref.target = external
        let block = CreateBlock(ArrayList<Node>([first, second, local]))

        let cloned = (ASTCloner.Clone(block) as Block) ?? throw IllegalStateException("Expected a block")
        let localRef = (cloned.body[0] as RefExpr) ?? throw IllegalStateException("Expected a local reference")
        let externalRef = (cloned.body[1] as RefExpr) ?? throw IllegalStateException("Expected an external reference")
        @Expect(!refEq(cloned.body[2], local))
        @Expect(localRef.ref.target.map({ decl => refEq(decl, cloned.body[2]) }) ?? false)
        @Expect(externalRef.ref.target.map({ decl => refEq(decl, external) }) ?? false)
        @Expect(first.ref.target.map({ decl => refEq(decl, local) }) ?? false)
    }

    @TestCase
    func clonePreservesMissingIfAvailableArguments(): Unit {
        let source = IfAvailableExpr()
        let second = LambdaExpr()
        source.SetLambda2(second)
        let cloned = (ASTCloner.Clone(source) as IfAvailableExpr) ?? throw IllegalStateException("Expected IfAvailable")
        @Expect(cloned.GetArg().isNone())
        @Expect(cloned.GetLambda1().isNone())
        @Expect(cloned.GetLambda2().map({ lambda => !refEq(lambda, second) }) ?? false)
    }

    @TestCase
    func cloneIfAvailableExprPreservesLambdaSpans(): Unit {
        let arg = CreateFuncArg(CreateLitConstExpr(LitConstKind.BOOL, "true"))
        arg.begin = Position(1, 2, 1)
        arg.end = Position(1, 2, 5)

        let lambda1 = LambdaExpr(FuncBody())
        lambda1.begin = Position(1, 3, 1)
        lambda1.end = Position(1, 3, 10)
        lambda1.resolvedMode = ASTMode.HALF

        let lambda2 = LambdaExpr(FuncBody())
        lambda2.begin = Position(1, 4, 1)
        lambda2.end = Position(1, 4, 12)
        lambda2.resolvedMode = ASTMode.FULL

        let source = IfAvailableExpr(arg, lambda1, lambda2)
        source.begin = Position(1, 1, 1)
        source.end = Position(1, 5, 1)

        let visited = [false, false]
        let cloned = (ASTCloner.Clone(source, { src, _ =>
            if (refEq(src, lambda1)) { visited[0] = true }
            if (refEq(src, lambda2)) { visited[1] = true }
        }) as IfAvailableExpr).getOrThrow()

        let cloned1 = cloned.GetLambda1().getOrThrow()
        let cloned2 = cloned.GetLambda2().getOrThrow()
        @Expect(cloned1.begin, Position(1, 3, 1))
        @Expect(cloned1.end, Position(1, 3, 10))
        @Expect(cloned1.resolvedMode, ASTMode.HALF)
        @Expect(cloned2.begin, Position(1, 4, 1))
        @Expect(cloned2.end, Position(1, 4, 12))
        @Expect(cloned2.resolvedMode, ASTMode.FULL)
        @Expect(visited[0], true)
        @Expect(visited[1], true)
    }
}
