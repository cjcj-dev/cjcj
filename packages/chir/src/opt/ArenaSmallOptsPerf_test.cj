package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, CHIR2BCHIR}
import cjcj::chir.translate.ArenaASTFixture
import cjcj::ast.Attribute as AstAttribute
import cjcj::mangle.{CHIRMangler, MAIN_INVOKE}
import cjcj::option.{GlobalOptions, OptimizationLevel, OutputMode, WasmJsBinding, WasmJsInterop}
import cjcj::utils.{REFLECT_PACKAGE_NAME, STATIC_INIT_FUNC, OverflowStrategy, OverflowStrategyIndex}
import std.collection.HashSet
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaSmallOptsPerfTest {
    @TestCase
    func forwardsRepeatedReferenceThroughPrivateStruct(): Unit {
        let f = OptPackageFixture()
        let element = ArenaOptRef(f.types, f.Nominal("Element"))
        let raw = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [element]))
        let record = f.Nominal("Buffer", kind: TypeKind.TYPE_STRUCT)
        f.Member(record, "data", raw)
        let fn = f.Fn("read", params: [element, f.int, f.int], ret: element)
        let body = fn.body
        let slot = fn.Value(ArenaOptRef(f.types, record))
        body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(record)])
        let array = fn.Value(raw)
        let alloc = body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, [fn.params[1]], result: array,
            payload: [UInt64(element)])
        let fill = body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_INIT_BY_VALUE, [array, fn.params[1], fn.params[0]],
            result: fn.Value(f.unit))
        body.AppendExpr(fn.entry, ExprKind.STORE_ELEMENT_REF, [array, slot], result: fn.Value(f.unit), payload: [0u64])
        let snapshot = fn.Value(record)
        body.AppendExpr(fn.entry, ExprKind.LOAD, [slot], result: snapshot)
        let read = fn.Block()
        fn.Jump(fn.entry, read)
        let data = fn.Value(raw)
        body.AppendExpr(read, ExprKind.FIELD, [snapshot], result: data, payload: [0u64])
        let value = fn.Value(element)
        body.AppendExpr(read, ExprKind.INTRINSIC, [data, fn.params[2]], result: value,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
        let exit = fn.Exit(read, args: [value])
        fn.Verify()
        body.Unfreeze()
        @Expect(ArenaUselessAllocateElimination.Run(body), 2)
        @Expect(body.Operand(exit, 0), fn.params[0])
        @Expect(fn.Count(ExprKind.ALLOCATE), 0)
        @Expect(!body.IsDeleted(alloc) && !body.IsDeleted(fill))
        @Expect(ArenaUselessAllocateElimination.Run(body), 0)
        fn.Verify()
    }

    @TestCase
    func preservesReadsAfterPartialFillWriteOrEscape(): Unit {
        let f = OptPackageFixture()
        let raw = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [f.int]))
        let escape = f.Decl("escape", [raw], f.unit)
        for (scenario in ["short", "write", "escape"]) {
            let fn = f.Fn(scenario, params: [f.int, f.int, f.int], ret: f.int)
            let array = fn.Value(raw)
            let length = fn.params[0]
            let size = if (scenario == "short") { fn.params[1] } else { length }
            fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, [length], result: array, payload: [UInt64(f.int)])
            fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_INIT_BY_VALUE, [array, size, fn.params[2]],
                result: fn.Value(f.unit))
            if (scenario == "write") {
                fn.body.AppendExpr(fn.entry, ExprKind.INTRINSIC, [array, fn.params[1], length], result: fn.Value(f.unit),
                    payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_SET_UNCHECKED))])
            } else if (scenario == "escape") {
                fn.Apply(fn.entry, escape, args: [array], result: fn.Value(f.unit))
            }
            let result = fn.Value(f.int)
            fn.body.AppendExpr(fn.entry, ExprKind.INTRINSIC, [array, fn.params[1]], result: result,
                payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
            let exit = fn.Exit(fn.entry, args: [result])
            @Expect(ArenaUselessAllocateElimination.Run(fn.body), 0)
            @Expect(fn.body.Operand(exit, 0), result)
            fn.Verify()
        }
    }

    @TestCase
    func preservesAliasedStructSnapshot(): Unit {
        let f = OptPackageFixture()
        let record = f.Nominal("Record", kind: TypeKind.TYPE_STRUCT)
        f.Member(record, "value", f.int)
        let address = ArenaOptRef(f.types, record)
        let fn = f.Fn("read", params: [f.int], ret: f.int)
        let slot = fn.Value(address)
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(record)])
        fn.body.AppendExpr(fn.entry, ExprKind.STORE_ELEMENT_REF, [fn.params[0], slot], result: fn.Value(f.unit),
            payload: [0u64])
        fn.Apply(fn.entry, f.Decl("mutate", [address], f.unit), args: [slot], result: fn.Value(f.unit))
        let value = fn.Value(record)
        fn.body.AppendExpr(fn.entry, ExprKind.LOAD, [slot], result: value)
        let field = fn.Value(f.int)
        fn.body.AppendExpr(fn.entry, ExprKind.FIELD, [value], result: field, payload: [0u64])
        let exit = fn.Exit(fn.entry, args: [field])
        @Expect(ArenaUselessAllocateElimination.Run(fn.body), 0)
        @Expect(fn.body.Operand(exit, 0), field)
        fn.Verify()
    }

    @TestCase
    func unitToVoidSkipsUseIndexWithoutEligibleSignature(): Unit {
        let f = OptPackageFixture()
        let leaf = f.Fn("leaf")
        leaf.Exit(leaf.entry)
        let caller = f.Fn("caller")
        caller.Apply(caller.entry, leaf.id)
        caller.Exit(caller.entry)
        leaf.Verify()
        caller.Verify()
        @Expect(ArenaSmallOpts(f.pkg, jobs: 2).RunUnit2Void(), 0)
        @Expect(f.pkg.UsesNeedRebuild())
        @Expect(f.pkg.funcUses[leaf.id].size, 1)
        @Expect(!f.pkg.UsesNeedRebuild())
    }

    @TestCase
    func unreachableSweepHandlesLiveBodiesAndRemovedBlockSlots(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("prune", params: [f.bool])
        let left = fn.Block()
        let right = fn.Block()
        let join = fn.Block()
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [fn.params[0], fn.Target(left), fn.Target(right)], payload: [0u64])
        fn.Jump(left, join)
        fn.Jump(right, join)
        fn.Exit(join)
        fn.Verify()
        let pass = ArenaSmallOpts(f.pkg, jobs: 2)
        @Expect(pass.RunRemoveUnreachableBlocks(), 0)
        fn.body.Unfreeze()
        let dead = fn.Block()
        let deadExit = fn.Exit(dead)
        fn.Verify()
        @Expect(pass.RunRemoveUnreachableBlocks(), 2)
        @Expect(fn.body.IsDeleted(deadExit))
        @Expect(pass.RunRemoveUnreachableBlocks(), 0)
        @Expect(fn.body.ReadBlock(join).predLen, 2u32)
        fn.Verify()
    }

    private func ZeroFill(f: OptPackageFixture, fn: OptBodyFixture, block: BlockId, array: ValId,
        length: ValId, element: ChirTypeId): ExprId {
        let zero = fn.Value(element)
        fn.body.AppendExpr(block, ExprKind.INTRINSIC, [], result: zero,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.OBJECT_ZERO_VALUE))])
        fn.body.AppendExpr(block, ExprKind.RAW_ARRAY_INIT_BY_VALUE, [array, length, zero], result: fn.Value(f.unit))
    }

    @TestCase
    func dropsFreshPrimitiveStructAndGenericArrayFills(): Unit {
        let f = OptPackageFixture()
        let record = f.Nominal("Record", kind: TypeKind.TYPE_STRUCT)
        f.Member(record, "field", f.int)
        for ((name, element) in [("primitive", f.int), ("struct", record), ("generic", f.Ty(TypeKind.TYPE_GENERIC))]) {
            let raw = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [element]))
            let fn = f.Fn(name)
            let length = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)
            let array = fn.Value(raw)
            let allocate = fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, [length],
                result: array, payload: [UInt64(element)])
            let initialization = ZeroFill(f, fn, fn.entry, array, length, element)
            fn.Exit(fn.entry)
            fn.Verify()
            ArenaSmallOpts(f.pkg).RunArrayLambdaOpt()
            @Expect(fn.body.IsDeleted(initialization), true)
            @Expect(fn.Count(ExprKind.INTRINSIC), 0)
            @Expect(fn.body.IsDeleted(allocate), false)
            fn.Verify()
        }
    }

    @TestCase
    func dropsTryAllocateFillOnNormalEdge(): Unit {
        let f = OptPackageFixture()
        let raw = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [f.int]))
        let fn = f.Fn("tryAllocate")
        let normal = fn.Block()
        let error = fn.Block()
        let length = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)
        let array = fn.Value(raw)
        let allocate = fn.body.AppendExpr(fn.entry, ExprKind.TRY_RAW_ARRAY_ALLOCATE,
            [length, fn.Target(normal), fn.Target(error)], result: array, payload: [UInt64(f.int)])
        let initialization = ZeroFill(f, fn, normal, array, length, f.int)
        fn.Exit(normal)
        fn.Exit(error)
        fn.Verify()
        ArenaSmallOpts(f.pkg).RunArrayLambdaOpt()
        @Expect(fn.body.IsDeleted(initialization), true)
        @Expect(fn.Count(ExprKind.INTRINSIC), 0)
        @Expect(fn.body.IsDeleted(allocate), false)
        @Expect(fn.body.Operand(allocate, 2), fn.Target(error))
        fn.Verify()
    }

    @TestCase
    func keepsFillsOnParametersAliasesAndPreviouslyWrittenArrays(): Unit {
        let f = OptPackageFixture()
        let element = ArenaOptRef(f.types, f.Nominal("Object"))
        let raw = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_RAWARRAY, args: [element]))
        let fn = f.Fn("writes", params: [raw, element])
        let array = fn.Value(raw)
        let length = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 1)
        fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_ALLOCATE, [length], result: array, payload: [UInt64(element)])
        let alias = fn.Value(raw)
        fn.body.AppendExpr(fn.entry, ExprKind.RAW_ARRAY_LITERAL_INIT, [array, fn.params[1]], result: alias)
        let parameterFill = ZeroFill(f, fn, fn.entry, fn.params[0], length, element)
        let aliasFill = ZeroFill(f, fn, fn.entry, alias, length, element)
        let afterWrite = ZeroFill(f, fn, fn.entry, array, length, element)
        fn.Exit(fn.entry)
        fn.Verify()
        @Expect(ArenaSmallOpts(f.pkg).RunArrayLambdaOpt(), 0)
        for (fill in [parameterFill, aliasFill, afterWrite]) { @Expect(fn.body.IsDeleted(fill), false) }
        fn.Verify()
    }

    @TestCase
    func removesUnusedMonomorphizedMethodAndKeepsImplicitRoots(): Unit {
        let f = OptPackageFixture()
        let cls = f.Nominal("Container")
        let owner = f.types.ReadType(cls).defId
        let privateAttr = 1u64 << AttributeIndex(Attribute.PRIVATE)
        let publicAttr = 1u64 << AttributeIndex(Attribute.PUBLIC)
        let monoAttrs = publicAttr | (1u64 << AttributeIndex(Attribute.GENERIC_INSTANTIATED)) |
            (1u64 << AttributeIndex(Attribute.NO_REFLECT_INFO))
        let dead = f.Fn("specialized", owner: owner, attrs: monoAttrs)
        let virtualMethod = f.Fn("dispatch", owner: owner, attrs: privateAttr)
        let finalizer = f.Fn("finalize", owner: owner, attrs: privateAttr, kind: FuncKind.FINALIZER)
        let staticInit = f.Fn(STATIC_INIT_FUNC, owner: owner, attrs: privateAttr)
        var staticInitRow = f.types.ReadFunction(staticInit.id)
        staticInitRow.isStaticInit = true
        f.types.SetFunction(staticInit.id, staticInitRow)
        let entry = f.Fn("entry", attrs: privateAttr, kind: FuncKind.MAIN_ENTRY)
        let publicMethod = f.Fn("publicMethod", owner: owner, attrs: publicAttr)
        let methods = [virtualMethod.id, finalizer.id, staticInit.id, publicMethod.id]
        var def = f.types.ReadDefinition(owner)
        def.methods = f.types.StoreDeclarationIds([dead.id].concat(methods))
        f.types.SetDefinition(owner, def)
        f.Table(cls, cls, virtualMethod.id, virtualMethod.id)
        for (fn in [dead, virtualMethod, finalizer, staticInit, entry, publicMethod]) {
            fn.Exit(fn.entry)
            fn.Verify()
        }
        @Expect(f.pkg.funcUses.contains(dead.id), false)
        ArenaSmallOpts(f.pkg).RunUselessFuncElimination()
        @Expect(f.pkg.HasBody(dead.id), false)
        @Expect(f.types.ReadFunction(dead.id).defined, false)
        let remaining = f.types.ReadDefinition(owner).methods
        @Expect(remaining.len, UInt32(methods.size))
        for (fn in methods.concat([entry.id])) { @Expect(f.pkg.HasBody(fn), true) }
    }

    @TestCase
    func executableEliminationKeepsMainInvoke(): Unit {
        let f = ArenaASTFixture()
        f.options.optimizationLevel = OptimizationLevel.O2
        let sourceMain = f.Add("sourceMain", [f.Integer(0)], f.intTy)
        sourceMain.EnableAttr(AstAttribute.MAIN_ENTRY)
        let wrapper = f.Add(MAIN_INVOKE, [f.Call(sourceMain, f.intTy, [])], f.intTy)
        wrapper.isMainInvoke = true
        wrapper.mangledName = CHIRMangler(false).MangleEntryFunction(wrapper).getOrThrow()
        wrapper.rawMangleName = wrapper.mangledName
        let dead = f.Add("dead", [f.Integer(1)], f.intTy)
        let lower = f.Lowerer()
        let pkg = lower.BuildArenaPackage(f.ast)
        let cache = lower.GetGlobalCache()
        let wrapperId = cache.Get(wrapper).FunctionId().getOrThrow()
        let deadId = cache.Get(dead).FunctionId().getOrThrow()
        @Assert(pkg.HasBody(wrapperId))
        @Assert(pkg.HasBody(deadId))
        @Assert(pkg.typeArena.ReadFunction(deadId).kind, UInt8(FuncKindIndex(FuncKind.DEFAULT)))
        @Assert(!pkg.funcUses.contains(wrapperId))

        ArenaSmallOpts(pkg).RunUselessFuncElimination(compileExecutable: true)

        @Expect(!pkg.HasBody(deadId))
        @Expect(!pkg.typeArena.ReadFunction(deadId).defined)
        @Expect(pkg.HasBody(wrapperId))
        @Expect(pkg.typeArena.ReadFunction(wrapperId).defined)
        let code = BCHIR()
        CHIR2BCHIR.CompilePackage(pkg.ToWirePackage(), code, f.sources)
        @Expect(code.GetMainMangledName(), sourceMain.mangledName)
    }

    @TestCase
    func keepsUnusedPrivateFunctionsThatTheHostCalls(): Unit {
        let f = OptPackageFixture()
        let privateAttr = 1u64 << AttributeIndex(Attribute.PRIVATE)
        let adapter = f.Fn(GLOBAL_VALUE_PREFIX + "adapter", attrs: privateAttr)
        let dead = f.Fn("dead", attrs: privateAttr)
        for (fn in [adapter, dead]) { fn.Exit(fn.entry); fn.Verify() }
        ArenaSmallOpts(f.pkg).RunUselessFuncElimination(hostTargets: HashSet<String>(["adapter"]))
        @Expect(f.pkg.HasBody(adapter.id), true)
        @Expect(f.types.ReadFunction(adapter.id).defined, true)
        @Expect(f.pkg.HasBody(dead.id), false)
    }

    @TestCase
    func collectExternalReachableRootsPreservesAllExternalContractsAndDropsDeadPrivate(): Unit {
        let f = OptPackageFixture()
        let privateAttr = 1u64 << AttributeIndex(Attribute.PRIVATE)
        let jsAdapter = f.Fn(GLOBAL_VALUE_PREFIX + "js_private_adapter", attrs: privateAttr)
        let jsPrefixed = f.Fn(GLOBAL_VALUE_PREFIX + "js_prefixed_target", attrs: privateAttr)
        let cExport = f.Fn("c_wit_export", attrs: privateAttr)
        var cSig = f.types.ReadType(f.types.ReadFunction(cExport.id).signature)
        cSig.flags = cSig.flags | 2u16
        var cRow = f.types.ReadFunction(cExport.id)
        cRow.signature = f.types.InternType(cSig, [f.unit])
        f.types.SetFunction(cExport.id, cRow)
        let finalizer = f.Fn("cls_finalizer", attrs: privateAttr, kind: FuncKind.FINALIZER)
        let nativeEntry = f.Fn("native_entry", attrs: privateAttr, kind: FuncKind.NATIVE_ENTRY)
        let javaExport = f.Fn("java_export", attrs: privateAttr | (1u64 << AttributeIndex(Attribute.JAVA_EXPORT)))
        let objcExport = f.Fn("objc_export", attrs: privateAttr | (1u64 << AttributeIndex(Attribute.OBJ_C_EXPORT)))
        let runtimeFn = f.Fn("rt_hook", attrs: privateAttr)
        var rtRow = f.types.ReadFunction(runtimeFn.id)
        rtRow.attrHigh = rtRow.attrHigh | (1u64 << UInt64(AttributeIndex(Attribute.RUNTIME_FN) - 64))
        f.types.SetFunction(runtimeFn.id, rtRow)
        let dead = f.Fn("dead_private_helper", attrs: privateAttr)
        for (fn in [jsAdapter, jsPrefixed, cExport, finalizer, nativeEntry, javaExport, objcExport, runtimeFn, dead]) {
            fn.Exit(fn.entry)
            fn.Verify()
        }

        let opts = GlobalOptions()
        opts.outputMode = OutputMode.EXECUTABLE
        opts.wasmJsInterop = Some(WasmJsInterop("", [], [
            WasmJsBinding("func", "js_private_adapter", "cjw_adapter", "Unit", []),
            WasmJsBinding("func", GLOBAL_VALUE_PREFIX + "js_prefixed_target", "cjw_prefixed", "Unit", [])
        ]))
        let roots = CollectExternalReachableRoots(f.pkg, opts)
        for (fn in [jsAdapter, jsPrefixed, cExport, finalizer, nativeEntry, javaExport, objcExport, runtimeFn]) {
            @Expect(roots.contains(fn.id), true)
        }
        @Expect(roots.contains(dead.id), false)

        ArenaSmallOpts(f.pkg).RunUselessFuncElimination(opts)
        for (fn in [jsAdapter, jsPrefixed, cExport, finalizer, nativeEntry, javaExport, objcExport, runtimeFn]) {
            @Expect(f.pkg.HasBody(fn.id), true)
        }
        @Expect(f.pkg.HasBody(dead.id), false)
    }

    @TestCase
    func removesUnusedSourceImportAndKeepsReferencedSourceImport(): Unit {
        let f = OptPackageFixture()
        let imported = 1u64 << AttributeIndex(Attribute.IMPORTED)
        let dead = f.Fn("unusedImported", pkgName: "dependency", attrs: imported)
        let live = f.Fn("usedImported", pkgName: "dependency", attrs: imported)
        let caller = f.Fn("entry", kind: FuncKind.MAIN_ENTRY)
        for (fn in [dead, live]) { f.pkg.srcCodeImportedFuncs.add(fn.id) }
        caller.Apply(caller.entry, live.id)
        for (fn in [dead, live, caller]) { fn.Exit(fn.entry); fn.Verify() }
        ArenaSmallOpts(f.pkg).RunUselessFuncElimination()
        @Expect(f.pkg.HasBody(dead.id), false)
        @Expect(f.pkg.HasBody(live.id), true)
        @Expect(f.pkg.HasBody(caller.id), true)
    }

    @TestCase
    func executableVisibilityKeepsReflectionAndForeignRoots(): Unit {
        let f = OptPackageFixture()
        f.Nominal("TypeInfo", pkgName: REFLECT_PACKAGE_NAME)
        let publicAttr = 1u64 << AttributeIndex(Attribute.PUBLIC)
        let hidden = publicAttr | (1u64 << AttributeIndex(Attribute.NO_REFLECT_INFO))
        let reflected = f.Fn("reflected", attrs: publicAttr)
        let foreignFn = f.Fn("foreignFn", attrs: hidden | (1u64 << AttributeIndex(Attribute.FOREIGN)))
        let cFunc = f.Fn("cFunc", attrs: hidden)
        var cSignature = f.types.ReadType(f.types.ReadFunction(cFunc.id).signature)
        cSignature.flags = cSignature.flags | 2u16
        var cRow = f.types.ReadFunction(cFunc.id)
        cRow.signature = f.types.InternType(cSignature, [f.unit])
        f.types.SetFunction(cFunc.id, cRow)

        let linkages = [CHIRFB_LINKAGE_INTERNAL, CHIRFB_LINKAGE_EXTERNAL, CHIRFB_LINKAGE_LINKONCE_ODR,
            CHIRFB_LINKAGE_WEAK_ODR]
        let unused = Array<OptBodyFixture>(linkages.size, { i =>
            let fn = f.Fn("unused" + i.toString(), attrs: hidden)
            var row = f.types.ReadFunction(fn.id)
            row.linkage = UInt8(linkages[i])
            f.types.SetFunction(fn.id, row)
            fn
        })
        for (fn in unused.concat([reflected, cFunc, foreignFn])) { fn.Exit(fn.entry); fn.Verify() }
        let opt = ArenaSmallOpts(f.pkg)
        @Expect(opt.RunUselessFuncElimination(compileExecutable: false), 0)
        for (fn in unused) { @Expect(f.pkg.HasBody(fn.id), true) }
        opt.RunUselessFuncElimination(compileExecutable: true)
        for (fn in unused) { @Expect(f.pkg.HasBody(fn.id), false) }
        for (fn in [reflected, cFunc, foreignFn]) { @Expect(f.pkg.HasBody(fn.id), true) }
    }

    @TestCase
    func deadNumericCastKeepsOverflowAndRuneChecks(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("casts", params: [f.int])
        let target = f.Ty(TypeKind.TYPE_INT8)
        let safe = fn.body.AppendExpr(fn.entry, ExprKind.NUMERIC_CAST, fn.params, result: fn.Value(target),
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
        let throwing = fn.body.AppendExpr(fn.entry, ExprKind.NUMERIC_CAST, fn.params, result: fn.Value(target),
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))])
        let rune = fn.body.AppendExpr(fn.entry, ExprKind.NUMERIC_CAST, fn.params, result: fn.Value(f.Ty(TypeKind.TYPE_RUNE)),
            payload: [0u64])
        fn.Exit(fn.entry)
        fn.Verify()
        ArenaSmallOpts(f.pkg).RunDeadCodeElimination()
        @Expect(fn.body.IsDeleted(safe), true)
        @Expect(fn.body.IsDeleted(throwing), false)
        @Expect(fn.body.IsDeleted(rune), false)
        fn.Verify()
    }

    @TestCase
    func deadCodeEliminationPreservesCheckedNaAndNonLocalLoads(): Unit {
        let f = OptPackageFixture()
        let refInt = f.types.GetRefTy(f.int)
        let fn = f.Fn("dceSound", params: [f.int, refInt])
        let addChecked = fn.body.AppendExpr(fn.entry, ExprKind.ADD, [fn.params[0], fn.params[0]],
            result: fn.Value(f.int), payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.CHECKED))])
        let addNa = fn.body.AppendExpr(fn.entry, ExprKind.ADD, [fn.params[0], fn.params[0]],
            result: fn.Value(f.int), payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.NA))])
        let addWrap = fn.body.AppendExpr(fn.entry, ExprKind.ADD, [fn.params[0], fn.params[0]],
            result: fn.Value(f.int), payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
        let castChecked = fn.body.AppendExpr(fn.entry, ExprKind.NUMERIC_CAST, [fn.params[0]],
            result: fn.Value(f.Ty(TypeKind.TYPE_INT8)),
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.CHECKED))])
        let localAlloc = fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: fn.Value(refInt),
            payload: [UInt64(f.int)])
        let localLoad = fn.body.AppendExpr(fn.entry, ExprKind.LOAD, [fn.body.ReadExpr(localAlloc).result],
            result: fn.Value(f.int))
        let paramLoad = fn.body.AppendExpr(fn.entry, ExprKind.LOAD, [fn.params[1]], result: fn.Value(f.int))
        fn.Exit(fn.entry)
        fn.Verify()
        ArenaSmallOpts(f.pkg).RunDeadCodeElimination()
        @Expect(fn.body.IsDeleted(addChecked), false)
        @Expect(fn.body.IsDeleted(addNa), false)
        @Expect(fn.body.IsDeleted(addWrap), true)
        @Expect(fn.body.IsDeleted(castChecked), false)
        @Expect(fn.body.IsDeleted(localLoad), true)
        @Expect(fn.body.IsDeleted(paramLoad), false)
        fn.Verify()
    }

    @TestCase
    func nativeIntegerOverflowAndConstAnalysisRespect32BitTarget(): Unit {
        let ov32 = OverflowChecker.IsIntOverflow(TypeKind.TYPE_INT_NATIVE, ExprKind.ADD,
            Int64(Int32.Max), 1, OverflowStrategy.THROWING, is32BitPointer: true)
        @Expect(ov32.isOverflow, true)
        let ov64 = OverflowChecker.IsIntOverflow(TypeKind.TYPE_INT_NATIVE, ExprKind.ADD,
            Int64(Int32.Max), 1, OverflowStrategy.THROWING, is32BitPointer: false)
        @Expect(ov64.isOverflow, false)
        @Expect(ov64.value, Int64(Int32.Max) + 1)

        let f = OptPackageFixture()
        let intNat = f.Ty(TypeKind.TYPE_INT_NATIVE)
        let fn = f.Fn("nativeAdd")
        let max32 = fn.body.CreateValue(ARENA_LITERAL, intNat, meta: f.types.InternIntConstant(intNat, Int64(Int32.Max)))
        let one = fn.body.CreateValue(ARENA_LITERAL, intNat, meta: f.types.InternIntConstant(intNat, 1))
        let sum = fn.body.AppendExpr(fn.entry, ExprKind.ADD, [max32, one], result: fn.Value(intNat),
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
        fn.Exit(fn.entry)
        fn.Verify()
        let sumVal = fn.body.ReadExpr(sum).result
        let cell32 = ArenaConstAnalysis(fn.body, is32BitPointer: true).Value(sumVal)
        let cell64 = ArenaConstAnalysis(fn.body, is32BitPointer: false).Value(sumVal)
        @Expect(cell32.IsConstant(), true)
        @Expect(cell64.IsConstant(), true)
        @Expect(cell32.value != cell64.value, true)
    }
}
