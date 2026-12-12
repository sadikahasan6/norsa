#!/usr/bin/env python3
"""SQLite insert + query micro-benchmark."""
import sqlite3
import time

ROWS = 100000
QUERIES = 1000

conn = sqlite3.connect(":memory:")
cur = conn.cursor()
cur.execute("CREATE TABLE t (a INTEGER, b TEXT)")

start = time.time()
cur.executemany("INSERT INTO t (a, b) VALUES (?, ?)",
                ((i, f"row{i}") for i in range(ROWS)))
conn.commit()
insert_s = time.time() - start

start = time.time()
for _ in range(QUERIES):
    cur.execute("SELECT COUNT(*) FROM t WHERE a > ?", (ROWS // 2,))
    cur.fetchone()
query_s = time.time() - start

print(f"sqlite_insert_rows={ROWS}")
print(f"sqlite_insert_s={insert_s:.3f}")
print(f"sqlite_queries={QUERIES}")
print(f"sqlite_query_s={query_s:.3f}")
conn.close()
