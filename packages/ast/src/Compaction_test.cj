package cjcj::ast

import std.collection.ArrayList
import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

private func raceFirstRead<T>(read: () -> T): Array<T> {
    let start = Barrier(8)
    let workers = Array<Future<T>>(8, { _ =>
        spawn {
            start.wait()
            read()
        }
    })
    return Array<T>(workers.size, { i => workers[i].get() })
}

@Test
class ASTCompactionTest {
    @TestCase
    func concurrentFirstNumericReadPublishesOneInstance(): Unit {
        for (_ in 0..64) {
            let expr = RefExpr()
            @Assert(expr.GetConstNumValue().isNone(), true)
            let values = raceFirstRead({ => expr.constNumValue })
            for (value in values) {
                @Assert(refEq(values[0], value), true)
            }
            values[0].asInt.SetUint64(42)
            @Expect(values[7].asInt.Uint64(), 42u64)
            @Expect(refEq(expr.GetConstNumValue().getOrThrow(), values[0]), true)

            let replacement = ConstNumValue()
            expr.constNumValue = replacement
            @Expect(refEq(expr.GetConstNumValue().getOrThrow(), replacement), true)
            @Expect(refEq(expr.constNumValue, replacement), true)
        }
    }

    @TestCase
    func concurrentFirstHashReadPublishesOneInstance(): Unit {
        for (_ in 0..64) {
            let decl = VarDecl()
            @Assert(decl.GetHashOrNone().isNone(), true)
            let values = raceFirstRead({ => decl.hash })
            for (value in values) {
                @Assert(refEq(values[0], value), true)
            }
            values[0].sig = 77
            @Expect(values[7].sig, 77u64)
            @Expect(refEq(decl.GetHashOrNone().getOrThrow(), values[0]), true)

            let replacement = DeclHash()
            decl.hash = replacement
            @Expect(refEq(decl.GetHashOrNone().getOrThrow(), replacement), true)
            @Expect(refEq(decl.hash, replacement), true)
        }
    }

    @TestCase
    func lazyNumericStorageClonesOnlyPresentValues(): Unit {
        let source = RefExpr()
        let clone = (ASTCloner.Clone(source) as RefExpr).getOrThrow()
        @Expect(source.GetConstNumValue().isNone(), true)
        @Expect(clone.GetConstNumValue().isNone(), true)
        source.constNumValue.asInt.SetUint64(42)
        clone.CopyConstNumValueFrom(source)
        source.constNumValue.asInt.SetUint64(9)
        @Expect(clone.constNumValue.asInt.Uint64(), 42u64)
    }

    @TestCase
    func emptyASTListsUseZeroCapacityBackingArrays(): Unit {
        let decl = VarDecl()
        @Expect(decl.modifiers.capacity, 0)
        @Expect(decl.annotations.capacity, 0)
        @Expect(decl.dependencies.capacity, 0)
        @Expect(decl.GetHashOrNone().isNone(), true)
        decl.hash.sig = 77
        @Expect(decl.GetHashOrNone().getOrThrow().sig, 77u64)

        let expr = TryExpr()
        @Expect(expr.resourceSpec.capacity, 0)
        @Expect(expr.resourceSpecCommaPos.capacity, 0)
        @Expect(expr.catchPosVector.capacity, 0)
        @Expect(expr.catchLParenPosVector.capacity, 0)
        @Expect(expr.catchRParenPosVector.capacity, 0)
        @Expect(expr.catchBlocks.capacity, 0)
        @Expect(expr.catchPatterns.capacity, 0)
        @Expect(expr.handlers.capacity, 0)

        let symbol = Symbol()
        let reference = Reference()
        let ty = Ty(TypeKind.TYPE_UNIT)
        @Expect(symbol.children.capacity, 0)
        @Expect(reference.targets.capacity, 0)
        @Expect(ty.typeArgs.capacity, 0)
    }

    @TestCase
    func freshAndClonedHotNodesAllocateZeroBackingLists(): Unit {
        let qualified = QualifiedType()
        qualified.baseType = RefType("Outer")
        let call = CallExpr()
        call.desugarArgs = Some(ArrayList<Option<FuncArg>>(0))
        let member = MemberAccess()
        let receiver = RefExpr()
        receiver.isThis = true
        member.baseExpr = receiver
        let sources: Array<Node> = [RefExpr(), member, RefType(), qualified, call, VarDecl()]
        let annotationKind = Annotation().kind

        for (source in sources) {
            let clone = ASTCloner.Clone(source)
            for (node in [source, clone]) {
                for (afterClear in [false, true]) {
                    if (afterClear) { node.Clear() }
                    let _ = Walker(node).Walk()
                    let _ = node.Children()
                    let _ = node.ToString()
                    @Expect(node.GetTargets().isEmpty(), true)
                    if (let Some(expr) <- (node as Expr)) {
                        @Expect(expr.GetConstNumValue().isNone(), true)
                    }
                    if (let Some(nameRef) <- (node as NameReferenceExpr)) {
                        @Expect(nameRef.HasTypeArguments(), false)
                        @Expect(nameRef.HasInstantiationTypes(), false)
                    }
                    match (node) {
                        case expr: RefExpr =>
                            @Expect(expr.ref.HasTargets(), false)
                        case access: MemberAccess =>
                            @Expect(access.HasTargets(), false)
                            @Expect(access.HasFoundUpperBoundMap(), false)
                            let base = (access.baseExpr.getOrThrow() as RefExpr).getOrThrow()
                            @Expect(base.HasTypeArguments(), false)
                            @Expect(base.HasInstantiationTypes(), false)
                            @Expect(base.ref.HasTargets(), false)
                        case refType: RefType =>
                            @Expect(refType.HasTypeArguments(), false)
                            @Expect(refType.ref.HasTargets(), false)
                        case qualifiedType: QualifiedType =>
                            @Expect(qualifiedType.HasTypeArguments(), false)
                        case callExpr: CallExpr =>
                            @Expect(callExpr.HasDefaultArgs(), false)
                        case decl: VarDecl =>
                            @Expect(decl.HasAnno(annotationKind), false)
                            @Expect(decl.HasModifiers(), false)
                            @Expect(decl.HasAnnotations(), false)
                            @Expect(decl.HasDependencies(), false)
                            @Expect(decl.GetHashOrNone().isNone(), true)
                        case _ => ()
                    }
                }
            }
        }
    }

    @TestCase
    func concurrentFirstLazyListReadPublishesSingleList(): Unit {
        for (_ in 0..64) {
            let expr = RefExpr()
            let decl = VarDecl()
            let member = MemberAccess()
            let next = Barrier(8)
            let values = raceFirstRead({ =>
                let typeArgs = expr.typeArguments
                next.wait()
                let instTypes = expr.instantiationTypes
                next.wait()
                let annotations = decl.annotations
                next.wait()
                let modifiers = decl.modifiers
                next.wait()
                let bounds = member.foundUpperBoundMap
                next.wait()
                let number = expr.constNumValue
                next.wait()
                let hash = decl.hash
                next.wait()
                let targets = expr.ref.targets
                (typeArgs, instTypes, annotations, modifiers, bounds, number, hash, targets)
            })
            let first = values[0]
            for (value in values) {
                @Expect(refEq(first[0], value[0]), true)
                @Expect(refEq(first[1], value[1]), true)
                @Expect(refEq(first[2], value[2]), true)
                @Expect(refEq(first[3], value[3]), true)
                @Expect(refEq(first[4], value[4]), true)
                @Expect(refEq(first[5], value[5]), true)
                @Expect(refEq(first[6], value[6]), true)
                @Expect(refEq(first[7], value[7]), true)
            }
            @Expect(refEq(expr.instTys, first[1]), true)
        }
    }

    @TestCase
    func clearingInstantiationTypesResetsBackingAndEmptiesViews(): Unit {
        let refExpr = RefExpr()
        let empty = refExpr.instantiationTypes
        refExpr.ClearInstantiationTypes()
        @Expect(refExpr.HasInstantiationTypes(), false)
        let populated = refExpr.instTys
        @Expect(refEq(empty, populated), false)
        populated.add(Ty.GetInitialTy())
        refExpr.Clear()
        @Expect(refExpr.GetInstantiationTypesOrNone().isNone(), true)
        @Expect(populated.isEmpty(), true)
        @Expect(refEq(populated, refExpr.instantiationTypes), false)
    }

    @TestCase
    func clearingReferenceTargetsDropsBackingAndEmptiesViews(): Unit {
        let member = MemberAccess()
        let memberTargets = member.targets
        let target = FuncDecl()
        memberTargets.add(None)
        memberTargets.add(Some(target))
        let listed = member.GetTargets()
        @Assert(listed.size, 2)
        @Expect(listed[0].isNone(), true)
        @Expect(refEq(listed[1].getOrThrow(), target), true)
        member.Clear()
        @Expect(memberTargets.isEmpty(), true)
        @Expect(member.HasTargets(), false)
        @Expect(member.GetTargets().isEmpty(), true)

        let refType = RefType()
        let referenceTargets = refType.ref.targets
        referenceTargets.add(Some(target))
        @Expect(refEq(refType.GetTargets()[0].getOrThrow(), target), true)
        refType.Clear()
        @Expect(referenceTargets.isEmpty(), true)
        @Expect(refType.ref.HasTargets(), false)
        @Expect(refType.GetTargets().isEmpty(), true)
    }

    @TestCase
    func memberUpperBoundsCloneInOrderAndClearViews(): Unit {
        let member = MemberAccess()
        let target = FuncDecl()
        let first = PrimitiveTy(TypeKind.TYPE_INT32)
        let second = PrimitiveTy(TypeKind.TYPE_INT64)
        let original = member.foundUpperBoundMap
        original.add((target, ArrayList<Ty>([first])))
        original.add((target, ArrayList<Ty>([second])))
        let clone = (ASTCloner.Clone(member) as MemberAccess).getOrThrow()
        let cloned = clone.GetFoundUpperBoundMapOrNone().getOrThrow()
        @Assert(cloned.size, 2)
        @Expect(refEq(cloned[0][0], target) && refEq(cloned[1][0], target))
        @Expect(refEq(cloned[0][1][0], first))
        @Expect(refEq(cloned[1][1][0], second))
        member.Clear()
        @Expect(member.HasFoundUpperBoundMap(), false)
        @Expect(original.isEmpty(), true)
        @Expect(cloned.size, 2)
    }

    @TestCase
    func declarationCollectionsKeepSyntaxOnClearAndReleaseOnRequest(): Unit {
        let decl = VarDecl()
        let annotations = decl.annotations
        let modifiers = decl.modifiers
        let dependencies = decl.dependencies
        let annotation = Annotation()
        annotations.add(annotation)
        modifiers.add(Modifier(TokenKind.PUBLIC, INVALID_POSITION))
        let dependency = VarDecl()
        dependencies.add(Some(dependency))
        let clone = (ASTCloner.Clone(decl) as VarDecl).getOrThrow()
        @Expect(clone.HasAnno(annotation.kind), true)
        @Expect(refEq(clone.annotations[0], annotation), false)
        @Expect(clone.GetModifiersOrNone().getOrThrow().size, 1)
        @Expect(refEq(clone.GetDependenciesOrNone().getOrThrow()[0].getOrThrow(), dependency), true)
        decl.Clear()
        @Expect(decl.HasAnno(annotation.kind), true)
        @Expect(modifiers.size, 1)
        @Expect(dependencies.size, 1)
        decl.ClearAnnotations()
        decl.ClearModifiers()
        decl.ClearDependencies()
        @Expect(annotations.isEmpty(), true)
        @Expect(modifiers.isEmpty(), true)
        @Expect(dependencies.isEmpty(), true)
        @Expect(decl.HasAnnotations(), false)
        @Expect(decl.HasModifiers(), false)
        @Expect(decl.HasDependencies(), false)
    }

    @TestCase
    func clonedDeclHashCopiesByValueWithoutAliasing(): Unit {
        let src = VarDecl()
        src.hash.instVar = 1
        src.hash.virt = 2
        src.hash.sig = 42
        src.hash.srcUse = 3
        src.hash.bodyHash = 4
        src.hash.gvid = 5
        let dst = (ASTCloner.Clone(src) as VarDecl).getOrThrow()
        @Expect(dst.hash.instVar, 1u64)
        @Expect(dst.hash.virt, 2u64)
        @Expect(dst.hash.sig, 42u64)
        @Expect(dst.hash.srcUse, 3u64)
        @Expect(dst.hash.bodyHash, 4u64)
        @Expect(dst.hash.gvid, 5i64)
        src.hash.sig = 99
        @Expect(dst.hash.sig, 42u64)
        @Expect(refEq(src.hash, dst.hash), false)

        let src2 = VarDecl()
        let dst2 = (ASTCloner.Clone(src2) as VarDecl).getOrThrow()
        @Expect(src2.GetHashOrNone().isNone(), true)
        @Expect(dst2.GetHashOrNone().isNone(), true)
        src2.hash.sig = 42
        @Expect(dst2.hash.sig, 0u64)
        @Expect(refEq(src2.hash, dst2.hash), false)
    }

    @TestCase
    func hasNonEmptyHelpersDistinguishEmptyBackingFromPopulated(): Unit {
        let reference = Reference()
        let member = MemberAccess()
        @Expect(reference.HasNonEmptyTargets(), false)
        @Expect(member.HasNonEmptyTargets(), false)
        @Expect(reference.HasTargets(), false)
        @Expect(member.HasTargets(), false)

        let referenceTargets = reference.targets
        let memberTargets = member.targets
        @Expect(reference.HasTargets(), true)
        @Expect(member.HasTargets(), true)
        @Expect(reference.HasNonEmptyTargets(), false)
        @Expect(member.HasNonEmptyTargets(), false)

        referenceTargets.add(Some(VarDecl()))
        memberTargets.add(Some(FuncDecl()))
        @Expect(reference.HasNonEmptyTargets(), true)
        @Expect(member.HasNonEmptyTargets(), true)
    }

    @TestCase
    func defaultArgumentClonePreservesDesugaredIdentity(): Unit {
        let call = CallExpr()
        let defaultArg = FuncArg()
        let original = call.defaultArgs
        original.add(defaultArg)
        let desugared = ArrayList<Option<FuncArg>>(0)
        desugared.add(Some(defaultArg))
        call.desugarArgs = Some(desugared)
        let clone = (ASTCloner.Clone(call) as CallExpr).getOrThrow()
        let cloned = clone.GetDefaultArgsOrNone().getOrThrow()[0]
        @Expect(refEq(cloned, defaultArg), false)
        @Expect(refEq(cloned, clone.desugarArgs.getOrThrow()[0].getOrThrow()), true)
        call.ClearDefaultArgs()
        @Expect(call.HasDefaultArgs(), false)
        @Expect(original.isEmpty(), true)
    }

    @TestCase
    func typeArgumentClearDropsEachBackingAndEmptiesViews(): Unit {
        let expr = RefExpr()
        let refType = RefType()
        let qualified = QualifiedType()
        let arg = PrimitiveType("Int64")
        let lists = [expr.typeArguments, refType.typeArguments, qualified.typeArguments]
        for (list in lists) { list.add(arg) }
        let nodes: Array<Node> = [expr, refType, qualified]
        for (node in nodes) {
            let child = node.Children()[0]
            @Expect(refEq(child, arg), true)
        }
        expr.ClearTypeArguments()
        refType.ClearTypeArguments()
        qualified.ClearTypeArguments()
        @Expect(expr.HasTypeArguments(), false)
        @Expect(refType.HasTypeArguments(), false)
        @Expect(qualified.HasTypeArguments(), false)
        for (list in lists) { @Expect(list.isEmpty(), true) }
    }

    @TestCase
    func tyAggregateFlagsMatchDeepAndMutableTypes(): Unit {
        let intTy = PrimitiveTy(TypeKind.TYPE_INT64)
        let idealInt = PrimitiveTy(TypeKind.TYPE_IDEAL_INT)
        let idealFloat = PrimitiveTy(TypeKind.TYPE_IDEAL_FLOAT)
        let quest = QuestTy()
        let inter = IntersectionTy([intTy, PrimitiveTy(TypeKind.TYPE_BOOLEAN)])

        @Expect(!intTy.HasIdealTy() && !intTy.HasQuestTy() && !intTy.HasIntersectionTy())
        @Expect(idealInt.HasIdealTy() && !idealInt.HasQuestTy() && !idealInt.HasIntersectionTy())
        @Expect(idealFloat.HasIdealTy() && !idealFloat.HasQuestTy() && !idealFloat.HasIntersectionTy())
        @Expect(!quest.HasIdealTy() && quest.HasQuestTy() && !quest.HasIntersectionTy())
        @Expect(!inter.HasIdealTy() && !inter.HasQuestTy() && inter.HasIntersectionTy())

        let arrIdeal = ArrayTy(idealInt, 1)
        let varrQuest = VArrayTy(quest, 4)
        let ptrInter = PointerTy(inter)
        let tup = TupleTy([arrIdeal, varrQuest, ptrInter])
        @Expect(tup.HasIdealTy() && tup.HasQuestTy() && tup.HasIntersectionTy())

        let unionIdeal = UnionTy([intTy, idealFloat])
        @Expect(unionIdeal.HasIdealTy() && !unionIdeal.HasQuestTy() && !unionIdeal.HasIntersectionTy())

        let cls = ClassTy("Box", ClassDecl(), [quest])
        @Expect(!cls.HasIdealTy() && cls.HasQuestTy() && !cls.HasIntersectionTy())

        // FuncTy.retTy mutation refreshes O(1) aggregate flags immediately.
        let fn = FuncTy([intTy], idealInt)
        @Expect(fn.HasIdealTy() && !fn.HasQuestTy() && !fn.HasIntersectionTy())
        fn.retTy = quest
        @Expect(!fn.HasIdealTy() && fn.HasQuestTy() && !fn.HasIntersectionTy())
        fn.retTy = intTy
        @Expect(!fn.HasIdealTy() && !fn.HasQuestTy() && !fn.HasIntersectionTy())

        // In-place typeArgs mutation + RefreshAggregateFlags updates flags cleanly,
        // and parent Ty holding the mutated child must NOT report stale true.
        let mutableChild = ArrayTy(idealInt, 1)
        let parentOfMutable = TupleTy([mutableChild, intTy])
        @Expect(mutableChild.HasIdealTy() && parentOfMutable.HasIdealTy())
        mutableChild.typeArgs[0] = intTy
        mutableChild.RefreshAggregateFlags()
        @Expect(!mutableChild.HasIdealTy())
        @Expect(!parentOfMutable.HasIdealTy())
    }

    @TestCase
    func astTypeValidatorFastPathReportsExactRangeAndUnresolvedTypes(): Unit {
        let pkg = Package("validatorFastPath")
        let file = File()
        let validDecl = VarDecl()
        validDecl.SetTy(PrimitiveTy(TypeKind.TYPE_INT64))
        validDecl.begin = Position(1, 1, 1)
        validDecl.end = Position(1, 1, 10)
        file.decls.add(validDecl)
        pkg.files.add(file)
        @Expect(ValidateUsedNodes(pkg))

        // Add a desugared zero-pos child with unresolved ideal type; validator must catch it.
        let badExpr = RefExpr()
        badExpr.SetTy(TupleTy([PrimitiveTy(TypeKind.TYPE_IDEAL_INT)]))
        validDecl.initializer = Some(badExpr)
        let validator = ASTTypeValidator()
        @Expect(!validator.Validate(pkg))
        @Expect(refEq(validator.firstInvalid.getOrThrow(), badExpr))
    }
}
