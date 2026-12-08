package cjcj::chir

import std.collection.*
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::utils.{CORE_PACKAGE_NAME, OverflowStrategy, OverflowStrategyIndex}

private let arenaSyscalls = HashMap<String, IntrinsicKind>([
    ("CJ_AST_Lex", IntrinsicKind.FFI_CJ_AST_LEX),
    ("CJ_AST_ParseExpr", IntrinsicKind.FFI_CJ_AST_PARSEEXPR),
    ("CJ_AST_ParseDecl", IntrinsicKind.FFI_CJ_AST_PARSEDECL),
    ("CJ_AST_ParsePropMemberDecl", IntrinsicKind.FFI_CJ_AST_PARSE_PROPMEMBERDECL),
    ("CJ_AST_ParsePrimaryConstructor", IntrinsicKind.FFI_CJ_AST_PARSE_PRICONSTRUCTOR),
    ("CJ_AST_ParsePattern", IntrinsicKind.FFI_CJ_AST_PARSE_PATTERN),
    ("CJ_AST_ParseType", IntrinsicKind.FFI_CJ_AST_PARSE_TYPE),
    ("CJ_AST_ParseTopLevel", IntrinsicKind.FFI_CJ_AST_PARSETOPLEVEL),
    ("CJ_CheckParentContext", IntrinsicKind.FFI_CJ_PARENT_CONTEXT),
    ("CJ_SetItemInfo", IntrinsicKind.FFI_CJ_MACRO_ITEM_INFO),
    ("CJ_GetChildMessages", IntrinsicKind.FFI_CJ_GET_CHILD_MESSAGES),
    ("CJ_CheckAddSpace", IntrinsicKind.FFI_CJ_CHECK_ADD_SPACE),
    ("CJ_AST_DiagReport", IntrinsicKind.FFI_CJ_AST_DIAGREPORT),
    ("CJ_TLS_DYN_SetSessionCallback", IntrinsicKind.CJ_TLS_DYN_SET_SESSION_CALLBACK),
    ("CJ_TLS_DYN_SslInit", IntrinsicKind.CJ_TLS_DYN_SSL_INIT),
    ("CJ_CORE_CanUseSIMD", IntrinsicKind.CJ_CORE_CAN_USE_SIMD),
    ("std.core:CJ_CORE_CanUseSIMD", IntrinsicKind.CJ_CORE_CAN_USE_SIMD)
])

// The buffers in BCHIR belong to the destination package. Local slots and
// forward jump patches belong to exactly one function translation.
public class ChirArena2BCHIR {
    private let dest: BCHIR
    private let compiler: CHIR2BCHIR
    private let is32BitPointer: Bool

    public init(dest: BCHIR, sourceManager: BasicSourceManager, is32BitPointer!: Bool = sizeOf<IntNative>() == 4) {
        this.dest = dest
        this.is32BitPointer = is32BitPointer
        compiler = CHIR2BCHIR(dest, sourceManager)
    }

    private var typeTable: Option<ArenaBchirTypes> = None

    private func Types(source: ChirTypeReader): ArenaBchirTypes {
        let arena = (source as ChirTypeArena).getOrThrow()
        if (let Some(table) <- typeTable) {
            if (refEq(table.arena, arena)) { return table }
        }
        let fresh = ArenaBchirTypes(arena)
        typeTable = fresh
        return fresh
    }

    func Compile(pkg: ChirArenaWirePackage, initializers: Array<FuncId>, forConstEval: Bool,
        incremental: Bool, constClasses: Array<String>, constFunctions: Array<String>): Unit {
        dest.packageName = pkg.name
        if (pkg.name == CORE_PACKAGE_NAME) {
            dest.SetAsCore()
            dest.AddSClass("_CN8std$core6ObjectE", BCHIRSClassInfo())
        }
        let types = pkg.types
        let table = Types(types)
        let methods = HashMap<DefId, ArrayList<FuncId>>()
        for (id in pkg.definitions) {
            let row = types.ReadDefinition(id)
            let target = row.extendedType
            let receiver = if (row.kind == 3 && target != ARENA_INVALID_ID) { types.ReadType(target).defId } else { id }
            let all = methods.get(receiver) ?? ArrayList<FuncId>()
            for (i in 0..row.methods.len) { all.add(types.DeclarationIdAt(row.methods, i)) }
            methods[receiver] = all
        }
        for (id in pkg.definitions) {
            let row = types.ReadDefinition(id)
            if (row.kind == 3) { continue }
            let all = methods[id]
            if (forConstEval && row.kind == 2 && !row.isInterface && !AttributeInfoBits(row.attrBits).Test(Attribute.COMPILER_ADD) &&
                !all.isEmpty() && !all.any({ m => AttributeInfoBits(types.ReadFunction(m).attrBits).Test(Attribute.CONST) }) &&
                !constClasses.contains(types.ReadString(row.name))) { continue }
            let info = BCHIRSClassInfo()
            if (row.kind == 2) {
                info.finalizerKnown = true
                if (row.superClass != ARENA_INVALID_ID) {
                    let parent = types.ReadDefinition(types.ReadType(row.superClass).defId)
                    info.superClasses.add(ArenaBchirNominalName(types, parent.name))
                }
                for (i in 0..row.methods.len) {
                    let fn = types.ReadFunction(types.DeclarationIdAt(row.methods, i))
                    if (fn.kind == UInt8(FuncKindIndex(FuncKind.FINALIZER))) { info.finalizer = ArenaBchirName(types, fn.name) }
                }
            }
            CollectMethods(types, table, row, info)
            let name = ArenaBchirNominalName(types, row.name)
            if (incremental) { dest.RemoveClass(name) }
            dest.AddSClass(name, info)
        }
        for (id in pkg.definitions) {
            let row = types.ReadDefinition(id)
            if (row.kind != 3) { continue }
            let target = row.extendedType
            ArenaRequire(target != ARENA_INVALID_ID, "BCHIR extension requires its extended type")
            let nominal = types.ReadType(target).defId
            let name = if (nominal == ARENA_INVALID_ID) { table.Get(target).ToString() }
                else { ArenaBchirNominalName(types, types.ReadDefinition(nominal).name) }
            if (let Some(info) <- dest.GetSClass(name)) { CollectMethods(types, table, row, info) }
            else if (nominal == ARENA_INVALID_ID) {
                let info = BCHIRSClassInfo()
                CollectMethods(types, table, row, info)
                dest.AddSClass(name, info)
            } else { ArenaRequire(forConstEval, "missing extended BCHIR class") }
        }
        for (id in pkg.globals) {
            let global = types.ReadGlobal(id)
            if (global.initializerKind == 0 || (forConstEval && !AttributeInfoBits(global.attrBits).Test(Attribute.CONST))) { continue }
            let code = BCHIRDefinition()
            if (global.initializerKind == 1) {
                ArenaBchirLiteral(compiler, code, types, types.ReadConstant(global.initializer))
            } else {
                code.PushOp(OpCode.NULLPTR)
                if (forConstEval) { code.AddMangledNameAnnotation(0, ArenaBchirName(types, types.ReadFunction(global.initializer).name)) }
            }
            var name = ArenaBchirName(types, global.name)
            if (name == "$has_applied_pkg_init_func") { name += "-" + pkg.name; dest.RemoveGlobalVar(name) }
            dest.AddGlobalVar(name, code)
        }
        dest.SetNumGlobalVars(pkg.globals.size)
        for (body in pkg.functions) {
            let fn = types.ReadFunction(body.FunctionId())
            if (!fn.defined) { continue }
            if (!forConstEval || AttributeInfoBits(fn.attrBits).Test(Attribute.CONST) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.FINALIZER)) || constFunctions.contains(types.ReadString(fn.name)) ||
                (dest.IsCore() && BCHIRDefaultFunctionMangledNames().contains(ArenaBchirName(types, fn.name)))) {
                TranslateFunction(body)
            }
        }
        if (pkg.initFunc != ARENA_INVALID_ID) { dest.SetGlobalInitFunc(ArenaBchirName(types, types.ReadFunction(pkg.initFunc).name)) }
        if (pkg.literalInit != ARENA_INVALID_ID) { dest.SetGlobalInitLiteralFunc(ArenaBchirName(types, types.ReadFunction(pkg.literalInit).name)) }
        if (forConstEval) {
            for (id in initializers) { dest.initFuncsForConsts.add(ArenaBchirName(types, types.ReadFunction(id).name)) }
        }
    }

    private func CollectMethods(types: ChirTypeReader, table: ArenaBchirTypes, row: DefSlot, info: BCHIRSClassInfo): Unit {
        for (i in 0..row.vtables.len) {
            let vt = types.ReadVTable(types.DeclarationIdAt(row.vtables, i))
            for (j in 0..vt.methods.len) {
                let m = types.ReadVirtualMethod(types.DeclarationIdAt(vt.methods, j))
                if (m.implementation == ARENA_INVALID_ID) { continue }
                let fn = types.ReadFunction(m.implementation)
                if (!fn.defined && AttributeInfoBits(fn.attrBits).Test(Attribute.ABSTRACT)) { continue }
                let sig = (table.Get(m.signature) as FuncType).getOrThrow()
                info.vtable[MangleMethodName(types.ReadString(m.name), sig, omitFirstArg: true)] = ArenaBchirName(types, fn.name)
            }
        }
    }

    public func TranslateFunction(arena: ChirFuncArena): BCHIRDefinition {
        let body = arena.Freeze()
        let fn = body.Types().ReadFunction(body.FunctionId())
        let lowering = ArenaBytecodeBody(body, compiler, Types(body.Types()), is32BitPointer)
        let code = lowering.Run()
        let name = ArenaBchirName(body.Types(), fn.name)
        dest.AddFunction(name, code)
        if (fn.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY))) {
            dest.SetMainMangledName(name)
            dest.SetMainExpectedArgs(Int64(body.ReadGroup(body.RootGroup()).paramLen))
        }
        return code
    }
}

private func ArenaBchirNominalName(types: ChirTypeReader, id: StrId): String {
    let name = types.ReadString(id)
    if (name.startsWith("_") || name.startsWith("@")) { return name[1..] }
    return name
}

private func ArenaBchirName(types: ChirTypeReader, id: StrId): String {
    if (id == ARENA_INVALID_ID) { return "" }
    let name = types.ReadString(id)
    if (name.startsWith("@") || name.startsWith("%") || name.startsWith("$")) { return name[1..] }
    return name
}

private class ArenaBytecodeBody {
    private let table: ArenaBchirTypes
    private let body: ChirBodyReader
    private let types: ChirTypeReader
    private let compiler: CHIR2BCHIR
    private let is32BitPointer: Bool
    private let code = BCHIRDefinition()
    private let locals = HashMap<ValId, Int64>()
    private let blocks = HashMap<BlockId, Int64>()
    private let patches = ArrayList<(Int64, BlockId)>()

    init(body: ChirBodyReader, compiler: CHIR2BCHIR, table: ArenaBchirTypes, is32BitPointer: Bool) {
        this.table = table
        this.body = body
        this.types = body.Types()
        this.compiler = compiler
        this.is32BitPointer = is32BitPointer
    }

    func Run(): BCHIRDefinition {
        let group = body.ReadGroup(body.RootGroup())
        let params = ArenaSpan(start: group.paramStart, len: group.paramLen)
        var i = params.len
        while (i > 0) {
            i--
            LocalOp(OpCode.LVAR_SET, body.IdAt(params, i))
        }
        code.PushOp(OpCode.DROP)
        Group(group)
        for ((at, target) in patches) { code.Set(at, blocks[target]) }
        code.SetNumArgs(Int64(params.len))
        code.SetNumLVars(locals.size)
        return code
    }

    private func Group(group: GroupSlot): Unit {
        Block(group.entry)
        let ordered = ArenaSpan(start: group.blockStart, len: group.blockLen)
        for (i in 0..ordered.len) {
            let block = body.IdAt(ordered, i)
            if (block != group.entry) { Block(block) }
        }
    }

    private func Block(block: BlockId): Unit {
        blocks[block] = code.NextIndex()
        var id = body.ReadBlock(block).firstExpr
        while (id != ARENA_INVALID_ID) {
            let row = body.ReadExpr(id)
            let kind = ArenaExprKind(row.kind)
            if (kind != ExprKind.DEBUGEXPR) {
                let dynamic = kind == ExprKind.INVOKE || kind == ExprKind.TRY_INVOKE
                if (dynamic) { code.PushOp(OpCode.NULLPTR) }
                let start = if (dynamic || kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC) { 1u32 } else { 0u32 }
                for (i in start..body.FirstSuccessor(id)) { Value(body.Operand(id, i)) }
                Instruction(id, kind)
                if (!body.IsTerminator(id) && row.result != ARENA_INVALID_ID) { LocalOp(OpCode.LVAR_SET, row.result) }
            }
            id = body.ReadLink(id).next
        }
    }

    private func LocalOp(op: OpCode, value: ValId): Unit {
        if (!locals.contains(value)) { locals[value] = locals.size }
        code.PushOp(op)
        code.PushCell(locals[value])
    }

    private func Value(id: ValId): Unit {
        let row = body.ReadValue(id)
        match (ArenaValueTag(id)) {
            case 2 => ArenaBchirLiteral(compiler, code, types, types.ReadConstant(row.meta))
            case 0 | 1 =>
                let index = code.NextIndex()
                LocalOp(OpCode.LVAR, id)
                code.AddMangledNameAnnotation(index, ArenaBchirName(types, body.ValueNames(id)[0]))
            case 4 =>
                let fn = types.ReadFunction(row.meta)
                let attrs = AttributeInfoBits(fn.attrBits)
                if (attrs.Test(Attribute.IMPORTED) && attrs.Test(Attribute.FOREIGN)) {
                    code.PushOp(OpCode.NULLPTR)
                } else {
                    ArenaRequire(fn.defined || attrs.Test(Attribute.IMPORTED), "unresolved BCHIR function operand")
                    BCHIRPushOpWithName(code, if (fn.defined) { OpCode.FUNC } else { OpCode.GVAR },
                        ArenaBchirName(types, fn.name))
                    code.PushCell(if (fn.defined) { 0xffffffff } else { 0 })
                }
            case 3 =>
                var name = ArenaBchirName(types, types.ReadGlobal(row.meta).name)
                if (name == "$has_applied_pkg_init_func") { name += "-" + compiler.bchir.packageName }
                BCHIRPushOpWithName(code, OpCode.GVAR, name)
                code.PushCell(0)
            case _ => throw IllegalArgumentException("invalid BCHIR data operand")
        }
    }

    private func WithPosition(op: OpCode, id: ExprId): Unit {
        let index = code.NextIndex()
        code.PushOp(op)
        code.AddCodePositionAnnotation(index, compiler.CHIRPos2BCHIRPos(body.DecodeLocation(body.ReadExpr(id).packedLoc)))
    }

    private func Target(id: ExprId, successor: UInt32): Unit {
        let target = body.ReadValue(body.Operand(id, body.FirstSuccessor(id) + successor)).meta
        patches.add((code.NextIndex(), target))
        code.PushCell(0)
    }

    private func TryJumps(id: ExprId): Unit {
        Target(id, 1)
        LocalOp(OpCode.LVAR_SET, body.ReadExpr(id).result)
        code.PushOp(OpCode.JUMP)
        Target(id, 0)
    }

    private func TypeCell(value: ValId): Int64 {
        let id = body.ReadValue(value).typeId
        return if (id == ARENA_INVALID_ID) { 0 } else { Int64(types.ReadType(id).kind) }
    }

    private func Switch(id: ExprId): Unit {
        var kind = ArenaWireTypeKind(UInt8(TypeCell(body.Operand(id, 0))))
        if (kind == TypeKind.TYPE_ENUM) { kind = TypeKind.TYPE_UINT64 }
        let span = body.Payload(id)
        let cases = ArrayList<(UInt64, UInt32)>()
        for (i in 1u32..span.len) {
            let key = BCHIRSwitchCaseValue(body.WordAt(span, i), kind, is32BitPointer: is32BitPointer)
            var j = cases.size
            while (j > 0 && cases[j - 1][0] > key) {
                j--
            }
            if (j > 0 && cases[j - 1][0] == key) { continue }
            cases.add((key, i), at: j)
        }
        code.PushOp(OpCode.SWITCH)
        code.PushCell(TypeKindIndex(kind))
        code.PushCell(cases.size)
        for ((key, _) in cases) { code.Push8Bytes(BCHIRCellFromUInt64(key)) }
        Target(id, 0)
        for ((_, target) in cases) { Target(id, target) }
    }

    private func Arithmetic(id: ExprId, kind: ExprKind): Unit {
        let throwing = body.IsTerminator(id)
        let unary = kind == ExprKind.NEG || kind == ExprKind.NOT || kind == ExprKind.BITNOT
        let op = if (throwing) { BCHIRBinaryExprKindWithExceptionToOpCode(PlainExprKind(kind)) }
            else if (unary) { BCHIRUnaryExprKindToOpCode(kind) } else { BCHIRBinaryExprKindToOpCode(kind) }
        WithPosition(op, id)
        code.PushCell(TypeCell(if (unary) { body.ReadExpr(id).result } else { body.Operand(id, 0) }))
        let payloadStrategy = Int64(body.WordAt(body.Payload(id), 0))
        let strategy = if (throwing && (PlainExprKind(kind) != ExprKind.DIV ||
            payloadStrategy == OverflowStrategyIndex(OverflowStrategy.NA))) {
            OverflowStrategyIndex(OverflowStrategy.THROWING)
        } else {
            payloadStrategy
        }
        code.PushCell(strategy)
        if (kind == ExprKind.LSHIFT || kind == ExprKind.RSHIFT || kind == ExprKind.TRY_LSHIFT || kind == ExprKind.TRY_RSHIFT) {
            code.PushCell(TypeCell(body.Operand(id, 1)))
        }
        if (throwing) { TryJumps(id) }
    }

    private func Allocate(id: ExprId, throwing: Bool): Unit {
        let row = types.ReadType(UInt32(body.WordAt(body.Payload(id), 0)))
        match (ArenaWireTypeKind(row.kind)) {
            case TypeKind.TYPE_STRUCT =>
                code.PushOp(if (throwing) { OpCode.ALLOCATE_STRUCT_EXC } else { OpCode.ALLOCATE_STRUCT })
                code.PushCell(Int64(types.ReadDefinition(row.defId).members.len))
            case TypeKind.TYPE_CLASS =>
                let index = code.NextIndex()
                WithPosition(if (throwing) { OpCode.ALLOCATE_CLASS_EXC } else { OpCode.ALLOCATE_CLASS }, id)
                code.AddMangledNameAnnotation(index, ArenaBchirNominalName(types, types.ReadDefinition(row.defId).name))
                var memberCount: Int64 = 0
                var def = row.defId
                let seen = HashSet<DefId>()
                while (def != ARENA_INVALID_ID) {
                    ArenaRequire(seen.add(def), "cyclic BCHIR superclass")
                    let cls = types.ReadDefinition(def)
                    memberCount += Int64(cls.members.len)
                    def = ARENA_INVALID_ID
                    let parent = cls.superClass
                    if (parent != ARENA_INVALID_ID) { def = types.ReadType(parent).defId }
                }
                code.PushCell(0)
                code.PushCell(memberCount)
            case _ => code.PushOp(if (throwing) { OpCode.ALLOCATE_EXC } else { OpCode.ALLOCATE })
        }
        if (throwing) { TryJumps(id) }
    }

    private func TypeIndex(value: ValId): Int64 {
        compiler.GetTypeIdx(table.Get(body.ReadValue(value).typeId))
    }

    private func Apply(id: ExprId): Unit {
        let count = body.FirstSuccessor(id)
        let callee = body.Operand(id, 0)
        let row = body.ReadValue(callee)
        let isForeign = if (ArenaValueTag(callee) == ARENA_FUNCTION) {
            let attrs = AttributeInfoBits(types.ReadFunction(row.meta).attrBits)
            attrs.Test(Attribute.IMPORTED) && attrs.Test(Attribute.FOREIGN)
        } else { false }
        let source = body.ValueNames(callee)[1]
        let name = if (source == ARENA_INVALID_ID) { "" } else { types.ReadString(source) }
        if (isForeign || name == "std.core:CJ_CORE_CanUseSIMD") {
            if (let Some(intrinsic) <- arenaSyscalls.get(name)) {
                WithPosition(OpCode.INTRINSIC1, id)
                code.PushCell(BCHIRIntrinsic.ToByteCodeKind(intrinsic))
                code.PushCell(0xffffffff)
            } else {
                WithPosition(OpCode.SYSCALL, id)
                code.PushCell(compiler.GetStringIdx(name))
                code.PushCell(Int64(count) - 1)
                code.PushCell(TypeIndex(body.ReadExpr(id).result))
                for (i in 1u32..count) { code.PushCell(TypeIndex(body.Operand(id, i))) }
            }
        } else if ((types.ReadType(row.typeId).flags & 2) != 0) {
            let sig = (table.Get(row.typeId) as FuncType).getOrThrow()
            WithPosition(OpCode.CAPPLY, id)
            code.PushCell(sig.GetParamTypes().size)
            code.PushCell(compiler.GetTypeIdx(sig.GetReturnType()))
            for (p in sig.GetParamTypes()) { code.PushCell(compiler.GetTypeIdx(p)) }
        } else {
            WithPosition(OpCode.APPLY, id)
            code.PushCell(Int64(count))
        }
    }

    private func Intrinsic(id: ExprId): Unit {
        let kind = ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(id), 1)))
        if (kind == IntrinsicKind.CG_UNSAFE_BEGIN || kind == IntrinsicKind.CG_UNSAFE_END || kind == IntrinsicKind.BEGIN_CATCH) { return }
        if (kind == IntrinsicKind.VARRAY_GET) {
            WithPosition(OpCode.VARRAY_GET, id)
            code.PushCell(Int64(body.OperandCount(id)) - 1)
            return
        }
        let array = kind == IntrinsicKind.ARRAY_BUILT_IN_COPY_TO || kind == IntrinsicKind.ARRAY_CLONE || kind == IntrinsicKind.ARRAY_ACQUIRE_RAW_DATA
        let element = kind == IntrinsicKind.ARRAY_GET || kind == IntrinsicKind.ARRAY_GET_UNCHECKED ||
            kind == IntrinsicKind.ARRAY_SET || kind == IntrinsicKind.ARRAY_SET_UNCHECKED
        WithPosition(if (array || element) { OpCode.INTRINSIC1 } else { OpCode.INTRINSIC0 }, id)
        code.PushCell(BCHIRIntrinsic.ToByteCodeKind(kind))
        if (array || element) {
            let raw = types.TypeArgument(body.ReadValue(body.Operand(id, 0)).typeId, 0)
            let elem = types.TypeArgument(raw, 0)
            let ty = table.Get(elem)
            let cType = ty.IsPrimitive() || ty.IsCString() || (ty.IsStruct() && types.ReadDefinition(types.ReadType(elem).defId).isCStruct)
            code.PushCell(if (cType) { compiler.GetTypeIdx(table.Get(if (array) { raw } else { elem })) } else { 0xffffffff })
        }
    }

    private func Instruction(id: ExprId, kind: ExprKind): Unit {
        let span = body.Payload(id)
        let count = Int64(body.FirstSuccessor(id))
        match (kind) {
            case ExprKind.CONSTANT => ()
            case ExprKind.TUPLE => code.PushOp(OpCode.TUPLE); code.PushCell(count)
            case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE => Allocate(id, kind == ExprKind.TRY_ALLOCATE)
            case ExprKind.LOAD => code.PushOp(OpCode.DEREF)
            case ExprKind.STORE => code.PushOp(OpCode.ASG)
            case ExprKind.GET_ELEMENT_REF | ExprKind.STORE_ELEMENT_REF | ExprKind.FIELD =>
                let op = match (kind) {
                    case ExprKind.GET_ELEMENT_REF => OpCode.GETREF
                    case ExprKind.STORE_ELEMENT_REF => OpCode.STOREINREF
                    case _ => if (span.len == 1) { OpCode.FIELD } else { OpCode.FIELD_TPL }
                }
                code.PushOp(op)
                if (op != OpCode.FIELD) { code.PushCell(Int64(span.len)) }
                for (i in 0..span.len) { code.PushCell(BCHIRCellFromUInt64(body.WordAt(span, i))) }
            case ExprKind.GOTO => code.PushOp(OpCode.JUMP); Target(id, 0)
            case ExprKind.BRANCH => code.PushOp(OpCode.BRANCH); Target(id, 0); Target(id, 1)
            case ExprKind.MULTIBRANCH => Switch(id)
            case ExprKind.EXIT =>
                let ret = body.ReadGroup(body.RootGroup()).returnValue
                if (ret == ARENA_INVALID_ID) { code.PushOp(OpCode.UNIT) }
                else { LocalOp(OpCode.LVAR, ret); code.PushOp(OpCode.DEREF) }
                code.PushOp(OpCode.RETURN)
            case ExprKind.RAISE_EXCEPTION =>
                if (body.OperandCount(id) == body.FirstSuccessor(id)) { code.PushOp(OpCode.RAISE) }
                else { code.PushOp(OpCode.RAISE_EXC); Target(id, 0) }
            case ExprKind.GET_EXCEPTION => code.PushOp(OpCode.GET_EXCEPTION)
            case ExprKind.APPLY => Apply(id)
            case ExprKind.TRY_APPLY => WithPosition(OpCode.APPLY_EXC, id); code.PushCell(count); TryJumps(id)
            case ExprKind.INVOKE | ExprKind.TRY_INVOKE =>
                let method = types.ReadFunction(body.ReadValue(body.Operand(id, 0)).meta)
                let idx = code.NextIndex()
                WithPosition(if (kind == ExprKind.INVOKE) { OpCode.INVOKE } else { OpCode.INVOKE_EXC }, id)
                code.PushCell(count - 1)
                code.PushCell(0)
                let strategy = body.WordAt(span, 2)
                let prefix = match (strategy) {
                    case 0 => ""
                    case 2 => OverflowStrategyPrefix(OverflowStrategy.WRAPPING)
                    case 3 => OverflowStrategyPrefix(OverflowStrategy.THROWING)
                    case 4 => OverflowStrategyPrefix(OverflowStrategy.SATURATING)
                    case _ => throw IllegalArgumentException("invalid invoke overflow strategy")
                }
                let name = prefix + types.ReadString(method.sourceName)
                code.AddMangledNameAnnotation(idx, MangleMethodName(name, (table.Get(method.signature) as FuncType).getOrThrow(),
                    omitFirstArg: true))
                if (kind == ExprKind.TRY_INVOKE) { TryJumps(id) }
            case ExprKind.INTRINSIC => Intrinsic(id)
            case ExprKind.BOX | ExprKind.INSTANCEOF =>
                let ty = if (kind == ExprKind.INSTANCEOF) { UInt32(body.WordAt(span, 0)) }
                    else { body.ReadValue(body.Operand(id, 0)).typeId }
                let src = if (kind == ExprKind.INSTANCEOF && ArenaWireTypeKind(types.ReadType(ty).kind) == TypeKind.TYPE_REFTYPE) {
                    types.TypeArgument(ty, 0)
                } else { ty }
                let row = types.ReadType(src)
                let name = if (row.defId == ARENA_INVALID_ID) { table.Get(src).ToString() }
                    else { ArenaBchirNominalName(types, types.ReadDefinition(row.defId).name) }
                BCHIRPushOpWithName(code, if (kind == ExprKind.INSTANCEOF) { OpCode.INSTANCEOF } else { OpCode.BOX }, name)
                code.PushCell(0)
            case ExprKind.TRY_NUMERIC_CAST | ExprKind.TRY_INTRINSIC | ExprKind.TRY_RAW_ARRAY_ALLOCATE |
                ExprKind.TRY_SPAWN | ExprKind.TRY_INVOKESTATIC | ExprKind.INVOKESTATIC | ExprKind.SPAWN |
                ExprKind.VARRAY_BUILDER | ExprKind.GET_RTTI | ExprKind.GET_RTTI_STATIC | ExprKind.CAST_TO_GENERIC |
                ExprKind.CAST_TO_CONCRETE => code.PushOp(OpCode.ABORT)
            case ExprKind.EXCLAVE => Group(body.ReadGroup(body.IdAt(body.OwnedGroups(id), 0)))
            case ExprKind.UNBOX_TO_VALUE => code.PushOp(OpCode.UNBOX)
            case ExprKind.UNBOX_TO_REF => code.PushOp(OpCode.UNBOX_REF)
            case ExprKind.START_REGION | ExprKind.END_REGION => code.PushOp(OpCode.UNIT)
            case ExprKind.RAW_ARRAY_ALLOCATE => code.PushOp(OpCode.ALLOCATE_RAW_ARRAY)
            case ExprKind.RAW_ARRAY_INIT_BY_VALUE => code.PushOp(OpCode.RAW_ARRAY_INIT_BY_VALUE)
            case ExprKind.RAW_ARRAY_LITERAL_INIT => code.PushOp(OpCode.RAW_ARRAY_LITERAL_INIT); code.PushCell(max(0, count - 1))
            case ExprKind.VARRAY => code.PushOp(OpCode.VARRAY); code.PushCell(count)
            case ExprKind.CLASS_STATIC_CAST | ExprKind.NUMERIC_CAST =>
                let src = TypeCell(body.Operand(id, 0))
                let dst = TypeCell(body.ReadExpr(id).result)
                if (src >= 1 && src <= 17 && dst >= 1 && dst <= 17) {
                    code.PushOp(OpCode.TYPECAST)
                    code.PushCell(src)
                    code.PushCell(dst)
                    code.PushCell(if (kind == ExprKind.NUMERIC_CAST) { Int64(body.WordAt(span, 0)) } else { 0 })
                }
            case _ =>
                match (ArenaOpcodePayload(kind)) {
                    case ArenaPayloadFormat.Overflow => Arithmetic(id, kind)
                    case _ => code.PushOp(OpCode.ABORT)
                }
        }
    }
}

private let arenaWireTypeKinds = [
    TypeKind.TYPE_INVALID, TypeKind.TYPE_INT8, TypeKind.TYPE_INT16, TypeKind.TYPE_INT32,
    TypeKind.TYPE_INT64, TypeKind.TYPE_INT_NATIVE, TypeKind.TYPE_UINT8, TypeKind.TYPE_UINT16,
    TypeKind.TYPE_UINT32, TypeKind.TYPE_UINT64, TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_FLOAT16,
    TypeKind.TYPE_FLOAT32, TypeKind.TYPE_FLOAT64, TypeKind.TYPE_RUNE, TypeKind.TYPE_BOOLEAN,
    TypeKind.TYPE_UNIT, TypeKind.TYPE_NOTHING, TypeKind.TYPE_VOID, TypeKind.TYPE_TUPLE,
    TypeKind.TYPE_STRUCT, TypeKind.TYPE_ENUM, TypeKind.TYPE_FUNC, TypeKind.TYPE_CLASS,
    TypeKind.TYPE_RAWARRAY, TypeKind.TYPE_VARRAY, TypeKind.TYPE_CPOINTER, TypeKind.TYPE_CSTRING,
    TypeKind.TYPE_GENERIC, TypeKind.TYPE_REFTYPE, TypeKind.TYPE_BOXTYPE, TypeKind.TYPE_THIS
]

func ArenaWireTypeKind(index: UInt8): TypeKind {
    return arenaWireTypeKinds[ArenaIndex(UInt32(index), UInt32(arenaWireTypeKinds.size))]
}

private func ArenaBchirLiteral(compiler: CHIR2BCHIR, code: BCHIRDefinition, types: ChirTypeReader, row: ConstSlot): Unit {
    match (Int64(row.kind)) {
        case 0 => code.PushOp(OpCode.NULLPTR)
        case 1 => code.PushOp(OpCode.BOOL); code.PushCell(Int64(row.bits))
        case 2 | 3 =>
            let kind = ArenaWireTypeKind(types.ReadType(row.typeId).kind)
            let op = BCHIRPrimitiveTypeKindToOpCode(kind)
            code.PushOp(op)
            match (kind) {
                case TypeKind.TYPE_FLOAT64 | TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 |
                    TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE =>
                    code.Push8Bytes(BCHIRCellFromUInt64(row.bits))
                case TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT16 =>
                    code.PushCell(Int64(Float32(Float64.fromBits(row.bits)).toBits()))
                case _ => code.PushCell(Int64(row.bits & 0xffffffffu64))
            }
        case 4 => code.PushOp(OpCode.RUNE); code.PushCell(Int64(row.bits))
        case 5 => code.PushOp(OpCode.STRING); code.PushCell(compiler.GetStringIdx(types.ReadString(UInt32(row.bits))))
        case 6 => code.PushOp(OpCode.UNIT)
        case _ => throw IllegalArgumentException("invalid arena literal kind")
    }
}

// BCHIR's public type pool and method-name ABI take Type objects. Only types
// used by those operations are projected, once per package and arena type ID.
private class ArenaBchirTypes {
    let arena: ChirTypeArena
    private let cache = HashMap<ChirTypeId, Type>()
    private let defs = HashMap<DefId, CustomTypeDef>()

    init(arena: ChirTypeArena) { this.arena = arena }

    func Get(id: ChirTypeId): Type {
        if (let Some(ty) <- cache.get(id)) { return ty }
        let row = arena.ReadType(id)
        let kind = ArenaWireTypeKind(row.kind)
        let modal = match (row.modal) {
            case 0 => ModalInfo()
            case 1 => ModalInfo(CHIRMode.MAYBE)
            case 2 => ModalInfo(CHIRMode.MUST)
            case _ => throw IllegalArgumentException("invalid type modal")
        }
        let args = ArrayList<Type>()
        for (i in 0..row.argLen) { args.add(Get(arena.TypeArgument(id, i))) }
        let ty: Type = match (kind) {
            case TypeKind.TYPE_FUNC =>
                let ret = args.remove(at: args.size - 1)
                FuncType(args, ret, hasVarLenParam: (row.flags & 1) != 0, isCFunc: (row.flags & 2) != 0, modal: modal)
            case TypeKind.TYPE_TUPLE => TupleType(args, modal: modal)
            case TypeKind.TYPE_RAWARRAY => RawArrayType(args[0], dims: row.auxBits, modal: modal)
            case TypeKind.TYPE_VARRAY => VArrayType(args[0], row.auxBits, modal: modal)
            case TypeKind.TYPE_REFTYPE => RefType(args[0])
            case TypeKind.TYPE_BOXTYPE => BoxType(args[0])
            case TypeKind.TYPE_CPOINTER => CPointerType(args[0], modal: modal)
            case TypeKind.TYPE_STRUCT => StructType((Def(row.defId) as StructDef).getOrThrow(), args, modal: modal)
            case TypeKind.TYPE_ENUM => EnumType((Def(row.defId) as EnumDef).getOrThrow(), args, modal: modal)
            case TypeKind.TYPE_CLASS => ClassType((Def(row.defId) as ClassDef).getOrThrow(), args, modal: modal)
            case TypeKind.TYPE_GENERIC => GenericType(arena.ReadString(row.nameId), arena.ReadString(UInt32(row.auxBits)), modal: modal)
            case TypeKind.TYPE_THIS => ThisType(modal: modal)
            case TypeKind.TYPE_CSTRING => CStringType(modal: modal)
            case TypeKind.TYPE_BOOLEAN => BooleanType(modal: modal)
            case TypeKind.TYPE_RUNE => RuneType(modal: modal)
            case TypeKind.TYPE_UNIT => UnitType(modal: modal)
            case TypeKind.TYPE_NOTHING => NothingType(modal: modal)
            case TypeKind.TYPE_VOID => VoidType(modal: modal)
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 => FloatType(kind, modal: modal)
            case TypeKind.TYPE_INVALID => Type(kind)
            case _ => IntType(kind, modal: modal)
        }
        cache[id] = ty
        if (let Some(generic) <- (ty as GenericType)) {
            let bounds = ArrayList<Type>()
            for (i in 0..row.auxLen) { bounds.add(Get(arena.TypeAuxiliary(id, i))) }
            generic.SetUpperBounds(bounds)
        }
        return ty
    }

    private func Def(id: DefId): CustomTypeDef {
        if (let Some(d) <- defs.get(id)) { return d }
        let row = arena.ReadDefinition(id)
        let pkg = arena.ReadString(row.packageName)
        let name = arena.ReadString(row.name)
        let src = arena.ReadString(row.sourceName)
        let result: CustomTypeDef = match (row.kind) {
            case 0 =>
                let def = StructDef(pkg, name, src)
                def.SetCStruct(row.isCStruct)
                def.SetPacked(row.isPacked)
                if (row.hasAlignment) { def.SetAlignment(Some(row.alignment)) }
                def
            case 1 => EnumDef(pkg, name, src)
            case 2 => ClassDef(pkg, name, src, isClass: !row.isInterface)
            case _ => throw IllegalArgumentException("invalid nominal type")
        }
        defs[id] = result
        return result
    }
}

private let CONST_EXCEPTIONS: Array<String> = [
    "@_CNat19ArithmeticExceptionE",
    "@_CNat5ErrorE",
    "@_CNat9ExceptionE",
    "@_CNat24IllegalArgumentExceptionE",
    "@_CNat25IndexOutOfBoundsExceptionE",
    "@_CNat18NoneValueExceptionE",
    "@_CNat17OverflowExceptionE",
]

private let CONST_FUNCTIONS: Array<String> = [
    "@_CNat19ArithmeticException6<init>Hv",
    "@_CNat19ArithmeticException6<init>HRNat6StringE",
    "@_CNat9Exception6<init>Hv",
    "@_CNat9Exception6<init>HRNat6StringE",
    "@_CNat5Error6<init>Hv",
    "@_CNat5Error6<init>HRNat6StringE",
    "@_CNat24IllegalArgumentException6<init>Hv",
    "@_CNat24IllegalArgumentException6<init>HRNat6StringE",
    "@_CNat25IndexOutOfBoundsException6<init>Hv",
    "@_CNat25IndexOutOfBoundsException6<init>HRNat6StringE",
    "@_CNat17OverflowException6<init>Hv",
    "@_CNat17OverflowException6<init>HRNat6StringE",
    "@_CNat5ArrayIhE5cloneHv",
    "@_CNat6String7toArrayHv",
]

extend CHIR2BCHIR {
    public static func CompilePackage(pkg: ChirArenaWirePackage, dest: BCHIR, sourceManager: BasicSourceManager,
        initFuncsForConstVar!: Array<FuncId> = [], forConstEval!: Bool = false, incremental!: Bool = false,
        is32BitPointer!: Bool = sizeOf<IntNative>() == 4): Unit {
        ChirArena2BCHIR(dest, sourceManager, is32BitPointer: is32BitPointer)
            .Compile(pkg, initFuncsForConstVar, forConstEval, incremental, CONST_EXCEPTIONS, CONST_FUNCTIONS)
    }

    func CHIRPos2BCHIRPos(loc: DebugLocation): BCHIRCodePosition {
        let fileName = sourceManager.GetSource(UInt64(loc.GetFileID())).path
        let fileIndex = if (let Some(index) <- fileNameToIndexMemoization.get(fileName)) {
            index
        } else {
            let index = bchir.AddFileName(fileName)
            fileNameToIndexMemoization[fileName] = index
            index
        }
        return BCHIRCodePosition(fileIndex, Int64(loc.GetBeginPos().line), Int64(loc.GetBeginPos().column))
    }

    public func GetStringIdx(value: String): Int64 {
        if (let Some(index) <- stringMemo.get(value)) {
            return index
        }
        let next = bchir.AddString(value)
        stringMemo[value] = next
        return next
    }

    public func GetTypeIdx(ty: Type): Int64 {
        let key = ty.objectId
        if (let Some(index) <- typeMemo.get(key)) {
            return index
        }
        let next = bchir.AddType(ty)
        typeMemo[key] = next
        match (ty.GetTypeKind()) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 | TypeKind.TYPE_INT32 | TypeKind.TYPE_INT64 |
                TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_UINT32 |
                TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE | TypeKind.TYPE_FLOAT16 |
                TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 | TypeKind.TYPE_BOOLEAN | TypeKind.TYPE_RUNE |
                TypeKind.TYPE_NOTHING | TypeKind.TYPE_CSTRING | TypeKind.TYPE_ENUM | TypeKind.TYPE_STRUCT |
                TypeKind.TYPE_UNIT => ()
            case TypeKind.TYPE_CPOINTER =>
                let cPointerTy = (ty as CPointerType).getOrThrow()
                let _ = GetTypeIdx(cPointerTy.GetElementType())
            case TypeKind.TYPE_TUPLE =>
                let tupleTy = (ty as TupleType).getOrThrow()
                for (elementTy in tupleTy.GetTypeArgs()) {
                    let _ = GetTypeIdx(elementTy)
                }
            case TypeKind.TYPE_FUNC =>
                let funcTy = (ty as FuncType).getOrThrow()
                for (paramTy in funcTy.GetParamTypes()) {
                    let _ = GetTypeIdx(paramTy)
                }
                let _ = GetTypeIdx(funcTy.GetReturnType())
            case TypeKind.TYPE_RAWARRAY =>
                let rawArrayTy = (ty as RawArrayType).getOrThrow()
                let _ = GetTypeIdx(rawArrayTy.GetElementType())
            case TypeKind.TYPE_REFTYPE =>
                let refTy = (ty as RefType).getOrThrow()
                let _ = GetTypeIdx(refTy.GetBaseType())
            case TypeKind.TYPE_CLASS => ()
            case _ => ()
        }
        return next
    }
}
