import field_safety.*

main(): Int64 {
    let large = BudgetField()
    if (ForeignField().value != 7 || large.first != 12 || large.second != 13 || SmallField().value != 18) {
        return 1
    }
    return 0
}
