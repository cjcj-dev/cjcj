package cjcj::basic

// Templates contain the message followed by the main hint and any other hints.
struct ChirMessagesZh {
    static const chir_diag_begin = "中文： chir_diag_begin"
    static const chir_used_before_initialization = "中文： variable '%s' is used before initialization"
    static const chir_illegal_usage_of_member = "中文： '%s' is not allowed to be accessed before all member variables are initialized"
    static const chir_cannot_assign_initialized_let_variable = "中文： cannot assign to value which is an initialized 'let' constant"
    static const chir_class_uninitialized_field = "中文： not all the member variables are initialized in this constructor"
    static const chir_illegal_usage_of_super_member = "中文： super member '%s' is not allowed to be used before calling super()"
    static const chir_arithmetic_operator_overflow = ("中文： arithmetic operation '%s' overflow", "中文： operation '%s' would overflow")
    static const chir_idx_out_of_bounds = ("中文： array index is out of bounds", "中文： %s")
    static const chir_divisor_is_zero = ("中文： %s by zero", "中文： attempt to %s by zero")
    static const chir_shift_length_overflow = ("中文： shift operation overflow", "中文： attempt to shift %s bits on %s type")
    static const chir_typecast_overflow = ("中文： integer type conversion overflow", "中文： type conversion from %s to %s would overflow")
    static const chir_step_non_zero_range = "中文： step cannot be zero in range expression"
    static const chir_dce_unreachable_statement = ("中文： unreachable statement", "中文： unreachable statement", "中文： any code following this expression is unreachable")
    static const chir_dce_unreachable_function = ("中文： unreachable function ", "中文： function with parameter of nothing type will never be executed")
    static const chir_dce_unreachable_return = ("中文： unreachable return", "中文： unreachable return")
    static const chir_dce_unreachable_if = ("中文： unreachable '%s' expression", "中文： unreachable '%s' expression", "中文： any code following this expression is unreachable")
    static const chir_dce_unreachable = ("中文： unreachable '%s'", "中文： unreachable '%s'", "中文： any code following this expression is unreachable")
    static const chir_dce_unreachable_expression_hint = ("中文： unreachable expression", "中文： unreachable expression", "中文： any code following this expression is unreachable")
    static const chir_dce_unreachable_block_in_expression = ("中文： unreachable block in '%s' expression", "中文： unreachable block in '%s' expression")
    static const chir_dce_unreachable_block = ("中文： unreachable block", "中文： unreachable block")
    static const chir_dce_unused_expression = ("中文： unused expression", "中文： unused expression")
    static const chir_dce_unused_function = ("中文： unused function:'%s'", "中文： unused function")
    static const chir_dce_unused_function_main = ("中文： unused function:'main'", "中文： unused function")
    static const chir_dce_unreachable_expression = ("中文： unreachable expression", "中文： unreachable expression")
    static const chir_dce_unused_variable = ("中文： unused variable:'%s'", "中文： unused variable")
    static const chir_dce_unused_operator = ("中文： unused result of the operator:'%s'", "中文： unused result of the operator")
    static const chir_unreachable_pattern = "中文： unreachable pattern"
    static const chir_eval_support = "中文： const evaluation has been disabled by compiler option `--no-interp-const-eval`"
    static const chir_annotation_not_applicable = "中文： '@%s' not applicable to %s"
    static const chir_diag_end = "中文： chir_diag_end"
    static const chir_file_might_circular_dependency = "中文： %s might have file circular dependency"
    static const chir_sancov_illegal_usage_of_pc_table = "中文： use '--sanitizer-coverage-pc-table, [inline-bool-flag|inline-8bit-counters|trace-pc-guard]' instead"
    static const chir_sancov_illegal_usage_of_level = "中文： '--sanitizer-coverage-level' is illegal here"
    static const interp_cannot_interp_node = "中文： ['%s'] failed to interpret node '%s'"
    static const const_eval_exception = "中文： an exception was thrown while evaluating constant"
}
