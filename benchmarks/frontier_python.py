"""Joins, set logic, grouping and live workloads on 1M rows for Pandas,
Polars and DuckDB, matching benchmarks/frontier_benchmark.dart row for row.

Usage: python frontier_python.py pandas|polars|duckdb [cores-label]
Prints `library|operation|ms` lines. Polars and DuckDB use every core
unless POLARS_MAX_THREADS=1 or `duckdb ... 1` asks for one. Run the whole
comparison with run_frontier.ps1.
"""

from __future__ import annotations

import random
import statistics
import sys
import time

N, KEYS = 1_000_000, 100_000


def timed(fn, trials=7):
    # two warm-up runs, matching the Dart side
    fn()
    fn()
    samples = []
    for _ in range(trials):
        start = time.perf_counter_ns()
        fn()
        samples.append((time.perf_counter_ns() - start) / 1e6)
    return statistics.median(samples)


def columns():
    return {
        "ids": [(i * 7919) % KEYS for i in range(N)],
        "values": [i / 3 for i in range(N)],
        "dim_ids": list(range(KEYS)),
        "dim_labels": [f"L{i}" for i in range(KEYS)],
        "many_ids": [i % KEYS for i in range(2 * KEYS)],
        "many_labels": [f"M{i}" for i in range(2 * KEYS)],
        "half_ids": list(range(0, KEYS, 2)),
        "words": [f"customer-{(i * 7919) % KEYS}" for i in range(N)],
        "half_words": [f"customer-{i}" for i in range(0, KEYS, 2)],
    }


def edit_loop(edit, read):
    rnd = random.Random(1)

    def run():
        for _ in range(200):
            edit(rnd.randrange(N), rnd.random() * 100)
            read()

    return timed(run, trials=3) / 200


def run_pandas(_):
    import pandas as pd

    c = columns()
    facts = pd.DataFrame({"id": pd.array(c["ids"], dtype="int32"), "value": c["values"]})
    dims = pd.DataFrame({"id": pd.array(c["dim_ids"], dtype="int32"), "label": c["dim_labels"]})
    many = pd.DataFrame({"id": pd.array(c["many_ids"], dtype="int32"), "label": c["many_labels"]})
    half = pd.DataFrame({"id": pd.array(c["half_ids"], dtype="int32")})
    words = pd.DataFrame({"word": c["words"]})
    half_words = pd.DataFrame({"word": c["half_words"]})
    lib = f"pandas {pd.__version__}"
    yield lib, "join every-left-row 1M x 100k", timed(lambda: facts.merge(dims, on="id", how="left"))
    yield lib, "join only-matches 1M x 50k", timed(lambda: facts.merge(half, on="id", how="inner"))
    yield lib, "join only-matches 1M x 100k with text", timed(lambda: facts.merge(dims, on="id", how="inner"))
    yield lib, "join 1M x 200k -> 2M rows", timed(lambda: facts.merge(many, on="id", how="left"))
    yield lib, "join every-key 1M x 100k", timed(lambda: facts.merge(dims, on="id", how="outer"))
    yield lib, "join only-matches on text keys 1M x 50k", timed(lambda: words.merge(half_words, on="word"))
    yield lib, "foundIn filter 1M", timed(lambda: facts[facts["id"].isin(half["id"])])
    yield lib, "not foundIn filter 1M", timed(lambda: facts[~facts["id"].isin(half["id"])])
    yield lib, "compare filter 1M (keeps half)", timed(lambda: facts[facts["value"] > N / 6])
    yield lib, "distinct on id 1M", timed(lambda: facts.drop_duplicates(subset=["id"]))
    yield lib, "distinct whole rows 1M", timed(lambda: facts.drop_duplicates())
    yield lib, "group by id sum 1M (100k groups)", timed(lambda: facts.groupby("id")["value"].sum())
    yield lib, "sum over rows 250k..750k", timed(lambda: facts["value"].iloc[250000:750001].sum())
    yield lib, "sort 1M text keys", timed(lambda: words.sort_values("word"))
    column = facts.columns.get_loc("value")

    def edit(row, value):
        facts.iat[row, column] = value

    yield lib, "edit a cell then read sum+max (per edit)", edit_loop(
        edit, lambda: (facts["value"].sum(), facts["value"].max()))


def run_polars(cores):
    import polars as pl

    c = columns()
    facts = pl.DataFrame({"id": pl.Series(c["ids"], dtype=pl.Int32), "value": c["values"]})
    dims = pl.DataFrame({"id": pl.Series(c["dim_ids"], dtype=pl.Int32), "label": c["dim_labels"]})
    many = pl.DataFrame({"id": pl.Series(c["many_ids"], dtype=pl.Int32), "label": c["many_labels"]})
    half = pl.DataFrame({"id": pl.Series(c["half_ids"], dtype=pl.Int32)})
    words = pl.DataFrame({"word": c["words"]})
    half_words = pl.DataFrame({"word": c["half_words"]})
    lib = f"polars {pl.__version__} ({cores})"
    yield lib, "join every-left-row 1M x 100k", timed(lambda: facts.join(dims, on="id", how="left"))
    yield lib, "join only-matches 1M x 50k", timed(lambda: facts.join(half, on="id", how="inner"))
    yield lib, "join only-matches 1M x 100k with text", timed(lambda: facts.join(dims, on="id", how="inner"))
    yield lib, "join 1M x 200k -> 2M rows", timed(lambda: facts.join(many, on="id", how="left"))
    yield lib, "join every-key 1M x 100k", timed(
        lambda: facts.join(dims, on="id", how="full", coalesce=True))
    yield lib, "join only-matches on text keys 1M x 50k", timed(
        lambda: words.join(half_words, on="word", how="inner"))
    yield lib, "foundIn filter 1M", timed(lambda: facts.join(half, on="id", how="semi"))
    yield lib, "not foundIn filter 1M", timed(lambda: facts.join(half, on="id", how="anti"))
    yield lib, "compare filter 1M (keeps half)", timed(lambda: facts.filter(pl.col("value") > N / 6))
    yield lib, "distinct on id 1M", timed(
        lambda: facts.unique(subset=["id"], keep="first", maintain_order=True))
    yield lib, "distinct whole rows 1M", timed(lambda: facts.unique(keep="first", maintain_order=True))
    yield lib, "group by id sum 1M (100k groups)", timed(
        lambda: facts.group_by("id", maintain_order=True).agg(pl.col("value").sum()))
    yield lib, "sum over rows 250k..750k", timed(lambda: facts["value"].slice(250000, 500001).sum())
    yield lib, "sort 1M text keys", timed(lambda: words.sort("word"))

    def edit(row, value):
        facts[row, "value"] = value

    yield lib, "edit a cell then read sum+max (per edit)", edit_loop(
        edit, lambda: (facts["value"].sum(), facts["value"].max()))


def run_duckdb(cores):
    import duckdb

    con = duckdb.connect()
    if cores == "1 core":
        con.execute("SET threads=1")
    con.execute(f"CREATE TABLE facts AS SELECT ((i * 7919) % {KEYS})::INTEGER AS id, i / 3.0 AS value FROM range({N}) t(i)")
    con.execute(f"CREATE TABLE dims AS SELECT i::INTEGER AS id, 'L' || i AS label FROM range({KEYS}) t(i)")
    con.execute(f"CREATE TABLE many AS SELECT (i % {KEYS})::INTEGER AS id, 'M' || i AS label FROM range({2 * KEYS}) t(i)")
    con.execute(f"CREATE TABLE half AS SELECT i::INTEGER AS id FROM range(0, {KEYS}, 2) t(i)")
    con.execute(f"CREATE TABLE words AS SELECT 'customer-' || ((i * 7919) % {KEYS}) AS word FROM range({N}) t(i)")
    con.execute(f"CREATE TABLE half_words AS SELECT 'customer-' || i AS word FROM range(0, {KEYS}, 2) t(i)")
    lib = f"duckdb {duckdb.__version__} ({cores})"

    def make(sql):
        return lambda: con.execute(f"CREATE OR REPLACE TEMP TABLE r AS {sql}")

    yield lib, "join every-left-row 1M x 100k", timed(make("SELECT * FROM facts LEFT JOIN dims USING (id)"))
    yield lib, "join only-matches 1M x 50k", timed(make("SELECT * FROM facts JOIN half USING (id)"))
    yield lib, "join only-matches 1M x 100k with text", timed(make("SELECT * FROM facts JOIN dims USING (id)"))
    yield lib, "join 1M x 200k -> 2M rows", timed(make("SELECT * FROM facts LEFT JOIN many USING (id)"))
    yield lib, "join every-key 1M x 100k", timed(make("SELECT * FROM facts FULL JOIN dims USING (id)"))
    yield lib, "join only-matches on text keys 1M x 50k", timed(make("SELECT * FROM words JOIN half_words USING (word)"))
    yield lib, "foundIn filter 1M", timed(make("SELECT * FROM facts SEMI JOIN half USING (id)"))
    yield lib, "not foundIn filter 1M", timed(make("SELECT * FROM facts ANTI JOIN half USING (id)"))
    yield lib, "compare filter 1M (keeps half)", timed(make(f"SELECT * FROM facts WHERE value > {N / 6}"))
    yield lib, "distinct on id 1M", timed(make("SELECT DISTINCT ON (id) * FROM facts"))
    yield lib, "distinct whole rows 1M", timed(make("SELECT DISTINCT * FROM facts"))
    yield lib, "group by id sum 1M (100k groups)", timed(make("SELECT id, sum(value) FROM facts GROUP BY id"))
    yield lib, "sum over rows 250k..750k", timed(
        lambda: con.execute("SELECT sum(value) FROM facts WHERE rowid BETWEEN 250000 AND 750000").fetchall())
    yield lib, "sort 1M text keys", timed(make("SELECT * FROM words ORDER BY word"))
    yield lib, "edit a cell then read sum+max (per edit)", edit_loop(
        lambda row, value: con.execute("UPDATE facts SET value = ? WHERE rowid = ?", [value, row]),
        lambda: con.execute("SELECT sum(value), max(value) FROM facts").fetchall())


if __name__ == "__main__":
    library = sys.argv[1]
    cores = sys.argv[2] if len(sys.argv) > 2 else "all cores"
    runner = {"pandas": run_pandas, "polars": run_polars, "duckdb": run_duckdb}[library]
    for lib, operation, ms in runner(cores):
        print(f"{lib}|{operation}|{ms:.3f}", flush=True)
