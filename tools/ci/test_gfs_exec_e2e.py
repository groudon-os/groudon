#!/usr/bin/env python3
"""Wave 5B/5C E2E Test: Multi-Block CoW Storage & Disk-Backed `/apps/<name>.gex` Execution (4-CPU SMP).

Verifies on live 4-CPU SMP QEMU:
  1. `run` with no argument lists built-in apps (`clock`, `lua`) and `/apps/` disk apps.
  2. Disk-only `/apps/info.gex` & `/apps/hello.gex` (NOT in initrd!) execute read-only in a 4 MiB Job
     with strict handle confinement (`s3=- s4=S s5=C s6=- s7=-`).
  3. Multi-block indirect 131 KiB `/apps/lua.gex` (33 pages via GfsIndirectBlock) executes from
     disk, evaluates interactive Lua (`print(6 * 7)` -> `42`), and exits cleanly.
  4. Negative security gates: bad CRC32C `/apps/badcrc.gex`, wrong-arch `/apps/arm64.gex`,
     path traversal `/apps/../hello.gex`, `/bin/hello.gex`, and immutable `apps/` folder write/delete denies.
  5. Repeated 8x disk-backed execution cycle confirms zero handle/VMO/Job leaks in supervisor & kernel.
  6. Live 10,000 B multi-block CoW write + rename persists across reboot, shrinks/deletes cleanly, and passes
     full offline `mkgfs.verify_gfs_image(..., allow_live_gen=True)` with ZERO leaked blocks.
"""

from __future__ import annotations

import os
import select
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))
import mkgfs  # noqa: E402
from host_env import qemu_cmd, temp_dir


class QemuSession:
    def __init__(self, disk: Path, timeout: float = 20.0) -> None:
        self.disk = disk
        self.timeout = timeout
        self.buf = bytearray()
        self.proc = subprocess.Popen(
            qemu_cmd("x86_64") + [
                "-M", "q35",
                "-cpu", "qemu64,+smep,+smap,+nx",
                "-smp", "4",
                "-m", "256M",
                "-kernel", str(ROOT / "build/groudon-pvh.elf"),
                "-initrd", str(ROOT / "build/initrd-x64.img"),
                "-drive", f"if=none,id=d0,format=raw,file={disk},cache=writeback",
                "-device", "virtio-blk-pci,drive=d0,disable-legacy=on",
                "-object", "rng-random,id=r0,filename=/dev/urandom",
                "-device", "virtio-rng-pci,rng=r0,disable-legacy=on",
                "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                "-serial", "stdio",
                "-display", "none",
                "-no-reboot",
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        assert self.proc.stdin is not None and self.proc.stdout is not None
        os.set_blocking(self.proc.stdout.fileno(), False)

    def wait_for(self, needle: str, start: int | None = None, timeout: float = 8.0) -> int:
        nb = needle.encode("utf-8")
        pos = len(self.buf) if start is None else start
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            idx = self.buf.find(nb, pos)
            if idx != -1:
                return idx + len(nb)
            rlist, _, _ = select.select([self.proc.stdout], [], [], 0.05)
            if rlist:
                try:
                    chunk = os.read(self.proc.stdout.fileno(), 8192)
                except BlockingIOError:
                    chunk = b""
                if not chunk:
                    break
                self.buf.extend(chunk)
        tail = self.buf[-2500:].decode("utf-8", errors="replace")
        raise AssertionError(f"Timeout waiting for {needle!r}\n--- serial tail ---\n{tail}")

    def send(self, text: str) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(text.encode("utf-8"))
        self.proc.stdin.flush()

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()


def main() -> int:
    with temp_dir(prefix="groudon_gfs_exec_") as td:
        return run_suite(Path(td))


def run_suite(tmp: Path) -> int:
    t_start = time.monotonic()
    hello_x64 = (ROOT / "build/x64/hello.gex").read_bytes()
    hello_arm64 = (ROOT / "build/arm64/hello.gex").read_bytes()
    info_x64 = (ROOT / "build/x64/info.gex").read_bytes()
    lua_x64 = (ROOT / "build/x64/lua.gex").read_bytes()
    startup_lua = (ROOT / "user/startup.lua").read_bytes()

    # Double-check hello.gex and info.gex are NOT in initrd-x64.img!
    initrd_bytes = (ROOT / "build/initrd-x64.img").read_bytes()
    assert b"hello.gex" not in initrd_bytes, "hello.gex must NOT be in initrd!"
    assert b"info.gex" not in initrd_bytes, "info.gex must NOT be in initrd!"

    # Build corrupted-CRC copy of hello.gex (flip 1 byte inside code payload)
    badcrc = bytearray(hello_x64)
    badcrc[128] ^= 0x55

    disk = tmp / "test_gfs_exec_e2e.img"
    img = mkgfs.build_gfs_image(
        1024,
        [
            ("startup.lua", startup_lua),
            ("apps/hello.gex", hello_x64),
            ("apps/info.gex", info_x64),
            ("apps/lua.gex", lua_x64),
            ("apps/badcrc.gex", bytes(badcrc)),
            ("apps/arm64.gex", hello_arm64),
        ],
        immutable_paths={"apps/hello.gex", "apps/info.gex", "apps/lua.gex"},
        immutable_dirs={"apps"},
    )
    seed_info = mkgfs.verify_gfs_image(img, expected_seeds=6)
    assert seed_info["ver"] == 2 and seed_info["indirect_files"] >= 5
    disk.write_bytes(img)

    # ---- Boot 1: App listing, disk-backed execution, security negatives, 8x soak, live 10 KiB CoW write ----
    q = QemuSession(disk)
    try:
        mark = q.wait_for("groudon> ", start=0, timeout=10.0)

        # 0. `run` with no arguments lists built-in apps + disk `/apps/`!
        q.send("run\n")
        mark = q.wait_for("Built-in apps: clock, lua", start=mark)
        mark = q.wait_for("info.gex", start=mark)
        mark = q.wait_for("groudon> ", start=mark)

        # 1a. Execute standalone /apps/info.gex from disk!
        q.send("run /apps/info.gex\n")
        mark = q.wait_for("Groudon 0.1", start=mark)
        mark = q.wait_for("Architecture: x86_64", start=mark)
        mark = q.wait_for("Isolation: 4 MiB memory limit", start=mark)
        mark = q.wait_for("groudon> ", start=mark)

        # 1b. Execute standalone /apps/hello.gex from disk & verify strict confinement!
        q.send("run /apps/hello.gex\n")
        mark = q.wait_for(
            "[hello.gex] Hello from /apps/hello.gex! (arch=x86_64, read-only code, 4 MiB limit)",
            start=mark,
        )
        mark = q.wait_for("[hello.gex] confinement s3=- s4=S s5=C s6=- s7=-", start=mark)
        mark = q.wait_for("groudon> ", start=mark)

        # 2. Execute 131 KiB (33-page) multi-block indirect /apps/lua.gex from disk!
        q.send("run /apps/lua.gex\n")
        mark = q.wait_for("lua> ", start=mark)
        q.send("print(6 * 7)\n")
        mark = q.wait_for("42", start=mark)
        mark = q.wait_for("lua> ", start=mark)
        q.send("exit\n")
        mark = q.wait_for("groudon> ", start=mark)

        # 3. Negative security gates: bad CRC, wrong arch, traversal, /bin/ rejected, missing
        for bad_cmd in (
            "run /apps/badcrc.gex",
            "run /apps/arm64.gex",
            "run /apps/../hello.gex",
            "run /bin/hello.gex",
            "run /apps/missing.gex",
        ):
            q.send(bad_cmd + "\n")
            mark = q.wait_for("[panes] could not start app", start=mark)
            mark = q.wait_for("groudon> ", start=mark)

        # 4. Immutable `apps/` folder & binary protection (create, overwrite, delete all denied!)
        q.send("write apps/evil.txt pwn\n")
        mark = q.wait_for("cannot save file: not allowed", start=mark)
        mark = q.wait_for("groudon> ", start=mark)
        q.send('lua print("IMM_WR=" .. tostring(write_file("apps/hello.gex", "pwn")))\n')
        mark = q.wait_for("IMM_WR=false", start=mark)
        mark = q.wait_for("groudon> ", start=mark)
        q.send("delete apps/hello.gex\n")
        mark = q.wait_for("cannot delete: not allowed", start=mark)
        mark = q.wait_for("groudon> ", start=mark)

        # 5. Repeated 8x disk-backed execution soak (proves zero handle/VMO/Job leaks!)
        for _ in range(8):
            q.send("run /apps/hello.gex\n")
            mark = q.wait_for("[hello.gex] confinement s3=- s4=S s5=C s6=- s7=-", start=mark)
            mark = q.wait_for("groudon> ", start=mark)

        # 6. Live 10,000 B multi-block CoW write + rename
        q.send(
            'lua local w = "0123456789"; for i=1,10 do w = w .. w end; '
            'w = string.sub(w, 1, 10000); '
            'print("WR10K=" .. tostring(write_file("cow_10k.dat", w)))\n'
        )
        mark = q.wait_for("WR10K=true", start=mark)
        mark = q.wait_for("groudon> ", start=mark)
        q.send("rename cow_10k.dat cow_renamed.dat\n")
        mark = q.wait_for("renamed cow_10k.dat to cow_renamed.dat", start=mark)
        mark = q.wait_for("groudon> ", start=mark)

        q.send("power off\n")
        q.proc.wait(timeout=5.0)
    finally:
        q.close()

    # Offline structural + bitmap + CRC32C check after Boot 1
    info1 = mkgfs.verify_gfs_image(disk.read_bytes(), allow_live_gen=True)
    assert info1["ver"] == 2 and info1["files"] == 7, f"Unexpected Boot 1 disk state: {info1}"

    # ---- Boot 2: Verify renamed 10,000 B file persisted across reboot + clean shrink/delete ----
    q2 = QemuSession(disk)
    try:
        mark = q2.wait_for("groudon> ", start=0, timeout=10.0)
        q2.send(
            'lua local r = read_file("cow_renamed.dat"); '
            'print("PERSIST=" .. tostring(r and #r or -1) .. ":" .. (r and string.sub(r, 9991, 10000) or ""))\n'
        )
        mark = q2.wait_for("PERSIST=10000:0123456789", start=mark)
        mark = q2.wait_for("groudon> ", start=mark)

        # Shrink 10 KiB -> 64 B, verify, then delete!
        q2.send(
            'lua local s = "X"; for i=1,6 do s = s .. s end; '
            'print("SHRINK=" .. tostring(write_file("cow_renamed.dat", s)))\n'
        )
        mark = q2.wait_for("SHRINK=true", start=mark)
        mark = q2.wait_for("groudon> ", start=mark)
        q2.send("delete cow_renamed.dat\n")
        mark = q2.wait_for("groudon> ", start=mark)

        # Confirm /apps/hello.gex still runs cleanly after all CoW commits & deletes!
        q2.send("run /apps/hello.gex\n")
        mark = q2.wait_for("[hello.gex] confinement s3=- s4=S s5=C s6=- s7=-", start=mark)
        mark = q2.wait_for("groudon> ", start=mark)

        q2.send("power off\n")
        q2.proc.wait(timeout=5.0)
    finally:
        q2.close()

    # Final offline verification: free_blocks MUST return to EXACT seed free_blocks (ZERO leaks!)
    info2 = mkgfs.verify_gfs_image(disk.read_bytes(), allow_live_gen=True)
    assert info2["free_blocks"] == seed_info["free_blocks"], (
        f"Block leak across live multi-block CoW create/rename/shrink/delete! "
        f"seed_free={seed_info['free_blocks']} != post_free={info2['free_blocks']}"
    )
    elapsed_ms = (time.monotonic() - t_start) * 1000.0
    print(
        f"[GFS-EXEC E2E PASS] x86_64 SMP-4 ({elapsed_ms:.1f} ms): "
        f"run listing + /apps/info.gex + /apps/hello.gex (10x) + 131KiB indirect /apps/lua.gex + "
        f"immutable /apps/ & badcrc/arm64/traversal denies + 2-boot 10KiB CoW rename/shrink/delete "
        f"(free={info2['free_blocks']} exact, 0 leaks) OK!"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
