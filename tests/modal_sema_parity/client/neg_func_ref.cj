// expect: no matching function declaration for function reference 'only'
import api.*
main(): Int64 { let f = Crate().only; f() }
