package cjcj::codegen

import cjcj::chir.*
import cjcj::chir.opt.{ArenaEscapeAnalysis, ArenaEscapeSummary}
import std.collection.*
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.{GlobalOptions, MockMode, OptimizationLevel}

public class ArenaCGFunctionSignature {
    let layouts: ArenaCGTypeLayouts
    let signature: ArenaCGTypeUse
    let cABI: Option<ArenaCGCFunctionType>
    let decl: FuncSlot
    let wrapped: Bool
    let wrapperEntry: Bool
    let allowBasePtr: Bool
    let headeredReceiver: Bool
    let args = ArrayList<LLVMTypeRef>()
    private let realArgs = ArrayList<Int64>()
    private var registerParams: Option<HashSet<Int64>> = None
    private let genericIndices = ArrayList<Int64>()
    private var outerIndex: Option<Int64> = None
    private var thisIndex: Option<Int64> = None
    private var headeredValue = false
    private var rawType = LLVMNullType()
    // Body emission also needs the original binders of locally instantiated types.
    private let source: Option<ArenaTypeRef>
    let names = ArrayList<(UInt32, String)>()
    var result = LLVMNullType()
    var sret = LLVMNullType()
    var unsizedSRet = false
    private var directAggregateResult = false
    private let baseParams = HashMap<Int64, Int64>()
    var receiverBase = false
    prop cFunc: Bool { get() { (signature.row.flags & 2) != 0 } }
    private prop ctx: LLVMContextHandle { get() { layouts.ctx } }

    init(layouts: ArenaCGTypeLayouts, signature: ArenaCGTypeUse, decl!: FuncSlot = FuncSlot(), wrapped!: Bool = false,
        wrapperEntry!: Bool = false, allowBasePtr!: Bool = true, headeredReceiver!: Bool = false,
        source!: Option<ArenaTypeRef> = None) {
        this.source = source
        this.layouts = layouts
        this.signature = signature
        this.decl = decl
        this.wrapped = wrapped
        this.wrapperEntry = wrapperEntry
        this.allowBasePtr = allowBasePtr
        this.headeredReceiver = headeredReceiver
        cABI = if ((signature.row.flags & 2) != 0) { Some(ArenaCGCFunctionType(layouts)) } else { None }
    }

    func Build(instantiatedCount!: Int64 = 0, isMethod!: Bool = false, isStatic!: Bool = false,
        registerABI!: Bool = false): Bool {
        if (signature.kind != TypeKind.TYPE_FUNC || signature.row.argLen == 0) { return false }
        let ret = signature.Arg(signature.row.argLen - 1)
        let layout = layouts.Resolve(ret) ?? return false
        result = layout.valueType
        if (result.isNull()) { return false }
        let kind = unsafe { LLVMGetTypeKind(result) }
        let directABI = registerABI && !wrapped && !wrapperEntry && !headeredReceiver && !isMethod && !isStatic &&
            instantiatedCount == 0 && (signature.row.flags & 3) == 0 && !signature.IsDynamic()
        if (let Some(abi) <- cABI) {
            if (layout.knownSize.isNone()) { return false }
            result = abi.ReturnType(ret, layout, args)
        } else if (directABI && IsSmallRegisterAggregate(ret, layout)) {
            directAggregateResult = true
        } else if (kind == 10 || kind == 11 || layout.knownSize.isNone()) {
            let unsized = layout.knownSize.isNone() && ret.kind != TypeKind.TYPE_GENERIC
            unsizedSRet = unsized
            // Keep the native sret calling convention, but leave the headered object's size unknown.
            // With sret(i8) LLVM DSE treats a one-byte enum tag as a write to the entire noalias object.
            sret = if (unsized) { GetOrCreateNamedStructType(ctx, "CJ.DynamicResult") } else { result }
            args.add(unsafe { LLVMPointerType(result, if (unsized) { 1 } else { 0 }) })
            result = unsafe { LLVMVoidTypeInContext(ctx.raw) }
        }
        for (i in 0..signature.row.argLen - 1) {
            let param = signature.Arg(i)
            realArgs.add(args.size)
            if (!AddParam(param, i, directABI)) { return false }
        }
        if (!cFunc) {
            let d = layouts.declarations
            for (i in 0..decl.genericParams.len) {
                let generic = d.types.ReadType(d.types.DeclarationIdAt(decl.genericParams, i))
                genericIndices.add(args.size)
                AddTypeInfo("ti." + d.Name(UInt32(generic.auxBits)))
            }
            for (_ in 0..instantiatedCount) {
                genericIndices.add(args.size)
                AddTypeInfo("")
            }
            if (isMethod || decl.owner != ARENA_INVALID_ID) {
                outerIndex = args.size
                AddTypeInfo("outerTI")
            }
            if (isStatic || ArenaDeclAttr(decl.attrBits, decl.attrHigh, Attribute.STATIC)) {
                thisIndex = args.size
                AddTypeInfo("thisTI")
            }
        }
        return true
    }

    private func AddTypeInfo(name: String): Unit {
        names.add((UInt32(args.size), name))
        args.add(ArenaCGType.GetOrCreateTypeInfoPtrType(ctx))
    }

    private func HasStructReceiver(): Bool {
        if (decl.owner == ARENA_INVALID_ID || ArenaDeclAttr(decl.attrBits, decl.attrHigh, Attribute.STATIC)) { return false }
        let types = layouts.declarations.types
        let owner = types.ReadDefinition(decl.owner)
        return owner.kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_STRUCT)) ||
            (owner.extendedType != ARENA_INVALID_ID && types.ReadType(owner.extendedType).typeKind == TypeKind.TYPE_STRUCT)
    }

    private func AddParam(param: ArenaCGTypeUse, index: UInt32, directABI: Bool): Bool {
        let layout = layouts.Resolve(param) ?? return false
        let raw = layout.valueType
        var base = param
        while (base.kind == TypeKind.TYPE_REFTYPE) { base = base.Arg(0) }
        let receiver = index == 0 && (headeredReceiver || HasStructReceiver())
        let rawReceiver = receiver && !wrapped
        if (let Some(abi) <- cABI) {
            if (layout.knownSize.isNone()) { return false }
            abi.AddParam(param, layout, args)
        } else if (directABI && IsSmallRegisterAggregate(param, layout)) {
            let indices = registerParams ?? HashSet<Int64>()
            indices.add(Int64(index))
            registerParams = Some(indices)
            args.add(raw)
        } else if ((index == 0 && headeredReceiver) || (rawReceiver && (wrapperEntry ||
            (param.kind == TypeKind.TYPE_STRUCT && layout.knownSize.isNone())))) {
            // Even a specialized, fixed-size payload enters the wrapper as a managed object.
            // Only dynamic by-value bodies consume a complete headered copy.
            headeredValue = headeredReceiver || (param.kind == TypeKind.TYPE_STRUCT && layout.knownSize.isNone())
            args.add(ArenaCGType.GetRefType(ctx))
        } else if (param.kind == TypeKind.TYPE_REFTYPE && (base.kind == TypeKind.TYPE_STRUCT || base.kind == TypeKind.TYPE_TUPLE)) {
            let pointee = layouts.Resolve(base) ?? return false
            args.add(unsafe { LLVMPointerType(pointee.valueType, 1) })
            if (allowBasePtr) {
                baseParams[realArgs[Int64(index)]] = Int64(index) + 1
                args.add(ArenaCGType.GetRefType(ctx))
                if (receiver) { receiverBase = true }
            }
        } else {
            let kind = unsafe { LLVMGetTypeKind(raw) }
            if (kind == 10 || kind == 11 || (layout.knownSize.isNone() && param.kind != TypeKind.TYPE_GENERIC)) {
                let payloadReceiver = receiver && !wrapperEntry
                args.add(unsafe { LLVMPointerType(raw, if (layout.knownSize.isNone() && !payloadReceiver) { 1 } else { 0 }) })
            } else { args.add(raw) }
        }
        return true
    }

    public func LLVMType(): LLVMTypeRef {
        if (rawType.isNull()) {
            rawType = ArenaCGType.GetCodeGenFunctionType(ctx, result, args, variadic: (signature.row.flags & 1) != 0)
        }
        return rawType
    }

    public func HasSRet(): Bool { !sret.isNull() }
    func HasDirectAggregateResult(): Bool { directAggregateResult }
    func HasDirectAggregateParam(index: Int64): Bool { registerParams?.contains(index) ?? false }
    public func HasBasePtr(): Bool { !baseParams.isEmpty() }
    public func HasHeaderedValueReceiver(): Bool { headeredValue }
    public func ReceiverHasBasePtr(): Bool { receiverBase }
    public func IsReceiverWrapper(): Bool { wrapperEntry || headeredReceiver }
    public func ReceiverNeedsValueCopy(): Bool { headeredValue && !IsReceiverWrapper() }
    public func GetReceiverIndex(): Int64 { if (HasSRet()) { 1 } else { 0 } }
    public func GetRealArgIndices(): ArrayList<Int64> { realArgs }
    public func GetStructParamNeedsBasePtrIndices(): HashMap<Int64, Int64> { baseParams }
    public func GetGenericParamIndices(): ArrayList<Int64> { genericIndices }
    public func GetOuterTypeInfoIndex(): Option<Int64> { outerIndex }
    public func GetThisTypeInfoIndex(): Option<Int64> { thisIndex }
    public func IsMethodType(): Bool { outerIndex.isSome() }
    public func IsStaticMethodType(): Bool { thisIndex.isSome() }
    public func IsConstructorType(): Bool {
        let kind = Int64(decl.kind)
        return !IsStaticMethodType() && (kind == FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR) ||
            kind == FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR) || kind == FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR) ||
            kind == FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR))
    }

    public func GetParamTypeId(index: Int64): ChirTypeId {
        return signature.Arg(UInt32(index)).id
    }

    func BodyType(mod: CGModule): ArenaTypeRef {
        source ?? (mod.BodyType(signature.id))
    }

    func GetParamType(mod: CGModule, index: Int64): ArenaCGType {
        let storage = mod.ResolveType(GetParamTypeId(index))
        // C ABI lowering can coerce an aggregate to scalars or omit it entirely.
        if (cFunc || HasDirectAggregateParam(index)) { return storage }
        if (storage.kind == TypeKind.TYPE_REFTYPE && (storage.StripRefs().kind == TypeKind.TYPE_STRUCT ||
            storage.IsStructPtrType() || storage.IsVArrayPtrType())) {
            return mod.ResolveType(storage.id, addrSpace: 1)
        }
        if (storage.IsStructType() || storage.IsVArrayType() || (storage.GetSize().isNone() && storage.kind != TypeKind.TYPE_GENERIC)) {
            let ref = mod.GetCGContext().declarations.GetRefTy(storage.GetOriginal())
            let space = unsafe { LLVMGetPointerAddressSpace(args[realArgs[index]]) }
            return mod.GetArenaCGType(ref, addrSpace: space)
        }
        return storage
    }

    func ReceiverWrapper(): ArenaCGFunctionSignature {
        let wrapper = ArenaCGFunctionSignature(layouts, signature, decl: decl, wrapped: wrapped,
            wrapperEntry: true, allowBasePtr: allowBasePtr, source: source)
        if (!wrapper.Build()) { throw IllegalStateException("missing arena receiver wrapper layout") }
        return wrapper
    }

    func SetAggregateParamAttributes(fn: LLVMValueRef): Unit {
        for (i in 0..signature.row.argLen - 1) {
            if (HasDirectAggregateParam(Int64(i))) { continue }
            let param = signature.Arg(i)
            let layout = layouts.Resolve(param).getOrThrow()
            if (let Some(size) <- layout.knownSize) {
                let isCoreArray = IsStructArray(layouts.declarations.interner, param.id)
                AddAggregateParamAttribute(fn, UInt32(realArgs[Int64(i)]), layout.valueType, size: size,
                    isCoreArray: isCoreArray)
            }
        }
    }

    func SetSRetAttributes(value: LLVMValueRef): Unit {
        if (!HasSRet()) { return }
        if (!layouts.target.IsWasm() || !unsizedSRet) { AddSRetAttribute(value, sret) }
        AddNoAliasAttribute(value)
    }

    func SetAttributes(fn: LLVMValueRef, declared: ArenaCGTypeUse, options: GlobalOptions): Unit {
        if (let Some(abi) <- cABI) {
            abi.SetAttributes(fn, signature.Arg(signature.row.argLen - 1))
            return
        }
        AddNoundefScalarAttributes(fn)
        SetSRetAttributes(fn)
        let count = min(declared.row.argLen - 1, UInt32(realArgs.size))
        for (i in 0..count) {
            if (HasDirectAggregateParam(Int64(i))) { continue }
            let declaredParam = declared.Arg(i)
            let sigParam = signature.Arg(i)
            let paramIdx = realArgs[Int64(i)]
            if (declaredParam.kind == TypeKind.TYPE_STRUCT ||
                (sigParam.kind == TypeKind.TYPE_STRUCT && IsString(layouts.declarations.interner, sigParam.id) &&
                    unsafe { LLVMGetTypeKind(args[paramIdx]) } == 12)) {
                AddParamAttr(fn, UInt32(paramIdx), "readonly")
                AddCapturesNoneAttribute(fn, UInt32(paramIdx))
            }
        }
        SetAggregateParamAttributes(fn)
        SetManagedObjectAttributes(fn, options)
        if (receiverBase) {
            AddFnStringAttr(fn, STRUCT_MUT_FUNC_ATTR)
            AddFnStringAttr(fn, THIS_PARAM_HAS_BP)
        }
        for ((idx, name) in names) {
            try (text = unsafe { LibC.mallocCString(name) }.asResource()) {
                unsafe { LLVMSetValueName2(LLVMGetParam(fn, idx), text.value, UIntNative(name.size)) }
            }
        }
    }

    func SetEscapeAttributes(fn: LLVMValueRef, summary: ArenaEscapeSummary): Unit {
        if (cFunc || wrapped || wrapperEntry || headeredReceiver || summary.ParameterCount() != realArgs.size) {
            return
        }
        for (i in 0..realArgs.size where summary.IsNonCapturing(i)) {
            let param = signature.Arg(UInt32(i))
            let ty = if (param.kind == TypeKind.TYPE_REFTYPE) { param.Arg(0) } else { param }
            if (ty.kind != TypeKind.TYPE_CLASS && ty.kind != TypeKind.TYPE_RAWARRAY && ty.kind != TypeKind.TYPE_BOXTYPE) {
                continue
            }
            let index = realArgs[i]
            let raw = args[index]
            if (unsafe { LLVMGetTypeKind(raw) == 12 && LLVMGetPointerAddressSpace(raw) == 1u32 }) {
                // CJRewriteStatepoint keeps nocapture on managed pointers.
                AddCapturesNoneAttribute(fn, UInt32(index))
            }
        }
    }

    private func ManagedObjectDerefSize(param: ArenaCGTypeUse): Option<UInt64> {
        let target = if (param.kind == TypeKind.TYPE_REFTYPE) { param.Arg(0) } else { param }
        if (target.kind == TypeKind.TYPE_RAWARRAY) {
            return Some(RuntimeLayout.ArrayHeaderSize)
        }
        if (target.kind == TypeKind.TYPE_CLASS && !target.IsAutoEnv() &&
            !layouts.declarations.types.ReadDefinition(target.row.defId).isInterface) {
            // A generic class may have only its header size known here.
            let payload = layouts.Resolve(target).flatMap({ layout => layout.knownSize }) ?? 0i64
            return Some(RuntimeLayout.ObjectHeaderSize + UInt64(payload))
        }
        return None
    }

    // Non-Option class and RawArray heap objects are 8-byte aligned on 64-bit
    // targets and dereferenceable for at least their header (+ concrete payload).
    // Non-receiver parameters downgrade to dereferenceable_or_null (keeping
    // align 8, which is valid for null) whenever mock/test modes are active
    // (std.unittest.mock dummyCall passes zeroValue<C>()), inside generic or
    // generic-instantiated functions (Array<T>/LinkedListNode<T> zeroValue<T>()),
    // or when payload == 0 (e.g. std.core:Object / refEq(Object, Object)).
    private func SetManagedObjectAttributes(fn: LLVMValueRef, options: GlobalOptions): Unit {
        if (wrapped || wrapperEntry || layouts.target.IsWasm() || layouts.target.Is32BitPointer()) { return }
        let mockOrTest = options.mock == MockMode.ON || options.enableCompileTest || options.exportForTest
        let isGenericOrInst = ArenaDeclAttr(decl.attrBits, decl.attrHigh, Attribute.GENERIC) ||
            ArenaDeclAttr(decl.attrBits, decl.attrHigh, Attribute.GENERIC_INSTANTIATED)
        let hasReceiver = decl.owner != ARENA_INVALID_ID &&
            !ArenaDeclAttr(decl.attrBits, decl.attrHigh, Attribute.STATIC)
        let paramCount = min(Int64(signature.row.argLen) - 1, realArgs.size)
        for (i in 0..paramCount) {
            let index = UInt32(realArgs[i])
            let raw = args[Int64(index)]
            if (unsafe { LLVMGetTypeKind(raw) } != 12 || unsafe { LLVMGetPointerAddressSpace(raw) } != 1u32) {
                continue
            }
            if (let Some(derefBytes) <- ManagedObjectDerefSize(signature.Arg(UInt32(i)))) {
                AddAlignParamAttribute(fn, index, RuntimeLayout.ObjectHeaderSize)
                let isReceiver = i == 0 && hasReceiver
                let nonNullSafe = isReceiver ||
                    (!mockOrTest && !isGenericOrInst && derefBytes > RuntimeLayout.ObjectHeaderSize)
                if (nonNullSafe) {
                    AddDereferenceableParamAttribute(fn, index, derefBytes)
                    // CJRewriteStatepoint strips dereferenceable/noalias from GC pointers but
                    // keeps nonnull: relocation never turns a live non-null reference into null.
                    AddParamAttr(fn, index, "nonnull")
                } else {
                    AddDereferenceableOrNullParamAttribute(fn, index, derefBytes)
                }
            }
        }
        if (!HasSRet() && !result.isNull() && unsafe { LLVMGetTypeKind(result) } == 12 &&
            unsafe { LLVMGetPointerAddressSpace(result) } == 1u32) {
            let ret = signature.Arg(signature.row.argLen - 1)
            if (let Some(derefBytes) <- ManagedObjectDerefSize(ret)) {
                AddAlignRetAttribute(fn, RuntimeLayout.ObjectHeaderSize)
                if (IsConstructorType() && !mockOrTest && derefBytes > RuntimeLayout.ObjectHeaderSize) {
                    AddDereferenceableRetAttribute(fn, derefBytes)
                    AddRetAttr(fn, "nonnull")
                }
            }
        }
    }
}

// The caller owns the LLVM module and its target data for this declaration pass.
public class ArenaCGModuleDeclarations {
    let layouts: ArenaCGTypeLayouts
    let moduleHandle: LLVMModuleHandle
    let decls: ArenaCGDeclarations
    let options: GlobalOptions
    let parallel: Bool
    private let escapes: Option<ArenaEscapeAnalysis>
    var extensionStarts = HashMap<String, Int64>()
    var extensionMatches = HashMap<String, Array<Bool>>()
    private var typeInfos: Option<ArenaCGTypeInfos> = None

    public init(layouts: ArenaCGTypeLayouts, moduleHandle: LLVMModuleHandle, options: GlobalOptions,
        parallel!: Bool = false, escapes!: Option<ArenaEscapeAnalysis> = None) {
        this.layouts = layouts
        this.moduleHandle = moduleHandle
        this.options = options
        this.parallel = parallel
        this.escapes = escapes
        decls = layouts.declarations
    }

    public func RegisterExtensions(id: ChirTypeId, start: Int64, candidates: Array<Option<ChirTypeId>>): Unit {
        let ty = ArenaCGTypeUse(decls, id).StripRefs()
        let key = ty.RuntimeName()
        extensionStarts[key] = start
        extensionMatches[key] = candidates.map({ candidate =>
            ty.row.argLen == 0 || (candidate.map({ c => ty.Matches(ArenaCGTypeUse(decls, c)) }) ?? true)
        })
    }

    prop TypeInfos: ArenaCGTypeInfos {
        get() {
            if (let Some(infos) <- typeInfos) { return infos }
            let infos = ArenaCGTypeInfos(this)
            typeInfos = infos
            return infos
        }
    }

    public func GetTypeInfo(id: ChirTypeId): LLVMValueRef {
        TypeInfos.Get(ArenaCGTypeUse(decls, id))
    }

    func RequestTypeInfo(id: ChirTypeId): LLVMValueRef {
        let infos = TypeInfos
        infos.deferDefinitions = true
        return infos.Get(ArenaCGTypeUse(decls, id))
    }

    func RequestTypeTemplate(id: ChirTypeId): LLVMValueRef { TypeInfos.RequestTypeTemplate(id) }

    func DrainTypeTemplates(diBuilder!: Option<DIBuilder> = None): Unit {
        typeInfos?.DrainTypeTemplates(diBuilder: diBuilder)
    }

    func HasPendingTypeInfos(): Bool { typeInfos?.HasPendingTypeInfos() ?? false }

    func DrainTypeInfos(diBuilder!: Option<DIBuilder> = None): Unit {
        typeInfos?.Drain(diBuilder: diBuilder)
    }

    private func OperandSignature(row: FuncSlot): ChirTypeId {
        if (row.sourceSignature == ARENA_INVALID_ID || (decls.TypeRow(row.signature).flags & 2) != 0) {
            return row.signature
        }
        return row.sourceSignature
    }

    private func UsesRegisterABI(id: FuncId): Bool {
        return layouts.owner.map({ ctx => ctx.GetCGPkgContext().UsesSmallAggregateRegisterABI(id) }) ?? false
    }

    public func BuildCallSignature(sigId: ChirTypeId, declId!: Option<FuncId> = None,
        instantiatedCount!: Int64 = 0, isMethod!: Bool = false, isStatic!: Bool = false, allowBasePtr!: Bool = true,
        forWrapper!: Bool = false, forWithTIWrapper!: Bool = false, headeredReceiver!: Bool = false,
        operand!: Option<FuncSlot> = None, referenceWrapped!: Option<Bool> = None,
        source!: Option<ArenaTypeRef> = None): ArenaCGFunctionSignature {
        let row = operand ?? declId.map({ id => decls.types.ReadFunction(id) }) ?? FuncSlot()
        let wrapped = referenceWrapped ?? declId.flatMap({ id => decls.pkg.WrappedRawMethod(id) }).isSome()
        // A coalesced import can have its own override signature and attributes.
        let actual = if (operand.isSome()) { OperandSignature(row) } else { sigId }
        let sig = ArenaCGFunctionSignature(layouts, ArenaCGTypeUse(decls, actual), decl: row, wrapped: wrapped,
            wrapperEntry: forWrapper || forWithTIWrapper, allowBasePtr: allowBasePtr,
            headeredReceiver: headeredReceiver, source: source)
        let count = if (declId.isSome() || operand.isSome()) { 0i64 } else { instantiatedCount }
        let direct = operand.isNone() && (declId.map({ id =>
            UsesRegisterABI(id) && actual == OperandSignature(row)
        }) ?? false)
        if (!sig.Build(instantiatedCount: count, isMethod: isMethod, isStatic: isStatic, registerABI: direct)) {
            throw IllegalStateException("missing arena call layout for type " + sigId.toString())
        }
        return sig
    }

    public func TryDeclareFunction(id: FuncId, referenceName!: StrId = ARENA_INVALID_ID,
        forWrapper!: Bool = false, forWithTIWrapper!: Bool = false): Option<LLVMValueRef> {
        let row = decls.types.ReadFunction(id)
        return DeclareFunction(id, row, referenceName, forWrapper, forWithTIWrapper).map({ pair => pair[0] })
    }

    func DeclareFunction(id: FuncId, row: FuncSlot, referenceName: StrId, forWrapper: Bool,
        forWithTIWrapper: Bool, referenceLinkage!: Option<BasicLinkage> = None,
        referenceWrapped!: Option<Bool> = None, source!: Option<ArenaTypeRef> = None): Option<(LLVMValueRef, ArenaCGFunctionSignature)> {
        if (row.signature == ARENA_INVALID_ID || row.name == ARENA_INVALID_ID) { return None }
        let declared = ArenaCGTypeUse(decls, row.signature)
        let ty = OperandSignature(row)
        let sig = ArenaCGFunctionSignature(layouts, ArenaCGTypeUse(decls, ty), decl: row,
            wrapped: referenceWrapped ?? decls.pkg.WrappedRawMethod(id).isSome(), wrapperEntry: forWrapper || forWithTIWrapper,
            source: source)
        let direct = UsesRegisterABI(id) && (referenceName == ARENA_INVALID_ID || referenceName == row.name)
        if (!sig.Build(registerABI: direct)) { return None }
        let name = SymbolName(decls.FunctionName(id, referenceName: referenceName))
        let fn = GetOrInsertFunctionDeclaration(moduleHandle, name, sig.LLVMType())
        let linkage = referenceLinkage ?? decls.pkg.FunctionLinkTypeInfo(id)
        if (row.defined) { AddLinkageTypeMetadata(fn, CHIRLinkage2LLVMLinkage(linkage), parallel) }
        else if (linkage == BasicLinkage.EXTERNAL_WEAK) { unsafe { LLVMSetLinkage(fn, LLVMLinkageValue(LLVMLinkage.ExternalWeak)) } }
        if (!options.freestanding && row.defined && sig.cFunc) {
            SetCFFIStub(row.cffiWrapperKind, row.isCFFIWrapper, fn)
        }
        sig.SetAttributes(fn, declared, options)
        if (row.defined) { SetSizeAttributes(fn) }
        if (linkage == BasicLinkage.INTERNAL && name == SymbolName(decls.FunctionName(id)) && ty == row.signature) {
            if (let Some(analysis) <- escapes && let Some(facts) <- analysis.FunctionFacts(id)) {
                sig.SetEscapeAttributes(fn, facts.summary)
            }
        }
        if (forWrapper) { AddFnAttr(fn, "wrapper") }
        if (forWithTIWrapper) { AddFnAttr(fn, THIS_PARAM_HAS_TI_ATTR) }
        let attr = { a: Attribute => ArenaDeclAttr(row.attrBits, row.attrHigh, a) }
        // Only a native callee is a GC leaf by contract. A managed @FastNative body
        // can reach a safepoint, so the LLVM passes must prove it is a leaf.
        if (attr(Attribute.FOREIGN)) {
            AddFnAttr(fn, if (options.freestanding || attr(Attribute.FAST_NATIVE)) { FAST_NATIVE_ATTR } else { CJ2C_ATTR })
        }
        if (!forWrapper && !forWithTIWrapper && decls.pkg.IsProvenGCLeaf(id)) { AddFnAttr(fn, FAST_NATIVE_ATTR) }
        if (attr(Attribute.DOES_NOT_THROW)) { AddFnAttr(fn, "nounwind") }
        if (attr(Attribute.NO_STACK_GROW)) { AddFnAttr(fn, NO_STACK_GROW_ATTR) }
        if (attr(Attribute.NO_INLINE)) {
            AddFnAttr(fn, "noinline")
            if (!attr(Attribute.FOREIGN) &&
                declared.Arg(declared.row.argLen - 1).kind == TypeKind.TYPE_NOTHING) {
                AddFnAttr(fn, "noreturn")
                AddFnAttr(fn, "cold")
                AddFnAttr(fn, "optsize")
                AddFnAttr(fn, "minsize")
            }
        }
        if (row.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))) {
            AddFnAttr(fn, "optsize")
            AddFnAttr(fn, "minsize")
        }
        if (row.isAnnoInit) {
            AddFnAttr(fn, "cj.anno.init")
        }
        if (row.kind == UInt8(FuncKindIndex(FuncKind.ANNOFACTORY_FUNC))) {
            AddFnAttr(fn, "cj.anno.factory")
        }
        if (attr(Attribute.NO_SIDE_EFFECT)) {
            AddFnAttr(fn, "nounwind")
            // Not `memory(read)`: these are Cangjie functions whose bodies can reach
            // safepoints and read barriers, and barriers can write to the heap.
            AddFnAttr(fn, "willreturn")
        }
        if (!options.freestanding && (!sig.cFunc || (row.defined && !row.isCFFIWrapper))) { SetCangjieGC(fn) }
        return (fn, sig)
    }

    // LLVM 23 has no Os/Oz pipeline levels. Each function carries its size goal instead.
    // AArch64 runs MachineOutliner on minsize functions by default. An outlined call loses the "cjstub" or
    // gc "cangjie" context of its caller and moves SP under a recorded stack map, so Oz also disables outlining.
    private func SetSizeAttributes(fn: LLVMValueRef): Unit {
        match (options.optimizationLevel) {
            case OptimizationLevel.Os => AddFnAttr(fn, "optsize")
            case OptimizationLevel.Oz =>
                AddFnAttr(fn, "optsize")
                AddFnAttr(fn, "minsize")
                AddFnAttr(fn, "nooutline")
            case _ => ()
        }
    }

    public func TryDeclareGlobal(id: GlobalId, referenceName!: StrId = ARENA_INVALID_ID): Option<LLVMValueRef> {
        return DeclareGlobal(id, decls.types.ReadGlobal(id), referenceName)
    }

    func DeclareGlobal(id: GlobalId, row: GlobalSlot, referenceName: StrId,
        referenceLinkage!: Option<BasicLinkage> = None): Option<LLVMValueRef> {
        if (row.typeId == ARENA_INVALID_ID || row.name == ARENA_INVALID_ID) { return None }
        let ty = ArenaCGTypeUse(decls, row.typeId)
        let storage = layouts.Resolve(GlobalStorage(ty)) ?? return None
        let name = SymbolName(decls.GlobalName(id, referenceName: referenceName))
        let gv = GetOrInsertLLVMGlobal(moduleHandle, name, storage.valueType)
        let attr = { a: Attribute => ArenaDeclAttr(row.attrBits, row.attrHigh, a) }
        SetGlobalDeclAttributes(gv, referenceLinkage ?? decls.pkg.GlobalLinkTypeInfo(id),
            !attr(Attribute.IMPORTED) || (attr(Attribute.CONST) && attr(Attribute.COMPILER_ADD)),
            parallel, options, attr(Attribute.NON_RECOMPILE))
        return gv
    }

    // ArenaCGType.GetPointeeCGType uses the first contained CG type where one exists.
    private func GlobalStorage(ty: ArenaCGTypeUse): ArenaCGTypeUse {
        match (ty.kind) {
            case TypeKind.TYPE_CPOINTER | TypeKind.TYPE_CSTRING => return ArenaCGTypeUse(decls, TypeKind.TYPE_INT8)
            case TypeKind.TYPE_FUNC =>
                let ret = ty.Arg(ty.row.argLen - 1)
                if (ret.kind == TypeKind.TYPE_STRUCT || ret.kind == TypeKind.TYPE_TUPLE ||
                    ret.kind == TypeKind.TYPE_VARRAY || (ret.kind != TypeKind.TYPE_GENERIC && layouts.Resolve(ret).getOrThrow().knownSize.isNone())) {
                    return ArenaCGTypeUse(decls, TypeKind.TYPE_REFTYPE, args: [ret])
                }
                return ret
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_STRUCT =>
                if (ty.IsAutoEnv()) { return ArenaCGTypeUse(decls, TypeKind.TYPE_CPOINTER, args: [ArenaCGTypeUse(decls, TypeKind.TYPE_INT8)]) }
                let fields = ty.Fields()
                return if (fields.isEmpty()) { ty } else { fields[0] }
            case TypeKind.TYPE_ENUM =>
                let layout = layouts.Resolve(ty).getOrThrow()
                match (layout.enumKind) {
                    case CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED | CGEnumTypeKind.EXHAUSTIVE_OTHER => return ArenaCGTypeUse(decls, TypeKind.TYPE_INT32)
                    case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF |
                        CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_STRUCT_NICHE => return layout.associated.getOrThrow()
                    case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF => return ArenaCGTypeUse(decls, TypeKind.TYPE_BOOLEAN)
                    case _ => return ty
                }
            case _ => return if (ty.row.argLen == 0) { ty } else { ty.Arg(0) }
        }
    }

    private func SymbolName(name: String): String {
        if (name.isEmpty()) { "" } else { name[1..] }
    }
}

extend CGModule {
    public func BuildCallSignature(ty: ArenaTypeRef, instantiatedCount!: Int64 = 0, isMethod!: Bool = false,
        isStatic!: Bool = false, allowBasePtr!: Bool = true, headeredReceiver!: Bool = false): ArenaCGFunctionSignature {
        return GetArenaLLVMDeclarations().BuildCallSignature(ArenaTypeId(ty), instantiatedCount: instantiatedCount,
            isMethod: isMethod, isStatic: isStatic, allowBasePtr: allowBasePtr, headeredReceiver: headeredReceiver,
            source: (ty))
    }
}
