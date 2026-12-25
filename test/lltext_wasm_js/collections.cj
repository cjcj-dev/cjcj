import std.collection.HashMap
import std.sort.sort

@JSExport
public func computeSummary(scale: Int64): Int64 {
    let counts = HashMap<String, Int64>()
    counts["alpha"] = 10 * scale
    counts["beta"] = 3 * scale
    counts["gamma"] = 7 * scale
    let vals = [counts["alpha"], counts["beta"], counts["gamma"], 1 * scale]
    sort(vals)
    // Expect sorted: [1*s, 3*s, 7*s, 10*s] -> weighted sum: 1*1 + 2*3 + 3*7 + 4*10 = 68 * scale
    return vals[0] * 1 + vals[1] * 2 + vals[2] * 3 + vals[3] * 4
}

main(): Int64 {
    let counts = HashMap<String, Int64>()
    counts["pear"] = 42
    counts["apple"] = 17
    counts["orange"] = 99
    let arr = [counts["orange"], counts["apple"], counts["pear"], 5]
    sort(arr)
    println("sorted=${arr[0]},${arr[1]},${arr[2]},${arr[3]}")
    let s = computeSummary(3)
    println("summary=${s}")
    return 0
}
