"""load.py <uri> <conc> <warmup_s> <duration_s> <out.csv>: closed-loop small-query load through Python ADBC Flight SQL.
<conc> clients (up to 4 processes, one connection per thread) run the lat.py query mix.
The main CSV contains measured rounds. A sibling CSV retains warmup and completion times."""
import multiprocessing as mp
import os
import sys
import threading
import time

import flightconn
import adbc_driver_flightsql as a
import adbc_driver_flightsql.dbapi as d

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lat import one_round  # noqa: E402


HEADER = "client,conc,class,thread,round,lat_ms,rows,val,ok"


class TimedSamples:
    def __init__(self, rows):
        self.rows = rows
        self.phase = "warmup"

    def append(self, row):
        self.rows.append((self.phase, time.time_ns(), row))


def client(uri, conc, tid, t0, warm, dur, rows):
    out = TimedSamples(rows)
    try:
        conn = d.connect(uri, db_kwargs=flightconn.db_kwargs())
        cur, pcur = conn.cursor(), conn.cursor()
    except Exception as e:
        print(f"connect t{tid}: {type(e).__name__}: {str(e)[:200]}", file=sys.stderr)
        out.phase = "measured"
        out.append(f"adbc,{conc},connect,{tid},0,0,0,0,0")
        return
    time.sleep(max(0, t0 - time.time()))
    r = 0
    while time.time() < t0 + warm + dur:
        out.phase = "measured" if time.time() >= t0 + warm else "warmup"
        one_round(conn, cur, pcur, tid, r, conc, out)
        r += 1
    cur.close(); pcur.close(); conn.close()


def proc(args):
    uri, conc, tids, t0, warm, dur = args
    out = []
    ts = [threading.Thread(target=client, args=(uri, conc, t, t0, warm, dur, out)) for t in tids]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    return out


if __name__ == "__main__":
    uri, conc, warm, dur, path = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4]), sys.argv[5]
    n = min(conc, 4)
    t0 = time.time() + 3  # common start after the processes are up
    with mp.Pool(n) as pool:
        rows = [row for part in pool.map(proc, [(uri, conc, list(range(i, conc, n)), t0, warm, dur)
                for i in range(n)]) for row in part]
    lines = [row for phase, _, row in rows if phase == "measured"]
    with open(path, "w") as f:
        f.write(HEADER + "\n" + "\n".join(lines) + "\n")
    with open(path + ".all.csv", "w") as f:
        f.write("phase,finished_unix_ns," + HEADER + "\n")
        for phase, finished, row in rows:
            f.write(f"{phase},{finished},{row}\n")
    err = sum(1 for l in lines if l.endswith(",0"))
    deadline_ns = int((t0 + warm + dur) * 1e9)
    measure_start_ns = int((t0 + warm) * 1e9)
    ok_in_window = sum(phase == "measured" and measure_start_ns <= finished <= deadline_ns and row.endswith(",1")
                       for phase, finished, row in rows)
    print(f"adbc conc={conc} warmup={warm:g}s duration={dur:g}s queries={len(lines)} "
          f"qps={len(lines) / dur:.1f} errors={err} success_in_window={ok_in_window} "
          f"success_qps={ok_in_window / dur:.1f} measure_start_unix_ns={measure_start_ns}")
