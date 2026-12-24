package tiny
func f(x: String @local?): Array<UInt8> {
    let copy: String = String(x)
    copy.toArray()
}
