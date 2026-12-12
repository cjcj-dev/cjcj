package cjcj::basic

public enum DiagKind {
    | chir_diag_begin
    | chir_var_might_circular_dependency
    | chir_file_might_circular_dependency
    | chir_used_before_initialization
    | chir_sancov_illegal_usage_of_pc_table
    | chir_sancov_illegal_usage_of_level
    | interp_cannot_interp_node
    | interp_malloc_failed
    | interp_unsupported
    | interp_unsupported_type
    | interp_cannot_convert_array2ffi
    | interp_cannot_load_incremental_bchir
    | const_eval_exception
    | const_eval_load_dep
    | const_eval_unsupported
    | chir_diag_end
    | macro_expand_diag_begin
    | macro_undeclared_identifier
    | macro_expect_attributed_macro
    | macro_evaluate_failed
    | macro_expect_macro_definition
    | macro_undefined_pkg_name
    | macro_expect_plain_macro
    | macro_expand_invalid_attr_tokens
    | macro_expand_invalid_input_tokens
    | macro_expand_invalid_escape
    | macro_unexpect_def_and_call_in_same_pkg
    | macro_init_interpter_faild
    | macro_expand_invalid_node_replace
    | macro_ambiguous_match
    | macro_using_error
    | macro_expand_failed
    | not_find_macro_library
    | can_not_open_macro_library
    | macro_cannot_find_method
    | macro_expect_decl_not_enum_constructor
    | macro_expect_declaration
    | macro_expect_enum_constructor
    | macro_expect_one_enum_constructor
    | macro_expect_one_expr_or_pattern
    | macro_expect_one_expr
    | macro_unexpect_no_expr
    | macro_call_map_to_empty_value_token
    | macro_call_map_info_failed
    | macro_call_save_file_failed
    | macro_expand_code_should_not_have_macrocall
    | macro_expand_cannot_find_dependency
    | macro_expand_exception_occurred
    | macro_expand_failed_init_top_level
    | macro_named_parameter_after_unnamed
    | macro_unexpected_empty_parameter
    | macro_assert_parent_context_failed
    | macro_build_in_unexpect_params
    | macro_build_in_unexpect_params_attrs
    | macro_is_deprecated_error
    | macro_is_deprecated_warning
    | macro_expand_atexcl
    | macro_expand_diag_end
    | sema_diag_begin
    | sema_diag_report_error_message
    | sema_diag_report_note_message
    | sema_incompatible_expo_target_type
    | sema_ambiguous_expo_right_operand_type
    | sema_not_a_type
    | sema_incompatible_func_body_and_return_type
    | sema_type_must_toplevel
    | sema_undeclared_type_name
    | sema_undeclared_identifier
    | sema_redefinition
    | sema_expand_macro_redefinition
    | sema_previous_decl
    | sema_used_before_initialization
    | sema_global_var_used_before_initialization
    | sema_duplicated_item_in_enum
    | sema_invalid_constructor_in_enum
    | sema_multiple_constructor_in_enum
    | sema_enum_constructor_type_not_match
    | sema_invalid_enum_member_access
    | sema_invalid_type_param_of_enum_member_access
    | sema_invalid_loop_control
    | sema_cannot_currying
    | sema_value_type_recursive
    | sema_inheritance_cycle
    | sema_typealias_cycle
    | sema_typealias_external_refer_internal
    | sema_invalid_coalescing
    | sema_div_zero
    | sema_mod_zero
    | sema_arithmetical_op_overflow
    | sema_shift_count_overflow
    | sema_negative_shift_count
    | sema_func_capture_var_cannot_assign
    | sema_func_capture_var_cannot_return
    | sema_func_capture_var_cannot_param
    | sema_func_capture_var_cannot_expr
    | sema_invalid_unary_expr
    | sema_invalid_unary_expr_note
    | sema_fail_flow_expr_operand_has_named_param
    | sema_operator_overload_invalid_num_parameter
    | sema_operator_overload_built_in_unary_operator
    | sema_operator_overload_built_in_binary_operator
    | sema_operator_overload_can_not_has_default_param
    | sema_empty_arrayLit_type_undefined
    | sema_inconsistency_elemType
    | sema_tuple_pattern_not_match
    | sema_unsupport_operator
    | sema_array_size_type_error
    | sema_array_expression_param_type_error
    | sema_array_expression_type_error
    | sema_array_single_element_type_error
    | sema_array_element_type_error
    | sema_array_too_much_argument
    | sema_array_first_arg_cannot_be_named
    | sema_array_second_arg_cannot_be_named
    | sema_array_second_wrong_named_arg
    | sema_pointer_too_much_argument
    | sema_cfunc_too_many_arguments
    | sema_pointer_single_element_type_error
    | sema_pointer_unknow_generic_type
    | sema_builtin_invalid_index
    | sema_builtin_index_in_bound
    | sema_tuple_element_cmp_not_bool
    | sema_tuple_cmp_not_supported
    | sema_step_non_zero_range
    | sema_inconsistency_range_elemType
    | sema_range_step_not_int64
    | sema_no_match_function_declaration_for_call
    | sema_no_match_function_declaration_for_ref
    | sema_no_match_constructor
    | sema_ambiguous_arg_type
    | sema_ambiguous_match
    | sema_ambiguous_constructor_match
    | sema_ambiguous_func_ref
    | sema_mismatched_type_for_pattern_in_vardecl
    | sema_parameters_and_arguments_mismatch
    | sema_cstruct_cannot_autobox
    | sema_unit_cannot_as_cfunc_arg
    | sema_overload_conflicts
    | sema_no_match_operator_function_call
    | sema_pattern_can_not_be_assigned
    | sema_unknown_named_argument
    | sema_multiple_named_argument
    | sema_invalid_named_arguments
    | sema_unsupport_named_argument
    | sema_pattern_literal_expected
    | sema_pattern_not_match
    | sema_not_overload_in_match
    | sema_type_incompatible
    | sema_subscript_set_not_supported
    | sema_subscript_get_set_not_supported
    | sema_tuple_pattern_with_correct_size_expected
    | sema_enum_pattern_param_size_error
    | sema_match_case_must_have_default
    | sema_match_case_has_no_type
    | sema_package_internal_decl_obtain_illegal
    | sema_package_name_conflict
    | sema_invalid_access_control
    | sema_invalid_access_function
    | sema_invalid_file_hash
    | sema_func_no_override_or_redefine_modifier
    | sema_unexpected_param_for_entry
    | sema_unexpected_return_type_for_entry
    | sema_redefinition_entry
    | sema_missing_entry
    | sema_numeric_convert_must_be_numeric
    | sema_cfunc_ctor_must_be_cpointer
    | sema_ref_not_be_type
    | sema_expr_in_forin_must_has_iterator
    | sema_forin_pattern_must_be_irrefutable
    | sema_wrong_forin_guard
    | sema_generics_type_variable_not_defined
    | sema_generic_type_argument_not_match_constraint
    | sema_which_constraint_not_match
    | sema_generic_type_without_type_argument
    | sema_non_generic_function_with_type_argument
    | sema_throw_expr_with_wrong_type
    | sema_except_catch_type_error
    | sema_no_core_object
    | sema_invalid_intrinsic_decl
    | sema_generic_infinite_instantiation
    | sema_forbid_generic_nonstatic_method
    | sema_forbid_generic_constructor
    | sema_forbid_generic_finalizer
    | sema_import_not_in_current_module
    | sema_flow_expressions_use_this_or_super
    | sema_symbol_not_collected
    | sema_cannot_convert_literal
    | sema_cannot_have_parameter
    | sema_annotation_error_arg_num
    | sema_unexpected_wrapper
    | sema_native_var_error
    | sema_illegal_use_of_annotation
    | sema_cffi_cannot_have_type_param
    | sema_unsafe_function_invoke_failed
    | sema_func_capture_var_not_ctype
    | sema_cfunc_cannot_capture_var
    | sema_cfunc_cannot_capture_this
    | sema_illegal_ctype_generic_argument
    | sema_illegal_cpointer_generic_type
    | sema_invalid_cfunc_arg_type
    | sema_cfunc_type
    | sema_invalid_tuple_field_ctype
    | sema_enum_pattern_func_cty_error
    | sema_enum_pattern_func_param_cty_error
    | sema_illegal_ctype_member
    | sema_illegal_member_of_cstruct
    | sema_cfunc_cannot_have_unit_args
    | sema_cstruct_cannot_have_unit_fields
    | sema_cfunc_cannot_have_named_args
    | sema_cfunc_var_cannot_have_var_param
    | sema_inheritance_non_ref_type
    | sema_class_uninitialized_field
    | sema_this_or_super_not_allowed_to_initialize_non_static_member
    | sema_this_or_super_not_allowed_to_initialize_static_member
    | sema_illegal_usage_of_super_member
    | sema_illegal_usage_of_member
    | sema_invalid_assignment_to_this_expr
    | sema_invalid_override_member_in_class
    | sema_invalid_override_or_redefine_member_in_interface
    | sema_illegal_this_in_interface
    | sema_use_super_in_interface
    | sema_super_use_error_inside_non_class
    | sema_assignment_of_member_variable_cannot_use_this_or_super
    | sema_illegal_super_alone
    | sema_abstract_class_can_not_be_instantiated
    | sema_interface_can_not_be_instantiated
    | sema_non_inheritable_super_class
    | sema_superclass_must_be_placed_at_first
    | sema_illegal_multi_inheritance
    | sema_invalid_this_call_outside_ctor
    | sema_privated_abstract_func_in_class
    | sema_invalid_string_implementation
    | sema_invalid_tokens_implementation
    | sema_multiple_primary_constructors
    | sema_interface_is_not_inheritable
    | sema_interface_is_not_implementable
    | sema_inherit_duplicate_interface
    | sema_return_unit
    | sema_illegal_place_of_calling_this_or_super
    | sema_illegal_place_of_calling_this_primary_constructor
    | sema_this_super_use_error_outside_class
    | sema_missing_func_body
    | sema_interface_member_must_be_implemented
    | sema_interface_member_must_be_implemented_in_struct
    | sema_member_variable_can_not_shadow
    | sema_missing_overridden_func
    | sema_missing_redefined_func
    | sema_static_and_non_static_member_cannot_have_same_name
    | sema_generic_member_type_argument_different
    | sema_c_type_cannot_implement_interface
    | sema_illegal_access_non_static_member
    | sema_illegal_access_interface_field
    | sema_illegal_access_inner_classlike
    | sema_cannot_modify_var
    | sema_illegal_capture_this
    | sema_object_cannot_access_static_member
    | sema_abstract_method_cannot_be_accessed_directly
    | sema_return_type_invariance
    | sema_static_members_cannot_call_members
    | sema_class_inherit_non_class_nor_interface
    | sema_type_implement_non_interface
    | sema_interface_inherit_non_interface
    | sema_generic_in_operator_overload
    | sema_illegal_this_outside_struct_constructor
    | sema_static_function_cannot_access_non_static_member
    | sema_static_variable_cannot_access_non_static_member
    | sema_static_lambdaExpr_cannot_access_non_static
    | sema_redef_modify_static_func
    | sema_illegal_member_used_in_open_constructor
    | sema_finalizer_forbidden_in_class
    | sema_generic_no_member_match_in_upper_bounds
    | sema_generic_ambiguous_method_match_in_upper_bounds
    | sema_generic_no_method_match_in_upper_bounds
    | sema_cannot_instantiated_by_incomplete_type
    | sema_invalid_field_expose_access
    | sema_capture_this_or_instance_field_in_func
    | sema_use_this_as_an_expression_in_func
    | sema_incompatible_mut_modifier_between_struct_and_interface
    | sema_immutable_function_cannot_access_mutable_function
    | sema_invalid_position_of_this_type
    | sema_property_override_implement_type_diff
    | typealias_unused_type_parameters
    | sema_capture_has_shadow_variable
    | sema_useless_exception_type
    | sema_ignore_open
    | sema_found_candidate_decl
    | sema_found_possible_candidate_decl
    | sema_diag_end
}

public let DEFAULT_KIND: DiagKind = DiagKind.sema_diag_begin

public let DIAG_KIND_STR: DiagnosticTable<String> = DiagnosticTable({ => [
    "chir_diag_begin",
    "chir_var_might_circular_dependency",
    "chir_file_might_circular_dependency",
    "chir_used_before_initialization",
    "chir_sancov_illegal_usage_of_pc_table",
    "chir_sancov_illegal_usage_of_level",
    "interp_cannot_interp_node",
    "interp_malloc_failed",
    "interp_unsupported",
    "interp_unsupported_type",
    "interp_cannot_convert_array2ffi",
    "interp_cannot_load_incremental_bchir",
    "const_eval_exception",
    "const_eval_load_dep",
    "const_eval_unsupported",
    "chir_diag_end",
    "macro_expand_diag_begin",
    "macro_undeclared_identifier",
    "macro_expect_attributed_macro",
    "macro_evaluate_failed",
    "macro_expect_macro_definition",
    "macro_undefined_pkg_name",
    "macro_expect_plain_macro",
    "macro_expand_invalid_attr_tokens",
    "macro_expand_invalid_input_tokens",
    "macro_expand_invalid_escape",
    "macro_unexpect_def_and_call_in_same_pkg",
    "macro_init_interpter_faild",
    "macro_expand_invalid_node_replace",
    "macro_ambiguous_match",
    "macro_using_error",
    "macro_expand_failed",
    "not_find_macro_library",
    "can_not_open_macro_library",
    "macro_cannot_find_method",
    "macro_expect_decl_not_enum_constructor",
    "macro_expect_declaration",
    "macro_expect_enum_constructor",
    "macro_expect_one_enum_constructor",
    "macro_expect_one_expr_or_pattern",
    "macro_expect_one_expr",
    "macro_unexpect_no_expr",
    "macro_call_map_to_empty_value_token",
    "macro_call_map_info_failed",
    "macro_call_save_file_failed",
    "macro_expand_code_should_not_have_macrocall",
    "macro_expand_cannot_find_dependency",
    "macro_expand_exception_occurred",
    "macro_expand_failed_init_top_level",
    "macro_named_parameter_after_unnamed",
    "macro_unexpected_empty_parameter",
    "macro_assert_parent_context_failed",
    "macro_build_in_unexpect_params",
    "macro_build_in_unexpect_params_attrs",
    "macro_is_deprecated_error",
    "macro_is_deprecated_warning",
    "macro_expand_atexcl",
    "macro_expand_diag_end",
    "sema_diag_begin",
    "sema_diag_report_error_message",
    "sema_diag_report_note_message",
    "sema_incompatible_expo_target_type",
    "sema_ambiguous_expo_right_operand_type",
    "sema_not_a_type",
    "sema_incompatible_func_body_and_return_type",
    "sema_type_must_toplevel",
    "sema_undeclared_type_name",
    "sema_undeclared_identifier",
    "sema_redefinition",
    "sema_expand_macro_redefinition",
    "sema_previous_decl",
    "sema_used_before_initialization",
    "sema_global_var_used_before_initialization",
    "sema_duplicated_item_in_enum",
    "sema_invalid_constructor_in_enum",
    "sema_multiple_constructor_in_enum",
    "sema_enum_constructor_type_not_match",
    "sema_invalid_enum_member_access",
    "sema_invalid_type_param_of_enum_member_access",
    "sema_invalid_loop_control",
    "sema_cannot_currying",
    "sema_value_type_recursive",
    "sema_inheritance_cycle",
    "sema_typealias_cycle",
    "sema_typealias_external_refer_internal",
    "sema_invalid_coalescing",
    "sema_div_zero",
    "sema_mod_zero",
    "sema_arithmetical_op_overflow",
    "sema_shift_count_overflow",
    "sema_negative_shift_count",
    "sema_func_capture_var_cannot_assign",
    "sema_func_capture_var_cannot_return",
    "sema_func_capture_var_cannot_param",
    "sema_func_capture_var_cannot_expr",
    "sema_invalid_unary_expr",
    "sema_invalid_unary_expr_note",
    "sema_fail_flow_expr_operand_has_named_param",
    "sema_operator_overload_invalid_num_parameter",
    "sema_operator_overload_built_in_unary_operator",
    "sema_operator_overload_built_in_binary_operator",
    "sema_operator_overload_can_not_has_default_param",
    "sema_empty_arrayLit_type_undefined",
    "sema_inconsistency_elemType",
    "sema_tuple_pattern_not_match",
    "sema_unsupport_operator",
    "sema_array_size_type_error",
    "sema_array_expression_param_type_error",
    "sema_array_expression_type_error",
    "sema_array_single_element_type_error",
    "sema_array_element_type_error",
    "sema_array_too_much_argument",
    "sema_array_first_arg_cannot_be_named",
    "sema_array_second_arg_cannot_be_named",
    "sema_array_second_wrong_named_arg",
    "sema_pointer_too_much_argument",
    "sema_cfunc_too_many_arguments",
    "sema_pointer_single_element_type_error",
    "sema_pointer_unknow_generic_type",
    "sema_builtin_invalid_index",
    "sema_builtin_index_in_bound",
    "sema_tuple_element_cmp_not_bool",
    "sema_tuple_cmp_not_supported",
    "sema_step_non_zero_range",
    "sema_inconsistency_range_elemType",
    "sema_range_step_not_int64",
    "sema_no_match_function_declaration_for_call",
    "sema_no_match_function_declaration_for_ref",
    "sema_no_match_constructor",
    "sema_ambiguous_arg_type",
    "sema_ambiguous_match",
    "sema_ambiguous_constructor_match",
    "sema_ambiguous_func_ref",
    "sema_mismatched_type_for_pattern_in_vardecl",
    "sema_parameters_and_arguments_mismatch",
    "sema_cstruct_cannot_autobox",
    "sema_unit_cannot_as_cfunc_arg",
    "sema_overload_conflicts",
    "sema_no_match_operator_function_call",
    "sema_pattern_can_not_be_assigned",
    "sema_unknown_named_argument",
    "sema_multiple_named_argument",
    "sema_invalid_named_arguments",
    "sema_unsupport_named_argument",
    "sema_pattern_literal_expected",
    "sema_pattern_not_match",
    "sema_not_overload_in_match",
    "sema_type_incompatible",
    "sema_subscript_set_not_supported",
    "sema_subscript_get_set_not_supported",
    "sema_tuple_pattern_with_correct_size_expected",
    "sema_enum_pattern_param_size_error",
    "sema_match_case_must_have_default",
    "sema_match_case_has_no_type",
    "sema_package_internal_decl_obtain_illegal",
    "sema_package_name_conflict",
    "sema_invalid_access_control",
    "sema_invalid_access_function",
    "sema_invalid_file_hash",
    "sema_func_no_override_or_redefine_modifier",
    "sema_unexpected_param_for_entry",
    "sema_unexpected_return_type_for_entry",
    "sema_redefinition_entry",
    "sema_missing_entry",
    "sema_numeric_convert_must_be_numeric",
    "sema_cfunc_ctor_must_be_cpointer",
    "sema_ref_not_be_type",
    "sema_expr_in_forin_must_has_iterator",
    "sema_forin_pattern_must_be_irrefutable",
    "sema_wrong_forin_guard",
    "sema_generics_type_variable_not_defined",
    "sema_generic_type_argument_not_match_constraint",
    "sema_which_constraint_not_match",
    "sema_generic_type_without_type_argument",
    "sema_non_generic_function_with_type_argument",
    "sema_throw_expr_with_wrong_type",
    "sema_except_catch_type_error",
    "sema_no_core_object",
    "sema_invalid_intrinsic_decl",
    "sema_generic_infinite_instantiation",
    "sema_forbid_generic_nonstatic_method",
    "sema_forbid_generic_constructor",
    "sema_forbid_generic_finalizer",
    "sema_import_not_in_current_module",
    "sema_flow_expressions_use_this_or_super",
    "sema_symbol_not_collected",
    "sema_cannot_convert_literal",
    "sema_cannot_have_parameter",
    "sema_annotation_error_arg_num",
    "sema_unexpected_wrapper",
    "sema_native_var_error",
    "sema_illegal_use_of_annotation",
    "sema_cffi_cannot_have_type_param",
    "sema_unsafe_function_invoke_failed",
    "sema_func_capture_var_not_ctype",
    "sema_cfunc_cannot_capture_var",
    "sema_cfunc_cannot_capture_this",
    "sema_illegal_ctype_generic_argument",
    "sema_illegal_cpointer_generic_type",
    "sema_invalid_cfunc_arg_type",
    "sema_cfunc_type",
    "sema_invalid_tuple_field_ctype",
    "sema_enum_pattern_func_cty_error",
    "sema_enum_pattern_func_param_cty_error",
    "sema_illegal_ctype_member",
    "sema_illegal_member_of_cstruct",
    "sema_cfunc_cannot_have_unit_args",
    "sema_cstruct_cannot_have_unit_fields",
    "sema_cfunc_cannot_have_named_args",
    "sema_cfunc_var_cannot_have_var_param",
    "sema_inheritance_non_ref_type",
    "sema_class_uninitialized_field",
    "sema_this_or_super_not_allowed_to_initialize_non_static_member",
    "sema_this_or_super_not_allowed_to_initialize_static_member",
    "sema_illegal_usage_of_super_member",
    "sema_illegal_usage_of_member",
    "sema_invalid_assignment_to_this_expr",
    "sema_invalid_override_member_in_class",
    "sema_invalid_override_or_redefine_member_in_interface",
    "sema_illegal_this_in_interface",
    "sema_use_super_in_interface",
    "sema_super_use_error_inside_non_class",
    "sema_assignment_of_member_variable_cannot_use_this_or_super",
    "sema_illegal_super_alone",
    "sema_abstract_class_can_not_be_instantiated",
    "sema_interface_can_not_be_instantiated",
    "sema_non_inheritable_super_class",
    "sema_superclass_must_be_placed_at_first",
    "sema_illegal_multi_inheritance",
    "sema_invalid_this_call_outside_ctor",
    "sema_privated_abstract_func_in_class",
    "sema_invalid_string_implementation",
    "sema_invalid_tokens_implementation",
    "sema_multiple_primary_constructors",
    "sema_interface_is_not_inheritable",
    "sema_interface_is_not_implementable",
    "sema_inherit_duplicate_interface",
    "sema_return_unit",
    "sema_illegal_place_of_calling_this_or_super",
    "sema_illegal_place_of_calling_this_primary_constructor",
    "sema_this_super_use_error_outside_class",
    "sema_missing_func_body",
    "sema_interface_member_must_be_implemented",
    "sema_interface_member_must_be_implemented_in_struct",
    "sema_member_variable_can_not_shadow",
    "sema_missing_overridden_func",
    "sema_missing_redefined_func",
    "sema_static_and_non_static_member_cannot_have_same_name",
    "sema_generic_member_type_argument_different",
    "sema_c_type_cannot_implement_interface",
    "sema_illegal_access_non_static_member",
    "sema_illegal_access_interface_field",
    "sema_illegal_access_inner_classlike",
    "sema_cannot_modify_var",
    "sema_illegal_capture_this",
    "sema_object_cannot_access_static_member",
    "sema_abstract_method_cannot_be_accessed_directly",
    "sema_return_type_invariance",
    "sema_static_members_cannot_call_members",
    "sema_class_inherit_non_class_nor_interface",
    "sema_type_implement_non_interface",
    "sema_interface_inherit_non_interface",
    "sema_generic_in_operator_overload",
    "sema_illegal_this_outside_struct_constructor",
    "sema_static_function_cannot_access_non_static_member",
    "sema_static_variable_cannot_access_non_static_member",
    "sema_static_lambdaExpr_cannot_access_non_static",
    "sema_redef_modify_static_func",
    "sema_illegal_member_used_in_open_constructor",
    "sema_finalizer_forbidden_in_class",
    "sema_generic_no_member_match_in_upper_bounds",
    "sema_generic_ambiguous_method_match_in_upper_bounds",
    "sema_generic_no_method_match_in_upper_bounds",
    "sema_cannot_instantiated_by_incomplete_type",
    "sema_invalid_field_expose_access",
    "sema_capture_this_or_instance_field_in_func",
    "sema_use_this_as_an_expression_in_func",
    "sema_incompatible_mut_modifier_between_struct_and_interface",
    "sema_immutable_function_cannot_access_mutable_function",
    "sema_invalid_position_of_this_type",
    "sema_property_override_implement_type_diff",
    "typealias_unused_type_parameters",
    "sema_capture_has_shadow_variable",
    "sema_useless_exception_type",
    "sema_ignore_open",
    "sema_found_candidate_decl",
    "sema_found_possible_candidate_decl",
    "sema_diag_end",
] })
public let DIAG_KIND_STR_SIZE: Int64 = 288

public let DiagSeveritys: Array<DiagSeverity> = [
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_NOTE,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_NOTE,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_NOTE,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_NOTE,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_NOTE,
    DiagSeverity.DS_NOTE,
    DiagSeverity.DS_ERROR,
]

public let DiagMessages: DiagnosticTable<String> = DiagnosticTable({ => [
    LegacyChirMessages.chir_diag_begin,
    LegacyChirMessages.chir_var_might_circular_dependency,
    LegacyChirMessages.chir_file_might_circular_dependency,
    LegacyChirMessages.chir_used_before_initialization,
    LegacyChirMessages.chir_sancov_illegal_usage_of_pc_table,
    LegacyChirMessages.chir_sancov_illegal_usage_of_level,
    LegacyChirMessages.interp_cannot_interp_node,
    LegacyChirMessages.interp_malloc_failed,
    LegacyChirMessages.interp_unsupported,
    LegacyChirMessages.interp_unsupported_type,
    LegacyChirMessages.interp_cannot_convert_array2ffi,
    LegacyChirMessages.interp_cannot_load_incremental_bchir,
    LegacyChirMessages.const_eval_exception,
    LegacyChirMessages.const_eval_load_dep,
    LegacyChirMessages.const_eval_unsupported,
    LegacyChirMessages.chir_diag_end,
    LegacyDriverMacroMessages.macro_expand_diag_begin,
    LegacyDriverMacroMessages.macro_undeclared_identifier,
    LegacyDriverMacroMessages.macro_expect_attributed_macro,
    LegacyDriverMacroMessages.macro_evaluate_failed,
    LegacyDriverMacroMessages.macro_expect_macro_definition,
    LegacyDriverMacroMessages.macro_undefined_pkg_name,
    LegacyDriverMacroMessages.macro_expect_plain_macro,
    LegacyDriverMacroMessages.macro_expand_invalid_attr_tokens,
    LegacyDriverMacroMessages.macro_expand_invalid_input_tokens,
    LegacyDriverMacroMessages.macro_expand_invalid_escape,
    LegacyDriverMacroMessages.macro_unexpect_def_and_call_in_same_pkg,
    LegacyDriverMacroMessages.macro_init_interpter_faild,
    LegacyDriverMacroMessages.macro_expand_invalid_node_replace,
    LegacyDriverMacroMessages.macro_ambiguous_match,
    LegacyDriverMacroMessages.macro_using_error,
    LegacyDriverMacroMessages.macro_expand_failed,
    LegacyDriverMacroMessages.not_find_macro_library,
    LegacyDriverMacroMessages.can_not_open_macro_library,
    LegacyDriverMacroMessages.macro_cannot_find_method,
    LegacyDriverMacroMessages.macro_expect_decl_not_enum_constructor,
    LegacyDriverMacroMessages.macro_expect_declaration,
    LegacyDriverMacroMessages.macro_expect_enum_constructor,
    LegacyDriverMacroMessages.macro_expect_one_enum_constructor,
    LegacyDriverMacroMessages.macro_expect_one_expr_or_pattern,
    LegacyDriverMacroMessages.macro_expect_one_expr,
    LegacyDriverMacroMessages.macro_unexpect_no_expr,
    LegacyDriverMacroMessages.macro_call_map_to_empty_value_token,
    LegacyDriverMacroMessages.macro_call_map_info_failed,
    LegacyDriverMacroMessages.macro_call_save_file_failed,
    LegacyDriverMacroMessages.macro_expand_code_should_not_have_macrocall,
    LegacyDriverMacroMessages.macro_expand_cannot_find_dependency,
    LegacyDriverMacroMessages.macro_expand_exception_occurred,
    LegacyDriverMacroMessages.macro_expand_failed_init_top_level,
    LegacyDriverMacroMessages.macro_named_parameter_after_unnamed,
    LegacyDriverMacroMessages.macro_unexpected_empty_parameter,
    LegacyDriverMacroMessages.macro_assert_parent_context_failed,
    LegacyDriverMacroMessages.macro_build_in_unexpect_params,
    LegacyDriverMacroMessages.macro_build_in_unexpect_params_attrs,
    LegacyDriverMacroMessages.macro_is_deprecated_error,
    LegacyDriverMacroMessages.macro_is_deprecated_warning,
    LegacyDriverMacroMessages.macro_expand_atexcl,
    LegacyDriverMacroMessages.macro_expand_diag_end,
    LegacySemaMessages.sema_diag_begin,
    LegacySemaMessages.sema_diag_report_error_message,
    LegacySemaMessages.sema_diag_report_note_message,
    LegacySemaMessages.sema_incompatible_expo_target_type,
    LegacySemaMessages.sema_ambiguous_expo_right_operand_type,
    LegacySemaMessages.sema_not_a_type,
    LegacySemaMessages.sema_incompatible_func_body_and_return_type,
    LegacySemaMessages.sema_type_must_toplevel,
    LegacySemaMessages.sema_undeclared_type_name,
    LegacySemaMessages.sema_undeclared_identifier,
    LegacySemaMessages.sema_redefinition,
    LegacySemaMessages.sema_expand_macro_redefinition,
    LegacySemaMessages.sema_previous_decl,
    LegacySemaMessages.sema_used_before_initialization,
    LegacySemaMessages.sema_global_var_used_before_initialization,
    LegacySemaMessages.sema_duplicated_item_in_enum,
    LegacySemaMessages.sema_invalid_constructor_in_enum,
    LegacySemaMessages.sema_multiple_constructor_in_enum,
    LegacySemaMessages.sema_enum_constructor_type_not_match,
    LegacySemaMessages.sema_invalid_enum_member_access,
    LegacySemaMessages.sema_invalid_type_param_of_enum_member_access,
    LegacySemaMessages.sema_invalid_loop_control,
    LegacySemaMessages.sema_cannot_currying,
    LegacySemaMessages.sema_value_type_recursive,
    LegacySemaMessages.sema_inheritance_cycle,
    LegacySemaMessages.sema_typealias_cycle,
    LegacySemaMessages.sema_typealias_external_refer_internal,
    LegacySemaMessages.sema_invalid_coalescing,
    LegacySemaMessages.sema_div_zero,
    LegacySemaMessages.sema_mod_zero,
    LegacySemaMessages.sema_arithmetical_op_overflow,
    LegacySemaMessages.sema_shift_count_overflow,
    LegacySemaMessages.sema_negative_shift_count,
    LegacySemaMessages.sema_func_capture_var_cannot_assign,
    LegacySemaMessages.sema_func_capture_var_cannot_return,
    LegacySemaMessages.sema_func_capture_var_cannot_param,
    LegacySemaMessages.sema_func_capture_var_cannot_expr,
    LegacySemaMessages.sema_invalid_unary_expr,
    LegacySemaMessages.sema_invalid_unary_expr_note,
    LegacySemaMessages.sema_fail_flow_expr_operand_has_named_param,
    LegacySemaMessages.sema_operator_overload_invalid_num_parameter,
    LegacySemaMessages.sema_operator_overload_built_in_unary_operator,
    LegacySemaMessages.sema_operator_overload_built_in_binary_operator,
    LegacySemaMessages.sema_operator_overload_can_not_has_default_param,
    LegacySemaMessages.sema_empty_arrayLit_type_undefined,
    LegacySemaMessages.sema_inconsistency_elemType,
    LegacySemaMessages.sema_tuple_pattern_not_match,
    LegacySemaMessages.sema_unsupport_operator,
    LegacySemaMessages.sema_array_size_type_error,
    LegacySemaMessages.sema_array_expression_param_type_error,
    LegacySemaMessages.sema_array_expression_type_error,
    LegacySemaMessages.sema_array_single_element_type_error,
    LegacySemaMessages.sema_array_element_type_error,
    LegacySemaMessages.sema_array_too_much_argument,
    LegacySemaMessages.sema_array_first_arg_cannot_be_named,
    LegacySemaMessages.sema_array_second_arg_cannot_be_named,
    LegacySemaMessages.sema_array_second_wrong_named_arg,
    LegacySemaMessages.sema_pointer_too_much_argument,
    LegacySemaMessages.sema_cfunc_too_many_arguments,
    LegacySemaMessages.sema_pointer_single_element_type_error,
    LegacySemaMessages.sema_pointer_unknow_generic_type,
    LegacySemaMessages.sema_builtin_invalid_index,
    LegacySemaMessages.sema_builtin_index_in_bound,
    LegacySemaMessages.sema_tuple_element_cmp_not_bool,
    LegacySemaMessages.sema_tuple_cmp_not_supported,
    LegacySemaMessages.sema_step_non_zero_range,
    LegacySemaMessages.sema_inconsistency_range_elemType,
    LegacySemaMessages.sema_range_step_not_int64,
    LegacySemaMessages.sema_no_match_function_declaration_for_call,
    LegacySemaMessages.sema_no_match_function_declaration_for_ref,
    LegacySemaMessages.sema_no_match_constructor,
    LegacySemaMessages.sema_ambiguous_arg_type,
    LegacySemaMessages.sema_ambiguous_match,
    LegacySemaMessages.sema_ambiguous_constructor_match,
    LegacySemaMessages.sema_ambiguous_func_ref,
    LegacySemaMessages.sema_mismatched_type_for_pattern_in_vardecl,
    LegacySemaMessages.sema_parameters_and_arguments_mismatch,
    LegacySemaMessages.sema_cstruct_cannot_autobox,
    LegacySemaMessages.sema_unit_cannot_as_cfunc_arg,
    LegacySemaMessages.sema_overload_conflicts,
    LegacySemaMessages.sema_no_match_operator_function_call,
    LegacySemaMessages.sema_pattern_can_not_be_assigned,
    LegacySemaMessages.sema_unknown_named_argument,
    LegacySemaMessages.sema_multiple_named_argument,
    LegacySemaMessages.sema_invalid_named_arguments,
    LegacySemaMessages.sema_unsupport_named_argument,
    LegacySemaMessages.sema_pattern_literal_expected,
    LegacySemaMessages.sema_pattern_not_match,
    LegacySemaMessages.sema_not_overload_in_match,
    LegacySemaMessages.sema_type_incompatible,
    LegacySemaMessages.sema_subscript_set_not_supported,
    LegacySemaMessages.sema_subscript_get_set_not_supported,
    LegacySemaMessages.sema_tuple_pattern_with_correct_size_expected,
    LegacySemaMessages.sema_enum_pattern_param_size_error,
    LegacySemaMessages.sema_match_case_must_have_default,
    LegacySemaMessages.sema_match_case_has_no_type,
    LegacySemaMessages.sema_package_internal_decl_obtain_illegal,
    LegacySemaMessages.sema_package_name_conflict,
    LegacySemaMessages.sema_invalid_access_control,
    LegacySemaMessages.sema_invalid_access_function,
    LegacySemaMessages.sema_invalid_file_hash,
    LegacySemaMessages.sema_func_no_override_or_redefine_modifier,
    LegacySemaMessages.sema_unexpected_param_for_entry,
    LegacySemaMessages.sema_unexpected_return_type_for_entry,
    LegacySemaMessages.sema_redefinition_entry,
    LegacySemaMessages.sema_missing_entry,
    LegacySemaMessages.sema_numeric_convert_must_be_numeric,
    LegacySemaMessages.sema_cfunc_ctor_must_be_cpointer,
    LegacySemaMessages.sema_ref_not_be_type,
    LegacySemaMessages.sema_expr_in_forin_must_has_iterator,
    LegacySemaMessages.sema_forin_pattern_must_be_irrefutable,
    LegacySemaMessages.sema_wrong_forin_guard,
    LegacySemaMessages.sema_generics_type_variable_not_defined,
    LegacySemaMessages.sema_generic_type_argument_not_match_constraint,
    LegacySemaMessages.sema_which_constraint_not_match,
    LegacySemaMessages.sema_generic_type_without_type_argument,
    LegacySemaMessages.sema_non_generic_function_with_type_argument,
    LegacySemaMessages.sema_throw_expr_with_wrong_type,
    LegacySemaMessages.sema_except_catch_type_error,
    LegacySemaMessages.sema_no_core_object,
    LegacySemaMessages.sema_invalid_intrinsic_decl,
    LegacySemaMessages.sema_generic_infinite_instantiation,
    LegacySemaMessages.sema_forbid_generic_nonstatic_method,
    LegacySemaMessages.sema_forbid_generic_constructor,
    LegacySemaMessages.sema_forbid_generic_finalizer,
    LegacySemaMessages.sema_import_not_in_current_module,
    LegacySemaMessages.sema_flow_expressions_use_this_or_super,
    LegacySemaMessages.sema_symbol_not_collected,
    LegacySemaMessages.sema_cannot_convert_literal,
    LegacySemaMessages.sema_cannot_have_parameter,
    LegacySemaMessages.sema_annotation_error_arg_num,
    LegacySemaMessages.sema_unexpected_wrapper,
    LegacySemaMessages.sema_native_var_error,
    LegacySemaMessages.sema_illegal_use_of_annotation,
    LegacySemaMessages.sema_cffi_cannot_have_type_param,
    LegacySemaMessages.sema_unsafe_function_invoke_failed,
    LegacySemaMessages.sema_func_capture_var_not_ctype,
    LegacySemaMessages.sema_cfunc_cannot_capture_var,
    LegacySemaMessages.sema_cfunc_cannot_capture_this,
    LegacySemaMessages.sema_illegal_ctype_generic_argument,
    LegacySemaMessages.sema_illegal_cpointer_generic_type,
    LegacySemaMessages.sema_invalid_cfunc_arg_type,
    LegacySemaMessages.sema_cfunc_type,
    LegacySemaMessages.sema_invalid_tuple_field_ctype,
    LegacySemaMessages.sema_enum_pattern_func_cty_error,
    LegacySemaMessages.sema_enum_pattern_func_param_cty_error,
    LegacySemaMessages.sema_illegal_ctype_member,
    LegacySemaMessages.sema_illegal_member_of_cstruct,
    LegacySemaMessages.sema_cfunc_cannot_have_unit_args,
    LegacySemaMessages.sema_cstruct_cannot_have_unit_fields,
    LegacySemaMessages.sema_cfunc_cannot_have_named_args,
    LegacySemaMessages.sema_cfunc_var_cannot_have_var_param,
    LegacySemaMessages.sema_inheritance_non_ref_type,
    LegacySemaMessages.sema_class_uninitialized_field,
    LegacySemaMessages.sema_this_or_super_not_allowed_to_initialize_non_static_member,
    LegacySemaMessages.sema_this_or_super_not_allowed_to_initialize_static_member,
    LegacySemaMessages.sema_illegal_usage_of_super_member,
    LegacySemaMessages.sema_illegal_usage_of_member,
    LegacySemaMessages.sema_invalid_assignment_to_this_expr,
    LegacySemaMessages.sema_invalid_override_member_in_class,
    LegacySemaMessages.sema_invalid_override_or_redefine_member_in_interface,
    LegacySemaMessages.sema_illegal_this_in_interface,
    LegacySemaMessages.sema_use_super_in_interface,
    LegacySemaMessages.sema_super_use_error_inside_non_class,
    LegacySemaMessages.sema_assignment_of_member_variable_cannot_use_this_or_super,
    LegacySemaMessages.sema_illegal_super_alone,
    LegacySemaMessages.sema_abstract_class_can_not_be_instantiated,
    LegacySemaMessages.sema_interface_can_not_be_instantiated,
    LegacySemaMessages.sema_non_inheritable_super_class,
    LegacySemaMessages.sema_superclass_must_be_placed_at_first,
    LegacySemaMessages.sema_illegal_multi_inheritance,
    LegacySemaMessages.sema_invalid_this_call_outside_ctor,
    LegacySemaMessages.sema_privated_abstract_func_in_class,
    LegacySemaMessages.sema_invalid_string_implementation,
    LegacySemaMessages.sema_invalid_tokens_implementation,
    LegacySemaMessages.sema_multiple_primary_constructors,
    LegacySemaMessages.sema_interface_is_not_inheritable,
    LegacySemaMessages.sema_interface_is_not_implementable,
    LegacySemaMessages.sema_inherit_duplicate_interface,
    LegacySemaMessages.sema_return_unit,
    LegacySemaMessages.sema_illegal_place_of_calling_this_or_super,
    LegacySemaMessages.sema_illegal_place_of_calling_this_primary_constructor,
    LegacySemaMessages.sema_this_super_use_error_outside_class,
    LegacySemaMessages.sema_missing_func_body,
    LegacySemaMessages.sema_interface_member_must_be_implemented,
    LegacySemaMessages.sema_interface_member_must_be_implemented_in_struct,
    LegacySemaMessages.sema_member_variable_can_not_shadow,
    LegacySemaMessages.sema_missing_overridden_func,
    LegacySemaMessages.sema_missing_redefined_func,
    LegacySemaMessages.sema_static_and_non_static_member_cannot_have_same_name,
    LegacySemaMessages.sema_generic_member_type_argument_different,
    LegacySemaMessages.sema_c_type_cannot_implement_interface,
    LegacySemaMessages.sema_illegal_access_non_static_member,
    LegacySemaMessages.sema_illegal_access_interface_field,
    LegacySemaMessages.sema_illegal_access_inner_classlike,
    LegacySemaMessages.sema_cannot_modify_var,
    LegacySemaMessages.sema_illegal_capture_this,
    LegacySemaMessages.sema_object_cannot_access_static_member,
    LegacySemaMessages.sema_abstract_method_cannot_be_accessed_directly,
    LegacySemaMessages.sema_return_type_invariance,
    LegacySemaMessages.sema_static_members_cannot_call_members,
    LegacySemaMessages.sema_class_inherit_non_class_nor_interface,
    LegacySemaMessages.sema_type_implement_non_interface,
    LegacySemaMessages.sema_interface_inherit_non_interface,
    LegacySemaMessages.sema_generic_in_operator_overload,
    LegacySemaMessages.sema_illegal_this_outside_struct_constructor,
    LegacySemaMessages.sema_static_function_cannot_access_non_static_member,
    LegacySemaMessages.sema_static_variable_cannot_access_non_static_member,
    LegacySemaMessages.sema_static_lambdaExpr_cannot_access_non_static,
    LegacySemaMessages.sema_redef_modify_static_func,
    LegacySemaMessages.sema_illegal_member_used_in_open_constructor,
    LegacySemaMessages.sema_finalizer_forbidden_in_class,
    LegacySemaMessages.sema_generic_no_member_match_in_upper_bounds,
    LegacySemaMessages.sema_generic_ambiguous_method_match_in_upper_bounds,
    LegacySemaMessages.sema_generic_no_method_match_in_upper_bounds,
    LegacySemaMessages.sema_cannot_instantiated_by_incomplete_type,
    LegacySemaMessages.sema_invalid_field_expose_access,
    LegacySemaMessages.sema_capture_this_or_instance_field_in_func,
    LegacySemaMessages.sema_use_this_as_an_expression_in_func,
    LegacySemaMessages.sema_incompatible_mut_modifier_between_struct_and_interface,
    LegacySemaMessages.sema_immutable_function_cannot_access_mutable_function,
    LegacySemaMessages.sema_invalid_position_of_this_type,
    LegacySemaMessages.sema_property_override_implement_type_diff,
    LegacySemaMessages.typealias_unused_type_parameters,
    LegacySemaMessages.sema_capture_has_shadow_variable,
    LegacySemaMessages.sema_useless_exception_type,
    LegacySemaMessages.sema_ignore_open,
    LegacySemaMessages.sema_found_candidate_decl,
    LegacySemaMessages.sema_found_possible_candidate_decl,
    LegacySemaMessages.sema_diag_end,
] })

public let warnGroups: Array<WarnGroup> = [
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.DEPRECATED,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.UNUSED,
    WarnGroup.SEMANTICS,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
]

public func DiagKindIndex(kind: DiagKind): Int64 {
    return match (kind) {
        case DiagKind.chir_diag_begin => 0
        case DiagKind.chir_var_might_circular_dependency => 1
        case DiagKind.chir_file_might_circular_dependency => 2
        case DiagKind.chir_used_before_initialization => 3
        case DiagKind.chir_sancov_illegal_usage_of_pc_table => 4
        case DiagKind.chir_sancov_illegal_usage_of_level => 5
        case DiagKind.interp_cannot_interp_node => 6
        case DiagKind.interp_malloc_failed => 7
        case DiagKind.interp_unsupported => 8
        case DiagKind.interp_unsupported_type => 9
        case DiagKind.interp_cannot_convert_array2ffi => 10
        case DiagKind.interp_cannot_load_incremental_bchir => 11
        case DiagKind.const_eval_exception => 12
        case DiagKind.const_eval_load_dep => 13
        case DiagKind.const_eval_unsupported => 14
        case DiagKind.chir_diag_end => 15
        case DiagKind.macro_expand_diag_begin => 16
        case DiagKind.macro_undeclared_identifier => 17
        case DiagKind.macro_expect_attributed_macro => 18
        case DiagKind.macro_evaluate_failed => 19
        case DiagKind.macro_expect_macro_definition => 20
        case DiagKind.macro_undefined_pkg_name => 21
        case DiagKind.macro_expect_plain_macro => 22
        case DiagKind.macro_expand_invalid_attr_tokens => 23
        case DiagKind.macro_expand_invalid_input_tokens => 24
        case DiagKind.macro_expand_invalid_escape => 25
        case DiagKind.macro_unexpect_def_and_call_in_same_pkg => 26
        case DiagKind.macro_init_interpter_faild => 27
        case DiagKind.macro_expand_invalid_node_replace => 28
        case DiagKind.macro_ambiguous_match => 29
        case DiagKind.macro_using_error => 30
        case DiagKind.macro_expand_failed => 31
        case DiagKind.not_find_macro_library => 32
        case DiagKind.can_not_open_macro_library => 33
        case DiagKind.macro_cannot_find_method => 34
        case DiagKind.macro_expect_decl_not_enum_constructor => 35
        case DiagKind.macro_expect_declaration => 36
        case DiagKind.macro_expect_enum_constructor => 37
        case DiagKind.macro_expect_one_enum_constructor => 38
        case DiagKind.macro_expect_one_expr_or_pattern => 39
        case DiagKind.macro_expect_one_expr => 40
        case DiagKind.macro_unexpect_no_expr => 41
        case DiagKind.macro_call_map_to_empty_value_token => 42
        case DiagKind.macro_call_map_info_failed => 43
        case DiagKind.macro_call_save_file_failed => 44
        case DiagKind.macro_expand_code_should_not_have_macrocall => 45
        case DiagKind.macro_expand_cannot_find_dependency => 46
        case DiagKind.macro_expand_exception_occurred => 47
        case DiagKind.macro_expand_failed_init_top_level => 48
        case DiagKind.macro_named_parameter_after_unnamed => 49
        case DiagKind.macro_unexpected_empty_parameter => 50
        case DiagKind.macro_assert_parent_context_failed => 51
        case DiagKind.macro_build_in_unexpect_params => 52
        case DiagKind.macro_build_in_unexpect_params_attrs => 53
        case DiagKind.macro_is_deprecated_error => 54
        case DiagKind.macro_is_deprecated_warning => 55
        case DiagKind.macro_expand_atexcl => 56
        case DiagKind.macro_expand_diag_end => 57
        case DiagKind.sema_diag_begin => 58
        case DiagKind.sema_diag_report_error_message => 59
        case DiagKind.sema_diag_report_note_message => 60
        case DiagKind.sema_incompatible_expo_target_type => 61
        case DiagKind.sema_ambiguous_expo_right_operand_type => 62
        case DiagKind.sema_not_a_type => 63
        case DiagKind.sema_incompatible_func_body_and_return_type => 64
        case DiagKind.sema_type_must_toplevel => 65
        case DiagKind.sema_undeclared_type_name => 66
        case DiagKind.sema_undeclared_identifier => 67
        case DiagKind.sema_redefinition => 68
        case DiagKind.sema_expand_macro_redefinition => 69
        case DiagKind.sema_previous_decl => 70
        case DiagKind.sema_used_before_initialization => 71
        case DiagKind.sema_global_var_used_before_initialization => 72
        case DiagKind.sema_duplicated_item_in_enum => 73
        case DiagKind.sema_invalid_constructor_in_enum => 74
        case DiagKind.sema_multiple_constructor_in_enum => 75
        case DiagKind.sema_enum_constructor_type_not_match => 76
        case DiagKind.sema_invalid_enum_member_access => 77
        case DiagKind.sema_invalid_type_param_of_enum_member_access => 78
        case DiagKind.sema_invalid_loop_control => 79
        case DiagKind.sema_cannot_currying => 80
        case DiagKind.sema_value_type_recursive => 81
        case DiagKind.sema_inheritance_cycle => 82
        case DiagKind.sema_typealias_cycle => 83
        case DiagKind.sema_typealias_external_refer_internal => 84
        case DiagKind.sema_invalid_coalescing => 85
        case DiagKind.sema_div_zero => 86
        case DiagKind.sema_mod_zero => 87
        case DiagKind.sema_arithmetical_op_overflow => 88
        case DiagKind.sema_shift_count_overflow => 89
        case DiagKind.sema_negative_shift_count => 90
        case DiagKind.sema_func_capture_var_cannot_assign => 91
        case DiagKind.sema_func_capture_var_cannot_return => 92
        case DiagKind.sema_func_capture_var_cannot_param => 93
        case DiagKind.sema_func_capture_var_cannot_expr => 94
        case DiagKind.sema_invalid_unary_expr => 95
        case DiagKind.sema_invalid_unary_expr_note => 96
        case DiagKind.sema_fail_flow_expr_operand_has_named_param => 97
        case DiagKind.sema_operator_overload_invalid_num_parameter => 98
        case DiagKind.sema_operator_overload_built_in_unary_operator => 99
        case DiagKind.sema_operator_overload_built_in_binary_operator => 100
        case DiagKind.sema_operator_overload_can_not_has_default_param => 101
        case DiagKind.sema_empty_arrayLit_type_undefined => 102
        case DiagKind.sema_inconsistency_elemType => 103
        case DiagKind.sema_tuple_pattern_not_match => 104
        case DiagKind.sema_unsupport_operator => 105
        case DiagKind.sema_array_size_type_error => 106
        case DiagKind.sema_array_expression_param_type_error => 107
        case DiagKind.sema_array_expression_type_error => 108
        case DiagKind.sema_array_single_element_type_error => 109
        case DiagKind.sema_array_element_type_error => 110
        case DiagKind.sema_array_too_much_argument => 111
        case DiagKind.sema_array_first_arg_cannot_be_named => 112
        case DiagKind.sema_array_second_arg_cannot_be_named => 113
        case DiagKind.sema_array_second_wrong_named_arg => 114
        case DiagKind.sema_pointer_too_much_argument => 115
        case DiagKind.sema_cfunc_too_many_arguments => 116
        case DiagKind.sema_pointer_single_element_type_error => 117
        case DiagKind.sema_pointer_unknow_generic_type => 118
        case DiagKind.sema_builtin_invalid_index => 119
        case DiagKind.sema_builtin_index_in_bound => 120
        case DiagKind.sema_tuple_element_cmp_not_bool => 121
        case DiagKind.sema_tuple_cmp_not_supported => 122
        case DiagKind.sema_step_non_zero_range => 123
        case DiagKind.sema_inconsistency_range_elemType => 124
        case DiagKind.sema_range_step_not_int64 => 125
        case DiagKind.sema_no_match_function_declaration_for_call => 126
        case DiagKind.sema_no_match_function_declaration_for_ref => 127
        case DiagKind.sema_no_match_constructor => 128
        case DiagKind.sema_ambiguous_arg_type => 129
        case DiagKind.sema_ambiguous_match => 130
        case DiagKind.sema_ambiguous_constructor_match => 131
        case DiagKind.sema_ambiguous_func_ref => 132
        case DiagKind.sema_mismatched_type_for_pattern_in_vardecl => 133
        case DiagKind.sema_parameters_and_arguments_mismatch => 134
        case DiagKind.sema_cstruct_cannot_autobox => 135
        case DiagKind.sema_unit_cannot_as_cfunc_arg => 136
        case DiagKind.sema_overload_conflicts => 137
        case DiagKind.sema_no_match_operator_function_call => 138
        case DiagKind.sema_pattern_can_not_be_assigned => 139
        case DiagKind.sema_unknown_named_argument => 140
        case DiagKind.sema_multiple_named_argument => 141
        case DiagKind.sema_invalid_named_arguments => 142
        case DiagKind.sema_unsupport_named_argument => 143
        case DiagKind.sema_pattern_literal_expected => 144
        case DiagKind.sema_pattern_not_match => 145
        case DiagKind.sema_not_overload_in_match => 146
        case DiagKind.sema_type_incompatible => 147
        case DiagKind.sema_subscript_set_not_supported => 148
        case DiagKind.sema_subscript_get_set_not_supported => 149
        case DiagKind.sema_tuple_pattern_with_correct_size_expected => 150
        case DiagKind.sema_enum_pattern_param_size_error => 151
        case DiagKind.sema_match_case_must_have_default => 152
        case DiagKind.sema_match_case_has_no_type => 153
        case DiagKind.sema_package_internal_decl_obtain_illegal => 154
        case DiagKind.sema_package_name_conflict => 155
        case DiagKind.sema_invalid_access_control => 156
        case DiagKind.sema_invalid_access_function => 157
        case DiagKind.sema_invalid_file_hash => 158
        case DiagKind.sema_func_no_override_or_redefine_modifier => 159
        case DiagKind.sema_unexpected_param_for_entry => 160
        case DiagKind.sema_unexpected_return_type_for_entry => 161
        case DiagKind.sema_redefinition_entry => 162
        case DiagKind.sema_missing_entry => 163
        case DiagKind.sema_numeric_convert_must_be_numeric => 164
        case DiagKind.sema_cfunc_ctor_must_be_cpointer => 165
        case DiagKind.sema_ref_not_be_type => 166
        case DiagKind.sema_expr_in_forin_must_has_iterator => 167
        case DiagKind.sema_forin_pattern_must_be_irrefutable => 168
        case DiagKind.sema_wrong_forin_guard => 169
        case DiagKind.sema_generics_type_variable_not_defined => 170
        case DiagKind.sema_generic_type_argument_not_match_constraint => 171
        case DiagKind.sema_which_constraint_not_match => 172
        case DiagKind.sema_generic_type_without_type_argument => 173
        case DiagKind.sema_non_generic_function_with_type_argument => 174
        case DiagKind.sema_throw_expr_with_wrong_type => 175
        case DiagKind.sema_except_catch_type_error => 176
        case DiagKind.sema_no_core_object => 177
        case DiagKind.sema_invalid_intrinsic_decl => 178
        case DiagKind.sema_generic_infinite_instantiation => 179
        case DiagKind.sema_forbid_generic_nonstatic_method => 180
        case DiagKind.sema_forbid_generic_constructor => 181
        case DiagKind.sema_forbid_generic_finalizer => 182
        case DiagKind.sema_import_not_in_current_module => 183
        case DiagKind.sema_flow_expressions_use_this_or_super => 184
        case DiagKind.sema_symbol_not_collected => 185
        case DiagKind.sema_cannot_convert_literal => 186
        case DiagKind.sema_cannot_have_parameter => 187
        case DiagKind.sema_annotation_error_arg_num => 188
        case DiagKind.sema_unexpected_wrapper => 189
        case DiagKind.sema_native_var_error => 190
        case DiagKind.sema_illegal_use_of_annotation => 191
        case DiagKind.sema_cffi_cannot_have_type_param => 192
        case DiagKind.sema_unsafe_function_invoke_failed => 193
        case DiagKind.sema_func_capture_var_not_ctype => 194
        case DiagKind.sema_cfunc_cannot_capture_var => 195
        case DiagKind.sema_cfunc_cannot_capture_this => 196
        case DiagKind.sema_illegal_ctype_generic_argument => 197
        case DiagKind.sema_illegal_cpointer_generic_type => 198
        case DiagKind.sema_invalid_cfunc_arg_type => 199
        case DiagKind.sema_cfunc_type => 200
        case DiagKind.sema_invalid_tuple_field_ctype => 201
        case DiagKind.sema_enum_pattern_func_cty_error => 202
        case DiagKind.sema_enum_pattern_func_param_cty_error => 203
        case DiagKind.sema_illegal_ctype_member => 204
        case DiagKind.sema_illegal_member_of_cstruct => 205
        case DiagKind.sema_cfunc_cannot_have_unit_args => 206
        case DiagKind.sema_cstruct_cannot_have_unit_fields => 207
        case DiagKind.sema_cfunc_cannot_have_named_args => 208
        case DiagKind.sema_cfunc_var_cannot_have_var_param => 209
        case DiagKind.sema_inheritance_non_ref_type => 210
        case DiagKind.sema_class_uninitialized_field => 211
        case DiagKind.sema_this_or_super_not_allowed_to_initialize_non_static_member => 212
        case DiagKind.sema_this_or_super_not_allowed_to_initialize_static_member => 213
        case DiagKind.sema_illegal_usage_of_super_member => 214
        case DiagKind.sema_illegal_usage_of_member => 215
        case DiagKind.sema_invalid_assignment_to_this_expr => 216
        case DiagKind.sema_invalid_override_member_in_class => 217
        case DiagKind.sema_invalid_override_or_redefine_member_in_interface => 218
        case DiagKind.sema_illegal_this_in_interface => 219
        case DiagKind.sema_use_super_in_interface => 220
        case DiagKind.sema_super_use_error_inside_non_class => 221
        case DiagKind.sema_assignment_of_member_variable_cannot_use_this_or_super => 222
        case DiagKind.sema_illegal_super_alone => 223
        case DiagKind.sema_abstract_class_can_not_be_instantiated => 224
        case DiagKind.sema_interface_can_not_be_instantiated => 225
        case DiagKind.sema_non_inheritable_super_class => 226
        case DiagKind.sema_superclass_must_be_placed_at_first => 227
        case DiagKind.sema_illegal_multi_inheritance => 228
        case DiagKind.sema_invalid_this_call_outside_ctor => 229
        case DiagKind.sema_privated_abstract_func_in_class => 230
        case DiagKind.sema_invalid_string_implementation => 231
        case DiagKind.sema_invalid_tokens_implementation => 232
        case DiagKind.sema_multiple_primary_constructors => 233
        case DiagKind.sema_interface_is_not_inheritable => 234
        case DiagKind.sema_interface_is_not_implementable => 235
        case DiagKind.sema_inherit_duplicate_interface => 236
        case DiagKind.sema_return_unit => 237
        case DiagKind.sema_illegal_place_of_calling_this_or_super => 238
        case DiagKind.sema_illegal_place_of_calling_this_primary_constructor => 239
        case DiagKind.sema_this_super_use_error_outside_class => 240
        case DiagKind.sema_missing_func_body => 241
        case DiagKind.sema_interface_member_must_be_implemented => 242
        case DiagKind.sema_interface_member_must_be_implemented_in_struct => 243
        case DiagKind.sema_member_variable_can_not_shadow => 244
        case DiagKind.sema_missing_overridden_func => 245
        case DiagKind.sema_missing_redefined_func => 246
        case DiagKind.sema_static_and_non_static_member_cannot_have_same_name => 247
        case DiagKind.sema_generic_member_type_argument_different => 248
        case DiagKind.sema_c_type_cannot_implement_interface => 249
        case DiagKind.sema_illegal_access_non_static_member => 250
        case DiagKind.sema_illegal_access_interface_field => 251
        case DiagKind.sema_illegal_access_inner_classlike => 252
        case DiagKind.sema_cannot_modify_var => 253
        case DiagKind.sema_illegal_capture_this => 254
        case DiagKind.sema_object_cannot_access_static_member => 255
        case DiagKind.sema_abstract_method_cannot_be_accessed_directly => 256
        case DiagKind.sema_return_type_invariance => 257
        case DiagKind.sema_static_members_cannot_call_members => 258
        case DiagKind.sema_class_inherit_non_class_nor_interface => 259
        case DiagKind.sema_type_implement_non_interface => 260
        case DiagKind.sema_interface_inherit_non_interface => 261
        case DiagKind.sema_generic_in_operator_overload => 262
        case DiagKind.sema_illegal_this_outside_struct_constructor => 263
        case DiagKind.sema_static_function_cannot_access_non_static_member => 264
        case DiagKind.sema_static_variable_cannot_access_non_static_member => 265
        case DiagKind.sema_static_lambdaExpr_cannot_access_non_static => 266
        case DiagKind.sema_redef_modify_static_func => 267
        case DiagKind.sema_illegal_member_used_in_open_constructor => 268
        case DiagKind.sema_finalizer_forbidden_in_class => 269
        case DiagKind.sema_generic_no_member_match_in_upper_bounds => 270
        case DiagKind.sema_generic_ambiguous_method_match_in_upper_bounds => 271
        case DiagKind.sema_generic_no_method_match_in_upper_bounds => 272
        case DiagKind.sema_cannot_instantiated_by_incomplete_type => 273
        case DiagKind.sema_invalid_field_expose_access => 274
        case DiagKind.sema_capture_this_or_instance_field_in_func => 275
        case DiagKind.sema_use_this_as_an_expression_in_func => 276
        case DiagKind.sema_incompatible_mut_modifier_between_struct_and_interface => 277
        case DiagKind.sema_immutable_function_cannot_access_mutable_function => 278
        case DiagKind.sema_invalid_position_of_this_type => 279
        case DiagKind.sema_property_override_implement_type_diff => 280
        case DiagKind.typealias_unused_type_parameters => 281
        case DiagKind.sema_capture_has_shadow_variable => 282
        case DiagKind.sema_useless_exception_type => 283
        case DiagKind.sema_ignore_open => 284
        case DiagKind.sema_found_candidate_decl => 285
        case DiagKind.sema_found_possible_candidate_decl => 286
        case DiagKind.sema_diag_end => 287
    }
}

public func DiagKindName(kind: DiagKind): String {
    return DIAG_KIND_STR[DiagKindIndex(kind)]
}

public func GetDiagnoseCategory(diagKind: DiagKind): DiagCategory {
    let idx = DiagKindIndex(diagKind)
    if (idx > 16 && idx <= 57) { return DiagCategory.MACRO_EXPAND }
    if (idx > 58 && idx <= 287) { return DiagCategory.SEMA }
    return DiagCategory.OTHER
}

extend DiagKind <: Equatable<DiagKind> {
    public operator func ==(right: DiagKind): Bool {
        return DiagKindIndex(this) == DiagKindIndex(right)
    }

    public operator func !=(right: DiagKind): Bool {
        return !(this == right)
    }
}
