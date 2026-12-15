import std.collection.*

interface Named {
    func tag(): Int64
}

open class BaseNode <: Named {
    public var id: Int64
    public init(id: Int64) {
        this.id = id
    }
    public open func tag(): Int64 { id }
}

class SubNode <: BaseNode {
    public var extra: Int64
    public init(id: Int64, extra: Int64) {
        super(id)
        this.extra = extra
    }
    public override func tag(): Int64 { id + extra }
}

struct PairStruct <: Named {
    public let a: Int64
    public let b: BaseNode
    public init(a: Int64, b: BaseNode) {
        this.a = a
        this.b = b
    }
    public func tag(): Int64 { a + b.id }
}

func check(cond: Bool, msg: String): Unit {
    if (!cond) {
        throw Exception("FAIL: " + msg)
    }
}

func makeGenericId<T>(): (T) -> T {
    return { x: T => x }
}

func makeGenericStoreLoad<T>(): (T) -> T {
    return { x: T =>
        let list = ArrayList<T>()
        list.add(x)
        return list[0]
    }
}

func makeGenericCapturingConcrete<T>(captured: T): (Option<BaseNode>) -> Option<BaseNode> where T <: Named {
    return { opt: Option<BaseNode> =>
        match (opt) {
            case Some(n) => Some(BaseNode(n.id + captured.tag()))
            case None => Some(BaseNode(captured.tag()))
        }
    }
}

func testOptionClass(): Unit {
    let cb: Option<(Option<BaseNode>, Option<BaseNode>) -> Option<BaseNode>> = Some({ a: Option<BaseNode>, b: Option<BaseNode> =>
        match ((a, b)) {
            case (Some(x), Some(y)) => Some(BaseNode(x.id + y.id))
            case (Some(x), None) => Some(BaseNode(x.id * 10))
            case (None, Some(y)) => Some(BaseNode(y.id * 100))
            case (None, None) => None
        }
    })
    let f = cb.getOrThrow()
    check(f(Some(BaseNode(3)), Some(BaseNode(4))).getOrThrow().id == 7, "optClass Some+Some")
    check(f(Some(BaseNode(3)), None).getOrThrow().id == 30, "optClass Some+None")
    check(f(None, Some(BaseNode(4))).getOrThrow().id == 400, "optClass None+Some")
    check(f(None, None).isNone(), "optClass None+None")
}

func testOptionInterface(): Unit {
    let cb: Option<(Option<Named>) -> Option<Named>> = Some({ x: Option<Named> =>
        match (x) {
            case Some(n) => Some(SubNode(n.tag(), 5))
            case None => None
        }
    })
    let f = cb.getOrThrow()
    check(f(Some(BaseNode(10))).getOrThrow().tag() == 15, "optIface Some(Base)")
    check(f(Some(PairStruct(2, BaseNode(8)))).getOrThrow().tag() == 15, "optIface Some(Struct)")
    check(f(None).isNone(), "optIface None")
}

func testNestedOptionOptionClass(): Unit {
    let cb: Option<(Option<Option<BaseNode>>) -> Option<Option<BaseNode>>> = Some({ x: Option<Option<BaseNode>> =>
        match (x) {
            case None => Some(None)
            case Some(None) => Some(Some(BaseNode(99)))
            case Some(Some(n)) => if (n.id == 0) { None } else { Some(Some(BaseNode(n.id + 1))) }
        }
    })
    let f = cb.getOrThrow()
    let r1 = f(None)
    check(r1.isSome() && r1.getOrThrow().isNone(), "nested None -> Some(None)")
    let r2 = f(Some(None))
    check(r2.isSome() && r2.getOrThrow().getOrThrow().id == 99, "nested Some(None) -> Some(Some(99))")
    let r3 = f(Some(Some(BaseNode(0))))
    check(r3.isNone(), "nested Some(Some(0)) -> None")
    let r4 = f(Some(Some(BaseNode(41))))
    check(r4.getOrThrow().getOrThrow().id == 42, "nested Some(Some(41)) -> Some(Some(42))")
}

func testOptionStructAndInt64(): Unit {
    let sCb: Option<(Option<PairStruct>) -> Option<PairStruct>> = Some({ x: Option<PairStruct> =>
        match (x) {
            case Some(p) => Some(PairStruct(p.a + 1, BaseNode(p.b.id + 2)))
            case None => None
        }
    })
    let sf = sCb.getOrThrow()
    let sr = sf(Some(PairStruct(10, BaseNode(20)))).getOrThrow()
    check(sr.a == 11 && sr.b.id == 22, "optStruct Some")
    check(sf(None).isNone(), "optStruct None")

    let iCb: Option<(Option<Int64>) -> Option<Int64>> = Some({ x: Option<Int64> =>
        match (x) {
            case Some(v) => Some(v * 3)
            case None => None
        }
    })
    let inf = iCb.getOrThrow()
    check(inf(Some(7)).getOrThrow() == 21, "optInt Some")
    check(inf(None).isNone(), "optInt None")
}

func testGenericClosuresSlowPath(): Unit {
    // Generic lambdas have slot1 == null, so adapting from $Cg -> $Ci MUST fall back to $Cw -> $g.
    let idOptClass: Option<(Option<BaseNode>) -> Option<BaseNode>> = Some(makeGenericId<Option<BaseNode>>())
    let slOptClass: Option<(Option<BaseNode>) -> Option<BaseNode>> = Some(makeGenericStoreLoad<Option<BaseNode>>())
    check(idOptClass.getOrThrow()(Some(BaseNode(17))).getOrThrow().id == 17, "genId OptClass Some")
    check(idOptClass.getOrThrow()(None).isNone(), "genId OptClass None")
    check(slOptClass.getOrThrow()(Some(BaseNode(23))).getOrThrow().id == 23, "genSL OptClass Some")
    check(slOptClass.getOrThrow()(None).isNone(), "genSL OptClass None")

    let slNested: Option<(Option<Option<BaseNode>>) -> Option<Option<BaseNode>>> =
        Some(makeGenericStoreLoad<Option<Option<BaseNode>>>())
    check(slNested.getOrThrow()(None).isNone(), "genSL Nested None")
    let sn = slNested.getOrThrow()(Some(None))
    check(sn.isSome() && sn.getOrThrow().isNone(), "genSL Nested Some(None)")
    check(slNested.getOrThrow()(Some(Some(BaseNode(55)))).getOrThrow().getOrThrow().id == 55, "genSL Nested Some(Some)")

    let slStruct: Option<(Option<PairStruct>) -> Option<PairStruct>> =
        Some(makeGenericStoreLoad<Option<PairStruct>>())
    check(slStruct.getOrThrow()(None).isNone(), "genSL OptStruct None")
    check(slStruct.getOrThrow()(Some(PairStruct(4, BaseNode(5)))).getOrThrow().tag() == 9, "genSL OptStruct Some")

    let slInt: Option<(Option<Int64>) -> Option<Int64>> = Some(makeGenericStoreLoad<Option<Int64>>())
    check(slInt.getOrThrow()(None).isNone(), "genSL OptInt None")
    check(slInt.getOrThrow()(Some(88)).getOrThrow() == 88, "genSL OptInt Some")
}

func testSubtypeVarianceSlowPath(): Unit {
    // (Named) -> SubNode upcast to (SubNode) -> Named has different superTypeInfo!
    // superTypeInfo != expectedTi MUST trigger slow path ($Cw -> $g) cleanly.
    let orig: (Named) -> SubNode = { n: Named => SubNode(n.tag() + 1, n.tag() + 2) }
    let origCoerced: (SubNode) -> Named = orig
    let upcasted: Option<(SubNode) -> Named> = Some(origCoerced)
    let res = upcasted.getOrThrow()(SubNode(10, 20))
    // n.tag() = 30 -> SubNode(31, 32) -> tag() = 63
    check(res.tag() == 63, "variance (Named)->SubNode as (SubNode)->Named")

    // (BaseNode) -> SubNode upcast to (SubNode) -> BaseNode
    let clsOrig: (BaseNode) -> SubNode = { b: BaseNode => SubNode(b.id, 100) }
    let clsCoerced: (SubNode) -> BaseNode = clsOrig
    let clsUp: Option<(SubNode) -> BaseNode> = Some(clsCoerced)
    check(clsUp.getOrThrow()(SubNode(5, 7)).tag() == 105, "variance (Base)->Sub as (Sub)->Base")

    // (Any) -> SubNode upcast to (BaseNode) -> Any
    let anyOrig: (Any) -> SubNode = { a: Any =>
        match (a) {
            case n: BaseNode => SubNode(n.id, 50)
            case _ => SubNode(-1, 0)
        }
    }
    let anyCoerced: (BaseNode) -> Any = anyOrig
    let anyUp: Option<(BaseNode) -> Any> = Some(anyCoerced)
    let anyRes = anyUp.getOrThrow()(BaseNode(7))
    match (anyRes) {
        case s: SubNode => check(s.tag() == 57, "variance (Any)->SubNode as (BaseNode)->Any")
        case _ => check(false, "variance (Any)->SubNode returned wrong type")
    }
}

func testGenericCapturingConcreteClosure(): Unit {
    let c1: Option<(Option<BaseNode>) -> Option<BaseNode>> =
        Some(makeGenericCapturingConcrete<SubNode>(SubNode(10, 20)))
    let c2: Option<(Option<BaseNode>) -> Option<BaseNode>> =
        Some(makeGenericCapturingConcrete<PairStruct>(PairStruct(3, BaseNode(4))))
    check(c1.getOrThrow()(Some(BaseNode(5))).getOrThrow().id == 35, "genCapConcrete SubNode Some")
    check(c1.getOrThrow()(None).getOrThrow().id == 30, "genCapConcrete SubNode None")
    check(c2.getOrThrow()(Some(BaseNode(5))).getOrThrow().id == 12, "genCapConcrete Struct Some")
    check(c2.getOrThrow()(None).getOrThrow().id == 7, "genCapConcrete Struct None")
}

func testArrayListEscapingClosuresStress(): Unit {
    let walkers = ArrayList<Option<(Option<BaseNode>, Option<BaseNode>) -> Option<BaseNode>>>()
    for (k in 0..4) {
        let delta = k + 1
        walkers.add(Some({ cur: Option<BaseNode>, parent: Option<BaseNode> =>
            let a = match (cur) {
                case Some(n) => n.id
                case None => 0
            }
            let b = match (parent) {
                case Some(p) => p.id
                case None => 0
            }
            if ((a + b + delta) % 7 == 0) { None } else { Some(BaseNode(a + b + delta)) }
        }))
    }
    var sum: Int64 = 0
    var cur: Option<BaseNode> = Some(BaseNode(1))
    for (i in 0..50000) {
        let parent: Option<BaseNode> = if (i % 3 == 0) { None } else { Some(BaseNode(i % 13)) }
        let out = walkers[i % 4].getOrThrow()(cur, parent)
        match (out) {
            case Some(n) =>
                sum += n.id
                cur = Some(BaseNode(n.id % 100))
            case None =>
                cur = None
        }
    }
    check(sum > 0, "stress sum positive: ${sum}")
}

main() {
    testOptionClass()
    testOptionInterface()
    testNestedOptionOptionClass()
    testOptionStructAndInt64()
    testGenericClosuresSlowPath()
    testSubtypeVarianceSlowPath()
    testGenericCapturingConcreteClosure()
    testArrayListEscapingClosuresStress()
    println("ALL_CLOSURE_ADAPTER_FASTPATH_TESTS_PASSED")
}
