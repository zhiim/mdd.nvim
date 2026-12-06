#!/usr/bin/env python3
"""
mdd_bridge.py - Stdlib-only PTY bridge between Neovim (mdd.nvim) and `mdd` (mddog).

Spawns `mdd` in a pseudo-terminal sized to the Neovim preview window, answers
terminal capability queries (Kitty Graphics direct transmission, cell pixel
size, OSC 11 background theme, DA1), parses Kitty Graphics Protocol APC
sequences, and streams structured JSON-line events to Neovim over stdout while
accepting JSON-line control commands on stdin.
"""

from __future__ import annotations

import argparse
import base64
import fcntl
import json
import os
import pty
import re
import select
import shutil
import signal
import struct
import sys
import termios
import time
from typing import Any

ESC = b"\x1b"
APC_START = b"\x1b_G"
ST = b"\x1b\\"
CSI_H_RE = re.compile(r"^\x1b\[(\d*)(?:;(\d*))?H")
CSI_GENERIC_RE = re.compile(r"^\x1b\[[0-9;?><=$ ]*[a-zA-Z~`@^]")
OSC_RE = re.compile(r"^\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
PERCENT_RE = re.compile(r"(\d{1,3})%")


def detect_cell_size() -> tuple[int, int]:
    """Query controlling terminal cell pixel size via TIOCGWINSZ."""
    ppid = os.getppid()
    candidates = [
        "/dev/tty",
        f"/proc/{ppid}/fd/1",
        f"/proc/{ppid}/fd/0",
        f"/proc/{ppid}/fd/2",
    ]
    for path in candidates:
        fd = -1
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOCTTY)
            packed = fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\x00" * 8)
            rows, cols, xpixel, ypixel = struct.unpack("HHHH", packed)
            if rows > 0 and cols > 0 and xpixel > 0 and ypixel > 0:
                cw = max(4, round(xpixel / cols))
                ch = max(8, round(ypixel / rows))
                return cw, ch
        except OSError:
            pass
        finally:
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
    return 10, 20


def parse_kv(header: str) -> dict[str, str]:
    params: dict[str, str] = {}
    if not header:
        return params
    for part in header.split(","):
        if "=" in part:
            k, v = part.split("=", 1)
            params[k] = v
    return params


def ensure_quiet_2(header: str) -> str:
    """Force q=2 on Kitty Graphics APC headers so outer terminal never replies."""
    parts = [p for p in header.split(",") if p and not p.startswith("q=")]
    parts.append("q=2")
    return ",".join(parts)


def parse_png_dimensions(b64_prefix: str) -> tuple[int, int]:
    """Extract (width, height) from the first chunk of a base64-encoded PNG."""
    try:
        # Need at least 24 raw bytes -> 32 base64 chars
        clean = b64_prefix[:40]
        pad = (-len(clean)) % 4
        raw = base64.b64decode(clean + ("=" * pad))
        if len(raw) >= 24 and raw[:8] == b"\x89PNG\r\n\x1a\n":
            w, h = struct.unpack(">II", raw[16:24])
            return int(w), int(h)
    except Exception:
        pass
    return 0, 0


def emit(event: dict[str, Any]) -> None:
    try:
        sys.stdout.write(json.dumps(event, separators=(",", ":")) + "\n")
        sys.stdout.flush()
    except BrokenPipeError:
        sys.exit(0)


class MddBridge:
    def __init__(
        self,
        filepath: str,
        mdd_bin: str,
        cols: int,
        rows: int,
        cell_w: int,
        cell_h: int,
        bg_osc: str,
        config_dir: str | None = None,
    ) -> None:
        self.filepath = filepath
        self.mdd_bin = mdd_bin
        self.cols = max(10, cols)
        self.content_rows = max(4, rows)
        self.pty_rows = self.content_rows + 1  # +1 for mdd's own status row
        self.cell_w = max(4, cell_w)
        self.cell_h = max(8, cell_h)
        self.bg_osc = bg_osc
        self.config_dir = config_dir

        self.pid: int = -1
        self.master_fd: int = -1
        self.running: bool = False

        # Stream parsing state
        self.buf: bytearray = bytearray()
        self.cur_row: int = 1
        self.cur_col: int = 1
        self.status_line_chars: list[str] = []
        self.last_status_text: str = ""

        # Active Kitty transmit accumulation
        self.tx_active: bool = False
        self.tx_img_id: int = 0
        self.tx_img_w: int = 0
        self.tx_img_h: int = 0
        self.tx_chunks: list[str] = []

        # Tracked document geometry for proportional scroll sync (supports multi-tile docs)
        self.img_dims: dict[int, tuple[int, int]] = {}
        self.current_img_id: int = 0
        self.current_y: int = 0
        self.current_global_y: int = 0
        self.viewport_h: int = self.content_rows * self.cell_h
        self.current_percent: int = 0

        # Query responder dedup (re-armed on resize if needed)
        self.responded_da1: bool = False

    def _set_winsize(self) -> None:
        if self.master_fd < 0:
            return
        xpixel = self.cols * self.cell_w
        ypixel = self.pty_rows * self.cell_h
        ws = struct.pack("HHHH", self.pty_rows, self.cols, xpixel, ypixel)
        try:
            fcntl.ioctl(self.master_fd, termios.TIOCSWINSZ, ws)
        except OSError:
            pass

    def start(self) -> None:
        pid, master_fd = pty.fork()
        if pid == 0:
            os.environ["TERM"] = "xterm-kitty"
            os.environ["KITTY_WINDOW_ID"] = "1"
            os.environ.pop("TMUX", None)
            os.environ.pop("ZELLIJ", None)
            os.environ.pop("ZELLIJ_SESSION_NAME", None)
            if self.config_dir:
                os.environ["XDG_CONFIG_HOME"] = self.config_dir
            try:
                os.execvp(self.mdd_bin, [self.mdd_bin, self.filepath])
            except Exception as exc:
                sys.stderr.write(f"Failed to exec {self.mdd_bin}: {exc}\n")
                os._exit(127)

        self.pid = pid
        self.master_fd = master_fd
        self.running = True
        self._set_winsize()

        # Non-blocking PTY master
        flags = fcntl.fcntl(self.master_fd, fcntl.F_GETFL)
        fcntl.fcntl(self.master_fd, fcntl.F_SETFL, flags | os.O_NONBLOCK)

        emit(
            {
                "type": "ready",
                "pid": self.pid,
                "cell_w": self.cell_w,
                "cell_h": self.cell_h,
                "cols": self.cols,
                "rows": self.content_rows,
            }
        )

    def write_pty(self, data: bytes) -> None:
        if self.master_fd < 0 or not self.running:
            return
        try:
            os.write(self.master_fd, data)
        except OSError:
            pass

    def resize(
        self,
        cols: int,
        rows: int,
        cell_w: int | None = None,
        cell_h: int | None = None,
    ) -> None:
        new_cols = max(10, cols)
        new_rows = max(4, rows)
        new_cw = cell_w if (cell_w and cell_w > 0) else self.cell_w
        new_ch = cell_h if (cell_h and cell_h > 0) else self.cell_h
        if (
            new_cols == self.cols
            and new_rows == self.content_rows
            and new_cw == self.cell_w
            and new_ch == self.cell_h
        ):
            return
        self.cols = new_cols
        self.content_rows = new_rows
        self.cell_w = new_cw
        self.cell_h = new_ch
        self.pty_rows = self.content_rows + 1
        self.viewport_h = self.content_rows * self.cell_h
        self._set_winsize()
        if self.pid > 0:
            try:
                os.kill(self.pid, signal.SIGWINCH)
            except OSError:
                pass

    def _total_doc_height(self) -> int:
        if not self.img_dims:
            return 0
        return sum(h for _, h in self.img_dims.values())

    def _tile_y_offset(self, img_id: int) -> int:
        offset = 0
        for tid in sorted(self.img_dims.keys()):
            if tid == img_id:
                return offset
            offset += self.img_dims[tid][1]
        return 0

    def scroll_to_ratio(self, ratio: float) -> None:
        """Drive mdd to the target vertical scroll ratio [0.0, 1.0]."""
        ratio = max(0.0, min(1.0, float(ratio)))
        if ratio <= 0.001:
            if self.current_global_y > 0:
                self.write_pty(b"gg")
            return
        if ratio >= 0.999:
            self.write_pty(b"G")
            return

        total_h = self._total_doc_height()
        if total_h <= 0 or total_h <= self.viewport_h:
            return

        max_scroll = max(1, total_h - self.viewport_h)
        target_y = round(ratio * max_scroll)
        delta_px = target_y - self.current_global_y
        delta_lines = round(delta_px / max(1, self.cell_h))
        if abs(delta_lines) < 1:
            return

        # Use full-page (Space / Ctrl-b), half-screen (d / u), then fine (j / k) steps
        page_lines = max(1, self.content_rows)
        half_screen_lines = max(1, (self.content_rows + 1) // 2)
        cmds: list[bytes] = []
        remaining = abs(delta_lines)
        down = delta_lines > 0

        if remaining >= page_lines * 2:
            pages = min(remaining // page_lines, 100)
            cmds.append((b" " if down else b"\x02") * pages)
            remaining -= pages * page_lines

        if remaining >= half_screen_lines:
            jumps = min(remaining // half_screen_lines, 40)
            cmds.append((b"d" if down else b"u") * jumps)
            remaining -= jumps * half_screen_lines

        fine = min(remaining, 80)
        if fine > 0:
            cmds.append((b"j" if down else b"k") * fine)

        if cmds:
            self.write_pty(b"".join(cmds))

    def _flush_status(self) -> None:
        if not self.status_line_chars:
            return
        raw_text = "".join(self.status_line_chars).strip()
        self.status_line_chars.clear()
        if not raw_text:
            return
        # Collapse excessive internal spaces
        cleaned = re.sub(r"\s{2,}", "  ", raw_text)
        if cleaned == self.last_status_text:
            return
        self.last_status_text = cleaned
        pct = self.current_percent
        m = PERCENT_RE.search(cleaned)
        if m:
            pct = int(m.group(1))
            self.current_percent = pct
        emit({"type": "status", "text": cleaned, "percent": pct})

    def _handle_kitty_apc(self, body: str) -> None:
        if ";" in body:
            header, payload = body.split(";", 1)
        else:
            header, payload = body, ""

        kv = parse_kv(header)
        action = kv.get("a", "")

        # 1. Capability query from mdd -> answer ONLY direct transmission (t=d)
        if action == "q":
            if kv.get("t") == "d":
                qid = kv.get("i", "4001")
                self.write_pty(f"\x1b_Gi={qid};OK\x1b\\".encode("ascii"))
            return

        # 2. Image transmission (start or continuation)
        if action == "t" or (not action and self.tx_active):
            if action == "t":
                self.tx_active = True
                self.tx_img_id = int(kv.get("i", "0") or "0")
                self.tx_chunks = []
                self.tx_img_w, self.tx_img_h = parse_png_dimensions(payload)
                if self.tx_img_id > 0 and self.tx_img_h > 0:
                    self.img_dims[self.tx_img_id] = (
                        self.tx_img_w,
                        self.tx_img_h,
                    )
                safe_header = ensure_quiet_2(header)
                self.tx_chunks.append(f"\x1b_G{safe_header};{payload}\x1b\\")
            else:
                self.tx_chunks.append(f"\x1b_G{header};{payload}\x1b\\")

            if kv.get("m", "0") == "0":
                emit(
                    {
                        "type": "transmit",
                        "id": self.tx_img_id,
                        "img_w": self.tx_img_w,
                        "img_h": self.tx_img_h,
                        "chunks": self.tx_chunks,
                    }
                )
                self.tx_active = False
                self.tx_chunks = []
            return

        # 3. Placement
        if action == "p":
            img_id = int(kv.get("i", "0") or "0")
            p_id = int(kv.get("p", "1") or "1")
            y = int(kv.get("y", "0") or "0")
            h = int(kv.get("h", "0") or "0")
            row_offset = max(0, self.cur_row - 1)
            col_offset = max(0, self.cur_col - 1)
            if row_offset == 0:
                if img_id > 0:
                    self.current_img_id = img_id
                self.current_y = y
                self.current_global_y = self._tile_y_offset(img_id) + y
            if h > 0 and row_offset == 0 and h >= self.viewport_h:
                self.viewport_h = h
            safe_header = ensure_quiet_2(header)
            emit(
                {
                    "type": "place",
                    "id": img_id,
                    "placement_id": p_id,
                    "row_offset": row_offset,
                    "col_offset": col_offset,
                    "params": safe_header,
                    "y": y,
                    "global_y": self.current_global_y,
                    "h": h,
                }
            )
            return

        # 4. Delete
        if action == "d":
            img_id = int(kv.get("i", "0") or "0")
            if img_id > 0 and kv.get("d") == "I":
                self.img_dims.pop(img_id, None)
            safe_header = ensure_quiet_2(header)
            emit({"type": "delete", "id": img_id, "params": safe_header})
            return

    def _process_buffer(self) -> None:
        """Consume complete escape sequences and status characters from self.buf."""
        data = bytes(self.buf)
        n = len(data)
        i = 0

        while i < n:
            b = data[i]
            if b == 0x1B:  # ESC
                if i + 1 >= n:
                    break  # Wait for next byte

                nxt = data[i + 1]

                # APC: ESC _ G ... ESC \
                if nxt == ord("_"):
                    if i + 2 >= n:
                        break
                    if data[i + 2] == ord("G"):
                        end = data.find(ST, i + 3)
                        if end == -1:
                            break  # Incomplete APC; wait for more data
                        body = data[i + 3 : end].decode("latin1")
                        self._handle_kitty_apc(body)
                        i = end + 2
                        continue
                    else:
                        end = data.find(ST, i + 2)
                        if end == -1:
                            break
                        i = end + 2
                        continue

                # OSC: ESC ] ... (BEL or ESC \)
                if nxt == ord("]"):
                    end_bel = data.find(b"\x07", i + 2)
                    end_st = data.find(ST, i + 2)
                    if end_bel == -1 and end_st == -1:
                        break
                    if end_bel != -1 and (end_st == -1 or end_bel < end_st):
                        osc_body = data[i + 2 : end_bel].decode("latin1")
                        i = end_bel + 1
                    else:
                        osc_body = data[i + 2 : end_st].decode("latin1")
                        i = end_st + 2

                    if osc_body == "11;?":
                        self.write_pty(
                            f"\x1b]11;{self.bg_osc}\x1b\\".encode("ascii")
                        )
                    elif osc_body == "10;?":
                        self.write_pty(b"\x1b]10;rgb:cdcd/d6d6/f4f4\x1b\\")
                    continue

                # CSI: ESC [ ...
                if nxt == ord("["):
                    # Wait until we have a final byte (0x40..0x7E) or reasonable bound
                    j = i + 2
                    while j < n and not (0x40 <= data[j] <= 0x7E):
                        j += 1
                    if j >= n:
                        break  # Incomplete CSI
                    seq = data[i : j + 1].decode("latin1")
                    i = j + 1

                    # Cursor position
                    if seq.endswith("H"):
                        m = CSI_H_RE.match(seq)
                        if m:
                            prev_row = self.cur_row
                            self.cur_row = int(m.group(1)) if m.group(1) else 1
                            self.cur_col = int(m.group(2)) if m.group(2) else 1
                            if (
                                prev_row == self.pty_rows
                                and self.cur_row != self.pty_rows
                                or self.cur_row == self.pty_rows
                                and self.cur_col == 1
                            ):
                                self._flush_status()
                        continue

                    # Terminal queries
                    if seq == "\x1b[16t":
                        self.write_pty(
                            f"\x1b[6;{self.cell_h};{self.cell_w}t".encode(
                                "ascii"
                            )
                        )
                    elif seq == "\x1b[14t":
                        yp = self.pty_rows * self.cell_h
                        xp = self.cols * self.cell_w
                        self.write_pty(f"\x1b[4;{yp};{xp}t".encode("ascii"))
                    elif seq in ("\x1b[c", "\x1b[0c"):
                        if not self.responded_da1:
                            self.responded_da1 = True
                        self.write_pty(b"\x1b[?62;c")
                    elif seq == "\x1b[>0q":
                        self.write_pty(b"\x1bP>|kitty(0.35.0)\x1b\\")
                    elif seq == "\x1b[?2026$p":
                        self.write_pty(b"\x1b[?2026;2$y")
                    elif seq == "\x1b[?1016$p":
                        self.write_pty(b"\x1b[?1016;2$y")
                    elif seq == "\x1b[?u":
                        self.write_pty(b"\x1b[?0u")
                    continue

                # Other 2-byte ESC sequences
                i += 2
                continue

            # Regular bytes: only capture text on mdd's status row
            if self.cur_row == self.pty_rows:
                # Decode next UTF-8 codepoint if complete
                if b < 0x80:
                    if b >= 0x20:
                        self.status_line_chars.append(chr(b))
                    i += 1
                else:
                    # Determine UTF-8 sequence length
                    if (b & 0xE0) == 0xC0:
                        clen = 2
                    elif (b & 0xF0) == 0xE0:
                        clen = 3
                    elif (b & 0xF8) == 0xF0:
                        clen = 4
                    else:
                        i += 1
                        continue
                    if i + clen > n:
                        break  # Incomplete UTF-8 char
                    try:
                        self.status_line_chars.append(
                            data[i : i + clen].decode("utf-8")
                        )
                    except UnicodeDecodeError:
                        pass
                    i += clen
            else:
                i += 1

        if i > 0:
            del self.buf[:i]

        # If status line accumulated and no more bytes are pending, flush it
        if self.status_line_chars and len(self.buf) == 0:
            self._flush_status()

    def handle_command(self, line: str) -> bool:
        line = line.strip()
        if not line:
            return True
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            return True

        cmd = msg.get("cmd")
        if cmd == "key":
            data = msg.get("data", "")
            if isinstance(data, str) and data:
                self.write_pty(data.encode("utf-8"))
        elif cmd == "resize":
            self.resize(
                int(msg.get("cols", self.cols)),
                int(msg.get("rows", self.content_rows)),
                msg.get("cell_w"),
                msg.get("cell_h"),
            )
        elif cmd == "scroll_ratio":
            self.scroll_to_ratio(float(msg.get("ratio", 0.0)))
        elif cmd == "quit":
            self.stop()
            return False
        return True

    def stop(self) -> None:
        if not self.running:
            return
        self.running = False
        try:
            if self.master_fd >= 0:
                os.write(self.master_fd, b"q")
        except OSError:
            pass
        time.sleep(0.05)
        if self.pid > 0:
            try:
                os.kill(self.pid, signal.SIGTERM)
            except OSError:
                pass
            try:
                os.waitpid(self.pid, os.WNOHANG)
            except ChildProcessError:
                pass
        if self.master_fd >= 0:
            try:
                os.close(self.master_fd)
            except OSError:
                pass
            self.master_fd = -1
        if self.config_dir:
            shutil.rmtree(self.config_dir, ignore_errors=True)
            self.config_dir = None

    def run_loop(self) -> int:
        stdin_fd = sys.stdin.fileno()
        flags = fcntl.fcntl(stdin_fd, fcntl.F_GETFL)
        fcntl.fcntl(stdin_fd, fcntl.F_SETFL, flags | os.O_NONBLOCK)
        stdin_buf = b""

        exit_code = 0
        while self.running:
            fds = [stdin_fd]
            if self.master_fd >= 0:
                fds.append(self.master_fd)

            try:
                rlist, _, _ = select.select(fds, [], [], 0.25)
            except (InterruptedError, ValueError):
                continue

            if self.master_fd in rlist:
                try:
                    chunk = os.read(self.master_fd, 65536)
                except BlockingIOError:
                    chunk = b""
                except OSError:
                    chunk = b""
                    self.running = False

                if chunk:
                    self.buf.extend(chunk)
                    self._process_buffer()
                elif not self.running:
                    break

            if stdin_fd in rlist:
                try:
                    in_chunk = os.read(stdin_fd, 65536)
                except BlockingIOError:
                    in_chunk = b""
                except OSError:
                    in_chunk = b""
                    self.running = False

                if in_chunk == b"":
                    # Parent (Neovim) closed stdin -> exit cleanly
                    self.stop()
                    break

                stdin_buf += in_chunk
                while b"\n" in stdin_buf:
                    raw_line, stdin_buf = stdin_buf.split(b"\n", 1)
                    if not self.handle_command(
                        raw_line.decode("utf-8", errors="replace")
                    ):
                        break

            # Check if child mdd exited
            if self.pid > 0 and self.running:
                try:
                    wpid, status = os.waitpid(self.pid, os.WNOHANG)
                    if wpid == self.pid:
                        exit_code = os.waitstatus_to_exitcode(status)
                        self.running = False
                        break
                except ChildProcessError:
                    self.running = False
                    break

        self.stop()
        emit({"type": "exit", "code": exit_code})
        return exit_code


def main() -> int:
    parser = argparse.ArgumentParser(description="mdd.nvim PTY bridge")
    parser.add_argument("--file", required=True, help="Markdown file path")
    parser.add_argument("--mdd-bin", default="mdd", help="Path to mdd binary")
    parser.add_argument(
        "--cols", type=int, default=80, help="Preview width in columns"
    )
    parser.add_argument(
        "--rows", type=int, default=24, help="Preview height in rows"
    )
    parser.add_argument(
        "--cell-w", type=int, default=0, help="Cell pixel width (0=auto)"
    )
    parser.add_argument(
        "--cell-h", type=int, default=0, help="Cell pixel height (0=auto)"
    )
    parser.add_argument(
        "--bg", default="rgb:1e1e/1e1e/2e2e", help="OSC 11 background rgb"
    )
    parser.add_argument(
        "--config-dir",
        default=None,
        help="Temporary XDG_CONFIG_HOME for custom mddog theme",
    )
    args = parser.parse_args()

    auto_cw, auto_ch = detect_cell_size()
    cw = args.cell_w if args.cell_w > 0 else auto_cw
    ch = args.cell_h if args.cell_h > 0 else auto_ch

    bridge = MddBridge(
        filepath=args.file,
        mdd_bin=args.mdd_bin,
        cols=args.cols,
        rows=args.rows,
        cell_w=cw,
        cell_h=ch,
        bg_osc=args.bg,
        config_dir=args.config_dir,
    )

    def _handle_sig(_signum: int, _frame: Any) -> None:
        bridge.stop()
        sys.exit(0)

    signal.signal(signal.SIGTERM, _handle_sig)
    signal.signal(signal.SIGINT, _handle_sig)

    bridge.start()
    return bridge.run_loop()


if __name__ == "__main__":
    sys.exit(main())
