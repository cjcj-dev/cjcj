import std.fs.{File, exists}

main(args: Array<String>) {
    println("diff-opt")
    // With a marker path, the second executable observes the first one's write.
    if (!args.isEmpty()) {
        if (exists(args[0])) {
            println("second run")
        } else {
            File.writeTo(args[0], "first run".toArray())
            println("first run")
        }
    }
}
