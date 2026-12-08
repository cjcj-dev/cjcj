package cjcj::codegen

import std.collection.*
import cjcj::chir.NumericType
import cjcj::chir.Type
import cjcj::chir.TypeKind
import cjcj::chir.TypeKindIndex
import cjcj::option.ArchType
import cjcj::utils.{CJC_ASSERT, CJC_ASSERT_WITH_MSG}

public class CGPrimitiveType <: CGType {
    public init(cgMod: CGModule, cgCtx: CGContext, chirType: Type) {
        super(cgMod, cgCtx, chirType, cgTypeKind: CGTypeKind.CG_PRIMITIVE)
        CJC_ASSERT(TypeKindIndex(chirType.GetTypeKind()) >= TypeKindIndex(TypeKind.TYPE_INT8) &&
            TypeKindIndex(chirType.GetTypeKind()) <= TypeKindIndex(TypeKind.TYPE_VOID))
    }

    protected override func GenLLVMType(): LLVMTypeRef {
        if (let Some(existingType) <- llvmType) {
            return existingType
        }
        let (raw, layout) = PrimitiveLLVMLayout(cgCtx.GetLLVMContext(), cgCtx.GetCompileOptions().target.GetArchType(),
            chirType.GetTypeKind(), chirType.ToString())
        layoutType = layout
        return raw
    }

    protected override func CalculateSizeAndAlign(): Unit {
        let kind = chirType.GetTypeKind()
        if (kind == TypeKind.TYPE_INT_NATIVE || kind == TypeKind.TYPE_UINT_NATIVE) {
            size = if (cgCtx.GetCompileOptions().target.Is32BitPointer()) { 4 } else { 8 }
        } else if (let Some(numTy) <- (chirType as NumericType)) {
            size = Int64(numTy.GetBitness() / 8u64)
        } else if (chirType.IsRune()) {
            size = 4
        } else if (chirType.IsBoolean()) {
            size = 1
        } else if (chirType.IsUnit() || chirType.IsNothing() || chirType.IsVoid()) {
            size = 0
        } else {
            CJC_ASSERT_WITH_MSG(false, "Unsupported type")
            size = None
        }
        if (let Some(sizeValue) <- size) {
            align = if (sizeValue == 0) { 1 } else { sizeValue }
        } else {
            align = None
        }
    }
}

func PrimitiveLLVMLayout(llvmCtx: LLVMContextHandle, archType: ArchType, kind: TypeKind,
    typeName: String): (LLVMTypeRef, LLVMTypeRef) {
    let context = llvmCtx.raw
    var generated = LLVMNullType()
    match (kind) {
        case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 =>
            generated = unsafe { LLVMInt8TypeInContext(context) }
        case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 =>
            generated = unsafe { LLVMInt16TypeInContext(context) }
        case TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 | TypeKind.TYPE_RUNE =>
            generated = unsafe { LLVMInt32TypeInContext(context) }
        case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 =>
            generated = unsafe { LLVMInt64TypeInContext(context) }
        case TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE =>
            if (archType == ArchType.X86_64 || archType == ArchType.AARCH64) {
                generated = unsafe { LLVMInt64TypeInContext(context) }
            } else if ((archType == ArchType.ARM32 || archType == ArchType.WASM32)) {
                generated = unsafe { LLVMInt32TypeInContext(context) }
            } else {
                CJC_ASSERT_WITH_MSG(false, "Unsupported ArchType.")
                return (LLVMNullType(), LLVMNullType())
            }
        case TypeKind.TYPE_FLOAT16 =>
            generated = unsafe { LLVMHalfTypeInContext(context) }
        case TypeKind.TYPE_FLOAT32 =>
            generated = unsafe { LLVMFloatTypeInContext(context) }
        case TypeKind.TYPE_FLOAT64 =>
            generated = unsafe { LLVMDoubleTypeInContext(context) }
        case TypeKind.TYPE_BOOLEAN =>
            generated = unsafe { LLVMInt1TypeInContext(context) }
        case TypeKind.TYPE_UNIT | TypeKind.TYPE_NOTHING =>
            generated = CGType.GetUnitType(llvmCtx)
        case TypeKind.TYPE_VOID =>
            generated = unsafe { LLVMVoidTypeInContext(context) }
            return (generated, CGType.GetUnitType(llvmCtx))
        case _ =>
            CJC_ASSERT_WITH_MSG(false, "Should not reach here: unsupported chir type")
            return (LLVMNullType(), LLVMNullType())
    }
    let layoutName = typeName + ".Type"
    var layout = LLVMNullType()
    try (layoutNameCString = unsafe { LibC.mallocCString(layoutName) }.asResource()) {
        layout = unsafe { LLVMGetTypeByName2(context, layoutNameCString.value) }
        if (layout.isNull()) {
            layout = unsafe { LLVMStructCreateNamed(context, layoutNameCString.value) }
            let body = ArrayList<LLVMTypeRef>()
            if (kind != TypeKind.TYPE_UNIT) {
                body.add(generated)
            }
            SetStructTypeBody(layout, body)
        }
    }
    return (generated, layout)
}
