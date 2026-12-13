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
        let f = TranslationFixture("dispatch")
        let types = f.types
        let parentDef = f.Nominal(CustomDefKind.TYPE_CLASS, "ParentReader")
        let childDef = f.Nominal(CustomDefKind.TYPE_CLASS, "DefaultReader")
        let parentTy = types.ReadDefinition(parentDef).typeId
        let childId = types.ReadDefinition(childDef).typeId
        let parent = f.Reader(parentDef, "_CNparentRead", "read")
        f.Reader(childDef, "_CNchildRead", "read")
        let iface = AstInterfaceDecl()
        iface.identifier = SrcIdentifier("ParentReader")
        let decl = AstFuncDecl()
        decl.identifier = SrcIdentifier("read")
        decl.outerDecl = iface
        let astInt = AstPrimitiveTy(AstTypeKind.TYPE_INT64)
        decl.SetTy(AstFuncTy(Array<AstTy>(1, repeat: astInt), astInt))
        let table = FaithfulAST2CHIRNodeMap()
        let host = f.Declare("_CNhost", types.GetFuncTy([], types.GetUnitTy()), source: "host")
        table.Set(decl, ArenaDeclRef.Func(parent))
        let (translator, emit, block) = TestInitializerTranslator(f.pkg, ArenaCHIRType(types), table, host)
        let ty = types.GetInt64Ty()
        let caller = emit.CreateIntConstant(ty, 1, block)
        let info = FaithfulInstCalleeInfo(parentTy, childId, ArrayList<ChirTypeId>([childId, ty]),
            ty, ArrayList<ChirTypeId>(), true, decl)
        let call = translator.GenerateInvokeCallContext(info, caller, ArrayList<IrVal>())
        let invoke = emit.CreateInvoke(ty, call, block)
        let id = emit.body.ReadValue(emit.body.Operand(emit.DefExpr(invoke), 0)).meta
        let observed = types.ReadString(types.ReadFunction(id).name)
        @Expect(observed, "@_CNparentRead")
    }
}
