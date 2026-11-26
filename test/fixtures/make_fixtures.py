"""Writes the Arrow and Parquet files read by test/read_test.dart.

Every value is a formula of its row number i, mirrored in the test. Run
from the repository root with Polars and DuckDB installed:

    python test/fixtures/make_fixtures.py
"""
import datetime as dt
import os

import duckdb
import polars as pl

here = os.path.dirname(os.path.abspath(__file__))
n = 1200


def rows(start, stop):
    r = range(start, stop)
    return pl.DataFrame({
        "i8": pl.Series([i % 200 - 100 for i in r], dtype=pl.Int8),
        "i16": pl.Series([i * 10 - 15000 for i in r], dtype=pl.Int16),
        "i32": pl.Series([None if i % 7 == 0 else i * 7919 - 10_000_000 for i in r], dtype=pl.Int32),
        "i64": pl.Series([i * 3_000_000_007 - 2**40 for i in r], dtype=pl.Int64),
        "u8": pl.Series([i % 256 for i in r], dtype=pl.UInt8),
        "u16": pl.Series([i * 20 % 65536 for i in r], dtype=pl.UInt16),
        "u32": pl.Series([i * 1_431_655 % 2**32 for i in r], dtype=pl.UInt32),
        "f32": pl.Series([i / 4 for i in r], dtype=pl.Float32),
        "f64": pl.Series([None if i % 5 == 0 else i / 3 for i in r], dtype=pl.Float64),
        "flag": pl.Series([None if i % 11 == 0 else i % 3 == 0 for i in r], dtype=pl.Boolean),
        "text": pl.Series([None if i % 13 == 0 else (f"row-{i}-long-tail" if i % 2 else f"r{i}") for i in r], dtype=pl.Utf8),
        "cat": pl.Series([["red", "green", "blue"][i % 3] for i in r], dtype=pl.Categorical),
        "day": pl.Series([dt.date(2000, 1, 1) + dt.timedelta(days=i) for i in r], dtype=pl.Date),
        "at_us": pl.Series([dt.datetime(2024, 1, 1) + dt.timedelta(microseconds=i * 1234567) for i in r], dtype=pl.Datetime("us")),
        "at_ns": pl.Series([dt.datetime(2024, 1, 1) + dt.timedelta(microseconds=i * 1234567) for i in r], dtype=pl.Datetime("ns")),
        "at_ms_tz": pl.Series([dt.datetime(2024, 1, 1, tzinfo=dt.timezone.utc) + dt.timedelta(seconds=i) for i in r], dtype=pl.Datetime("ms", "UTC")).dt.convert_time_zone("Asia/Tokyo"),
        "wait": pl.Series([dt.timedelta(milliseconds=i * 1500) for i in r], dtype=pl.Duration("ms")),
        "clock": pl.Series([dt.time(i // 3600 % 24, i // 60 % 60, i % 60) for i in r], dtype=pl.Time),
    })


with pl.StringCache():
    frame = pl.concat([rows(0, 600), rows(600, n)], rechunk=False)

frame.write_ipc(os.path.join(here, "types.arrow"), compression="uncompressed")
frame.write_ipc(os.path.join(here, "types_compat.arrow"), compression="uncompressed", compat_level=pl.CompatLevel.oldest())
frame.write_ipc_stream(os.path.join(here, "types.arrows"), compression="uncompressed")
frame.write_ipc(os.path.join(here, "types_lz4.arrow"), compression="lz4")

# parquet: Polars with each codec, and DuckDB's own writer in both page
# versions; times of day are left out of DuckDB's copy
for codec in ["uncompressed", "snappy", "gzip", "zstd", "lz4"]:
    frame.write_parquet(os.path.join(here, f"types_{codec}.parquet"), compression=codec, row_group_size=400)
frame.write_parquet(os.path.join(here, "types_v1.parquet"), compression="snappy", data_page_size=4096, use_pyarrow=False)
con = duckdb.connect()
source = os.path.join(here, "types_uncompressed.parquet").replace("\\", "/")
for version in ["V1", "V2"]:
    path = os.path.join(here, f"duckdb_{version.lower()}.parquet").replace("\\", "/")
    con.execute(f"COPY (SELECT * FROM read_parquet('{source}')) TO '{path}' "
                f"(FORMAT parquet, COMPRESSION snappy, PARQUET_VERSION {version}, ROW_GROUP_SIZE 512)")
print("ok")
