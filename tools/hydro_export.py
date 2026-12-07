#!/usr/bin/env python3
"""Inject `// hydro: function ...` ABI annotations from a `.hydro` source into its compiled `.asm`.

Allows any Hydro module to `import "path/to/mod.asm" as mod` with full static type checking.
Reads `// export: function name(...)...` comments from the `.hydro` file and places matching
`// hydro: function name(...)...` lines directly above each `contract name` block in the `.asm`.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: hydro_export.py <in.hydro> <in_out.asm>", file=sys.stderr)
        return 2
    src = Path(sys.argv[1]).read_text()
    asm_path = Path(sys.argv[2])
    asm = asm_path.read_text()

    exports: dict[str, str] = {}
    for line in src.splitlines():
        m = re.match(r"^\s*//\s*export:\s*(function\s+([A-Za-z_][A-Za-z0-9_]*)\(.*\)(?:\s*:\s*.*)?)\s*$", line)
        if m:
            exports[m.group(2)] = m.group(1)

    out_lines = []
    for line in asm.splitlines():
        m = re.match(r"^contract\s+([A-Za-z_][A-Za-z0-9_]*)\s*$", line)
        if m and m.group(1) in exports:
            out_lines.append(f"// hydro: {exports[m.group(1)]}")
        out_lines.append(line)

    asm_path.write_text("\n".join(out_lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
