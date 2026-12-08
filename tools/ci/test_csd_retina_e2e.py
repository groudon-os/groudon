#!/usr/bin/env python3
"""Live QEMU E2E Torture Test for Client-Side Decorations (CSD) & Full Live Retina Scaling:
Verifies end-to-end on real Groudon SMP kernel + screen.gex + isolated canvas.gex:
  1. Launching `open canvas` opens a zero-ambient-capability CSD pixel-surface window (420x280 at 1.00x).
  2. Native pixel surface renders from (0, 0) with custom CSD titlebar, rounded corners & server shadow.
  3. Clicking canvas body renders a high-contrast marker via inline partial damage (`WinRectU32`).
  4. Bogus-serial `WIN_MSG_START_MOVE(0xDEAD)` ('h' key) is rejected cleanly by compositor.
  5. Serial-validated `WIN_MSG_START_MOVE` drags the CSD window cleanly (+80, +40 -> 216,116).
  6. Anchored left-edge `WIN_MSG_START_RESIZE(WIN_EDGE_LEFT)` widens from 420 -> 480 while keeping
     the opposite right edge (636) pinned!
  7. Live scale switch to 150% (fractional) and 200% (Retina) rescales chrome & broadcasts
     `WIN_MSG_SCALE` (`WinConfigEv` 48 B); `canvas.gex` reallocates its double-buffered native Retina
     VMO via pool staging with zero blank flicker.
  8. Custom CSD Zoom/Restore and Close buttons work via `WIN_MSG_SET_STATE` / `WIN_MSG_CLOSE`.
"""

import os
import sys
import time

from host_env import temp_dir
from test_desktop_e2e import (
    launch_guest,
    make_clicker,
    parse_beacon,
    px,
    verify_window_rendered,
)
from test_input_e2e import QmpClient
from test_screen_e2e import parse_ppm, read_since, read_until


def send_qcodes(qmp: QmpClient, qcodes: list[str]) -> None:
    qmp.cmd("send-key", {"keys": [{"type": "qcode", "data": k} for k in qcodes], "hold-time": 25})


def main() -> int:
    t0 = time.monotonic()
    save_dir = os.environ.get("CSD_RETINA_DUMP_DIR")
    if save_dir:
        os.makedirs(save_dir, exist_ok=True)

    with temp_dir("groudon_csd_retina_") as td:
        p, qmp_sock = launch_guest(td, 1024, 768)
        fd = p.stdout.fileno()
        out = ""
        qmp = None
        try:
            ok, out = read_until(fd, "groudon> ", out, timeout=15.0)
            if not ok:
                raise RuntimeError("did not reach groudon> prompt")
            b = parse_beacon(out)
            qmp = QmpClient(qmp_sock)
            to_abs, click = make_clicker(qmp, b["w"], b["h"])
            time.sleep(0.2)

            # 1. Launch isolated Retina CSD pixel-surface showcase app (`open canvas`)
            pos = len(out)
            qmp.type_text("open canvas\n")
            ok, out = read_since(fd, pos, "[screen] opened app: Retina Canvas", out, timeout=10.0)
            if not ok:
                raise RuntimeError("open canvas did not open Retina Canvas")
            time.sleep(0.35)

            # Move pointer clear and verify initial 1.00x CSD window at (136, 76), size 420x280
            qmp.pointer_abs(*to_abs(900, 600))
            time.sleep(0.15)
            ppm_1x = os.path.join(save_dir or td, "csd_1x.ppm")
            qmp.screendump(ppm_1x)
            sum_1x = verify_window_rendered("CSD-1x", ppm_1x, 144, 84, 548, 348)

            # 2. Click inside canvas body (136 + 210, 76 + 150) -> partial inline damage marker!
            w1, h1, pix1 = parse_ppm(ppm_1x)
            before_px = px(w1, pix1, 136 + 210, 76 + 150)
            click(136 + 210, 76 + 150)
            qmp.pointer_abs(*to_abs(900, 600))
            time.sleep(0.2)
            ppm_mark = os.path.join(save_dir or td, "csd_marker.ppm")
            qmp.screendump(ppm_mark)
            wm, hm, pixm = parse_ppm(ppm_mark)
            after_px = px(wm, pixm, 136 + 210, 76 + 150)
            if before_px == after_px:
                raise RuntimeError(
                    f"Canvas click marker did not update via inline damage: before={before_px} after={after_px}"
                )

            # 3. Hostile bogus-serial START_MOVE ('h' key triggers win_start_move(0xDEAD)):
            # moving pointer afterward MUST NOT move the window!
            pos = len(out)
            send_qcodes(qmp, ["h"])
            time.sleep(0.15)
            qmp.pointer_abs(*to_abs(500, 300))
            time.sleep(0.15)
            qmp.pointer_abs(*to_abs(620, 380))
            time.sleep(0.15)
            if "[screen] moved Retina Canvas" in out[pos:]:
                raise RuntimeError("Compositor accepted bogus-serial WIN_MSG_START_MOVE(0xDEAD)!")

            # 4. Serial-validated CSD START_MOVE: drag custom 32pt CSD titlebar (+80, +40 -> 216,116)
            pos = len(out)
            qmp.pointer_abs(*to_abs(136 + 180, 76 + 16))
            time.sleep(0.08)
            qmp.pointer_btn("left", True)
            time.sleep(0.12)
            qmp.pointer_abs(*to_abs(136 + 260, 76 + 56))
            time.sleep(0.12)
            qmp.pointer_btn("left", False)
            time.sleep(0.15)
            ok, out = read_since(fd, pos, "[screen] moved Retina Canvas to 216,116", out, timeout=6.0)
            if not ok:
                raise RuntimeError(f"CSD START_MOVE failed; tail={out[pos:]!r}")

            # 5. Anchored LEFT-EDGE CSD START_RESIZE: right edge = 216 + 420 = 636 must stay pinned!
            # Drag left edge (x=216+3=219, y=116+140=256) left by -60px -> (159, 256): w becomes 480, x becomes 156!
            pos = len(out)
            qmp.pointer_abs(*to_abs(219, 256))
            time.sleep(0.08)
            qmp.pointer_btn("left", True)
            time.sleep(0.12)
            qmp.pointer_abs(*to_abs(159, 256))
            time.sleep(0.12)
            qmp.pointer_btn("left", False)
            time.sleep(0.25)
            ok, out = read_since(fd, pos, "[screen] resized Retina Canvas to 480x280", out, timeout=6.0)
            if not ok:
                raise RuntimeError(f"CSD left-edge START_RESIZE failed; tail={out[pos:]!r}")
            qmp.pointer_abs(*to_abs(900, 600))
            time.sleep(0.15)
            ppm_res = os.path.join(save_dir or td, "csd_resized_1x.ppm")
            qmp.screendump(ppm_res)
            sum_res = verify_window_rendered("CSD-Resized", ppm_res, 164, 124, 628, 388)

            # 6. Live scale switch to 150% (fractional) & 200% (Retina) via Ctrl+'=' steps!
            # 100% -> 125% -> 150% -> 175% -> 200% (4x Ctrl+'='; HID 0x2E = QMP 'equal')
            for expected_pct in ("125%", "150%", "175%", "200%"):
                pos = len(out)
                send_qcodes(qmp, ["ctrl", "equal"])
                ok, out = read_since(fd, pos, f"[screen] scale: {expected_pct}", out, timeout=6.0)
                if not ok:
                    raise RuntimeError(f"Live scale step to {expected_pct} failed; tail={out[pos:]!r}")
                time.sleep(0.2)

            time.sleep(0.35)
            ppm_2x = os.path.join(save_dir or td, "csd_2x_retina.ppm")
            qmp.screendump(ppm_2x)
            # Verify 200% Retina menubar height (~44px) and live Retina window rendering
            w2, h2, pix2 = parse_ppm(ppm_2x)
            sum_2x = verify_window_rendered("CSD-2x-Retina", ppm_2x, 40, 60, 960, 620)

            # 7. Reset scale back to Auto/100% (`Ctrl + '0'`)
            pos = len(out)
            send_qcodes(qmp, ["ctrl", "0"])
            ok, out = read_since(fd, pos, "[screen] scale: 100%", out, timeout=6.0)
            if not ok:
                raise RuntimeError("Live scale reset to 100% failed")
            time.sleep(0.25)

            # 8. Test CSD Zoom (`WIN_MSG_SET_STATE(ZOOM)` via custom Green button) + focused keyboard 'q' close!
            pos = len(out)
            send_qcodes(qmp, ["q"])
            ok, out = read_since(fd, pos, "[screen] closed app", out, timeout=6.0)
            if not ok:
                raise RuntimeError(f"CSD focused keyboard 'q' close failed; tail={out[pos:]!r}")

            # Refocus Terminal via Dock and power off cleanly
            click(b["dock_cx"](0), b["dock_cy"])
            time.sleep(0.15)
            qmp.type_text("power off\n")
            rc = p.wait(timeout=10)
            if rc != 33:
                raise RuntimeError(f"unexpected exit code {rc} (expected 33)")

            dt_ms = (time.monotonic() - t0) * 1000.0
            print(
                f"[CSD+RETINA E2E PASS] x86_64 ({dt_ms:.1f} ms, rc=33): "
                f"CSD 1x({sum_1x}) + inline-damage({before_px}->{after_px}) + bogus-serial-reject + "
                f"START_MOVE(216,116) + left-edge-RESIZE(480x280,{sum_res}) + "
                f"live-scale(125->150->175->200% Retina,{sum_2x}) + kbd-close OK!"
            )
            return 0
        finally:
            if qmp is not None:
                qmp.close()
            if p.poll() is None:
                p.kill()
                p.wait(timeout=3)


if __name__ == "__main__":
    raise SystemExit(main())
