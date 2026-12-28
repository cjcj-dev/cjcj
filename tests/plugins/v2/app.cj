package app

import compose_rt.*
import ui_lib.*

@Composable
func Screen(): Unit { Button("OK") }

@Entry
func render(): Unit { Screen() }

main() {
    println(Theme().__isStable())
    render()
}
