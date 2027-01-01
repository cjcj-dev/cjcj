package cjcj::chir.opt

import cjcj::chir.*
import std.collection.{ArrayList, HashMap}

enum ArenaGlobalConst {
    | Scalar(UInt8, ArenaInterval)
    | Aggregate(Array<Option<ArenaGlobalConst>>)
}

enum ArenaAggFact {
    | Empty
    | Unknown
    | TupleExpr(ExprId)
    | Global(GlobalId, UInt64, ArenaGlobalConst)
}

func IsAggEmpty(fact: ArenaAggFact): Bool {
    match (fact) {
        case ArenaAggFact.Empty => true
        case _ => false
    }
}

func SameAgg(a: ArenaAggFact, b: ArenaAggFact): Bool {
    match ((a, b)) {
        case (ArenaAggFact.Empty, ArenaAggFact.Empty) => true
        case (ArenaAggFact.Unknown, ArenaAggFact.Unknown) => true
        case (ArenaAggFact.TupleExpr(x), ArenaAggFact.TupleExpr(y)) => x == y
        case (ArenaAggFact.Global(x, px, _), ArenaAggFact.Global(y, py, _)) => x == y && px == py
        case _ => false
    }
}

func JoinAgg(a: ArenaAggFact, b: ArenaAggFact): ArenaAggFact {
    if (SameAgg(a, b)) { return a }
    return ArenaAggFact.Unknown
}

class ArenaGlobalStoreCapture {
    var count: Int64 = 0
    var exported: Option<ArenaGlobalConst> = None
}

func ArenaBuildGlobalConsts(pkg: ChirArenaPackage, names: ArenaArrayNames, targetPtrBits: UInt64): HashMap<GlobalId, ArenaGlobalConst> {
    let result = HashMap<GlobalId, ArenaGlobalConst>()
    let types = pkg.typeArena
    let initGlobals = ArrayList<(GlobalId, FuncId)>()
    for (g in pkg.globals) {
        let row = types.ReadGlobal(g)
        let attrs = (row.attrBits, row.attrHigh)
        if (!ArenaHasAttr(attrs, Attribute.READONLY)) { continue }
        if (ArenaHasAttr(attrs, Attribute.IMPORTED) && !ArenaHasAttr(attrs, Attribute.CONST)) { continue }
        if (row.initializerKind == 1 && row.initializer != ARENA_INVALID_ID) {
            let literal = types.ReadConstant(row.initializer)
            if (literal.typeId == ARENA_INVALID_ID) { continue }
            let ty = types.ReadType(literal.typeId)
            let declared = ArenaNumber(ty.kind, targetPtrBits: targetPtrBits)
            if (literal.kind == 3 && declared.IsFloat()) {
                let bits = CutOffHighBits(Float64.fromBits(literal.bits), ArenaWireTypeKind(declared.kind)).toBits()
                result[g] = ArenaGlobalConst.Scalar(declared.kind, ArenaInterval(bits, bits))
            } else if ((literal.kind == 1 || literal.kind == 2) && declared.width != 0) {
                let rank = declared.Rank(literal.bits)
                result[g] = ArenaGlobalConst.Scalar(declared.kind, ArenaInterval(rank, rank))
            }
        } else if (row.initializerKind == 2 && row.initializer != ARENA_INVALID_ID &&
            !ArenaHasAttr(attrs, Attribute.IMPORTED)) {
            if (row.typeId == ARENA_INVALID_ID) { continue }
            var baseTy = row.typeId
            if (types.ReadType(baseTy).kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
                baseTy = types.TypeArgument(baseTy, 0)
            }
            let baseKind = types.ReadType(baseTy).kind
            let num = ArenaNumber(baseKind, targetPtrBits: targetPtrBits)
            if (num.width != 0 || num.IsFloat() ||
                baseKind == UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE)) ||
                baseKind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM))) {
                initGlobals.add((g, row.initializer))
            }
        }
    }
    for ((g, initFn) in initGlobals) {
        let initBody = pkg.GetBody(initFn) ?? continue
        if (initBody.RootGroup() == ARENA_INVALID_ID) { continue }
        let analysis = ArenaRangeAnalysis(initBody, names, false, targetPtrBits, globalConsts: Some(result))
        let capture = ArenaGlobalStoreCapture()
        analysis.VisitExpressions({ e, kind, _ =>
            if (kind == ExprKind.STORE) {
                let dst = initBody.Operand(e, 1)
                if (ArenaValueTag(dst) == ARENA_GLOBAL && initBody.ReadValue(dst).meta == g) {
                    capture.count++
                    if (capture.count == 1) {
                        capture.exported = analysis.ExportConst(initBody.Operand(e, 0))
                    } else {
                        capture.exported = None
                    }
                }
            }
        })
        if (capture.count == 1) {
            if (let Some(gc) <- capture.exported) {
                result[g] = gc
            }
        }
    }
    return result
}
