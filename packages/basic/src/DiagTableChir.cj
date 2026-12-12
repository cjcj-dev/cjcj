package cjcj::basic

// Templates contain the message followed by the main hint and any other hints.
struct ChirMessages {
    static const chir_diag_begin = "chir_diag_begin"
    static const chir_used_before_initialization = "variable '%s' is used before initialization"
    static const chir_illegal_usage_of_member = "'%s' is not allowed to be accessed before all member variables are initialized"
    static const chir_cannot_assign_initialized_let_variable = "cannot assign to value which is an initialized 'let' constant"
    static const chir_class_uninitialized_field = "not all the member variables are initialized in this constructor"
    static const chir_illegal_usage_of_super_member = "super member '%s' is not allowed to be used before calling super()"
    static const chir_arithmetic_operator_overflow = ("arithmetic operation '%s' overflow", "operation '%s' would overflow")
    static const chir_idx_out_of_bounds = ("array index is out of bounds", "%s")
    static const chir_divisor_is_zero = ("%s by zero", "attempt to %s by zero")
    static const chir_shift_length_overflow = ("shift operation overflow", "attempt to shift %s bits on %s type")
    static const chir_typecast_overflow = ("integer type conversion overflow", "type conversion from %s to %s would overflow")
    static const chir_step_non_zero_range = "step cannot be zero in range expression"
    static const chir_dce_unreachable_statement = ("unreachable statement", "unreachable statement", "any code following this expression is unreachable")
    static const chir_dce_unreachable_function = ("unreachable function ", "function with parameter of nothing type will never be executed")
    static const chir_dce_unreachable_return = ("unreachable return", "unreachable return")
    static const chir_dce_unreachable_if = ("unreachable '%s' expression", "unreachable '%s' expression", "any code following this expression is unreachable")
    static const chir_dce_unreachable = ("unreachable '%s'", "unreachable '%s'", "any code following this expression is unreachable")
    static const chir_dce_unreachable_expression_hint = ("unreachable expression", "unreachable expression", "any code following this expression is unreachable")
    static const chir_dce_unreachable_block_in_expression = ("unreachable block in '%s' expression", "unreachable block in '%s' expression")
    static const chir_dce_unreachable_block = ("unreachable block", "unreachable block")
    static const chir_dce_unused_expression = ("unused expression", "unused expression")
    static const chir_dce_unused_function = ("unused function:'%s'", "unused function")
    static const chir_dce_unused_function_main = ("unused function:'main'", "unused function")
    static const chir_dce_unreachable_expression = ("unreachable expression", "unreachable expression")
    static const chir_dce_unused_variable = ("unused variable:'%s'", "unused variable")
    static const chir_dce_unused_operator = ("unused result of the operator:'%s'", "unused result of the operator")
    static const chir_unreachable_pattern = "unreachable pattern"
    static const chir_eval_support = "const evaluation has been disabled by compiler option `--no-interp-const-eval`"
    static const chir_annotation_not_applicable = "'@%s' not applicable to %s"
    static const chir_diag_end = "chir_diag_end"
}

struct LegacyChirMessages {
    static const chir_diag_begin = ""
    static const chir_var_might_circular_dependency = "%s might have circular dependency"
    static const chir_file_might_circular_dependency = "%s might have file circular dependency"
    static const chir_used_before_initialization = "variable '%s' is used before initialization"
    static const chir_sancov_illegal_usage_of_pc_table = "use '--sanitizer-coverage-pc-table, [inline-bool-flag|inline-8bit-counters|trace-pc-guard]' instead"
    static const chir_sancov_illegal_usage_of_level = "'--sanitizer-coverage-level' is illegal here"
    static const interp_cannot_interp_node = "['%s'] failed to interpret node '%s'"
    static const interp_malloc_failed = "failed allocating memory"
    static const interp_unsupported = "['%s'] unsupported '%s'"
    static const interp_unsupported_type = "['%s'] unsupported type '%s'"
    static const interp_cannot_convert_array2ffi = "cannot convert array to FFI value"
    static const interp_cannot_load_incremental_bchir = "could not load previous incremental BCHIR"
    static const const_eval_exception = "an exception was thrown while evaluating constant"
    static const const_eval_load_dep = "failed to load const eval dependency '%s'"
    static const const_eval_unsupported = "tried to run non-const code in const eval"
    static const chir_diag_end = ""
}
