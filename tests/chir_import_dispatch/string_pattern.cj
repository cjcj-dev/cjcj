import lib.*

// The imported pattern must call String.== even when the two strings have different storage.
main() {
    for (value in [" epub ", "epux"]) {
        match (Format.parse(value)) {
            case Epub => println("known")
            case Unknown(text) => println(text)
        }
    }
}
