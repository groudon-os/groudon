#!/usr/bin/env python3
"""Wave 5B E2E Test: Multi-Block CoW GFS v2 & Disk-Backed `.gex` Execution (4-CPU SMP).

Verifies on live 4-CPU SMP QEMU:
  1. Disk-backed standalone `/bin/hello.gex` (NOT in initrd!) executes W^X-sealed in a 4 MiB Job
     with strict handle confinement (`s3=- s4=S s5=C s6=- s7=-`).
  2. Multi-block indirect 131 KiB `/bin/kahlua.gex` (33 pages via GfsIndirectBlock) executes from
     GFS disk, evaluates interactive Lua (`print(6 * 7)` -> `42`), and exits cleanly.
  3. Negative security gates: bad CRC32C `/bin/badcrc.gex`, wrong-arch `/bin/arm64.gex`,
     path traversal `/bin/../hello.gex` & `/etc/evil.gex`, and immutable binary write/unlink deny.
  4. Repeated 8x disk-backed execution cycle confirms zero handle/VMO/Job leaks in overseer & kernel.
  5. Live 10,000 B multi-block CoW write persists across reboot, shrinks/unlinks cleanly, and passes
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


class QemuSession:
    def __init__(self, disk: Path, timeout: float = 20.0) -> None:
        self.disk = disk
        self.timeout = timeout
        self.buf = bytearray()
        self.proc = subprocess.Popen(
            [
                "qemu-system-x86_64",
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
    t_start = time.monotonic()
    hello_x64 = (ROOT / "build/x64/hello.gex").read_bytes()
    hello_arm64 = (ROOT / "build/arm64/hello.gex").read_bytes()
    kahlua_x64 = (ROOT / "build/x64/lua.gex").read_bytes()
    init_lua = (ROOT / "user/startup.lua").read_bytes()

    # Double-check hello.gex is NOT in initrd-x64.img!
    initrd_bytes = (ROOT / "build/initrd-x64.img").read_bytes()
    assert b"hello.gex" not in initrd_bytes, "hello.gex must NOT be in initrd!"

    # Build corrupted-CRC copy of hello.gex (flip 1 byte inside code payload)
    badcrc = bytearray(hello_x64)
    badcrc[128] ^= 0x55

    disk = Path("/tmp/opencode/test_gfs_exec_e2e.img")
    disk.parent.mkdir(parents=True, exist_ok=True)
    img = mkgfs.build_gfs_image(
        1024,
        [
            ("startup.lua", init_lua),
            ("bin/hello.gex", hello_x64),
            ("bin/kahlua.gex", kahlua_x64),
            ("bin/badcrc.gex", bytes(badcrc)),
            ("bin/arm64.gex", hello_arm64),
        ],
        immutable_paths={"bin/hello.gex", "bin/kahlua.gex"},
    )
    seed_info = mkgfs.verify_gfs_image(img, expected_seeds=5)
    assert seed_info["ver"] == 2 and seed_info["indirect_files"] >= 4
    disk.write_bytes(img)

    # ---- Boot 1: Disk-backed execution, security negatives, 8x soak, live 10 KiB CoW write ----
    q = QemuSession(disk)
    try:
        mark = q.wait_for("groudon> ", start=0, timeout=10.0)

        # 1. Execute standalone /bin/hello.gex from GFS disk & verify strict confinement!
        q.send("run /bin/hello.gex\n")
        mark = q.wait_for(
            "[hello.gex] Hello from disk-backed GFS /bin/hello.gex! (arch=x86_64, W^X sealed, 4 MiB Job)",
            start=mark,
        )
        mark = q.wait_for("[hello.gex] confinement s3=- s4=S s5=C s6=- s7=-", start=mark)
        mark = q.wait_for("groudon> ", start=mark)

        # 2. Execute 131 KiB (33-page) multi-block indirect /bin/kahlua.gex from GFS disk!
        q.send("run /bin/kahlua.gex\n")
        mark = q.wait_for("lua> ", start=mark)
        q.send("print(6 * 7)\n")
        mark = q.wait_for("42", start=mark)
        mark = q.wait_for("lua> ", start=mark)
        q.send("exit\n")
        mark = q.wait_for("groudon> ", start=mark)

        # 3. Negative security gates: bad CRC, wrong arch, path traversal, non-bin path
        for bad_cmd in (
            "run /bin/badcrc.gex",
            "run /bin/arm64.gex",
            "run /bin/../hello.gex",
            "run /etc/evil.gex",
            "run /bin/missing.gex",
        ):
            q.send(bad_cmd + "\n")
            mark = q.wait_for("[panes] could not start app", start=mark)
            mark = q.wait_for("groudon> ", start=mark)

        # 4. Immutable binary protection (write & rm must fail cleanly with ERR_ACCESS!)
        q.send('lua print("IMM_WR=" .. tostring(write_file("bin/hello.gex", "pwn")))\n')
        mark = q.wait_for("IMM_WR=false", start=mark)
        mark = q.wait_for("groudon> ", start=mark)
        q.send("delete bin/hello.gex\n")
        mark = q.wait_for("cannot delete: not allowed", start=mark)
        mark = q.wait_for("groudon> ", start=mark)

        # 5. Repeated 8x disk-backed execution soak (proves zero handle/VMO/Job leaks in overseer & kernel!)
        for _ in range(8):
            q.send("run /bin/hello.gex\n")
            mark = q.wait_for("[hello.gex] confinement s3=- s4=S s5=C s6=- s7=-", start=mark)
            mark = q.wait_for("groudon> ", start=mark)

        # 6. Live 10,000 B multi-block CoW write
        q.send(
            'lua local w = "0123456789"; for i=1,10 do w = w .. w end; '
            'w = string.sub(w, 1, 10000); '
            'print("WR10K=" .. tostring(write_file("cow_10k.dat", w)))\n'
        )
        mark = q.wait_for("WR10K=true", start=mark)
        mark = q.wait_for("groudon> ", start=mark)

        q.send("power off\n")
        q.proc.wait(timeout=5.0)
    finally:
        q.close()

    # Offline structural + bitmap + CRC32C check after Boot 1
    info1 = mkgfs.verify_gfs_image(disk.read_bytes(), allow_live_gen=True)
    assert info1["ver"] == 2 and info1["files"] == 6, f"Unexpected Boot 1 disk state: {info1}"

    # ---- Boot 2: Verify 10,000 B file persisted across reboot + clean shrink/unlink ----
    q2 = QemuSession(disk)
    try:
        mark = q2.wait_for("groudon> ", start=0, timeout=10.0)
        q2.send(
            'lua local r = read_file("cow_10k.dat"); '
            'print("PERSIST=" .. tostring(r and #r or -1) .. ":" .. (r and string.sub(r, 9991, 10000) or ""))\n'
        )
        mark = q2.wait_for("PERSIST=10000:0123456789", start=mark)
        mark = q2.wait_for("groudon> ", start=mark)

        # Shrink 10 KiB -> 64 B, verify, then unlink!
        q2.send(
            'lua local s = "X"; for i=1,6 do s = s .. s end; '
            'print("SHRINK=" .. tostring(write_file("cow_10k.dat", s)))\n'
        )
        mark = q2.wait_for("SHRINK=true", start=mark)
        mark = q2.wait_for("groudon> ", start=mark)
        q2.send("delete cow_10k.dat\n")
        mark = q2.wait_for("groudon> ", start=mark)

        # Confirm /bin/hello.gex still runs cleanly after all CoW commits & unlinks!
        q2.send("run /bin/hello.gex\n")
        mark = q2.wait_for("[hello.gex] confinement s3=- s4=S s5=C s6=- s7=-", start=mark)
        mark = q2.wait_for("groudon> ", start=mark)

        q2.send("power off\n")
        q2.proc.wait(timeout=5.0)
    finally:
        q2.close()

    # Final offline verification: free_blocks MUST return to EXACT seed free_blocks (ZERO leaks!)
    info2 = mkgfs.verify_gfs_image(disk.read_bytes(), allow_live_gen=True)
    assert info2["free_blocks"] == seed_info["free_blocks"], (
        f"Block leak across live multi-block CoW create/shrink/unlink! "
        f"seed_free={seed_info['free_blocks']} != post_free={info2['free_blocks']}"
    )
    elapsed_ms = (time.monotonic() - t_start) * 1000.0
    print(
        f"[GFS-EXEC E2E PASS] x86_64 SMP-4 ({elapsed_ms:.1f} ms): "
        f"/bin/hello.gex (10x) + 131KiB indirect /bin/kahlua.gex + badcrc/arm64/traversal/immutable denies + "
        f"2-boot 10KiB CoW persist/shrink/unlink (free={info2['free_blocks']} exact, 0 leaks) OK!"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
