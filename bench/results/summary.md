Session: 20261219-124050
Started: 2026-12-19T12:40:50+06:00
Host: Linux 7.3.9-1-cachyos x86_64 GNU/Linux, 4 CPUs, autocannon autocannon v8.0.0, 2 loadgen workers, 50 connections, 10 s x 3 runs

| Place | Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |
|------:|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|
| 1st | ziex | /plaintext | 13,307 | 3.26 | 15.00 | 70 | 0 |
| 2nd | norsa | /plaintext | 12,510 | 3.50 | 17.00 | 490 | 0 |
| 1st | ziex | /html | 16,829 | 2.48 | 10.00 | 287 | 0 |
| 2nd | norsa | /html | 13,204 | 3.29 | 15.00 | 843 | 0 |

Run-to-run spread:
  norsa      /plaintext 3 runs, min 12,389, max 13,890 (spread 12.0% of median)
  norsa      /html      3 runs, min 12,777, max 13,493 (spread 5.4% of median)
  ziex       /plaintext 3 runs, min 12,542, max 18,340 (spread 43.6% of median)
  ziex       /html      3 runs, min 12,127, max 17,409 (spread 31.4% of median)
