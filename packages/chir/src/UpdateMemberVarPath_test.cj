package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class UpdateMemberVarPathTest {
    @TestCase
    func nestedPathUsesInstantiatedFieldAndLastInheritedMatch(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage("paths")
        let base = b.CreateClassDef("paths", "Base")
        let baseTy = c.GetClassTy(base, ArrayList<Type>())
        base.SetType(baseTy)
        base.AddInstanceVar(MemberVarInfo("value", c.GetInt64Ty()))
        let child = b.CreateClassDef("paths", "Child")
        let childTy = c.GetClassTy(child, ArrayList<Type>())
        child.SetType(childTy)
        child.SetSuperClassTy(baseTy)
        child.AddInstanceVar(MemberVarInfo("value", c.GetInt64Ty()))
        let t = c.GetGenericTy("T")
        let holder = b.CreateStructDef("paths", "Holder")
        holder.EnableAttr(Attribute.GENERIC)
        holder.AddGenericTypeParam(t)
        holder.SetType(c.GetStructTy(holder, ArrayList<Type>([t])))
        holder.AddInstanceVar(MemberVarInfo("item", t))
        let first = c.GetStructTy(holder, ArrayList<Type>([baseTy]))
        let second = c.GetStructTy(holder, ArrayList<Type>([childTy]))
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([first, second]), c.GetUnitTy()), "read")
        let body = b.CreateBlockGroup(fn)
        fn.InitBody(body)
        let block = b.CreateBlock(body)
        body.SetEntryBlock(block)
        let p = b.CreateParameter(first, DebugLocation(), fn)
        let q = b.CreateParameter(second, DebugLocation(), fn)
        let names = ArrayList<String>(["item", "value"])
        for (arg in [p, q, p, q]) {
            block.AppendExpression(b.CreateFieldByName(c.GetInt64Ty(), arg, names, block))
        }
        UpdateMemberVarPath(b).RunOnPackage(pkg)
        let expressions = block.GetExpressions()
        @Assert(expressions.size, 4)
        for (i in 0..expressions.size) {
            let path = (expressions[i] as Field).getOrThrow().GetPath()
            @Assert(path.size, 2)
            @Expect(path[0], 0u64)
            @Expect(path[1], UInt64(i % 2))
        }
    }

    @TestCase
    func cachedFieldRefreshesModalGenericUpperBounds(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage("paths")
        let bound = b.CreateClassDef("paths", "C")
        let boundTy = c.GetClassTy(bound, ArrayList<Type>())
        bound.SetType(boundTy)
        let must = ModalInfo(CHIRMode.MUST)
        let gMust = c.GetGenericTy("G", "G", modal: must)
        gMust.SetUpperBounds(ArrayList<Type>([c.GetClassTy(bound, ArrayList<Type>(), modal: must)]))
        let gMaybe = c.GetGenericTy("G", "G", modal: ModalInfo(CHIRMode.MAYBE))
        let gNone = c.GetGenericTy("G")

        let t = c.GetGenericTy("T")
        let holder = b.CreateStructDef("paths", "Holder")
        holder.EnableAttr(Attribute.GENERIC)
        holder.AddGenericTypeParam(t)
        holder.SetType(c.GetStructTy(holder, ArrayList<Type>([t])))
        holder.AddInstanceVar(MemberVarInfo("item", t))
        let first = c.GetStructTy(holder, ArrayList<Type>([gMust]))
        let second = c.GetStructTy(holder, ArrayList<Type>([gMaybe]))
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([first, second]), c.GetUnitTy()), "read")
        let body = b.CreateBlockGroup(fn)
        fn.InitBody(body)
        let block = b.CreateBlock(body)
        body.SetEntryBlock(block)
        let p = b.CreateParameter(first, DebugLocation(), fn)
        let q = b.CreateParameter(second, DebugLocation(), fn)
        let names = ArrayList<String>(["item"])
        for (arg in [p, q, p]) {
            block.AppendExpression(b.CreateFieldByName(gNone, arg, names, block))
        }
        UpdateMemberVarPath(b).RunOnPackage(pkg)
        let bounds = gNone.GetUpperBounds()
        @Assert(bounds.size, 1)
        @Expect(refEq(bounds[0], boundTy), true)
    }
}
