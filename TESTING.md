# Solaris SPARC test results

## Indiana Jones display and audio capture

A ScummVM 2026.4 qualification run exercised four display upload modes for
about one minute each. The measured backend timings apply to that scene and
build.

| Upload mode | Measured batches | Mean backend time | Mean CPU busy |
| --- | ---: | ---: | ---: |
| Baseline | 34 | 6.36 ms | 60.7% |
| Blit | 33 | 6.13 ms | 61.4% |
| CPU | 35 | 5.39 ms | 59.3% |
| Packed | 34 | 5.69 ms | 59.9% |

All four captures recorded zero missing audio capture bytes. The audio error
counter was 1 at the end of every run. In the baseline it was already 1 at
the start. In the other three runs it went from 0 to 1. Treat these results
as a comparison of the measured scene, with audio error investigation open.

This qualification used the 2026.4 candidate. The package recipe in this
branch selects 2026.2.0.
