package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncTy as AstFuncTy
import cjcj::ast.InterfaceDecl as AstInterfaceDecl
import cjcj::ast.PrimitiveTy as AstPrimitiveTy
import cjcj::ast.SrcIdentifier
import cjcj::ast.Ty as AstTy
import cjcj::ast.TypeKind as AstTypeKind

@Test
public class InvokeOriginalCalleeTest {
    @TestCase
    public func VirtualCalleeIsOriginalDecl(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let int64 = context.GetInt64Ty()
        let parentDef = builder.CreateClassDef("dispatch", "ParentReader")
        let parentTy = context.GetClassTy(parentDef, ArrayList<Type>())
        parentDef.SetType(parentTy)
        let childDef = builder.CreateClassDef("dispatch", "DefaultReader")
        let childTy = context.GetClassTy(childDef, ArrayList<Type>())
        childDef.SetType(childTy)
        let parent = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([parentTy, int64]), int64),
            "_CNparentRead", srcCodeIdentifier: "read", packageName: "dispatch")
        parent.SetOuterDeclaredOrExtendedDef(parentDef)
        parentDef.AddMethod(parent)
        let child = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([childTy, int64]), int64),
            "_CNchildRead", srcCodeIdentifier: "read", packageName: "dispatch")
        child.SetOuterDeclaredOrExtendedDef(childDef)
        childDef.AddMethod(child)
        let iface = AstInterfaceDecl()
        iface.identifier = SrcIdentifier("ParentReader")
        let decl = AstFuncDecl()
        decl.identifier = SrcIdentifier("read")
        decl.outerDecl = iface
        let astInt = AstPrimitiveTy(AstTypeKind.TYPE_INT64)
        decl.SetTy(AstFuncTy(Array<AstTy>(1, repeat: astInt), astInt))
        let table = FaithfulAST2CHIRNodeMap()
        let host = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy()),
            "_CNhost", srcCodeIdentifier: "host", packageName: "dispatch")
        let types = ChirTypeArena()
        table.Set(decl, ArenaDeclRef.Func(types.ImportFunctionDecl(parent)))
        types.ImportFunctionDecl(child)
        let (translator, emit, block) = TestInitializerTranslator(ChirArenaPackage(types), ArenaCHIRType(types),
            table, types.ImportFunctionDecl(host))
        let ty = types.GetInt64Ty()
        let caller = emit.CreateIntConstant(ty, 1, block)
        let childId = types.ImportType(childTy)
        let info = FaithfulInstCalleeInfo(types.ImportType(parentTy), childId, ArrayList<ChirTypeId>([childId, ty]),
            ty, ArrayList<ChirTypeId>(), true, decl)
        let call = translator.GenerateInvokeCallContext(info, caller, ArrayList<IrVal>())
        let invoke = emit.CreateInvoke(ty, call, block)
        let id = emit.body.ReadValue(emit.body.Operand(emit.DefExpr(invoke), 0)).meta
        let observed = types.ReadString(types.ReadFunction(id).name)
        @Expect(observed, "@_CNparentRead")
    }
}
