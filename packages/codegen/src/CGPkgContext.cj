package cjcj::codegen

import cjcj::chir.*
import cjcj::chir.opt.ArenaEscapeAnalysis
import std.collection.*
import std.env.getVariable
import std.sync.{AtomicInt64, Mutex}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.{GlobalOptions, MockMode, OutputMode}
import cjcj::utils.{TaskQueue, TaskResult}

// Mirrors CodeGen/CGPkgContext.h:19-31 ObjectLocker.
public class ObjectLocker<T> {
    private let locker = Mutex()
    private let object: T

    // C++ default-constructs ObjectType as an ObjectLocker field; Cangjie receives
    // that same freshly constructed object explicitly.
    public init(object: T) {
        this.object = object
    }

    public func Do<R>(function: (T) -> R): R {
        return synchronized(locker) {
            function(object)
        }
    }
}

public class CGPkgContext {
    private let options: GlobalOptions
    public let arenaDeclarations: ArenaCGDeclarations
    let arenaNoHeapAllocChecker: ArenaNoHeapAllocChecker
    let arenaNoWriteBarrierRecChecker: ArenaNoWriteBarrierRecChecker
    private let arenaEmissions = AtomicInt64(0)
    private var arenaDefinitions = HashSet<FuncId>()
    private let registerABIFunctions = HashSet<FuncId>()
    var arenaEscapeAnalysis: Option<ArenaEscapeAnalysis> = None
    private var arenaExpected: Int64 = 0
    private let localLoweringChecker: LocalLoweringTargetChecker
    private let enableIncrement: Bool
    private let correctedCachedMangleMap: CachedMangleMap = CachedMangleMap()
    private let cgMods: ArrayList<CGModule> = ArrayList<CGModule>()
    // Types with a generic type below them. Complete before the split modules start,
    // so their workers can read it without a lock.
    private let genericSubTypeRoots = HashSet<ChirTypeId>()
    private let quickCHIRValues: ObjectLocker<HashMap<String, ArenaSymbol>> =
        ObjectLocker<HashMap<String, ArenaSymbol>>(HashMap<String, ArenaSymbol>())
    private let localizedSymbols: ObjectLocker<HashSet<String>> =
        ObjectLocker<HashSet<String>>(HashSet<String>())
    private var crossModuleRefs: HashSet<String> = HashSet<String>()

    public init(options: GlobalOptions, enableIncrement: Bool,
        arenaPackage: ChirArenaPackage, arenaNoHeapAllocChecker: ArenaNoHeapAllocChecker,
        arenaNoWriteBarrierRecChecker: ArenaNoWriteBarrierRecChecker, cachedMangleMap: CachedMangleMap,
        localLoweringChecker!: Option<LocalLoweringTargetChecker> = None) {
        this.options = options
        arenaDeclarations = ArenaCGDeclarations(arenaPackage)
        this.localLoweringChecker = localLoweringChecker ??
            LocalLoweringTargetChecker(options.SupportsLocalModeLowering())
        this.arenaNoHeapAllocChecker = arenaNoHeapAllocChecker
        this.arenaNoWriteBarrierRecChecker = arenaNoWriteBarrierRecChecker
        this.enableIncrement = enableIncrement
        for (name in cachedMangleMap.importedInlineDecls) { correctedCachedMangleMap.importedInlineDecls.add(name) }
        for (name in cachedMangleMap.newExternalDecls) { correctedCachedMangleMap.newExternalDecls.add(name) }
        for (name in cachedMangleMap.incrRemovedDecls) {
            if (FindCHIRGlobalValue(name).isNone()) {
                correctedCachedMangleMap.incrRemovedDecls.add(name)
            }
        }
        CollectGenericSubTypeRoots()
    }

    func SetArenaOwners(parts: ArrayList<SubCHIRPackage>, index!: Option<ArenaOwnerIndex> = None): Unit {
        let pkg = arenaDeclarations.pkg
        let registerABI = CanUseRegisterABI()
        let functions = index ?? ArenaOwnerIndex()
        // Standalone callers can supply hand-built partitions without a splitter.
        if (index.isNone()) { functions.Collect(arenaDeclarations, registerABI) }
        arenaDefinitions = functions.definitions
        let owners = Array<Int64>(Int64(pkg.FunctionCount()), repeat: -1)
        let names = HashSet<StrId>()
        let borrowed = HashSet<FuncId>()
        let candidates = ArrayList<ArenaFunction>()
        arenaExpected = 0
        for ((partIdx, part) in parts.enumerate()) {
            if (registerABI) {
                for (fn in part.chirImportedInlineFuncs) { borrowed.add(fn.id) }
            }
            for (fn in part.chirFuncs) {
                let id = fn.id
                // The splitter has already checked every owned body. Hand-built
                // partitions may also contain declarations or source imports.
                if (index.isNone() || !arenaDefinitions.contains(id)) {
                    if (GetExecutableArenaBody(pkg, fn).isNone()) { continue }
                    arenaDefinitions.add(id)
                }
                if (owners[Int64(id)] >= 0) {
                    throw IllegalStateException("multiple CodeGen owners for " + fn.GetIdentifier())
                }
                owners[Int64(id)] = partIdx
                names.add(fn.name)
                arenaExpected++
                if (registerABI && !functions.duplicateNames.contains(fn.name) && IsRegisterABICandidate(fn)) {
                    candidates.add(fn)
                }
            }
        }
        // A later partition may borrow either endpoint. Check only the candidates
        // after all owners are known, before any duplicate body is detached.
        if (!candidates.isEmpty()) {
            let uses = pkg.funcUses
            let indirect = IndirectMethodTargets()
            for (fn in candidates where !borrowed.contains(fn.id) && !indirect.contains(fn.id)) {
                let calls = uses.get(fn.id) ?? continue
                if (!calls.isEmpty() && calls.all({ call =>
                    let (caller, expr) = call
                    owners[Int64(caller)] == owners[Int64(fn.id)] && !borrowed.contains(caller) &&
                        IsDirectRegisterABICall(fn.id, caller, expr)
                })) {
                    registerABIFunctions.add(fn.id)
                }
            }
        }
        if (arenaExpected != arenaDefinitions.size) {
            for (id in arenaDefinitions where owners[Int64(id)] < 0) {
                // The splitter emits one definition per linker name.
                let name = arenaDeclarations.types.ReadFunction(id).name
                if (!names.contains(name)) {
                    throw IllegalStateException("CodeGen has no owner for " + arenaDeclarations.Name(name))
                }
                pkg.DetachBody(id)
            }
        }
        if (options.IsCHIROptimizationLevelOverO2() && !enableIncrement && !options.enIncrementalCompilation &&
            options.mock != MockMode.ON && !options.enableCompileTest && !options.exportForTest) {
            arenaEscapeAnalysis = Some(ArenaEscapeAnalysis.AnalyzePackage(pkg, closedOnly: true,
                closedExecutableFunctions: Some(registerABIFunctions)))
        }
    }

    func IsArenaDefinition(id: FuncId): Bool { return arenaDefinitions.contains(id) }

    func UsesSmallAggregateRegisterABI(id: FuncId): Bool { registerABIFunctions.contains(id) }

    func CanUseRegisterABI(): Bool {
        return SupportsSmallAggregateRegisterABI(options.target) && !enableIncrement && !options.enIncrementalCompilation &&
            !options.exportForTest && !options.enableCompileTest && !options.enableCompileDebug && options.mock != MockMode.ON
    }

    // These references live outside the body use lists. An inherited slot can
    // point at a method on a different owner, even without an override flag.
    private func IndirectMethodTargets(): HashSet<FuncId> {
        let pkg = arenaDeclarations.pkg
        let types = pkg.typeArena
        let targets = HashSet<FuncId>()
        for (id in 0..types.DefinitionCount()) {
            let tables = types.ReadDefinition(id).vtables
            for (i in 0..tables.len) {
                let methods = types.ReadVTable(types.DeclarationIdAt(tables, i)).methods
                for (j in 0..methods.len) {
                    targets.add(arenaDeclarations.VirtualMethodAt(methods, j).implementation)
                }
            }
        }
        for (id in 0..pkg.FunctionCount()) {
            if (let Some(raw) <- pkg.WrappedRawMethod(id)) { targets.add(raw) }
        }
        return targets
    }

    private func IsRegisterABICandidate(fn: ArenaFunction): Bool {
        let pkg = arenaDeclarations.pkg
        let row = fn.row
        // The source modifier and linker visibility are separate. An executable
        // can use the direct ABI for a public name whose symbol is internal and
        // whose calls cannot reach it through reflection, a wrapper or a value.
        let closedPublic = options.outputMode == OutputMode.EXECUTABLE && fn.TestAttr(Attribute.PUBLIC)
        if (!row.defined || fn.GetFuncKind() != FuncKind.DEFAULT ||
            fn.GetLinkTypeInfo() != BasicLinkage.INTERNAL || fn.GetPackageName() != pkg.name ||
            (!closedPublic && (fn.TestAttr(Attribute.PUBLIC) ||
                (!fn.TestAttr(Attribute.PRIVATE) && !fn.TestAttr(Attribute.INTERNAL)))) ||
            (!options.disableReflection && !fn.TestAttr(Attribute.NO_REFLECT_INFO)) ||
            row.genericParams.len != 0 || row.isAnnoInit || row.isStaticInit ||
            row.isCFFIWrapper || row.cffiWrapperKind != CFFI_WRAPPER_NONE || row.isClosureConversionFunc ||
            row.closureAdapterKind != CLOSURE_ADAPTER_NONE || pkg.WrappedRawMethod(fn.id).isSome() ||
            (row.sourceSignature != ARENA_INVALID_ID && row.sourceSignature != row.signature) || fn.IsCFunc()) { return false }
        if (row.owner != ARENA_INVALID_ID) {
            let owner = fn.GetParentCustomTypeDef() ?? return false
            // Dynamic receivers have a second, headered entry. Keep that
            // entry and the payload body on their original calling convention.
            if ((!owner.IsStruct() && !owner.IsClass()) || owner.IsGenericDef()) { return false }
        } else if (fn.TestAttr(Attribute.STATIC)) { return false }
        // Only a fully substituted local specialization has an independent ABI.
        let instantiated = fn.TestAttr(Attribute.GENERIC_INSTANTIATED)
        if (instantiated != (row.genericDecl != ARENA_INVALID_ID) ||
            ((instantiated || fn.IsMemberFunc()) && arenaDeclarations.IsDynamic(row.signature))) { return false }
        return ![Attribute.PROTECTED, Attribute.VIRTUAL, Attribute.ABSTRACT, Attribute.OVERRIDE,
            Attribute.REDEF, Attribute.FOREIGN, Attribute.IMPORTED, Attribute.GENERIC,
            Attribute.COMPILER_ADD, Attribute.NON_RECOMPILE, Attribute.FAST_NATIVE,
            Attribute.RUNTIME_FN,
            Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT, Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT,
            Attribute.PLUGIN_ADDED].any({ attr => fn.TestAttr(attr) })
    }

    private func IsDirectRegisterABICall(callee: FuncId, owner: FuncId, expr: ExprId): Bool {
        let body = arenaDeclarations.pkg.GetBody(owner) ?? return false
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        let operands = body.FirstSuccessor(expr)
        if ((kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) || operands == 0) { return false }
        let target = body.Operand(expr, 0)
        if (ArenaValueTag(target) != ARENA_FUNCTION) { return false }
        let value = body.ReadValue(target)
        let decl = body.Types().ReadFunction(callee)
        let (name, _) = body.ValueNames(target)
        if (value.meta != callee || value.typeId != decl.signature ||
            (name != ARENA_INVALID_ID && name != decl.name)) { return false }
        // A function can be both the callee and an argument of one expression.
        for (i in 1..operands) {
            let argument = body.Operand(expr, i)
            if (ArenaValueTag(argument) == ARENA_FUNCTION && body.ReadValue(argument).meta == callee) { return false }
        }
        return true
    }

    func RecordArenaEmission(): Unit { arenaEmissions.fetchAdd(1) }

    func CheckArenaEmissions(): Unit {
        let actual = arenaEmissions.load()
        if (getVariable("CJCJ_CHIR_ARENA_CODEGEN_TRACE") == Some("1")) {
            eprintln("CJCJ_CHIR_ARENA_CODEGEN package=${GetCurrentPkgName()} emitted=${actual} defined=${arenaExpected}")
        }
        if (actual != arenaExpected) { throw IllegalStateException("arena CodeGen missed a function definition") }
    }

    public func Clear(): Unit {
        var failure: Option<Exception> = None
        for (cgMod in cgMods) {
            try {
                cgMod.Clear()
            } catch (e: Exception) {
                if (failure.isNone()) { failure = Some(e) }
            }
        }
        genericSubTypeRoots.clear()
        correctedCachedMangleMap.Clear()
        quickCHIRValues.Do({ object => object.clear() })
        localizedSymbols.Do({ object => object.clear() })
        crossModuleRefs.clear()
        cgMods.clear()
        if (let Some(e) <- failure) { throw e }
    }

    public func GetLocalLoweringChecker(): LocalLoweringTargetChecker {
        return localLoweringChecker
    }

    public func GetDeclarations(): ArenaCGDeclarations {
        return arenaDeclarations
    }

    public func GetCurrentPkgName(): String {
        return GetDeclarations().GetName()
    }

    public func GetGlobalOptions(): GlobalOptions {
        return options
    }

    public func GetCachedMangleMap(): CachedMangleMap {
        return correctedCachedMangleMap
    }

    public func IsIncrementEnabled(): Bool {
        return enableIncrement
    }

    public func IsCGParallelEnabled(): Bool {
        return cgMods.size > 1
    }

    public func IsLineInfoEnabled(): Bool {
        return options.enableCompileDebug || options.enableCoverage || options.displayLineInfo
    }

    public func AddCGModule(cgMod: CGModule): Unit {
        cgMods.add(cgMod)
    }

    public func GetCGModules(): ArrayList<CGModule> {
        let out = ArrayList<CGModule>()
        for (cgMod in cgMods) { out.add(cgMod) }
        return out
    }

    public func ReleaseLLVMModules(): ArrayList<LLVMModuleHandle> {
        let out = ArrayList<LLVMModuleHandle>()
        try {
        for (cgMod in cgMods) {
            if (let Some(moduleHandle) <- cgMod.ReleaseLLVMModule()) {
                out.add(moduleHandle)
            }
            cgMod.GetCGContext().Clear()
        }
        cgMods.clear()
        return out
        } catch (e: Exception) {
            try { ClearPackageModules(out) } catch (_: Exception) { () }
            throw e
        }
    }

    public func AddLocalizedSymbol(symName: String): Unit {
        localizedSymbols.Do({ object => object.add(symName) })
    }

    public func GetLocalizedSymbols(): HashSet<String> {
        return localizedSymbols.Do({ object =>
            // A copy preserves the const-reference contract of CGPkgContext.cpp:88-91.
            let out = HashSet<String>()
            for (symbol in object) { out.add(symbol) }
            out
        })
    }

    private func NeedsOwnerDefinition(value: LLVMValueRef): Bool {
        return unsafe { LLVMIsDeclaration(value) != 0 ||
            LLVMGetLinkage(value) == LLVMLinkageValue(LLVMLinkage.AvailableExternally) }
    }

    private func CollectModuleCrossReferences(cgMod: CGModule): ArrayList<String> {
        let names = ArrayList<String>()
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            var fn = unsafe { LLVMGetFirstFunction(moduleHandle.raw) }
            while (!fn.isNull()) {
                if (NeedsOwnerDefinition(fn)) {
                    if (let Some(n) <- LLVMCStringToString(unsafe { LLVMGetValueName(fn) })) {
                        names.add(n)
                    }
                }
                fn = unsafe { LLVMGetNextFunction(fn) }
            }
            var gv = unsafe { LLVMGetFirstGlobal(moduleHandle.raw) }
            while (!gv.isNull()) {
                if (NeedsOwnerDefinition(gv)) {
                    if (let Some(n) <- LLVMCStringToString(unsafe { LLVMGetValueName(gv) })) {
                        names.add(n)
                    }
                }
                gv = unsafe { LLVMGetNextGlobal(gv) }
            }
        }
        return names
    }

    public func CollectCrossModuleReferences(): Unit {
        let refs = HashSet<String>()
        let jobs = Int64(options.GetJobs())
        let width = if (cgMods.size < jobs) { cgMods.size } else { jobs }
        if (cgMods.size <= 1 || width <= 1 || options.disableCodegenConcurrency || options.codegenDebugMode) {
            for (cgMod in cgMods) {
                for (name in CollectModuleCrossReferences(cgMod)) {
                    refs.add(name)
                }
            }
            crossModuleRefs = refs
            return
        }
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<ArrayList<String>>>(cgMods.size)
        for (cgMod in cgMods) {
            let mod = cgMod
            results.add(queue.AddTask<ArrayList<String>>({ => CollectModuleCrossReferences(mod) }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        var firstFailure: Option<Exception> = None
        for (result in results) {
            try {
                for (name in result.get()) {
                    refs.add(name)
                }
            } catch (e: Exception) {
                if (firstFailure.isNone()) { firstFailure = Some(e) }
            }
        }
        if (let Some(e) <- firstFailure) { throw e }
        crossModuleRefs = refs
    }

    public func IsCrossModuleReferenced(name: String): Bool {
        return crossModuleRefs.contains(name)
    }

    // Every virtual call asks NeedOuterTypeInfo. Propagate the answer up the hierarchy
    // once: walking the subtypes per query revisits each shared subtype on every path.
    private func CollectGenericSubTypeRoots(): Unit {
        if (!GetGlobalOptions().CompileExecutable()) {
            return
        }

        let parentsOf = HashMap<ChirTypeId, ArrayList<ChirTypeId>>()
        let work = ArrayList<ChirTypeId>()
        for (customTypeDef in GetDeclarations().GetAllCustomTypeDef()) {
            let parents = customTypeDef.GetSuperTypesInCurDef()
            if (parents.isEmpty()) { continue }
            let subType = customTypeDef.GetType().getOrThrow()
            let declared = if (subType.IsClass()) { subType.GetClassDef().GetType().getOrThrow() } else { subType }
            if (subType.row.argLen != 0 || declared.row.argLen != 0) {
                for (parent in parents where genericSubTypeRoots.add(parent.id)) { work.add(parent.id) }
            } else if (subType.IsClass()) {
                // Only class types are walked further; other subtypes have none of their own.
                let edges = parentsOf.get(declared.id) ?? ArrayList<ChirTypeId>()
                for (parent in parents) { edges.add(parent.id) }
                parentsOf[declared.id] = edges
            }
        }
        while (!work.isEmpty()) {
            let parents = parentsOf.get(work.remove(at: work.size - 1)) ?? continue
            for (parent in parents where genericSubTypeRoots.add(parent)) { work.add(parent) }
        }
    }

    public func NeedOuterTypeInfo(classType: ArenaTypeRef): Bool {
        if (!GetGlobalOptions().CompileExecutable()) {
            return true
        }

        let declared = classType.GetClassDef().GetType().getOrThrow()
        return declared.row.argLen != 0 || genericSubTypeRoots.contains(declared.id)
    }

    public func FindCHIRGlobalValue(mangledName: String): Option<ArenaSymbol> {
        let chirPackage = GetDeclarations()
        return quickCHIRValues.Do({ object =>
            if (object.isEmpty()) {
                for (chirFunc in chirPackage.GetGlobalFunctions()) {
                    object[chirFunc.GetIdentifierWithoutPrefix()] = chirFunc
                }
                for (chirGlobal in chirPackage.GetGlobalVars()) {
                    object[chirGlobal.GetIdentifierWithoutPrefix()] = chirGlobal
                }
            }
            object.get(mangledName)
        })
    }

}
