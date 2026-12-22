main() { let a = try { Array<Int64>(3, { i => i }) } finally {}
 println(a[3]) }
