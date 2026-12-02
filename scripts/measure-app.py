#!/usr/bin/env python3
"""Sample a production Heft window after its index of a benchmark tree reaches SQLite."""
import json
from pathlib import Path
import sqlite3
import statistics
import subprocess
import sys
import time

program = Path(sys.argv[1]).resolve(strict=True)
root = Path(sys.argv[2]).resolve(strict=True)
minimum_files = int(sys.argv[3])
ledger = Path.home() / "Library/Application Support/Heft/heft.sqlite"
roots = f"({json.dumps(str(root))})"
started = time.time()
process = subprocess.Popen([str(program), "-scanRoots", roots, "-lastIndexedRoots", roots,
                            "-backgroundRefresh", "YES", "-notifications", "NO"])
try:
    deadline = time.monotonic() + 180
    indexed = 0
    while time.monotonic() < deadline:
        if process.poll() is not None:
            sys.exit("The app exited before publishing its scan.")
        if ledger.exists():
            with sqlite3.connect(f"{ledger.as_uri()}?mode=ro", uri=True) as db:
                if db.execute("SELECT 1 FROM sqlite_master WHERE name='dir_snapshots'").fetchone():
                    for raw_roots, raw_rows in db.execute(
                            "SELECT roots,payload FROM dir_snapshots WHERE ts >= ?", (started,)):
                        if json.loads(raw_roots) == [str(root)]:
                            indexed = max((row["fileCount"] for row in json.loads(raw_rows)), default=0)
        if indexed >= minimum_files:
            break
        time.sleep(1)
    else:
        sys.exit(f"The native app did not record the requested tree ({indexed} files verified).")
    time.sleep(5)
    # Window metadata is sufficient; the benchmark never records pixels.
    subprocess.run(["xcrun", "swift", "-", str(process.pid)], input="""
import CoreGraphics
import Foundation
let pid = Int(CommandLine.arguments[1])!
let flags: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
let windows = CGWindowListCopyWindowInfo(flags, kCGNullWindowID) as? [[String: Any]] ?? []
let visible = windows.contains { window in
    guard window[kCGWindowOwnerPID as String] as? Int == pid,
          window[kCGWindowLayer as String] as? Int == 0,
          let bounds = window[kCGWindowBounds as String] as? [String: Double] else { return false }
    return (bounds["Width"] ?? 0) >= 700 && (bounds["Height"] ?? 0) >= 450
}
guard visible else { fatalError("The benchmark could not verify a visible Heft window.") }
""", text=True, check=True)
    samples = []
    for _ in range(10):
        samples.append(int(subprocess.check_output(["ps", "-p", str(process.pid), "-o", "rss="])))
        time.sleep(1)
    print(f"Native window, {indexed:,} files indexed: median {statistics.median(samples)/1024:.1f} MiB RSS "
          f"(range {min(samples)/1024:.1f}–{max(samples)/1024:.1f} MiB over ten seconds).")
finally:
    if process.poll() is None:
        process.terminate()
        process.wait(timeout=15)
