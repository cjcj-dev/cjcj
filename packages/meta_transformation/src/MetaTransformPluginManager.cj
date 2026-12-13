package cjcj::meta_transformation

import cjcj::chir.CHIRBuilder
import cjcj::chir.ChirFuncArena
import cjcj::chir.ChirArenaPackage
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
        if (let Some(functionTransform) <- (mtc as MetaTransform<ChirFuncArena>)) {
            for (id in 0..chirPackage.FunctionCount()) {
                let chirFunc = chirPackage.GetBody(id) ?? continue
                functionTransform.Run(chirFunc)
            }
        } else if (let Some(packageTransform) <- (mtc as MetaTransform<ChirArenaPackage>)) {
            packageTransform.Run(chirPackage)
        }
    })
}

public func RunCHIRMetaTransforms(
    pluginBuilder: MetaTransformPluginBuilder,
    chirBuilder: CHIRBuilder,
    chirPackage: ChirArenaPackage
): Unit {
    try (recorder = ProfileRecorder("CHIR", "Plugin Execution")) {
        let chirPluginManager = pluginBuilder.BuildCHIRPluginManager(chirBuilder)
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
    chirBuilder: CHIRBuilder,
    chirPackage: ChirArenaPackage
): Bool {
    try {
        RunCHIRMetaTransforms(pluginBuilder, chirBuilder, chirPackage)
        return true
    } catch (e: Exception) {
        return false
    }
}
