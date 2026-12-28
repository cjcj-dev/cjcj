@Annotation
public class Composable {
    public const init() {}
}

@Composable
func title(): Int64 { 41 }

func screen(): Int64 {
    title() + 1
}

main() { println(screen()) }
