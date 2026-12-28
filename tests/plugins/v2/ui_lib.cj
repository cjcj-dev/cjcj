package ui_lib

import compose_rt.*

@Stable[tag: "theme"]
public class Theme {}

@Composable
public func Button(label: String): Unit { println("Button(${label})") }
