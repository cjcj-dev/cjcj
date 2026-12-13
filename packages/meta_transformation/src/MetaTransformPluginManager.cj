package cjcj::meta_transformation

import cjcj::chir.{ARENA_INVALID_ID, ChirArenaPackage}
import cjcj::utils.ProfileRecorder
import std.collection.*

public struct MetaKind {
    public init() {}
}

public struct MetaKindCHIR {
    public init() {}
}

public class MetaTransformPluginManager<MetaKindT> {
    private var mtConcepts: ArrayList<MetaTransformConcept> = ArrayList<MetaTransformConcept>()

    public init() {}

    public init(moveFrom: MetaTransformPluginManager<MetaKindT>) {
        MoveAssignFrom(moveFrom)
    }

    public func MoveAssignFrom(rhs: MetaTransformPluginManager<MetaKindT>): MetaTransformPluginManager<MetaKindT> {
        if (!refEq(this, rhs)) {
            mtConcepts = rhs.mtConcepts
            rhs.mtConcepts = ArrayList<MetaTransformConcept>()
        }
        return this
    }

    public func AddMetaTransform<MT>(mt: MT): Unit where MT <: MetaTransformConcept {
        mtConcepts.add(mt)
    }

    public func ForEachMetaTransformConcept(action: (MetaTransformConcept) -> Unit): Unit {
        for (mtc in mtConcepts) {
            action(mtc)
        }
    }
}

public type CHIRPluginManager = MetaTransformPluginManager<MetaKindCHIR>

public func RunCHIRMetaTransforms(manager: CHIRPluginManager, chirPackage: ChirArenaPackage): Unit {
    manager.ForEachMetaTransformConcept({ mtc: MetaTransformConcept =>
        if (let Some(functionTransform) <- (mtc as MetaTransform<ChirArenaFuncRef>)) {
            for (id in 0..chirPackage.FunctionCount()) {
                let body = chirPackage.GetBody(id) ?? continue
                if (body.RootGroup() != ARENA_INVALID_ID) {
                    functionTransform.Run(ChirArenaFuncRef(chirPackage, id))
                }
            }
        } else if (let Some(packageTransform) <- (mtc as MetaTransform<ChirArenaPackage>)) {
            packageTransform.Run(chirPackage)
        }
    })
}

public func RunCHIRMetaTransforms(
    pluginBuilder: MetaTransformPluginBuilder,
    chirPackage: ChirArenaPackage
): Unit {
    try (recorder = ProfileRecorder("CHIR", "Plugin Execution")) {
        let chirPluginManager = pluginBuilder.BuildCHIRPluginManager()
        RunCHIRMetaTransforms(chirPluginManager, chirPackage)
    }
}

public func TryRunCHIRMetaTransforms(
    manager: CHIRPluginManager,
    chirPackage: ChirArenaPackage
): Bool {
    try {
        RunCHIRMetaTransforms(manager, chirPackage)
        return true
    } catch (e: Exception) {
        return false
    }
}

public func TryRunCHIRMetaTransforms(
    pluginBuilder: MetaTransformPluginBuilder,
    chirPackage: ChirArenaPackage
): Bool {
    try {
        RunCHIRMetaTransforms(pluginBuilder, chirPackage)
        return true
    } catch (e: Exception) {
        return false
    }
}
