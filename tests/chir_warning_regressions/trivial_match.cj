type Measurement = (Float64, Float64, Float64)

enum SeparateGc {
    | AllPoints
    | GCOnly
    | WithoutGCOnly

    func toFilter(): (Measurement) -> Bool {
        match (this) {
            case AllPoints => { _ => true }
            case GCOnly => { x => x[2] >= 1.0 }
            case WithoutGCOnly => { x => x[2] == 0.0 }
        }
    }
}

main(): Int64 {
    let sample = (0.0, 0.0, 1.0)
    if (SeparateGc.AllPoints.toFilter()(sample) && SeparateGc.GCOnly.toFilter()(sample) &&
        !SeparateGc.WithoutGCOnly.toFilter()(sample)) { 0 } else { 1 }
}
