@Annotation
public class Composable {
    public const init() {}
}

@Composable
func title(): Int64 { 41 }

@Composable
public func screen(): Int64 { title() + 1 }

main() { println(composeHelper(screen)) }
