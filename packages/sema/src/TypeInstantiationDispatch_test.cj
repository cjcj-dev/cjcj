package cjcj::sema

import std.collection.ArrayList
import cjcj::ast.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class TypeInstantiationDispatchTest {
    @TestCase
    func repeatedExtensionBindingsMustAgreeAcrossNestedArguments(): Unit {
        let tm = TypeManager()
        let param = GenericParamDecl()
        let t = tm.GetGenericsTy(param)
        param.SetTy(t)
        let generic = Generic()
        generic.typeParameters.add(param)
        let extension = ExtendDecl()
        extension.generic = generic
        let pair = StructDecl()
        let receiver = RefType()
        extension.extendedType = receiver
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        for (nested in [false, true]) {
            let wrap: (Ty) -> Ty = { ty => if (nested) { tm.GetTupleTy([ty, boolean]) } else { ty } }
            let pattern = tm.GetStructTy(pair, [t, wrap(t)])
            receiver.SetTy(pattern)
            extension.SetTy(pattern)
            let mismatch = tm.GetStructTy(pair, [integer, wrap(boolean)])
            @Expect(GenerateTypeMapping(extension, mismatch.typeArgs).IsEmpty())
            @Expect(GenerateTypeMappingByTy(pattern, mismatch).IsEmpty())
            @Expect(!tm.CheckExtendWithConstraint(mismatch, extension))
            let valid = tm.GetStructTy(pair, [integer, wrap(integer)])
            @Expect(refEq(GenerateTypeMapping(extension, valid.typeArgs).Get(t).getOrThrow(), integer))
            @Expect(tm.CheckExtendWithConstraint(valid, extension))
            let equivalent = tm.GetStructTy(pair, [ArrayTy(integer, 2u64), wrap(ArrayTy(integer, 2u64))])
            @Expect(tm.CheckExtendWithConstraint(equivalent, extension))
        }
    }

    @TestCase
    func recursiveStructuralSubstitutionPreservesConfiguration(): Unit {
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let mapping = TypeSubst([(t, integer)])
        let cfg = FuncTyConfig()
        cfg.isC = true
        cfg.isClosureTy = true
        cfg.hasVariableLenArg = true
        cfg.noCast = true
        let tuple = tm.GetTupleTy([t, integer], isClosureTy: true)
        let fn = tm.GetFunctionTy([tm.GetPointerTy(t), tuple], tm.GetVArrayTy(t, 7), cfg: cfg)
        let expected = tm.GetFunctionTy([tm.GetPointerTy(integer),
            tm.GetTupleTy([integer, integer], isClosureTy: true)], tm.GetVArrayTy(integer, 7), cfg: cfg)
        let actual = tm.GetInstantiatedTy(fn, mapping)
        println("TYPE_DISPATCH_ASSERT recursive_substitution")
        @Expect(refEq(actual, expected))
        @Expect(!refEq(actual, fn))
        let arrayMapping = TypeSubst([(t, tm.GetArrayTy(integer, 3u64))])
        @Expect(refEq(tm.GetInstantiatedTy(tm.GetArrayTy(t, 2u64), arrayMapping),
            tm.GetArrayTy(integer, 5u64)))
    }

    @TestCase
    func nominalFamiliesPreserveDeclarationAndSpecificSubclass(): Unit {
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let mapping = TypeSubst([(t, integer)])
        let cd = ClassDecl()
        let id = InterfaceDecl()
        let sd = StructDecl()
        let ed = EnumDecl()
        let ad = TypeAliasDecl()
        @Expect(refEq(tm.GetInstantiatedTy(tm.GetClassTy(cd, [t]), mapping), tm.GetClassTy(cd, [integer])))
        @Expect(refEq(tm.GetInstantiatedTy(tm.GetClassThisTy(cd, [t]), mapping),
            tm.GetClassThisTy(cd, [integer])))
        @Expect(refEq(tm.GetInstantiatedTy(tm.GetInterfaceTy(id, [t]), mapping),
            tm.GetInterfaceTy(id, [integer])))
        @Expect(refEq(tm.GetInstantiatedTy(tm.GetStructTy(sd, [t]), mapping), tm.GetStructTy(sd, [integer])))
        @Expect(refEq(tm.GetInstantiatedTy(tm.GetEnumTy(ed, typeArgs: [t]), mapping),
            tm.GetEnumTy(ed, typeArgs: [integer])))
        @Expect(refEq(tm.GetInstantiatedTy(tm.GetRefEnumTy(ed, [t]), mapping), tm.GetRefEnumTy(ed, [integer])))
        @Expect(refEq(tm.GetInstantiatedTy(tm.GetTypeAliasTy(ad, [t]), mapping),
            tm.GetTypeAliasTy(ad, [integer])))
        println("TYPE_DISPATCH_ASSERT nominal_families")
    }

    @TestCase
    func setTypesSubstituteEvenWithoutHasGenericFlag(): Unit {
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let mapping = TypeSubst([(t, integer)])
        let union = tm.GetUnionTy([t, boolean])
        let intersection = tm.GetIntersectionTy([t, boolean])
        @Expect(!union.HasGeneric())
        @Expect(!intersection.HasGeneric())
        @Expect(union.MayNeedInstantiation() && intersection.MayNeedInstantiation())
        @Expect(refEq(tm.GetInstantiatedTy(union, mapping), tm.GetUnionTy([integer, boolean])))
        @Expect(refEq(tm.GetInstantiatedTy(intersection, mapping), tm.GetIntersectionTy([integer, boolean])))
        println("TYPE_DISPATCH_ASSERT set_substitution")
    }

    @TestCase
    func closedFunctionKeepsIdentityWhileNestedSetStillSubstitutes(): Unit {
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let mapping = TypeSubst([(t, integer)])
        let closed = FuncTy([integer], boolean)
        println("TYPE_DISPATCH_ASSERT closed_identity")
        @Expect(refEq(tm.GetInstantiatedTy(closed, mapping), closed))
        @Expect(!closed.MayNeedInstantiation())
        let nested = tm.GetTupleTy([tm.GetUnionTy([t, boolean])])
        @Expect(nested.MayNeedInstantiation())
        @Expect(refEq(tm.GetInstantiatedTy(nested, mapping),
            tm.GetTupleTy([tm.GetUnionTy([integer, boolean])])))
    }

    @TestCase
    func closedNestedArraysNormalizeDimensionsThroughTupleAndFunction(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let mapping = TypeSubst([(tm.GetGenericsTy(GenericParamDecl()), TypeManager.GetBoolTy())])
        let raw = ArrayTy(ArrayTy(ArrayTy(integer, 2u64), 3u64), 4u64)
        let tuple = TupleTy([raw])
        let fn = FuncTy([raw], tuple)
        @Expect(fn.MayNeedInstantiation())
        let actualFunc = (tm.GetInstantiatedTy(fn, mapping) as FuncTy).getOrThrow()
        let actualTuple = (actualFunc.retTy as TupleTy).getOrThrow()
        for (ty in [tm.GetInstantiatedTy(raw, mapping), actualFunc.paramTys[0], actualTuple.typeArgs[0]]) {
            let array = (ty as ArrayTy).getOrThrow()
            @Expect(array.dims, 9u64)
            @Assert(array.typeArgs.size, 1)
            @Expect(refEq(array.typeArgs[0], integer))
        }
        let normalized = tm.GetArrayTy(integer, 9u64)
        @Expect(refEq(tm.GetInstantiatedTy(normalized, mapping), normalized))
    }

    @TestCase
    func constraintGraphDistinguishesSameSpelledTyVars(): Unit {
        let tm = TypeManager()
        let first = tm.GetGenericsTy(GenericParamDecl())
        let second = tm.GetGenericsTy(GenericParamDecl())
        let unrelated = tm.GetGenericsTy(GenericParamDecl())
        let constraints = Constraint()
        let _ = constraints.GetOrCreate(first)
        constraints.GetOrCreate(second).ubs.Add(first)
        let _ = constraints.GetOrCreate(unrelated)
        let allowed = ArrayList<GenericsTy>([first, second, unrelated])
        let graph = TyVarConstraintGraph(constraints, allowed, tm)
        let leaves = graph.TopoOnce(constraints)
        @Assert(leaves.entries.size, 2)
        @Expect(SameTy(leaves.entries[0].tyVar, first))
        @Expect(SameTy(leaves.entries[1].tyVar, unrelated))
        let remaining = graph.TopoOnce(constraints)
        @Assert(remaining.entries.size, 1)
        @Expect(SameTy(remaining.entries[0].tyVar, second))
    }

    @TestCase
    func independentIdentityAndFallbackControls(): Unit {
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let mapping = TypeSubst([(t, integer)])
        @Expect(refEq(tm.GetInstantiatedTy(integer, mapping), integer))
        @Expect(refEq(tm.GetInstantiatedTy(t, TypeSubst()), t))
        let invalid = TypeManager.GetInvalidTy()
        @Expect(refEq(tm.GetInstantiatedTy(invalid, mapping), invalid))
        // Ty is open: a base Ty carrying a structural kind must still fall back
        // instead of turning the checked family cast into an unchecked cast.
        let base = Ty(TypeKind.TYPE_ARRAY)
        @Expect(refEq(tm.GetInstantiatedTy(base, mapping), base))
        println("TYPE_DISPATCH_ASSERT independent_controls")
    }
}
