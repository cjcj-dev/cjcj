package cjcj::chir.ser

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::chir.*

@Test
public class LinkageRoundTripTest {
    @TestCase
    public func serializerPreservesNonExternalLinkageWithoutMetadataAnnotation(): Unit {
        let pkg = ChirArenaPackage(ChirTypeArena(), name: "mp")
        let types = pkg.typeArena
        let boolTy = types.GetBoolTy()
        let boolRefTy = types.GetRefTy(boolTy)

        var internalGlobal = GlobalSlot()
        internalGlobal.name = types.InternString("@" + GV_PKG_INIT_ONCE_FLAG)
        internalGlobal.sourceName = types.InternString(GV_PKG_INIT_ONCE_FLAG)
        internalGlobal.linkageName = types.InternString("")
        internalGlobal.packageName = types.InternString("mp")
        internalGlobal.typeId = boolRefTy
        internalGlobal.attrBits = ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.INITIALIZER)
        internalGlobal.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        internalGlobal.initializerKind = 1
        internalGlobal.initializer = types.InternBoolConstant(boolTy, false)
        let internalGlobalId = types.AddGlobal(internalGlobal)
        pkg.globals.add(internalGlobalId)

        var externalGlobal = GlobalSlot()
        externalGlobal.name = types.InternString("@exported_var")
        externalGlobal.sourceName = types.InternString("exported_var")
        externalGlobal.linkageName = types.InternString("exported_var")
        externalGlobal.packageName = types.InternString("mp")
        externalGlobal.typeId = boolRefTy
        externalGlobal.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        externalGlobal.initializerKind = 1
        externalGlobal.initializer = types.InternBoolConstant(boolTy, true)
        let externalGlobalId = types.AddGlobal(externalGlobal)
        pkg.globals.add(externalGlobalId)

        let fnSig = types.GetFuncTy([], types.GetUnitTy())
        var internalFn = FuncSlot()
        internalFn.name = types.InternString("@internal_helper")
        internalFn.sourceName = types.InternString("internal_helper")
        internalFn.linkageName = types.InternString("internal_helper")
        internalFn.packageName = types.InternString("mp")
        internalFn.signature = fnSig
        internalFn.defined = true
        internalFn.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        let internalFnId = types.AddFunction(internalFn)
        let body = ChirFuncArena(types, functionId: internalFnId)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(internalFnId, body)

        try (bytes = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(pkg))) {
            let decoded = ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
            let dt = decoded.typeArena
            var sawInternalGlobal = false
            var sawExternalGlobal = false
            for (gid in decoded.globals) {
                let g = dt.ReadGlobal(gid)
                let name = dt.ReadString(g.name)
                if (name == "@" + GV_PKG_INIT_ONCE_FLAG) {
                    @Expect(g.linkage, UInt8(LinkageToInt(Linkage.INTERNAL)))
                    sawInternalGlobal = true
                } else if (name == "@exported_var") {
                    @Expect(g.linkage, UInt8(LinkageToInt(Linkage.EXTERNAL)))
                    sawExternalGlobal = true
                }
            }
            @Expect(sawInternalGlobal, true)
            @Expect(sawExternalGlobal, true)

            var sawInternalFn = false
            for (fid in 0..decoded.FunctionCount()) {
                let f = dt.ReadFunction(fid)
                if (dt.ReadString(f.name) == "@internal_helper") {
                    @Expect(f.linkage, UInt8(LinkageToInt(Linkage.INTERNAL)))
                    sawInternalFn = true
                }
            }
            @Expect(sawInternalFn, true)
        }
    }
}
