"""Writes the 1M-row files benchmarks/read_benchmark.dart reads, and times Polars
reading them. Run with the folder to write into:

    python benchmarks/read_data.py <folder>
"""
import datetime as dt
import sys
import time

import polars as pl

out = sys.argv[1]
n = 1_000_000
i = pl.int_range(0, n, eager=True)
frame = pl.DataFrame({
    "id": (i * 7919 % 100_000).cast(pl.Int32),
    "value": pl.Series([None if k % 10 == 0 else k / 3 for k in range(n)]),
    "word": pl.Series([f"customer-{k % 100_000}" for k in range(n)]),
    "flag": i % 3 == 0,
    "day": pl.date_range(dt.date(2000, 1, 1), dt.date(2000, 1, 1) + dt.timedelta(days=n - 1), eager=True),
})
frame.write_csv(f"{out}/data.csv")
frame.write_ndjson(f"{out}/data.ndjson")
frame.write_ipc(f"{out}/data.arrow", compression="uncompressed")
frame.write_parquet(f"{out}/data_zstd.parquet")
frame.write_parquet(f"{out}/data_snappy.parquet", compression="snappy")


def best(read):
    times = []
    for _ in range(4):
        start = time.perf_counter()
        read()
        times.append((time.perf_counter() - start) * 1000)
    return min(times)


for name, read in [
    ("csv", lambda: pl.read_csv(f"{out}/data.csv", try_parse_dates=True)),
    ("ndjson", lambda: pl.read_ndjson(f"{out}/data.ndjson")),
    ("arrow", lambda: pl.read_ipc(f"{out}/data.arrow", memory_map=False)),
    ("parquet zstd", lambda: pl.read_parquet(f"{out}/data_zstd.parquet")),
    ("parquet snappy", lambda: pl.read_parquet(f"{out}/data_snappy.parquet")),
]:
    print(f"polars {name:<15} {best(read):7.1f} ms")
