// expect: cannot use local API 'onlyProp' when local mode is disabled
import api.*
main(): Int64 { Crate().onlyProp }
