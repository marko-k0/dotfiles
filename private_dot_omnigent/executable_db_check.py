#!/usr/bin/env python3
"""Report and maintain ~/.omnigent/chat.db (SQLite).

Read-only by default. Two opt-in actions:

  --optimize   PRAGMA optimize (safe while the server is running): refreshes
               planner statistics where they help.
  --vacuum     VACUUM: rewrites the database to reclaim free pages. Needs space
               equal to the database, and refuses to run while the server or a
               WAL is live.

What omnigent already does (checked in its source, not guessed): every
connection gets journal_mode=WAL, synchronous=NORMAL, busy_timeout=20000 and
foreign_keys=ON (omnigent/db/utils.py). Those are per connection, so they cannot
be read back from the file; this script reports the ones that are persistent.

Not set by omnigent, and not settable from outside: cache_size, temp_store and
mmap_size are per-connection PRAGMAs with no config or env knob, so tuning them
means a change upstream.
"""

from __future__ import annotations

import argparse
import sqlite3
import sys
from pathlib import Path

DB = Path.home() / ".omnigent" / "chat.db"


def human(n: float) -> str:
    return f"{n / 1e9:.2f} GB" if n >= 1e9 else f"{n / 1e6:.1f} MB"


def open_ro(path: Path) -> sqlite3.Connection:
    return sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=10)


def report(path: Path) -> int:
    if not path.exists():
        print(f"no database at {path}", file=sys.stderr)
        return 2
    con = open_ro(path)
    try:
        q = lambda sql: con.execute(sql).fetchone()[0]
        page_size = q("PRAGMA page_size")
        pages = q("PRAGMA page_count")
        free = q("PRAGMA freelist_count")
        journal = q("PRAGMA journal_mode")
        auto_vac = q("PRAGMA auto_vacuum")
        print(f"database      {path}")
        print(f"journal_mode  {journal}")
        print(f"page_size     {page_size} bytes")
        print(f"pages         {pages}")
        print(f"size          {human(pages * page_size)}")
        print(f"free pages    {free} ({human(free * page_size)}, "
              f"{100 * free / pages:.1f}%)" if pages else "free pages    0")
        print(f"auto_vacuum   {auto_vac} (0=off, 2=incremental)")

        wal = path.with_name(path.name + "-wal")
        if wal.exists():
            print(f"wal           {human(wal.stat().st_size)}")

        backups = sorted(path.parent.glob(path.name + ".bak*"))
        if backups:
            total = sum(b.stat().st_size for b in backups if b.is_file())
            dirs = [b for b in backups if b.is_dir()]
            print(f"backups       {len(backups)} entries, {human(total)}"
                  + (f", {len(dirs)} are directories" if dirs else ""))

        print("\nlargest tables (dbstat):")
        try:
            rows = con.execute(
                "select name, sum(pgsize) p from dbstat group by name order by p desc limit 8"
            ).fetchall()
            for name, size in rows:
                print(f"  {name:44} {human(size)}")
        except sqlite3.DatabaseError as exc:
            print(f"  (dbstat unavailable: {exc})")
        return 0
    finally:
        con.close()


def optimize(path: Path) -> int:
    con = sqlite3.connect(str(path), timeout=30)
    try:
        con.execute("PRAGMA optimize")
        con.commit()
        print("PRAGMA optimize: done")
        return 0
    finally:
        con.close()


def vacuum(path: Path) -> int:
    wal = path.with_name(path.name + "-wal")
    if wal.exists() and wal.stat().st_size > 0:
        print("refusing: a WAL file is present; stop the omnigent server first", file=sys.stderr)
        return 2
    need = path.stat().st_size
    import shutil

    if shutil.disk_usage(path.parent).free < need:
        print("refusing: not enough free space to rewrite the database", file=sys.stderr)
        return 2
    before = path.stat().st_size
    con = sqlite3.connect(str(path), timeout=60)
    try:
        con.execute("VACUUM")
        con.commit()
        # VACUUM writes through the WAL; fold it back before measuring, or the
        # reported size is the pre-vacuum file.
        con.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        con.commit()
    finally:
        con.close()
    print(f"VACUUM: done ({human(before)} -> {human(path.stat().st_size)})")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--db", type=Path, default=DB, help=f"database path (default {DB})")
    ap.add_argument("--optimize", action="store_true", help="run PRAGMA optimize")
    ap.add_argument("--vacuum", action="store_true", help="run VACUUM (server must be stopped)")
    args = ap.parse_args()

    if not args.db.exists():
        print(f"no database at {args.db}", file=sys.stderr)
        return 2
    rc = report(args.db)
    if rc == 0 and args.optimize:
        rc = optimize(args.db)
    if rc == 0 and args.vacuum:
        rc = vacuum(args.db)
    return rc


if __name__ == "__main__":
    sys.exit(main())
