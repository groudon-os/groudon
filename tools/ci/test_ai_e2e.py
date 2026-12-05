#!/usr/bin/env python3
"""Live QEMU End-to-End Test for Isolated AI Harness (`agent.gex`) + Trusted Broker (`shell.gex`).
Boots Groudon -> PID 1 overseer (carves & seals agent.gex from Slot 5 RO initrd, spawns isolated
agent.gex with 0 console/fs handles, links shell.gex Slot 5 <-> agent.gex Slot 3) -> drives live
`ai inspect pane 0` multi-turn streaming + `pane.snapshot` tool brokering -> clean `halt`!
"""

import os
import select
import subprocess
import sys
import time


def read_until(fd: int, needle: str, buf: str, timeout: float = 8.0) -> tuple[bool, str]:
    deadline = time.monotonic() + timeout
    while needle not in buf:
        rem = deadline - time.monotonic()
        if rem <= 0:
            return False, buf
        r, _, _ = select.select([fd], [], [], min(rem, 0.2))
        if not r:
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
    return (needle in buf), buf


def main() -> int:
    cmd = [
        "qemu-system-x86_64",
        "-M", "q35",
        "-cpu", "qemu64,+smep,+smap,+nx",
        "-smp", "4",
        "-m", "256M",
        "-kernel", "build/groudon-pvh.elf",
        "-initrd", "build/initrd-x64.img",
        "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-serial", "stdio",
        "-display", "none",
        "-no-reboot",
    ]
    t0 = time.monotonic()
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = ""
    try:
        fd = p.stdout.fileno()
        ok, out = read_until(fd, "[overseer] isolated agent.gex online", out, timeout=8.0)
        if not ok:
            raise RuntimeError("overseer did not spawn isolated agent.gex from Slot 5 RO initrd")
        ok, out = read_until(fd, "groudon> ", out, timeout=5.0)
        if not ok:
            raise RuntimeError("did not reach groudon> prompt")

        # 1. Ask isolated agent to inspect pane 0 -> agent proposes pane.snapshot -> shell broker runs it -> agent streams summary!
        p.stdin.write(b"ai inspect pane 0\n")
        p.stdin.flush()
        ok, out = read_until(fd, "[broker] tool_call:", out, timeout=5.0)
        if not ok:
            raise RuntimeError("agent did not propose pane.snapshot tool_call")
        ok, out = read_until(fd, "pane.snapshot", out, timeout=5.0)
        if not ok:
            raise RuntimeError("tool_call did not name pane.snapshot")
        # Wait for agent's post-tool streamed summary & fresh prompt
        pos = out.rfind("[broker] tool_call:")
        deadline = time.monotonic() + 5.0
        while "groudon> " not in out[pos:]:
            if time.monotonic() > deadline:
                raise RuntimeError("agent did not finish multi-turn tool response")
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                chunk = os.read(fd, 4096)
                if not chunk:
                    break
                out += chunk.decode("utf-8", errors="replace")

        # 2. Clean shutdown
        p.stdin.write(b"halt\n")
        p.stdin.flush()
        rc = p.wait(timeout=5.0)
        out += p.stdout.read().decode("utf-8", errors="replace")
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        if rc != 33:
            raise RuntimeError(f"expected clean exit rc=33, got rc={rc}")
        print(f"[AI E2E PASS] x86_64 ({elapsed_ms:.1f} ms, rc={rc}): overseer Slot-5 catalog + isolated agent.gex + broker pane.snapshot multi-turn OK!")
        for line in out.replace("\r", "").strip().splitlines():
            print(f"  | {line}")
        return 0
    except Exception as exc:
        p.kill()
        p.wait()
        print(f"[AI E2E FAIL] {exc}\n--- serial ---\n{out}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
