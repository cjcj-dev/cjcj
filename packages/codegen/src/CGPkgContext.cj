package cjcj::codegen

import std.collection.*
import std.env.getVariable
import std.sync.{AtomicInt64, Mutex}
import cjcj::chir.{ArenaNoHeapAllocChecker, ArenaNoWriteBarrierRecChecker}
import cjcj::chir.CHIRContext
import cjcj::chir.CHIRBuilder
import cjcj::chir.{ArenaCodeGenHandles, ChirArenaPackage}
import cjcj::chir.FuncId
import cjcj::chir.ClassType
import cjcj::chir.GlobalValue
import cjcj::chir.LocalLoweringTargetChecker
import cjcj::chir.Package
import cjcj::chir.Type
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.GlobalOptions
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

public class CHIRData {
    private let chirContext: CHIRContext
    private var currentPackage: Package

    let handles: Option<ArenaCodeGenHandles>
    public init(chirContext: CHIRContext, currentPackage: Package, handles!: Option<ArenaCodeGenHandles> = None) {
        this.handles = handles
        this.chirContext = chirContext
        this.currentPackage = currentPackage
    }

    public func GetCHIRContext(): CHIRContext {
        return chirContext
    }

    public func GetCurrentCHIRPackage(): Package {
        return currentPackage
    }

    public func SetCurrentCHIRPackage(pkg: Package): Unit {
        currentPackage = pkg
    }

}

public class CGPkgContext {
    private let chirData: CHIRData
    private let options: GlobalOptions
    public let arenaDeclarations: ArenaCGDeclarations
    prop handles: Option<ArenaCodeGenHandles> { get() { chirData.handles } }
    let arenaSymbols: ArenaCodeGenSymbols
    let arenaNoHeapAllocChecker: ArenaNoHeapAllocChecker
    let arenaNoWriteBarrierRecChecker: ArenaNoWriteBarrierRecChecker
    private let arenaEmissions = AtomicInt64(0)
    private let arenaDefinitions = HashSet<FuncId>()
    private var arenaExpected: Int64 = 0
    private let chirBuilder: CHIRBuilder
    private let localLoweringChecker: LocalLoweringTargetChecker
    private let enableIncrement: Bool
    private let correctedCachedMangleMap: CachedMangleMap = CachedMangleMap()
    private let cgMods: ArrayList<CGModule> = ArrayList<CGModule>()
    private let subTypeMap: HashMap<Int64, HashMap<Int64, Type>> = HashMap<Int64, HashMap<Int64, Type>>()
    private let quickCHIRValues: ObjectLocker<HashMap<String, GlobalValue>> =
        ObjectLocker<HashMap<String, GlobalValue>>(HashMap<String, GlobalValue>())
    private let localizedSymbols: ObjectLocker<HashSet<String>> =
        ObjectLocker<HashSet<String>>(HashSet<String>())
    private var crossModuleRefs: HashSet<String> = HashSet<String>()

    public init(chirData: CHIRData, options: GlobalOptions, enableIncrement: Bool,
        arenaPackage: ChirArenaPackage, arenaNoHeapAllocChecker: ArenaNoHeapAllocChecker,
        arenaNoWriteBarrierRecChecker: ArenaNoWriteBarrierRecChecker, cachedMangleMap: CachedMangleMap,
        localLoweringChecker!: Option<LocalLoweringTargetChecker> = None) {
        this.chirData = chirData
        this.options = options
        arenaDeclarations = ArenaCGDeclarations(arenaPackage)
        arenaSymbols = if (let Some(handles) <- chirData.handles) {
            ArenaCodeGenSymbols(arenaPackage, chirData.GetCurrentCHIRPackage(), handles.types)
        } else { ArenaCodeGenSymbols(arenaPackage, chirData.GetCurrentCHIRPackage(), chirData.GetCHIRContext()) }
        this.localLoweringChecker = localLoweringChecker ??
            LocalLoweringTargetChecker(options.SupportsLocalModeLowering())
        chirBuilder = CHIRBuilder(chirData.GetCHIRContext())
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
        CollectSubTypeMap()
    }

    func SetArenaOwners(parts: ArrayList<SubCHIRPackage>): Unit {
        let symbols = arenaSymbols
        let owners = HashSet<FuncId>()
        let names = HashSet<String>()
        for (part in parts) {
            for (fn in part.chirFuncs) {
                if (let Some(body) <- GetExecutableArenaBody(symbols.pkg, fn)) {
                    let id = body.FunctionId()
                    if (!owners.add(id)) {
                        throw IllegalStateException("multiple CodeGen owners for " + fn.GetIdentifier())
                    }
                    names.add(fn.GetIdentifier())
                    arenaDefinitions.add(id)
                }
            }
        }
        for (fn in CodeGenDefinedFunctions(GetCHIRPackage(), symbols.pkg)) {
            let id = symbols.pkg.FindFunctionId(fn).getOrThrow()
            arenaDefinitions.add(id)
            if (owners.contains(id)) { continue }
            // The legacy splitter emits one definition per linker name.
            if (!names.contains(fn.GetIdentifier())) {
                throw IllegalStateException("CodeGen has no owner for " + fn.GetIdentifier())
            }
            symbols.pkg.DetachBody(id)
        }
        arenaExpected = owners.size
    }

    func IsArenaDefinition(id: FuncId): Bool { return arenaDefinitions.contains(id) }

    func RecordArenaEmission(): Unit { arenaEmissions.fetchAdd(1) }

    func CheckArenaEmissions(): Unit {
        let actual = arenaEmissions.load()
        if (getVariable("CJCJ_CHIR_ARENA_CODEGEN_TRACE") == Some("1")) {
            eprintln("CJCJ_CHIR_ARENA_CODEGEN package=${GetCurrentPkgName()} emitted=${actual} defined=${arenaExpected}")
        }
        if (actual != arenaExpected) { throw IllegalStateException("arena CodeGen missed a function definition") }
    }

    func TraceDeclarationCounts(): Unit {
        if (getVariable("CJCJ_CHIR_ARENA_CODEGEN_TRACE") == Some("1")) {
            for (mod in cgMods) {
                eprintln("CJCJ_ARENA_DECL package=${GetCurrentPkgName()} functions=${mod.arenaFunctionCount}" +
                    " globals=${mod.arenaGlobalCount} layouts=${mod.arenaLayoutCount} typeInfos=${mod.arenaTypeInfoCount}" +
                    " legacyDeclarations=${mod.legacyDeclCount} legacyLayouts=${mod.legacyLayoutCount}")
            }
        }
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
        subTypeMap.clear()
        correctedCachedMangleMap.Clear()
        quickCHIRValues.Do({ object => object.clear() })
        localizedSymbols.Do({ object => object.clear() })
        crossModuleRefs.clear()
        cgMods.clear()
        if (let Some(e) <- failure) { throw e }
    }

    public func GetCHIRBuilder(): CHIRBuilder {
        return chirBuilder
    }

    public func GetLocalLoweringChecker(): LocalLoweringTargetChecker {
        return localLoweringChecker
    }

    public func GetCHIRPackage(): Package {
        return chirData.GetCurrentCHIRPackage()
    }

    public func GetCurrentPkgName(): String {
        return GetCHIRPackage().GetName()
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

    public func CollectSubTypeMap(): Unit {
        if (!GetGlobalOptions().CompileExecutable()) {
            return
        }

        for (customTypeDef in GetCHIRPackage().GetAllCustomTypeDef()) {
            for (parentTy in customTypeDef.GetSuperTypesInCurDef()) {
                let customType = customTypeDef.GetType().getOrThrow()
                let subTypes = subTypeMap.get(parentTy.objectId) ?? HashMap<Int64, Type>()
                subTypes[customType.objectId] = customType
                subTypeMap[parentTy.objectId] = subTypes
            }
        }
    }

    public func NeedOuterTypeInfo(classType: ClassType): Bool {
        if (!GetGlobalOptions().CompileExecutable()) {
            return true
        }

        let `type` = (classType.GetClassDef().GetType().getOrThrow() as ClassType).getOrThrow()
        if (!`type`.GetGenericArgs().isEmpty()) {
            return true
        }

        let subTypes = subTypeMap.get(`type`.objectId) ?? return false
        for ((_, subTy) in subTypes) {
            if (!subTy.GetTypeArgs().isEmpty()) {
                return true
            }
            let subClassType = (subTy as ClassType) ?? continue
            if (NeedOuterTypeInfo(subClassType)) {
                return true
            }
        }
        return false
    }

    public func FindCHIRGlobalValue(mangledName: String): Option<GlobalValue> {
        let chirPackage = GetCHIRPackage()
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
