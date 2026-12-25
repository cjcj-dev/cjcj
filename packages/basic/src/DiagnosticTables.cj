package cjcj::basic

// These parallel tables follow DiagKindRefactorIndex order. Message templates
// live in the corresponding DiagTable domain files.
public let errorData: DiagnosticTable<ErrorData> = DiagnosticTable({ => [
    ErrorData(ChirMessages.chir_diag_begin),
    ErrorData(ChirMessages.chir_used_before_initialization),
    ErrorData(ChirMessages.chir_illegal_usage_of_member),
    ErrorData(ChirMessages.chir_cannot_assign_initialized_let_variable),
    ErrorData(ChirMessages.chir_class_uninitialized_field),
    ErrorData(ChirMessages.chir_illegal_usage_of_super_member),
    ErrorData(ChirMessages.chir_arithmetic_operator_overflow),
    ErrorData(ChirMessages.chir_idx_out_of_bounds),
    ErrorData(ChirMessages.chir_divisor_is_zero),
    ErrorData(ChirMessages.chir_shift_length_overflow),
    ErrorData(ChirMessages.chir_typecast_overflow),
    ErrorData(ChirMessages.chir_step_non_zero_range),
    ErrorData(ChirMessages.chir_dce_unreachable_statement),
    ErrorData(ChirMessages.chir_dce_unreachable_function),
    ErrorData(ChirMessages.chir_dce_unreachable_return),
    ErrorData(ChirMessages.chir_dce_unreachable_if),
    ErrorData(ChirMessages.chir_dce_unreachable),
    ErrorData(ChirMessages.chir_dce_unreachable_expression_hint),
    ErrorData(ChirMessages.chir_dce_unreachable_block_in_expression),
    ErrorData(ChirMessages.chir_dce_unreachable_block),
    ErrorData(ChirMessages.chir_dce_unused_expression),
    ErrorData(ChirMessages.chir_dce_unused_function),
    ErrorData(ChirMessages.chir_dce_unused_function_main),
    ErrorData(ChirMessages.chir_dce_unreachable_expression),
    ErrorData(ChirMessages.chir_dce_unused_variable),
    ErrorData(ChirMessages.chir_dce_unused_operator),
    ErrorData(ChirMessages.chir_unreachable_pattern),
    ErrorData(ChirMessages.chir_eval_support),
    ErrorData(ChirMessages.chir_annotation_not_applicable),
    ErrorData(ChirMessages.chir_diag_end),
    ErrorData(DriverMacroMessages.conditional_compilation_diag_begin),
    ErrorData(DriverMacroMessages.conditional_compilation_not_support_op),
    ErrorData(DriverMacroMessages.conditional_compilation_not_support_this_condition),
    ErrorData(DriverMacroMessages.conditional_compilation_not_support_builtin_value),
    ErrorData(DriverMacroMessages.conditional_compilation_not_support_cjc_version_format),
    ErrorData(DriverMacroMessages.conditional_compilation_invalid_condition_expr),
    ErrorData(DriverMacroMessages.conditional_compilation_not_have_condition_expr),
    ErrorData(DriverMacroMessages.conditional_compilation_invalid_condition_value),
    ErrorData(DriverMacroMessages.conditional_compilation_just_support_block),
    ErrorData(DriverMacroMessages.conditional_compilation_unexpected_after_macro),
    ErrorData(DriverMacroMessages.conditional_compilation_diag_end),
    ErrorData(DriverMacroMessages.driver_diag_begin),
    ErrorData(DriverMacroMessages.no_such_file_or_directory),
    ErrorData(DriverMacroMessages.no_such_directory),
    ErrorData(DriverMacroMessages.not_a_directory),
    ErrorData(DriverMacroMessages.not_a_file),
    ErrorData(DriverMacroMessages.permission_denied),
    ErrorData(DriverMacroMessages.invalid_path),
    ErrorData(DriverMacroMessages.no_such_file_or_directory_of_macro_obj),
    ErrorData(DriverMacroMessages.input_file_overwritten_by_generated_output),
    ErrorData(DriverMacroMessages.bc_file_open_failed),
    ErrorData(DriverMacroMessages.bc_parse_failed),
    ErrorData(DriverMacroMessages.bc_invalid_package_name),
    ErrorData(DriverMacroMessages.driver_warning_no_such_file),
    ErrorData(DriverMacroMessages.driver_warning_no_such_file_or_directory),
    ErrorData(DriverMacroMessages.driver_warning_no_such_directory),
    ErrorData(DriverMacroMessages.driver_warning_not_a_directory),
    ErrorData(DriverMacroMessages.driver_warning_not_a_file),
    ErrorData(DriverMacroMessages.driver_warning_permission_denied),
    ErrorData(DriverMacroMessages.driver_warning_invalid_path),
    ErrorData(DriverMacroMessages.driver_warning_unexpected_file_extension),
    ErrorData(DriverMacroMessages.driver_warning_argument_unused),
    ErrorData(DriverMacroMessages.driver_warning_path_close_to_length_limit),
    ErrorData(DriverMacroMessages.driver_invalid_compile_target),
    ErrorData(DriverMacroMessages.driver_warning_unusable_static),
    ErrorData(DriverMacroMessages.driver_static_std_for_ohos),
    ErrorData(DriverMacroMessages.driver_warning_no_support_static),
    ErrorData(DriverMacroMessages.driver_require_package_directory),
    ErrorData(DriverMacroMessages.driver_require_package_directory_scan_dependency),
    ErrorData(DriverMacroMessages.driver_require_one_package_directory),
    ErrorData(DriverMacroMessages.driver_require_one_package_directory_scan_dependency),
    ErrorData(DriverMacroMessages.driver_source_cjo_empty),
    ErrorData(DriverMacroMessages.driver_not_accept_cjo_inputs_when),
    ErrorData(DriverMacroMessages.driver_source_file_empty),
    ErrorData(DriverMacroMessages.driver_invalid_source_file),
    ErrorData(DriverMacroMessages.driver_invalid_file_or_directory),
    ErrorData(DriverMacroMessages.driver_invalid_binary_file),
    ErrorData(DriverMacroMessages.driver_invalid_unsupport_extension),
    ErrorData(DriverMacroMessages.driver_invalid_require_extension),
    ErrorData(DriverMacroMessages.driver_path_exceeds_length_limit),
    ErrorData(DriverMacroMessages.driver_unsupported_target_cpu),
    ErrorData(DriverMacroMessages.driver_require_common_chir_for_each_common_cjo),
    ErrorData(DriverMacroMessages.driver_require_experimental),
    ErrorData(DriverMacroMessages.driver_static_dystd_conflict),
    ErrorData(DriverMacroMessages.driver_target_lto_unsupported),
    ErrorData(DriverMacroMessages.driver_cfg_value_err),
    ErrorData(DriverMacroMessages.driver_cfg_toml_content_err),
    ErrorData(DriverMacroMessages.dirver_cfg_invaild_identifier),
    ErrorData(DriverMacroMessages.dirver_cfg_same_with_builtin),
    ErrorData(DriverMacroMessages.dirver_cfg_key_repeat),
    ErrorData(DriverMacroMessages.dirver_cfg_not_a_dir),
    ErrorData(DriverMacroMessages.driver_cfg_file_read_failed),
    ErrorData(DriverMacroMessages.driver_cfg_path_ignored),
    ErrorData(DriverMacroMessages.driver_invalid_compile_as_exe),
    ErrorData(DriverMacroMessages.driver_invalid_compile_as_exe_platform),
    ErrorData(DriverMacroMessages.driver_invalid_visible_pkgs),
    ErrorData(DriverMacroMessages.driver_invalid_visible_pkgs_conflict),
    ErrorData(DriverMacroMessages.driver_ineffective_option),
    ErrorData(DriverMacroMessages.driver_useless_option),
    ErrorData(DriverMacroMessages.driver_unsupport_compile_package_with_source_file),
    ErrorData(DriverMacroMessages.driver_unsupport_compile_source_file_with_path),
    ErrorData(DriverMacroMessages.driver_deprecated_option),
    ErrorData(DriverMacroMessages.driver_pgo_both_gen_and_use),
    ErrorData(DriverMacroMessages.driver_ohos_pgo_gen_without_file),
    ErrorData(DriverMacroMessages.driver_pgo_invalid_profile_extension),
    ErrorData(DriverMacroMessages.not_a_valid_plugin),
    ErrorData(DriverMacroMessages.plugin_throws_exception),
    ErrorData(DriverMacroMessages.driver_diag_end),
    ErrorData(DriverMacroMessages.frontend_diag_begin),
    ErrorData(DriverMacroMessages.frontend_failed_to_detect_cangjie_home),
    ErrorData(DriverMacroMessages.frontend_failed_to_detect_cangjie_modules),
    ErrorData(DriverMacroMessages.frontend_invalid_output_path),
    ErrorData(DriverMacroMessages.frontend_diag_end),
    ErrorData(DriverMacroMessages.incremental_compilation_diag_begin),
    ErrorData(DriverMacroMessages.cache_search_error),
    ErrorData(DriverMacroMessages.incremental_compilation_diag_end),
    ErrorData(LexParseMessages.lex_diag_begin),
    ErrorData(LexParseMessages.lex_unknown_start_of_token),
    ErrorData(LexParseMessages.lex_unexpected_digit),
    ErrorData(LexParseMessages.lex_cannot_start_with_digit),
    ErrorData(LexParseMessages.lex_expected_digit),
    ErrorData(LexParseMessages.lex_unexpected_decimal_point),
    ErrorData(LexParseMessages.lex_unexpected_exponent_part),
    ErrorData(LexParseMessages.lex_expected_exponent_part),
    ErrorData(LexParseMessages.lex_expected_identifier_after_dollar),
    ErrorData(LexParseMessages.lex_unrecognized_symbol),
    ErrorData(LexParseMessages.lex_expected_identifier),
    ErrorData(LexParseMessages.lex_expected_back_quote),
    ErrorData(LexParseMessages.lex_unterminated_single_line_string),
    ErrorData(LexParseMessages.lex_unterminated_multi_line_string),
    ErrorData(LexParseMessages.lex_unterminated_interpolation),
    ErrorData(LexParseMessages.lex_multiline_string_start_from_newline),
    ErrorData(LexParseMessages.lex_unterminated_raw_string),
    ErrorData(LexParseMessages.lex_expected_quote_in_raw_string),
    ErrorData(LexParseMessages.lex_unrecognized_escape),
    ErrorData(LexParseMessages.lex_unterminated_block_comment),
    ErrorData(LexParseMessages.lex_expected_left_bracket),
    ErrorData(LexParseMessages.lex_expected_right_bracket),
    ErrorData(LexParseMessages.lex_expected_right_bracket_or_hexadecimal),
    ErrorData(LexParseMessages.lex_expected_character),
    ErrorData(LexParseMessages.lex_expected_letter_after_underscore),
    ErrorData(LexParseMessages.lex_illegal_integer_suffix),
    ErrorData(LexParseMessages.lex_illegal_float_suffix),
    ErrorData(LexParseMessages.lex_illegal_non_decimal_float),
    ErrorData(LexParseMessages.lex_expected_character_in_char_literal),
    ErrorData(LexParseMessages.lex_unterminated_char_literal),
    ErrorData(LexParseMessages.lex_characters_overflow),
    ErrorData(LexParseMessages.lex_unknown_suffix),
    ErrorData(LexParseMessages.lex_illegal_UTF8_encoding_byte),
    ErrorData(LexParseMessages.lex_illegal_unicode),
    ErrorData(LexParseMessages.lex_unsecure_unicode),
    ErrorData(LexParseMessages.lex_illegal_uni_character_literal),
    ErrorData(LexParseMessages.lex_too_many_digits),
    ErrorData(LexParseMessages.lex_unrecognized_char_in_binary_string),
    ErrorData(LexParseMessages.lex_diag_end),
    ErrorData(ModuleMessages.module_diag_begin),
    ErrorData(ModuleMessages.module_read_file_to_buffer_failed),
    ErrorData(ModuleMessages.module_common_part_path_is_required),
    ErrorData(ModuleMessages.module_read_file_conflicted),
    ErrorData(ModuleMessages.module_version_not_identical),
    ErrorData(ModuleMessages.module_open_bcFile_failed),
    ErrorData(ModuleMessages.module_loaded_ast_failed),
    ErrorData(ModuleMessages.module_loaded_ast_failed_with_version),
    ErrorData(ModuleMessages.module_same_name_with_indirect_dependent_pkg),
    ErrorData(ModuleMessages.module_common_cjo_no_options),
    ErrorData(ModuleMessages.module_common_cjo_debug_mismatch),
    ErrorData(ModuleMessages.module_common_cjo_opt_mismatch),
    ErrorData(ModuleMessages.module_unsupport_circular_dependencies),
    ErrorData(ModuleMessages.module_common_cjo_wrong_package),
    ErrorData(ModuleMessages.module_diag_end),
    ErrorData(ModuleMessages.import_package_diag_begin),
    ErrorData(ModuleMessages.package_unsupport_save),
    ErrorData(ModuleMessages.package_unsupported_load),
    ErrorData(ModuleMessages.package_invalid_cjo_dependency),
    ErrorData(ModuleMessages.package_decl_not_find_in_package),
    ErrorData(ModuleMessages.package_search_error),
    ErrorData(ModuleMessages.bc_cjo_error),
    ErrorData(ModuleMessages.package_import_itself_illegal),
    ErrorData(ModuleMessages.package_missed_cjo_main_pkg_part_for_test_pkg),
    ErrorData(ModuleMessages.package_multiple_package_declarations),
    ErrorData(ModuleMessages.package_name_not_identical_lsp),
    ErrorData(ModuleMessages.package_name_inconsistent_with_macro),
    ErrorData(ModuleMessages.package_shadowed_import),
    ErrorData(ModuleMessages.package_conflict_import),
    ErrorData(ModuleMessages.package_cannot_export_macro_package),
    ErrorData(ModuleMessages.package_import_inconsistent),
    ErrorData(ModuleMessages.package_mocking_support_inconsistency),
    ErrorData(ModuleMessages.package_accessibility),
    ErrorData(ModuleMessages.package_re_export_package_name),
    ErrorData(ModuleMessages.package_root_package_should_be_public),
    ErrorData(ModuleMessages.packages_visibility_inconsistent),
    ErrorData(ModuleMessages.packages_macro_inconsistent),
    ErrorData(ModuleMessages.feature_already_seen_name),
    ErrorData(ModuleMessages.feature_null_declaration),
    ErrorData(ModuleMessages.feature_different_consistency),
    ErrorData(ModuleMessages.feature_is_not_subset_of_child_set),
    ErrorData(ModuleMessages.import_package_diag_end),
    ErrorData(LexParseMessages.parse_diag_begin),
    ErrorData(LexParseMessages.parse_expected_name),
    ErrorData(LexParseMessages.parse_unexpected_newline_between_at_and_mc),
    ErrorData(LexParseMessages.parse_expect_escape_dollar_token),
    ErrorData(LexParseMessages.parse_varray_type_parameter),
    ErrorData(LexParseMessages.parse_varray_type_args_mismatch),
    ErrorData(LexParseMessages.parse_expect_integer_literal_varray),
    ErrorData(LexParseMessages.parse_varray_with_paren),
    ErrorData(LexParseMessages.parse_expected_import),
    ErrorData(LexParseMessages.parse_expected_right_delimiter),
    ErrorData(LexParseMessages.parse_not_allowed_raw_identifier),
    ErrorData(LexParseMessages.parse_invalid_return_type),
    ErrorData(LexParseMessages.parse_unmatched_right_delimiter),
    ErrorData(LexParseMessages.parse_expected_literal),
    ErrorData(LexParseMessages.parse_expected_pattern),
    ErrorData(LexParseMessages.parse_expected_backarrow_in_let_cond),
    ErrorData(LexParseMessages.parse_expected_left_paren_after),
    ErrorData(LexParseMessages.parse_expected_left_angle_after),
    ErrorData(LexParseMessages.parse_expected_expr_or_decl_in),
    ErrorData(LexParseMessages.parse_expected_catch_or_finally_in_try),
    ErrorData(LexParseMessages.parse_expected_catch_or_handle_or_finally_in_try),
    ErrorData(LexParseMessages.parse_expected_colon_in_catch_pattern),
    ErrorData(LexParseMessages.parse_expected_colon_in_effect_pattern),
    ErrorData(LexParseMessages.parse_expected_wildcard_or_exception_pattern),
    ErrorData(LexParseMessages.parse_expected_wildcard_or_effect_pattern),
    ErrorData(LexParseMessages.parse_expected_double_arrow_in_case),
    ErrorData(LexParseMessages.parse_selector_or_match_expression_body),
    ErrorData(LexParseMessages.parse_expected_left_brace),
    ErrorData(LexParseMessages.parse_expected_left_paren),
    ErrorData(LexParseMessages.parse_expected_case),
    ErrorData(LexParseMessages.parse_unexpected_line_break),
    ErrorData(LexParseMessages.parse_expected_paren_or_brace_after_try),
    ErrorData(LexParseMessages.parse_expected_assignment),
    ErrorData(LexParseMessages.parse_expected_in_forin_expression),
    ErrorData(LexParseMessages.parse_expected_while_in_do_while),
    ErrorData(LexParseMessages.parse_expected_double_arrow_in_lambda),
    ErrorData(LexParseMessages.parse_expected_ccd_in_lambda),
    ErrorData(LexParseMessages.parse_expected_character),
    ErrorData(LexParseMessages.parse_expected_character_after),
    ErrorData(LexParseMessages.parse_importing_by_package_name_is_not_supported),
    ErrorData(LexParseMessages.parse_expected_decl),
    ErrorData(LexParseMessages.parse_expected_one_of_identifier_or_pattern),
    ErrorData(LexParseMessages.parse_expected_get_or_set_in_prop),
    ErrorData(LexParseMessages.parse_expected_where_brace),
    ErrorData(LexParseMessages.parse_expected_lt_brace),
    ErrorData(LexParseMessages.parse_expected_lt_paren),
    ErrorData(LexParseMessages.parse_expected_identifier_lp),
    ErrorData(LexParseMessages.parse_expected_dot_lparen),
    ErrorData(LexParseMessages.parse_expected_arrow_in_func_type),
    ErrorData(LexParseMessages.parse_unexpected_colon_in_range),
    ErrorData(LexParseMessages.parse_expected_lsquare_after),
    ErrorData(LexParseMessages.parse_expected_type_argument),
    ErrorData(LexParseMessages.parse_expected_parameter_rp),
    ErrorData(LexParseMessages.parse_expected_no_newline_after),
    ErrorData(LexParseMessages.parse_expected_if_let_andand),
    ErrorData(LexParseMessages.parse_duplicated_item),
    ErrorData(LexParseMessages.parse_nl_warning),
    ErrorData(LexParseMessages.parse_illegal_function_name),
    ErrorData(LexParseMessages.parse_expected_macro_decl_define_in_macro_package),
    ErrorData(LexParseMessages.parse_expected_public_before_macro_decl),
    ErrorData(LexParseMessages.parse_macro_unexpected_empty_parameter),
    ErrorData(LexParseMessages.parse_macro_expected_right_parameter_nums),
    ErrorData(LexParseMessages.parse_macro_illegal_param_type),
    ErrorData(LexParseMessages.parse_macro_illegal_ret_type),
    ErrorData(LexParseMessages.parse_macro_illegal_named_param),
    ErrorData(LexParseMessages.parse_macro_define_conflicted_with_builtin),
    ErrorData(LexParseMessages.parse_macro_call_illegal_with_builtin),
    ErrorData(LexParseMessages.parse_unexpected_declaration_in_scope),
    ErrorData(LexParseMessages.parse_const_expected_initializer),
    ErrorData(LexParseMessages.parse_unexpected_const_modifier_on_variable),
    ErrorData(LexParseMessages.parse_var_must_be_initialized),
    ErrorData(LexParseMessages.parse_expected_one_of_type_or_initializer),
    ErrorData(LexParseMessages.parse_expected_type_or_init_in_pattern),
    ErrorData(LexParseMessages.parse_named_parameter_after_unnamed),
    ErrorData(LexParseMessages.parse_member_parameter_after_regular),
    ErrorData(LexParseMessages.parse_decl_cannot_inherit_their_self),
    ErrorData(LexParseMessages.parse_intrinsic_function_must_be_toplevel),
    ErrorData(LexParseMessages.parse_intrinsic_function_cannot_have_body),
    ErrorData(LexParseMessages.parse_abstract_func_must_have_return_type),
    ErrorData(LexParseMessages.parse_duplicated_get_or_set),
    ErrorData(LexParseMessages.parse_unknown_enum_constructor),
    ErrorData(LexParseMessages.parse_getter_setter_cannot_be_generic),
    ErrorData(LexParseMessages.parse_unexpected_where),
    ErrorData(LexParseMessages.parse_setter_must_contain_one_parameter),
    ErrorData(LexParseMessages.parse_setter_can_only_accept_one_parameter),
    ErrorData(LexParseMessages.parse_duplicated_intrinsic_function),
    ErrorData(LexParseMessages.parse_missing_body),
    ErrorData(LexParseMessages.parse_invalid_super_declaration),
    ErrorData(LexParseMessages.parse_static_init_can_not_accept_any_parameter),
    ErrorData(LexParseMessages.parse_finalizer_can_not_accept_any_parameter),
    ErrorData(LexParseMessages.parse_invalid_quote_dollar_expr),
    ErrorData(LexParseMessages.parse_unexpected_lambda_expr_in_toplevel),
    ErrorData(LexParseMessages.parse_trailing_closure_only_follow_name),
    ErrorData(LexParseMessages.parse_invalid_left_hand_expr),
    ErrorData(LexParseMessages.parse_chained_none_associative),
    ErrorData(LexParseMessages.parse_duplicated_step_op),
    ErrorData(LexParseMessages.parse_invalid_step_op),
    ErrorData(LexParseMessages.parse_expected_expression),
    ErrorData(LexParseMessages.parse_invalid_incre_expr),
    ErrorData(LexParseMessages.parse_unrecognized_token_after_macro_node),
    ErrorData(LexParseMessages.parse_expected_operator_or_end),
    ErrorData(LexParseMessages.parse_cannot_have_assi_in_init),
    ErrorData(LexParseMessages.parse_case_body_cannot_be_empty),
    ErrorData(LexParseMessages.parse_redefined_resource_name),
    ErrorData(LexParseMessages.parse_newline_not_allowed_between_spawn_and_argument),
    ErrorData(LexParseMessages.parse_expected_no_arguments_in_spawn),
    ErrorData(LexParseMessages.parse_invalid_overloaded_operator),
    ErrorData(LexParseMessages.parse_empty_string_interpolation),
    ErrorData(LexParseMessages.parse_invalid_unicode_scalar),
    ErrorData(LexParseMessages.parse_wildcard_can_not_be_used_as_member_name),
    ErrorData(LexParseMessages.parse_unexpected_expected_found),
    ErrorData(LexParseMessages.parse_cannot_operator_a_tuple),
    ErrorData(LexParseMessages.parse_expected_parentheses),
    ErrorData(LexParseMessages.parse_this_type_not_allow),
    ErrorData(LexParseMessages.parse_unexpected_tuple_decl_type),
    ErrorData(LexParseMessages.parse_expected_type),
    ErrorData(LexParseMessages.parse_newline_not_allowed_between_quest_and_type),
    ErrorData(LexParseMessages.parse_redundant_arrow_after_func_type),
    ErrorData(LexParseMessages.parse_all_parameters_must_be_named),
    ErrorData(LexParseMessages.parse_only_tuple_and_func_type_allow_type_parameter_name),
    ErrorData(LexParseMessages.parse_illegal_declaration_pattern),
    ErrorData(LexParseMessages.parse_illegal_or_pattern),
    ErrorData(LexParseMessages.parse_tuple_pattern_expected_more_field),
    ErrorData(LexParseMessages.parse_type_pattern_in_let_cond),
    ErrorData(LexParseMessages.parse_expected_macro_decl_in_macro_package),
    ErrorData(LexParseMessages.parse_package_as_all),
    ErrorData(LexParseMessages.parse_package_name_length_overflow),
    ErrorData(LexParseMessages.parse_package_name_has_backtick),
    ErrorData(LexParseMessages.parse_illegal_macro_expand_input_args),
    ErrorData(LexParseMessages.parse_illegal_macro_expand_attr_args),
    ErrorData(LexParseMessages.parse_illegal_macro_expand_input_args_without_paren),
    ErrorData(LexParseMessages.parse_illegal_macro_expand_input_without_paren_in_paramlist),
    ErrorData(LexParseMessages.parse_ifavailable_arg_no_name),
    ErrorData(LexParseMessages.parse_ifavailable_not_lambda),
    ErrorData(LexParseMessages.parse_unexpected_anno_on),
    ErrorData(LexParseMessages.parse_unexpected_overflow_annotation),
    ErrorData(LexParseMessages.parse_unrecognized_expression_in_when),
    ErrorData(LexParseMessages.parse_unrecognized_attr_in_anno),
    ErrorData(LexParseMessages.parse_empty_attribute),
    ErrorData(LexParseMessages.parse_duplicated_attr_value),
    ErrorData(LexParseMessages.parse_unsafe_will_be_ignored),
    ErrorData(LexParseMessages.parse_duplicated_annotation),
    ErrorData(LexParseMessages.parse_conflict_annotation),
    ErrorData(LexParseMessages.parse_fail_expected_annotation),
    ErrorData(LexParseMessages.parse_common_function_must_have_return_type),
    ErrorData(LexParseMessages.parse_specific_function_must_have_return_type),
    ErrorData(LexParseMessages.parse_specific_function_parameter_cannot_have_default_value),
    ErrorData(LexParseMessages.parse_specific_member_must_have_implementation),
    ErrorData(LexParseMessages.parse_expected_type_with_cjmp_var),
    ErrorData(LexParseMessages.parse_cjmp_outdecl_miss_match),
    ErrorData(LexParseMessages.parse_cjmp_static_init),
    ErrorData(LexParseMessages.parse_unexpected_cjmp_decl),
    ErrorData(LexParseMessages.parse_cjmp_generic_decl),
    ErrorData(LexParseMessages.parse_cjmp_pattern_decl),
    ErrorData(LexParseMessages.parse_cjmp_in_common_ctor_required),
    ErrorData(LexParseMessages.parse_explicitly_abstract_only_for_cjmp_abstract_class),
    ErrorData(LexParseMessages.parse_illegal_modifier_in_scope),
    ErrorData(LexParseMessages.parse_conflict_modifier),
    ErrorData(LexParseMessages.parse_expected_no_modifier),
    ErrorData(LexParseMessages.parse_duplicate_modifier),
    ErrorData(LexParseMessages.parse_duplicate_type_parameter_name),
    ErrorData(LexParseMessages.parse_unexpected_type_in),
    ErrorData(LexParseMessages.parse_redundant_modifier),
    ErrorData(LexParseMessages.parse_variable_length_parameter_can_not_be_first),
    ErrorData(LexParseMessages.parse_variable_length_parameter_must_in_the_end),
    ErrorData(LexParseMessages.parse_variable_length_parameter_only_in_the_foreign_function),
    ErrorData(LexParseMessages.parse_foreign_func_should_not_be_generic),
    ErrorData(LexParseMessages.parse_foreign_func_must_declare_return_type),
    ErrorData(LexParseMessages.parse_foreign_function_with_body),
    ErrorData(LexParseMessages.parse_expected_static_for_const_member_var),
    ErrorData(LexParseMessages.parse_deprecated_wrong_argument),
    ErrorData(LexParseMessages.parse_deprecated_argument_duplication),
    ErrorData(LexParseMessages.parse_deprecated_arguments_must_be_lit_const_expr),
    ErrorData(LexParseMessages.parse_deprecated_empty_string_argument),
    ErrorData(LexParseMessages.parse_deprecated_unknown_argument),
    ErrorData(LexParseMessages.parse_deprecated_invalid_target),
    ErrorData(LexParseMessages.parse_annotation_max_one_argument),
    ErrorData(LexParseMessages.parse_annotation_one_argument),
    ErrorData(LexParseMessages.parse_annotation_no_arguments),
    ErrorData(LexParseMessages.parse_foreign_name_on_ffi_decl_member),
    ErrorData(LexParseMessages.parse_java_mirror_function_cannot_have_body),
    ErrorData(LexParseMessages.parse_java_mirror_function_must_have_return_type),
    ErrorData(LexParseMessages.parse_java_mirror_prop_is_forbidden),
    ErrorData(LexParseMessages.parse_java_mirror_decl_cannot_have_primary_ctor),
    ErrorData(LexParseMessages.parse_java_mirror_constructor_cannot_have_body),
    ErrorData(LexParseMessages.parse_java_mirror_cannot_have_private_member),
    ErrorData(LexParseMessages.parse_java_mirror_cannot_have_static_init),
    ErrorData(LexParseMessages.parse_java_mirror_cannot_have_finalizer),
    ErrorData(LexParseMessages.parse_java_mirror_cannot_have_const_member),
    ErrorData(LexParseMessages.parse_java_mirror_cannot_be_sealed),
    ErrorData(LexParseMessages.parse_java_mirror_cannot_be_common_specific),
    ErrorData(LexParseMessages.parse_java_impl_cannot_be_generic),
    ErrorData(LexParseMessages.parse_java_impl_cannot_be_abstract),
    ErrorData(LexParseMessages.parse_java_impl_cannot_be_sealed),
    ErrorData(LexParseMessages.parse_java_impl_cannot_be_common_specific),
    ErrorData(LexParseMessages.parse_java_impl_cannot_have_static_init),
    ErrorData(LexParseMessages.parse_java_impl_cannot_be_open),
    ErrorData(LexParseMessages.parse_java_impl_cannot_be_interface),
    ErrorData(LexParseMessages.parse_objc_mirror_cannot_have_primary_ctor),
    ErrorData(LexParseMessages.parse_objc_mirror_ctor_cannot_have_body),
    ErrorData(LexParseMessages.parse_objc_mirror_method_cannot_have_body),
    ErrorData(LexParseMessages.parse_objc_mirror_method_must_have_return_type),
    ErrorData(LexParseMessages.parse_objc_mirror_cannot_be_sealed),
    ErrorData(LexParseMessages.parse_objc_mirror_cannot_be_common_specific),
    ErrorData(LexParseMessages.parse_objc_mirror_cannot_have_private_member),
    ErrorData(LexParseMessages.parse_objc_mirror_cannot_have_static_init),
    ErrorData(LexParseMessages.parse_objc_mirror_cannot_have_finalizer),
    ErrorData(LexParseMessages.parse_objc_mirror_cannot_have_const_member),
    ErrorData(LexParseMessages.parse_objc_impl_cannot_be_common_specific),
    ErrorData(LexParseMessages.parse_objc_impl_cannot_be_generic),
    ErrorData(LexParseMessages.parse_objc_impl_cannot_be_abstract),
    ErrorData(LexParseMessages.parse_objc_impl_cannot_be_sealed),
    ErrorData(LexParseMessages.parse_objc_impl_cannot_have_static_init),
    ErrorData(LexParseMessages.parse_objc_impl_cannot_be_open),
    ErrorData(LexParseMessages.parse_objc_impl_cannot_be_interface),
    ErrorData(LexParseMessages.parse_objc_mirror_field_cannot_have_initializer),
    ErrorData(LexParseMessages.parse_objc_mirror_field_cannot_be_static),
    ErrorData(LexParseMessages.parse_objc_mirror_prop_cannot_have_getter),
    ErrorData(LexParseMessages.parse_objc_mirror_prop_cannot_have_setter),
    ErrorData(LexParseMessages.parse_objc_mirror_func_cannot_be_foreign),
    ErrorData(LexParseMessages.parse_objc_mirror_func_cannot_be_c),
    ErrorData(LexParseMessages.parse_objc_mirror_func_cannot_be_generic),
    ErrorData(LexParseMessages.parse_objc_mirror_func_cannot_have_body),
    ErrorData(LexParseMessages.parse_objc_mirror_func_must_have_explicit_type),
    ErrorData(LexParseMessages.parse_objc_mirror_func_cannot_be_const),
    ErrorData(LexParseMessages.parse_objc_mirror_func_must_be_top_level),
    ErrorData(LexParseMessages.parse_objc_init_method_must_be_static),
    ErrorData(LexParseMessages.parse_objc_init_method_must_be_in_mirror_class),
    ErrorData(LexParseMessages.parse_objc_optional_method_must_be_in_mirror_class),
    ErrorData(LexParseMessages.parse_objc_interop_not_supported),
    ErrorData(LexParseMessages.parse_diag_error),
    ErrorData(LexParseMessages.parse_diag_warning),
    ErrorData(LexParseMessages.parse_diag_end),
    ErrorData(LexParseMessages.parse_query_diag_begin),
    ErrorData(LexParseMessages.parse_query_expected_position_compare_operator),
    ErrorData(LexParseMessages.parse_query_expected_hash_id_compare_operator),
    ErrorData(LexParseMessages.parse_query_invalid_query_value),
    ErrorData(LexParseMessages.parse_query_expected_query_symbol),
    ErrorData(LexParseMessages.parse_query_expected_logic_symbol),
    ErrorData(LexParseMessages.parse_query_position_illegal_file_id),
    ErrorData(LexParseMessages.parse_query_position_illegal_line_num),
    ErrorData(LexParseMessages.parse_query_position_illegal_column_num),
    ErrorData(LexParseMessages.parse_query_position_comma_required),
    ErrorData(LexParseMessages.parse_query_hashid_illegal_file_hash),
    ErrorData(LexParseMessages.parse_query_hashid_illegal_fieldid),
    ErrorData(LexParseMessages.searcher_past_the_end_of_array),
    ErrorData(LexParseMessages.searcher_empty_number),
    ErrorData(LexParseMessages.searcher_invalid_number),
    ErrorData(LexParseMessages.searcher_invalid_scope_name),
    ErrorData(LexParseMessages.parse_query_diag_end),
    ErrorData(SemaMessages.sema_diag_begin),
    ErrorData(SemaMessages.sema_invalid_node_after_check),
    ErrorData(SemaMessages.sema_unable_to_infer_decl),
    ErrorData(SemaMessages.sema_mismatched_types),
    ErrorData(SemaMessages.sema_mismatched_types_multiple_assign),
    ErrorData(SemaMessages.sema_mismatched_types_because),
    ErrorData(SemaMessages.sema_ambiguous_use),
    ErrorData(SemaMessages.sema_undeclared_identifier),
    ErrorData(SemaMessages.sema_undefined_variable),
    ErrorData(SemaMessages.sema_redefinition),
    ErrorData(SemaMessages.sema_conflict_with_sub_package),
    ErrorData(SemaMessages.sema_core_object_not_found_when_no_prelude),
    ErrorData(SemaMessages.sema_accessibility_with_main_hint),
    ErrorData(SemaMessages.sema_accessibility),
    ErrorData(SemaMessages.sema_param_miss_match),
    ErrorData(SemaMessages.sema_unable_to_infer_return_type),
    ErrorData(SemaMessages.sema_unable_to_infer_generic_func),
    ErrorData(SemaMessages.sema_invalid_called_object),
    ErrorData(SemaMessages.sema_invalid_return),
    ErrorData(SemaMessages.sema_invalid_return_in_static_init),
    ErrorData(SemaMessages.sema_wrong_number_of_arguments),
    ErrorData(SemaMessages.sema_unordered_arguments),
    ErrorData(SemaMessages.sema_param_named_mismatched),
    ErrorData(SemaMessages.sema_need_named_argument),
    ErrorData(SemaMessages.sema_invalid_subscript_assign_parameter),
    ErrorData(SemaMessages.sema_invalid_subscript_assign_parameter_num),
    ErrorData(SemaMessages.sema_invalid_subscript_assign_return),
    ErrorData(SemaMessages.sema_overload_conflicts),
    ErrorData(SemaMessages.sema_static_function_overload_conflicts),
    ErrorData(SemaMessages.sema_use_mutable_func_alone),
    ErrorData(SemaMessages.sema_func_can_only_be_called),
    ErrorData(SemaMessages.sema_ambiguous_match_primitive_extend),
    ErrorData(SemaMessages.sema_immutable_access_mutable_func),
    ErrorData(SemaMessages.sema_recursive_constructor_call),
    ErrorData(SemaMessages.sema_cannot_have_default_param),
    ErrorData(SemaMessages.sema_trailing_lambda_cannot_used_for_non_function),
    ErrorData(SemaMessages.sema_unable_to_infer_expr),
    ErrorData(SemaMessages.sema_exceed_num_value_range),
    ErrorData(SemaMessages.sema_exceed_float_literal_range),
    ErrorData(SemaMessages.sema_float_literal_too_large),
    ErrorData(SemaMessages.sema_float_literal_too_small),
    ErrorData(SemaMessages.sema_invalid_unary_expr),
    ErrorData(SemaMessages.sema_invalid_unary_expr_with_target),
    ErrorData(SemaMessages.sema_invalid_binary_expr),
    ErrorData(SemaMessages.sema_invalid_subscript_expr),
    ErrorData(SemaMessages.sema_cannot_assign_to_subscript),
    ErrorData(SemaMessages.sema_not_member_of),
    ErrorData(SemaMessages.sema_member_not_imported),
    ErrorData(SemaMessages.sema_cannot_assign_to_immutable),
    ErrorData(SemaMessages.sema_unqualified_left_value_assigned),
    ErrorData(SemaMessages.sema_not_found_from_generic_upper_bounds),
    ErrorData(SemaMessages.sema_different_or_pattern),
    ErrorData(SemaMessages.sema_var_in_or_pattern),
    ErrorData(SemaMessages.sema_var_in_or_condition),
    ErrorData(SemaMessages.sema_nonexhuastive_patterns),
    ErrorData(SemaMessages.sema_unreachable_pattern),
    ErrorData(SemaMessages.sema_lambdaExpr_must_have_type_annotation),
    ErrorData(SemaMessages.sema_use_func_capture_var_alone),
    ErrorData(SemaMessages.sema_enum_constructor_with_param_must_have_args),
    ErrorData(SemaMessages.sema_optional_chain_non_optional),
    ErrorData(SemaMessages.sema_capture_before_initialization),
    ErrorData(SemaMessages.sema_interpolation_in_const_pattern),
    ErrorData(SemaMessages.sema_cannot_ref_to_pkg_name),
    ErrorData(SemaMessages.sema_use_expr_without_import),
    ErrorData(SemaMessages.sema_generic_func_without_type_arg),
    ErrorData(SemaMessages.sema_generic_type_inconsistent),
    ErrorData(SemaMessages.sema_generic_argument_no_match),
    ErrorData(SemaMessages.sema_generic_constraint_not_looser),
    ErrorData(SemaMessages.sema_generic_instantiation_causes_ambiguous_functions),
    ErrorData(SemaMessages.sema_multiple_class_upperbounds),
    ErrorData(SemaMessages.sema_generic_param_exist_in_class_irrelevant_upperbound_recursively),
    ErrorData(SemaMessages.sema_generic_param_directly_recursive),
    ErrorData(SemaMessages.sema_upper_bound_must_be_class_or_interface),
    ErrorData(SemaMessages.sema_inherit_member_kind_inconsistent),
    ErrorData(SemaMessages.sema_inherit_super_member_kind_inconsistent),
    ErrorData(SemaMessages.sema_inherit_member_type_inconsistent),
    ErrorData(SemaMessages.sema_inherit_abstract_class_static_unimplement_func),
    ErrorData(SemaMessages.sema_cannot_override),
    ErrorData(SemaMessages.sema_invalid_member_visibility_in_class),
    ErrorData(SemaMessages.sema_weak_visibility),
    ErrorData(SemaMessages.sema_cannot_inherit_sealed),
    ErrorData(SemaMessages.sema_inherit_thread_context_invalid),
    ErrorData(SemaMessages.sema_inherit_thread_context_not_open),
    ErrorData(SemaMessages.sema_inherit_not_return_this),
    ErrorData(SemaMessages.sema_return_type_incompatible),
    ErrorData(SemaMessages.sema_spawn_arg_invalid),
    ErrorData(SemaMessages.sema_spawn_arg_no_effect),
    ErrorData(SemaMessages.sema_spawn_capture_var),
    ErrorData(SemaMessages.sema_interface_call_with_unimplemented_call),
    ErrorData(SemaMessages.sema_type_uninitialized_static_field),
    ErrorData(SemaMessages.sema_instance_func_cannot_be_used_in_finalizer),
    ErrorData(SemaMessages.sema_no_non_param_constructor_in_super_class),
    ErrorData(SemaMessages.sema_non_abstract_class_cannot_be_sealed),
    ErrorData(SemaMessages.sema_static_variable_use_generic_parameter),
    ErrorData(SemaMessages.sema_cstruct_cannot_impl_interfaces),
    ErrorData(SemaMessages.sema_class_need_abstract_modifier_or_func_need_impl),
    ErrorData(SemaMessages.sema_need_member_implementation),
    ErrorData(SemaMessages.sema_export_same_private_decl),
    ErrorData(SemaMessages.sema_extend_function_cannot_overridden),
    ErrorData(SemaMessages.sema_extend_member_cannot_shadow),
    ErrorData(SemaMessages.sema_illegal_extended_type),
    ErrorData(SemaMessages.sema_extend_generic_must_be_used),
    ErrorData(SemaMessages.sema_extend_duplicate_interface),
    ErrorData(SemaMessages.sema_extend_not_interface),
    ErrorData(SemaMessages.sema_extend_illegal_member),
    ErrorData(SemaMessages.sema_extend_use_super),
    ErrorData(SemaMessages.sema_type_cannot_extend_imported_interface),
    ErrorData(SemaMessages.sema_c_type_cannot_extend_interface),
    ErrorData(SemaMessages.sema_immutable_type_extend_assignment_index_operator),
    ErrorData(SemaMessages.sema_immutable_type_illegal_property),
    ErrorData(SemaMessages.sema_interface_is_not_extendable),
    ErrorData(SemaMessages.sema_invalid_mut_modifier_extend_of_struct),
    ErrorData(SemaMessages.sema_extend_check_sequence_cannot_decide),
    ErrorData(SemaMessages.sema_export_extend_depend_non_export_extend),
    ErrorData(SemaMessages.sema_property_must_have_accessors),
    ErrorData(SemaMessages.sema_immutable_property_with_setter),
    ErrorData(SemaMessages.sema_property_have_same_declaration_in_inherit_mut),
    ErrorData(SemaMessages.sema_property_have_same_declaration_in_inherit_immut),
    ErrorData(SemaMessages.sema_property_must_implement_both),
    ErrorData(SemaMessages.sema_expect_const),
    ErrorData(SemaMessages.sema_cannot_define_var_in_const_funciton),
    ErrorData(SemaMessages.sema_no_const_init),
    ErrorData(SemaMessages.sema_class_const_init_with_var),
    ErrorData(SemaMessages.sema_annotation_no_const_init),
    ErrorData(SemaMessages.sema_annotation_arg_target),
    ErrorData(SemaMessages.sema_annotation_arg_target_array_lit),
    ErrorData(SemaMessages.sema_annotation_non_public),
    ErrorData(SemaMessages.sema_annotation_custom_place),
    ErrorData(SemaMessages.sema_inout_modify_cstring_or_zerosized),
    ErrorData(SemaMessages.sema_inout_modify_non_ctype),
    ErrorData(SemaMessages.sema_inout_must_be_var_variable),
    ErrorData(SemaMessages.sema_inout_modify_heap_variable),
    ErrorData(SemaMessages.sema_inout_can_only_used_in_cfunc_calling),
    ErrorData(SemaMessages.sema_inout_mismatch),
    ErrorData(SemaMessages.sema_annotation_error_arg_num),
    ErrorData(SemaMessages.sema_annotation_error_arg_range),
    ErrorData(SemaMessages.sema_annotation_error_object),
    ErrorData(SemaMessages.sema_java_incorrect_use_between_types),
    ErrorData(SemaMessages.sema_java_non_jtype),
    ErrorData(SemaMessages.sema_java_invalid_unit),
    ErrorData(SemaMessages.sema_java_app_inherit_ext),
    ErrorData(SemaMessages.sema_java_unsupported_decl),
    ErrorData(SemaMessages.sema_missing_java_interop_annotation),
    ErrorData(SemaMessages.sema_generic_static_access),
    ErrorData(SemaMessages.sema_primitive_type_as_generics_arg),
    ErrorData(SemaMessages.sema_meet_constraint_indirectly),
    ErrorData(SemaMessages.sema_static_member_in_interface_must_has_body),
    ErrorData(SemaMessages.sema_extend_a_java_type),
    ErrorData(SemaMessages.sema_generic_upper_bounds_must_be_java_in_java),
    ErrorData(SemaMessages.sema_define_java_annotation),
    ErrorData(SemaMessages.sema_invalid_use_of_java_annotation),
    ErrorData(SemaMessages.sema_invalid_use_of_annotation_jffi),
    ErrorData(SemaMessages.sema_annotation_not_applicable_jffi),
    ErrorData(SemaMessages.sema_cannot_use_annotation_jffi),
    ErrorData(SemaMessages.sema_shadow_cannot_in_type_args),
    ErrorData(SemaMessages.sema_unsupported_type_argument_in_java_interop),
    ErrorData(SemaMessages.sema_varray_size_match),
    ErrorData(SemaMessages.sema_varray_args_number_mismatch),
    ErrorData(SemaMessages.sema_varray_subscript_num),
    ErrorData(SemaMessages.sema_varray_in_cfunc),
    ErrorData(SemaMessages.sema_varray_arg_type_with_reftype),
    ErrorData(SemaMessages.sema_only_cfunc_can_use_annotation),
    ErrorData(SemaMessages.sema_annotation_calling_conv_not_support),
    ErrorData(SemaMessages.sema_annotation_invalid_args_type),
    ErrorData(SemaMessages.sema_illegal_scope_use_of_annotation),
    ErrorData(SemaMessages.sema_invalid_cfunc_return_type),
    ErrorData(SemaMessages.sema_mock_disabled),
    ErrorData(SemaMessages.sema_mock_not_in_test_mode),
    ErrorData(SemaMessages.sema_mock_unsupported_type),
    ErrorData(SemaMessages.sema_mock_wrong_static_decl),
    ErrorData(SemaMessages.sema_mock_doesnt_support_mocking),
    ErrorData(SemaMessages.sema_mock_frozen_unsupported),
    ErrorData(SemaMessages.sema_mock_frozen_required),
    ErrorData(SemaMessages.sema_command_handle_type_error),
    ErrorData(SemaMessages.sema_resumption_handle_type_error),
    ErrorData(SemaMessages.sema_resumption_incorrect_return_type),
    ErrorData(SemaMessages.sema_command_resumption_mismatch),
    ErrorData(SemaMessages.sema_implicit_resume_outside_handler),
    ErrorData(SemaMessages.sema_resume_no_with),
    ErrorData(SemaMessages.sema_resume_wrong_resumption_type),
    ErrorData(SemaMessages.sema_mismatching_handle_block),
    ErrorData(SemaMessages.sema_return_in_try_handle_block),
    ErrorData(SemaMessages.sema_try_handle_capture_var),
    ErrorData(SemaMessages.sema_command_incompatible_type),
    ErrorData(SemaMessages.sema_resume_throwing_mismatch_type),
    ErrorData(SemaMessages.sema_useless_command_type),
    ErrorData(SemaMessages.sema_deprecated_error),
    ErrorData(SemaMessages.sema_deprecated_warning),
    ErrorData(SemaMessages.sema_deprecation_weakening),
    ErrorData(SemaMessages.sema_deprecation_override_error),
    ErrorData(SemaMessages.sema_deprecation_override_warning),
    ErrorData(SemaMessages.sema_deprecation_redef_error),
    ErrorData(SemaMessages.sema_deprecation_redef_warning),
    ErrorData(SemaMessages.sema_common_open_class_no_init),
    ErrorData(SemaMessages.sema_multiple_common_implementations),
    ErrorData(SemaMessages.sema_common_direct_extension_has_duplicate_private_members),
    ErrorData(SemaMessages.sema_common_direct_extension_has_common_private_members),
    ErrorData(SemaMessages.sema_not_matched),
    ErrorData(SemaMessages.sema_specific_var_not_match_let),
    ErrorData(SemaMessages.sema_specific_init_common_primary_constructor),
    ErrorData(SemaMessages.specific_has_different_kind),
    ErrorData(SemaMessages.sema_specific_primary_unmatched_var_decl),
    ErrorData(SemaMessages.common_non_exaustive_platfrom_exaustive_mismatch),
    ErrorData(SemaMessages.sema_specific_has_different_type),
    ErrorData(SemaMessages.sema_specific_member_must_have_implementation),
    ErrorData(SemaMessages.sema_specific_has_different_modifier),
    ErrorData(SemaMessages.sema_specific_has_different_annotation),
    ErrorData(SemaMessages.sema_specific_has_deprecated_annotation),
    ErrorData(SemaMessages.sema_cjmp_parameter_default_value_both_sides),
    ErrorData(SemaMessages.sema_specific_has_different_parameter),
    ErrorData(SemaMessages.sema_specific_has_different_super_type),
    ErrorData(SemaMessages.sema_specific_has_duplicate_extensions),
    ErrorData(SemaMessages.sema_common_package_has_main),
    ErrorData(SemaMessages.sema_common_static_let_cant_be_initialized_in_static_init),
    ErrorData(SemaMessages.sema_common_assign_to_common_immutable_in_ctor),
    ErrorData(SemaMessages.sema_cjmp_abstract_class_member_has_no_explicit_modifier),
    ErrorData(SemaMessages.sema_explicitly_abstract_can_not_have_body),
    ErrorData(SemaMessages.sema_explicitly_abstract_only_for_cjmp_abstract_class),
    ErrorData(SemaMessages.sema_open_abstract_specific_can_not_replace_open_common),
    ErrorData(SemaMessages.sema_cjmp_non_specific_abstract_member_in_specific_class),
    ErrorData(SemaMessages.sema_common_generic_frozen_not_supported),
    ErrorData(SemaMessages.sema_common_generic_rename_not_supported),
    ErrorData(SemaMessages.sema_common_specific_annotation_not_allowed),
    ErrorData(SemaMessages.sema_java_mirror_ctor_arg_must_be_java_mirror),
    ErrorData(SemaMessages.sema_java_mirror_method_arg_must_be_java_mirror),
    ErrorData(SemaMessages.sema_java_mirror_method_ret_unsupported),
    ErrorData(SemaMessages.sema_java_mirror_prop_must_be_java_mirror),
    ErrorData(SemaMessages.sema_java_mirror_subtype_must_be_annotated),
    ErrorData(SemaMessages.sema_java_mirror_cannot_inherit_pure_cangjie_type),
    ErrorData(SemaMessages.sema_java_impl_cannot_inherit_pure_cangjie_type),
    ErrorData(SemaMessages.sema_java_mirror_subtype_anno_must_inherit_mirror),
    ErrorData(SemaMessages.sema_java_mirror_cannot_be_extended_with_interface),
    ErrorData(SemaMessages.sema_java_impl_cannot_be_extended_with_interface),
    ErrorData(SemaMessages.sema_java_impl_redefinition),
    ErrorData(SemaMessages.sema_java_mirror_interoplib_must_be_imported),
    ErrorData(SemaMessages.sema_java_interop_not_supported),
    ErrorData(SemaMessages.sema_extend_ref_target_cannot_be_java_impl),
    ErrorData(SemaMessages.sema_generic_parameter_of_java_type),
    ErrorData(SemaMessages.sema_java_interoplib_version_too_old),
    ErrorData(SemaMessages.sema_java_interoplib_version_mismatch),
    ErrorData(SemaMessages.sema_java_has_default_annotation_args),
    ErrorData(SemaMessages.sema_java_has_default_annotation_is_in_wrong_place),
    ErrorData(SemaMessages.sema_java_has_default_conflict_with_static),
    ErrorData(SemaMessages.sema_objc_interop_ctor_param_must_be_objc_compatible),
    ErrorData(SemaMessages.sema_objc_interop_method_param_must_be_objc_compatible),
    ErrorData(SemaMessages.sema_objc_interop_method_ret_must_be_objc_compatible),
    ErrorData(SemaMessages.sema_objc_interop_prop_must_be_objc_compatible),
    ErrorData(SemaMessages.sema_objc_interop_field_must_be_objc_compatible),
    ErrorData(SemaMessages.sema_objc_mirror_decl_cannot_inherit),
    ErrorData(SemaMessages.sema_objc_mirror_subtype_cannot_multiple_inherit),
    ErrorData(SemaMessages.sema_objc_mirror_subtype_must_be_annotated),
    ErrorData(SemaMessages.sema_objc_mirror_subtype_must_inherit_mirror),
    ErrorData(SemaMessages.sema_objc_mirror_must_inherit_mirror),
    ErrorData(SemaMessages.sema_objc_mirror_interoplib_must_be_imported),
    ErrorData(SemaMessages.sema_objc_interop_not_supported),
    ErrorData(SemaMessages.sema_objc_pointer_argument_must_be_objc_compatible),
    ErrorData(SemaMessages.sema_objc_interop_toplevel_param_must_be_objc_compatible),
    ErrorData(SemaMessages.sema_objc_interop_toplevel_ret_must_be_objc_compatible),
    ErrorData(SemaMessages.sema_objc_method_must_have_foreign_name),
    ErrorData(SemaMessages.sema_objc_ctor_must_have_foreign_name),
    ErrorData(SemaMessages.sema_objc_func_argument_must_be_objc_compatible),
    ErrorData(SemaMessages.sema_objc_func_call_property_can_only_be_called),
    ErrorData(SemaMessages.sema_objc_impl_must_have_objc_mirror_super_class),
    ErrorData(SemaMessages.sema_objc_setter_name_on_immutable_prop),
    ErrorData(SemaMessages.sema_foreign_name_appeared_in_child),
    ErrorData(SemaMessages.sema_foreign_name_conflicting_annotation),
    ErrorData(SemaMessages.sema_foreign_name_conflicting_derived_annotation),
    ErrorData(SemaMessages.sema_ifavailable_arg_no_name),
    ErrorData(SemaMessages.sema_ifavailable_arg_not_literal),
    ErrorData(SemaMessages.sema_ifavailable_unknow_arg_name),
    ErrorData(SemaMessages.sema_apilevel_multi_anno),
    ErrorData(SemaMessages.sema_apilevel_missing_arg),
    ErrorData(SemaMessages.sema_apilevel_invalid_version_format),
    ErrorData(SemaMessages.sema_only_literal_support),
    ErrorData(SemaMessages.sema_apilevel_ref_higher),
    ErrorData(SemaMessages.sema_apilevel_syscap_warning),
    ErrorData(SemaMessages.sema_apilevel_syscap_error),
    ErrorData(SemaMessages.sema_apilevel_multi_diff_syscap),
    ErrorData(SemaMessages.sema_apilevel_integer_form_unsupported),
    ErrorData(SemaMessages.sema_ifavailable_level_limit),
    ErrorData(SemaMessages.sema_hide_multi_annotation),
    ErrorData(SemaMessages.sema_hide_at_func_param),
    ErrorData(SemaMessages.sema_hide_missing_hide),
    ErrorData(SemaMessages.sema_hide_compile_time_invisible),
    ErrorData(SemaMessages.sema_hide_diff_param),
    ErrorData(SemaMessages.sema_hide_must_at_end),
    ErrorData(SemaMessages.sema_unused_import),
    ErrorData(SemaMessages.sema_empty_arrayLit_type_undefined),
    ErrorData(SemaMessages.sema_array_size_type_error),
    ErrorData(SemaMessages.sema_array_expression_param_type_error),
    ErrorData(SemaMessages.sema_array_expression_type_error),
    ErrorData(SemaMessages.sema_array_single_element_type_error),
    ErrorData(SemaMessages.sema_array_element_type_error),
    ErrorData(SemaMessages.sema_array_too_much_argument),
    ErrorData(SemaMessages.sema_array_first_arg_cannot_be_named),
    ErrorData(SemaMessages.sema_array_second_arg_cannot_be_named),
    ErrorData(SemaMessages.sema_array_second_wrong_named_arg),
    ErrorData(SemaMessages.sema_diag_report_error_message),
    ErrorData(SemaMessages.sema_incompatible_expo_target_type),
    ErrorData(SemaMessages.sema_ambiguous_expo_right_operand_type),
    ErrorData(SemaMessages.sema_not_a_type),
    ErrorData(SemaMessages.sema_incompatible_func_body_and_return_type),
    ErrorData(SemaMessages.sema_type_must_toplevel),
    ErrorData(SemaMessages.sema_undeclared_type_name),
    ErrorData(SemaMessages.sema_expand_macro_redefinition),
    ErrorData(SemaMessages.sema_used_before_initialization),
    ErrorData(SemaMessages.sema_global_var_used_before_initialization),
    ErrorData(SemaMessages.sema_duplicated_item_in_enum),
    ErrorData(SemaMessages.sema_invalid_constructor_in_enum),
    ErrorData(SemaMessages.sema_multiple_constructor_in_enum),
    ErrorData(SemaMessages.sema_enum_constructor_type_not_match),
    ErrorData(SemaMessages.sema_invalid_enum_member_access),
    ErrorData(SemaMessages.sema_invalid_type_param_of_enum_member_access),
    ErrorData(SemaMessages.sema_invalid_loop_control),
    ErrorData(SemaMessages.sema_cannot_currying),
    ErrorData(SemaMessages.sema_value_type_recursive),
    ErrorData(SemaMessages.sema_inheritance_cycle),
    ErrorData(SemaMessages.sema_typealias_cycle),
    ErrorData(SemaMessages.sema_typealias_external_refer_internal),
    ErrorData(SemaMessages.sema_invalid_coalescing),
    ErrorData(SemaMessages.sema_shift_count_overflow),
    ErrorData(SemaMessages.sema_negative_shift_count),
    ErrorData(SemaMessages.sema_func_capture_var_cannot_assign),
    ErrorData(SemaMessages.sema_func_capture_var_cannot_return),
    ErrorData(SemaMessages.sema_func_capture_var_cannot_param),
    ErrorData(SemaMessages.sema_func_capture_var_cannot_expr),
    ErrorData(SemaMessages.sema_fail_flow_expr_operand_has_named_param),
    ErrorData(SemaMessages.sema_operator_overload_invalid_num_parameter),
    ErrorData(SemaMessages.sema_operator_overload_built_in_unary_operator),
    ErrorData(SemaMessages.sema_operator_overload_built_in_binary_operator),
    ErrorData(SemaMessages.sema_inconsistency_elemType),
    ErrorData(SemaMessages.sema_tuple_pattern_not_match),
    ErrorData(SemaMessages.sema_pointer_too_much_argument),
    ErrorData(SemaMessages.sema_cfunc_too_many_arguments),
    ErrorData(SemaMessages.sema_pointer_single_element_type_error),
    ErrorData(SemaMessages.sema_pointer_unknow_generic_type),
    ErrorData(SemaMessages.sema_builtin_invalid_index),
    ErrorData(SemaMessages.sema_builtin_index_in_bound),
    ErrorData(SemaMessages.sema_tuple_element_cmp_not_bool),
    ErrorData(SemaMessages.sema_tuple_cmp_not_supported),
    ErrorData(SemaMessages.sema_step_non_zero_range),
    ErrorData(SemaMessages.sema_inconsistency_range_elemType),
    ErrorData(SemaMessages.sema_range_step_not_int64),
    ErrorData(SemaMessages.sema_no_match_function_declaration_for_call),
    ErrorData(SemaMessages.sema_no_match_function_declaration_for_ref),
    ErrorData(SemaMessages.sema_no_match_constructor),
    ErrorData(SemaMessages.sema_ambiguous_arg_type),
    ErrorData(SemaMessages.sema_ambiguous_match),
    ErrorData(SemaMessages.sema_ambiguous_constructor_match),
    ErrorData(SemaMessages.sema_ambiguous_func_ref),
    ErrorData(SemaMessages.sema_mismatched_type_for_pattern_in_vardecl),
    ErrorData(SemaMessages.sema_parameters_and_arguments_mismatch),
    ErrorData(SemaMessages.sema_cstruct_cannot_autobox),
    ErrorData(SemaMessages.sema_unit_cannot_as_cfunc_arg),
    ErrorData(SemaMessages.sema_no_match_operator_function_call),
    ErrorData(SemaMessages.sema_pattern_can_not_be_assigned),
    ErrorData(SemaMessages.sema_unknown_named_argument),
    ErrorData(SemaMessages.sema_multiple_named_argument),
    ErrorData(SemaMessages.sema_invalid_named_arguments),
    ErrorData(SemaMessages.sema_unsupport_named_argument),
    ErrorData(SemaMessages.sema_pattern_not_match),
    ErrorData(SemaMessages.sema_type_incompatible),
    ErrorData(SemaMessages.sema_subscript_set_not_supported),
    ErrorData(SemaMessages.sema_subscript_get_set_not_supported),
    ErrorData(SemaMessages.sema_tuple_pattern_with_correct_size_expected),
    ErrorData(SemaMessages.sema_enum_pattern_param_size_error),
    ErrorData(SemaMessages.sema_match_case_must_have_default),
    ErrorData(SemaMessages.sema_match_case_has_no_type),
    ErrorData(SemaMessages.sema_package_internal_decl_obtain_illegal),
    ErrorData(SemaMessages.sema_package_name_conflict),
    ErrorData(SemaMessages.sema_invalid_access_control),
    ErrorData(SemaMessages.sema_invalid_access_function),
    ErrorData(SemaMessages.sema_func_no_override_or_redefine_modifier),
    ErrorData(SemaMessages.sema_unexpected_param_for_entry),
    ErrorData(SemaMessages.sema_unexpected_return_type_for_entry),
    ErrorData(SemaMessages.sema_redefinition_entry),
    ErrorData(SemaMessages.sema_missing_entry),
    ErrorData(SemaMessages.sema_numeric_convert_must_be_numeric),
    ErrorData(SemaMessages.sema_cfunc_ctor_must_be_cpointer),
    ErrorData(SemaMessages.sema_ref_not_be_type),
    ErrorData(SemaMessages.sema_expr_in_forin_must_has_iterator),
    ErrorData(SemaMessages.sema_forin_pattern_must_be_irrefutable),
    ErrorData(SemaMessages.sema_wrong_forin_guard),
    ErrorData(SemaMessages.sema_generics_type_variable_not_defined),
    ErrorData(SemaMessages.sema_generic_type_argument_not_match_constraint),
    ErrorData(SemaMessages.sema_generic_type_without_type_argument),
    ErrorData(SemaMessages.sema_non_generic_function_with_type_argument),
    ErrorData(SemaMessages.sema_throw_expr_with_wrong_type),
    ErrorData(SemaMessages.sema_except_catch_type_error),
    ErrorData(SemaMessages.sema_no_core_object),
    ErrorData(SemaMessages.sema_generic_infinite_instantiation),
    ErrorData(SemaMessages.sema_forbid_generic_constructor),
    ErrorData(SemaMessages.sema_forbid_generic_finalizer),
    ErrorData(SemaMessages.sema_flow_expressions_use_this_or_super),
    ErrorData(SemaMessages.sema_cannot_convert_literal),
    ErrorData(SemaMessages.sema_cannot_have_parameter),
    ErrorData(SemaMessages.sema_unexpected_wrapper),
    ErrorData(SemaMessages.sema_native_var_error),
    ErrorData(SemaMessages.sema_illegal_use_of_annotation),
    ErrorData(SemaMessages.sema_cffi_cannot_have_type_param),
    ErrorData(SemaMessages.sema_unsafe_function_invoke_failed),
    ErrorData(SemaMessages.sema_func_capture_var_not_ctype),
    ErrorData(SemaMessages.sema_cfunc_cannot_capture_var),
    ErrorData(SemaMessages.sema_cfunc_cannot_capture_this),
    ErrorData(SemaMessages.sema_illegal_cpointer_generic_type),
    ErrorData(SemaMessages.sema_invalid_cfunc_arg_type),
    ErrorData(SemaMessages.sema_cfunc_type),
    ErrorData(SemaMessages.sema_invalid_tuple_field_ctype),
    ErrorData(SemaMessages.sema_enum_pattern_func_cty_error),
    ErrorData(SemaMessages.sema_enum_pattern_func_param_cty_error),
    ErrorData(SemaMessages.sema_illegal_member_of_cstruct),
    ErrorData(SemaMessages.sema_cfunc_cannot_have_unit_args),
    ErrorData(SemaMessages.sema_cstruct_cannot_have_unit_fields),
    ErrorData(SemaMessages.sema_cfunc_cannot_have_named_args),
    ErrorData(SemaMessages.sema_cfunc_var_cannot_have_var_param),
    ErrorData(SemaMessages.sema_inheritance_non_ref_type),
    ErrorData(SemaMessages.sema_class_uninitialized_field),
    ErrorData(SemaMessages.sema_this_or_super_not_allowed_to_initialize_non_static_member),
    ErrorData(SemaMessages.sema_this_or_super_not_allowed_to_initialize_static_member),
    ErrorData(SemaMessages.sema_illegal_usage_of_super_member),
    ErrorData(SemaMessages.sema_illegal_usage_of_member),
    ErrorData(SemaMessages.sema_invalid_assignment_to_this_expr),
    ErrorData(SemaMessages.sema_invalid_override_member_in_class),
    ErrorData(SemaMessages.sema_invalid_override_or_redefine_member_in_interface),
    ErrorData(SemaMessages.sema_illegal_this_in_interface),
    ErrorData(SemaMessages.sema_use_super_in_interface),
    ErrorData(SemaMessages.sema_super_use_error_inside_non_class),
    ErrorData(SemaMessages.sema_assignment_of_member_variable_cannot_use_this_or_super),
    ErrorData(SemaMessages.sema_illegal_super_alone),
    ErrorData(SemaMessages.sema_abstract_class_can_not_be_instantiated),
    ErrorData(SemaMessages.sema_interface_can_not_be_instantiated),
    ErrorData(SemaMessages.sema_non_inheritable_super_class),
    ErrorData(SemaMessages.sema_superclass_must_be_placed_at_first),
    ErrorData(SemaMessages.sema_illegal_multi_inheritance),
    ErrorData(SemaMessages.sema_invalid_this_call_outside_ctor),
    ErrorData(SemaMessages.sema_invalid_string_implementation),
    ErrorData(SemaMessages.sema_invalid_tokens_implementation),
    ErrorData(SemaMessages.sema_multiple_primary_constructors),
    ErrorData(SemaMessages.sema_interface_is_not_inheritable),
    ErrorData(SemaMessages.sema_interface_is_not_implementable),
    ErrorData(SemaMessages.sema_inherit_duplicate_interface),
    ErrorData(SemaMessages.sema_illegal_place_of_calling_this_or_super),
    ErrorData(SemaMessages.sema_illegal_place_of_calling_this_primary_constructor),
    ErrorData(SemaMessages.sema_this_super_use_error_outside_class),
    ErrorData(SemaMessages.sema_missing_func_body),
    ErrorData(SemaMessages.sema_interface_member_must_be_implemented),
    ErrorData(SemaMessages.sema_interface_member_must_be_implemented_in_struct),
    ErrorData(SemaMessages.sema_member_variable_can_not_shadow),
    ErrorData(SemaMessages.sema_missing_overridden_func),
    ErrorData(SemaMessages.sema_missing_redefined_func),
    ErrorData(SemaMessages.sema_static_and_non_static_member_cannot_have_same_name),
    ErrorData(SemaMessages.sema_generic_member_type_argument_different),
    ErrorData(SemaMessages.sema_illegal_access_non_static_member),
    ErrorData(SemaMessages.sema_cannot_modify_var),
    ErrorData(SemaMessages.sema_illegal_capture_this),
    ErrorData(SemaMessages.sema_object_cannot_access_static_member),
    ErrorData(SemaMessages.sema_abstract_method_cannot_be_accessed_directly),
    ErrorData(SemaMessages.sema_return_type_invariance),
    ErrorData(SemaMessages.sema_static_members_cannot_call_members),
    ErrorData(SemaMessages.sema_class_inherit_non_class_nor_interface),
    ErrorData(SemaMessages.sema_type_implement_non_interface),
    ErrorData(SemaMessages.sema_interface_inherit_non_interface),
    ErrorData(SemaMessages.sema_generic_in_operator_overload),
    ErrorData(SemaMessages.sema_illegal_this_outside_struct_constructor),
    ErrorData(SemaMessages.sema_static_function_cannot_access_non_static_member),
    ErrorData(SemaMessages.sema_static_variable_cannot_access_non_static_member),
    ErrorData(SemaMessages.sema_static_lambdaExpr_cannot_access_non_static),
    ErrorData(SemaMessages.sema_redef_modify_static_func),
    ErrorData(SemaMessages.sema_illegal_member_used_in_open_constructor),
    ErrorData(SemaMessages.sema_finalizer_forbidden_in_class),
    ErrorData(SemaMessages.sema_generic_no_member_match_in_upper_bounds),
    ErrorData(SemaMessages.sema_generic_ambiguous_method_match_in_upper_bounds),
    ErrorData(SemaMessages.sema_generic_no_method_match_in_upper_bounds),
    ErrorData(SemaMessages.sema_cannot_instantiated_by_incomplete_type),
    ErrorData(SemaMessages.sema_invalid_field_expose_access),
    ErrorData(SemaMessages.sema_capture_this_or_instance_field_in_func),
    ErrorData(SemaMessages.sema_use_this_as_an_expression_in_func),
    ErrorData(SemaMessages.sema_incompatible_mut_modifier_between_struct_and_interface),
    ErrorData(SemaMessages.sema_immutable_function_cannot_access_mutable_function),
    ErrorData(SemaMessages.sema_invalid_position_of_this_type),
    ErrorData(SemaMessages.sema_property_override_implement_type_diff),
    ErrorData(SemaMessages.typealias_unused_type_parameters),
    ErrorData(SemaMessages.sema_capture_has_shadow_variable),
    ErrorData(SemaMessages.sema_useless_exception_type),
    ErrorData(SemaMessages.sema_ignore_open),
    ErrorData(SemaMessages.sema_diag_end),
    ErrorData(DriverMacroMessages.conditional_compilation_unexpected_cfg_name),
    ErrorData(LexParseMessages.parse_deprecated_interop_annotation),
    ErrorData(LexParseMessages.parse_objc_func_must_be_foreign),
    ErrorData(SemaMessages.sema_objc_mirror_interface_subtype_must_be_annotated),
    ErrorData(SemaMessages.sema_java_impl_prop_must_be_java_compatible),
    ErrorData(LexParseMessages.parse_local_mode_disabled),
    ErrorData(LexParseMessages.parse_unexpected_modal_type),
    ErrorData(SemaMessages.sema_local_api_disabled),
    ErrorData(LexParseMessages.parse_foreign_name_on_arkts_constructor),
    ErrorData(LexParseMessages.parse_arkts_rest_param_on_block),
    ErrorData(LexParseMessages.parse_arkts_raw_value_on_block),
    ErrorData(LexParseMessages.parse_arkts_has_this_on_block),
    ErrorData(LexParseMessages.parse_arkts_rest_param_non_foreign_not_supported),
    ErrorData(LexParseMessages.parse_raw_value_not_literal),
    ErrorData(LexParseMessages.parse_has_this_invalid_argument),
    ErrorData(LexParseMessages.parse_rest_param_function_has_named_params),
    ErrorData(SemaMessages.sema_arkts_requires_experimental),
    ErrorData(SemaMessages.sema_arkts_requires_ohos_target),
    ErrorData(SemaMessages.sema_arkts_bridge_pending),
    ErrorData(SemaMessages.sema_arkts_foreign_var_unsupported),
    ErrorData(SemaMessages.sema_arkts_exported_var_unsupported_type),
    ErrorData(SemaMessages.sema_arkts_global_var_not_foreign_func),
    ErrorData(SemaMessages.sema_arkts_global_var_has_params),
    ErrorData(SemaMessages.sema_arkts_global_var_value_invalid),
    ErrorData(SemaMessages.sema_arkts_enum_member),
    ErrorData(SemaMessages.sema_arkts_enum_generic),
    ErrorData(SemaMessages.sema_arkts_enum_super),
    ErrorData(SemaMessages.sema_arkts_enum_non_exhaustive),
    ErrorData(SemaMessages.sema_arkts_enum_payload),
    ErrorData(SemaMessages.sema_arkts_enum_payload_arity),
    ErrorData(SemaMessages.sema_arkts_raw_value_misplaced),
    ErrorData(SemaMessages.sema_arkts_raw_value_payload_ctor),
    ErrorData(SemaMessages.sema_arkts_enum_value_type_mismatch),
    ErrorData(SemaMessages.sema_arkts_foreign_wrapper_unavailable),
    ErrorData(SemaMessages.sema_arkts_foreign_unsupported_signature),
    ErrorData(SemaMessages.sema_arkts_foreign_support_unavailable),
    ErrorData(SemaMessages.sema_arkts_foreign_param_type_unsupported),
    ErrorData(SemaMessages.sema_arkts_foreign_ret_type_unsupported),
    ErrorData(SemaMessages.sema_arkts_foreign_option_invalid),
    ErrorData(SemaMessages.sema_arkts_foreign_option_duplicated),
    ErrorData(SemaMessages.sema_arkts_option_invalid),
    ErrorData(SemaMessages.sema_arkts_option_duplicated),
    ErrorData(SemaMessages.sema_arkts_foreign_module_empty),
    ErrorData(SemaMessages.sema_arkts_foreign_name_empty),
    ErrorData(SemaMessages.sema_arkts_foreign_namespace_empty),
    ErrorData(SemaMessages.sema_arkts_foreign_namespace_invalid),
    ErrorData(SemaMessages.sema_arkts_option_empty),
    ErrorData(SemaMessages.sema_arkts_namespace_invalid),
    ErrorData(SemaMessages.sema_arkts_foreign_rest_type_unsupported),
    ErrorData(SemaMessages.sema_arkts_foreign_named_param_without_default),
    ErrorData(SemaMessages.sema_arkts_foreign_module_path_invalid),
    ErrorData(SemaMessages.sema_arkts_foreign_external_type_deferred),
    ErrorData(SemaMessages.sema_arkts_foreign_class_invalid),
    ErrorData(SemaMessages.sema_arkts_write_only_read),
    ErrorData(SemaMessages.sema_arkts_write_only_placement_invalid),
    ErrorData(SemaMessages.sema_arkts_foreign_interface_invalid),
    ErrorData(SemaMessages.sema_arkts_foreign_interface_impl_invalid),
    ErrorData(SemaMessages.sema_arkts_entry_shape_not_supported),
    ErrorData(SemaMessages.sema_arkts_has_this_not_supported),
    ErrorData(SemaMessages.sema_arkts_entry_name_duplicated),
    ErrorData(SemaMessages.sema_arkts_entry_generated_name_conflict),
    ErrorData(SemaMessages.sema_arkts_option_module_only_foreign),
    ErrorData(SemaMessages.sema_arkts_annotation_placement_invalid),
    ErrorData(SemaMessages.sema_arkts_generic_foreign_unsupported),
    ErrorData(SemaMessages.sema_arkts_foreign_named_param_not_option),
    ErrorData(SemaMessages.sema_arkts_foreign_function_generic),
    ErrorData(SemaMessages.sema_arkts_module_path_invalid),
    ErrorData(SemaMessages.sema_arkts_has_this_placement_invalid),
    ErrorData(SemaMessages.sema_arkts_has_this_global_var_conflict),
    ErrorData(SemaMessages.sema_arkts_has_this_overload_conflict),
    ErrorData(SemaMessages.sema_arkts_has_this_type_unsupported),
    ErrorData(SemaMessages.sema_arkts_decl_cannot_be_extended),
    ErrorData(SemaMessages.sema_arkts_foreign_runtime_unavailable),
    ErrorData(LexParseMessages.parse_wasm_js_annotation_syntax),
    ErrorData(LexParseMessages.parse_wasm_js_unknown_option),
    ErrorData(LexParseMessages.parse_wasm_js_duplicate_option),
    ErrorData(LexParseMessages.parse_wasm_js_option_type),
    ErrorData(LexParseMessages.parse_wasm_js_empty_option),
    ErrorData(LexParseMessages.parse_wasm_js_option_conflict),
    ErrorData(LexParseMessages.parse_wasm_js_annotation_placement),
    ErrorData(LexParseMessages.parse_wasm_js_requires_target),
    ErrorData(LexParseMessages.parse_wasm_js_foreign_definition),
    ErrorData(LexParseMessages.parse_wasm_js_invalid_export_name),
    ErrorData(LexParseMessages.parse_wasm_js_reserved_export_name),
    ErrorData(DriverMacroMessages.macro_expand_diag_begin),
    ErrorData(DriverMacroMessages.macro_undeclared_identifier),
    ErrorData(DriverMacroMessages.macro_expect_attributed_macro),
    ErrorData(DriverMacroMessages.macro_evaluate_failed),
    ErrorData(DriverMacroMessages.macro_expect_macro_definition),
    ErrorData(DriverMacroMessages.macro_undefined_pkg_name),
    ErrorData(DriverMacroMessages.macro_expect_plain_macro),
    ErrorData(DriverMacroMessages.macro_expand_invalid_attr_tokens),
    ErrorData(DriverMacroMessages.macro_expand_invalid_input_tokens),
    ErrorData(DriverMacroMessages.macro_expand_invalid_escape),
    ErrorData(DriverMacroMessages.macro_unexpect_def_and_call_in_same_pkg),
    ErrorData(DriverMacroMessages.macro_expand_invalid_node_replace),
    ErrorData(DriverMacroMessages.macro_ambiguous_match),
    ErrorData(DriverMacroMessages.macro_using_error),
    ErrorData(DriverMacroMessages.can_not_open_macro_library),
    ErrorData(DriverMacroMessages.macro_expect_decl_not_enum_constructor),
    ErrorData(DriverMacroMessages.macro_expect_declaration),
    ErrorData(DriverMacroMessages.macro_expect_enum_constructor),
    ErrorData(DriverMacroMessages.macro_expect_one_enum_constructor),
    ErrorData(DriverMacroMessages.macro_expect_one_expr),
    ErrorData(DriverMacroMessages.macro_unexpect_no_expr),
    ErrorData(DriverMacroMessages.macro_call_map_to_empty_value_token),
    ErrorData(DriverMacroMessages.macro_call_map_info_failed),
    ErrorData(DriverMacroMessages.macro_call_save_file_failed),
    ErrorData(DriverMacroMessages.macro_named_parameter_after_unnamed),
    ErrorData(DriverMacroMessages.macro_unexpected_empty_parameter),
    ErrorData(DriverMacroMessages.macro_assert_parent_context_failed),
    ErrorData(DriverMacroMessages.macro_build_in_unexpect_params),
    ErrorData(DriverMacroMessages.macro_build_in_unexpect_params_attrs),
    ErrorData(DriverMacroMessages.macro_is_deprecated_error),
    ErrorData(DriverMacroMessages.macro_is_deprecated_warning),
    ErrorData(DriverMacroMessages.macro_expand_diag_end),
    ErrorData(ChirMessages.chir_file_might_circular_dependency),
    ErrorData(ChirMessages.chir_sancov_illegal_usage_of_pc_table),
    ErrorData(ChirMessages.chir_sancov_illegal_usage_of_level),
    ErrorData(ChirMessages.interp_cannot_interp_node),
    ErrorData(ChirMessages.const_eval_exception),
    ErrorData(SemaMessages.sema_no_match_prop_accessor_for_call),
    ErrorData(SemaMessages.sema_illegal_copy_type_usage),
    ErrorData(SemaMessages.sema_cfunc_cannot_capture_generic),
    ErrorData(LexParseMessages.parse_inline_asm_syntax),
    ErrorData(SemaMessages.sema_inline_asm_requires_unsafe),
    ErrorData(SemaMessages.sema_inline_asm_invalid_operand_type),
    ErrorData(SemaMessages.sema_inline_asm_invalid_register),
    ErrorData(SemaMessages.sema_inline_asm_invalid_option),
    ErrorData(SemaMessages.sema_inline_asm_invalid_template),
    ErrorData(SemaMessages.sema_inline_asm_invalid_operand),
] })

public let rDiagSeveritys: Array<DiagSeverity> = [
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
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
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
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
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
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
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
    DiagSeverity.DS_ERROR, // parse_java_mirror_cannot_be_common_specific
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR, // parse_java_impl_cannot_be_common_specific
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR, // parse_objc_mirror_cannot_be_common_specific
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR, // parse_objc_impl_cannot_be_common_specific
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
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_WARNING,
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
    DiagSeverity.DS_WARNING,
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
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_WARNING,
    DiagSeverity.DS_WARNING,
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
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_ERROR,
    DiagSeverity.DS_WARNING,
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
]

public let rWarnGroups: Array<WarnGroup> = [
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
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
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.UNUSED,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DRIVER_ARG,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.DRIVER_ARG,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.DRIVER_ARG,
    WarnGroup.DEPRECATED,
    WarnGroup.UNSUPPORT_COMPILE_SOURCE,
    WarnGroup.UNSUPPORT_COMPILE_SOURCE,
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
    WarnGroup.PARSER,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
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
    WarnGroup.PACKAGE_IMPORT,
    WarnGroup.PACKAGE_IMPORT,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.PACKAGE_IMPORT,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.PARSER,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.PARSER,
    WarnGroup.PARSER,
    WarnGroup.PARSER,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.PARSER,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE, // parse_java_mirror_cannot_be_common_specific
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE, // parse_java_impl_cannot_be_common_specific
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE, // parse_objc_mirror_cannot_be_common_specific
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE, // parse_objc_impl_cannot_be_common_specific
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.PARSER,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.UNGROUPED,
    WarnGroup.UNGROUPED,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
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
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.UNGROUPED,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.UNGROUPED,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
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
    WarnGroup.NONE,
    WarnGroup.DEPRECATED,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.DEPRECATED,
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
    WarnGroup.UNGROUPED,
    WarnGroup.UNGROUPED,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.APILEVEL_CHECK,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.APILEVEL_CHECK,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.APILEVEL_CHECK,
    WarnGroup.UNUSED,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
    WarnGroup.NONE,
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
    WarnGroup.UNEXPECTED_CFG,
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
]

public let RE_DIAG_KIND_STR: DiagnosticTable<String> = DiagnosticTable({ => [
    "chir_diag_begin",
    "chir_used_before_initialization",
    "chir_illegal_usage_of_member",
    "chir_cannot_assign_initialized_let_variable",
    "chir_class_uninitialized_field",
    "chir_illegal_usage_of_super_member",
    "chir_arithmetic_operator_overflow",
    "chir_idx_out_of_bounds",
    "chir_divisor_is_zero",
    "chir_shift_length_overflow",
    "chir_typecast_overflow",
    "chir_step_non_zero_range",
    "chir_dce_unreachable_statement",
    "chir_dce_unreachable_function",
    "chir_dce_unreachable_return",
    "chir_dce_unreachable_if",
    "chir_dce_unreachable",
    "chir_dce_unreachable_expression_hint",
    "chir_dce_unreachable_block_in_expression",
    "chir_dce_unreachable_block",
    "chir_dce_unused_expression",
    "chir_dce_unused_function",
    "chir_dce_unused_function_main",
    "chir_dce_unreachable_expression",
    "chir_dce_unused_variable",
    "chir_dce_unused_operator",
    "chir_unreachable_pattern",
    "chir_eval_support",
    "chir_annotation_not_applicable",
    "chir_diag_end",
    "conditional_compilation_diag_begin",
    "conditional_compilation_not_support_op",
    "conditional_compilation_not_support_this_condition",
    "conditional_compilation_not_support_builtin_value",
    "conditional_compilation_not_support_cjc_version_format",
    "conditional_compilation_invalid_condition_expr",
    "conditional_compilation_not_have_condition_expr",
    "conditional_compilation_invalid_condition_value",
    "conditional_compilation_just_support_block",
    "conditional_compilation_unexpected_after_macro",
    "conditional_compilation_diag_end",
    "driver_diag_begin",
    "no_such_file_or_directory",
    "no_such_directory",
    "not_a_directory",
    "not_a_file",
    "permission_denied",
    "invalid_path",
    "no_such_file_or_directory_of_macro_obj",
    "input_file_overwritten_by_generated_output",
    "bc_file_open_failed",
    "bc_parse_failed",
    "bc_invalid_package_name",
    "driver_warning_no_such_file",
    "driver_warning_no_such_file_or_directory",
    "driver_warning_no_such_directory",
    "driver_warning_not_a_directory",
    "driver_warning_not_a_file",
    "driver_warning_permission_denied",
    "driver_warning_invalid_path",
    "driver_warning_unexpected_file_extension",
    "driver_warning_argument_unused",
    "driver_warning_path_close_to_length_limit",
    "driver_invalid_compile_target",
    "driver_warning_unusable_static",
    "driver_static_std_for_ohos",
    "driver_warning_no_support_static",
    "driver_require_package_directory",
    "driver_require_package_directory_scan_dependency",
    "driver_require_one_package_directory",
    "driver_require_one_package_directory_scan_dependency",
    "driver_source_cjo_empty",
    "driver_not_accept_cjo_inputs_when",
    "driver_source_file_empty",
    "driver_invalid_source_file",
    "driver_invalid_file_or_directory",
    "driver_invalid_binary_file",
    "driver_invalid_unsupport_extension",
    "driver_invalid_require_extension",
    "driver_path_exceeds_length_limit",
    "driver_unsupported_target_cpu",
    "driver_require_common_chir_for_each_common_cjo",
    "driver_require_experimental",
    "driver_static_dystd_conflict",
    "driver_target_lto_unsupported",
    "driver_cfg_value_err",
    "driver_cfg_toml_content_err",
    "dirver_cfg_invaild_identifier",
    "dirver_cfg_same_with_builtin",
    "dirver_cfg_key_repeat",
    "dirver_cfg_not_a_dir",
    "driver_cfg_file_read_failed",
    "driver_cfg_path_ignored",
    "driver_invalid_compile_as_exe",
    "driver_invalid_compile_as_exe_platform",
    "driver_invalid_visible_pkgs",
    "driver_invalid_visible_pkgs_conflict",
    "driver_ineffective_option",
    "driver_useless_option",
    "driver_unsupport_compile_package_with_source_file",
    "driver_unsupport_compile_source_file_with_path",
    "driver_deprecated_option",
    "driver_pgo_both_gen_and_use",
    "driver_ohos_pgo_gen_without_file",
    "driver_pgo_invalid_profile_extension",
    "not_a_valid_plugin",
    "plugin_throws_exception",
    "driver_diag_end",
    "frontend_diag_begin",
    "frontend_failed_to_detect_cangjie_home",
    "frontend_failed_to_detect_cangjie_modules",
    "frontend_invalid_output_path",
    "frontend_diag_end",
    "incremental_compilation_diag_begin",
    "cache_search_error",
    "incremental_compilation_diag_end",
    "lex_diag_begin",
    "lex_unknown_start_of_token",
    "lex_unexpected_digit",
    "lex_cannot_start_with_digit",
    "lex_expected_digit",
    "lex_unexpected_decimal_point",
    "lex_unexpected_exponent_part",
    "lex_expected_exponent_part",
    "lex_expected_identifier_after_dollar",
    "lex_unrecognized_symbol",
    "lex_expected_identifier",
    "lex_expected_back_quote",
    "lex_unterminated_single_line_string",
    "lex_unterminated_multi_line_string",
    "lex_unterminated_interpolation",
    "lex_multiline_string_start_from_newline",
    "lex_unterminated_raw_string",
    "lex_expected_quote_in_raw_string",
    "lex_unrecognized_escape",
    "lex_unterminated_block_comment",
    "lex_expected_left_bracket",
    "lex_expected_right_bracket",
    "lex_expected_right_bracket_or_hexadecimal",
    "lex_expected_character",
    "lex_expected_letter_after_underscore",
    "lex_illegal_integer_suffix",
    "lex_illegal_float_suffix",
    "lex_illegal_non_decimal_float",
    "lex_expected_character_in_char_literal",
    "lex_unterminated_char_literal",
    "lex_characters_overflow",
    "lex_unknown_suffix",
    "lex_illegal_UTF8_encoding_byte",
    "lex_illegal_unicode",
    "lex_unsecure_unicode",
    "lex_illegal_uni_character_literal",
    "lex_too_many_digits",
    "lex_unrecognized_char_in_binary_string",
    "lex_diag_end",
    "module_diag_begin",
    "module_read_file_to_buffer_failed",
    "module_common_part_path_is_required",
    "module_read_file_conflicted",
    "module_version_not_identical",
    "module_open_bcFile_failed",
    "module_loaded_ast_failed",
    "module_loaded_ast_failed_with_version",
    "module_same_name_with_indirect_dependent_pkg",
    "module_common_cjo_no_options",
    "module_common_cjo_debug_mismatch",
    "module_common_cjo_opt_mismatch",
    "module_unsupport_circular_dependencies",
    "module_common_cjo_wrong_package",
    "module_diag_end",
    "import_package_diag_begin",
    "package_unsupport_save",
    "package_unsupported_load",
    "package_invalid_cjo_dependency",
    "package_decl_not_find_in_package",
    "package_search_error",
    "bc_cjo_error",
    "package_import_itself_illegal",
    "package_missed_cjo_main_pkg_part_for_test_pkg",
    "package_multiple_package_declarations",
    "package_name_not_identical_lsp",
    "package_name_inconsistent_with_macro",
    "package_shadowed_import",
    "package_conflict_import",
    "package_cannot_export_macro_package",
    "package_import_inconsistent",
    "package_mocking_support_inconsistency",
    "package_accessibility",
    "package_re_export_package_name",
    "package_root_package_should_be_public",
    "packages_visibility_inconsistent",
    "packages_macro_inconsistent",
    "feature_already_seen_name",
    "feature_null_declaration",
    "feature_different_consistency",
    "feature_is_not_subset_of_child_set",
    "import_package_diag_end",
    "parse_diag_begin",
    "parse_expected_name",
    "parse_unexpected_newline_between_at_and_mc",
    "parse_expect_escape_dollar_token",
    "parse_varray_type_parameter",
    "parse_varray_type_args_mismatch",
    "parse_expect_integer_literal_varray",
    "parse_varray_with_paren",
    "parse_expected_import",
    "parse_expected_right_delimiter",
    "parse_not_allowed_raw_identifier",
    "parse_invalid_return_type",
    "parse_unmatched_right_delimiter",
    "parse_expected_literal",
    "parse_expected_pattern",
    "parse_expected_backarrow_in_let_cond",
    "parse_expected_left_paren_after",
    "parse_expected_left_angle_after",
    "parse_expected_expr_or_decl_in",
    "parse_expected_catch_or_finally_in_try",
    "parse_expected_catch_or_handle_or_finally_in_try",
    "parse_expected_colon_in_catch_pattern",
    "parse_expected_colon_in_effect_pattern",
    "parse_expected_wildcard_or_exception_pattern",
    "parse_expected_wildcard_or_effect_pattern",
    "parse_expected_double_arrow_in_case",
    "parse_selector_or_match_expression_body",
    "parse_expected_left_brace",
    "parse_expected_left_paren",
    "parse_expected_case",
    "parse_unexpected_line_break",
    "parse_expected_paren_or_brace_after_try",
    "parse_expected_assignment",
    "parse_expected_in_forin_expression",
    "parse_expected_while_in_do_while",
    "parse_expected_double_arrow_in_lambda",
    "parse_expected_ccd_in_lambda",
    "parse_expected_character",
    "parse_expected_character_after",
    "parse_importing_by_package_name_is_not_supported",
    "parse_expected_decl",
    "parse_expected_one_of_identifier_or_pattern",
    "parse_expected_get_or_set_in_prop",
    "parse_expected_where_brace",
    "parse_expected_lt_brace",
    "parse_expected_lt_paren",
    "parse_expected_identifier_lp",
    "parse_expected_dot_lparen",
    "parse_expected_arrow_in_func_type",
    "parse_unexpected_colon_in_range",
    "parse_expected_lsquare_after",
    "parse_expected_type_argument",
    "parse_expected_parameter_rp",
    "parse_expected_no_newline_after",
    "parse_expected_if_let_andand",
    "parse_duplicated_item",
    "parse_nl_warning",
    "parse_illegal_function_name",
    "parse_expected_macro_decl_define_in_macro_package",
    "parse_expected_public_before_macro_decl",
    "parse_macro_unexpected_empty_parameter",
    "parse_macro_expected_right_parameter_nums",
    "parse_macro_illegal_param_type",
    "parse_macro_illegal_ret_type",
    "parse_macro_illegal_named_param",
    "parse_macro_define_conflicted_with_builtin",
    "parse_macro_call_illegal_with_builtin",
    "parse_unexpected_declaration_in_scope",
    "parse_const_expected_initializer",
    "parse_unexpected_const_modifier_on_variable",
    "parse_var_must_be_initialized",
    "parse_expected_one_of_type_or_initializer",
    "parse_expected_type_or_init_in_pattern",
    "parse_named_parameter_after_unnamed",
    "parse_member_parameter_after_regular",
    "parse_decl_cannot_inherit_their_self",
    "parse_intrinsic_function_must_be_toplevel",
    "parse_intrinsic_function_cannot_have_body",
    "parse_abstract_func_must_have_return_type",
    "parse_duplicated_get_or_set",
    "parse_unknown_enum_constructor",
    "parse_getter_setter_cannot_be_generic",
    "parse_unexpected_where",
    "parse_setter_must_contain_one_parameter",
    "parse_setter_can_only_accept_one_parameter",
    "parse_duplicated_intrinsic_function",
    "parse_missing_body",
    "parse_invalid_super_declaration",
    "parse_static_init_can_not_accept_any_parameter",
    "parse_finalizer_can_not_accept_any_parameter",
    "parse_invalid_quote_dollar_expr",
    "parse_unexpected_lambda_expr_in_toplevel",
    "parse_trailing_closure_only_follow_name",
    "parse_invalid_left_hand_expr",
    "parse_chained_none_associative",
    "parse_duplicated_step_op",
    "parse_invalid_step_op",
    "parse_expected_expression",
    "parse_invalid_incre_expr",
    "parse_unrecognized_token_after_macro_node",
    "parse_expected_operator_or_end",
    "parse_cannot_have_assi_in_init",
    "parse_case_body_cannot_be_empty",
    "parse_redefined_resource_name",
    "parse_newline_not_allowed_between_spawn_and_argument",
    "parse_expected_no_arguments_in_spawn",
    "parse_invalid_overloaded_operator",
    "parse_empty_string_interpolation",
    "parse_invalid_unicode_scalar",
    "parse_wildcard_can_not_be_used_as_member_name",
    "parse_unexpected_expected_found",
    "parse_cannot_operator_a_tuple",
    "parse_expected_parentheses",
    "parse_this_type_not_allow",
    "parse_unexpected_tuple_decl_type",
    "parse_expected_type",
    "parse_newline_not_allowed_between_quest_and_type",
    "parse_redundant_arrow_after_func_type",
    "parse_all_parameters_must_be_named",
    "parse_only_tuple_and_func_type_allow_type_parameter_name",
    "parse_illegal_declaration_pattern",
    "parse_illegal_or_pattern",
    "parse_tuple_pattern_expected_more_field",
    "parse_type_pattern_in_let_cond",
    "parse_expected_macro_decl_in_macro_package",
    "parse_package_as_all",
    "parse_package_name_length_overflow",
    "parse_package_name_has_backtick",
    "parse_illegal_macro_expand_input_args",
    "parse_illegal_macro_expand_attr_args",
    "parse_illegal_macro_expand_input_args_without_paren",
    "parse_illegal_macro_expand_input_without_paren_in_paramlist",
    "parse_ifavailable_arg_no_name",
    "parse_ifavailable_not_lambda",
    "parse_unexpected_anno_on",
    "parse_unexpected_overflow_annotation",
    "parse_unrecognized_expression_in_when",
    "parse_unrecognized_attr_in_anno",
    "parse_empty_attribute",
    "parse_duplicated_attr_value",
    "parse_unsafe_will_be_ignored",
    "parse_duplicated_annotation",
    "parse_conflict_annotation",
    "parse_fail_expected_annotation",
    "parse_common_function_must_have_return_type",
    "parse_specific_function_must_have_return_type",
    "parse_specific_function_parameter_cannot_have_default_value",
    "parse_specific_member_must_have_implementation",
    "parse_expected_type_with_cjmp_var",
    "parse_cjmp_outdecl_miss_match",
    "parse_cjmp_static_init",
    "parse_unexpected_cjmp_decl",
    "parse_cjmp_generic_decl",
    "parse_cjmp_pattern_decl",
    "parse_cjmp_in_common_ctor_required",
    "parse_explicitly_abstract_only_for_cjmp_abstract_class",
    "parse_illegal_modifier_in_scope",
    "parse_conflict_modifier",
    "parse_expected_no_modifier",
    "parse_duplicate_modifier",
    "parse_duplicate_type_parameter_name",
    "parse_unexpected_type_in",
    "parse_redundant_modifier",
    "parse_variable_length_parameter_can_not_be_first",
    "parse_variable_length_parameter_must_in_the_end",
    "parse_variable_length_parameter_only_in_the_foreign_function",
    "parse_foreign_func_should_not_be_generic",
    "parse_foreign_func_must_declare_return_type",
    "parse_foreign_function_with_body",
    "parse_expected_static_for_const_member_var",
    "parse_deprecated_wrong_argument",
    "parse_deprecated_argument_duplication",
    "parse_deprecated_arguments_must_be_lit_const_expr",
    "parse_deprecated_empty_string_argument",
    "parse_deprecated_unknown_argument",
    "parse_deprecated_invalid_target",
    "parse_annotation_max_one_argument",
    "parse_annotation_one_argument",
    "parse_annotation_no_arguments",
    "parse_foreign_name_on_ffi_decl_member",
    "parse_java_mirror_function_cannot_have_body",
    "parse_java_mirror_function_must_have_return_type",
    "parse_java_mirror_prop_is_forbidden",
    "parse_java_mirror_decl_cannot_have_primary_ctor",
    "parse_java_mirror_constructor_cannot_have_body",
    "parse_java_mirror_cannot_have_private_member",
    "parse_java_mirror_cannot_have_static_init",
    "parse_java_mirror_cannot_have_finalizer",
    "parse_java_mirror_cannot_have_const_member",
    "parse_java_mirror_cannot_be_sealed",
    "parse_java_mirror_cannot_be_common_specific",
    "parse_java_impl_cannot_be_generic",
    "parse_java_impl_cannot_be_abstract",
    "parse_java_impl_cannot_be_sealed",
    "parse_java_impl_cannot_be_common_specific",
    "parse_java_impl_cannot_have_static_init",
    "parse_java_impl_cannot_be_open",
    "parse_java_impl_cannot_be_interface",
    "parse_objc_mirror_cannot_have_primary_ctor",
    "parse_objc_mirror_ctor_cannot_have_body",
    "parse_objc_mirror_method_cannot_have_body",
    "parse_objc_mirror_method_must_have_return_type",
    "parse_objc_mirror_cannot_be_sealed",
    "parse_objc_mirror_cannot_be_common_specific",
    "parse_objc_mirror_cannot_have_private_member",
    "parse_objc_mirror_cannot_have_static_init",
    "parse_objc_mirror_cannot_have_finalizer",
    "parse_objc_mirror_cannot_have_const_member",
    "parse_objc_impl_cannot_be_common_specific",
    "parse_objc_impl_cannot_be_generic",
    "parse_objc_impl_cannot_be_abstract",
    "parse_objc_impl_cannot_be_sealed",
    "parse_objc_impl_cannot_have_static_init",
    "parse_objc_impl_cannot_be_open",
    "parse_objc_impl_cannot_be_interface",
    "parse_objc_mirror_field_cannot_have_initializer",
    "parse_objc_mirror_field_cannot_be_static",
    "parse_objc_mirror_prop_cannot_have_getter",
    "parse_objc_mirror_prop_cannot_have_setter",
    "parse_objc_mirror_func_cannot_be_foreign",
    "parse_objc_mirror_func_cannot_be_c",
    "parse_objc_mirror_func_cannot_be_generic",
    "parse_objc_mirror_func_cannot_have_body",
    "parse_objc_mirror_func_must_have_explicit_type",
    "parse_objc_mirror_func_cannot_be_const",
    "parse_objc_mirror_func_must_be_top_level",
    "parse_objc_init_method_must_be_static",
    "parse_objc_init_method_must_be_in_mirror_class",
    "parse_objc_optional_method_must_be_in_mirror_class",
    "parse_objc_interop_not_supported",
    "parse_diag_error",
    "parse_diag_warning",
    "parse_diag_end",
    "parse_query_diag_begin",
    "parse_query_expected_position_compare_operator",
    "parse_query_expected_hash_id_compare_operator",
    "parse_query_invalid_query_value",
    "parse_query_expected_query_symbol",
    "parse_query_expected_logic_symbol",
    "parse_query_position_illegal_file_id",
    "parse_query_position_illegal_line_num",
    "parse_query_position_illegal_column_num",
    "parse_query_position_comma_required",
    "parse_query_hashid_illegal_file_hash",
    "parse_query_hashid_illegal_fieldid",
    "searcher_past_the_end_of_array",
    "searcher_empty_number",
    "searcher_invalid_number",
    "searcher_invalid_scope_name",
    "parse_query_diag_end",
    "sema_diag_begin",
    "sema_invalid_node_after_check",
    "sema_unable_to_infer_decl",
    "sema_mismatched_types",
    "sema_mismatched_types_multiple_assign",
    "sema_mismatched_types_because",
    "sema_ambiguous_use",
    "sema_undeclared_identifier",
    "sema_undefined_variable",
    "sema_redefinition",
    "sema_conflict_with_sub_package",
    "sema_core_object_not_found_when_no_prelude",
    "sema_accessibility_with_main_hint",
    "sema_accessibility",
    "sema_param_miss_match",
    "sema_unable_to_infer_return_type",
    "sema_unable_to_infer_generic_func",
    "sema_invalid_called_object",
    "sema_invalid_return",
    "sema_invalid_return_in_static_init",
    "sema_wrong_number_of_arguments",
    "sema_unordered_arguments",
    "sema_param_named_mismatched",
    "sema_need_named_argument",
    "sema_invalid_subscript_assign_parameter",
    "sema_invalid_subscript_assign_parameter_num",
    "sema_invalid_subscript_assign_return",
    "sema_overload_conflicts",
    "sema_static_function_overload_conflicts",
    "sema_use_mutable_func_alone",
    "sema_func_can_only_be_called",
    "sema_ambiguous_match_primitive_extend",
    "sema_immutable_access_mutable_func",
    "sema_recursive_constructor_call",
    "sema_cannot_have_default_param",
    "sema_trailing_lambda_cannot_used_for_non_function",
    "sema_unable_to_infer_expr",
    "sema_exceed_num_value_range",
    "sema_exceed_float_literal_range",
    "sema_float_literal_too_large",
    "sema_float_literal_too_small",
    "sema_invalid_unary_expr",
    "sema_invalid_unary_expr_with_target",
    "sema_invalid_binary_expr",
    "sema_invalid_subscript_expr",
    "sema_cannot_assign_to_subscript",
    "sema_not_member_of",
    "sema_member_not_imported",
    "sema_cannot_assign_to_immutable",
    "sema_unqualified_left_value_assigned",
    "sema_not_found_from_generic_upper_bounds",
    "sema_different_or_pattern",
    "sema_var_in_or_pattern",
    "sema_var_in_or_condition",
    "sema_nonexhuastive_patterns",
    "sema_unreachable_pattern",
    "sema_lambdaExpr_must_have_type_annotation",
    "sema_use_func_capture_var_alone",
    "sema_enum_constructor_with_param_must_have_args",
    "sema_optional_chain_non_optional",
    "sema_capture_before_initialization",
    "sema_interpolation_in_const_pattern",
    "sema_cannot_ref_to_pkg_name",
    "sema_use_expr_without_import",
    "sema_generic_func_without_type_arg",
    "sema_generic_type_inconsistent",
    "sema_generic_argument_no_match",
    "sema_generic_constraint_not_looser",
    "sema_generic_instantiation_causes_ambiguous_functions",
    "sema_multiple_class_upperbounds",
    "sema_generic_param_exist_in_class_irrelevant_upperbound_recursively",
    "sema_generic_param_directly_recursive",
    "sema_upper_bound_must_be_class_or_interface",
    "sema_inherit_member_kind_inconsistent",
    "sema_inherit_super_member_kind_inconsistent",
    "sema_inherit_member_type_inconsistent",
    "sema_inherit_abstract_class_static_unimplement_func",
    "sema_cannot_override",
    "sema_invalid_member_visibility_in_class",
    "sema_weak_visibility",
    "sema_cannot_inherit_sealed",
    "sema_inherit_thread_context_invalid",
    "sema_inherit_thread_context_not_open",
    "sema_inherit_not_return_this",
    "sema_return_type_incompatible",
    "sema_spawn_arg_invalid",
    "sema_spawn_arg_no_effect",
    "sema_spawn_capture_var",
    "sema_interface_call_with_unimplemented_call",
    "sema_type_uninitialized_static_field",
    "sema_instance_func_cannot_be_used_in_finalizer",
    "sema_no_non_param_constructor_in_super_class",
    "sema_non_abstract_class_cannot_be_sealed",
    "sema_static_variable_use_generic_parameter",
    "sema_cstruct_cannot_impl_interfaces",
    "sema_class_need_abstract_modifier_or_func_need_impl",
    "sema_need_member_implementation",
    "sema_export_same_private_decl",
    "sema_extend_function_cannot_overridden",
    "sema_extend_member_cannot_shadow",
    "sema_illegal_extended_type",
    "sema_extend_generic_must_be_used",
    "sema_extend_duplicate_interface",
    "sema_extend_not_interface",
    "sema_extend_illegal_member",
    "sema_extend_use_super",
    "sema_type_cannot_extend_imported_interface",
    "sema_c_type_cannot_extend_interface",
    "sema_immutable_type_extend_assignment_index_operator",
    "sema_immutable_type_illegal_property",
    "sema_interface_is_not_extendable",
    "sema_invalid_mut_modifier_extend_of_struct",
    "sema_extend_check_sequence_cannot_decide",
    "sema_export_extend_depend_non_export_extend",
    "sema_property_must_have_accessors",
    "sema_immutable_property_with_setter",
    "sema_property_have_same_declaration_in_inherit_mut",
    "sema_property_have_same_declaration_in_inherit_immut",
    "sema_property_must_implement_both",
    "sema_expect_const",
    "sema_cannot_define_var_in_const_funciton",
    "sema_no_const_init",
    "sema_class_const_init_with_var",
    "sema_annotation_no_const_init",
    "sema_annotation_arg_target",
    "sema_annotation_arg_target_array_lit",
    "sema_annotation_non_public",
    "sema_annotation_custom_place",
    "sema_inout_modify_cstring_or_zerosized",
    "sema_inout_modify_non_ctype",
    "sema_inout_must_be_var_variable",
    "sema_inout_modify_heap_variable",
    "sema_inout_can_only_used_in_cfunc_calling",
    "sema_inout_mismatch",
    "sema_annotation_error_arg_num",
    "sema_annotation_error_arg_range",
    "sema_annotation_error_object",
    "sema_java_incorrect_use_between_types",
    "sema_java_non_jtype",
    "sema_java_invalid_unit",
    "sema_java_app_inherit_ext",
    "sema_java_unsupported_decl",
    "sema_missing_java_interop_annotation",
    "sema_generic_static_access",
    "sema_primitive_type_as_generics_arg",
    "sema_meet_constraint_indirectly",
    "sema_static_member_in_interface_must_has_body",
    "sema_extend_a_java_type",
    "sema_generic_upper_bounds_must_be_java_in_java",
    "sema_define_java_annotation",
    "sema_invalid_use_of_java_annotation",
    "sema_invalid_use_of_annotation_jffi",
    "sema_annotation_not_applicable_jffi",
    "sema_cannot_use_annotation_jffi",
    "sema_shadow_cannot_in_type_args",
    "sema_unsupported_type_argument_in_java_interop",
    "sema_varray_size_match",
    "sema_varray_args_number_mismatch",
    "sema_varray_subscript_num",
    "sema_varray_in_cfunc",
    "sema_varray_arg_type_with_reftype",
    "sema_only_cfunc_can_use_annotation",
    "sema_annotation_calling_conv_not_support",
    "sema_annotation_invalid_args_type",
    "sema_illegal_scope_use_of_annotation",
    "sema_invalid_cfunc_return_type",
    "sema_mock_disabled",
    "sema_mock_not_in_test_mode",
    "sema_mock_unsupported_type",
    "sema_mock_wrong_static_decl",
    "sema_mock_doesnt_support_mocking",
    "sema_mock_frozen_unsupported",
    "sema_mock_frozen_required",
    "sema_command_handle_type_error",
    "sema_resumption_handle_type_error",
    "sema_resumption_incorrect_return_type",
    "sema_command_resumption_mismatch",
    "sema_implicit_resume_outside_handler",
    "sema_resume_no_with",
    "sema_resume_wrong_resumption_type",
    "sema_mismatching_handle_block",
    "sema_return_in_try_handle_block",
    "sema_try_handle_capture_var",
    "sema_command_incompatible_type",
    "sema_resume_throwing_mismatch_type",
    "sema_useless_command_type",
    "sema_deprecated_error",
    "sema_deprecated_warning",
    "sema_deprecation_weakening",
    "sema_deprecation_override_error",
    "sema_deprecation_override_warning",
    "sema_deprecation_redef_error",
    "sema_deprecation_redef_warning",
    "sema_common_open_class_no_init",
    "sema_multiple_common_implementations",
    "sema_common_direct_extension_has_duplicate_private_members",
    "sema_common_direct_extension_has_common_private_members",
    "sema_not_matched",
    "sema_specific_var_not_match_let",
    "sema_specific_init_common_primary_constructor",
    "specific_has_different_kind",
    "sema_specific_primary_unmatched_var_decl",
    "common_non_exaustive_platfrom_exaustive_mismatch",
    "sema_specific_has_different_type",
    "sema_specific_member_must_have_implementation",
    "sema_specific_has_different_modifier",
    "sema_specific_has_different_annotation",
    "sema_specific_has_deprecated_annotation",
    "sema_cjmp_parameter_default_value_both_sides",
    "sema_specific_has_different_parameter",
    "sema_specific_has_different_super_type",
    "sema_specific_has_duplicate_extensions",
    "sema_common_package_has_main",
    "sema_common_static_let_cant_be_initialized_in_static_init",
    "sema_common_assign_to_common_immutable_in_ctor",
    "sema_cjmp_abstract_class_member_has_no_explicit_modifier",
    "sema_explicitly_abstract_can_not_have_body",
    "sema_explicitly_abstract_only_for_cjmp_abstract_class",
    "sema_open_abstract_specific_can_not_replace_open_common",
    "sema_cjmp_non_specific_abstract_member_in_specific_class",
    "sema_common_generic_frozen_not_supported",
    "sema_common_generic_rename_not_supported",
    "sema_common_specific_annotation_not_allowed",
    "sema_java_mirror_ctor_arg_must_be_java_mirror",
    "sema_java_mirror_method_arg_must_be_java_mirror",
    "sema_java_mirror_method_ret_unsupported",
    "sema_java_mirror_prop_must_be_java_mirror",
    "sema_java_mirror_subtype_must_be_annotated",
    "sema_java_mirror_cannot_inherit_pure_cangjie_type",
    "sema_java_impl_cannot_inherit_pure_cangjie_type",
    "sema_java_mirror_subtype_anno_must_inherit_mirror",
    "sema_java_mirror_cannot_be_extended_with_interface",
    "sema_java_impl_cannot_be_extended_with_interface",
    "sema_java_impl_redefinition",
    "sema_java_mirror_interoplib_must_be_imported",
    "sema_java_interop_not_supported",
    "sema_extend_ref_target_cannot_be_java_impl",
    "sema_generic_parameter_of_java_type",
    "sema_java_interoplib_version_too_old",
    "sema_java_interoplib_version_mismatch",
    "sema_java_has_default_annotation_args",
    "sema_java_has_default_annotation_is_in_wrong_place",
    "sema_java_has_default_conflict_with_static",
    "sema_objc_interop_ctor_param_must_be_objc_compatible",
    "sema_objc_interop_method_param_must_be_objc_compatible",
    "sema_objc_interop_method_ret_must_be_objc_compatible",
    "sema_objc_interop_prop_must_be_objc_compatible",
    "sema_objc_interop_field_must_be_objc_compatible",
    "sema_objc_mirror_decl_cannot_inherit",
    "sema_objc_mirror_subtype_cannot_multiple_inherit",
    "sema_objc_mirror_subtype_must_be_annotated",
    "sema_objc_mirror_subtype_must_inherit_mirror",
    "sema_objc_mirror_must_inherit_mirror",
    "sema_objc_mirror_interoplib_must_be_imported",
    "sema_objc_interop_not_supported",
    "sema_objc_pointer_argument_must_be_objc_compatible",
    "sema_objc_interop_toplevel_param_must_be_objc_compatible",
    "sema_objc_interop_toplevel_ret_must_be_objc_compatible",
    "sema_objc_method_must_have_foreign_name",
    "sema_objc_ctor_must_have_foreign_name",
    "sema_objc_func_argument_must_be_objc_compatible",
    "sema_objc_func_call_property_can_only_be_called",
    "sema_objc_impl_must_have_objc_mirror_super_class",
    "sema_objc_setter_name_on_immutable_prop",
    "sema_foreign_name_appeared_in_child",
    "sema_foreign_name_conflicting_annotation",
    "sema_foreign_name_conflicting_derived_annotation",
    "sema_ifavailable_arg_no_name",
    "sema_ifavailable_arg_not_literal",
    "sema_ifavailable_unknow_arg_name",
    "sema_apilevel_multi_anno",
    "sema_apilevel_missing_arg",
    "sema_apilevel_invalid_version_format",
    "sema_only_literal_support",
    "sema_apilevel_ref_higher",
    "sema_apilevel_syscap_warning",
    "sema_apilevel_syscap_error",
    "sema_apilevel_multi_diff_syscap",
    "sema_apilevel_integer_form_unsupported",
    "sema_ifavailable_level_limit",
    "sema_hide_multi_annotation",
    "sema_hide_at_func_param",
    "sema_hide_missing_hide",
    "sema_hide_compile_time_invisible",
    "sema_hide_diff_param",
    "sema_hide_must_at_end",
    "sema_unused_import",
    "sema_empty_arrayLit_type_undefined",
    "sema_array_size_type_error",
    "sema_array_expression_param_type_error",
    "sema_array_expression_type_error",
    "sema_array_single_element_type_error",
    "sema_array_element_type_error",
    "sema_array_too_much_argument",
    "sema_array_first_arg_cannot_be_named",
    "sema_array_second_arg_cannot_be_named",
    "sema_array_second_wrong_named_arg",
    "sema_diag_report_error_message",
    "sema_incompatible_expo_target_type",
    "sema_ambiguous_expo_right_operand_type",
    "sema_not_a_type",
    "sema_incompatible_func_body_and_return_type",
    "sema_type_must_toplevel",
    "sema_undeclared_type_name",
    "sema_expand_macro_redefinition",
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
    "sema_shift_count_overflow",
    "sema_negative_shift_count",
    "sema_func_capture_var_cannot_assign",
    "sema_func_capture_var_cannot_return",
    "sema_func_capture_var_cannot_param",
    "sema_func_capture_var_cannot_expr",
    "sema_fail_flow_expr_operand_has_named_param",
    "sema_operator_overload_invalid_num_parameter",
    "sema_operator_overload_built_in_unary_operator",
    "sema_operator_overload_built_in_binary_operator",
    "sema_inconsistency_elemType",
    "sema_tuple_pattern_not_match",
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
    "sema_no_match_operator_function_call",
    "sema_pattern_can_not_be_assigned",
    "sema_unknown_named_argument",
    "sema_multiple_named_argument",
    "sema_invalid_named_arguments",
    "sema_unsupport_named_argument",
    "sema_pattern_not_match",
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
    "sema_generic_type_without_type_argument",
    "sema_non_generic_function_with_type_argument",
    "sema_throw_expr_with_wrong_type",
    "sema_except_catch_type_error",
    "sema_no_core_object",
    "sema_generic_infinite_instantiation",
    "sema_forbid_generic_constructor",
    "sema_forbid_generic_finalizer",
    "sema_flow_expressions_use_this_or_super",
    "sema_cannot_convert_literal",
    "sema_cannot_have_parameter",
    "sema_unexpected_wrapper",
    "sema_native_var_error",
    "sema_illegal_use_of_annotation",
    "sema_cffi_cannot_have_type_param",
    "sema_unsafe_function_invoke_failed",
    "sema_func_capture_var_not_ctype",
    "sema_cfunc_cannot_capture_var",
    "sema_cfunc_cannot_capture_this",
    "sema_illegal_cpointer_generic_type",
    "sema_invalid_cfunc_arg_type",
    "sema_cfunc_type",
    "sema_invalid_tuple_field_ctype",
    "sema_enum_pattern_func_cty_error",
    "sema_enum_pattern_func_param_cty_error",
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
    "sema_invalid_string_implementation",
    "sema_invalid_tokens_implementation",
    "sema_multiple_primary_constructors",
    "sema_interface_is_not_inheritable",
    "sema_interface_is_not_implementable",
    "sema_inherit_duplicate_interface",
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
    "sema_illegal_access_non_static_member",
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
    "sema_diag_end",
    "conditional_compilation_unexpected_cfg_name",
    "parse_deprecated_interop_annotation",
    "parse_objc_func_must_be_foreign",
    "sema_objc_mirror_interface_subtype_must_be_annotated",
    "sema_java_impl_prop_must_be_java_compatible",
    "parse_local_mode_disabled",
    "parse_unexpected_modal_type",
    "sema_local_api_disabled",
    "parse_foreign_name_on_arkts_constructor",
    "parse_arkts_rest_param_on_block",
    "parse_arkts_raw_value_on_block",
    "parse_arkts_has_this_on_block",
    "parse_arkts_rest_param_non_foreign_not_supported",
    "parse_raw_value_not_literal",
    "parse_has_this_invalid_argument",
    "parse_rest_param_function_has_named_params",
    "sema_arkts_requires_experimental",
    "sema_arkts_requires_ohos_target",
    "sema_arkts_bridge_pending",
    "sema_arkts_foreign_var_unsupported",
    "sema_arkts_exported_var_unsupported_type",
    "sema_arkts_global_var_not_foreign_func",
    "sema_arkts_global_var_has_params",
    "sema_arkts_global_var_value_invalid",
    "sema_arkts_enum_member",
    "sema_arkts_enum_generic",
    "sema_arkts_enum_super",
    "sema_arkts_enum_non_exhaustive",
    "sema_arkts_enum_payload",
    "sema_arkts_enum_payload_arity",
    "sema_arkts_raw_value_misplaced",
    "sema_arkts_raw_value_payload_ctor",
    "sema_arkts_enum_value_type_mismatch",
    "sema_arkts_foreign_wrapper_unavailable",
    "sema_arkts_foreign_unsupported_signature",
    "sema_arkts_foreign_support_unavailable",
    "sema_arkts_foreign_param_type_unsupported",
    "sema_arkts_foreign_ret_type_unsupported",
    "sema_arkts_foreign_option_invalid",
    "sema_arkts_foreign_option_duplicated",
    "sema_arkts_option_invalid",
    "sema_arkts_option_duplicated",
    "sema_arkts_foreign_module_empty",
    "sema_arkts_foreign_name_empty",
    "sema_arkts_foreign_namespace_empty",
    "sema_arkts_foreign_namespace_invalid",
    "sema_arkts_option_empty",
    "sema_arkts_namespace_invalid",
    "sema_arkts_foreign_rest_type_unsupported",
    "sema_arkts_foreign_named_param_without_default",
    "sema_arkts_foreign_module_path_invalid",
    "sema_arkts_foreign_external_type_deferred",
    "sema_arkts_foreign_class_invalid",
    "sema_arkts_write_only_read",
    "sema_arkts_write_only_placement_invalid",
    "sema_arkts_foreign_interface_invalid",
    "sema_arkts_foreign_interface_impl_invalid",
    "sema_arkts_entry_shape_not_supported",
    "sema_arkts_has_this_not_supported",
    "sema_arkts_entry_name_duplicated",
    "sema_arkts_entry_generated_name_conflict",
    "sema_arkts_option_module_only_foreign",
    "sema_arkts_annotation_placement_invalid",
    "sema_arkts_generic_foreign_unsupported",
    "sema_arkts_foreign_named_param_not_option",
    "sema_arkts_foreign_function_generic",
    "sema_arkts_module_path_invalid",
    "sema_arkts_has_this_placement_invalid",
    "sema_arkts_has_this_global_var_conflict",
    "sema_arkts_has_this_overload_conflict",
    "sema_arkts_has_this_type_unsupported",
    "sema_arkts_decl_cannot_be_extended",
    "sema_arkts_foreign_runtime_unavailable",
    "parse_wasm_js_annotation_syntax",
    "parse_wasm_js_unknown_option",
    "parse_wasm_js_duplicate_option",
    "parse_wasm_js_option_type",
    "parse_wasm_js_empty_option",
    "parse_wasm_js_option_conflict",
    "parse_wasm_js_annotation_placement",
    "parse_wasm_js_requires_target",
    "parse_wasm_js_foreign_definition",
    "parse_wasm_js_invalid_export_name",
    "parse_wasm_js_reserved_export_name",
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
    "macro_expand_invalid_node_replace",
    "macro_ambiguous_match",
    "macro_using_error",
    "can_not_open_macro_library",
    "macro_expect_decl_not_enum_constructor",
    "macro_expect_declaration",
    "macro_expect_enum_constructor",
    "macro_expect_one_enum_constructor",
    "macro_expect_one_expr",
    "macro_unexpect_no_expr",
    "macro_call_map_to_empty_value_token",
    "macro_call_map_info_failed",
    "macro_call_save_file_failed",
    "macro_named_parameter_after_unnamed",
    "macro_unexpected_empty_parameter",
    "macro_assert_parent_context_failed",
    "macro_build_in_unexpect_params",
    "macro_build_in_unexpect_params_attrs",
    "macro_is_deprecated_error",
    "macro_is_deprecated_warning",
    "macro_expand_diag_end",
    "chir_file_might_circular_dependency",
    "chir_sancov_illegal_usage_of_pc_table",
    "chir_sancov_illegal_usage_of_level",
    "interp_cannot_interp_node",
    "const_eval_exception",
    "sema_no_match_prop_accessor_for_call",
    "sema_illegal_copy_type_usage",
    "sema_cfunc_cannot_capture_generic",
    "parse_inline_asm_syntax",
    "sema_inline_asm_requires_unsafe",
    "sema_inline_asm_invalid_operand_type",
    "sema_inline_asm_invalid_register",
    "sema_inline_asm_invalid_option",
    "sema_inline_asm_invalid_template",
    "sema_inline_asm_invalid_operand",
] })
public let RE_DIAG_KIND_STR_SIZE: Int64 = 1064

public func DiagKindRefactorIndex(kind: DiagKindRefactor): Int64 {
    return match (kind) {
        case DiagKindRefactor.chir_diag_begin => 0
        case DiagKindRefactor.chir_used_before_initialization => 1
        case DiagKindRefactor.chir_illegal_usage_of_member => 2
        case DiagKindRefactor.chir_cannot_assign_initialized_let_variable => 3
        case DiagKindRefactor.chir_class_uninitialized_field => 4
        case DiagKindRefactor.chir_illegal_usage_of_super_member => 5
        case DiagKindRefactor.chir_arithmetic_operator_overflow => 6
        case DiagKindRefactor.chir_idx_out_of_bounds => 7
        case DiagKindRefactor.chir_divisor_is_zero => 8
        case DiagKindRefactor.chir_shift_length_overflow => 9
        case DiagKindRefactor.chir_typecast_overflow => 10
        case DiagKindRefactor.chir_step_non_zero_range => 11
        case DiagKindRefactor.chir_dce_unreachable_statement => 12
        case DiagKindRefactor.chir_dce_unreachable_function => 13
        case DiagKindRefactor.chir_dce_unreachable_return => 14
        case DiagKindRefactor.chir_dce_unreachable_if => 15
        case DiagKindRefactor.chir_dce_unreachable => 16
        case DiagKindRefactor.chir_dce_unreachable_expression_hint => 17
        case DiagKindRefactor.chir_dce_unreachable_block_in_expression => 18
        case DiagKindRefactor.chir_dce_unreachable_block => 19
        case DiagKindRefactor.chir_dce_unused_expression => 20
        case DiagKindRefactor.chir_dce_unused_function => 21
        case DiagKindRefactor.chir_dce_unused_function_main => 22
        case DiagKindRefactor.chir_dce_unreachable_expression => 23
        case DiagKindRefactor.chir_dce_unused_variable => 24
        case DiagKindRefactor.chir_dce_unused_operator => 25
        case DiagKindRefactor.chir_unreachable_pattern => 26
        case DiagKindRefactor.chir_eval_support => 27
        case DiagKindRefactor.chir_annotation_not_applicable => 28
        case DiagKindRefactor.chir_diag_end => 29
        case DiagKindRefactor.conditional_compilation_diag_begin => 30
        case DiagKindRefactor.conditional_compilation_not_support_op => 31
        case DiagKindRefactor.conditional_compilation_not_support_this_condition => 32
        case DiagKindRefactor.conditional_compilation_not_support_builtin_value => 33
        case DiagKindRefactor.conditional_compilation_not_support_cjc_version_format => 34
        case DiagKindRefactor.conditional_compilation_invalid_condition_expr => 35
        case DiagKindRefactor.conditional_compilation_not_have_condition_expr => 36
        case DiagKindRefactor.conditional_compilation_invalid_condition_value => 37
        case DiagKindRefactor.conditional_compilation_just_support_block => 38
        case DiagKindRefactor.conditional_compilation_unexpected_after_macro => 39
        case DiagKindRefactor.conditional_compilation_diag_end => 40
        case DiagKindRefactor.driver_diag_begin => 41
        case DiagKindRefactor.no_such_file_or_directory => 42
        case DiagKindRefactor.no_such_directory => 43
        case DiagKindRefactor.not_a_directory => 44
        case DiagKindRefactor.not_a_file => 45
        case DiagKindRefactor.permission_denied => 46
        case DiagKindRefactor.invalid_path => 47
        case DiagKindRefactor.no_such_file_or_directory_of_macro_obj => 48
        case DiagKindRefactor.input_file_overwritten_by_generated_output => 49
        case DiagKindRefactor.bc_file_open_failed => 50
        case DiagKindRefactor.bc_parse_failed => 51
        case DiagKindRefactor.bc_invalid_package_name => 52
        case DiagKindRefactor.driver_warning_no_such_file => 53
        case DiagKindRefactor.driver_warning_no_such_file_or_directory => 54
        case DiagKindRefactor.driver_warning_no_such_directory => 55
        case DiagKindRefactor.driver_warning_not_a_directory => 56
        case DiagKindRefactor.driver_warning_not_a_file => 57
        case DiagKindRefactor.driver_warning_permission_denied => 58
        case DiagKindRefactor.driver_warning_invalid_path => 59
        case DiagKindRefactor.driver_warning_unexpected_file_extension => 60
        case DiagKindRefactor.driver_warning_argument_unused => 61
        case DiagKindRefactor.driver_warning_path_close_to_length_limit => 62
        case DiagKindRefactor.driver_invalid_compile_target => 63
        case DiagKindRefactor.driver_warning_unusable_static => 64
        case DiagKindRefactor.driver_static_std_for_ohos => 65
        case DiagKindRefactor.driver_warning_no_support_static => 66
        case DiagKindRefactor.driver_require_package_directory => 67
        case DiagKindRefactor.driver_require_package_directory_scan_dependency => 68
        case DiagKindRefactor.driver_require_one_package_directory => 69
        case DiagKindRefactor.driver_require_one_package_directory_scan_dependency => 70
        case DiagKindRefactor.driver_source_cjo_empty => 71
        case DiagKindRefactor.driver_not_accept_cjo_inputs_when => 72
        case DiagKindRefactor.driver_source_file_empty => 73
        case DiagKindRefactor.driver_invalid_source_file => 74
        case DiagKindRefactor.driver_invalid_file_or_directory => 75
        case DiagKindRefactor.driver_invalid_binary_file => 76
        case DiagKindRefactor.driver_invalid_unsupport_extension => 77
        case DiagKindRefactor.driver_invalid_require_extension => 78
        case DiagKindRefactor.driver_path_exceeds_length_limit => 79
        case DiagKindRefactor.driver_unsupported_target_cpu => 80
        case DiagKindRefactor.driver_require_common_chir_for_each_common_cjo => 81
        case DiagKindRefactor.driver_require_experimental => 82
        case DiagKindRefactor.driver_static_dystd_conflict => 83
        case DiagKindRefactor.driver_target_lto_unsupported => 84
        case DiagKindRefactor.driver_cfg_value_err => 85
        case DiagKindRefactor.driver_cfg_toml_content_err => 86
        case DiagKindRefactor.dirver_cfg_invaild_identifier => 87
        case DiagKindRefactor.dirver_cfg_same_with_builtin => 88
        case DiagKindRefactor.dirver_cfg_key_repeat => 89
        case DiagKindRefactor.dirver_cfg_not_a_dir => 90
        case DiagKindRefactor.driver_cfg_file_read_failed => 91
        case DiagKindRefactor.driver_cfg_path_ignored => 92
        case DiagKindRefactor.driver_invalid_compile_as_exe => 93
        case DiagKindRefactor.driver_invalid_compile_as_exe_platform => 94
        case DiagKindRefactor.driver_invalid_visible_pkgs => 95
        case DiagKindRefactor.driver_invalid_visible_pkgs_conflict => 96
        case DiagKindRefactor.driver_ineffective_option => 97
        case DiagKindRefactor.driver_useless_option => 98
        case DiagKindRefactor.driver_unsupport_compile_package_with_source_file => 99
        case DiagKindRefactor.driver_unsupport_compile_source_file_with_path => 100
        case DiagKindRefactor.driver_deprecated_option => 101
        case DiagKindRefactor.driver_pgo_both_gen_and_use => 102
        case DiagKindRefactor.driver_ohos_pgo_gen_without_file => 103
        case DiagKindRefactor.driver_pgo_invalid_profile_extension => 104
        case DiagKindRefactor.not_a_valid_plugin => 105
        case DiagKindRefactor.plugin_throws_exception => 106
        case DiagKindRefactor.driver_diag_end => 107
        case DiagKindRefactor.frontend_diag_begin => 108
        case DiagKindRefactor.frontend_failed_to_detect_cangjie_home => 109
        case DiagKindRefactor.frontend_failed_to_detect_cangjie_modules => 110
        case DiagKindRefactor.frontend_invalid_output_path => 111
        case DiagKindRefactor.frontend_diag_end => 112
        case DiagKindRefactor.incremental_compilation_diag_begin => 113
        case DiagKindRefactor.cache_search_error => 114
        case DiagKindRefactor.incremental_compilation_diag_end => 115
        case DiagKindRefactor.lex_diag_begin => 116
        case DiagKindRefactor.lex_unknown_start_of_token => 117
        case DiagKindRefactor.lex_unexpected_digit => 118
        case DiagKindRefactor.lex_cannot_start_with_digit => 119
        case DiagKindRefactor.lex_expected_digit => 120
        case DiagKindRefactor.lex_unexpected_decimal_point => 121
        case DiagKindRefactor.lex_unexpected_exponent_part => 122
        case DiagKindRefactor.lex_expected_exponent_part => 123
        case DiagKindRefactor.lex_expected_identifier_after_dollar => 124
        case DiagKindRefactor.lex_unrecognized_symbol => 125
        case DiagKindRefactor.lex_expected_identifier => 126
        case DiagKindRefactor.lex_expected_back_quote => 127
        case DiagKindRefactor.lex_unterminated_single_line_string => 128
        case DiagKindRefactor.lex_unterminated_multi_line_string => 129
        case DiagKindRefactor.lex_unterminated_interpolation => 130
        case DiagKindRefactor.lex_multiline_string_start_from_newline => 131
        case DiagKindRefactor.lex_unterminated_raw_string => 132
        case DiagKindRefactor.lex_expected_quote_in_raw_string => 133
        case DiagKindRefactor.lex_unrecognized_escape => 134
        case DiagKindRefactor.lex_unterminated_block_comment => 135
        case DiagKindRefactor.lex_expected_left_bracket => 136
        case DiagKindRefactor.lex_expected_right_bracket => 137
        case DiagKindRefactor.lex_expected_right_bracket_or_hexadecimal => 138
        case DiagKindRefactor.lex_expected_character => 139
        case DiagKindRefactor.lex_expected_letter_after_underscore => 140
        case DiagKindRefactor.lex_illegal_integer_suffix => 141
        case DiagKindRefactor.lex_illegal_float_suffix => 142
        case DiagKindRefactor.lex_illegal_non_decimal_float => 143
        case DiagKindRefactor.lex_expected_character_in_char_literal => 144
        case DiagKindRefactor.lex_unterminated_char_literal => 145
        case DiagKindRefactor.lex_characters_overflow => 146
        case DiagKindRefactor.lex_unknown_suffix => 147
        case DiagKindRefactor.lex_illegal_UTF8_encoding_byte => 148
        case DiagKindRefactor.lex_illegal_unicode => 149
        case DiagKindRefactor.lex_unsecure_unicode => 150
        case DiagKindRefactor.lex_illegal_uni_character_literal => 151
        case DiagKindRefactor.lex_too_many_digits => 152
        case DiagKindRefactor.lex_unrecognized_char_in_binary_string => 153
        case DiagKindRefactor.lex_diag_end => 154
        case DiagKindRefactor.module_diag_begin => 155
        case DiagKindRefactor.module_read_file_to_buffer_failed => 156
        case DiagKindRefactor.module_common_part_path_is_required => 157
        case DiagKindRefactor.module_read_file_conflicted => 158
        case DiagKindRefactor.module_version_not_identical => 159
        case DiagKindRefactor.module_open_bcFile_failed => 160
        case DiagKindRefactor.module_loaded_ast_failed => 161
        case DiagKindRefactor.module_loaded_ast_failed_with_version => 162
        case DiagKindRefactor.module_same_name_with_indirect_dependent_pkg => 163
        case DiagKindRefactor.module_common_cjo_no_options => 164
        case DiagKindRefactor.module_common_cjo_debug_mismatch => 165
        case DiagKindRefactor.module_common_cjo_opt_mismatch => 166
        case DiagKindRefactor.module_unsupport_circular_dependencies => 167
        case DiagKindRefactor.module_common_cjo_wrong_package => 168
        case DiagKindRefactor.module_diag_end => 169
        case DiagKindRefactor.import_package_diag_begin => 170
        case DiagKindRefactor.package_unsupport_save => 171
        case DiagKindRefactor.package_unsupported_load => 172
        case DiagKindRefactor.package_invalid_cjo_dependency => 173
        case DiagKindRefactor.package_decl_not_find_in_package => 174
        case DiagKindRefactor.package_search_error => 175
        case DiagKindRefactor.bc_cjo_error => 176
        case DiagKindRefactor.package_import_itself_illegal => 177
        case DiagKindRefactor.package_missed_cjo_main_pkg_part_for_test_pkg => 178
        case DiagKindRefactor.package_multiple_package_declarations => 179
        case DiagKindRefactor.package_name_not_identical_lsp => 180
        case DiagKindRefactor.package_name_inconsistent_with_macro => 181
        case DiagKindRefactor.package_shadowed_import => 182
        case DiagKindRefactor.package_conflict_import => 183
        case DiagKindRefactor.package_cannot_export_macro_package => 184
        case DiagKindRefactor.package_import_inconsistent => 185
        case DiagKindRefactor.package_mocking_support_inconsistency => 186
        case DiagKindRefactor.package_accessibility => 187
        case DiagKindRefactor.package_re_export_package_name => 188
        case DiagKindRefactor.package_root_package_should_be_public => 189
        case DiagKindRefactor.packages_visibility_inconsistent => 190
        case DiagKindRefactor.packages_macro_inconsistent => 191
        case DiagKindRefactor.feature_already_seen_name => 192
        case DiagKindRefactor.feature_null_declaration => 193
        case DiagKindRefactor.feature_different_consistency => 194
        case DiagKindRefactor.feature_is_not_subset_of_child_set => 195
        case DiagKindRefactor.import_package_diag_end => 196
        case DiagKindRefactor.parse_diag_begin => 197
        case DiagKindRefactor.parse_expected_name => 198
        case DiagKindRefactor.parse_unexpected_newline_between_at_and_mc => 199
        case DiagKindRefactor.parse_expect_escape_dollar_token => 200
        case DiagKindRefactor.parse_varray_type_parameter => 201
        case DiagKindRefactor.parse_varray_type_args_mismatch => 202
        case DiagKindRefactor.parse_expect_integer_literal_varray => 203
        case DiagKindRefactor.parse_varray_with_paren => 204
        case DiagKindRefactor.parse_expected_import => 205
        case DiagKindRefactor.parse_expected_right_delimiter => 206
        case DiagKindRefactor.parse_not_allowed_raw_identifier => 207
        case DiagKindRefactor.parse_invalid_return_type => 208
        case DiagKindRefactor.parse_unmatched_right_delimiter => 209
        case DiagKindRefactor.parse_expected_literal => 210
        case DiagKindRefactor.parse_expected_pattern => 211
        case DiagKindRefactor.parse_expected_backarrow_in_let_cond => 212
        case DiagKindRefactor.parse_expected_left_paren_after => 213
        case DiagKindRefactor.parse_expected_left_angle_after => 214
        case DiagKindRefactor.parse_expected_expr_or_decl_in => 215
        case DiagKindRefactor.parse_expected_catch_or_finally_in_try => 216
        case DiagKindRefactor.parse_expected_catch_or_handle_or_finally_in_try => 217
        case DiagKindRefactor.parse_expected_colon_in_catch_pattern => 218
        case DiagKindRefactor.parse_expected_colon_in_effect_pattern => 219
        case DiagKindRefactor.parse_expected_wildcard_or_exception_pattern => 220
        case DiagKindRefactor.parse_expected_wildcard_or_effect_pattern => 221
        case DiagKindRefactor.parse_expected_double_arrow_in_case => 222
        case DiagKindRefactor.parse_selector_or_match_expression_body => 223
        case DiagKindRefactor.parse_expected_left_brace => 224
        case DiagKindRefactor.parse_expected_left_paren => 225
        case DiagKindRefactor.parse_expected_case => 226
        case DiagKindRefactor.parse_unexpected_line_break => 227
        case DiagKindRefactor.parse_expected_paren_or_brace_after_try => 228
        case DiagKindRefactor.parse_expected_assignment => 229
        case DiagKindRefactor.parse_expected_in_forin_expression => 230
        case DiagKindRefactor.parse_expected_while_in_do_while => 231
        case DiagKindRefactor.parse_expected_double_arrow_in_lambda => 232
        case DiagKindRefactor.parse_expected_ccd_in_lambda => 233
        case DiagKindRefactor.parse_expected_character => 234
        case DiagKindRefactor.parse_expected_character_after => 235
        case DiagKindRefactor.parse_importing_by_package_name_is_not_supported => 236
        case DiagKindRefactor.parse_expected_decl => 237
        case DiagKindRefactor.parse_expected_one_of_identifier_or_pattern => 238
        case DiagKindRefactor.parse_expected_get_or_set_in_prop => 239
        case DiagKindRefactor.parse_expected_where_brace => 240
        case DiagKindRefactor.parse_expected_lt_brace => 241
        case DiagKindRefactor.parse_expected_lt_paren => 242
        case DiagKindRefactor.parse_expected_identifier_lp => 243
        case DiagKindRefactor.parse_expected_dot_lparen => 244
        case DiagKindRefactor.parse_expected_arrow_in_func_type => 245
        case DiagKindRefactor.parse_unexpected_colon_in_range => 246
        case DiagKindRefactor.parse_expected_lsquare_after => 247
        case DiagKindRefactor.parse_expected_type_argument => 248
        case DiagKindRefactor.parse_expected_parameter_rp => 249
        case DiagKindRefactor.parse_expected_no_newline_after => 250
        case DiagKindRefactor.parse_expected_if_let_andand => 251
        case DiagKindRefactor.parse_duplicated_item => 252
        case DiagKindRefactor.parse_nl_warning => 253
        case DiagKindRefactor.parse_illegal_function_name => 254
        case DiagKindRefactor.parse_expected_macro_decl_define_in_macro_package => 255
        case DiagKindRefactor.parse_expected_public_before_macro_decl => 256
        case DiagKindRefactor.parse_macro_unexpected_empty_parameter => 257
        case DiagKindRefactor.parse_macro_expected_right_parameter_nums => 258
        case DiagKindRefactor.parse_macro_illegal_param_type => 259
        case DiagKindRefactor.parse_macro_illegal_ret_type => 260
        case DiagKindRefactor.parse_macro_illegal_named_param => 261
        case DiagKindRefactor.parse_macro_define_conflicted_with_builtin => 262
        case DiagKindRefactor.parse_macro_call_illegal_with_builtin => 263
        case DiagKindRefactor.parse_unexpected_declaration_in_scope => 264
        case DiagKindRefactor.parse_const_expected_initializer => 265
        case DiagKindRefactor.parse_unexpected_const_modifier_on_variable => 266
        case DiagKindRefactor.parse_var_must_be_initialized => 267
        case DiagKindRefactor.parse_expected_one_of_type_or_initializer => 268
        case DiagKindRefactor.parse_expected_type_or_init_in_pattern => 269
        case DiagKindRefactor.parse_named_parameter_after_unnamed => 270
        case DiagKindRefactor.parse_member_parameter_after_regular => 271
        case DiagKindRefactor.parse_decl_cannot_inherit_their_self => 272
        case DiagKindRefactor.parse_intrinsic_function_must_be_toplevel => 273
        case DiagKindRefactor.parse_intrinsic_function_cannot_have_body => 274
        case DiagKindRefactor.parse_abstract_func_must_have_return_type => 275
        case DiagKindRefactor.parse_duplicated_get_or_set => 276
        case DiagKindRefactor.parse_unknown_enum_constructor => 277
        case DiagKindRefactor.parse_getter_setter_cannot_be_generic => 278
        case DiagKindRefactor.parse_unexpected_where => 279
        case DiagKindRefactor.parse_setter_must_contain_one_parameter => 280
        case DiagKindRefactor.parse_setter_can_only_accept_one_parameter => 281
        case DiagKindRefactor.parse_duplicated_intrinsic_function => 282
        case DiagKindRefactor.parse_missing_body => 283
        case DiagKindRefactor.parse_invalid_super_declaration => 284
        case DiagKindRefactor.parse_static_init_can_not_accept_any_parameter => 285
        case DiagKindRefactor.parse_finalizer_can_not_accept_any_parameter => 286
        case DiagKindRefactor.parse_invalid_quote_dollar_expr => 287
        case DiagKindRefactor.parse_unexpected_lambda_expr_in_toplevel => 288
        case DiagKindRefactor.parse_trailing_closure_only_follow_name => 289
        case DiagKindRefactor.parse_invalid_left_hand_expr => 290
        case DiagKindRefactor.parse_chained_none_associative => 291
        case DiagKindRefactor.parse_duplicated_step_op => 292
        case DiagKindRefactor.parse_invalid_step_op => 293
        case DiagKindRefactor.parse_expected_expression => 294
        case DiagKindRefactor.parse_invalid_incre_expr => 295
        case DiagKindRefactor.parse_unrecognized_token_after_macro_node => 296
        case DiagKindRefactor.parse_expected_operator_or_end => 297
        case DiagKindRefactor.parse_cannot_have_assi_in_init => 298
        case DiagKindRefactor.parse_case_body_cannot_be_empty => 299
        case DiagKindRefactor.parse_redefined_resource_name => 300
        case DiagKindRefactor.parse_newline_not_allowed_between_spawn_and_argument => 301
        case DiagKindRefactor.parse_expected_no_arguments_in_spawn => 302
        case DiagKindRefactor.parse_invalid_overloaded_operator => 303
        case DiagKindRefactor.parse_empty_string_interpolation => 304
        case DiagKindRefactor.parse_invalid_unicode_scalar => 305
        case DiagKindRefactor.parse_wildcard_can_not_be_used_as_member_name => 306
        case DiagKindRefactor.parse_unexpected_expected_found => 307
        case DiagKindRefactor.parse_cannot_operator_a_tuple => 308
        case DiagKindRefactor.parse_expected_parentheses => 309
        case DiagKindRefactor.parse_this_type_not_allow => 310
        case DiagKindRefactor.parse_unexpected_tuple_decl_type => 311
        case DiagKindRefactor.parse_expected_type => 312
        case DiagKindRefactor.parse_newline_not_allowed_between_quest_and_type => 313
        case DiagKindRefactor.parse_redundant_arrow_after_func_type => 314
        case DiagKindRefactor.parse_all_parameters_must_be_named => 315
        case DiagKindRefactor.parse_only_tuple_and_func_type_allow_type_parameter_name => 316
        case DiagKindRefactor.parse_illegal_declaration_pattern => 317
        case DiagKindRefactor.parse_illegal_or_pattern => 318
        case DiagKindRefactor.parse_tuple_pattern_expected_more_field => 319
        case DiagKindRefactor.parse_type_pattern_in_let_cond => 320
        case DiagKindRefactor.parse_expected_macro_decl_in_macro_package => 321
        case DiagKindRefactor.parse_package_as_all => 322
        case DiagKindRefactor.parse_package_name_length_overflow => 323
        case DiagKindRefactor.parse_package_name_has_backtick => 324
        case DiagKindRefactor.parse_illegal_macro_expand_input_args => 325
        case DiagKindRefactor.parse_illegal_macro_expand_attr_args => 326
        case DiagKindRefactor.parse_illegal_macro_expand_input_args_without_paren => 327
        case DiagKindRefactor.parse_illegal_macro_expand_input_without_paren_in_paramlist => 328
        case DiagKindRefactor.parse_ifavailable_arg_no_name => 329
        case DiagKindRefactor.parse_ifavailable_not_lambda => 330
        case DiagKindRefactor.parse_unexpected_anno_on => 331
        case DiagKindRefactor.parse_unexpected_overflow_annotation => 332
        case DiagKindRefactor.parse_unrecognized_expression_in_when => 333
        case DiagKindRefactor.parse_unrecognized_attr_in_anno => 334
        case DiagKindRefactor.parse_empty_attribute => 335
        case DiagKindRefactor.parse_duplicated_attr_value => 336
        case DiagKindRefactor.parse_unsafe_will_be_ignored => 337
        case DiagKindRefactor.parse_duplicated_annotation => 338
        case DiagKindRefactor.parse_conflict_annotation => 339
        case DiagKindRefactor.parse_fail_expected_annotation => 340
        case DiagKindRefactor.parse_common_function_must_have_return_type => 341
        case DiagKindRefactor.parse_specific_function_must_have_return_type => 342
        case DiagKindRefactor.parse_specific_function_parameter_cannot_have_default_value => 343
        case DiagKindRefactor.parse_specific_member_must_have_implementation => 344
        case DiagKindRefactor.parse_expected_type_with_cjmp_var => 345
        case DiagKindRefactor.parse_cjmp_outdecl_miss_match => 346
        case DiagKindRefactor.parse_cjmp_static_init => 347
        case DiagKindRefactor.parse_unexpected_cjmp_decl => 348
        case DiagKindRefactor.parse_cjmp_generic_decl => 349
        case DiagKindRefactor.parse_cjmp_pattern_decl => 350
        case DiagKindRefactor.parse_cjmp_in_common_ctor_required => 351
        case DiagKindRefactor.parse_explicitly_abstract_only_for_cjmp_abstract_class => 352
        case DiagKindRefactor.parse_illegal_modifier_in_scope => 353
        case DiagKindRefactor.parse_conflict_modifier => 354
        case DiagKindRefactor.parse_expected_no_modifier => 355
        case DiagKindRefactor.parse_duplicate_modifier => 356
        case DiagKindRefactor.parse_duplicate_type_parameter_name => 357
        case DiagKindRefactor.parse_unexpected_type_in => 358
        case DiagKindRefactor.parse_redundant_modifier => 359
        case DiagKindRefactor.parse_variable_length_parameter_can_not_be_first => 360
        case DiagKindRefactor.parse_variable_length_parameter_must_in_the_end => 361
        case DiagKindRefactor.parse_variable_length_parameter_only_in_the_foreign_function => 362
        case DiagKindRefactor.parse_foreign_func_should_not_be_generic => 363
        case DiagKindRefactor.parse_foreign_func_must_declare_return_type => 364
        case DiagKindRefactor.parse_foreign_function_with_body => 365
        case DiagKindRefactor.parse_expected_static_for_const_member_var => 366
        case DiagKindRefactor.parse_deprecated_wrong_argument => 367
        case DiagKindRefactor.parse_deprecated_argument_duplication => 368
        case DiagKindRefactor.parse_deprecated_arguments_must_be_lit_const_expr => 369
        case DiagKindRefactor.parse_deprecated_empty_string_argument => 370
        case DiagKindRefactor.parse_deprecated_unknown_argument => 371
        case DiagKindRefactor.parse_deprecated_invalid_target => 372
        case DiagKindRefactor.parse_annotation_max_one_argument => 373
        case DiagKindRefactor.parse_annotation_one_argument => 374
        case DiagKindRefactor.parse_annotation_no_arguments => 375
        case DiagKindRefactor.parse_foreign_name_on_ffi_decl_member => 376
        case DiagKindRefactor.parse_java_mirror_function_cannot_have_body => 377
        case DiagKindRefactor.parse_java_mirror_function_must_have_return_type => 378
        case DiagKindRefactor.parse_java_mirror_prop_is_forbidden => 379
        case DiagKindRefactor.parse_java_mirror_decl_cannot_have_primary_ctor => 380
        case DiagKindRefactor.parse_java_mirror_constructor_cannot_have_body => 381
        case DiagKindRefactor.parse_java_mirror_cannot_have_private_member => 382
        case DiagKindRefactor.parse_java_mirror_cannot_have_static_init => 383
        case DiagKindRefactor.parse_java_mirror_cannot_have_finalizer => 384
        case DiagKindRefactor.parse_java_mirror_cannot_have_const_member => 385
        case DiagKindRefactor.parse_java_mirror_cannot_be_sealed => 386
        case DiagKindRefactor.parse_java_mirror_cannot_be_common_specific => 387
        case DiagKindRefactor.parse_java_impl_cannot_be_generic => 388
        case DiagKindRefactor.parse_java_impl_cannot_be_abstract => 389
        case DiagKindRefactor.parse_java_impl_cannot_be_sealed => 390
        case DiagKindRefactor.parse_java_impl_cannot_be_common_specific => 391
        case DiagKindRefactor.parse_java_impl_cannot_have_static_init => 392
        case DiagKindRefactor.parse_java_impl_cannot_be_open => 393
        case DiagKindRefactor.parse_java_impl_cannot_be_interface => 394
        case DiagKindRefactor.parse_objc_mirror_cannot_have_primary_ctor => 395
        case DiagKindRefactor.parse_objc_mirror_ctor_cannot_have_body => 396
        case DiagKindRefactor.parse_objc_mirror_method_cannot_have_body => 397
        case DiagKindRefactor.parse_objc_mirror_method_must_have_return_type => 398
        case DiagKindRefactor.parse_objc_mirror_cannot_be_sealed => 399
        case DiagKindRefactor.parse_objc_mirror_cannot_be_common_specific => 400
        case DiagKindRefactor.parse_objc_mirror_cannot_have_private_member => 401
        case DiagKindRefactor.parse_objc_mirror_cannot_have_static_init => 402
        case DiagKindRefactor.parse_objc_mirror_cannot_have_finalizer => 403
        case DiagKindRefactor.parse_objc_mirror_cannot_have_const_member => 404
        case DiagKindRefactor.parse_objc_impl_cannot_be_common_specific => 405
        case DiagKindRefactor.parse_objc_impl_cannot_be_generic => 406
        case DiagKindRefactor.parse_objc_impl_cannot_be_abstract => 407
        case DiagKindRefactor.parse_objc_impl_cannot_be_sealed => 408
        case DiagKindRefactor.parse_objc_impl_cannot_have_static_init => 409
        case DiagKindRefactor.parse_objc_impl_cannot_be_open => 410
        case DiagKindRefactor.parse_objc_impl_cannot_be_interface => 411
        case DiagKindRefactor.parse_objc_mirror_field_cannot_have_initializer => 412
        case DiagKindRefactor.parse_objc_mirror_field_cannot_be_static => 413
        case DiagKindRefactor.parse_objc_mirror_prop_cannot_have_getter => 414
        case DiagKindRefactor.parse_objc_mirror_prop_cannot_have_setter => 415
        case DiagKindRefactor.parse_objc_mirror_func_cannot_be_foreign => 416
        case DiagKindRefactor.parse_objc_mirror_func_cannot_be_c => 417
        case DiagKindRefactor.parse_objc_mirror_func_cannot_be_generic => 418
        case DiagKindRefactor.parse_objc_mirror_func_cannot_have_body => 419
        case DiagKindRefactor.parse_objc_mirror_func_must_have_explicit_type => 420
        case DiagKindRefactor.parse_objc_mirror_func_cannot_be_const => 421
        case DiagKindRefactor.parse_objc_mirror_func_must_be_top_level => 422
        case DiagKindRefactor.parse_objc_init_method_must_be_static => 423
        case DiagKindRefactor.parse_objc_init_method_must_be_in_mirror_class => 424
        case DiagKindRefactor.parse_objc_optional_method_must_be_in_mirror_class => 425
        case DiagKindRefactor.parse_objc_interop_not_supported => 426
        case DiagKindRefactor.parse_diag_error => 427
        case DiagKindRefactor.parse_diag_warning => 428
        case DiagKindRefactor.parse_diag_end => 429
        case DiagKindRefactor.parse_query_diag_begin => 430
        case DiagKindRefactor.parse_query_expected_position_compare_operator => 431
        case DiagKindRefactor.parse_query_expected_hash_id_compare_operator => 432
        case DiagKindRefactor.parse_query_invalid_query_value => 433
        case DiagKindRefactor.parse_query_expected_query_symbol => 434
        case DiagKindRefactor.parse_query_expected_logic_symbol => 435
        case DiagKindRefactor.parse_query_position_illegal_file_id => 436
        case DiagKindRefactor.parse_query_position_illegal_line_num => 437
        case DiagKindRefactor.parse_query_position_illegal_column_num => 438
        case DiagKindRefactor.parse_query_position_comma_required => 439
        case DiagKindRefactor.parse_query_hashid_illegal_file_hash => 440
        case DiagKindRefactor.parse_query_hashid_illegal_fieldid => 441
        case DiagKindRefactor.searcher_past_the_end_of_array => 442
        case DiagKindRefactor.searcher_empty_number => 443
        case DiagKindRefactor.searcher_invalid_number => 444
        case DiagKindRefactor.searcher_invalid_scope_name => 445
        case DiagKindRefactor.parse_query_diag_end => 446
        case DiagKindRefactor.sema_diag_begin => 447
        case DiagKindRefactor.sema_invalid_node_after_check => 448
        case DiagKindRefactor.sema_unable_to_infer_decl => 449
        case DiagKindRefactor.sema_mismatched_types => 450
        case DiagKindRefactor.sema_mismatched_types_multiple_assign => 451
        case DiagKindRefactor.sema_mismatched_types_because => 452
        case DiagKindRefactor.sema_ambiguous_use => 453
        case DiagKindRefactor.sema_undeclared_identifier => 454
        case DiagKindRefactor.sema_undefined_variable => 455
        case DiagKindRefactor.sema_redefinition => 456
        case DiagKindRefactor.sema_conflict_with_sub_package => 457
        case DiagKindRefactor.sema_core_object_not_found_when_no_prelude => 458
        case DiagKindRefactor.sema_accessibility_with_main_hint => 459
        case DiagKindRefactor.sema_accessibility => 460
        case DiagKindRefactor.sema_param_miss_match => 461
        case DiagKindRefactor.sema_unable_to_infer_return_type => 462
        case DiagKindRefactor.sema_unable_to_infer_generic_func => 463
        case DiagKindRefactor.sema_invalid_called_object => 464
        case DiagKindRefactor.sema_invalid_return => 465
        case DiagKindRefactor.sema_invalid_return_in_static_init => 466
        case DiagKindRefactor.sema_wrong_number_of_arguments => 467
        case DiagKindRefactor.sema_unordered_arguments => 468
        case DiagKindRefactor.sema_param_named_mismatched => 469
        case DiagKindRefactor.sema_need_named_argument => 470
        case DiagKindRefactor.sema_invalid_subscript_assign_parameter => 471
        case DiagKindRefactor.sema_invalid_subscript_assign_parameter_num => 472
        case DiagKindRefactor.sema_invalid_subscript_assign_return => 473
        case DiagKindRefactor.sema_overload_conflicts => 474
        case DiagKindRefactor.sema_static_function_overload_conflicts => 475
        case DiagKindRefactor.sema_use_mutable_func_alone => 476
        case DiagKindRefactor.sema_func_can_only_be_called => 477
        case DiagKindRefactor.sema_ambiguous_match_primitive_extend => 478
        case DiagKindRefactor.sema_immutable_access_mutable_func => 479
        case DiagKindRefactor.sema_recursive_constructor_call => 480
        case DiagKindRefactor.sema_cannot_have_default_param => 481
        case DiagKindRefactor.sema_trailing_lambda_cannot_used_for_non_function => 482
        case DiagKindRefactor.sema_unable_to_infer_expr => 483
        case DiagKindRefactor.sema_exceed_num_value_range => 484
        case DiagKindRefactor.sema_exceed_float_literal_range => 485
        case DiagKindRefactor.sema_float_literal_too_large => 486
        case DiagKindRefactor.sema_float_literal_too_small => 487
        case DiagKindRefactor.sema_invalid_unary_expr => 488
        case DiagKindRefactor.sema_invalid_unary_expr_with_target => 489
        case DiagKindRefactor.sema_invalid_binary_expr => 490
        case DiagKindRefactor.sema_invalid_subscript_expr => 491
        case DiagKindRefactor.sema_cannot_assign_to_subscript => 492
        case DiagKindRefactor.sema_not_member_of => 493
        case DiagKindRefactor.sema_member_not_imported => 494
        case DiagKindRefactor.sema_cannot_assign_to_immutable => 495
        case DiagKindRefactor.sema_unqualified_left_value_assigned => 496
        case DiagKindRefactor.sema_not_found_from_generic_upper_bounds => 497
        case DiagKindRefactor.sema_different_or_pattern => 498
        case DiagKindRefactor.sema_var_in_or_pattern => 499
        case DiagKindRefactor.sema_var_in_or_condition => 500
        case DiagKindRefactor.sema_nonexhuastive_patterns => 501
        case DiagKindRefactor.sema_unreachable_pattern => 502
        case DiagKindRefactor.sema_lambdaExpr_must_have_type_annotation => 503
        case DiagKindRefactor.sema_use_func_capture_var_alone => 504
        case DiagKindRefactor.sema_enum_constructor_with_param_must_have_args => 505
        case DiagKindRefactor.sema_optional_chain_non_optional => 506
        case DiagKindRefactor.sema_capture_before_initialization => 507
        case DiagKindRefactor.sema_interpolation_in_const_pattern => 508
        case DiagKindRefactor.sema_cannot_ref_to_pkg_name => 509
        case DiagKindRefactor.sema_use_expr_without_import => 510
        case DiagKindRefactor.sema_generic_func_without_type_arg => 511
        case DiagKindRefactor.sema_generic_type_inconsistent => 512
        case DiagKindRefactor.sema_generic_argument_no_match => 513
        case DiagKindRefactor.sema_generic_constraint_not_looser => 514
        case DiagKindRefactor.sema_generic_instantiation_causes_ambiguous_functions => 515
        case DiagKindRefactor.sema_multiple_class_upperbounds => 516
        case DiagKindRefactor.sema_generic_param_exist_in_class_irrelevant_upperbound_recursively => 517
        case DiagKindRefactor.sema_generic_param_directly_recursive => 518
        case DiagKindRefactor.sema_upper_bound_must_be_class_or_interface => 519
        case DiagKindRefactor.sema_inherit_member_kind_inconsistent => 520
        case DiagKindRefactor.sema_inherit_super_member_kind_inconsistent => 521
        case DiagKindRefactor.sema_inherit_member_type_inconsistent => 522
        case DiagKindRefactor.sema_inherit_abstract_class_static_unimplement_func => 523
        case DiagKindRefactor.sema_cannot_override => 524
        case DiagKindRefactor.sema_invalid_member_visibility_in_class => 525
        case DiagKindRefactor.sema_weak_visibility => 526
        case DiagKindRefactor.sema_cannot_inherit_sealed => 527
        case DiagKindRefactor.sema_inherit_thread_context_invalid => 528
        case DiagKindRefactor.sema_inherit_thread_context_not_open => 529
        case DiagKindRefactor.sema_inherit_not_return_this => 530
        case DiagKindRefactor.sema_return_type_incompatible => 531
        case DiagKindRefactor.sema_spawn_arg_invalid => 532
        case DiagKindRefactor.sema_spawn_arg_no_effect => 533
        case DiagKindRefactor.sema_spawn_capture_var => 534
        case DiagKindRefactor.sema_interface_call_with_unimplemented_call => 535
        case DiagKindRefactor.sema_type_uninitialized_static_field => 536
        case DiagKindRefactor.sema_instance_func_cannot_be_used_in_finalizer => 537
        case DiagKindRefactor.sema_no_non_param_constructor_in_super_class => 538
        case DiagKindRefactor.sema_non_abstract_class_cannot_be_sealed => 539
        case DiagKindRefactor.sema_static_variable_use_generic_parameter => 540
        case DiagKindRefactor.sema_cstruct_cannot_impl_interfaces => 541
        case DiagKindRefactor.sema_class_need_abstract_modifier_or_func_need_impl => 542
        case DiagKindRefactor.sema_need_member_implementation => 543
        case DiagKindRefactor.sema_export_same_private_decl => 544
        case DiagKindRefactor.sema_extend_function_cannot_overridden => 545
        case DiagKindRefactor.sema_extend_member_cannot_shadow => 546
        case DiagKindRefactor.sema_illegal_extended_type => 547
        case DiagKindRefactor.sema_extend_generic_must_be_used => 548
        case DiagKindRefactor.sema_extend_duplicate_interface => 549
        case DiagKindRefactor.sema_extend_not_interface => 550
        case DiagKindRefactor.sema_extend_illegal_member => 551
        case DiagKindRefactor.sema_extend_use_super => 552
        case DiagKindRefactor.sema_type_cannot_extend_imported_interface => 553
        case DiagKindRefactor.sema_c_type_cannot_extend_interface => 554
        case DiagKindRefactor.sema_immutable_type_extend_assignment_index_operator => 555
        case DiagKindRefactor.sema_immutable_type_illegal_property => 556
        case DiagKindRefactor.sema_interface_is_not_extendable => 557
        case DiagKindRefactor.sema_invalid_mut_modifier_extend_of_struct => 558
        case DiagKindRefactor.sema_extend_check_sequence_cannot_decide => 559
        case DiagKindRefactor.sema_export_extend_depend_non_export_extend => 560
        case DiagKindRefactor.sema_property_must_have_accessors => 561
        case DiagKindRefactor.sema_immutable_property_with_setter => 562
        case DiagKindRefactor.sema_property_have_same_declaration_in_inherit_mut => 563
        case DiagKindRefactor.sema_property_have_same_declaration_in_inherit_immut => 564
        case DiagKindRefactor.sema_property_must_implement_both => 565
        case DiagKindRefactor.sema_expect_const => 566
        case DiagKindRefactor.sema_cannot_define_var_in_const_funciton => 567
        case DiagKindRefactor.sema_no_const_init => 568
        case DiagKindRefactor.sema_class_const_init_with_var => 569
        case DiagKindRefactor.sema_annotation_no_const_init => 570
        case DiagKindRefactor.sema_annotation_arg_target => 571
        case DiagKindRefactor.sema_annotation_arg_target_array_lit => 572
        case DiagKindRefactor.sema_annotation_non_public => 573
        case DiagKindRefactor.sema_annotation_custom_place => 574
        case DiagKindRefactor.sema_inout_modify_cstring_or_zerosized => 575
        case DiagKindRefactor.sema_inout_modify_non_ctype => 576
        case DiagKindRefactor.sema_inout_must_be_var_variable => 577
        case DiagKindRefactor.sema_inout_modify_heap_variable => 578
        case DiagKindRefactor.sema_inout_can_only_used_in_cfunc_calling => 579
        case DiagKindRefactor.sema_inout_mismatch => 580
        case DiagKindRefactor.sema_annotation_error_arg_num => 581
        case DiagKindRefactor.sema_annotation_error_arg_range => 582
        case DiagKindRefactor.sema_annotation_error_object => 583
        case DiagKindRefactor.sema_java_incorrect_use_between_types => 584
        case DiagKindRefactor.sema_java_non_jtype => 585
        case DiagKindRefactor.sema_java_invalid_unit => 586
        case DiagKindRefactor.sema_java_app_inherit_ext => 587
        case DiagKindRefactor.sema_java_unsupported_decl => 588
        case DiagKindRefactor.sema_missing_java_interop_annotation => 589
        case DiagKindRefactor.sema_generic_static_access => 590
        case DiagKindRefactor.sema_primitive_type_as_generics_arg => 591
        case DiagKindRefactor.sema_meet_constraint_indirectly => 592
        case DiagKindRefactor.sema_static_member_in_interface_must_has_body => 593
        case DiagKindRefactor.sema_extend_a_java_type => 594
        case DiagKindRefactor.sema_generic_upper_bounds_must_be_java_in_java => 595
        case DiagKindRefactor.sema_define_java_annotation => 596
        case DiagKindRefactor.sema_invalid_use_of_java_annotation => 597
        case DiagKindRefactor.sema_invalid_use_of_annotation_jffi => 598
        case DiagKindRefactor.sema_annotation_not_applicable_jffi => 599
        case DiagKindRefactor.sema_cannot_use_annotation_jffi => 600
        case DiagKindRefactor.sema_shadow_cannot_in_type_args => 601
        case DiagKindRefactor.sema_unsupported_type_argument_in_java_interop => 602
        case DiagKindRefactor.sema_varray_size_match => 603
        case DiagKindRefactor.sema_varray_args_number_mismatch => 604
        case DiagKindRefactor.sema_varray_subscript_num => 605
        case DiagKindRefactor.sema_varray_in_cfunc => 606
        case DiagKindRefactor.sema_varray_arg_type_with_reftype => 607
        case DiagKindRefactor.sema_only_cfunc_can_use_annotation => 608
        case DiagKindRefactor.sema_annotation_calling_conv_not_support => 609
        case DiagKindRefactor.sema_annotation_invalid_args_type => 610
        case DiagKindRefactor.sema_illegal_scope_use_of_annotation => 611
        case DiagKindRefactor.sema_invalid_cfunc_return_type => 612
        case DiagKindRefactor.sema_mock_disabled => 613
        case DiagKindRefactor.sema_mock_not_in_test_mode => 614
        case DiagKindRefactor.sema_mock_unsupported_type => 615
        case DiagKindRefactor.sema_mock_wrong_static_decl => 616
        case DiagKindRefactor.sema_mock_doesnt_support_mocking => 617
        case DiagKindRefactor.sema_mock_frozen_unsupported => 618
        case DiagKindRefactor.sema_mock_frozen_required => 619
        case DiagKindRefactor.sema_command_handle_type_error => 620
        case DiagKindRefactor.sema_resumption_handle_type_error => 621
        case DiagKindRefactor.sema_resumption_incorrect_return_type => 622
        case DiagKindRefactor.sema_command_resumption_mismatch => 623
        case DiagKindRefactor.sema_implicit_resume_outside_handler => 624
        case DiagKindRefactor.sema_resume_no_with => 625
        case DiagKindRefactor.sema_resume_wrong_resumption_type => 626
        case DiagKindRefactor.sema_mismatching_handle_block => 627
        case DiagKindRefactor.sema_return_in_try_handle_block => 628
        case DiagKindRefactor.sema_try_handle_capture_var => 629
        case DiagKindRefactor.sema_command_incompatible_type => 630
        case DiagKindRefactor.sema_resume_throwing_mismatch_type => 631
        case DiagKindRefactor.sema_useless_command_type => 632
        case DiagKindRefactor.sema_deprecated_error => 633
        case DiagKindRefactor.sema_deprecated_warning => 634
        case DiagKindRefactor.sema_deprecation_weakening => 635
        case DiagKindRefactor.sema_deprecation_override_error => 636
        case DiagKindRefactor.sema_deprecation_override_warning => 637
        case DiagKindRefactor.sema_deprecation_redef_error => 638
        case DiagKindRefactor.sema_deprecation_redef_warning => 639
        case DiagKindRefactor.sema_common_open_class_no_init => 640
        case DiagKindRefactor.sema_multiple_common_implementations => 641
        case DiagKindRefactor.sema_common_direct_extension_has_duplicate_private_members => 642
        case DiagKindRefactor.sema_common_direct_extension_has_common_private_members => 643
        case DiagKindRefactor.sema_not_matched => 644
        case DiagKindRefactor.sema_specific_var_not_match_let => 645
        case DiagKindRefactor.sema_specific_init_common_primary_constructor => 646
        case DiagKindRefactor.specific_has_different_kind => 647
        case DiagKindRefactor.sema_specific_primary_unmatched_var_decl => 648
        case DiagKindRefactor.common_non_exaustive_platfrom_exaustive_mismatch => 649
        case DiagKindRefactor.sema_specific_has_different_type => 650
        case DiagKindRefactor.sema_specific_member_must_have_implementation => 651
        case DiagKindRefactor.sema_specific_has_different_modifier => 652
        case DiagKindRefactor.sema_specific_has_different_annotation => 653
        case DiagKindRefactor.sema_specific_has_deprecated_annotation => 654
        case DiagKindRefactor.sema_cjmp_parameter_default_value_both_sides => 655
        case DiagKindRefactor.sema_specific_has_different_parameter => 656
        case DiagKindRefactor.sema_specific_has_different_super_type => 657
        case DiagKindRefactor.sema_specific_has_duplicate_extensions => 658
        case DiagKindRefactor.sema_common_package_has_main => 659
        case DiagKindRefactor.sema_common_static_let_cant_be_initialized_in_static_init => 660
        case DiagKindRefactor.sema_common_assign_to_common_immutable_in_ctor => 661
        case DiagKindRefactor.sema_cjmp_abstract_class_member_has_no_explicit_modifier => 662
        case DiagKindRefactor.sema_explicitly_abstract_can_not_have_body => 663
        case DiagKindRefactor.sema_explicitly_abstract_only_for_cjmp_abstract_class => 664
        case DiagKindRefactor.sema_open_abstract_specific_can_not_replace_open_common => 665
        case DiagKindRefactor.sema_cjmp_non_specific_abstract_member_in_specific_class => 666
        case DiagKindRefactor.sema_common_generic_frozen_not_supported => 667
        case DiagKindRefactor.sema_common_generic_rename_not_supported => 668
        case DiagKindRefactor.sema_common_specific_annotation_not_allowed => 669
        case DiagKindRefactor.sema_java_mirror_ctor_arg_must_be_java_mirror => 670
        case DiagKindRefactor.sema_java_mirror_method_arg_must_be_java_mirror => 671
        case DiagKindRefactor.sema_java_mirror_method_ret_unsupported => 672
        case DiagKindRefactor.sema_java_mirror_prop_must_be_java_mirror => 673
        case DiagKindRefactor.sema_java_mirror_subtype_must_be_annotated => 674
        case DiagKindRefactor.sema_java_mirror_cannot_inherit_pure_cangjie_type => 675
        case DiagKindRefactor.sema_java_impl_cannot_inherit_pure_cangjie_type => 676
        case DiagKindRefactor.sema_java_mirror_subtype_anno_must_inherit_mirror => 677
        case DiagKindRefactor.sema_java_mirror_cannot_be_extended_with_interface => 678
        case DiagKindRefactor.sema_java_impl_cannot_be_extended_with_interface => 679
        case DiagKindRefactor.sema_java_impl_redefinition => 680
        case DiagKindRefactor.sema_java_mirror_interoplib_must_be_imported => 681
        case DiagKindRefactor.sema_java_interop_not_supported => 682
        case DiagKindRefactor.sema_extend_ref_target_cannot_be_java_impl => 683
        case DiagKindRefactor.sema_generic_parameter_of_java_type => 684
        case DiagKindRefactor.sema_java_interoplib_version_too_old => 685
        case DiagKindRefactor.sema_java_interoplib_version_mismatch => 686
        case DiagKindRefactor.sema_java_has_default_annotation_args => 687
        case DiagKindRefactor.sema_java_has_default_annotation_is_in_wrong_place => 688
        case DiagKindRefactor.sema_java_has_default_conflict_with_static => 689
        case DiagKindRefactor.sema_objc_interop_ctor_param_must_be_objc_compatible => 690
        case DiagKindRefactor.sema_objc_interop_method_param_must_be_objc_compatible => 691
        case DiagKindRefactor.sema_objc_interop_method_ret_must_be_objc_compatible => 692
        case DiagKindRefactor.sema_objc_interop_prop_must_be_objc_compatible => 693
        case DiagKindRefactor.sema_objc_interop_field_must_be_objc_compatible => 694
        case DiagKindRefactor.sema_objc_mirror_decl_cannot_inherit => 695
        case DiagKindRefactor.sema_objc_mirror_subtype_cannot_multiple_inherit => 696
        case DiagKindRefactor.sema_objc_mirror_subtype_must_be_annotated => 697
        case DiagKindRefactor.sema_objc_mirror_subtype_must_inherit_mirror => 698
        case DiagKindRefactor.sema_objc_mirror_must_inherit_mirror => 699
        case DiagKindRefactor.sema_objc_mirror_interoplib_must_be_imported => 700
        case DiagKindRefactor.sema_objc_interop_not_supported => 701
        case DiagKindRefactor.sema_objc_pointer_argument_must_be_objc_compatible => 702
        case DiagKindRefactor.sema_objc_interop_toplevel_param_must_be_objc_compatible => 703
        case DiagKindRefactor.sema_objc_interop_toplevel_ret_must_be_objc_compatible => 704
        case DiagKindRefactor.sema_objc_method_must_have_foreign_name => 705
        case DiagKindRefactor.sema_objc_ctor_must_have_foreign_name => 706
        case DiagKindRefactor.sema_objc_func_argument_must_be_objc_compatible => 707
        case DiagKindRefactor.sema_objc_func_call_property_can_only_be_called => 708
        case DiagKindRefactor.sema_objc_impl_must_have_objc_mirror_super_class => 709
        case DiagKindRefactor.sema_objc_setter_name_on_immutable_prop => 710
        case DiagKindRefactor.sema_foreign_name_appeared_in_child => 711
        case DiagKindRefactor.sema_foreign_name_conflicting_annotation => 712
        case DiagKindRefactor.sema_foreign_name_conflicting_derived_annotation => 713
        case DiagKindRefactor.sema_ifavailable_arg_no_name => 714
        case DiagKindRefactor.sema_ifavailable_arg_not_literal => 715
        case DiagKindRefactor.sema_ifavailable_unknow_arg_name => 716
        case DiagKindRefactor.sema_apilevel_multi_anno => 717
        case DiagKindRefactor.sema_apilevel_missing_arg => 718
        case DiagKindRefactor.sema_apilevel_invalid_version_format => 719
        case DiagKindRefactor.sema_only_literal_support => 720
        case DiagKindRefactor.sema_apilevel_ref_higher => 721
        case DiagKindRefactor.sema_apilevel_syscap_warning => 722
        case DiagKindRefactor.sema_apilevel_syscap_error => 723
        case DiagKindRefactor.sema_apilevel_multi_diff_syscap => 724
        case DiagKindRefactor.sema_apilevel_integer_form_unsupported => 725
        case DiagKindRefactor.sema_ifavailable_level_limit => 726
        case DiagKindRefactor.sema_hide_multi_annotation => 727
        case DiagKindRefactor.sema_hide_at_func_param => 728
        case DiagKindRefactor.sema_hide_missing_hide => 729
        case DiagKindRefactor.sema_hide_compile_time_invisible => 730
        case DiagKindRefactor.sema_hide_diff_param => 731
        case DiagKindRefactor.sema_hide_must_at_end => 732
        case DiagKindRefactor.sema_unused_import => 733
        case DiagKindRefactor.sema_empty_arrayLit_type_undefined => 734
        case DiagKindRefactor.sema_array_size_type_error => 735
        case DiagKindRefactor.sema_array_expression_param_type_error => 736
        case DiagKindRefactor.sema_array_expression_type_error => 737
        case DiagKindRefactor.sema_array_single_element_type_error => 738
        case DiagKindRefactor.sema_array_element_type_error => 739
        case DiagKindRefactor.sema_array_too_much_argument => 740
        case DiagKindRefactor.sema_array_first_arg_cannot_be_named => 741
        case DiagKindRefactor.sema_array_second_arg_cannot_be_named => 742
        case DiagKindRefactor.sema_array_second_wrong_named_arg => 743
        case DiagKindRefactor.sema_diag_report_error_message => 744
        case DiagKindRefactor.sema_incompatible_expo_target_type => 745
        case DiagKindRefactor.sema_ambiguous_expo_right_operand_type => 746
        case DiagKindRefactor.sema_not_a_type => 747
        case DiagKindRefactor.sema_incompatible_func_body_and_return_type => 748
        case DiagKindRefactor.sema_type_must_toplevel => 749
        case DiagKindRefactor.sema_undeclared_type_name => 750
        case DiagKindRefactor.sema_expand_macro_redefinition => 751
        case DiagKindRefactor.sema_used_before_initialization => 752
        case DiagKindRefactor.sema_global_var_used_before_initialization => 753
        case DiagKindRefactor.sema_duplicated_item_in_enum => 754
        case DiagKindRefactor.sema_invalid_constructor_in_enum => 755
        case DiagKindRefactor.sema_multiple_constructor_in_enum => 756
        case DiagKindRefactor.sema_enum_constructor_type_not_match => 757
        case DiagKindRefactor.sema_invalid_enum_member_access => 758
        case DiagKindRefactor.sema_invalid_type_param_of_enum_member_access => 759
        case DiagKindRefactor.sema_invalid_loop_control => 760
        case DiagKindRefactor.sema_cannot_currying => 761
        case DiagKindRefactor.sema_value_type_recursive => 762
        case DiagKindRefactor.sema_inheritance_cycle => 763
        case DiagKindRefactor.sema_typealias_cycle => 764
        case DiagKindRefactor.sema_typealias_external_refer_internal => 765
        case DiagKindRefactor.sema_invalid_coalescing => 766
        case DiagKindRefactor.sema_shift_count_overflow => 767
        case DiagKindRefactor.sema_negative_shift_count => 768
        case DiagKindRefactor.sema_func_capture_var_cannot_assign => 769
        case DiagKindRefactor.sema_func_capture_var_cannot_return => 770
        case DiagKindRefactor.sema_func_capture_var_cannot_param => 771
        case DiagKindRefactor.sema_func_capture_var_cannot_expr => 772
        case DiagKindRefactor.sema_fail_flow_expr_operand_has_named_param => 773
        case DiagKindRefactor.sema_operator_overload_invalid_num_parameter => 774
        case DiagKindRefactor.sema_operator_overload_built_in_unary_operator => 775
        case DiagKindRefactor.sema_operator_overload_built_in_binary_operator => 776
        case DiagKindRefactor.sema_inconsistency_elemType => 777
        case DiagKindRefactor.sema_tuple_pattern_not_match => 778
        case DiagKindRefactor.sema_pointer_too_much_argument => 779
        case DiagKindRefactor.sema_cfunc_too_many_arguments => 780
        case DiagKindRefactor.sema_pointer_single_element_type_error => 781
        case DiagKindRefactor.sema_pointer_unknow_generic_type => 782
        case DiagKindRefactor.sema_builtin_invalid_index => 783
        case DiagKindRefactor.sema_builtin_index_in_bound => 784
        case DiagKindRefactor.sema_tuple_element_cmp_not_bool => 785
        case DiagKindRefactor.sema_tuple_cmp_not_supported => 786
        case DiagKindRefactor.sema_step_non_zero_range => 787
        case DiagKindRefactor.sema_inconsistency_range_elemType => 788
        case DiagKindRefactor.sema_range_step_not_int64 => 789
        case DiagKindRefactor.sema_no_match_function_declaration_for_call => 790
        case DiagKindRefactor.sema_no_match_function_declaration_for_ref => 791
        case DiagKindRefactor.sema_no_match_constructor => 792
        case DiagKindRefactor.sema_ambiguous_arg_type => 793
        case DiagKindRefactor.sema_ambiguous_match => 794
        case DiagKindRefactor.sema_ambiguous_constructor_match => 795
        case DiagKindRefactor.sema_ambiguous_func_ref => 796
        case DiagKindRefactor.sema_mismatched_type_for_pattern_in_vardecl => 797
        case DiagKindRefactor.sema_parameters_and_arguments_mismatch => 798
        case DiagKindRefactor.sema_cstruct_cannot_autobox => 799
        case DiagKindRefactor.sema_unit_cannot_as_cfunc_arg => 800
        case DiagKindRefactor.sema_no_match_operator_function_call => 801
        case DiagKindRefactor.sema_pattern_can_not_be_assigned => 802
        case DiagKindRefactor.sema_unknown_named_argument => 803
        case DiagKindRefactor.sema_multiple_named_argument => 804
        case DiagKindRefactor.sema_invalid_named_arguments => 805
        case DiagKindRefactor.sema_unsupport_named_argument => 806
        case DiagKindRefactor.sema_pattern_not_match => 807
        case DiagKindRefactor.sema_type_incompatible => 808
        case DiagKindRefactor.sema_subscript_set_not_supported => 809
        case DiagKindRefactor.sema_subscript_get_set_not_supported => 810
        case DiagKindRefactor.sema_tuple_pattern_with_correct_size_expected => 811
        case DiagKindRefactor.sema_enum_pattern_param_size_error => 812
        case DiagKindRefactor.sema_match_case_must_have_default => 813
        case DiagKindRefactor.sema_match_case_has_no_type => 814
        case DiagKindRefactor.sema_package_internal_decl_obtain_illegal => 815
        case DiagKindRefactor.sema_package_name_conflict => 816
        case DiagKindRefactor.sema_invalid_access_control => 817
        case DiagKindRefactor.sema_invalid_access_function => 818
        case DiagKindRefactor.sema_func_no_override_or_redefine_modifier => 819
        case DiagKindRefactor.sema_unexpected_param_for_entry => 820
        case DiagKindRefactor.sema_unexpected_return_type_for_entry => 821
        case DiagKindRefactor.sema_redefinition_entry => 822
        case DiagKindRefactor.sema_missing_entry => 823
        case DiagKindRefactor.sema_numeric_convert_must_be_numeric => 824
        case DiagKindRefactor.sema_cfunc_ctor_must_be_cpointer => 825
        case DiagKindRefactor.sema_ref_not_be_type => 826
        case DiagKindRefactor.sema_expr_in_forin_must_has_iterator => 827
        case DiagKindRefactor.sema_forin_pattern_must_be_irrefutable => 828
        case DiagKindRefactor.sema_wrong_forin_guard => 829
        case DiagKindRefactor.sema_generics_type_variable_not_defined => 830
        case DiagKindRefactor.sema_generic_type_argument_not_match_constraint => 831
        case DiagKindRefactor.sema_generic_type_without_type_argument => 832
        case DiagKindRefactor.sema_non_generic_function_with_type_argument => 833
        case DiagKindRefactor.sema_throw_expr_with_wrong_type => 834
        case DiagKindRefactor.sema_except_catch_type_error => 835
        case DiagKindRefactor.sema_no_core_object => 836
        case DiagKindRefactor.sema_generic_infinite_instantiation => 837
        case DiagKindRefactor.sema_forbid_generic_constructor => 838
        case DiagKindRefactor.sema_forbid_generic_finalizer => 839
        case DiagKindRefactor.sema_flow_expressions_use_this_or_super => 840
        case DiagKindRefactor.sema_cannot_convert_literal => 841
        case DiagKindRefactor.sema_cannot_have_parameter => 842
        case DiagKindRefactor.sema_unexpected_wrapper => 843
        case DiagKindRefactor.sema_native_var_error => 844
        case DiagKindRefactor.sema_illegal_use_of_annotation => 845
        case DiagKindRefactor.sema_cffi_cannot_have_type_param => 846
        case DiagKindRefactor.sema_unsafe_function_invoke_failed => 847
        case DiagKindRefactor.sema_func_capture_var_not_ctype => 848
        case DiagKindRefactor.sema_cfunc_cannot_capture_var => 849
        case DiagKindRefactor.sema_cfunc_cannot_capture_this => 850
        case DiagKindRefactor.sema_illegal_cpointer_generic_type => 851
        case DiagKindRefactor.sema_invalid_cfunc_arg_type => 852
        case DiagKindRefactor.sema_cfunc_type => 853
        case DiagKindRefactor.sema_invalid_tuple_field_ctype => 854
        case DiagKindRefactor.sema_enum_pattern_func_cty_error => 855
        case DiagKindRefactor.sema_enum_pattern_func_param_cty_error => 856
        case DiagKindRefactor.sema_illegal_member_of_cstruct => 857
        case DiagKindRefactor.sema_cfunc_cannot_have_unit_args => 858
        case DiagKindRefactor.sema_cstruct_cannot_have_unit_fields => 859
        case DiagKindRefactor.sema_cfunc_cannot_have_named_args => 860
        case DiagKindRefactor.sema_cfunc_var_cannot_have_var_param => 861
        case DiagKindRefactor.sema_inheritance_non_ref_type => 862
        case DiagKindRefactor.sema_class_uninitialized_field => 863
        case DiagKindRefactor.sema_this_or_super_not_allowed_to_initialize_non_static_member => 864
        case DiagKindRefactor.sema_this_or_super_not_allowed_to_initialize_static_member => 865
        case DiagKindRefactor.sema_illegal_usage_of_super_member => 866
        case DiagKindRefactor.sema_illegal_usage_of_member => 867
        case DiagKindRefactor.sema_invalid_assignment_to_this_expr => 868
        case DiagKindRefactor.sema_invalid_override_member_in_class => 869
        case DiagKindRefactor.sema_invalid_override_or_redefine_member_in_interface => 870
        case DiagKindRefactor.sema_illegal_this_in_interface => 871
        case DiagKindRefactor.sema_use_super_in_interface => 872
        case DiagKindRefactor.sema_super_use_error_inside_non_class => 873
        case DiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super => 874
        case DiagKindRefactor.sema_illegal_super_alone => 875
        case DiagKindRefactor.sema_abstract_class_can_not_be_instantiated => 876
        case DiagKindRefactor.sema_interface_can_not_be_instantiated => 877
        case DiagKindRefactor.sema_non_inheritable_super_class => 878
        case DiagKindRefactor.sema_superclass_must_be_placed_at_first => 879
        case DiagKindRefactor.sema_illegal_multi_inheritance => 880
        case DiagKindRefactor.sema_invalid_this_call_outside_ctor => 881
        case DiagKindRefactor.sema_invalid_string_implementation => 882
        case DiagKindRefactor.sema_invalid_tokens_implementation => 883
        case DiagKindRefactor.sema_multiple_primary_constructors => 884
        case DiagKindRefactor.sema_interface_is_not_inheritable => 885
        case DiagKindRefactor.sema_interface_is_not_implementable => 886
        case DiagKindRefactor.sema_inherit_duplicate_interface => 887
        case DiagKindRefactor.sema_illegal_place_of_calling_this_or_super => 888
        case DiagKindRefactor.sema_illegal_place_of_calling_this_primary_constructor => 889
        case DiagKindRefactor.sema_this_super_use_error_outside_class => 890
        case DiagKindRefactor.sema_missing_func_body => 891
        case DiagKindRefactor.sema_interface_member_must_be_implemented => 892
        case DiagKindRefactor.sema_interface_member_must_be_implemented_in_struct => 893
        case DiagKindRefactor.sema_member_variable_can_not_shadow => 894
        case DiagKindRefactor.sema_missing_overridden_func => 895
        case DiagKindRefactor.sema_missing_redefined_func => 896
        case DiagKindRefactor.sema_static_and_non_static_member_cannot_have_same_name => 897
        case DiagKindRefactor.sema_generic_member_type_argument_different => 898
        case DiagKindRefactor.sema_illegal_access_non_static_member => 899
        case DiagKindRefactor.sema_cannot_modify_var => 900
        case DiagKindRefactor.sema_illegal_capture_this => 901
        case DiagKindRefactor.sema_object_cannot_access_static_member => 902
        case DiagKindRefactor.sema_abstract_method_cannot_be_accessed_directly => 903
        case DiagKindRefactor.sema_return_type_invariance => 904
        case DiagKindRefactor.sema_static_members_cannot_call_members => 905
        case DiagKindRefactor.sema_class_inherit_non_class_nor_interface => 906
        case DiagKindRefactor.sema_type_implement_non_interface => 907
        case DiagKindRefactor.sema_interface_inherit_non_interface => 908
        case DiagKindRefactor.sema_generic_in_operator_overload => 909
        case DiagKindRefactor.sema_illegal_this_outside_struct_constructor => 910
        case DiagKindRefactor.sema_static_function_cannot_access_non_static_member => 911
        case DiagKindRefactor.sema_static_variable_cannot_access_non_static_member => 912
        case DiagKindRefactor.sema_static_lambdaExpr_cannot_access_non_static => 913
        case DiagKindRefactor.sema_redef_modify_static_func => 914
        case DiagKindRefactor.sema_illegal_member_used_in_open_constructor => 915
        case DiagKindRefactor.sema_finalizer_forbidden_in_class => 916
        case DiagKindRefactor.sema_generic_no_member_match_in_upper_bounds => 917
        case DiagKindRefactor.sema_generic_ambiguous_method_match_in_upper_bounds => 918
        case DiagKindRefactor.sema_generic_no_method_match_in_upper_bounds => 919
        case DiagKindRefactor.sema_cannot_instantiated_by_incomplete_type => 920
        case DiagKindRefactor.sema_invalid_field_expose_access => 921
        case DiagKindRefactor.sema_capture_this_or_instance_field_in_func => 922
        case DiagKindRefactor.sema_use_this_as_an_expression_in_func => 923
        case DiagKindRefactor.sema_incompatible_mut_modifier_between_struct_and_interface => 924
        case DiagKindRefactor.sema_immutable_function_cannot_access_mutable_function => 925
        case DiagKindRefactor.sema_invalid_position_of_this_type => 926
        case DiagKindRefactor.sema_property_override_implement_type_diff => 927
        case DiagKindRefactor.typealias_unused_type_parameters => 928
        case DiagKindRefactor.sema_capture_has_shadow_variable => 929
        case DiagKindRefactor.sema_useless_exception_type => 930
        case DiagKindRefactor.sema_ignore_open => 931
        case DiagKindRefactor.sema_diag_end => 932
        case DiagKindRefactor.conditional_compilation_unexpected_cfg_name => 933
        case DiagKindRefactor.parse_deprecated_interop_annotation => 934
        case DiagKindRefactor.parse_objc_func_must_be_foreign => 935
        case DiagKindRefactor.sema_objc_mirror_interface_subtype_must_be_annotated => 936
        case DiagKindRefactor.sema_java_impl_prop_must_be_java_compatible => 937
        case DiagKindRefactor.parse_local_mode_disabled => 938
        case DiagKindRefactor.parse_unexpected_modal_type => 939
        case DiagKindRefactor.sema_local_api_disabled => 940
        case DiagKindRefactor.parse_foreign_name_on_arkts_constructor => 941
        case DiagKindRefactor.parse_arkts_rest_param_on_block => 942
        case DiagKindRefactor.parse_arkts_raw_value_on_block => 943
        case DiagKindRefactor.parse_arkts_has_this_on_block => 944
        case DiagKindRefactor.parse_arkts_rest_param_non_foreign_not_supported => 945
        case DiagKindRefactor.parse_raw_value_not_literal => 946
        case DiagKindRefactor.parse_has_this_invalid_argument => 947
        case DiagKindRefactor.parse_rest_param_function_has_named_params => 948
        case DiagKindRefactor.sema_arkts_requires_experimental => 949
        case DiagKindRefactor.sema_arkts_requires_ohos_target => 950
        case DiagKindRefactor.sema_arkts_bridge_pending => 951
        case DiagKindRefactor.sema_arkts_foreign_var_unsupported => 952
        case DiagKindRefactor.sema_arkts_exported_var_unsupported_type => 953
        case DiagKindRefactor.sema_arkts_global_var_not_foreign_func => 954
        case DiagKindRefactor.sema_arkts_global_var_has_params => 955
        case DiagKindRefactor.sema_arkts_global_var_value_invalid => 956
        case DiagKindRefactor.sema_arkts_enum_member => 957
        case DiagKindRefactor.sema_arkts_enum_generic => 958
        case DiagKindRefactor.sema_arkts_enum_super => 959
        case DiagKindRefactor.sema_arkts_enum_non_exhaustive => 960
        case DiagKindRefactor.sema_arkts_enum_payload => 961
        case DiagKindRefactor.sema_arkts_enum_payload_arity => 962
        case DiagKindRefactor.sema_arkts_raw_value_misplaced => 963
        case DiagKindRefactor.sema_arkts_raw_value_payload_ctor => 964
        case DiagKindRefactor.sema_arkts_enum_value_type_mismatch => 965
        case DiagKindRefactor.sema_arkts_foreign_wrapper_unavailable => 966
        case DiagKindRefactor.sema_arkts_foreign_unsupported_signature => 967
        case DiagKindRefactor.sema_arkts_foreign_support_unavailable => 968
        case DiagKindRefactor.sema_arkts_foreign_param_type_unsupported => 969
        case DiagKindRefactor.sema_arkts_foreign_ret_type_unsupported => 970
        case DiagKindRefactor.sema_arkts_foreign_option_invalid => 971
        case DiagKindRefactor.sema_arkts_foreign_option_duplicated => 972
        case DiagKindRefactor.sema_arkts_option_invalid => 973
        case DiagKindRefactor.sema_arkts_option_duplicated => 974
        case DiagKindRefactor.sema_arkts_foreign_module_empty => 975
        case DiagKindRefactor.sema_arkts_foreign_name_empty => 976
        case DiagKindRefactor.sema_arkts_foreign_namespace_empty => 977
        case DiagKindRefactor.sema_arkts_foreign_namespace_invalid => 978
        case DiagKindRefactor.sema_arkts_option_empty => 979
        case DiagKindRefactor.sema_arkts_namespace_invalid => 980
        case DiagKindRefactor.sema_arkts_foreign_rest_type_unsupported => 981
        case DiagKindRefactor.sema_arkts_foreign_named_param_without_default => 982
        case DiagKindRefactor.sema_arkts_foreign_module_path_invalid => 983
        case DiagKindRefactor.sema_arkts_foreign_external_type_deferred => 984
        case DiagKindRefactor.sema_arkts_foreign_class_invalid => 985
        case DiagKindRefactor.sema_arkts_write_only_read => 986
        case DiagKindRefactor.sema_arkts_write_only_placement_invalid => 987
        case DiagKindRefactor.sema_arkts_foreign_interface_invalid => 988
        case DiagKindRefactor.sema_arkts_foreign_interface_impl_invalid => 989
        case DiagKindRefactor.sema_arkts_entry_shape_not_supported => 990
        case DiagKindRefactor.sema_arkts_has_this_not_supported => 991
        case DiagKindRefactor.sema_arkts_entry_name_duplicated => 992
        case DiagKindRefactor.sema_arkts_entry_generated_name_conflict => 993
        case DiagKindRefactor.sema_arkts_option_module_only_foreign => 994
        case DiagKindRefactor.sema_arkts_annotation_placement_invalid => 995
        case DiagKindRefactor.sema_arkts_generic_foreign_unsupported => 996
        case DiagKindRefactor.sema_arkts_foreign_named_param_not_option => 997
        case DiagKindRefactor.sema_arkts_foreign_function_generic => 998
        case DiagKindRefactor.sema_arkts_module_path_invalid => 999
        case DiagKindRefactor.sema_arkts_has_this_placement_invalid => 1000
        case DiagKindRefactor.sema_arkts_has_this_global_var_conflict => 1001
        case DiagKindRefactor.sema_arkts_has_this_overload_conflict => 1002
        case DiagKindRefactor.sema_arkts_has_this_type_unsupported => 1003
        case DiagKindRefactor.sema_arkts_decl_cannot_be_extended => 1004
        case DiagKindRefactor.sema_arkts_foreign_runtime_unavailable => 1005
        case DiagKindRefactor.parse_wasm_js_annotation_syntax => 1006
        case DiagKindRefactor.parse_wasm_js_unknown_option => 1007
        case DiagKindRefactor.parse_wasm_js_duplicate_option => 1008
        case DiagKindRefactor.parse_wasm_js_option_type => 1009
        case DiagKindRefactor.parse_wasm_js_empty_option => 1010
        case DiagKindRefactor.parse_wasm_js_option_conflict => 1011
        case DiagKindRefactor.parse_wasm_js_annotation_placement => 1012
        case DiagKindRefactor.parse_wasm_js_requires_target => 1013
        case DiagKindRefactor.parse_wasm_js_foreign_definition => 1014
        case DiagKindRefactor.parse_wasm_js_invalid_export_name => 1015
        case DiagKindRefactor.parse_wasm_js_reserved_export_name => 1016
        case DiagKindRefactor.macro_expand_diag_begin => 1017
        case DiagKindRefactor.macro_undeclared_identifier => 1018
        case DiagKindRefactor.macro_expect_attributed_macro => 1019
        case DiagKindRefactor.macro_evaluate_failed => 1020
        case DiagKindRefactor.macro_expect_macro_definition => 1021
        case DiagKindRefactor.macro_undefined_pkg_name => 1022
        case DiagKindRefactor.macro_expect_plain_macro => 1023
        case DiagKindRefactor.macro_expand_invalid_attr_tokens => 1024
        case DiagKindRefactor.macro_expand_invalid_input_tokens => 1025
        case DiagKindRefactor.macro_expand_invalid_escape => 1026
        case DiagKindRefactor.macro_unexpect_def_and_call_in_same_pkg => 1027
        case DiagKindRefactor.macro_expand_invalid_node_replace => 1028
        case DiagKindRefactor.macro_ambiguous_match => 1029
        case DiagKindRefactor.macro_using_error => 1030
        case DiagKindRefactor.can_not_open_macro_library => 1031
        case DiagKindRefactor.macro_expect_decl_not_enum_constructor => 1032
        case DiagKindRefactor.macro_expect_declaration => 1033
        case DiagKindRefactor.macro_expect_enum_constructor => 1034
        case DiagKindRefactor.macro_expect_one_enum_constructor => 1035
        case DiagKindRefactor.macro_expect_one_expr => 1036
        case DiagKindRefactor.macro_unexpect_no_expr => 1037
        case DiagKindRefactor.macro_call_map_to_empty_value_token => 1038
        case DiagKindRefactor.macro_call_map_info_failed => 1039
        case DiagKindRefactor.macro_call_save_file_failed => 1040
        case DiagKindRefactor.macro_named_parameter_after_unnamed => 1041
        case DiagKindRefactor.macro_unexpected_empty_parameter => 1042
        case DiagKindRefactor.macro_assert_parent_context_failed => 1043
        case DiagKindRefactor.macro_build_in_unexpect_params => 1044
        case DiagKindRefactor.macro_build_in_unexpect_params_attrs => 1045
        case DiagKindRefactor.macro_is_deprecated_error => 1046
        case DiagKindRefactor.macro_is_deprecated_warning => 1047
        case DiagKindRefactor.macro_expand_diag_end => 1048
        case DiagKindRefactor.chir_file_might_circular_dependency => 1049
        case DiagKindRefactor.chir_sancov_illegal_usage_of_pc_table => 1050
        case DiagKindRefactor.chir_sancov_illegal_usage_of_level => 1051
        case DiagKindRefactor.interp_cannot_interp_node => 1052
        case DiagKindRefactor.const_eval_exception => 1053
        case DiagKindRefactor.sema_no_match_prop_accessor_for_call => 1054
        case DiagKindRefactor.sema_illegal_copy_type_usage => 1055
        case DiagKindRefactor.sema_cfunc_cannot_capture_generic => 1056
        case DiagKindRefactor.parse_inline_asm_syntax => 1057
        case DiagKindRefactor.sema_inline_asm_requires_unsafe => 1058
        case DiagKindRefactor.sema_inline_asm_invalid_operand_type => 1059
        case DiagKindRefactor.sema_inline_asm_invalid_register => 1060
        case DiagKindRefactor.sema_inline_asm_invalid_option => 1061
        case DiagKindRefactor.sema_inline_asm_invalid_template => 1062
        case DiagKindRefactor.sema_inline_asm_invalid_operand => 1063
    }
}
