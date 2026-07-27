#!/usr/bin/env python3
"""Deterministic terminal workloads for SunShell Instruments measurements."""

from __future__ import annotations

import argparse
import os
import sys
import time


def write_all(payload: bytes) -> None:
    view = memoryview(payload)
    while view:
        written = os.write(sys.stdout.fileno(), view)
        view = view[written:]


def ansi_flood(byte_target: int) -> int:
    row = (
        b"\x1b[38;2;80;200;255mSunShell\x1b[0m "
        b"\x1b[1;33mANSI parser/render benchmark\x1b[0m "
        b"0123456789abcdefghijklmnopqrstuvwxyz\r\n"
    )
    chunk = row * max(1, (64 * 1024) // len(row))
    written = 0
    while written < byte_target:
        payload = chunk[: min(len(chunk), byte_target - written)]
        write_all(payload)
        written += len(payload)
    return written


def scrollback(byte_target: int) -> int:
    written = 0
    line_number = 0
    while written < byte_target:
        line = (
            f"{line_number:09d} "
            "scrollback resize and reflow workload "
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ 0123456789\n"
        ).encode()
        payload = line[: byte_target - written]
        write_all(payload)
        written += len(payload)
        line_number += 1
    return written


def tui(frames: int, rows: int, columns: int) -> int:
    total = 0
    enter_sequence = b"\x1b[?1049h\x1b[?25l"
    write_all(enter_sequence)
    total += len(enter_sequence)
    try:
        for frame in range(frames):
            parts = [b"\x1b[H"]
            for row in range(rows):
                fill = chr(0x2588 if (row + frame) % 3 == 0 else 0x2592)
                label = f" frame={frame:06d} row={row:02d} "
                content = (label + fill * columns)[:columns]
                color = 31 + ((row + frame) % 7)
                parts.append(f"\x1b[{color}m{content}\x1b[0m".encode())
                if row + 1 < rows:
                    parts.append(b"\r\n")
            payload = b"".join(parts)
            write_all(payload)
            total += len(payload)
    finally:
        exit_sequence = b"\x1b[0m\x1b[?25h\x1b[?1049l"
        write_all(exit_sequence)
        total += len(exit_sequence)
    return total


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Emit repeatable ANSI workloads into the current terminal."
    )
    parser.add_argument(
        "--mode",
        choices=("ansi", "scrollback", "tui"),
        default="ansi",
    )
    parser.add_argument("--bytes", type=int, default=100 * 1024 * 1024)
    parser.add_argument("--frames", type=int, default=2_000)
    parser.add_argument("--rows", type=int, default=40)
    parser.add_argument("--columns", type=int, default=120)
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if args.bytes <= 0 or args.frames <= 0 or args.rows <= 0 or args.columns <= 0:
        raise SystemExit("all numeric arguments must be positive")

    started = time.perf_counter()
    if args.mode == "ansi":
        count = ansi_flood(args.bytes)
    elif args.mode == "scrollback":
        count = scrollback(args.bytes)
    else:
        count = tui(args.frames, args.rows, args.columns)
    elapsed = max(time.perf_counter() - started, 1e-9)
    mib = count / (1024 * 1024)
    print(
        f"\n{args.mode}: {mib:.2f} MiB in {elapsed:.3f}s "
        f"({mib / elapsed:.2f} MiB/s)",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
