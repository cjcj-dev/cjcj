package cjcj::chir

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
    public func VirtualParentUsesTypedReceiverForModalGeneric(): Unit {
        CheckVirtualParentForModalGeneric(false)
    }

    @TestCase
    public func VirtualParentUsesInheritedReceiverForModalGeneric(): Unit {
        CheckVirtualParentForModalGeneric(true)
    }

    private func CheckVirtualParentForModalGeneric(inherited: Bool): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let unit = context.GetUnitTy()
        let owner = builder.CreateClassDef("dispatch", "Equal", isClass: false)
        owner.EnableAttr(Attribute.GENERIC)
        let formal = context.GetGenericTy("Equal.T", "T")
        let declaration = context.GetClassTy(owner, ArrayList<Type>([formal]))
        owner.AddGenericTypeParam(formal)
        owner.SetType(declaration)
        let maybe = ModalInfo(CHIRMode.MAYBE)
        let methodType = context.GetFuncTy(ArrayList<Type>([
            context.GetRefTy(context.WithModal(declaration, maybe)), context.WithModal(formal, maybe)]), unit)
        let method = builder.CreateFunction(methodType, "_CNEqual", srcCodeIdentifier: "equal",
            packageName: "dispatch")
        method.SetOuterDeclaredOrExtendedDef(owner)
        owner.AddMethod(method)

        let actual = context.GetGenericTy("Array.T", "T")
        let modalActual = context.GetGenericTy("Array.T", "T", modal: maybe)
        let instantiated = context.GetClassTy(owner, ArrayList<Type>([actual]))
        let receiverClass = if (inherited) {
            let child = builder.CreateClassDef("dispatch", "Equatable", isClass: false)
            child.EnableAttr(Attribute.GENERIC)
            let childFormal = context.GetGenericTy("Equatable.T", "T")
            child.AddGenericTypeParam(childFormal)
            child.SetType(context.GetClassTy(child, ArrayList<Type>([childFormal])))
            child.AddImplementedInterfaceTy(context.GetClassTy(owner, ArrayList<Type>([childFormal])))
            context.GetClassTy(child, ArrayList<Type>([actual]), modal: maybe)
        } else {
            instantiated
        }
        let receiver = context.GetRefTy(receiverClass)
        let callerType = context.GetFuncTy(ArrayList<Type>([receiver, actual]), unit)
        let caller = builder.CreateFunction(callerType, "_CNcaller", packageName: "dispatch")
        let group = builder.CreateBlockGroup(caller)
        caller.InitBody(group)
        let block = builder.CreateBlock(group)
        group.SetEntryBlock(block)
        let object = builder.CreateParameter(receiver, INVALID_LOCATION, caller)
        let arg = builder.CreateParameter(actual, INVALID_LOCATION, caller)
        let call = InvokeCallContext(method, object,
            FuncCallContext(args: ArrayList<Value>([arg]), thisType: Some(modalActual)))
        let invoke = builder.CreateInvoke(unit, call, block)
        block.AppendExpression(invoke)
        let parent = invoke.GetInstSrcParentCustomTypeOfMethod(builder)
        @Expect(parent.GetClassDef().nodeId, owner.nodeId)
        let args = parent.GetTypeArgs()
        @Assert(args.size, 1)
        @Expect(args[0].GetDataType(builder).IsEqual(actual))
    }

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
        table.Set(decl, parent)
        let translator = InitializerTranslator(builder, CHIRType(builder, CHIRTypeCache()), table,
            deserializedVals: HashMap<String, Value>())
        let host = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy()),
            "_CNhost", srcCodeIdentifier: "host", packageName: "dispatch")
        let body = builder.CreateBlockGroup(host)
        host.InitBody(body)
        let block = builder.CreateBlock(body)
        body.SetEntryBlock(block)
        translator.SetCurrentBlock(block)
        let callerExpr = builder.CreateConstant(int64, IntLiteral(1), block)
        block.AppendExpression(callerExpr)
        let info = FaithfulInstCalleeInfo(parentTy, childTy, ArrayList<Type>([childTy, int64]), int64,
            ArrayList<Type>(), true, decl)
        let call = translator.GenerateInvokeCallContext(info, callerExpr.GetResult().getOrThrow(),
            ArrayList<Value>())
        let invoke = builder.CreateInvoke(int64, call, block)
        block.AppendExpression(invoke)
        let observed = invoke.GetCallee().GetIdentifier()
        println("INVOKE_ORIGINAL_CALLEE expected=@_CNparentRead observed=${observed} child=@_CNchildRead")
        @Expect(observed, "@_CNparentRead")
    }
}
