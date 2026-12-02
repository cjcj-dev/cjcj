package cjcj::frontend

import cjcj::chir.{BuiltinType, CHIRBuilder, ChirArenaDeserializer,
    ChirArenaSerializer, ChirArenaWirePackage, CustomDefKind, CustomType, Function, GetBuiltinTypeWithVTable, GlobalVar}
import cjcj::chir.Block as CHIRBlock
import cjcj::chir.Attribute as ChirAttribute
import cjcj::chir.Package as PluginCHIRPackage
import cjcj::chir.Expression as CHIRExpression
import cjcj::macro_pkg.{CloseSymbolTable, GetMethodPointer, OpenSymbolTableSafely, RuntimeHandle}
import cjcj::utils.CJC_ASSERT
import std.collection.*
import cjcj::flatbuffers.DetachedBuffer

@C
struct PluginResult {
    let data: CPointer<UInt8>
    let size: Int64
    let success: Bool

    init(data!: CPointer<UInt8> = CPointer<UInt8>(), size!: Int64 = 0, success!: Bool = false) {
        this.data = data
        this.size = size
        this.success = success
    }
}

class ExecutePlugin <: Resource {
    private let builder: CHIRBuilder
    private var handle: RuntimeHandle = RuntimeHandle()
    private var serializedData: DetachedBuffer = DetachedBuffer()
    private var pluginResult: PluginResult = PluginResult()

    private let srcCodeImportedFuncNames: HashSet<String> = HashSet<String>()
    private let srcCodeImportedVarNames: HashSet<String> = HashSet<String>()
    private let initFuncsForConstVarNames: ArrayList<String> = ArrayList<String>()
    private let unreachableBlockNames: HashMap<String, (String, String)> = HashMap<String, (String, String)>()

    init(builder: CHIRBuilder) {
        this.builder = builder
    }

    ~init() {
        if (handle.opened) {
            let _ = CloseSymbolTable(handle)
        }
    }

    public func isClosed(): Bool { return !handle.opened && serializedData.isClosed() }

    public func close(): Unit {
        // ExecutePlugin.cpp:18-23: close the library before destroying its input owner.
        try {
            if (handle.opened) {
                let _ = CloseSymbolTable(handle)
                handle = RuntimeHandle()
            }
        } finally {
            pluginResult = PluginResult()
            serializedData.close()
        }
    }

    func SerializePackage(pkg: PluginCHIRPackage): Bool {
        return SetSerializedData(ChirArenaSerializer.SerializeLegacyPackage(pkg))
    }

    func SerializePackage(pkg: ChirArenaWirePackage): Bool {
        return SetSerializedData(ChirArenaSerializer.Serialize(pkg))
    }

    private func SetSerializedData(data: DetachedBuffer): Bool {
        serializedData.close()
        pluginResult = PluginResult()
        serializedData = data
        return !serializedData.isEmpty()
    }

    func Execute(pluginPath: String): Bool {
        handle = OpenSymbolTableSafely(pluginPath)
        if (!handle.opened) {
            return false
        }
        let functionPointer = GetMethodPointer(handle, "executeCHIRPlugins")
        if (functionPointer.isNull()) {
            return false
        }
        let execute = CFunc<(CPointer<UInt8>, Int64) -> PluginResult>(functionPointer)
        return Execute({ data, size => unsafe { execute(data, size) } })
    }

    func Execute(execute: (CPointer<UInt8>, Int64) -> PluginResult): Bool {
        if (serializedData.isEmpty()) { return false }
        pluginResult = execute(serializedData.GetBufferPointer(), serializedData.size)
        return pluginResult.success
    }

    func DeserializePluginResult(): Option<ChirArenaWirePackage> {
        if (!pluginResult.success) { return None }
        try {
            return Some(ChirArenaDeserializer.Deserialize(pluginResult.data, pluginResult.size))
        } catch (_: Exception) {
            return None
        }
    }

    func DeserializePluginResult(
        srcCodeImportedFuncs: ArrayList<Function>,
        srcCodeImportedVars: ArrayList<GlobalVar>,
        initFuncsForConstVar: ArrayList<Function>,
        maybeUnreachable: HashMap<CHIRBlock, CHIRExpression>,
        validateRebind!: (CHIRBuilder) -> Unit = { _ => () }
    ): Option<PluginCHIRPackage> {
        let pkg = DeserializePluginResult()
        if (pkg.isNone()) { return None }
        let restoredFuncs = ArrayList<Function>()
        let restoredVars = ArrayList<GlobalVar>()
        let restoredInits = ArrayList<Function>()
        let restoredUnreachable = HashMap<CHIRBlock, CHIRExpression>()
        try {
            CHIRPtrToString(srcCodeImportedFuncs, srcCodeImportedVars, initFuncsForConstVar, maybeUnreachable)
            if (!ChirArenaDeserializer.RestoreLegacyPackage(pkg.getOrThrow(), builder, rebind: { target =>
                try {
                    StringToCHIRPtr(target, restoredFuncs, restoredVars, restoredInits, restoredUnreachable)
                    validateRebind(target)
                } finally {
                    if (!refEq(target, builder)) {
                        restoredFuncs.clear()
                        restoredVars.clear()
                        restoredInits.clear()
                        restoredUnreachable.clear()
                    }
                }
            })) {
                return None
            }
        } catch (_: Exception) {
            return None
        }

        srcCodeImportedFuncs.clear()
        srcCodeImportedFuncs.add(all: restoredFuncs)
        srcCodeImportedVars.clear()
        srcCodeImportedVars.add(all: restoredVars)
        initFuncsForConstVar.clear()
        initFuncsForConstVar.add(all: restoredInits)
        maybeUnreachable.clear()
        for ((block, terminator) in restoredUnreachable) { maybeUnreachable[block] = terminator }
        return builder.GetChirContext().GetCurPackage()
    }

    private func CHIRPtrToString(
        srcCodeImportedFuncs: ArrayList<Function>,
        srcCodeImportedVars: ArrayList<GlobalVar>,
        initFuncsForConstVar: ArrayList<Function>,
        maybeUnreachable: HashMap<CHIRBlock, CHIRExpression>
    ): Unit {
        srcCodeImportedFuncNames.clear()
        srcCodeImportedVarNames.clear()
        initFuncsForConstVarNames.clear()
        unreachableBlockNames.clear()
        for (function in srcCodeImportedFuncs) {
            srcCodeImportedFuncNames.add(function.GetIdentifierWithoutPrefix())
        }
        for (variable in srcCodeImportedVars) {
            srcCodeImportedVarNames.add(variable.GetIdentifierWithoutPrefix())
        }
        for (function in initFuncsForConstVar) {
            initFuncsForConstVarNames.add(function.GetIdentifierWithoutPrefix())
        }
        for ((block, terminator) in maybeUnreachable) {
            let functionName = block.GetTopLevelFunc().getOrThrow().GetIdentifierWithoutPrefix()
            let blockName = block.GetIdentifierWithoutPrefix()
            if (let Some(parentBlock) <- terminator.GetParentBlock()) {
                let terminatorName = parentBlock.GetIdentifierWithoutPrefix()
                unreachableBlockNames[functionName] = (blockName, terminatorName)
            }
        }
    }

    private func StringToCHIRPtr(
        builder: CHIRBuilder,
        srcCodeImportedFuncs: ArrayList<Function>,
        srcCodeImportedVars: ArrayList<GlobalVar>,
        initFuncsForConstVar: ArrayList<Function>,
        maybeUnreachable: HashMap<CHIRBlock, CHIRExpression>
    ): Unit {
        let chirPkg = builder.GetChirContext().GetCurPackage().getOrThrow()
        PrepareRestoredPluginPackage(builder)

        for (name in srcCodeImportedFuncNames) {
            for (function in chirPkg.GetGlobalFuncsWithBody()) {
                if (function.GetIdentifierWithoutPrefix() == name) {
                    srcCodeImportedFuncs.add(function)
                    break
                }
            }
        }

        for (name in srcCodeImportedVarNames) {
            for (variable in chirPkg.GetGlobalVarsWithInit()) {
                if (variable.GetIdentifierWithoutPrefix() == name) {
                    srcCodeImportedVars.add(variable)
                    break
                }
            }
        }

        for (name in initFuncsForConstVarNames) {
            for (function in chirPkg.GetGlobalFunctions()) {
                if (function.GetIdentifierWithoutPrefix() == name) {
                    initFuncsForConstVar.add(function)
                    break
                }
            }
        }

        for ((functionName, blockNames) in unreachableBlockNames) {
            for (function in chirPkg.GetGlobalFuncsWithBody()) {
                if (function.GetIdentifierWithoutPrefix() != functionName) {
                    continue
                }
                let allBlocks = function.GetBody().getOrThrow().GetAllBlocks()
                var unreachableBlock: Option<CHIRBlock> = None
                var terminator: Option<CHIRExpression> = None
                for (block in allBlocks) {
                    if (unreachableBlock.isSome() && terminator.isSome()) {
                        break
                    }
                    if (block.GetIdentifierWithoutPrefix() == blockNames[0]) {
                        unreachableBlock = block
                    }
                    if (block.GetIdentifierWithoutPrefix() == blockNames[1]) {
                        terminator = block.GetTerminator()
                    }
                }
                if (let Some(block) <- unreachableBlock) {
                    if (let Some(value) <- terminator) {
                        maybeUnreachable[block] = value
                    }
                }
            }
        }
    }

    func FreeCachedData(): Bool {
        let functionPointer = GetMethodPointer(handle, "freeSerializedMemory")
        if (functionPointer.isNull()) {
            return false
        }
        let freeSerializedMemory = CFunc<() -> Unit>(functionPointer)
        unsafe { freeSerializedMemory() }
        pluginResult = PluginResult()
        return true
    }
}

func PrepareRestoredPluginPackage(builder: CHIRBuilder): Unit {
    let chirPkg = builder.GetChirContext().GetCurPackage().getOrThrow()
    for (definition in chirPkg.GetAllExtendDef()) {
        if (definition.TestAttr(ChirAttribute.GENERIC_INSTANTIATED)) { continue }
        if (let Some(builtinType) <- (definition.GetExtendedType().getOrThrow() as BuiltinType)) {
            GetBuiltinTypeWithVTable(builtinType, builder).AddExtend(definition)
        } else {
            let customType = (definition.GetExtendedType().getOrThrow() as CustomType).getOrThrow()
            let customTypeDef = customType.GetCustomTypeDef()
            CJC_ASSERT(customTypeDef.GetCustomKind() != CustomDefKind.TYPE_EXTEND)
            customTypeDef.AddExtend(definition)
        }
    }
    builder.UpdateTypeInCorePackage()
}
