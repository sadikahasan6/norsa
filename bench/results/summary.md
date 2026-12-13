| Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |
|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|
| norsa | /plaintext | 16,244 | 2.57 | 6.00 | 16,662 | 0 |
| norsa | /html | 16,664 | 2.48 | 6.00 | 16,950 | 0 |
| axum | /plaintext | 22,899 | 1.63 | 4.00 | 130 | 0 |
| axum | /html | 15,415 | 2.71 | 8.00 | 387 | 0 |
| django | /plaintext | 1,704 | 28.81 | 45.00 | 189 | 0 |
| django | /html | 1,309 | 37.60 | 78.00 | 517 | 0 |
| sveltekit | /plaintext | 5,404 | 8.76 | 19.00 | 136 | 0 |
| sveltekit | /html | 2,714 | 17.92 | 33.00 | 4,200 | 0 |
| ziex | /plaintext | 23,661 | 1.60 | 4.00 | 70 | 0 |
| ziex | /html | 17,940 | 2.31 | 5.00 | 287 | 0 |
| laravel | /plaintext | 3,720 | 12.95 | 39.00 | 1,078 | 0 |
| laravel | /html | 2,290 | 21.36 | 76.00 | 1,336 | 0 |
