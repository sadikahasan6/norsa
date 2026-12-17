| Place | Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |
|------:|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|
| 1st | ziex | /plaintext | 12,456 | 3.52 | 13.00 | 70 | 0 |
| 2nd | axum | /plaintext | 12,358 | 3.53 | 10.00 | 130 | 0 |
| 3rd | norsa | /plaintext | 11,173 | 4.00 | 13.00 | 202 | 0 |
| 4th | sveltekit | /plaintext | 4,224 | 11.32 | 34.00 | 136 | 0 |
| 5th | laravel | /plaintext | 2,170 | 22.98 | 83.00 | 1,078 | 0 |
| 1st | ziex | /html | 12,322 | 3.57 | 12.00 | 287 | 0 |
| 2nd | norsa | /html | 11,358 | 3.92 | 12.00 | 459 | 0 |
| 3rd | axum | /html | 10,931 | 4.06 | 13.00 | 387 | 0 |
| 4th | laravel | /html | 2,120 | 23.43 | 78.00 | 1,336 | 0 |
| 5th | sveltekit | /html | 1,548 | 31.84 | 85.00 | 4,201 | 0 |
