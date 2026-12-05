package cjcj::sema

import cjcj::ast.*
import std.collection.*
import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

@Test
class SemaMemoryPerfTest {
    @TestCase
    func lazyTySetAvoidsHashSetAndLogUntilNeeded(): Unit {
        let tm = TypeManager()
        let tys = ArrayList<Ty>()
        for (i in 0..12) {
            let decl = StructDecl()
            decl.identifier = SrcIdentifier("S${i}")
            tys.add(tm.GetStructTy(decl, []))
        }

        let set = TySet()
        @Expect(set.HasHashSet(), false)
        @Expect(set.HasTransactionLog(), false)
        @Expect(set.diff(), true)

        for (i in 0..8) {
            @Expect(set.Add(tys[i]), true)
            @Expect(set.Add(tys[i]), false)
        }
        @Expect(set.Size(), 8)
        @Expect(set.HasHashSet(), false)
        @Expect(set.HasTransactionLog(), false)
        @Expect(set.diff(), false)

        let smallClone = set.Clone()
        @Expect(smallClone.Size(), 8)
        @Expect(smallClone.HasHashSet(), false)
        @Expect(smallClone.HasTransactionLog(), false)

        for (i in 8..12) {
            @Expect(set.Add(tys[i]), true)
            @Expect(set.Add(tys[i]), false)
        }
        @Expect(set.Size(), 12)
        @Expect(set.HasHashSet(), true)
        @Expect(set.HasTransactionLog(), false)
        for (ty in tys) {
            @Expect(set.Contains(ty), true)
        }
    }

    @TestCase
    func lazyTySetTransactionalRollbackAndStashAcrossThreshold(): Unit {
        let tm = TypeManager()
        let tys = ArrayList<Ty>()
        for (i in 0..12) {
            let decl = StructDecl()
            decl.identifier = SrcIdentifier("T${i}")
            tys.add(tm.GetStructTy(decl, []))
        }

        let set = TySet([tys[0], tys[1]])
        @Expect(set.HasTransactionLog(), false)
        @Expect(set.diff(), true)

        set.Add(tys[2])
        @Expect(set.HasTransactionLog(), false)
        @Expect(set.diff(), false)
        set.reset()
        @Expect(set.Size(), 2)
        @Expect(set.Contains(tys[0]), true)
        @Expect(set.Contains(tys[1]), true)
        @Expect(set.Contains(tys[2]), false)
        @Expect(set.diff(), true)

        set.commit()
        @Expect(set.HasTransactionLog(), true)
        for (i in 2..12) {
            @Expect(set.Add(tys[i]), true)
        }
        @Expect(set.HasHashSet(), true)
        @Expect(set.Remove(tys[1]), true)
        @Expect(set.Contains(tys[1]), false)
        @Expect(set.Size(), 11)

        let version = set.stash()
        @Expect(set.Size(), 2)
        @Expect(set.Contains(tys[0]), true)
        @Expect(set.Contains(tys[1]), true)
        @Expect(set.Contains(tys[11]), false)

        set.apply(version)
        @Expect(set.Size(), 11)
        @Expect(set.Contains(tys[1]), false)
        @Expect(set.Contains(tys[11]), true)
        set.resetSoft()
    }

    @TestCase
    func concurrentLocalTypeArgumentSynthesisProducesIdenticalSolutions(): Unit {
        let parent = TypeManager()
        let boxDecl = ClassDecl()
        boxDecl.identifier = SrcIdentifier("Box")
        let paramDecl = GenericParamDecl()
        paramDecl.identifier = SrcIdentifier("T")
        let univT = parent.GetGenericsTy(paramDecl)

        let baseDecl = ClassDecl()
        baseDecl.identifier = SrcIdentifier("Base")
        let baseTy = parent.GetClassTy(baseDecl, [])
        let derivedDecl = ClassDecl()
        derivedDecl.identifier = SrcIdentifier("Derived")
        let inheritedBase = RefType()
        inheritedBase.SetTy(baseTy)
        derivedDecl.inheritedTypes.add(inheritedBase)
        let derivedTy = parent.GetClassTy(derivedDecl, [])
        univT.upperBounds.add(baseTy)

        let gcBlames = GCBlames()
        let blameMap = HashMap<Ptr<Ty>, HashSet<Node>>()
        let blameNodes = HashSet<Node>()
        blameNodes.add(paramDecl)
        blameMap[Ptr<Ty>(baseTy)] = blameNodes
        gcBlames[Ptr<Ty>(univT)] = blameMap

        let workerCount = 8
        let rounds = 40
        let barrier = Barrier(workerCount)
        let futures = ArrayList<Future<ArrayList<Int64>>>()
        for (ordinal in 0..workerCount) {
            let workerTm = parent.ForkForBodyLight(UInt64(ordinal))
            futures.add(spawn {
                barrier.wait()
                let solvedIds = ArrayList<Int64>(rounds)
                for (round in 0..rounds) {
                    workerTm.BeginBodySlot(ordinal * 100 + round)
                    let tvScope = BeginTyVarScope(workerTm)
                    try {
                        let placeholder = workerTm.AllocTyVar(srcId: "T_${ordinal}_${round}")
                        let instScope = BeginInstCtxScope(workerTm)
                        try {
                            instScope.maps.u2i.Put(univT, placeholder)
                            let argBoxTy = workerTm.GetClassTy(boxDecl, [derivedTy])
                            let paramBoxTy = workerTm.GetClassTy(boxDecl, [placeholder])
                            let pack = LocTyArgSynArgPack()
                            pack.tyVarsToSolve.add(placeholder)
                            pack.argTys.add(argBoxTy)
                            pack.paramTys.add(paramBoxTy)
                            pack.argBlames.add(Blame(style: BlameStyle.ARGUMENT))
                            pack.funcRetTy = Some(placeholder)
                            pack.retTyUB = Some(baseTy)
                            let solver = LocalTypeArgumentSynthesis(workerTm, pack, gcBlames, needDiagMsg: false)
                            let subst = solver.SynthesizeTypeArguments().getOrThrow()
                            let solvedTy = subst.Get(placeholder).getOrThrow()
                            solvedIds.add(solvedTy.objectId)
                        } finally {
                            EndInstCtxScope(instScope)
                        }
                    } finally {
                        EndTyVarScope(tvScope)
                    }
                }
                workerTm.ReleaseWorkerCaches()
                solvedIds
            })
        }

        for (future in futures) {
            let solvedIds = future.get()
            @Assert(solvedIds.size == rounds)
            for (id in solvedIds) {
                @Expect(id, derivedTy.objectId)
            }
        }
    }

    @TestCase
    func workerCacheTrimmingAndReleaseResetQueryCachesCleanly(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(0u64)
        let structTys = ArrayList<Ty>()
        for (i in 0..70) {
            let decl = StructDecl()
            decl.identifier = SrcIdentifier("W${i}")
            structTys.add(worker.GetStructTy(decl, []))
        }

        for (i in 0..66) {
            for (j in 0..64) {
                let expected = i == j
                @Expect(worker.IsSubtype(structTys[i], structTys[j]), expected)
            }
        }
        @Expect(worker.SemaQueryCacheSize() > 4096, true)

        let child = FuncDecl()
        let parentMethod = FuncDecl()
        worker.AddOverrideCache(child, parentMethod, None, None, true)
        let retained = worker.SemaQueryCacheSize()
        worker.BeginBodySlot(1)
        @Expect(worker.SemaQueryCacheSize(), retained)
        worker.TrimWorkerCachesIfLarge(limit: 4096)
        @Expect(worker.SemaQueryCacheSize() < retained, true)
        @Expect(worker.GetOverrideCache(child, parentMethod, None, None), Some(true))
        @Expect(worker.IsSubtype(structTys[0], structTys[0]), true)
        @Expect(worker.IsSubtype(structTys[0], structTys[1]), false)
        @Expect(worker.SemaQueryCacheSize() > 0, true)

        worker.ReleaseWorkerCaches()
        @Expect(worker.SemaQueryCacheSize(), 0)
    }
}
