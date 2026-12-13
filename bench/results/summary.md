| Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |
|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|
| norsa | /plaintext | 18,599 | 2.21 | 5.00 | 6,384 | 0 |
| norsa | /html | 16,308 | 2.55 | 6.00 | 16,951 | 0 |
| axum | /plaintext | 23,294 | 1.61 | 4.00 | 130 | 0 |
| axum | /html | 23,184 | 1.62 | 4.00 | 387 | 0 |
| django | /plaintext | 2,199 | 22.21 | 42.00 | 189 | 0 |
| django | /html | 1,521 | 32.32 | 43.00 | 517 | 0 |
| sveltekit | /plaintext | 6,389 | 7.34 | 18.00 | 136 | 0 |
| sveltekit | /html | 2,577 | 18.89 | 36.00 | 4,201 | 0 |
| ziex | /plaintext | 18,859 | 2.17 | 5.00 | 70 | 0 |
| ziex | /html | 22,533 | 1.76 | 4.00 | 287 | 0 |
| laravel | /plaintext | 3,705 | 12.99 | 40.00 | 1,078 | 0 |
| laravel | /html | 2,232 | 21.85 | 72.00 | 1,336 | 0 |
