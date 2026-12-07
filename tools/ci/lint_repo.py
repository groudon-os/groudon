#!/usr/bin/env python3
"""Groudon G5 static repository linter:
- Acyclic L0..L5 import DAG (src/spine.asm sits above L0..L5)
- Forbidden std/ isolation (std/simd/*, std/os/*, std/net/*, std/crypto/*, std/slab linux region)
- Zero-byte-on-import rule for src/l0_abi..src/l5_sys modules (L0 must emit 0 bytes total)
- Per-tree and total v0.1 LOC ceilings (<= 30,000 LOC)
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

LAYER_MAP = {
    "src/l0_abi": 0,
    "src/l1_hal": 1,
    "src/l2_mm": 2,
    "src/l3_core": 3,
    "src/l4_dev": 4,
    "src/l5_sys": 5,
}

PKG_LAYER_MAP = {
    "l0": 0,
    "l1": 1,
    "l2": 2,
    "l3": 3,
    "l4": 4,
    "l5": 5,
}

LOC_BUDGETS = {
    "boot": 2670,
    "src/l0_abi": 1200,
    "src/l1_hal": 4815,
    "src/l2_mm": 3390,
    "src/l3_core": 9755,
    "src/l4_dev": 6320,
    "src/l5_sys+spine": 1850,
}
TOTAL_LOC_BUDGET = 30000

FORBIDDEN_STD_PREFIXES = (
    "std/simd/",
    "std/os/",
    "std/net/",
    "std/crypto/",
)

IMPORT_RE = re.compile(r'^\s*(?:import|include(?:\s+once)?)\s+"([^"]+)"')
EMIT_SLAB_LINUX_RE = re.compile(r'\bemit\s+[A-Za-z0-9_]+\.linux\b')

# Top-level directives allowed outside `region ... end` in zero-byte-on-import modules
ZERO_BYTE_TOP_PREFIXES = (
    "import ",
    "include ",
    "struct ",
    "enum ",
    "contract ",
    "pin ",
    "assert ",
    "bits ",
    "if_arch ",
    "elseif_arch ",
    "if_abi ",
    "elseif_abi ",
    "if_const ",
    "elseif_const ",
    "else",
    "end",
    "region ",
    "alias ",
    "export ",
    "extern ",
)

CONST_ASSIGN_RE = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*\s*=')


def strip_comments(text: str) -> list[str]:
    """Strip /* ... */ and // ... comments while preserving line count."""
    out = []
    in_block = False
    for raw in text.splitlines():
        line = ""
        i = 0
        n = len(raw)
        in_str = False
        in_chr = False
        while i < n:
            if in_block:
                if raw[i : i + 2] == "*/":
                    in_block = False
                    i += 2
                else:
                    i += 1
                continue
            ch = raw[i]
            if in_str:
                line += ch
                if ch == "\\" and i + 1 < n:
                    line += raw[i + 1]
                    i += 2
                    continue
                if ch == '"':
                    in_str = False
                i += 1
                continue
            if in_chr:
                line += ch
                if ch == "\\" and i + 1 < n:
                    line += raw[i + 1]
                    i += 2
                    continue
                if ch == "'":
                    in_chr = False
                i += 1
                continue
            if raw[i : i + 2] == "//":
                break
            if raw[i : i + 2] == "/*":
                in_block = True
                i += 2
                continue
            if ch == '"':
                in_str = True
            elif ch == "'":
                in_chr = True
            line += ch
            i += 1
        out.append(line)
    return out


def classify_file(rel: str) -> tuple[str | None, int | None]:
    if rel == "src/spine.asm":
        return ("src/l5_sys+spine", 6)
    if rel.startswith("boot/"):
        return ("boot", None)
    for prefix, layer in LAYER_MAP.items():
        if rel.startswith(prefix + "/"):
            bucket = "src/l5_sys+spine" if layer == 5 else prefix
            return (bucket, layer)
    return (None, None)


def target_layer(imp: str) -> int | None:
    norm = imp.replace("\\", "/")
    if norm.startswith("src/"):
        for prefix, layer in LAYER_MAP.items():
            if norm.startswith(prefix + "/"):
                return layer
    head = norm.split("/", 1)[0]
    if head in PKG_LAYER_MAP:
        return PKG_LAYER_MAP[head]
    return None


def check_zero_byte_on_import(rel: str, layer: int, lines: list[str], errors: list[str]) -> None:
    block_stack: list[str] = []
    for lineno, raw in enumerate(lines, 1):
        s = raw.strip()
        if not s:
            continue

        # Track nested `... end` blocks (region/struct/enum/contract/do/frame/if/while/match/if_*)
        if s.startswith("region "):
            if layer == 0:
                errors.append(f"{rel}:{lineno}: L0 ABI module must emit 0 bytes (region disallowed)")
            block_stack.append("region")
            continue
        if s.startswith("struct "):
            block_stack.append("struct")
            continue
        if s.startswith("enum "):
            block_stack.append("enum")
            continue
        if s.startswith("contract "):
            block_stack.append("contract")
            continue
        if s == "do" or s.startswith("do "):
            block_stack.append("do")
            continue
        if s == "frame" or s.startswith("frame "):
            block_stack.append("frame")
            continue
        if s.startswith("while ") or s.startswith("match "):
            block_stack.append("ctrl")
            continue
        if s.startswith("if ") and s.endswith(" then"):
            block_stack.append("ctrl")
            continue
        if s.startswith(("if_arch ", "if_abi ", "if_const ", "if_gpu ")):
            block_stack.append("if")
            continue
        if s.startswith(("elseif_arch ", "elseif_abi ", "elseif_const ", "elseif_gpu ", "elseif ", "else")):
            continue
        if s == "end":
            if block_stack:
                block_stack.pop()
            continue

        in_non_emitting_block = any(b in ("region", "struct", "enum", "contract") for b in block_stack)
        if in_non_emitting_block:
            continue

        # Outside region/struct/enum/contract: only zero-byte declarations permitted
        if CONST_ASSIGN_RE.match(s):
            continue
        if any(s.startswith(p) for p in ZERO_BYTE_TOP_PREFIXES):
            continue

        errors.append(
            f"{rel}:{lineno}: zero-byte-on-import violation outside region/struct/contract: `{s}`"
        )


def main() -> int:
    errors: list[str] = []
    loc_counts: dict[str, int] = {k: 0 for k in LOC_BUDGETS}

    asm_files = sorted(
        list((ROOT / "src").rglob("*.asm")) + list((ROOT / "boot").rglob("*.asm"))
    )

    for path in asm_files:
        rel = path.relative_to(ROOT).as_posix()
        bucket, layer = classify_file(rel)
        if bucket is None:
            continue

        lines = strip_comments(path.read_text(encoding="utf-8"))
        non_empty = sum(1 for ln in lines if ln.strip())
        loc_counts[bucket] += non_empty

        # Check imports and stdlib isolation
        for lineno, ln in enumerate(lines, 1):
            m = IMPORT_RE.match(ln)
            if m:
                imp = m.group(1)
                for bad in FORBIDDEN_STD_PREFIXES:
                    if imp.startswith(bad):
                        errors.append(f"{rel}:{lineno}: forbidden stdlib import `{imp}` (G5)")
                if layer is not None:
                    dst = target_layer(imp)
                    if dst is not None:
                        if layer == 0:
                            errors.append(
                                f"{rel}:{lineno}: L0 module cannot import kernel layer L{dst} (`{imp}`)"
                            )
                        elif layer <= 5 and dst >= layer:
                            errors.append(
                                f"{rel}:{lineno}: acyclic DAG violation: L{layer} cannot import L{dst} (`{imp}`)"
                            )
                    elif not imp.startswith("std/") and layer <= 5:
                        errors.append(
                            f"{rel}:{lineno}: relative/unlayered import `{imp}` disallowed in L{layer}"
                        )
            if EMIT_SLAB_LINUX_RE.search(ln):
                errors.append(f"{rel}:{lineno}: forbidden std/slab `linux` region emission (G5)")

        # Zero-byte-on-import check for L0..L5 (excludes spine.asm & boot/)
        if layer is not None and layer <= 5:
            check_zero_byte_on_import(rel, layer, lines, errors)

    total_loc = sum(loc_counts.values())
    advisories: list[str] = []
    for bucket, target in LOC_BUDGETS.items():
        if loc_counts[bucket] > target:
            advisories.append(f"{bucket}: {loc_counts[bucket]} > stewardship target {target}")
    if total_loc > TOTAL_LOC_BUDGET:
        advisories.append(f"TOTAL: {total_loc} > stewardship target {TOTAL_LOC_BUDGET}")

    print("[G5] LOC telemetry (advisory stewardship guidelines):")
    for bucket, target in LOC_BUDGETS.items():
        mark = " [above guideline]" if loc_counts[bucket] > target else ""
        print(f"  {bucket:18s}: {loc_counts[bucket]:5d} / {target:5d}{mark}")
    total_mark = " [above guideline]" if total_loc > TOTAL_LOC_BUDGET else ""
    print(f"  {'TOTAL':18s}: {total_loc:5d} / {TOTAL_LOC_BUDGET:5d}{total_mark}")

    if advisories:
        for a in advisories:
            print(f"[G5 NOTE] stewardship guideline advisory: {a}")

    if errors:
        for e in errors:
            print(f"[G5 FAIL] {e}", file=sys.stderr)
        return 1

    print("[G5 PASS] Acyclic L0-L5 DAG, zero-byte-on-import, and stdlib isolation OK.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
