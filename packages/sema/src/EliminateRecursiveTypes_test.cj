package cjcj::sema

import cjcj::ast.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class EliminateRecursiveTypesTest {
    private let tm = TypeManager()

    private func eliminate(decls: Array<Decl>): Unit {
        let pkg = Package()
        let file = File()
        pkg.files.add(file)
        for (decl in decls) { file.decls.add(decl) }
        PerformRecursiveTypesElimination(ArrayList<PackageDecl>([PackageDecl(pkg)]), tm)
    }

    private func payload(owner: EnumDecl, ty: Ty): FuncParam {
        let param = FuncParam()
        param.SetTy(ty)
        let params = FuncParamList()
        params.params.add(param)
        let body = FuncBody()
        body.paramLists.add(params)
        let ctor = FuncDecl()
        ctor.funcBody = body
        owner.constructors.add(ctor)
        return param
    }

    private func fields(owner: StructDecl, types: Array<Ty>): Unit {
        let body = StructBody()
        for (ty in types) {
            let field = VarDecl()
            field.SetTy(ty)
            body.decls.add(field)
        }
        owner.body = body
        owner.SetTy(tm.GetStructTy(owner, []))
    }

    @TestCase
    func inlineArrayRequiresElementLayoutEvenAtZeroLength(): Unit {
        for (length in [1, 0]) {
            let decl = EnumDecl()
            let ty = tm.GetEnumTy(decl)
            decl.SetTy(ty)
            let param = payload(decl, tm.GetVArrayTy(ty, length))
            eliminate([decl])
            @Expect(ty.hasCorrespondRefEnumTy)
            @Expect(refEq(param.GetTy().getOrThrow(), tm.GetVArrayTy(tm.GetRefEnumTy(decl, []), length)))
        }
    }

    @TestCase
    func catalogArrayUsesSubstitutionAndLeavesTemplateIntact(): Unit {
        let t = tm.GetGenericsTy(GenericParamDecl())
        let decl = EnumDecl()
        let template = tm.GetEnumTy(decl, typeArgs: [t])
        decl.SetTy(template)
        let array = tm.GetVArrayTy(template, 3)
        let param = payload(decl, array)
        let boolean = TypeManager.GetBoolTy()
        let concrete = tm.GetEnumTy(decl, typeArgs: [boolean])
        let catalog = MonoCatalog()
        catalog.Add(MonoItem(decl, TypeSubst([(t, boolean)]), "E", concrete, None))
        let pkg = Package()
        pkg.monoCatalog = catalog
        PerformRecursiveTypesElimination(ArrayList<PackageDecl>([PackageDecl(pkg)]), tm)
        @Expect(concrete.hasCorrespondRefEnumTy)
        @Expect(!template.hasCorrespondRefEnumTy)
        @Expect(refEq(param.GetTy().getOrThrow(), array))
    }

    @TestCase
    func arrayOfPointersDoesNotRequirePointeeLayout(): Unit {
        let decl = EnumDecl()
        let ty = tm.GetEnumTy(decl)
        decl.SetTy(ty)
        let array = tm.GetVArrayTy(tm.GetPointerTy(ty), 2)
        let param = payload(decl, array)
        eliminate([decl])
        @Expect(!ty.hasCorrespondRefEnumTy)
        @Expect(refEq(param.GetTy().getOrThrow(), array))
    }

    @TestCase
    func nestedTupleRebuildsOnlyInlineOccurrences(): Unit {
        let decl = EnumDecl()
        let ty = tm.GetEnumTy(decl)
        decl.SetTy(ty)
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let inner = tm.GetTupleTy([ty, unitTy], isClosureTy: true)
        let param = payload(decl, tm.GetTupleTy([inner, unitTy]))
        eliminate([decl])
        @Expect(ty.hasCorrespondRefEnumTy)
        let boxed = tm.GetTupleTy([tm.GetRefEnumTy(decl, []), unitTy], isClosureTy: true)
        @Expect(refEq(param.GetTy().getOrThrow(), tm.GetTupleTy([boxed, unitTy])))
        @Expect(refEq(inner.typeArgs[0], ty))
    }

    @TestCase
    func equalInDegreeUsesOriginalVertexOrder(): Unit {
        let x = StructDecl()
        let a = StructDecl()
        let b = EnumDecl()
        let c = EnumDecl()
        let bTy = tm.GetEnumTy(b)
        let cTy = tm.GetEnumTy(c)
        b.SetTy(bTy)
        c.SetTy(cTy)
        // X introduces A and B before A introduces C. Only A, B and C form a cycle.
        fields(a, [cTy])
        let aTy = a.GetTy().getOrThrow()
        fields(x, [aTy, bTy])
        let incoming = payload(c, bTy)
        let _ = payload(b, aTy)
        eliminate([x, a, c, b])
        @Expect(bTy.hasCorrespondRefEnumTy)
        @Expect(!cTy.hasCorrespondRefEnumTy)
        @Expect(incoming.GetTy().getOrThrow() is RefEnumTy)
    }
}
