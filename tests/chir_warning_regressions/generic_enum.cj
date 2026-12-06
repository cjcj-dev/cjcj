enum BoxOpt<T> { Some(T) | Pair(T, String) | None }

func makeSome(): BoxOpt<Int64> { BoxOpt<Int64>.Some(42) }
func makePair(): BoxOpt<Int64> { BoxOpt<Int64>.Pair(42, "payload") }

main(): Int64 {
    let some = match (makeSome()) {
        case Some(value) => value == 42
        case _ => false
    }
    let pair = match (makePair()) {
        case Pair(value, label) => value == 42 && label == "payload"
        case _ => false
    }
    if (some && pair) { 0 } else { 1 }
}
