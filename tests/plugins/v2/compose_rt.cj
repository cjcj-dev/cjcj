package compose_rt

@Annotation
public class Composable {
    public const init() {}
}

@Annotation
public class Entry {
    public const init() {}
}

@Annotation
public class Stable {
    public let tag: String
    public const init(tag!: String = "") { this.tag = tag }
}

public class Composer {
    public func startRestartGroup(key: Int32): Unit { println("startRestartGroup(${key})") }
    public func endRestartGroup(): Unit { println("endRestartGroup()") }
}

public func currentComposer(): Composer { Composer() }
