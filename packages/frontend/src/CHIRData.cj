package cjcj::frontend

import cjcj::chir.ChirArenaPackage
import std.collection.ArrayList

public class CHIRData {
    private let arenaPackages = ArrayList<ChirArenaPackage>()
    private var curArenaPackage: Option<ChirArenaPackage> = None

    public init() {}

    func ClearArenaPackages(): Unit {
        curArenaPackage = None
        arenaPackages.clear()
    }

    public func GetAllArenaPackages(): ArrayList<ChirArenaPackage> {
        return arenaPackages
    }

    public func GetCurrentArenaPackage(): Option<ChirArenaPackage> {
        if (curArenaPackage.isSome()) { return curArenaPackage }
        return if (arenaPackages.isEmpty()) { None } else { Some(arenaPackages[0]) }
    }

    public func SetCurrentArenaPackage(pkg: Option<ChirArenaPackage>): Unit {
        curArenaPackage = pkg
    }
}
