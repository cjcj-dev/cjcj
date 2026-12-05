package future_test
@JSExport public func later(n: Int32): Future<Int32> {
    spawn { n + 1 }
}
