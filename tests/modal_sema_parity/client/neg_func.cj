// expect: cannot use local API 'only' when local mode is disabled
import api.*
main(): Int64 { Crate().only() }
