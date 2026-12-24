package use

import lib.Pool

class Item {}

main(): Int64 {
    let pool = Pool<Item>(Item())
    println(pool.close())
    return 0
}
