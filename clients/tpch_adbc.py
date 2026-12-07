"""tpch_adbc.py <uri> <queries-dir> <reps> <out-dir>: TPC-H (any *.sql set) through Python ADBC Flight SQL.

<uri> grpc://host:port, or duckdb:<data-root> for the reference answers (in-process DuckDB, views tpch.<table> over
<data-root>/tpch/<table>/*.parquet, same timing and normalisation). Per query: <reps> runs (first = cold), wall time of
execute + fetch of the whole Arrow result, row count, checksum (rows normalised as in FlightTpch.java: non-integer
numbers to 10 significant digits, sorted). Writes <out-dir>/<query>.tsv and <out-dir>/summary.tsv:
query, status, rows, checksum, cold_s, min_s, median_s (same columns as FlightTpch.java).
"""
import datetime
import decimal
import glob
import hashlib
import json
import os
import sys
import time

TABLES = ["lineitem", "orders", "partsupp", "part", "customer", "supplier", "nation", "region"]


def norm(v):
    if v is None:
        return "NULL"
    if isinstance(v, bool):
        return str(v).lower()
    if isinstance(v, int):
        return str(v)
    if isinstance(v, (float, decimal.Decimal)):
        return f"{float(v):.10g}"
    if isinstance(v, (datetime.date, datetime.datetime)):
        return v.isoformat()
    return str(v)


def rows_of(t):
    cols = [c.to_pylist() for c in t.columns]
    return ["\t".join(norm(c[i]) for c in cols) for i in range(t.num_rows)]


def connect(uri):
    if uri.startswith("duckdb:"):
        import duckdb
        con = duckdb.connect()
        con.execute("CREATE SCHEMA tpch")
        for t in TABLES:
            con.execute(f"CREATE VIEW tpch.{t} AS SELECT * FROM read_parquet('{uri[7:]}/tpch/{t}/*.parquet')")
        return con, lambda sql: list(con.execute(sql).fetch_record_batch())
    import flightconn
    import adbc_driver_flightsql as a
    import adbc_driver_flightsql.dbapi as d
    con = d.connect(uri, db_kwargs=flightconn.db_kwargs())

    def run(sql):
        with con.cursor() as cur:
            cur.execute(sql)
            return list(cur.fetch_record_batch())
    return con, run


def measure(run, sql, name, repetition):
    """Keep the original timing boundary and capture every answer's shape and hash."""
    begin_ns = time.time_ns()
    start = time.perf_counter_ns()
    batches = run(sql)
    elapsed_ns = time.perf_counter_ns() - start
    rows = [row for batch in batches for row in rows_of(batch)]
    checksum = hashlib.sha256("\n".join(sorted(rows)).encode()).hexdigest()
    return rows, {
        "query": name, "repetition": repetition, "status": "ok",
        "started_unix_ns": begin_ns, "elapsed_ns": elapsed_ns,
        "rows": len(rows), "sha256": checksum, "batches": len(batches),
        "arrow_buffer_bytes": sum(batch.nbytes for batch in batches),
    }


def main():
    uri, qdir, reps, out = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
    os.makedirs(out, exist_ok=True)
    con, run = connect(uri)
    summary = ["query\tstatus\trows\tchecksum\tcold_s\tmin_s\tmedian_s"]
    samples = os.path.join(out, "repetitions.jsonl")
    for q in sorted(glob.glob(os.path.join(qdir, "*.sql"))):
        name = os.path.basename(q)[:-4]
        sql = open(q).read().strip().rstrip(";")
        times, rows, first_checksum = [], None, None
        try:
            for repetition in range(1, reps + 1):
                begin_ns = time.time_ns()
                try:
                    result_rows, observation = measure(run, sql, name, repetition)
                except Exception as error:
                    with open(samples, "a") as log:
                        log.write(json.dumps({"query": name, "repetition": repetition,
                                              "status": "FAIL", "started_unix_ns": begin_ns,
                                              "elapsed_ns": time.time_ns() - begin_ns,
                                              "error_type": type(error).__name__}) + "\n")
                    raise
                with open(samples, "a") as log:
                    log.write(json.dumps(observation) + "\n")
                times.append(observation["elapsed_ns"] / 1e9)
                if rows is None:
                    rows = result_rows
                    first_checksum = observation["sha256"]
        except Exception as e:
            open(os.path.join(out, name + ".error"), "w").write(f"{type(e).__name__}: {e}\n")
            print(f"{name:6s} FAIL   {str(e).splitlines()[0][:200] if str(e) else type(e).__name__}", flush=True)
            summary.append(f"{name}\tFAIL\t\t\t\t\t")
            continue
        open(os.path.join(out, name + ".tsv"), "w").write("\n".join(rows) + "\n")
        chk = first_checksum[:12]
        warm = sorted(times[1:] or times)
        line = f"{name}\tok\t{len(rows)}\t{chk}\t{times[0]:.3f}\t{warm[0]:.3f}\t{warm[len(warm) // 2]:.3f}"
        print(line, flush=True)
        summary.append(line)
    con.close()
    open(os.path.join(out, "summary.tsv"), "w").write("\n".join(summary) + "\n")


if __name__ == "__main__":
    main()
