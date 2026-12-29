#!/usr/bin/env python3
"""
Permanent CI Static Structural Guardrails for Cangjie (v0.0.9+).

Fast (<2s) invariant checker preventing regressions of verified compiler,
runtime, and stdlib/stdx soundness bug classes:

  Rule 1 [struct-type-name]:
      No fragile StructType::getName() / getStructName() checks against
      "ArrayBase" / "ObjLayout." / "ArrayLayout." in llvm_passes/lib/ without
      an explicit `// SOUNDNESS-ALLOW: <reason>` annotation (Full-LTO IRMover
      struct unification hazard).

  Rule 2 [no-allockind-alloc]:
      No LLVM `allockind("alloc")` / `AllocFnKind::Alloc` / `Attribute::AllocKind`
      on throwing Cangjie allocation helpers (`CJ_MCC_New*`) in llvm_passes/lib/.

  Rule 3 [no-readonly-as-noalias]:
      No unguarded Argument `onlyReadsMemory()`-as-`noalias` shortcut in
      CJSimpleRangeAnalysis.cpp without `hasNoAliasAttr()`.

  Rule 4 [runtime-zheap-and-sched-ssot] (enabled with --rt-dir):
      (a) All `ZH_*` ZHeap offset constants in packages/rt_zgc_cycle/src/ must
          live in `z_heap.cj` (single source of truth).
      (b) Strict non-overlapping byte ranges across all `ZH_*` fields and
          total extent <= `ZH_BLOCK_BYTES`.
      (c) No drifted hardcoded `CJT_*` / `Z_CJT_*` / `Z_MGR_*` / `Z_CTX_*`
          magic offsets relative to packages/rt_sched/sched_live.cj.

  Rule 5 [no-securec-boundscheck] (enabled with --std-dir / --stdx-dir):
      Zero re-introduction of `securec.h`, C `memcpy_s`/`memset_s`/`sprintf_s`,
      `foreign func *_s`, or `libboundscheck`/`-lboundscheck` in stdlib/stdx.

Usage:
  python3 tools/soundness/check_invariants.py --self-test
  python3 tools/soundness/check_invariants.py --cjcj-dir .
  python3 tools/soundness/check_invariants.py --cjcj-dir . \\
      --rt-dir ../cjcj-runtime --std-dir ../cangjie_runtime/stdlib --stdx-dir ../cangjie_stdx
"""

from __future__ import annotations

import argparse
import ast
import json
import os
import pathlib
import re
import sys
import tempfile
import time
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Sequence, Tuple

ALLOW_MARKER_RE = re.compile(r"(?://|#)\s*SOUNDNESS-ALLOW:\s*(\S.+)")


@dataclass
class Violation:
    rule: str
    path: str
    line: int
    message: str
    snippet: str = ""


@dataclass
class RuleResult:
    rule: str
    status: str  # "PASS", "FAIL", "SKIP"
    checked: int = 0
    audited: int = 0
    violations: List[Violation] = field(default_factory=list)
    notes: List[str] = field(default_factory=list)


# ---------------------------------------------------------------------------
# Comment stripping (line-preserving) & annotation detection
# ---------------------------------------------------------------------------

_C_COMMENT_OR_STRING_RE = re.compile(
    r'"(?:\\.|[^"\\\n])*"'
    r"|'(?:\\.|[^'\\\n])*'"
    r"|//[^\n]*"
    r"|/\*[\s\S]*?\*/"
)


def strip_c_comments_preserve_lines(src: str) -> str:
    """Strip C/C++/Cangjie // and /* ... */ comments while preserving newlines and string literals."""
    def _repl(m: re.Match[str]) -> str:
        tok = m.group(0)
        if tok.startswith("//"):
            return ""
        if tok.startswith("/*"):
            return "\n" * tok.count("\n")
        return tok

    return _C_COMMENT_OR_STRING_RE.sub(_repl, src)


def strip_hash_comments_preserve_lines(src: str) -> str:
    """Strip # comments for CMake / Make / Python / Shell files while preserving quotes."""
    out_lines: List[str] = []
    for line in src.splitlines():
        in_sq = False
        in_dq = False
        esc = False
        cut = len(line)
        for idx, ch in enumerate(line):
            if esc:
                esc = False
                continue
            if ch == "\\":
                esc = True
                continue
            if ch == "'" and not in_dq:
                in_sq = not in_sq
            elif ch == '"' and not in_sq:
                in_dq = not in_dq
            elif ch == "#" and not in_sq and not in_dq:
                cut = idx
                break
        out_lines.append(line[:cut])
    return "\n".join(out_lines)


def has_soundness_allow(raw_lines: Sequence[str], line_no: int) -> Optional[str]:
    """Return allow reason if line_no or up to 2 preceding lines carry SOUNDNESS-ALLOW."""
    start = max(1, line_no - 2)
    for ln in range(start, line_no + 1):
        m = ALLOW_MARKER_RE.search(raw_lines[ln - 1])
        if m:
            return m.group(1).strip()
    return None


# ---------------------------------------------------------------------------
# Rule 1: No fragile StructType name checks in llvm_passes/lib/
# ---------------------------------------------------------------------------

# Audited pre-existing sites on HEAD that either have an immediate structural
# fallback (isArrayBaseHeader / isUnnamedArrayLayout / HasFlexibleArrayTail)
# or are verifier/profitability-only checks. Keyed by (rel_path, exact_stripped_line)
# so ANY new or modified check in those files is immediately flagged!
# Pass --strict to require explicit `// SOUNDNESS-ALLOW:` comments on every site.
AUDITED_RULE1_SITES: Dict[Tuple[str, str], str] = {
    (
        "CJFillMetadata.cpp",
        'ST->hasName() && ST->getName().starts_with("ArrayLayout");',
    ): "profitability-only loop assumption",
    (
        "CJIRVerifier.cpp",
        'if (Base->hasName() && Base->getName() == "ArrayBase")',
    ): "fast-path in isArrayBaseHeader with structural fallback",
    (
        "CJIRVerifier.cpp",
        '!Layout->getName().starts_with("ArrayLayout.") ||',
    ): "verifier ArrayLayout prefix check",
    (
        "CJIRVerifier.cpp",
        '!View->getName().starts_with("ArrayLayout."))',
    ): "verifier conflicting ArrayLayout view check",
    (
        "CJIRVerifier.cpp",
        'if (ST && ST->hasName() && ST->getName().starts_with("ArrayLayout.") &&',
    ): "verifier selector GEP check paired with isArrayBaseHeader",
    (
        "InsertCJTBAA.cpp",
        'TBAAUnit.SrcTy->getStructName().starts_with("ArrayLayout.")) ||',
    ): "TBAA ArrayLayout check paired with isUnnamedArrayLayout fallback",
    (
        "InsertCJTBAA.cpp",
        'if (ET0->hasName() && ET0->getStructName() == "ArrayBase") {',
    ): "fast-path in isUnnamedArrayLayout with structural fallback",
    (
        "InsertCJTBAA.cpp",
        'return TBAAUnit.SrcTy->getStructName().starts_with("ArrayLayout.");',
    ): "TBAA preArrayLayout check paired with isUnnamedArrayLayout fallback",
    (
        "Transforms/IPO/CJPartialEscapeAnalysis.cpp",
        '(ST->hasName() && ST->getName().starts_with("ArrayLayout.")) ||',
    ): "belt-and-suspenders alongside IsArrayAlloc and HasFlexibleArrayTail",
    (
        "Transforms/Scalar/CJFrontendLoopOpt.cpp",
        'if (Layout->getName() == "ArrayLayout.std.core:Array<T>")',
    ): "profitability-only array-view backing read check",
    (
        "Transforms/Scalar/CJFrontendLoopOpt.cpp",
        'Array->getName() == "ArrayLayout.std.core:Array<T>")',
    ): "profitability-only array-view backing read check",
}

RULE1_PATTERNS = [
    re.compile(
        r'(?:->|\.)(?:getName|getStructName)\s*\(\s*\)\s*'
        r'(?:==|!=|\.\s*(?:starts_with|startswith|equals|contains)\s*\()\s*'
        r'"(?:ArrayBase|ObjLayout\.|ArrayLayout)'
    ),
    re.compile(
        r'"(?:ArrayBase|ObjLayout\.|ArrayLayout)[^"]*"\s*'
        r'(?:==|!=)\s*[^\n;]*(?:->|\.)(?:getName|getStructName)\s*\(\s*\)'
    ),
]


def check_rule1_struct_type_names(cjcj_dir: pathlib.Path, strict: bool = False) -> RuleResult:
    lib_dir = cjcj_dir / "llvm_passes" / "lib"
    res = RuleResult(rule="R1:struct-type-name", status="PASS")
    if not lib_dir.is_dir():
        res.status = "FAIL"
        res.violations.append(
            Violation(res.rule, str(lib_dir), 0, "llvm_passes/lib directory not found")
        )
        return res

    files = sorted(
        p for p in lib_dir.rglob("*") if p.is_file() and p.suffix in {".cpp", ".cc", ".h", ".hpp"}
    )
    res.checked = len(files)

    for path in files:
        raw = path.read_text(encoding="utf-8", errors="replace")
        raw_lines = raw.splitlines()
        stripped = strip_c_comments_preserve_lines(raw)
        rel = path.relative_to(lib_dir).as_posix()

        for line_no, code_line in enumerate(stripped.splitlines(), 1):
            if not any(pat.search(code_line) for pat in RULE1_PATTERNS):
                continue
            if has_soundness_allow(raw_lines, line_no):
                res.audited += 1
                continue
            norm = code_line.strip()
            if not strict and (rel, norm) in AUDITED_RULE1_SITES:
                res.audited += 1
                continue
            res.violations.append(
                Violation(
                    rule=res.rule,
                    path=str(path),
                    line=line_no,
                    message=(
                        "Fragile StructType getName()/getStructName() check against "
                        "ArrayBase/ObjLayout./ArrayLayout without `// SOUNDNESS-ALLOW: <reason>` "
                        "(Full-LTO IRMover type unification hazard)"
                    ),
                    snippet=raw_lines[line_no - 1].strip(),
                )
            )

    if res.violations:
        res.status = "FAIL"
    return res


# ---------------------------------------------------------------------------
# Rule 2: No allockind("alloc") on throwing CJ_MCC_New* in llvm_passes/lib/
# ---------------------------------------------------------------------------

RULE2_PATTERNS = [
    re.compile(r"\bAllocFnKind::Alloc\b"),
    re.compile(r"\bAttribute::AllocKind\b"),
    re.compile(r"\bgetWithAllocKind\b"),
    re.compile(r'allockind\s*\(\s*"alloc"'),
    re.compile(r'addFnAttr\s*\([^;\n]*"(?:alloc-kind|allockind)"'),
]


def check_rule2_no_allockind_alloc(cjcj_dir: pathlib.Path) -> RuleResult:
    lib_dir = cjcj_dir / "llvm_passes" / "lib"
    res = RuleResult(rule="R2:no-allockind-alloc", status="PASS")
    if not lib_dir.is_dir():
        res.status = "FAIL"
        res.violations.append(
            Violation(res.rule, str(lib_dir), 0, "llvm_passes/lib directory not found")
        )
        return res

    files = sorted(
        p for p in lib_dir.rglob("*") if p.is_file() and p.suffix in {".cpp", ".cc", ".h", ".hpp"}
    )
    res.checked = len(files)

    for path in files:
        raw = path.read_text(encoding="utf-8", errors="replace")
        raw_lines = raw.splitlines()
        stripped = strip_c_comments_preserve_lines(raw)
        stripped_lines = stripped.splitlines()

        for line_no, code_line in enumerate(stripped_lines, 1):
            if not any(pat.search(code_line) for pat in RULE2_PATTERNS):
                continue
            # Allow explicitly stripping Attribute::AllocKind via removeFnAttr(s) / AttributeMask.
            if re.search(r"\bremoveFnAttr\s*\(\s*Attribute::AllocKind\b", code_line):
                continue
            m_mask = re.search(r"\b(\w+)\.addAttribute\s*\(\s*Attribute::AllocKind\s*\)", code_line)
            if m_mask:
                var = m_mask.group(1)
                window = "\n".join(stripped_lines[max(0, line_no - 25) : min(len(stripped_lines), line_no + 25)])
                if re.search(rf"\bAttributeMask\b[^;]*\b{re.escape(var)}\b", window) and re.search(
                    rf"\bremoveFnAttrs\s*\(\s*{re.escape(var)}\s*\)", window
                ):
                    continue
            if has_soundness_allow(raw_lines, line_no):
                res.audited += 1
                continue
            res.violations.append(
                Violation(
                    rule=res.rule,
                    path=str(path),
                    line=line_no,
                    message=(
                        "Forbidden LLVM allockind(\"alloc\") / AllocFnKind::Alloc in llvm_passes/lib/ "
                        "(lets InstCombine delete throwing CJ_MCC_New* OOM/NegativeArraySize calls)"
                    ),
                    snippet=raw_lines[line_no - 1].strip(),
                )
            )

    if res.violations:
        res.status = "FAIL"
    return res


# ---------------------------------------------------------------------------
# Rule 3: No unguarded readonly-as-noalias shortcut in CJSimpleRangeAnalysis.cpp
# ---------------------------------------------------------------------------

RULE3_ONLY_READS_RE = re.compile(
    r"((?:(?:dyn_)?cast\s*<\s*[^>]+>\s*\([^)]*\)|[A-Za-z_][A-Za-z0-9_]*)\s*(?:->|\.)\s*onlyReadsMemory\s*\(\s*\))"
)
RULE3_READONLY_ATTR_RE = re.compile(
    r"\bhasAttribute\s*\(\s*Attribute::ReadOnly\s*\)|\bhasParamAttr\s*\([^)]*Attribute::ReadOnly\s*\)"
)
CALL_OR_MEM_RECEIVER_RE = re.compile(
    r"^(?:CB|CI|Call|Callee|CS|CallSite|II|F|Fn|Func|I|Inst|ME|MemEffects)\s*(?:->|\.)"
    r"|(?:dyn_)?cast\s*<\s*(?:CallBase|CallInst|InvokeInst|Function)\s*>"
)
NOALIAS_GUARD_RE = re.compile(r"\bhasNoAliasAttr\s*\(\s*\)|\bAttribute::NoAlias\b")


def check_rule3_range_analysis_readonly(cjcj_dir: pathlib.Path) -> RuleResult:
    target = cjcj_dir / "llvm_passes" / "lib" / "Transforms" / "Scalar" / "CJSimpleRangeAnalysis.cpp"
    res = RuleResult(rule="R3:no-readonly-as-noalias", status="PASS")
    if not target.is_file():
        res.status = "FAIL"
        res.violations.append(
            Violation(res.rule, str(target), 0, "CJSimpleRangeAnalysis.cpp not found")
        )
        return res

    res.checked = 1
    raw = target.read_text(encoding="utf-8", errors="replace")
    raw_lines = raw.splitlines()
    stripped_lines = strip_c_comments_preserve_lines(raw).splitlines()

    for line_no, code_line in enumerate(stripped_lines, 1):
        window_start = max(0, line_no - 4)
        window_end = min(len(stripped_lines), line_no + 3)
        window_text = "\n".join(stripped_lines[window_start:window_end])

        # Check 1: onlyReadsMemory() calls
        for m in RULE3_ONLY_READS_RE.finditer(code_line):
            expr = m.group(1).strip()
            # Sound CallBase/Function/MemoryEffects queries are allowed (they test
            # whether a call instruction writes memory, NOT whether a pointer arg aliases).
            if CALL_OR_MEM_RECEIVER_RE.search(expr) and "Argument" not in expr:
                continue
            if has_soundness_allow(raw_lines, line_no):
                res.audited += 1
                continue
            if NOALIAS_GUARD_RE.search(window_text):
                res.audited += 1
                continue
            res.violations.append(
                Violation(
                    rule=res.rule,
                    path=str(target),
                    line=line_no,
                    message=(
                        "Unguarded `onlyReadsMemory()` on non-CallBase value without `hasNoAliasAttr()` "
                        "(readonly argument may still alias a mutable pointer in the same loop)"
                    ),
                    snippet=raw_lines[line_no - 1].strip(),
                )
            )

        # Check 2: Attribute::ReadOnly queries without Attribute::NoAlias / hasNoAliasAttr()
        if RULE3_READONLY_ATTR_RE.search(code_line):
            if has_soundness_allow(raw_lines, line_no):
                res.audited += 1
            elif NOALIAS_GUARD_RE.search(window_text):
                res.audited += 1
            else:
                res.violations.append(
                    Violation(
                        rule=res.rule,
                        path=str(target),
                        line=line_no,
                        message=(
                            "Unguarded `Attribute::ReadOnly` check without `hasNoAliasAttr()` / "
                            "`Attribute::NoAlias` in CJSimpleRangeAnalysis"
                        ),
                        snippet=raw_lines[line_no - 1].strip(),
                    )
                )

    if res.violations:
        res.status = "FAIL"
    return res


# ---------------------------------------------------------------------------
# Rule 4: Runtime ZHeap SSOT & Non-Overlap + sched_live.cj Offset Drift
# ---------------------------------------------------------------------------

CJ_CONST_RE = re.compile(
    r"^\s*(?:public\s+)?const\s+([A-Z][A-Z0-9_]*)\s*(?::\s*[A-Za-z0-9_]+\s*)?=\s*(.+?)\s*$"
)
CJ_INT_SUFFIX_RE = re.compile(r"\b(0[xX][0-9a-fA-F_]+|[0-9][0-9_]*)(?:[uUiI](?:8|16|32|64|Native))\b")
CJ_WHEN_RE = re.compile(r"^\s*@When\[(.+)\]\s*$")

MASK64 = (1 << 64) - 1


def _cj_expr_to_py(expr: str) -> str:
    """Normalize a Cangjie constant integer expression into Python syntax."""
    s = expr.strip()
    # Strip trailing semicolon if any
    s = s.rstrip(";").strip()
    # Strip UInt64(...) / Int64(...) casts
    s = re.sub(r"\b(?:U?Int(?:8|16|32|64|Native))\s*\(", "(", s)
    # Strip integer type suffixes like 4095u64, 0x70u64, 1u32
    s = CJ_INT_SUFFIX_RE.sub(lambda m: m.group(1).replace("_", ""), s)
    # Replace bitwise NOT `!` (not `!=`) with Python `~`
    s = re.sub(r"!(?!=)", "~", s)
    return s


def eval_cj_int_expr(expr: str, env: Dict[str, int]) -> Optional[int]:
    """Safely evaluate a Cangjie constant integer expression using AST."""
    py_expr = _cj_expr_to_py(expr)
    try:
        node = ast.parse(py_expr, mode="eval").body
    except SyntaxError:
        return None

    def _eval(n: ast.AST) -> int:
        if isinstance(n, ast.Constant) and isinstance(n.value, int) and not isinstance(n.value, bool):
            return int(n.value)
        if isinstance(n, ast.Name):
            if n.id not in env:
                raise KeyError(n.id)
            return env[n.id]
        if isinstance(n, ast.UnaryOp):
            v = _eval(n.operand)
            if isinstance(n.op, ast.UAdd):
                return v
            if isinstance(n.op, ast.USub):
                return -v
            if isinstance(n.op, ast.Invert):
                return (~v) & MASK64
            raise ValueError("unsupported unary op")
        if isinstance(n, ast.BinOp):
            l = _eval(n.left)
            r = _eval(n.right)
            if isinstance(n.op, ast.Add):
                return l + r
            if isinstance(n.op, ast.Sub):
                return l - r
            if isinstance(n.op, ast.Mult):
                return l * r
            if isinstance(n.op, ast.FloorDiv) or isinstance(n.op, ast.Div):
                return l // r
            if isinstance(n.op, ast.Mod):
                return l % r
            if isinstance(n.op, ast.LShift):
                return l << r
            if isinstance(n.op, ast.RShift):
                return l >> r
            if isinstance(n.op, ast.BitAnd):
                return l & r
            if isinstance(n.op, ast.BitOr):
                return l | r
            if isinstance(n.op, ast.BitXor):
                return l ^ r
            raise ValueError("unsupported binary op")
        raise ValueError(f"unsupported ast node: {type(n).__name__}")

    try:
        return _eval(node)
    except (KeyError, ValueError, ZeroDivisionError):
        return None


def resolve_consts_iteratively(raw_consts: Dict[str, str], seed_env: Optional[Dict[str, int]] = None) -> Dict[str, int]:
    env: Dict[str, int] = dict(seed_env or {})
    for _ in range(16):
        progressed = False
        for name, expr in raw_consts.items():
            if name in env:
                continue
            val = eval_cj_int_expr(expr, env)
            if val is not None:
                env[name] = val
                progressed = True
        if not progressed:
            break
    return env


def zheap_field_size_bytes(name: str, env: Dict[str, int]) -> int:
    """Return the known byte footprint of a ZHeap field (default 8B for scalar words)."""
    z_max_mut = env.get("Z_MAX_MUTATORS", 2048)
    z_stripes = env.get("Z_STRIPES", 8)
    zw_size = env.get("ZW_SIZE", 64)
    z_mark_cache_bytes = env.get("Z_MARK_CACHE_BYTES", 32768)

    known_sizes: Dict[str, int] = {
        "ZH_DRIVER_TLS": 16,           # {young, old} ZMarkThreadLocalStacks*
        "ZH_TARGET_SMALL": 128,        # 16 ages * 8B
        "ZH_TARGET_MEDIUM": 128,       # 16 ages * 8B
        "ZH_COLOR": 56,                # 7 words of ZColorState
        "ZH_STACK_HEAD": 48,           # embedded stack-snapshot head
        "ZH_WEAK_SURVIVORS": 64,       # 8 shards * 8B
        "ZH_CACHE_LIST": 32,           # IntrusiveList (head:16 + count:8 + nodeOffset:8)
        "ZH_VMEM_LIST": 32,            # IntrusiveList
        "ZH_HS_OP": 48,                # HandshakeOperation
        "ZH_HS_REGISTRY": 64,          # HandshakeRegistry
        "ZH_HS_DRIVER": 128,           # HandshakeDriver
        "ZH_HS_POLL_SLOTS": z_max_mut * 8,
        "ZH_HS_STATES": z_max_mut * 8,
        "ZH_HS_SCRATCH": z_max_mut * 8,
        "ZH_MUTATORS": z_max_mut * 8,
        "ZH_WORKERS": z_stripes * zw_size,
        "ZH_WORKER_TARGETS": z_stripes * 128,
        "ZH_MARK_CACHES": z_stripes * z_mark_cache_bytes,
        "ZH_CACHE_BINS": 288,          # mask(8) + 32 bucket heads(256) + pad(24)
        "ZH_VMEM_BINS": 288,           # mask(8) + 32 bucket heads(256) + pad(24)
    }
    return known_sizes.get(name, 8)


def _when_matches(when_cond: Optional[str], arch: str, os_name: str) -> bool:
    if not when_cond:
        return True
    cond = when_cond.strip()
    parts = [p.strip() for p in cond.split("&&")]
    for part in parts:
        m = re.match(r'^(arch|os)\s*(==|!=)\s*"([^"]+)"$', part)
        if not m:
            continue
        key, op, val = m.group(1), m.group(2), m.group(3)
        actual = arch if key == "arch" else os_name
        if op == "==" and actual != val:
            return False
        if op == "!=" and actual == val:
            return False
    return True


def parse_cj_consts_for_target(
    path: pathlib.Path, arch: str = "x86_64", os_name: str = "Linux"
) -> List[Tuple[str, str, int, Optional[str]]]:
    """Parse top-level const declarations in a .cj file matching (arch, os_name)."""
    raw = path.read_text(encoding="utf-8", errors="replace")
    stripped = strip_c_comments_preserve_lines(raw)
    results: List[Tuple[str, str, int, Optional[str]]] = []
    pending_when: Optional[str] = None
    for line_no, line in enumerate(stripped.splitlines(), 1):
        wm = CJ_WHEN_RE.match(line)
        if wm:
            pending_when = wm.group(1)
            continue
        if not line.strip():
            continue
        cm = CJ_CONST_RE.match(line)
        if cm:
            name, expr = cm.group(1), cm.group(2)
            if _when_matches(pending_when, arch, os_name):
                results.append((name, expr, line_no, pending_when))
            pending_when = None
        else:
            pending_when = None
    return results


# Canonical mirror relationships between external Z_CJT_* / CJT_* / Z_MGR_*
# offset constants and sched_live.cj's single source of truth.
SCHED_MIRROR_EXPECTATIONS: Dict[str, str] = {
    "Z_CJT_TLS": "CJT_TOTAL_ALLOC - CJT_BASE",
    "Z_CJT_ALL": "CJT_OFF_ALL_PREV - CJT_BASE",
    "Z_CJT_TOP": "CJT_OFF_STK_TOP - CJT_BASE",
    "Z_CJT_BASE": "CJT_OFF_STK_BASE - CJT_BASE",
    "Z_CJT_ARGS": "CJT_OFF_ARG_START - CJT_BASE",
    "Z_CJT_ROOT_LOCK": "CJT_OFF_ROOT_LOCK - CJT_BASE",
    "Z_CJT_STATE": "CJT_OFF_STATE - CJT_BASE",
    "Z_CJT_ARG_SIZE": "CJT_OFF_ARG_SIZE - CJT_BASE",
    "Z_CJT_MUTATOR": "CJT_OFF_MUTATOR - CJT_BASE",
    "Z_CJT_ROOT_COLOR": "CJT_OFF_ROOT_COLOR - CJT_BASE",
    "Z_CJT_ID": "CJT_OFF_ID - CJT_BASE",
    "Z_CTX_SIZE": "CJT_CTX_SIZE",
    "Z_CTX_FP": "CJT_CTX_FP_OFF - CJT_OFF_CONTEXT",
    "CJT_TLS": "CJT_TOTAL_ALLOC",
}

NON_OFFSET_SCHED_PREFIXES = (
    "CJT_FLAG_",
    "CJT_STATE_",
    "CJT_SHARDS",
    "CJT_MAX_",
    "CJT_MIN_",
    "CJT_DEFAULT_",
    "CJT_STACK_",
)


def check_rule4_runtime_ssot(rt_dir: pathlib.Path) -> RuleResult:
    res = RuleResult(rule="R4:runtime-zheap-and-sched-ssot", status="PASS")
    zgc_dir = rt_dir / "packages" / "rt_zgc_cycle" / "src"
    sched_live = rt_dir / "packages" / "rt_sched" / "sched_live.cj"
    pkgs_dir = rt_dir / "packages"

    if not zgc_dir.is_dir():
        res.status = "FAIL"
        res.violations.append(
            Violation(res.rule, str(zgc_dir), 0, "packages/rt_zgc_cycle/src directory not found")
        )
        return res

    # --- Part 4a & 4b: ZHeap SSOT and strict non-overlap ---
    cj_files = sorted(zgc_dir.glob("*.cj"))
    res.checked += len(cj_files)

    all_consts_raw: Dict[str, str] = {}
    zh_defs: List[Tuple[str, str, pathlib.Path, int]] = []
    seen_zh: Dict[str, Tuple[pathlib.Path, int]] = {}

    for path in cj_files:
        for name, expr, line_no, _ in parse_cj_consts_for_target(path):
            if name not in all_consts_raw:
                all_consts_raw[name] = expr
            if name.startswith("ZH_"):
                zh_defs.append((name, expr, path, line_no))
                if path.name != "z_heap.cj":
                    res.violations.append(
                        Violation(
                            rule=res.rule,
                            path=str(path),
                            line=line_no,
                            message=(
                                f"ZHeap SSOT violation: `{name}` defined outside `z_heap.cj` "
                                "(consolidate all ZH_* offsets into packages/rt_zgc_cycle/src/z_heap.cj)"
                            ),
                            snippet=f"const {name} = {expr}",
                        )
                    )
                if name in seen_zh:
                    prev_p, prev_ln = seen_zh[name]
                    res.violations.append(
                        Violation(
                            rule=res.rule,
                            path=str(path),
                            line=line_no,
                            message=f"Duplicate ZHeap constant `{name}` (previously defined at {prev_p.name}:{prev_ln})",
                            snippet=f"const {name} = {expr}",
                        )
                    )
                else:
                    seen_zh[name] = (path, line_no)

    env = resolve_consts_iteratively(all_consts_raw)

    # Check strict non-overlapping intervals for all resolved ZH_* offsets
    intervals: List[Tuple[int, int, str, pathlib.Path, int]] = []
    block_bytes: Optional[int] = env.get("ZH_BLOCK_BYTES")
    for name, expr, path, line_no in zh_defs:
        if name == "ZH_BLOCK_BYTES":
            continue
        if name not in env:
            res.violations.append(
                Violation(
                    rule=res.rule,
                    path=str(path),
                    line=line_no,
                    message=f"Unable to statically evaluate ZHeap offset `{name} = {expr}`",
                    snippet=f"const {name} = {expr}",
                )
            )
            continue
        start = env[name]
        size = zheap_field_size_bytes(name, env)
        end = start + size
        if start < 0:
            res.violations.append(
                Violation(
                    rule=res.rule,
                    path=str(path),
                    line=line_no,
                    message=f"Negative ZHeap offset `{name}` = {start}",
                )
            )
        if block_bytes is not None and end > block_bytes:
            res.violations.append(
                Violation(
                    rule=res.rule,
                    path=str(path),
                    line=line_no,
                    message=(
                        f"ZHeap field `{name}` [{start}..{end}) exceeds ZH_BLOCK_BYTES ({block_bytes})"
                    ),
                )
            )
        intervals.append((start, end, name, path, line_no))

    intervals.sort(key=lambda t: (t[0], t[1], t[2]))
    for idx in range(len(intervals) - 1):
        s1, e1, n1, p1, ln1 = intervals[idx]
        s2, e2, n2, p2, ln2 = intervals[idx + 1]
        if s2 < e1:
            res.violations.append(
                Violation(
                    rule=res.rule,
                    path=str(p2),
                    line=ln2,
                    message=(
                        f"ZHeap offset overlap: `{n1}` [{s1}..{e1}) ({p1.name}:{ln1}) "
                        f"overlaps `{n2}` [{s2}..{e2}) ({p2.name}:{ln2})"
                    ),
                )
            )

    res.notes.append(
        f"ZHeap fields checked: {len(intervals)}, ZH_BLOCK_BYTES={block_bytes}"
    )

    # --- Part 4c: CJT_* / Z_CJT_* / Z_MGR_* / Z_CTX_* drift vs sched_live.cj ---
    if not sched_live.is_file():
        res.status = "FAIL"
        res.violations.append(
            Violation(res.rule, str(sched_live), 0, "packages/rt_sched/sched_live.cj not found")
        )
        return res

    # Build canonical sched_live.cj environments for x86_64/Linux and aarch64/Linux
    sched_envs: Dict[Tuple[str, str], Dict[str, int]] = {}
    for arch, os_name in [("x86_64", "Linux"), ("aarch64", "Linux")]:
        raw_map = {
            name: expr
            for name, expr, _, _ in parse_cj_consts_for_target(sched_live, arch=arch, os_name=os_name)
        }
        sched_envs[(arch, os_name)] = resolve_consts_iteratively(raw_map)

    other_cj_files = sorted(
        p for p in pkgs_dir.rglob("*.cj")
        if p.is_file() and p.resolve() != sched_live.resolve()
    )
    res.checked += len(other_cj_files)

    mirrors_checked = 0
    for path in other_cj_files:
        raw_lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        for arch, os_name in [("x86_64", "Linux"), ("aarch64", "Linux")]:
            s_env = sched_envs[(arch, os_name)]
            local_defs = parse_cj_consts_for_target(path, arch=arch, os_name=os_name)
            local_raw = {n: e for n, e, _, _ in local_defs}
            combined_env = resolve_consts_iteratively(local_raw, seed_env=s_env)

            for name, expr, line_no, _ in local_defs:
                if not (
                    name.startswith("Z_CJT_")
                    or name.startswith("Z_MGR_")
                    or name.startswith("Z_CTX_")
                    or name.startswith("CJT_")
                ):
                    continue
                if any(name.startswith(pfx) for pfx in NON_OFFSET_SCHED_PREFIXES):
                    continue
                if has_soundness_allow(raw_lines, line_no):
                    res.audited += 1
                    continue

                expected_expr: Optional[str] = None
                if name in SCHED_MIRROR_EXPECTATIONS:
                    expected_expr = SCHED_MIRROR_EXPECTATIONS[name]
                elif name.startswith("Z_MGR_"):
                    mgr_canon = "MGR_OFF_" + name[len("Z_MGR_"):]
                    if mgr_canon in s_env:
                        expected_expr = mgr_canon
                elif name == "CJT_SP":
                    expected_expr = (
                        "CJT_OFF_CONTEXT" if arch == "x86_64" else "CJT_OFF_CONTEXT + 0x70u64"
                    )
                elif name == "Z_CTX_SP":
                    expected_expr = "0u64" if arch == "x86_64" else "0x70u64"
                elif name.startswith("CJT_OFF_") and name in s_env:
                    expected_expr = name

                if expected_expr is not None:
                    actual_val = combined_env.get(name)
                    expected_val = eval_cj_int_expr(expected_expr, s_env)
                    mirrors_checked += 1
                    if actual_val is None or expected_val is None or actual_val != expected_val:
                        # Avoid duplicate reporting across identical arches
                        msg = (
                            f"Sched offset drift [{arch}/{os_name}]: `{name}` = {actual_val} "
                            f"(expr `{expr}`), expected {expected_val} from sched_live.cj (`{expected_expr}`)"
                        )
                        if not any(
                            v.path == str(path) and v.line == line_no and v.message == msg
                            for v in res.violations
                        ):
                            res.violations.append(
                                Violation(res.rule, str(path), line_no, msg, f"const {name} = {expr}")
                            )
                elif name.startswith("Z_CJT_") or name.startswith("Z_MGR_"):
                    # Any unmapped Z_CJT_* / Z_MGR_* hardcoded mirror is a drift hazard
                    msg = (
                        f"Untracked scheduler offset mirror `{name} = {expr}` outside sched_live.cj "
                        "(import public constant from rt_sched instead of duplicating magic offsets)"
                    )
                    if not any(v.path == str(path) and v.line == line_no for v in res.violations):
                        res.violations.append(
                            Violation(res.rule, str(path), line_no, msg, f"const {name} = {expr}")
                        )

    res.notes.append(f"sched_live.cj mirror checks: {mirrors_checked}")
    if res.violations:
        res.status = "FAIL"
    return res


# ---------------------------------------------------------------------------
# Rule 5: No securec / libboundscheck in stdlib / stdx
# ---------------------------------------------------------------------------

RULE5_C_PATTERNS = [
    (re.compile(r'#\s*include\s*[<"](?:[^>"]*/)?securec\.h[>"]'), "securec.h include"),
    (
        re.compile(
            r"\b(memcpy_s|memset_s|sprintf_s|snprintf_s|strcpy_s|strncpy_s|strcat_s|memmove_s|vsprintf_s|vsnprintf_s)\b"
        ),
        "securec *_s function",
    ),
    (re.compile(r"\b(?:lib)?boundscheck\b"), "libboundscheck reference"),
]

RULE5_BUILD_PATTERNS = [
    (re.compile(r"\bsecurec\.h\b"), "securec.h reference in build script"),
    (re.compile(r"(?:-l|\blib)?boundscheck\b"), "boundscheck library reference in build script"),
]

RULE5_CJ_PATTERNS = [
    (
        re.compile(
            r"\bforeign\s+func\s+(memcpy_s|memset_s|sprintf_s|snprintf_s|strcpy_s|strncpy_s|strcat_s|memmove_s)\b"
        ),
        "foreign securec *_s declaration",
    ),
    (re.compile(r"\bsecurec\.h\b"), "securec.h reference in Cangjie source"),
    (re.compile(r"\b(?:lib)?boundscheck\b"), "libboundscheck reference in Cangjie source"),
]

SKIP_DIRS = {".git", "target", "output", "__pycache__", ".cache", "node_modules"}
NEGATIVE_ASSERT_RE = re.compile(r"\bassertNotIn\b|CHECK-NOT:|ATTR-NOT:")


def check_rule5_no_securec(dirs: Sequence[Tuple[str, pathlib.Path]]) -> RuleResult:
    res = RuleResult(rule="R5:no-securec-boundscheck", status="PASS")
    for label, root in dirs:
        if not root.is_dir():
            res.status = "FAIL"
            res.violations.append(
                Violation(res.rule, str(root), 0, f"{label} directory not found")
            )
            continue

        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
            for fname in sorted(filenames):
                path = pathlib.Path(dirpath) / fname
                suffix = path.suffix.lower()
                is_c = suffix in {".c", ".cc", ".cpp", ".cxx", ".h", ".hpp", ".hxx"}
                is_cj = suffix == ".cj"
                is_build = (
                    fname in {"CMakeLists.txt", "Makefile", "GNUmakefile", "cjpm.toml"}
                    or suffix in {".cmake", ".mk", ".sh", ".py"}
                )
                if not (is_c or is_cj or is_build):
                    continue

                res.checked += 1
                raw = path.read_text(encoding="utf-8", errors="replace")
                raw_lines = raw.splitlines()
                if is_c or is_cj:
                    stripped_lines = strip_c_comments_preserve_lines(raw).splitlines()
                    patterns = RULE5_C_PATTERNS if is_c else RULE5_CJ_PATTERNS
                else:
                    stripped_lines = strip_hash_comments_preserve_lines(raw).splitlines()
                    patterns = RULE5_BUILD_PATTERNS

                for line_no, code_line in enumerate(stripped_lines, 1):
                    # Skip unit-test negative assertions (e.g., assertNotIn("-lboundscheck", cmd))
                    if is_build and fname.startswith("test_") and NEGATIVE_ASSERT_RE.search(code_line):
                        continue
                    for pat, desc in patterns:
                        if not pat.search(code_line):
                            continue
                        if has_soundness_allow(raw_lines, line_no):
                            res.audited += 1
                            continue
                        res.violations.append(
                            Violation(
                                rule=res.rule,
                                path=str(path),
                                line=line_no,
                                message=f"Forbidden {desc} in {label}",
                                snippet=raw_lines[line_no - 1].strip(),
                            )
                        )
                        break

    if res.violations:
        res.status = "FAIL"
    return res


# ---------------------------------------------------------------------------
# Self-Test Suite (RED -> GREEN positive & negative proofs for ALL 5 rules)
# ---------------------------------------------------------------------------

def _write(path: pathlib.Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def run_self_tests() -> bool:
    print("[SELF-TEST] Verifying positive (RED) & negative (GREEN) controls for all 5 rules...")
    failures: List[str] = []

    def expect(name: str, cond: bool, detail: str = "") -> None:
        if cond:
            print(f"  [PASS] {name}")
        else:
            msg = f"  [FAIL] {name}" + (f": {detail}" if detail else "")
            print(msg)
            failures.append(msg)

    with tempfile.TemporaryDirectory(prefix="cj_inv_selftest_") as td_str:
        td = pathlib.Path(td_str)

        # ---- Rule 1: RED & GREEN ----
        r1_bad = td / "r1_bad"
        _write(
            r1_bad / "llvm_passes/lib/Transforms/IPO/CJPartialEscapeAnalysis.cpp",
            'bool bad1(StructType *ArrayBaseType) { return ArrayBaseType->getName() != "ArrayBase"; }\n'
            'bool bad2(StructType *ST) { return ST->getName().starts_with("ObjLayout."); }\n'
            'bool bad3(StructType *ST) { return ST->getStructName().starts_with("ArrayLayout."); }\n',
        )
        res = check_rule1_struct_type_names(r1_bad)
        expect(
            "R1 RED: catches ArrayBase / ObjLayout. / ArrayLayout. getName() comparisons",
            res.status == "FAIL" and len(res.violations) == 3,
            f"status={res.status} count={len(res.violations)}",
        )

        r1_good = td / "r1_good"
        _write(
            r1_good / "llvm_passes/lib/Transforms/IPO/CJPartialEscapeAnalysis.cpp",
            '// Comment mentioning ArrayBaseType->getName() == "ArrayBase" must be ignored\n'
            '// SOUNDNESS-ALLOW: structural fallback immediately below\n'
            'bool ok(StructType *ST) { return ST->getName() == "ArrayBase"; }\n',
        )
        res = check_rule1_struct_type_names(r1_good, strict=True)
        expect(
            "R1 GREEN: allows comments and explicit SOUNDNESS-ALLOW annotations",
            res.status == "PASS" and len(res.violations) == 0,
            f"violations={res.violations}",
        )

        # ---- Rule 2: RED & GREEN ----
        r2_bad = td / "r2_bad"
        _write(
            r2_bad / "llvm_passes/lib/CJFillMetadata.cpp",
            'void f(Function &F, LLVMContext &C) {\n'
            '  F.addFnAttr(Attribute::get(C, Attribute::AllocKind, static_cast<uint64_t>(AllocFnKind::Alloc)));\n'
            '  const char *s = "allockind(\\"alloc\\")";\n'
            '  F.addFnAttr(Attribute::getWithAllocKind(C, AllocFnKind::Alloc));\n'
            '}\n',
        )
        res = check_rule2_no_allockind_alloc(r2_bad)
        expect(
            "R2 RED: catches Attribute::AllocKind / AllocFnKind::Alloc / getWithAllocKind",
            res.status == "FAIL" and len(res.violations) >= 2,
            f"status={res.status} count={len(res.violations)}",
        )

        r2_good = td / "r2_good"
        _write(
            r2_good / "llvm_passes/lib/CJFillMetadata.cpp",
            '// Never attach allockind("alloc") to CJ_MCC_NewObject\n'
            'enum class FreshZgcAllocKind { Object, Array };\n'
            'void ok(Function &F, LLVMContext &C) { F.addRetAttr(Attribute::NoAlias); }\n',
        )
        res = check_rule2_no_allockind_alloc(r2_good)
        expect(
            "R2 GREEN: ignores comments and unrelated FreshZgcAllocKind enum",
            res.status == "PASS" and len(res.violations) == 0,
            f"violations={res.violations}",
        )

        # ---- Rule 3: RED & GREEN ----
        r3_bad = td / "r3_bad"
        _write(
            r3_bad / "llvm_passes/lib/Transforms/Scalar/CJSimpleRangeAnalysis.cpp",
            'bool bad(const Value *LoadBase, Argument *Arg) {\n'
            '  bool a = isa<Argument>(LoadBase) && cast<Argument>(LoadBase)->onlyReadsMemory();\n'
            '  bool b = Arg->onlyReadsMemory();\n'
            '  return a || b;\n'
            '}\n',
        )
        res = check_rule3_range_analysis_readonly(r3_bad)
        expect(
            "R3 RED: catches unguarded Argument onlyReadsMemory() without hasNoAliasAttr()",
            res.status == "FAIL" and len(res.violations) == 2,
            f"status={res.status} count={len(res.violations)}",
        )

        r3_good = td / "r3_good"
        _write(
            r3_good / "llvm_passes/lib/Transforms/Scalar/CJSimpleRangeAnalysis.cpp",
            'bool ok(CallBase *CB, Argument *Arg) {\n'
            '  if (CB->onlyReadsMemory() || CB->doesNotAccessMemory()) return true;\n'
            '  return Arg->onlyReadsMemory() && Arg->hasNoAliasAttr();\n'
            '}\n',
        )
        res = check_rule3_range_analysis_readonly(r3_good)
        expect(
            "R3 GREEN: allows CallBase::onlyReadsMemory() and noalias-guarded Argument::onlyReadsMemory()",
            res.status == "PASS" and len(res.violations) == 0,
            f"violations={res.violations}",
        )

        # ---- Rule 4: RED (SSOT, Overlap, Overflow, Sched Drift) & GREEN ----
        sched_fixture = (
            'public const COARGS_SIZE_MAX: UInt64 = 40u64\n'
            '@When[arch == "x86_64" && os != "Windows"]\n'
            'const CJT_CTX_SIZE: UInt64 = 72u64\n'
            '@When[arch == "aarch64"]\n'
            'const CJT_CTX_SIZE: UInt64 = 192u64\n'
            'const CJT_OFF_CONTEXT: UInt64 = 24u64\n'
            '@When[arch == "x86_64"]\n'
            'const CJT_CTX_FP_OFF: UInt64 = CJT_OFF_CONTEXT + 0x08u64\n'
            '@When[arch == "aarch64"]\n'
            'const CJT_CTX_FP_OFF: UInt64 = CJT_OFF_CONTEXT + 0x58u64\n'
            'const CJT_BASE: UInt64 = CJT_OFF_CONTEXT + CJT_CTX_SIZE\n'
            'const CJT_OFF_ALL_PREV: UInt64 = CJT_BASE + 24u64\n'
            'const CJT_OFF_STK_TOP: UInt64 = CJT_BASE + 56u64\n'
            'const CJT_OFF_STK_BASE: UInt64 = CJT_BASE + 72u64\n'
            'const CJT_OFF_ARG_START: UInt64 = CJT_BASE + 144u64\n'
            'const CJT_OFF_ROOT_LOCK: UInt64 = CJT_BASE + 184u64\n'
            'const CJT_OFF_ARG_BUF: UInt64 = CJT_BASE + 368u64\n'
            'const CJT_TOTAL_ALLOC: UInt64 = CJT_OFF_ARG_BUF + COARGS_SIZE_MAX\n'
            'const MGR_OFF_INIT: UInt64 = 0u64\n'
        )
        r4_bad = td / "r4_bad"
        _write(r4_bad / "packages/rt_sched/sched_live.cj", sched_fixture)
        _write(
            r4_bad / "packages/rt_zgc_cycle/src/z_heap.cj",
            'public const ZH_HEAP_BASE: UInt64 = 0u64\n'
            'public const ZH_COLOR: UInt64 = 1024u64\n'
            'public const ZH_CLASH: UInt64 = 1040u64\n'
            'public const ZH_OOB: UInt64 = 4096u64\n'
            'public const ZH_BLOCK_BYTES: UInt64 = 4096u64\n',
        )
        _write(
            r4_bad / "packages/rt_zgc_cycle/src/z_driver.cj",
            'const ZH_SCATTERED = 1216u64\n',
        )
        _write(
            r4_bad / "packages/rt_zgc_cycle/src/z_roots_live.cj",
            'const Z_CJT_ROOT_LOCK = 192u64\n'
            'const Z_MGR_INIT = 8u64\n',
        )
        res = check_rule4_runtime_ssot(r4_bad)
        msgs = "\n".join(v.message for v in res.violations)
        expect(
            "R4 RED: catches scattered ZH_*, overlapping ZHeap range, OOB, and Z_CJT/Z_MGR drift",
            (
                res.status == "FAIL"
                and "outside `z_heap.cj`" in msgs
                and "ZHeap offset overlap" in msgs
                and "exceeds ZH_BLOCK_BYTES" in msgs
                and "Z_CJT_ROOT_LOCK" in msgs
                and "Z_MGR_INIT" in msgs
            ),
            f"msgs={msgs}",
        )

        r4_good = td / "r4_good"
        _write(r4_good / "packages/rt_sched/sched_live.cj", sched_fixture)
        _write(
            r4_good / "packages/rt_zgc_cycle/src/z_heap.cj",
            'public const ZH_HEAP_BASE: UInt64 = 0u64\n'
            'public const ZH_COLOR: UInt64 = 1024u64\n'
            'public const ZH_LOAD_BAD: UInt64 = 1080u64\n'
            'public const ZH_BLOCK_BYTES: UInt64 = 4096u64\n',
        )
        _write(
            r4_good / "packages/rt_zgc_cycle/src/z_roots_live.cj",
            'const Z_CJT_ROOT_LOCK = 184u64\n'
            'const Z_MGR_INIT = 0u64\n',
        )
        res = check_rule4_runtime_ssot(r4_good)
        expect(
            "R4 GREEN: passes centralized non-overlapping ZHeap and synced sched offsets",
            res.status == "PASS" and len(res.violations) == 0,
            f"violations={res.violations}",
        )

        # ---- Rule 5: RED & GREEN ----
        r5_bad = td / "r5_bad"
        _write(
            r5_bad / "src/bad.c",
            '#include "securec.h"\n'
            'void f(char *d, const char *s) { memcpy_s(d, 8, s, 8); memset_s(d, 8, 0, 8); sprintf_s(d, 8, "%s", s); }\n',
        )
        _write(r5_bad / "CMakeLists.txt", "target_link_libraries(foo PRIVATE boundscheck)\n")
        _write(
            r5_bad / "src/bad.cj",
            "foreign func memcpy_s(d: CPointer<UInt8>, dm: UIntNative, s: CPointer<UInt8>, n: UIntNative): Int32\n",
        )
        res = check_rule5_no_securec([("std-fixture", r5_bad)])
        expect(
            "R5 RED: catches securec.h, C memcpy_s/memset_s/sprintf_s, CMake boundscheck, and foreign func memcpy_s",
            res.status == "FAIL" and len(res.violations) == 4,
            f"status={res.status} count={len(res.violations)} violations={res.violations}",
        )

        r5_good = td / "r5_good"
        _write(r5_good / "src/good.c", '#include <string.h>\n// No securec.h here\nvoid f(char *d, const char *s) { memcpy(d, s, 8); }\n')
        _write(
            r5_good / "src/native.cj",
            "foreign func memcpy(d: CPointer<UInt8>, s: CPointer<UInt8>, n: UIntNative): CPointer<UInt8>\n"
            "unsafe func memcpy_s(d: CPointer<UInt8>, dm: UIntNative, s: CPointer<UInt8>, n: UIntNative): Int32 { return 0 }\n",
        )
        _write(r5_good / "build/test_build.py", 'self.assertNotIn(" -lboundscheck", host_cmd)\n')
        res = check_rule5_no_securec([("std-fixture", r5_good)])
        expect(
            "R5 GREEN: allows pure-Cangjie memcpy_s wrapper, comments, and negative boundscheck assertions",
            res.status == "PASS" and len(res.violations) == 0,
            f"violations={res.violations}",
        )

    if failures:
        print(f"[SELF-TEST] FAILED ({len(failures)} failures)")
        return False
    print("[SELF-TEST] ALL 10 POSITIVE & NEGATIVE CONTROLS PASSED!")
    return True


# ---------------------------------------------------------------------------
# Main CLI
# ---------------------------------------------------------------------------

def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        description="Permanent CI Structural Invariant Checker for Cangjie (Rules 1-5)."
    )
    ap.add_argument(
        "--cjcj-dir",
        default=None,
        help="Path to cjcj repo root (default: auto-detected from script location).",
    )
    ap.add_argument(
        "--rt-dir",
        default=None,
        help="Optional path to cjcj-runtime repo root (enables Rule 4: ZHeap SSOT & sched offset check).",
    )
    ap.add_argument(
        "--std-dir",
        default=None,
        help="Optional path to stdlib directory (enables Rule 5: no securec/boundscheck).",
    )
    ap.add_argument(
        "--stdx-dir",
        default=None,
        help="Optional path to stdx directory (enables Rule 5: no securec/boundscheck).",
    )
    ap.add_argument(
        "--strict",
        action="store_true",
        help="Disable audited baseline for Rule 1 (require explicit // SOUNDNESS-ALLOW: on every site).",
    )
    ap.add_argument(
        "--self-test",
        action="store_true",
        help="Run positive (RED) and negative (GREEN) self-tests proving every rule catches violations.",
    )
    ap.add_argument(
        "--json",
        action="store_true",
        help="Emit machine-readable JSON report to stdout.",
    )
    args = ap.parse_args(argv)

    if args.self_test:
        return 0 if run_self_tests() else 1

    t0 = time.monotonic()
    if args.cjcj_dir:
        cjcj_dir = pathlib.Path(args.cjcj_dir).resolve()
    else:
        cjcj_dir = pathlib.Path(__file__).resolve().parents[2]

    results: List[RuleResult] = [
        check_rule1_struct_type_names(cjcj_dir, strict=args.strict),
        check_rule2_no_allockind_alloc(cjcj_dir),
        check_rule3_range_analysis_readonly(cjcj_dir),
    ]

    if args.rt_dir:
        results.append(check_rule4_runtime_ssot(pathlib.Path(args.rt_dir).resolve()))
    else:
        results.append(RuleResult("R4:runtime-zheap-and-sched-ssot", "SKIP", notes=["pass --rt-dir to enable"]))

    r5_dirs: List[Tuple[str, pathlib.Path]] = []
    if args.std_dir:
        r5_dirs.append(("stdlib", pathlib.Path(args.std_dir).resolve()))
    if args.stdx_dir:
        r5_dirs.append(("stdx", pathlib.Path(args.stdx_dir).resolve()))
    if r5_dirs:
        results.append(check_rule5_no_securec(r5_dirs))
    else:
        results.append(RuleResult("R5:no-securec-boundscheck", "SKIP", notes=["pass --std-dir/--stdx-dir to enable"]))

    elapsed_ms = int((time.monotonic() - t0) * 1000)
    overall_ok = all(r.status != "FAIL" for r in results)

    if args.json:
        payload = {
            "ok": overall_ok,
            "elapsed_ms": elapsed_ms,
            "cjcj_dir": str(cjcj_dir),
            "results": [
                {
                    "rule": r.rule,
                    "status": r.status,
                    "checked": r.checked,
                    "audited": r.audited,
                    "notes": r.notes,
                    "violations": [
                        {
                            "path": v.path,
                            "line": v.line,
                            "message": v.message,
                            "snippet": v.snippet,
                        }
                        for v in r.violations
                    ],
                }
                for r in results
            ],
        }
        print(json.dumps(payload, indent=2))
    else:
        print(f"=== Cangjie Structural Invariants ({elapsed_ms} ms) ===")
        for r in results:
            extra = []
            if r.checked:
                extra.append(f"files={r.checked}")
            if r.audited:
                extra.append(f"audited={r.audited}")
            if r.violations:
                extra.append(f"violations={len(r.violations)}")
            if r.notes:
                extra.extend(r.notes)
            info = f" ({', '.join(extra)})" if extra else ""
            print(f"[{r.status:4s}] {r.rule}{info}")
            for v in r.violations:
                loc = f"{v.path}:{v.line}" if v.line else v.path
                print(f"       -> {loc}: {v.message}")
                if v.snippet:
                    print(f"          {v.snippet}")
        print(f"RESULT: {'PASS' if overall_ok else 'FAIL'} ({elapsed_ms} ms)")

    return 0 if overall_ok else 1


if __name__ == "__main__":
    sys.exit(main())
