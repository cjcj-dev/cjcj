"""Build an exception-free WASI command to exercise Wasmtime core and P2 dispatch."""

import json
from pathlib import Path
import struct
import subprocess
import sys


def frame(**fields):
    data = json.dumps(fields, separators=(",", ":")).encode()
    return struct.pack("<I", len(data)) + data + bytes(4)


def segment(offset, data):
    escaped = "".join(f"\\{byte:02x}" for byte in data)
    return f'(data (i32.const {offset}) "{escaped}")'


out = Path(sys.argv[1])
description = frame(id="probe", version="1", abiVersion=1, stages=1, priority=-1)
result = frame(diagnostics=[dict(severity="warning", message="WASI command ran")])
# The first byte of the stage string distinguishes describe and on-parse.
stage = 4 + len(b'{"abiVersion":1,"stage":"')
module = f"""(module
  (import "wasi_snapshot_preview1" "fd_read" (func $read (param i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "fd_write" (func $write (param i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "fd_prestat_get" (func $prestat (param i32 i32) (result i32)))
  (memory (export "memory") 1)
  {segment(2048, description)}
  {segment(4096, result)}
  (func (export "_start")
    ;; A preopened directory would violate the plugin capability contract.
    (if (i32.eqz (call $prestat (i32.const 3) (i32.const 16))) (then unreachable))
    (i32.store (i32.const 0) (i32.const 128))
    (i32.store (i32.const 4) (i32.const 1024))
    (drop (call $read (i32.const 0) (i32.const 0) (i32.const 1) (i32.const 8)))
    (if (i32.eq (i32.load8_u (i32.const {128 + stage})) (i32.const 100))
      (then (i32.store (i32.const 0) (i32.const 2048))
            (i32.store (i32.const 4) (i32.const {len(description)})))
      (else (i32.store (i32.const 0) (i32.const 4096))
            (i32.store (i32.const 4) (i32.const {len(result)}))))
    (drop (call $write (i32.const 1) (i32.const 0) (i32.const 1) (i32.const 8)))))"""
core = out / "probe.wasm"
subprocess.run(["wasm-tools", "parse", "-o", core], input=module.encode(), check=True)
if len(sys.argv) > 2:
    subprocess.run(["wasm-tools", "component", "new", core, "--adapt",
                    "wasi_snapshot_preview1=" + sys.argv[2], "-o", out / "probe-p2.wasm"], check=True)
