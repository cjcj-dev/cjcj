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
        match (curArenaPackage) {
            case Some(pkg) => Some(pkg)
            case None => arenaPackages.get(0)
        }
    }

    public func SetCurrentArenaPackage(pkg: Option<ChirArenaPackage>): Unit {
        curArenaPackage = pkg
    }
}
