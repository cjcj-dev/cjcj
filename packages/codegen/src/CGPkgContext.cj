package cjcj::codegen

import std.collection.*
import std.env.getVariable
import std.sync.{AtomicInt64, Mutex}
import cjcj::chir.{ArenaNoHeapAllocChecker, ArenaNoWriteBarrierRecChecker}
import cjcj::chir.CHIRContext
import cjcj::chir.CHIRBuilder
import cjcj::chir.ChirArenaPackage
import cjcj::chir.Function
import cjcj::chir.FuncId
import cjcj::chir.ClassType
import cjcj::chir.GlobalValue
import cjcj::chir.LocalLoweringTargetChecker
import cjcj::chir.NoHeapAllocChecker
import cjcj::chir.NoWriteBarrierRecChecker
import cjcj::chir.Package
import cjcj::chir.Type
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.GlobalOptions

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

    public init(chirContext: CHIRContext, currentPackage: Package) {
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
    let arenaSymbols: Option<ArenaCodeGenSymbols>
    let arenaNoHeapAllocChecker: Option<ArenaNoHeapAllocChecker>
    let arenaNoWriteBarrierRecChecker: Option<ArenaNoWriteBarrierRecChecker>
    private let arenaEmissions = AtomicInt64(0)
    private let arenaDefinitions = HashSet<FuncId>()
    private var arenaExpected: Int64 = 0
    private let chirBuilder: CHIRBuilder
    private let noHeapAllocChecker: NoHeapAllocChecker
    private let noWriteBarrierRecChecker: NoWriteBarrierRecChecker
    private let localLoweringChecker: LocalLoweringTargetChecker
    private let enableIncrement: Bool
    private let correctedCachedMangleMap: CachedMangleMap = CachedMangleMap()
    private let cgMods: ArrayList<CGModule> = ArrayList<CGModule>()
    private let subTypeMap: HashMap<Int64, HashMap<Int64, Type>> = HashMap<Int64, HashMap<Int64, Type>>()
    private let quickCHIRValues: ObjectLocker<HashMap<String, GlobalValue>> =
        ObjectLocker<HashMap<String, GlobalValue>>(HashMap<String, GlobalValue>())
    private let localizedSymbols: ObjectLocker<HashSet<String>> =
        ObjectLocker<HashSet<String>>(HashSet<String>())
    private let sharedForImportFuncIds = HashSet<Int64>()
    private let sharedForImportFuncs = ArrayList<Function>()
    private var crossModuleRefs: HashSet<String> = HashSet<String>()

    public init(chirData: CHIRData, options: GlobalOptions, enableIncrement: Bool,
        noHeapAllocChecker: NoHeapAllocChecker, noWriteBarrierRecChecker: NoWriteBarrierRecChecker,
        cachedMangleMap: CachedMangleMap,
        localLoweringChecker!: Option<LocalLoweringTargetChecker> = None,
        arenaPackage!: Option<ChirArenaPackage> = None,
        arenaNoHeapAllocChecker!: Option<ArenaNoHeapAllocChecker> = None,
        arenaNoWriteBarrierRecChecker!: Option<ArenaNoWriteBarrierRecChecker> = None) {
        this.chirData = chirData
        this.options = options
        arenaSymbols = if (let Some(pkg) <- arenaPackage) {
            Some(ArenaCodeGenSymbols(pkg, chirData.GetCurrentCHIRPackage(), chirData.GetCHIRContext()))
        } else { None }
        this.localLoweringChecker = localLoweringChecker ??
            LocalLoweringTargetChecker(options.SupportsLocalModeLowering())
        chirBuilder = CHIRBuilder(chirData.GetCHIRContext())
        this.noHeapAllocChecker = noHeapAllocChecker
        this.noWriteBarrierRecChecker = noWriteBarrierRecChecker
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
        let symbols = arenaSymbols ?? return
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
        for (fn in CodeGenDefinedFunctions(GetCHIRPackage(), Some(symbols.pkg))) {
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
        if (arenaSymbols.isSome()) {
            let actual = arenaEmissions.load()
            if (getVariable("CJCJ_CHIR_ARENA_CODEGEN_TRACE") == Some("1")) {
                eprintln("CJCJ_CHIR_ARENA_CODEGEN package=${GetCurrentPkgName()} emitted=${actual} defined=${arenaExpected}")
            }
            if (actual != arenaExpected) { throw IllegalStateException("arena CodeGen missed a function definition") }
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
        sharedForImportFuncIds.clear()
        sharedForImportFuncs.clear()
        cgMods.clear()
        if (let Some(e) <- failure) { throw e }
    }

    public func GetCHIRBuilder(): CHIRBuilder {
        return chirBuilder
    }

    public func GetNoWriteBarrierRecChecker(): NoWriteBarrierRecChecker {
        return noWriteBarrierRecChecker
    }

    public func GetNoHeapAllocChecker(): NoHeapAllocChecker {
        return noHeapAllocChecker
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

    // Populated by the splitter before workers start; read-only throughout emission.
    internal func RegisterSharedForImport(fn: Function): Unit {
        if (sharedForImportFuncIds.add(fn.nodeId)) { sharedForImportFuncs.add(fn) }
    }

    internal func IsSharedForImport(fn: Function): Bool { return sharedForImportFuncIds.contains(fn.nodeId) }
    internal func GetSharedForImportFuncs(): ArrayList<Function> { return sharedForImportFuncs }

    private func NeedsOwnerDefinition(value: LLVMValueRef): Bool {
        return unsafe { LLVMIsDeclaration(value) != 0 ||
            LLVMGetLinkage(value) == LLVMLinkageValue(LLVMLinkage.AvailableExternally) }
    }

    public func CollectCrossModuleReferences(): Unit {
        let refs = HashSet<String>()
        for (cgMod in cgMods) {
            if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
                var fn = unsafe { LLVMGetFirstFunction(moduleHandle.raw) }
                while (!fn.isNull()) {
                    if (NeedsOwnerDefinition(fn)) {
                        if (let Some(n) <- LLVMCStringToString(unsafe { LLVMGetValueName(fn) })) {
                            refs.add(n)
                        }
                    }
                    fn = unsafe { LLVMGetNextFunction(fn) }
                }
                var gv = unsafe { LLVMGetFirstGlobal(moduleHandle.raw) }
                while (!gv.isNull()) {
                    if (NeedsOwnerDefinition(gv)) {
                        if (let Some(n) <- LLVMCStringToString(unsafe { LLVMGetValueName(gv) })) {
                            refs.add(n)
                        }
                    }
                    gv = unsafe { LLVMGetNextGlobal(gv) }
                }
            }
        }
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
