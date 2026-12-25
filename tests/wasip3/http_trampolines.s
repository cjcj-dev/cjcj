# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.
#
# Dedicated indirect call table for WASI 0.3 HTTP host imports.
# Keeping these bindings in an exported funcref table lets `wasm-ld` and
# `wasm-tools 1.217` build the base component without unadapted async imports,
# after which `wire_component.py` appends `wasi:http/{types,client}@0.3.0` and
# populates slots 0..32 using the main module's exported memory and cabi_realloc.

  .text
  .tabletype cjw_wasip3_http_table, funcref, 33
  .globl cjw_wasip3_http_table
  .export_name cjw_wasip3_http_table, cjw_wasip3_http_table
cjw_wasip3_http_table:

  .section .text.cjw_http_is_wired,"",@
  .globl cjw_http_is_wired
  .type cjw_http_is_wired,@function
cjw_http_is_wired:
  .functype cjw_http_is_wired () -> (i32)
  i32.const 0
  table.get cjw_wasip3_http_table
  ref.is_null
  i32.eqz
  end_function

# Slot 0: [resource-drop]fields (i32) -> ()
  .section .text.cjw_http_fields_drop,"",@
  .globl cjw_http_fields_drop
  .type cjw_http_fields_drop,@function
cjw_http_fields_drop:
  .functype cjw_http_fields_drop (i32) -> ()
  local.get 0
  i32.const 0
  call_indirect cjw_wasip3_http_table, (i32) -> ()
  end_function

# Slot 1: [resource-drop]request (i32) -> ()
  .section .text.cjw_http_request_drop,"",@
  .globl cjw_http_request_drop
  .type cjw_http_request_drop,@function
cjw_http_request_drop:
  .functype cjw_http_request_drop (i32) -> ()
  local.get 0
  i32.const 1
  call_indirect cjw_wasip3_http_table, (i32) -> ()
  end_function

# Slot 2: [resource-drop]request-options (i32) -> ()
  .section .text.cjw_http_request_options_drop,"",@
  .globl cjw_http_request_options_drop
  .type cjw_http_request_options_drop,@function
cjw_http_request_options_drop:
  .functype cjw_http_request_options_drop (i32) -> ()
  local.get 0
  i32.const 2
  call_indirect cjw_wasip3_http_table, (i32) -> ()
  end_function

# Slot 3: [resource-drop]response (i32) -> ()
  .section .text.cjw_http_response_drop,"",@
  .globl cjw_http_response_drop
  .type cjw_http_response_drop,@function
cjw_http_response_drop:
  .functype cjw_http_response_drop (i32) -> ()
  local.get 0
  i32.const 3
  call_indirect cjw_wasip3_http_table, (i32) -> ()
  end_function

# Slot 4: [static]fields.from-list (i32, i32, i32) -> ()
  .section .text.cjw_http_fields_from_list,"",@
  .globl cjw_http_fields_from_list
  .type cjw_http_fields_from_list,@function
cjw_http_fields_from_list:
  .functype cjw_http_fields_from_list (i32, i32, i32) -> ()
  local.get 0
  local.get 1
  local.get 2
  i32.const 4
  call_indirect cjw_wasip3_http_table, (i32, i32, i32) -> ()
  end_function

# Slot 5: [method]fields.copy-all (i32, i32) -> ()
  .section .text.cjw_http_fields_copy_all,"",@
  .globl cjw_http_fields_copy_all
  .type cjw_http_fields_copy_all,@function
cjw_http_fields_copy_all:
  .functype cjw_http_fields_copy_all (i32, i32) -> ()
  local.get 0
  local.get 1
  i32.const 5
  call_indirect cjw_wasip3_http_table, (i32, i32) -> ()
  end_function

# Slot 6: [static]request.new (i32, i32, i32, i32, i32, i32, i32) -> ()
  .section .text.cjw_http_request_new,"",@
  .globl cjw_http_request_new
  .type cjw_http_request_new,@function
cjw_http_request_new:
  .functype cjw_http_request_new (i32, i32, i32, i32, i32, i32, i32) -> ()
  local.get 0
  local.get 1
  local.get 2
  local.get 3
  local.get 4
  local.get 5
  local.get 6
  i32.const 6
  call_indirect cjw_wasip3_http_table, (i32, i32, i32, i32, i32, i32, i32) -> ()
  end_function

# Slot 7: [method]request.set-method (i32, i32, i32, i32) -> (i32)
  .section .text.cjw_http_request_set_method,"",@
  .globl cjw_http_request_set_method
  .type cjw_http_request_set_method,@function
cjw_http_request_set_method:
  .functype cjw_http_request_set_method (i32, i32, i32, i32) -> (i32)
  local.get 0
  local.get 1
  local.get 2
  local.get 3
  i32.const 7
  call_indirect cjw_wasip3_http_table, (i32, i32, i32, i32) -> (i32)
  end_function

# Slot 8: [method]request.set-path-with-query (i32, i32, i32, i32) -> (i32)
  .section .text.cjw_http_request_set_path_with_query,"",@
  .globl cjw_http_request_set_path_with_query
  .type cjw_http_request_set_path_with_query,@function
cjw_http_request_set_path_with_query:
  .functype cjw_http_request_set_path_with_query (i32, i32, i32, i32) -> (i32)
  local.get 0
  local.get 1
  local.get 2
  local.get 3
  i32.const 8
  call_indirect cjw_wasip3_http_table, (i32, i32, i32, i32) -> (i32)
  end_function

# Slot 9: [method]request.set-scheme (i32, i32, i32, i32, i32) -> (i32)
  .section .text.cjw_http_request_set_scheme,"",@
  .globl cjw_http_request_set_scheme
  .type cjw_http_request_set_scheme,@function
cjw_http_request_set_scheme:
  .functype cjw_http_request_set_scheme (i32, i32, i32, i32, i32) -> (i32)
  local.get 0
  local.get 1
  local.get 2
  local.get 3
  local.get 4
  i32.const 9
  call_indirect cjw_wasip3_http_table, (i32, i32, i32, i32, i32) -> (i32)
  end_function

# Slot 10: [method]request.set-authority (i32, i32, i32, i32) -> (i32)
  .section .text.cjw_http_request_set_authority,"",@
  .globl cjw_http_request_set_authority
  .type cjw_http_request_set_authority,@function
cjw_http_request_set_authority:
  .functype cjw_http_request_set_authority (i32, i32, i32, i32) -> (i32)
  local.get 0
  local.get 1
  local.get 2
  local.get 3
  i32.const 10
  call_indirect cjw_wasip3_http_table, (i32, i32, i32, i32) -> (i32)
  end_function

# Slot 11: [constructor]request-options () -> (i32)
  .section .text.cjw_http_request_options_new,"",@
  .globl cjw_http_request_options_new
  .type cjw_http_request_options_new,@function
cjw_http_request_options_new:
  .functype cjw_http_request_options_new () -> (i32)
  i32.const 11
  call_indirect cjw_wasip3_http_table, () -> (i32)
  end_function

# Slot 12: [method]request-options.set-connect-timeout (i32, i32, i64, i32) -> ()
  .section .text.cjw_http_request_options_set_connect_timeout,"",@
  .globl cjw_http_request_options_set_connect_timeout
  .type cjw_http_request_options_set_connect_timeout,@function
cjw_http_request_options_set_connect_timeout:
  .functype cjw_http_request_options_set_connect_timeout (i32, i32, i64, i32) -> ()
  local.get 0
  local.get 1
  local.get 2
  local.get 3
  i32.const 12
  call_indirect cjw_wasip3_http_table, (i32, i32, i64, i32) -> ()
  end_function

# Slot 13: [method]request-options.set-first-byte-timeout (i32, i32, i64, i32) -> ()
  .section .text.cjw_http_request_options_set_first_byte_timeout,"",@
  .globl cjw_http_request_options_set_first_byte_timeout
  .type cjw_http_request_options_set_first_byte_timeout,@function
cjw_http_request_options_set_first_byte_timeout:
  .functype cjw_http_request_options_set_first_byte_timeout (i32, i32, i64, i32) -> ()
  local.get 0
  local.get 1
  local.get 2
  local.get 3
  i32.const 13
  call_indirect cjw_wasip3_http_table, (i32, i32, i64, i32) -> ()
  end_function

# Slot 14: [method]request-options.set-between-bytes-timeout (i32, i32, i64, i32) -> ()
  .section .text.cjw_http_request_options_set_between_bytes_timeout,"",@
  .globl cjw_http_request_options_set_between_bytes_timeout
  .type cjw_http_request_options_set_between_bytes_timeout,@function
cjw_http_request_options_set_between_bytes_timeout:
  .functype cjw_http_request_options_set_between_bytes_timeout (i32, i32, i64, i32) -> ()
  local.get 0
  local.get 1
  local.get 2
  local.get 3
  i32.const 14
  call_indirect cjw_wasip3_http_table, (i32, i32, i64, i32) -> ()
  end_function

# Slot 15: [method]response.get-status-code (i32) -> (i32)
  .section .text.cjw_http_response_get_status_code,"",@
  .globl cjw_http_response_get_status_code
  .type cjw_http_response_get_status_code,@function
cjw_http_response_get_status_code:
  .functype cjw_http_response_get_status_code (i32) -> (i32)
  local.get 0
  i32.const 15
  call_indirect cjw_wasip3_http_table, (i32) -> (i32)
  end_function

# Slot 16: [method]response.get-headers (i32) -> (i32)
  .section .text.cjw_http_response_get_headers,"",@
  .globl cjw_http_response_get_headers
  .type cjw_http_response_get_headers,@function
cjw_http_response_get_headers:
  .functype cjw_http_response_get_headers (i32) -> (i32)
  local.get 0
  i32.const 16
  call_indirect cjw_wasip3_http_table, (i32) -> (i32)
  end_function

# Slot 17: [static]response.consume-body (i32, i32, i32) -> ()
  .section .text.cjw_http_response_consume_body,"",@
  .globl cjw_http_response_consume_body
  .type cjw_http_response_consume_body,@function
cjw_http_response_consume_body:
  .functype cjw_http_response_consume_body (i32, i32, i32) -> ()
  local.get 0
  local.get 1
  local.get 2
  i32.const 17
  call_indirect cjw_wasip3_http_table, (i32, i32, i32) -> ()
  end_function

# Slot 18: wasi:http/client@0.3.0#send async (i32, i32) -> (i32)
  .section .text.cjw_http_client_send,"",@
  .globl cjw_http_client_send
  .type cjw_http_client_send,@function
cjw_http_client_send:
  .functype cjw_http_client_send (i32, i32) -> (i32)
  local.get 0
  local.get 1
  i32.const 18
  call_indirect cjw_wasip3_http_table, (i32, i32) -> (i32)
  end_function

# Slot 19: future<result<option<own<fields>>, error-code>>.new () -> (i64)
  .section .text.cjw_http_trailers_future_new,"",@
  .globl cjw_http_trailers_future_new
  .type cjw_http_trailers_future_new,@function
cjw_http_trailers_future_new:
  .functype cjw_http_trailers_future_new () -> (i64)
  i32.const 19
  call_indirect cjw_wasip3_http_table, () -> (i64)
  end_function

# Slot 20: future<trailers>.read async (i32, i32) -> (i32)
  .section .text.cjw_http_trailers_future_read,"",@
  .globl cjw_http_trailers_future_read
  .type cjw_http_trailers_future_read,@function
cjw_http_trailers_future_read:
  .functype cjw_http_trailers_future_read (i32, i32) -> (i32)
  local.get 0
  local.get 1
  i32.const 20
  call_indirect cjw_wasip3_http_table, (i32, i32) -> (i32)
  end_function

# Slot 21: future<trailers>.write async (i32, i32) -> (i32)
  .section .text.cjw_http_trailers_future_write,"",@
  .globl cjw_http_trailers_future_write
  .type cjw_http_trailers_future_write,@function
cjw_http_trailers_future_write:
  .functype cjw_http_trailers_future_write (i32, i32) -> (i32)
  local.get 0
  local.get 1
  i32.const 21
  call_indirect cjw_wasip3_http_table, (i32, i32) -> (i32)
  end_function

# Slot 22: future<trailers>.cancel-read (i32) -> (i32)
  .section .text.cjw_http_trailers_future_cancel_read,"",@
  .globl cjw_http_trailers_future_cancel_read
  .type cjw_http_trailers_future_cancel_read,@function
cjw_http_trailers_future_cancel_read:
  .functype cjw_http_trailers_future_cancel_read (i32) -> (i32)
  local.get 0
  i32.const 22
  call_indirect cjw_wasip3_http_table, (i32) -> (i32)
  end_function

# Slot 23: future<trailers>.cancel-write (i32) -> (i32)
  .section .text.cjw_http_trailers_future_cancel_write,"",@
  .globl cjw_http_trailers_future_cancel_write
  .type cjw_http_trailers_future_cancel_write,@function
cjw_http_trailers_future_cancel_write:
  .functype cjw_http_trailers_future_cancel_write (i32) -> (i32)
  local.get 0
  i32.const 23
  call_indirect cjw_wasip3_http_table, (i32) -> (i32)
  end_function

# Slot 24: future<trailers>.drop-readable (i32) -> ()
  .section .text.cjw_http_trailers_future_drop_readable,"",@
  .globl cjw_http_trailers_future_drop_readable
  .type cjw_http_trailers_future_drop_readable,@function
cjw_http_trailers_future_drop_readable:
  .functype cjw_http_trailers_future_drop_readable (i32) -> ()
  local.get 0
  i32.const 24
  call_indirect cjw_wasip3_http_table, (i32) -> ()
  end_function

# Slot 25: future<trailers>.drop-writable (i32) -> ()
  .section .text.cjw_http_trailers_future_drop_writable,"",@
  .globl cjw_http_trailers_future_drop_writable
  .type cjw_http_trailers_future_drop_writable,@function
cjw_http_trailers_future_drop_writable:
  .functype cjw_http_trailers_future_drop_writable (i32) -> ()
  local.get 0
  i32.const 25
  call_indirect cjw_wasip3_http_table, (i32) -> ()
  end_function

# Slot 26: future<result<_, error-code>>.new () -> (i64)
  .section .text.cjw_http_io_future_new,"",@
  .globl cjw_http_io_future_new
  .type cjw_http_io_future_new,@function
cjw_http_io_future_new:
  .functype cjw_http_io_future_new () -> (i64)
  i32.const 26
  call_indirect cjw_wasip3_http_table, () -> (i64)
  end_function

# Slot 27: future<io-result>.read async (i32, i32) -> (i32)
  .section .text.cjw_http_io_future_read,"",@
  .globl cjw_http_io_future_read
  .type cjw_http_io_future_read,@function
cjw_http_io_future_read:
  .functype cjw_http_io_future_read (i32, i32) -> (i32)
  local.get 0
  local.get 1
  i32.const 27
  call_indirect cjw_wasip3_http_table, (i32, i32) -> (i32)
  end_function

# Slot 28: future<io-result>.write async (i32, i32) -> (i32)
  .section .text.cjw_http_io_future_write,"",@
  .globl cjw_http_io_future_write
  .type cjw_http_io_future_write,@function
cjw_http_io_future_write:
  .functype cjw_http_io_future_write (i32, i32) -> (i32)
  local.get 0
  local.get 1
  i32.const 28
  call_indirect cjw_wasip3_http_table, (i32, i32) -> (i32)
  end_function

# Slot 29: future<io-result>.cancel-read (i32) -> (i32)
  .section .text.cjw_http_io_future_cancel_read,"",@
  .globl cjw_http_io_future_cancel_read
  .type cjw_http_io_future_cancel_read,@function
cjw_http_io_future_cancel_read:
  .functype cjw_http_io_future_cancel_read (i32) -> (i32)
  local.get 0
  i32.const 29
  call_indirect cjw_wasip3_http_table, (i32) -> (i32)
  end_function

# Slot 30: future<io-result>.cancel-write (i32) -> (i32)
  .section .text.cjw_http_io_future_cancel_write,"",@
  .globl cjw_http_io_future_cancel_write
  .type cjw_http_io_future_cancel_write,@function
cjw_http_io_future_cancel_write:
  .functype cjw_http_io_future_cancel_write (i32) -> (i32)
  local.get 0
  i32.const 30
  call_indirect cjw_wasip3_http_table, (i32) -> (i32)
  end_function

# Slot 31: future<io-result>.drop-readable (i32) -> ()
  .section .text.cjw_http_io_future_drop_readable,"",@
  .globl cjw_http_io_future_drop_readable
  .type cjw_http_io_future_drop_readable,@function
cjw_http_io_future_drop_readable:
  .functype cjw_http_io_future_drop_readable (i32) -> ()
  local.get 0
  i32.const 31
  call_indirect cjw_wasip3_http_table, (i32) -> ()
  end_function

# Slot 32: future<io-result>.drop-writable (i32) -> ()
  .section .text.cjw_http_io_future_drop_writable,"",@
  .globl cjw_http_io_future_drop_writable
  .type cjw_http_io_future_drop_writable,@function
cjw_http_io_future_drop_writable:
  .functype cjw_http_io_future_drop_writable (i32) -> ()
  local.get 0
  i32.const 32
  call_indirect cjw_wasip3_http_table, (i32) -> ()
  end_function
