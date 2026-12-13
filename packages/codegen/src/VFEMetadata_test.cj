package cjcj::codegen

import cjcj::chir.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class VFEMetadataTest {
    @TestCase
    func nestedInterfacesKeepWildcardAndLaterSiblings(): Unit {
        let types = CHIRContext()
        let builder = CHIRBuilder(types)
        let pair = builder.CreateClassDef("wire", "Pair", "Pair", isClass: false)
        let triple = builder.CreateClassDef("wire", "Triple", "Triple", isClass: false)
        let t = types.GetGenericTy("T")
        let inner = types.GetClassTy(pair, ArrayList<Type>([types.GetRefTy(t), types.GetInt64Ty()]))
        let outer = types.GetClassTy(triple, ArrayList<Type>([types.GetBoolTy(), types.GetRefTy(inner), t]))
        pair.SetType(inner)
        triple.SetType(outer)
        try (ctx = LLVMContextHandle.Create()) {
            let root = UnwindGenericRelateType(ctx, FixtureTypeRef(outer))
            @Assert(root.size, 4)
            @Expect(LLVMGetMDStringValue(LLVMMetadataToValue(ctx, root[0])), Some("wire:Triple.tt"))
            @Expect(LLVMGetMDStringValue(LLVMMetadataToValue(ctx, root[1])), Some("Bool.ti"))
            let nested = LLVMGetMDNodeOperands(LLVMMetadataToValue(ctx, root[2]))
            @Assert(nested.size, 3)
            @Expect(LLVMGetMDStringValue(nested[0]), Some("wire:Pair.tt"))
            @Expect(LLVMGetMDStringValue(nested[2]), Some("Int64.ti"))
            let unknown = LLVMGetMDNodeOperands(nested[1])
            @Assert(unknown.size, 1)
            @Expect(LLVMGetMDStringValue(unknown[0]), Some("$g"))
            let last = LLVMGetMDNodeOperands(LLVMMetadataToValue(ctx, root[3]))
            @Assert(last.size, 1)
            @Expect(LLVMGetMDStringValue(last[0]), Some("$g"))
        }
    }
}
