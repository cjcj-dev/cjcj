package cjcj::basic

// Templates contain the message followed by the main hint and any other hints.
struct ChirMessagesZh {
    static const chir_diag_begin = ""
    static const chir_used_before_initialization = "变量'%s'在初始化之前使用"
    static const chir_illegal_usage_of_member = "所有成员变量初始化之前不允许访问'%s'"
    static const chir_cannot_assign_initialized_let_variable = "无法分配给已初始化的 'let' 常量的值"
    static const chir_class_uninitialized_field = "并非所有成员变量都在此构造函数中初始化"
    static const chir_illegal_usage_of_super_member = "调用 super() 之前不允许使用超级成员 '%s'"
    static const chir_arithmetic_operator_overflow = ("算术运算 '%s' 溢出", "操作'%s'会溢出")
    static const chir_idx_out_of_bounds = ("数组索引超出范围", "%s")
    static const chir_divisor_is_zero = ("%s 由零", "尝试将 %s 归零")
    static const chir_shift_length_overflow = ("移位运算溢出", "尝试在 %s 类型上移位 %s 位")
    static const chir_typecast_overflow = ("整数类型转换溢出", "从 %s 到 %s 的类型转换会溢出")
    static const chir_step_non_zero_range = "范围表达式中的步长不能为零"
    static const chir_dce_unreachable_statement = ("无法到达的声明", "无法到达的声明", "该表达式后面的任何代码都无法访问")
    static const chir_dce_unreachable_function = ("无法到达的功能", "参数为 Nothing 类型的函数永远不会被执行")
    static const chir_dce_unreachable_return = ("无法返回", "无法返回")
    static const chir_dce_unreachable_if = ("无法到达的 '%s' 表达式", "无法到达的 '%s' 表达式", "该表达式后面的任何代码都无法访问")
    static const chir_dce_unreachable = ("无法访问 '%s'", "无法访问 '%s'", "该表达式后面的任何代码都无法访问")
    static const chir_dce_unreachable_expression_hint = ("无法到达的表达", "无法到达的表达", "该表达式后面的任何代码都无法访问")
    static const chir_dce_unreachable_block_in_expression = ("'%s' 表达式中无法到达的块", "'%s' 表达式中无法到达的块")
    static const chir_dce_unreachable_block = ("无法到达的块", "无法到达的块")
    static const chir_dce_unused_expression = ("未使用的表达", "未使用的表达")
    static const chir_dce_unused_function = ("未使用的功能：'%s'", "未使用的功能")
    static const chir_dce_unused_function_main = ("未使用的功能：'main'", "未使用的功能")
    static const chir_dce_unreachable_expression = ("无法到达的表达", "无法到达的表达")
    static const chir_dce_unused_variable = ("未使用的变量：'%s'", "未使用的变量")
    static const chir_dce_unused_operator = ("未使用的运算符结果：'%s'", "运算符未使用的结果")
    static const chir_unreachable_pattern = "无法到达的模式"
    static const chir_eval_support = "const 求值已被编译器选项 `--no-interp-const-eval` 禁用"
    static const chir_annotation_not_applicable = "'@%s' 不适用于 %s"
    static const chir_diag_end = ""
    static const chir_file_might_circular_dependency = "%s 可能存在文件循环依赖"
    static const chir_sancov_illegal_usage_of_pc_table = "使用 '--sanitizer-coverage-pc-table, [inline-bool-flag|inline-8bit-counters|trace-pc-guard]' 代替"
    static const chir_sancov_illegal_usage_of_level = "'--sanitizer-coverage-level'在这里是非法的"
    static const interp_cannot_interp_node = "['%s'] 无法解释节点 '%s'"
    static const const_eval_exception = "计算常量时抛出异常"
}
