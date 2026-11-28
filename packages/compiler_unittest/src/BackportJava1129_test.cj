package cjcj::compiler_unittest

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::frontend.{DiagnosticEngine, ImportManager}
import cjcj::mangle.BaseMangler
import cjcj::option.GlobalOptions
import cjcj::sema.TypeManager
import cjcj::sema.NativeFFI.{InteropLibBridge, Utils, WithinFile}
import cjcj::sema.NativeFFI.Java.*
import cjcj::utils.JAVA_REF_FIELD_NAME

// Supply just the declarations the lowering reads. The tests inspect the actual
// generated AST without loading a JVM or depending on an installed Java package.
private class JavaArrayFixture {
    public let file = CreateFile("array_test.cj")
    public let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
    public let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT32)
    public let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
    public let byteTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT8)
    public let objectTy: Ty
    public let factory: ASTFactory
    private let tm = TypeManager()

    public init(diag: DiagnosticEngine, checked: Bool, installIntSetter: Bool) {
        let cfg = FuncTyConfig()
        cfg.isC = true
        let iface = StructDecl()
        iface.identifier = Identifier("JNINativeInterface_")
        let ifaceBody = StructBody()
        iface.body = Some(ifaceBody)
        let ifaceTy = tm.GetStructTy(iface, [])
        iface.SetTy(ifaceTy)
        let envTy = tm.GetPointerTy(tm.GetPointerTy(ifaceTy))
        let jobject = tm.GetPointerTy(unitTy)
        let intArgs: Array<Ty> = [envTy, jobject, intTy, intTy, tm.GetPointerTy(intTy)]
        ifaceBody.decls.add(NativeMember("GetIntArrayRegion", tm.GetFunctionTy(intArgs, unitTy, cfg: cfg)))
        if (installIntSetter) {
            ifaceBody.decls.add(NativeMember("SetIntArrayRegion", tm.GetFunctionTy(intArgs, unitTy, cfg: cfg)))
        }
        let boolArgs: Array<Ty> = [envTy, jobject, intTy, intTy, tm.GetPointerTy(byteTy)]
        ifaceBody.decls.add(NativeMember("GetBooleanArrayRegion", tm.GetFunctionTy(boolArgs, unitTy, cfg: cfg)))
        ifaceBody.decls.add(NativeMember("SetBooleanArrayRegion", tm.GetFunctionTy(boolArgs, unitTy, cfg: cfg)))
        ifaceBody.decls.add(NativeMember("SetObjectArrayElement",
            tm.GetFunctionTy([envTy, jobject, intTy, jobject], unitTy, cfg: cfg)))

        let entity = StructDecl()
        entity.identifier = Identifier("Java_CFFI_JavaEntity")
        let entityBody = StructBody()
        entity.body = Some(entityBody)
        entityBody.decls.add(CreateFuncDecl("asJObject", None, Some(tm.GetFunctionTy([], jobject))))
        let entityTy = tm.GetStructTy(entity, [])
        entity.SetTy(entityTy)

        let objc = ClassDecl()
        objc.identifier = Identifier("JObject")
        objc.fullPackageName = "java.lang"
        objc.EnableAttr(Attribute.JAVA_FOREIGN)
        let objcBody = ClassBody()
        objc.body = Some(objcBody)
        objcBody.decls.add(NativeMember(JAVA_REF_FIELD_NAME, entityTy))
        objectTy = tm.GetClassTy(objc, [])
        objc.SetTy(objectTy)

        let core = FixturePackage("std.core", [CreateFuncDecl("readPointer", None,
            Some(tm.GetFunctionTy([], unitTy)))])
        let internals = ArrayList<Decl>([entity,
            CreateFuncDecl("Java_CFFI_get_env", None, Some(tm.GetFunctionTy([], envTy))),
            CreateFuncDecl("handlePendingException", None, Some(tm.GetFunctionTy([envTy], unitTy)))])
        if (checked) {
            internals.add(CreateFuncDecl("checkException", None, Some(tm.GetFunctionTy([envTy], boolTy))))
        }
        let lib = FixturePackage("java.internal", internals.toArray())
        let opts = GlobalOptions()
        opts.implicitPrelude = false
        let imports = ImportManager(diag, tm, opts)
        @Assert(imports.BuildIndex(".", opts, ArrayList<Package>([core, lib])))
        let utils = Utils(imports, tm, lib)
        let ilib = InteropLibBridge(imports, tm, imports.GetDiagnosticEngine(), utils)
        let jni = JniBridge(tm, imports, BaseMangler(), utils, None, None, Some(iface))
        factory = ASTFactory(tm, ilib, jni, JClassCache(imports, tm, ilib), JMethodIdCache(imports, tm, ilib),
            JFieldIdCache(imports, tm, ilib))
    }

    public func Arg(name: String, ty: Ty): RefExpr {
        let decl = NativeMember(name, ty)
        return WithinFile<RefExpr>(CreateRefExpr(decl), file)
    }

    public func Gen(ty: Ty, value: Option<Expr>): Option<Block> {
        let receiver = Arg("receiver", objectTy)
        let index = Arg("index", intTy)
        return factory.CreateArrayAccess(file, receiver, index, value, ty, receiver.GetTarget().getOrThrow())
    }
}

private func NativeMember(name: String, ty: Ty): VarDecl {
    let member = CreateVarDecl(name)
    member.SetTy(ty)
    return member
}

private func FixturePackage(name: String, members: Array<Decl>): Package {
    let pkg = CreatePackage(name)
    let file = CreateFile(name + ".cj")
    file.curPackage = Some(pkg)
    pkg.files.add(file)
    for (decl in members) {
        decl.fullPackageName = name
        decl.curFile = Some(file)
        file.decls.add(decl)
    }
    return pkg
}

private func FindJniArrayCall(block: Block): CallExpr {
    for (node in block.body) {
        if (let Some(call) <- (node as CallExpr)) {
            if (call.callKind == CallKind.CALL_FUNCTION_PTR) {
                return call
            }
        }
    }
    throw IllegalStateException("missing JNI function pointer call")
}

private func ArrayCallName(call: CallExpr): String {
    let member = (call.baseFunc.getOrThrow() as MemberAccess).getOrThrow()
    return member.GetTarget().getOrThrow().identifier.Val()
}

private func NamedTarget(expr: Expr): String {
    return (expr as RefExpr).getOrThrow().GetTarget().getOrThrow().identifier.Val()
}

@Test
class BackportJava1129 {
    @TestCase
    func PrimitiveSetterUsesTypedRegionInEvaluationOrder(): Unit {
        try (diag = DiagnosticEngine()) {
            let fixture = JavaArrayFixture(diag, true, true)
            let lowered = fixture.Gen(fixture.intTy, Some(fixture.Arg("rhs", fixture.intTy)))
            @Assert(lowered.isSome())
            let block = lowered.getOrThrow()
            let call = FindJniArrayCall(block)
            @Expect(ArrayCallName(call), "SetIntArrayRegion")
            @Assert(call.args.size, 5)
            @Expect((call.args[3].expr.getOrThrow() as LitConstExpr).getOrThrow().stringValue, "1")
            @Expect(call.args[4].withInout)
            @Expect(call.args[4].GetTy().getOrThrow().typeArgs[0].kind, TypeKind.TYPE_INT32)
            @Assert(block.body.size, 6)
            let index = (block.body[2] as VarDecl).getOrThrow()
            let rhs = (block.body[3] as VarDecl).getOrThrow()
            @Expect(NamedTarget(index.initializer.getOrThrow()), "index")
            @Expect(NamedTarget(rhs.initializer.getOrThrow()), "rhs")
            for (i in 1..3) {
                let temp = (block.body[i] as VarDecl).getOrThrow()
                @Expect(call.args[i].expr.getOrThrow().GetTarget().getOrThrow().objectId, temp.objectId)
            }
            @Expect(call.args[4].expr.getOrThrow().GetTarget().getOrThrow().objectId, rhs.objectId)
            let guarded = (block.body[5] as IfExpr).getOrThrow()
            let check = (guarded.condExpr.getOrThrow() as CallExpr).getOrThrow()
            @Expect(check.resolvedFunction.getOrThrow().identifier.Val(), "checkException")
            let handler = (guarded.thenBody.getOrThrow().body[0] as CallExpr).getOrThrow()
            @Expect(handler.resolvedFunction.getOrThrow().identifier.Val(), "handlePendingException")
        }
    }

    @TestCase
    func BoolAndObjectDispatchAndMissingSetterControls(): Unit {
        try (diag = DiagnosticEngine()) {
            let fixture = JavaArrayFixture(diag, false, false)
            let get = fixture.Gen(fixture.intTy, None).getOrThrow()
            @Expect(ArrayCallName(FindJniArrayCall(get)), "GetIntArrayRegion")
            let handler = (get.body[3] as CallExpr).getOrThrow()
            @Expect(handler.resolvedFunction.getOrThrow().identifier.Val(), "handlePendingException")
            @Expect(fixture.Gen(fixture.intTy, Some(fixture.Arg("rhs", fixture.intTy))).isNone())
            let boolGet = fixture.Gen(fixture.boolTy, None).getOrThrow()
            @Expect(ArrayCallName(FindJniArrayCall(boolGet)), "GetBooleanArrayRegion")
            @Expect((boolGet.body[boolGet.body.size - 1] as BinaryExpr).isSome())
            let boolSet = fixture.Gen(fixture.boolTy, Some(fixture.Arg("rhs", fixture.boolTy))).getOrThrow()
            @Expect(ArrayCallName(FindJniArrayCall(boolSet)), "SetBooleanArrayRegion")
            let buffer = (boolSet.body[3] as VarDecl).getOrThrow()
            @Expect(buffer.GetTy().getOrThrow().kind, TypeKind.TYPE_UINT8)
            @Expect((buffer.initializer.getOrThrow() as IfExpr).isSome())
            let objectSet = fixture.Gen(fixture.objectTy, Some(fixture.Arg("rhs", fixture.objectTy))).getOrThrow()
            let objectCall = FindJniArrayCall(objectSet)
            @Expect(ArrayCallName(objectCall), "SetObjectArrayElement")
            @Assert(objectCall.args.size, 4)
            @Expect(!objectCall.args[3].withInout)
        }
    }
}
