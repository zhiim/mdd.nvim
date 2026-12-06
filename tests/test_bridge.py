#!/usr/bin/env python3
"""End-to-end tests for python/mdd_bridge.py using the real `mdd` binary."""

import json
import os
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BRIDGE = ROOT / "python" / "mdd_bridge.py"


def read_event(proc, predicate, timeout=5.0):
    deadline = time.time() + timeout
    events = []
    while time.time() < deadline:
        r, _, _ = select.select([proc.stdout], [], [], 0.1)
        if not r:
            if proc.poll() is not None:
                break
            continue
        line = proc.stdout.readline()
        if not line:
            break
        ev = json.loads(line)
        events.append(ev)
        if predicate(ev):
            return ev, events
    return None, events


def send_cmd(proc, obj):
    proc.stdin.write(json.dumps(obj) + "\n")
    proc.stdin.flush()


def main():
    with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as f:
        md_path = f.name
        f.write("# mdd.nvim Integration Test\n\n")
        for i in range(1, 220):
            f.write(
                f"Paragraph {i}: testing **bold**, *italic*, and `code`.\n\n"
            )

    proc = subprocess.Popen(
        [
            sys.executable,
            "-u",
            str(BRIDGE),
            "--file",
            md_path,
            "--cols",
            "80",
            "--rows",
            "24",
            "--cell-w",
            "10",
            "--cell-h",
            "20",
            "--bg",
            "rgb:1e1e/1e1e/2e2e",
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )

    try:
        # 1. Ready event
        ready, _ = read_event(
            proc, lambda e: e.get("type") == "ready", timeout=3.0
        )
        assert ready is not None, "Did not receive ready event"
        assert ready["cols"] == 80 and ready["rows"] == 24
        print("[PASS] ready event:", ready)

        # 2. Initial transmit with PNG dimensions and q=2
        tx, _ = read_event(
            proc, lambda e: e.get("type") == "transmit", timeout=5.0
        )
        assert tx is not None, "Did not receive transmit event"
        assert tx["id"] > 0, f"Invalid image id: {tx['id']}"
        assert tx["img_w"] == 800, f"Expected img_w=800, got {tx['img_w']}"
        assert tx["img_h"] > 480, (
            f"Expected tall document img_h>480, got {tx['img_h']}"
        )
        assert "q=2" in tx["chunks"][0], "First transmit chunk must enforce q=2"
        first_id = tx["id"]
        print(
            f"[PASS] initial transmit: id={first_id}, {tx['img_w']}x{tx['img_h']}, chunks={len(tx['chunks'])}"
        )

        # 3. Initial placement
        pl, _ = read_event(
            proc, lambda e: e.get("type") == "place", timeout=3.0
        )
        assert pl is not None, "Did not receive initial place event"
        assert pl["id"] == first_id
        assert pl["y"] == 0
        assert "q=2" in pl["params"]
        print(
            f"[PASS] initial place: y={pl['y']}, h={pl['h']}, offset=({pl['row_offset']},{pl['col_offset']})"
        )

        # 4. Scroll to bottom (1.0) on multi-tile doc, then scroll back UP to 0.5
        # Drain remaining initial tile transmissions
        read_event(proc, lambda e: False, timeout=0.6)
        send_cmd(proc, {"cmd": "scroll_ratio", "ratio": 1.0})
        st_bot, _ = read_event(
            proc,
            lambda e: e.get("type") == "status" and e.get("percent") == 100,
            timeout=3.0,
        )
        assert st_bot is not None, "Did not reach 100% on scroll_ratio=1.0"
        # Drain G smooth-scroll animation frames
        read_event(proc, lambda e: False, timeout=0.5)
        send_cmd(proc, {"cmd": "scroll_ratio", "ratio": 0.5})
        st_mid, _ = read_event(
            proc,
            lambda e: (
                e.get("type") == "status" and 35 <= e.get("percent", 100) <= 65
            ),
            timeout=3.0,
        )
        assert st_mid is not None, (
            "Did not scroll back up to ~50% from bottom on multi-tile document"
        )
        print(
            f"[PASS] multi-tile scroll 1.0 -> 0.5: percent={st_mid['percent']}%"
        )

        # 5. Manual key navigation ('gg' back to top)
        send_cmd(proc, {"cmd": "key", "data": "gg"})
        pl_top, _ = read_event(
            proc,
            lambda e: e.get("type") == "place" and e.get("y") == 0,
            timeout=3.0,
        )
        assert pl_top is not None, "Did not return to top on 'gg'"
        print("[PASS] key('gg'): returned to y=0")

        # 6. File-save live reload (mdd native watcher)
        with open(md_path, "a") as f:
            f.write("\n## Appended Section\n\nReload check!\n")
        tx_reload, _ = read_event(
            proc,
            lambda e: e.get("type") == "transmit" and e.get("id") != first_id,
            timeout=5.0,
        )
        assert tx_reload is not None, (
            "Did not receive live reload transmit on file save"
        )
        reload_id = tx_reload["id"]
        print(
            f"[PASS] file-save live reload: new id={reload_id}, {tx_reload['img_w']}x{tx_reload['img_h']}"
        )

        # 7. Resize
        send_cmd(proc, {"cmd": "resize", "cols": 100, "rows": 30})
        tx_resize, _ = read_event(
            proc,
            lambda e: e.get("type") == "transmit" and e.get("img_w") == 1000,
            timeout=5.0,
        )
        assert tx_resize is not None, (
            "Did not receive resized transmit (img_w=1000)"
        )
        print(
            f"[PASS] resize(100x30): new id={tx_resize['id']}, {tx_resize['img_w']}x{tx_resize['img_h']}"
        )

        # 8. Clean quit
        send_cmd(proc, {"cmd": "quit"})
        ex, _ = read_event(proc, lambda e: e.get("type") == "exit", timeout=3.0)
        assert ex is not None, "Did not receive exit event"
        proc.wait(timeout=3.0)
        print("[PASS] clean quit:", ex)

    finally:
        if proc.poll() is None:
            proc.kill()
        try:
            os.unlink(md_path)
        except OSError:
            pass

    print("\nALL BRIDGE INTEGRATION TESTS PASSED!")


if __name__ == "__main__":
    main()
