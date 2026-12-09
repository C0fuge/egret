#!/usr/bin/env bash
# ab.sh: A/B screening on ONE runner: side A = default server config, side B = a variant (flags and/or data layout),
# run alternately ROUNDS times (A B, B A, A B, ...) so runner noise hits both sides alike.
#
# Env: VARIANT (name), FLAGS_B (extra server -D/-X flags of side B), LAYOUT_B (data layout of side B, default = default),
#      FLAGS_A (extra flags of side A, normally empty), STORAGE (local | s3), ROUNDS (3), WORKLOADS ("small sf1 sf10 scan";
#      also adbc10 adbc1 = TPC-H over ADBC), ASSETS (dir with the server jar/libs/plugins tars), DATA (dir with
#      <layout>/sf1, <layout>/sf10), OUT (results).
#      Server comparison (compare workflow): SERVER_A / SERVER_B = kestrel release id or "upstream" (ASSETS/srv/<server>,
#      setup-compare.sh), QUERIES (TPC-H query dir, default queries/tpch), SMALL_CLASSES (small-query classes, all if empty).
# Per side and round: OUT/<A|B>/r<N>/ with result.txt, small-*.csv, jdbc10/ jdbc1/ (FlightTpch), adbc10/ adbc1/
# (tpch_adbc.py), mem.txt, steps.tsv, docker-stats.tsv, container.txt.
# Containers (identical for every server): the server runs in eclipse-temurin:21-jre with --cpus=2 --cpuset-cpus=0,1
# --memory=6g --memory-swap=6g (JVM -Xmx3g -XX:MaxDirectMemorySize=2g, MALLOC_ARENA_MAX=4); every client (JDBC/ADBC
# runners, scans, jcmd sampling) runs in the "client" container pinned to cpus 2,3 (6 GB limit, so a client blow-up cannot
# take the runner down), as does the S3 server.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
: "${VARIANT:?}" "${ASSETS:?}" "${DATA:?}" "${OUT:?}"
FLAGS_A=${FLAGS_A:-}; FLAGS_B=${FLAGS_B:-}; LAYOUT_B=${LAYOUT_B:-default}; STORAGE=${STORAGE:-local}
ROUNDS=${ROUNDS:-3}; WORKLOADS=${WORKLOADS:-small sf1 sf10 scan}; NET=egret
JDBC=$ASSETS/flight-sql-jdbc-driver-18.0.0.jar; SRV=$ASSETS/server; SERVER_A=${SERVER_A:-}; SERVER_B=${SERVER_B:-}
# optional third side C (three-way runs, e.g. the final build): SERVER_C / FLAGS_C, default layout; rounds A B C, C B A, ...
SERVER_C=${SERVER_C:-}; FLAGS_C=${FLAGS_C:-}
QUERIES=${QUERIES:-$HERE/queries/tpch}; UPDUCK=${UPDUCK:-$ASSETS/duckdb-upstream}
# Scan.java needs the Arrow Flight client classes: any kestrel server jar
for x in $SERVER_A $SERVER_B $SERVER_C; do case $x in upstream|up-*) continue;; esac; [ -f "$ASSETS/srv/$x/server.jar" ] && SRV=$ASSETS/srv/$x; done
SRV_IMAGE=${EGRET_SERVER_IMAGE:-eclipse-temurin:21-jre}; CPU_CL=2,3
LIMITS=(--cpus=2 --cpuset-cpus=0,1 --memory=6g --memory-swap=6g)
PY=/venv/bin/python; LOAD_CLASSES=${LOAD_CLASSES:-point_orders,point_lineitem,count_filter}; pids=()
S3_KEY="ci$(openssl rand -hex 8)"; S3_SECRET="$(openssl rand -hex 24)"
# gizmo (GizmoSQL, setup-compare.sh): login of the job (GizmoSQL always requires one); its init SQL (with the S3 key) is
# written outside OUT (OUT is uploaded) and a copy without the secret is kept in OUT/<side>/r<N>/gizmo-init.sql
GZ_USER=gizmosql_user; GZ_PASS="p$(openssl rand -hex 16)"; GZDIR=$(mktemp -d); GZHOME=${GZHOME:-$ASSETS/duckdb-gizmo}
mkdir -p "$OUT"
TLS_DIR="$OUT/tls"
OBS_MOUNT=() OBS_JVM=() CLIENT_TLS_MOUNT=()
HDFS_ENV=() HDFS_JVM=() UP_HDFS_ENV=() UP_HDFS_JVM=()
APP_CLASSPATH=/app/server.jar:/app/libs/*
if [[ $STORAGE == hdfs ]]; then
  : "${EGRET_HDFS_CONF:?}" "${EGRET_HDFS_URI:?}"
  HDFS_ENV=(-v "$EGRET_HDFS_CONF":/conf:ro -e LIBHDFS3_CONF=/conf/hdfs-site.xml -e HADOOP_CONF_DIR=/conf
    -e DUCKDB_ALLOW_UNSIGNED_EXTENSIONS=true)
  APP_CLASSPATH="/conf:$APP_CLASSPATH"
  extension=/duckhome/.duckdb/extensions/v1.5.6/linux_amd64/hadoopfs.duckdb_extension
  UP_HDFS_ENV=(-e DUCKDB_HDFS_EXTENSION="$extension")
  UP_HDFS_JVM=(-DduckDbHdfsExtension="$extension" -Darrowflight.duckdb.hdfs.extension="$extension")
fi
# shellcheck source=ci/compare-observe.sh
source "$HERE/ci/compare-observe.sh"
if [[ ${EGRET_FULL_COMPARE:-0} == 1 ]]; then
  observe_init || exit 1
  CLIENT_TLS_MOUNT=(-v "$TLS_DIR":"$TLS_DIR":ro)
fi
log() { echo "== $(date -u +%T) $*" | tee -a "$OUT/job.log"; }

# client container: JDK 21 + the same ADBC / pyarrow / duckdb versions as the host venv, host paths mounted 1:1
# (python:3.12-slim + the Temurin 21 JDK of the eclipse-temurin image; build log kept in OUT/client-build.log)
docker build --progress=plain -t egret-client - > "$OUT/client-build.log" 2>&1 <<'DOCKERFILE' || { tail -40 "$OUT/client-build.log"; exit 1; }
FROM python:3.12-slim
COPY --from=eclipse-temurin:21-jdk /opt/java/openjdk /opt/java/openjdk
ENV JAVA_HOME=/opt/java/openjdk PATH=/opt/java/openjdk/bin:$PATH
RUN python -m venv /venv && /venv/bin/pip install -q --no-cache-dir adbc-driver-flightsql==1.12.0 pyarrow==26.0.0 duckdb==1.4.1 \
 && java -version && /venv/bin/python -c "import adbc_driver_flightsql, pyarrow, duckdb"
DOCKERFILE
owned_remove client > /dev/null 2>&1
owned_run -d --name client --network host --cpuset-cpus=$CPU_CL --memory=6g --memory-swap=6g --user "$(id -u):$(id -g)" -e HOME=/tmp -e LANG=C.UTF-8 \
  -v "$HERE":"$HERE":ro -v "$ASSETS":"$ASSETS":ro -v "$DATA":"$DATA":ro -v "$OUT":"$OUT" "${CLIENT_TLS_MOUNT[@]}" egret-client sleep infinity > /dev/null || exit 1
cl() { docker exec -e EGRET_FULL_COMPARE="${EGRET_FULL_COMPARE:-0}" -e SMALL_CLASSES="${SMALL_CLASSES:-}" -e FLIGHT_COMPRESSION="${CL_COMP:-}" -e FLIGHT_TOKEN="${CL_TOKEN:-}" -e FLIGHT_CA="${CL_CA:-}" \
  -e FLIGHT_USER="${CL_USER:-}" -e FLIGHT_PASSWORD="${CL_PASS:-}" client "$@"; }
# secured connection (Report 2, ours only): the word TLS in a side's flags starts the server with a self-signed TLS
# certificate and a bearer token (FLIGHT_TLS_CERT / FLIGHT_TLS_KEY / FLIGHT_BEARER_TOKEN, no FLIGHT_ALLOW_INSECURE);
# every client of that side then connects with grpc+tls:// and the token (JDBC: useEncryption=true, token, tlsRootCerts)
mkdir -p "$TLS_DIR" "$OUT/tls"; TOKEN="t$(openssl rand -hex 16)"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" \
  -keyout "$TLS_DIR/key.pem" -out "$TLS_DIR/cert.pem" > "$OUT/tls/openssl.log" 2>&1
chmod 644 "$TLS_DIR/key.pem"
ADBC_URI=grpc://localhost:32010; JDBC_URI="jdbc:arrow-flight-sql://localhost:32010/?useEncryption=false"; SECURE=
docker version --format 'docker {{.Server.Version}}' > "$OUT/containers.txt"
{ echo "server image: $SRV_IMAGE limits: ${LIMITS[*]}"; echo "client cpuset: $CPU_CL"; docker image inspect -f '{{.Id}}' $SRV_IMAGE 2>/dev/null; } >> "$OUT/containers.txt"

if [ "$STORAGE" = s3 ]; then
  # rclone serves DATA over the S3 API: directory DATA/<layout> = bucket <layout>
  owned_remove s3 >/dev/null 2>&1
  owned_run -d --name s3 --network host --cpuset-cpus=$CPU_CL -v "$DATA":/data:ro rclone/rclone:1.68.2 \
    serve s3 /data --addr 127.0.0.1:9000 --auth-key "$S3_KEY,$S3_SECRET" >/dev/null
  sleep 3
fi

data_dir() {  # data_dir <layout> <sf1|sf10>; upstream lists S3 through the Hadoop s3a filesystem (its S3Settings)
  if [ "$STORAGE" = hdfs ]; then echo "${EGRET_HDFS_URI%/}/$2"
  elif [ "${SERVER:-}" = gizmo ]; then [ "$STORAGE" = s3 ] && echo "s3://$1/$2" || echo "/data/$1/$2"
  elif [ "$STORAGE" != s3 ]; then echo "file:///data/$1/$2"
  elif [ "${SERVER#up-}" != "${SERVER:-}" ]; then echo "s3a://$1/$2"; else echo "s3://$1/$2"; fi
}

start_server() {  # start_server <dataDir> <flags...>; server of the current side: $SERVER (empty = legacy $ASSETS/server)
  local dd=$1; shift
  docker inspect -f 'container exit={{.State.ExitCode}} oom={{.State.OOMKilled}} finished={{.State.FinishedAt}}' flight >> "$O/container.txt" 2>/dev/null
  owned_remove flight >/dev/null 2>&1
  local t0=$(( $(date +%s%N) / 1000000 ))
  local -a OBS_MOUNT=() OBS_JVM=()
  [[ ${EGRET_FULL_COMPARE:-0} == 1 ]] && observe_instance flight
  local env=(-e LANG=C.UTF-8 -e MALLOC_ARENA_MAX=4 -e FLIGHT_ALLOW_INSECURE=true -e FLIGHT_S3_ACCESS_KEY="$S3_KEY" -e FLIGHT_S3_SECRET_KEY="$S3_SECRET")
  [ -n "$SECURE" ] && env=(-e LANG=C.UTF-8 -e MALLOC_ARENA_MAX=4 -e FLIGHT_S3_ACCESS_KEY="$S3_KEY" -e FLIGHT_S3_SECRET_KEY="$S3_SECRET"
    -e FLIGHT_TLS_CERT=/tls/cert.pem -e FLIGHT_TLS_KEY=/tls/key.pem -e FLIGHT_BEARER_TOKEN="$TOKEN" -v "$TLS_DIR":/tls:ro)
  local common=(-Darrow.enable_unsafe_memory_access=true -DmetricsEnabled=false -Dhazelcast.phone.home.enabled=false
    -DnumServers=1 -Xmx3g -XX:MaxDirectMemorySize=2g -DdataDir="$dd")
  local args=(-cp "$APP_CLASSPATH" pro.surpin.data.arrowflight.server.HadoopArrowFlightServer
    --port 32010 --localhost localhost --hosts 127.0.0.1)
  [[ ${EGRET_FULL_COMPARE:-0} == 1 ]] && args+=(--data-dir "$dd")
  if [ "${SERVER:-}" = gizmo ]; then
    # GizmoSQL (DuckDB backend, in-memory database, setup-compare.sh): schema tpch = views over the job's Parquet files,
    # created by its init SQL at start; S3 via DuckDB httpfs + a secret for the local S3 endpoint. Own DuckDB home (it
    # INSTALLs icu/spatial/... at start; the official httpfs 1.5.6 is pre-placed). Flags of the side = extra gizmosql_server args.
    local t
    { case $dd in s3://*) echo "LOAD httpfs;"
        echo "CREATE OR REPLACE SECRET egret_s3 (TYPE s3, KEY_ID '$S3_KEY', SECRET '$S3_SECRET', ENDPOINT '127.0.0.1:9000', URL_STYLE 'path', USE_SSL false, REGION 'us-east-1');";; esac
      echo "CREATE SCHEMA IF NOT EXISTS tpch;"
      for t in customer lineitem nation orders part partsupp region supplier; do
        echo "CREATE OR REPLACE VIEW tpch.$t AS SELECT * FROM read_parquet('$dd/tpch/$t/*.parquet');"; done
    } > "$GZDIR/init.sql"
    grep -v SECRET "$GZDIR/init.sql" > "$O/gizmo-init.sql"
    owned_run -d --name flight --network host "${LIMITS[@]}" -e LANG=C.UTF-8 -e HOME=/duckhome \
      -e GIZMOSQL_USERNAME="$GZ_USER" -e GIZMOSQL_PASSWORD="$GZ_PASS" \
      -v "$ASSETS/srv/gizmo":/app:ro -v "$GZHOME":/duckhome/.duckdb -v "$GZDIR":/init:ro -v "$DATA":/data:ro -w /tmp "${OBS_MOUNT[@]}" $SRV_IMAGE \
      /app/gizmosql_server --backend duckdb --port 32010 --init-sql-commands-file /init/init.sql "$@" >/dev/null
  elif [ "${SERVER:-}" = upstream ] || [ "${SERVER#up-}" != "${SERVER:-}" ]; then
    # upstream: JVM options of its docker/bin/entrypoint.sh; DuckDB home with the official httpfs 1.5.6; S3 via FLIGHT_S3_*
    owned_run -d --name flight --network host "${LIMITS[@]}" "${env[@]}" "${HDFS_ENV[@]}" "${UP_HDFS_ENV[@]}" -e HOME=/duckhome \
      -e FLIGHT_S3_ENDPOINT=http://127.0.0.1:9000 -e FLIGHT_S3_PATH_STYLE=true -e FLIGHT_S3_REGION=us-east-1 \
      -v "$ASSETS/srv/$SERVER":/app:ro -v "$UPDUCK":/duckhome/.duckdb -v "$DATA":/data:ro -w /tmp "${OBS_MOUNT[@]}" $SRV_IMAGE \
      java "${OBS_JVM[@]}" --add-modules java.se,jdk.httpserver --add-exports java.base/jdk.internal.ref=ALL-UNNAMED \
        --add-opens java.base/java.lang=ALL-UNNAMED --add-opens java.base/sun.nio.ch=ALL-UNNAMED --add-opens=java.base/java.nio=ALL-UNNAMED \
        --add-opens java.management/sun.management=ALL-UNNAMED --add-opens jdk.management/com.sun.management.internal=ALL-UNNAMED \
        -Dio.netty.tryReflectionSetAccessible=true "${common[@]}" "${UP_HDFS_JVM[@]}" "$@" "${args[@]}" >/dev/null
  elif [ -n "${SERVER:-}" ]; then
    # kestrel pre-release with the DuckDB 1.5.6 extension set
    owned_run -d --name flight --network host "${LIMITS[@]}" "${env[@]}" "${HDFS_ENV[@]}" \
      -v "$ASSETS/srv/$SERVER":/app:ro -v "$ASSETS/duckdb156":/ext/duckdb-home:ro -v "$DATA":/data:ro -w /tmp "${OBS_MOUNT[@]}" $SRV_IMAGE \
      java "${OBS_JVM[@]}" --add-opens=java.base/java.lang=ALL-UNNAMED --add-opens=java.base/sun.nio.ch=ALL-UNNAMED --add-opens=java.base/java.nio=ALL-UNNAMED \
        -Darrowflight.plugins.dir=/app/plugins -Darrowflight.duckdb.extensionDir=/ext/duckdb-home/extensions -DduckDbAllowUnsignedExtensions=true \
        -Ds3Endpoint=http://127.0.0.1:9000 -Ds3UrlStyle=path -Ds3Region=us-east-1 "${common[@]}" "$@" "${args[@]}" >/dev/null
  else
    owned_run -d --name flight --network host "${LIMITS[@]}" \
      -e LANG=C.UTF-8 -e MALLOC_ARENA_MAX=4 -e FLIGHT_ALLOW_INSECURE=true -e FLIGHT_S3_ACCESS_KEY="$S3_KEY" -e FLIGHT_S3_SECRET_KEY="$S3_SECRET" \
      -v "$SRV":/app:ro -v "$ASSETS/duckdb":/ext/duckdb-home:ro -v "$DATA":/data:ro -w /tmp "${OBS_MOUNT[@]}" $SRV_IMAGE \
      java "${OBS_JVM[@]}" --add-opens=java.base/java.lang=ALL-UNNAMED --add-opens=java.base/sun.nio.ch=ALL-UNNAMED --add-opens=java.base/java.nio=ALL-UNNAMED \
        -Darrow.enable_unsafe_memory_access=true -DmetricsEnabled=false -Dhazelcast.phone.home.enabled=false \
        -Darrowflight.plugins.dir=/app/plugins -Darrowflight.duckdb.extensionDir=/ext/duckdb-home/extensions \
        -DduckDbHttpfsExtension=/ext/duckdb-home/extensions/v1.4.5/linux_amd64/httpfs.duckdb_extension \
        -Ds3Endpoint=http://127.0.0.1:9000 -Ds3UrlStyle=path -Ds3Region=us-east-1 \
        -DnumServers=1 -Xmx3g -XX:MaxDirectMemorySize=2g -DdataDir="$dd" "$@" \
        -cp "/app/server.jar:/app/libs/*" pro.surpin.data.arrowflight.server.HadoopArrowFlightServer \
        --port 32010 --localhost localhost --hosts 127.0.0.1 >/dev/null
  fi
  local port=
  for _ in $(seq 1 600); do
    if [ -z "$port" ] && (echo > /dev/tcp/127.0.0.1/32010) 2>/dev/null; then
      port=1; echo "port_ms=$(( $(date +%s%N) / 1000000 - t0 ))" >> "$O/start-times.txt"
    fi
    if docker logs flight 2>&1 | grep -qE 'Server Arrow Flight SQL started|GizmoSQL server - started'; then
      docker inspect -f '{{json .Config.Cmd}}' flight > "$O/jvm-cmd.json" 2>/dev/null
      echo "started_s=$(( $(date +%s%N) / 1000000 - t0 ))ms" >> "$O/start-times.txt"; return 0
    fi
    [ "$(docker inspect -f '{{.State.Running}}' flight)" = true ] || break; sleep 0.2
  done
  if [[ ${EGRET_FULL_COMPARE:-0} == 1 ]]; then
    owned_remove flight
  else
    docker logs flight 2>&1 | tail -30
  fi
  return 1
}
mem() {  # RSS / peak RSS / threads / CPU ticks of the server process; JVM heap, GC and direct memory via jcmd
  echo "$1 $(docker exec flight sh -c 'echo rss=$(awk "/VmRSS/{print int(\$2/1024)}" /proc/1/status) hwm=$(awk "/VmHWM/{print int(\$2/1024)}" /proc/1/status) threads=$(awk "/Threads/{print \$2}" /proc/1/status) utime=$(cut -d" " -f14 /proc/1/stat) stime=$(cut -d" " -f15 /proc/1/stat)' 2>/dev/null || echo rss=NA hwm=NA)" >> "$O/mem.txt"
  { echo "== $1"; docker run --rm --pid container:flight --cap-add SYS_PTRACE --cpuset-cpus=$CPU_CL eclipse-temurin:21-jdk sh -c \
      'jcmd 1 GC.heap_info; jcmd 1 PerfCounter.print | grep -E "sun.gc.collector.[0-9].(name|invocations|time)|java.threads.live=|sun.os.hrt.frequency"; jstat -gcutil 1' 2>&1 | head -40; } >> "$O/jvm.txt"
  docker inspect -f "$1 oom={{.State.OOMKilled}} running={{.State.Running}}" flight >> "$O/container.txt" 2>/dev/null
}
firstq() {  # first query after start (ADBC connect + SELECT version()), DuckDB version
  cl env PYTHONPATH="$HERE/clients" timeout 120 $PY -W ignore -c 'import sys, time, flightconn, adbc_driver_flightsql as a, adbc_driver_flightsql.dbapi as d
t0 = time.perf_counter(); c = d.connect(sys.argv[1], db_kwargs=flightconn.db_kwargs()); cur = c.cursor()
try:
    cur.execute("SELECT version()"); v = cur.fetchall()[0][0]
except Exception as e:
    v = "error: " + str(e)[:100]
ms = (time.perf_counter() - t0) * 1000
try:
    cur.execute("SELECT current_setting(" + chr(39) + "threads" + chr(39) + ")::VARCHAR || chr(47) || current_setting(" + chr(39) + "memory_limit" + chr(39) + ")"); st = cur.fetchall()[0][0].replace(" ", "")
except Exception as e:
    st = "n/a"
print(f"first_query_ms={ms:.0f} duckdb={v} duckdb_threads/memory_limit={st}")' "$ADBC_URI" >> "$O/start-times.txt" 2>&1
}
cpuloop() {  # cpuloop <file> <stopfile>: server process CPU ticks (utime stime, 100/s) every ~0.25 s
  while [ ! -e "$2" ]; do echo "$(date +%s.%N) $(docker exec flight cut -d' ' -f14,15 /proc/1/stat 2>/dev/null)" >> "$1"; sleep 0.25; done
}
cluster_node() {  # cluster_node <i> <dataDir> <flags...>: kestrel node i of a 3-node cluster on this runner (Flight 3200<9+i>,
  # Hazelcast 570<i>); container "flight" for node 1, flight2 / flight3; each node 2 CPUs on cpus 0,1 and 4 GB (3 x 6 GB would not fit)
  local i=$1 dd=$2 n=flight; shift 2; [ "$i" = 1 ] || n=flight$i
  owned_remove "$n" > /dev/null 2>&1
  local -a OBS_MOUNT=() OBS_JVM=()
  local -a data_arg=()
  if [[ ${EGRET_FULL_COMPARE:-0} == 1 ]]; then
    observe_instance "$n"
    data_arg=(--data-dir "$dd")
  fi
  owned_run -d --name $n --network host --cpus=2 --cpuset-cpus=0,1 --memory=4g --memory-swap=4g \
    -e LANG=C.UTF-8 -e MALLOC_ARENA_MAX=4 -e FLIGHT_ALLOW_INSECURE=true -e FLIGHT_S3_ACCESS_KEY="$S3_KEY" -e FLIGHT_S3_SECRET_KEY="$S3_SECRET" \
    -v "$ASSETS/srv/$SERVER":/app:ro -v "$ASSETS/duckdb156":/ext/duckdb-home:ro -v "$DATA":/data:ro -w /tmp "${OBS_MOUNT[@]}" $SRV_IMAGE \
    java "${OBS_JVM[@]}" --add-opens=java.base/java.lang=ALL-UNNAMED --add-opens=java.base/sun.nio.ch=ALL-UNNAMED --add-opens=java.base/java.nio=ALL-UNNAMED \
      -Darrowflight.plugins.dir=/app/plugins -Darrowflight.duckdb.extensionDir=/ext/duckdb-home/extensions -DduckDbAllowUnsignedExtensions=true \
      -Ds3Endpoint=http://127.0.0.1:9000 -Ds3UrlStyle=path -Ds3Region=us-east-1 \
      -Darrow.enable_unsafe_memory_access=true -DmetricsEnabled=false -Dhazelcast.phone.home.enabled=false \
      -DnumServers=3 -Xmx2g -XX:MaxDirectMemorySize=1g -DdataDir="$dd" "$@" \
      -cp "/app/server.jar:/app/libs/*" pro.surpin.data.arrowflight.server.HadoopArrowFlightServer \
      --port $((32009 + i)) --localhost localhost --hazelcast-port $((5700 + i)) --hosts 127.0.0.1:5701,127.0.0.1:5702,127.0.0.1:5703 "${data_arg[@]}" > /dev/null
}
cluster_wait() {  # cluster_wait <container...>: seconds until every listed node logged its start (max 300 s), else "timeout"
  local t0=$(date +%s%N) n ok
  for _ in $(seq 1 1500); do
    ok=1; for n in "$@"; do docker logs $n 2>&1 | grep -q 'Server Arrow Flight SQL started' || { ok=; break; }; done
    [ -n "$ok" ] && { awk -v a=$t0 -v b=$(date +%s%N) 'BEGIN{printf "%.1f", (b - a) / 1e9}'; return 0; }
    sleep 0.2
  done
  echo timeout; return 1
}
cluster_check() {  # cluster_check <name> <query dir>: ADBC TPC-H SF10 through node 1, 1 run, answers vs the reference
  local d=$O/cluster-$1; mkdir -p "$d"; local t0=$(date +%s%N)
  cl timeout 900 $PY -W ignore "$HERE/clients/tpch_adbc.py" grpc://localhost:32010 "$2" 1 "$d" > "$d/runner.txt" 2>&1
  local s; s=$(awk -v a=$t0 -v b=$(date +%s%N) 'BEGIN{printf "%.1f", (b - a) / 1e9}')
  local ref=$OUT/ref/adbc10/summary.tsv
  echo "cluster $1: wall_s=$s queries=$(awk 'NR>1' "$d/summary.tsv" 2>/dev/null | wc -l) ok=$(awk -F'\t' 'NR>1 && $2=="ok"' "$d/summary.tsv" 2>/dev/null | wc -l) correct=$(awk -F'\t' 'NR==FNR{r[$1]=$3"/"$4; next} FNR>1 && $2=="ok" && r[$1]==$3"/"$4' "$ref" "$d/summary.tsv" 2>/dev/null | wc -l) failed=[$(awk '$2=="FAIL"{printf "%s ", $1}' "$d/runner.txt")]" >> "$O/result.txt"
  for e in "$d"/q*.error; do [ -e "$e" ] && echo "  cluster $1 error $(basename "$e" .error): $(head -c 300 "$e" | tr '\n' ' ')"; done | sort -t: -k2 -u | head -5 >> "$O/result.txt"
  return 0
}
trino_run() {  # Report 3: TPC-H SF1 through Trino 455 + our connector (ASSETS/trino from the trino-plugin job), Trino in the client
  # cores (cpus 2,3, 6 GB, -Xmx3G); 2 runs per query (cold, warm); answers of the first run vs the connector's DuckDB reference (compare.py)
  local T=$ASSETS/trino d=$O/trino; mkdir -p "$d/plugin" "$d/etc/catalog" "$d/r1" "$d/r2"
  [ -f "$T/plugin.zip" ] || { echo "trino: n/a (plugin artifact missing)" >> "$O/result.txt"; return 0; }
  unzip -qj "$T/plugin.zip" -d "$d/plugin"
  printf '%s\n' connector.name=arrow_flight arrow-flight.host=localhost arrow-flight.port=32010 arrow-flight.bearer-token=unused > "$d/etc/catalog/flight.properties"
  printf '%s\n' -server -Xmx3G -XX:+UseG1GC -XX:+ExitOnOutOfMemoryError -Djdk.attach.allowAttachSelf=true \
    --add-opens=java.base/java.nio=ALL-UNNAMED -Darrow.enable_unsafe_memory_access=true > "$d/etc/jvm.config"
  owned_remove trino > /dev/null 2>&1
  owned_run -d --name trino --network host --cpuset-cpus=$CPU_CL --memory=6g --memory-swap=6g \
    -v "$d/plugin":/usr/lib/trino/plugin/arrow-flight:ro -v "$d/etc/catalog/flight.properties":/etc/trino/catalog/flight.properties:ro \
    -v "$d/etc/jvm.config":/etc/trino/jvm.config:ro -v "$T/queries":/queries:ro trinodb/trino:455 > /dev/null
  for _ in $(seq 1 120); do docker exec trino trino --execute 'SELECT 1' > /dev/null 2>&1 && break; sleep 2; done
  docker exec trino trino --execute 'SHOW SCHEMAS FROM flight' > "$d/schemas.txt" 2>&1
  local q r t0 n=0 fail=
  for q in $(cd "$T/queries" && ls *.sql | sed 's/\.sql$//'); do
    for r in 1 2; do
      t0=$(date +%s%N)
      if docker exec trino trino --catalog flight --schema tpch --output-format TSV -f "/queries/$q.sql" > "$d/r$r/$q.tsv" 2> "$d/r$r/$q.err"; then
        rm -f "$d/r$r/$q.err"; st=ok; else rm -f "$d/r$r/$q.tsv"; st=FAIL; [ $r = 1 ] && fail="$fail $q"; fi
      echo -e "$q\t$r\t$st\t$(awk -v a=$t0 -v b=$(date +%s%N) 'BEGIN{printf "%.3f", (b - a) / 1e9}')" >> "$d/times.tsv"
    done
  done
  cl $PY -I "$T/compare.py" "$T/sf1" "$d/r1" "$T/queries" "$d/compare.tsv" > "$d/compare.txt" 2>&1
  echo "trino sf1: $(tail -1 "$d/compare.txt") cold_sum=$(awk -F'\t' '$2==1{s+=$4} END{printf "%.2f", s}' "$d/times.tsv") warm_sum=$(awk -F'\t' '$2==2{s+=$4} END{printf "%.2f", s}' "$d/times.tsv") failed=[${fail# }] heron=$(cut -c1-12 "$T/REF.txt")" >> "$O/result.txt"
  awk -F'\t' 'NR>1 && $2!="OK"{print "  trino diff " $1 ": " $2 " " substr($3, 1, 200)}' "$d/compare.tsv" | head -8 >> "$O/result.txt"
  for e in "$d"/r1/*.err; do [ -e "$e" ] && echo "$(basename "$e" .err): $(grep -m1 -E 'Query .* failed|Error|Exception' "$e" | cut -c1-300)"; done \
    | sort -t: -k2 -u | head -6 | sed 's/^/  trino error /' >> "$O/result.txt"
  docker logs trino > "$d/trino.log" 2>&1; owned_remove trino > /dev/null 2>&1
}
step() {
  local stamp
  stamp=$(date +%s%N)
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$((stamp / 1000000000))" "$(cut -d' ' -f1 /proc/loadavg)" "$stamp" >> "$O/steps.tsv"
}
tpch() {  # tpch <name> <sf> <reps>
  local d=$O/$1; mkdir -p "$d"
  cl timeout 1500 java -Duser.timezone=UTC --add-opens java.base/java.nio=ALL-UNNAMED -cp "$JDBC" "$HERE/clients/FlightTpch.java" \
    "$JDBC_URI" "$QUERIES" "$3" "$d" > "$d/runner.txt" 2>&1
  tpch_result "$1"
}
tpch_adbc() {  # tpch_adbc <name> <reps>
  local d=$O/$1; mkdir -p "$d"
  cl timeout 1500 $PY -W ignore "$HERE/clients/tpch_adbc.py" "$ADBC_URI" "$QUERIES" "$2" "$d" > "$d/runner.txt" 2>&1
  tpch_result "$1"
}
tpch_result() {
  local d=$O/$1
  echo "$1: ok=$(awk -F'\t' 'NR>1 && $2=="ok"' "$d/summary.tsv" 2>/dev/null | wc -l) cold_sum=$(awk -F'\t' 'NR>1{s+=$5} END{printf "%.2f", s}' "$d/summary.tsv" 2>/dev/null) median_sum=$(awk -F'\t' 'NR>1{s+=$7} END{printf "%.2f", s}' "$d/summary.tsv" 2>/dev/null) md5=$(cut -f1-4 "$d/summary.tsv" 2>/dev/null | md5sum | cut -c1-12)" >> "$O/result.txt"
  # error text of the first failed queries (job log; artifacts are not readable from every environment)
  local failed; failed=$(awk '$2=="FAIL"{printf "%s ", $1}' "$d/runner.txt" 2>/dev/null)
  if [ -n "$failed" ]; then
    echo "  $1 failed: $failed" >> "$O/result.txt"
    for e in "$d"/q*.error; do [ -e "$e" ] && echo "$(basename "$e" .error): $(head -c 400 "$e" | tr '\n' ' ')"; done \
      | sort -t: -k2 -u | cut -c1-400 | sed "s/^/  $1 error /" >> "$O/result.txt"
  fi
  grep -q 'FAIL' "$d/runner.txt" 2>/dev/null && docker logs flight 2>&1 | grep -E 'Exception|Caused by' | grep -v '^\s*at ' | cut -c1-300 | sort | uniq -c | sort -rn | head -12 | sed "s/^/  $1 server: /" >> "$O/result.txt"
  return 0
}
alive() { [ "$(docker inspect -f '{{.State.Running}}' flight 2>/dev/null)" = true ] || { echo "SERVER DIED after $1: $(docker inspect -f 'exit={{.State.ExitCode}} oom={{.State.OOMKilled}}' flight)" >> "$O/result.txt"; docker logs flight > "$O/server-died-$1.log" 2>&1
  echo "  last server log: $(grep -iE 'exception|error|killed' "$O/server-died-$1.log" | tail -3 | cut -c1-300 | tr '\n' ' ')" >> "$O/result.txt"; return 1; }; }

side() {  # side <A|B|C> <round>
  local s=$1 r=$2 flags layout
  case $s in A) flags=$FLAGS_A; layout=default; SERVER=$SERVER_A;; C) flags=$FLAGS_C; layout=default; SERVER=$SERVER_C;;
    *) flags=$FLAGS_B; layout=$LAYOUT_B; SERVER=$SERVER_B;; esac
  SECURE=; ADBC_URI=grpc://localhost:32010; JDBC_URI="jdbc:arrow-flight-sql://localhost:32010/?useEncryption=false"; CL_TOKEN=; CL_CA=
  CL_USER=; CL_PASS=
  if [ "$SERVER" = gizmo ]; then  # GizmoSQL requires a login: JDBC user/password, ADBC username/password, Scan.java Basic
    CL_USER=$GZ_USER; CL_PASS=$GZ_PASS; JDBC_URI="$JDBC_URI&user=$GZ_USER&password=$GZ_PASS"; fi
  case " $flags " in *" TLS "*)
    flags=$(echo " $flags " | sed 's/ TLS / /'); SECURE=1; ADBC_URI=grpc+tls://localhost:32010; CL_TOKEN=$TOKEN; CL_CA=$TLS_DIR/cert.pem
    JDBC_URI="jdbc:arrow-flight-sql://localhost:32010/?useEncryption=true&token=$TOKEN&tlsRootCerts=$TLS_DIR/cert.pem";;
  esac
  # CZSTD / CLZ4: every ADBC client of that side asks for compressed result streams (call header arrow-compression)
  CL_COMP=
  case " $flags " in *" CZSTD "*) CL_COMP=zstd;; *" CLZ4 "*) CL_COMP=lz4;; esac
  flags=$(echo " $flags " | sed 's/ CZSTD / /; s/ CLZ4 / /; s/^ *//; s/ *$//')
  O=$OUT/$s/r$r; rm -rf "$O"; mkdir -p "$O"
  log "round $r side $s server=${SERVER:-default} layout=$layout flags=[$flags] client-compression=${CL_COMP:-none}"
  [ -n "$CL_COMP" ] && echo "client_compression: $CL_COMP (ADBC call header arrow-compression)" >> "$O/result.txt"
  if [[ ${EGRET_FULL_COMPARE:-0} == 1 ]]; then
    observe_begin "$s" "$r" "${POSITION:-0}" "$SERVER"
  fi
  step start begin
  if [[ ${EGRET_FULL_COMPARE:-0} == 1 && $WORKLOADS == cluster && $SERVER == up-* ]]; then
    echo 'cluster: n/a (this three-node harness supports the fork topology)' > "$O/result.txt"
    observe_end
    return 0
  fi
  # shellcheck disable=SC2086
  if ! start_server "$(data_dir $layout sf10)" $flags > "$O/start.txt" 2>&1; then
    echo "START FAILED: $(grep -m4 -iE 'exception|error|caused by' "$O/start.txt" | cut -c1-300 | tr '\n' ' ')" >> "$O/result.txt"
    if [[ ${EGRET_FULL_COMPARE:-0} == 1 ]]; then
      observe_end
      OBS_FAILURES=$((OBS_FAILURES + 1))
    fi
    return
  fi
  step start end
  # docker stats of the server container every ~5 s for the whole side (survives server restarts)
  rm -f "$O/.stats-stop"
  ( while [ ! -e "$O/.stats-stop" ]; do
      docker stats --no-stream --format "{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.PIDs}}" flight 2>/dev/null | sed "s|^|$(date +%s)\t|" >> "$O/docker-stats.tsv"
      sleep 3; done ) &
  local statspid=$!
  firstq
  if [[ ${EGRET_FULL_COMPARE:-0} == 1 ]]; then
    docker exec flight java -version > "$O/server-java-version.txt" 2>&1 || true
  fi
  mem idle
  if [ -n "$SECURE" ]; then  # evidence that the secured side really is: plain and wrong-token connections must fail
    for probe in "grpc://localhost:32010 $TOKEN" "$ADBC_URI wrong-token" "$ADBC_URI $TOKEN"; do set -- $probe
      echo "tls_probe uri=$1 token=$([ "$2" = "$TOKEN" ] && echo right || echo wrong): $(docker exec -e FLIGHT_TOKEN="$2" -e FLIGHT_CA="$CL_CA" client env PYTHONPATH="$HERE/clients" $PY -W ignore -c 'import sys, flightconn, adbc_driver_flightsql.dbapi as d
try:
    c = d.connect(sys.argv[1], db_kwargs=flightconn.db_kwargs()); cur = c.cursor(); cur.execute("SELECT 1"); print("ok", cur.fetchall()[0][0])
except Exception as e:
    print("failed", str(e).splitlines()[0][:120])' "$1" 2>&1 | tail -1)" >> "$O/result.txt"
    done
  fi
  # sf1 / adbc1 restart the server on SF1: always last
  local sf1started=
  for w in $(for x in $WORKLOADS; do case $x in sf1|adbc1|trino) ;; *) echo $x;; esac; done) $(for x in $WORKLOADS; do case $x in sf1|adbc1|trino) echo $x;; esac; done); do
    log "  $s r$r $w (host free MB: $(free -m | awk '/Mem:/{print $7}'))"
    case $w in
    small)
      step small begin
      for c in "1 20" "8 10" "32 5"; do set -- $c
        cl timeout 600 java -Xmx1g -Duser.timezone=UTC --add-opens java.base/java.nio=ALL-UNNAMED -cp "$JDBC" "$HERE/clients/Lat.java" \
          "$JDBC_URI" $1 $2 "$O/small-jdbc-c$1.csv" 2>"$O/small-jdbc-c$1.err" | tee "$O/small-jdbc-c$1.stdout" | grep '^jdbc' >> "$O/result.txt"
        cl timeout 600 $PY -W ignore "$HERE/clients/lat.py" "$ADBC_URI" $1 $2 "$O/small-adbc-c$1.csv" \
          2>"$O/small-adbc-c$1.err" | tee "$O/small-adbc-c$1.stdout" | grep '^adbc' >> "$O/result.txt"
      done
      step small end; mem small ;;
    sf10) step jdbc10 begin; tpch jdbc10 sf10 2; step jdbc10 end; mem jdbc10 ;;
    adbc10) step adbc10 begin; tpch_adbc adbc10 2; step adbc10 end; mem adbc10 ;;
    scan)
      step scan begin
      for c in 1 4 8; do
        cl timeout 900 java -Xmx1g -XX:MaxDirectMemorySize=3g --add-opens java.base/java.nio=ALL-UNNAMED -Darrow.enable_unsafe_memory_access=true \
          -cp "$SRV/server.jar" "$HERE/clients/Scan.java" localhost 32010 $c 1 complete "SELECT * FROM tpch.lineitem" 2>"$O/scan-c$c.err" | tee "$O/scan-c$c.stdout" | grep '^scan' >> "$O/result.txt"
      done
      step scan end; mem scan ;;
    adbcscan)
      step adbcscan begin
      cl timeout 900 $PY -W ignore "$HERE/clients/scan_adbc.py" "$ADBC_URI" "SELECT * FROM tpch.lineitem" \
        2>"$O/adbcscan.err" | tee "$O/adbcscan.stdout" | grep '^adbcscan' >> "$O/result.txt"
      step adbcscan end; mem adbcscan ;;
    heavy4)
      step heavy4 begin
      for q in q01 q09 q18 q21; do
        mkdir -p "$O/h-$q/q" "$O/heavy4-$q"; cp "$HERE/queries/tpch/$q.sql" "$O/h-$q/q/"
        cl timeout 1200 java -Duser.timezone=UTC --add-opens java.base/java.nio=ALL-UNNAMED -cp "$JDBC" "$HERE/clients/FlightTpch.java" \
          "$JDBC_URI" "$O/h-$q/q" 1 "$O/heavy4-$q" > "$O/heavy4-$q/runner.txt" 2>&1 &
        pids+=($!)
      done
      wait "${pids[@]}"; pids=()
      echo "heavy4: $(for q in q01 q09 q18 q21; do awk -F'\t' -v q=$q 'NR==2{printf "%s=%s/%s/%s ", q, $2, $5, $4}' "$O/heavy4-$q/summary.tsv" 2>/dev/null; done)" >> "$O/result.txt"
      step heavy4 end; mem heavy4 ;;
    load)  # closed-loop small-query load steps (Report 2): 10 s warm-up + 60 s per step, JDBC and ADBC
      for c in 1 8 32 64 128; do
        step load-jdbc-c$c begin
        cl env SMALL_CLASSES=$LOAD_CLASSES LOAD_WARMUP_S=10 LOAD_DURATION_S=60 timeout 300 java -Xmx2g -Duser.timezone=UTC --add-opens java.base/java.nio=ALL-UNNAMED \
          -cp "$JDBC" "$HERE/clients/Lat.java" "$JDBC_URI" $c 0 "$O/load-jdbc-c$c.csv" \
          2>"$O/load-jdbc-c$c.err" | tee "$O/load-jdbc-c$c.stdout" | grep '^jdbc' | sed 's/^/load /' >> "$O/result.txt"
        step load-jdbc-c$c end; mem load-jdbc-c$c
        step load-adbc-c$c begin
        cl env SMALL_CLASSES=$LOAD_CLASSES timeout 300 $PY -W ignore "$HERE/clients/load.py" "$ADBC_URI" $c 10 60 "$O/load-adbc-c$c.csv" \
          2>"$O/load-adbc-c$c.err" | tee "$O/load-adbc-c$c.stdout" | grep '^adbc' | sed 's/^/load /' >> "$O/result.txt"
        step load-adbc-c$c end; mem load-adbc-c$c
      done ;;
    load-adbc)  # Same S3 query mix as load, with a shorter ADBC-only sweep.
      for c in 1 8 32; do
        step load-adbc-c$c begin
        if ! cl env SMALL_CLASSES=$LOAD_CLASSES timeout 300 "$PY" -W ignore "$HERE/clients/load.py" \
          "$ADBC_URI" "$c" 10 20 "$O/load-adbc-c$c.csv" 2>"$O/load-adbc-c$c.err" \
          | tee "$O/load-adbc-c$c.stdout" | grep '^adbc' | sed 's/^/load /' >> "$O/result.txt"; then
          OBS_FAILURES=$((OBS_FAILURES + 1))
        fi
        step load-adbc-c$c end; mem load-adbc-c$c
      done ;;
    mixed)  # 32 ADBC small-query clients alone, then with 2 heavy SF10 streams (q01, q18 back to back over ADBC)
      step mixed-base begin
      cl env SMALL_CLASSES=$LOAD_CLASSES timeout 300 $PY -W ignore "$HERE/clients/load.py" "$ADBC_URI" 32 10 60 "$O/mixed-base.csv" \
        2>"$O/mixed-base.err" | tee "$O/mixed-base.stdout" | grep '^adbc' | sed 's/^/mixed-base /' >> "$O/result.txt"
      step mixed-base end; mem mixed-base
      step mixed begin
      cl env SMALL_CLASSES=$LOAD_CLASSES timeout 300 $PY -W ignore "$HERE/clients/load.py" "$ADBC_URI" 32 10 60 "$O/mixed-small.csv" \
        2>"$O/mixed-small.err" | tee "$O/mixed-small.stdout" | grep '^adbc' | sed 's/^/mixed-small /' >> "$O/result.txt" &
      pids=($!)
      for q in q01 q18; do
        ( mkdir -p "$O/mixq-$q"; cp "$QUERIES/$q.sql" "$O/mixq-$q/"; end=$(( $(date +%s) + 73 )); i=0
          while [ "$(date +%s)" -lt $end ]; do
            mkdir -p "$O/mixed-$q-$i"
            cl timeout 900 $PY -W ignore "$HERE/clients/tpch_adbc.py" "$ADBC_URI" "$O/mixq-$q" 1 "$O/mixed-$q-$i" > "$O/mixed-$q-$i/runner.txt" 2>&1
            awk -F'\t' -v q=$q -v i=$i -v t="$(date +%s)" 'NR==2{print "mixed-heavy", q, i, $2, $5, $3, $4, t}' "$O/mixed-$q-$i/summary.tsv" >> "$O/mixed-heavy.txt"
            i=$((i + 1)); done ) &
        pids+=($!)
      done
      wait "${pids[@]}"; pids=()
      step mixed end; mem mixed ;;
    heavy4a)  # 4 heavy SF10 queries at once over ADBC (every server answers ADBC)
      step heavy4a begin
      for q in q01 q09 q18 q21; do
        mkdir -p "$O/h4-$q" "$O/heavy4a-$q"; cp "$QUERIES/$q.sql" "$O/h4-$q/"
        cl timeout 1200 $PY -W ignore "$HERE/clients/tpch_adbc.py" "$ADBC_URI" "$O/h4-$q" 1 "$O/heavy4a-$q" > "$O/heavy4a-$q/runner.txt" 2>&1 &
        pids+=($!)
      done
      wait "${pids[@]}"; pids=()
      echo "heavy4a: $(for q in q01 q09 q18 q21; do awk -F'\t' -v q=$q 'NR==2{printf "%s=%s/%s/%s/%s ", q, $2, $5, $3, $4}' "$O/heavy4a-$q/summary.tsv" 2>/dev/null; done)" >> "$O/result.txt"
      step heavy4a end; mem heavy4a ;;
    netem)  # client path limited on loopback: netem 5 ms each way (10 ms RTT), 1 Gbit/s; SF10 TPC-H + full lineitem export over ADBC
      sudo tc qdisc add dev lo root netem delay 5ms rate 1gbit limit 100000 && tc qdisc show dev lo >> "$O/netem.txt"
      step netem10 begin; tpch_adbc netem10 2; step netem10 end; mem netem10
      step netemscan begin
      cl timeout 900 $PY -W ignore "$HERE/clients/scan_adbc.py" "$ADBC_URI" "SELECT * FROM tpch.lineitem" \
        2>"$O/netemscan.err" | grep '^adbcscan' | sed 's/^/netem /' >> "$O/result.txt"
      step netemscan end; mem netemscan
      sudo tc qdisc del dev lo root ;;
    coldstart)  # Report 3: 5 cold starts on SF10: port answers, start log line, first query, idle RSS
      for i in 1 2 3 4 5; do
        echo "== cold $i" >> "$O/start-times.txt"
        # shellcheck disable=SC2086
        start_server "$(data_dir $layout sf10)" $flags > "$O/coldstart-$i.txt" 2>&1 && { firstq; sleep 5; mem cold$i; }
      done ;;
    cancel)  # Report 3: cancel a running SF10 query after 1 s (q18 / q21, and lagg = single-table lineitem aggregation, which
             # upstream answers too: it rejects multi-table queries); server CPU sampled to see when it stops working
      echo "SELECT l_orderkey, l_partkey, sum(l_extendedprice * (1 - l_discount)) AS rev, count(*) AS n FROM tpch.lineitem GROUP BY l_orderkey, l_partkey ORDER BY rev DESC, l_orderkey, l_partkey LIMIT 20" > "$O/lagg.sql"
      for q in q18 q21 lagg; do
        local qf=$QUERIES/$q.sql; [ $q = lagg ] && qf=$O/lagg.sql
        step cancel-$q begin
        rm -f "$O/.cpu-stop"; cpuloop "$O/cancel-$q-cpu.txt" "$O/.cpu-stop" & local cp=$!
        sleep 2
        cl timeout 700 $PY -W ignore "$HERE/clients/cancel.py" "$ADBC_URI" "$qf" 1 2>"$O/cancel-$q.err" >> "$O/result.txt"
        sleep 20; touch "$O/.cpu-stop"; wait $cp; rm -f "$O/.cpu-stop"
        step cancel-$q end; mem cancel-$q
      done ;;
    soak)  # Report 3: 30 min of 32 ADBC small-query clients (6 x 5 min segments) + 1 heavy stream (q01 / q18 alternating);
           # JVM heap / GC / threads and RSS every 10 s
      step soak begin
      owned_remove jsamp > /dev/null 2>&1
      owned_run -d --name jsamp --pid container:flight --cap-add SYS_PTRACE --cpuset-cpus=$CPU_CL eclipse-temurin:21-jdk sleep infinity > /dev/null
      rm -f "$O/.soak-stop"
      ( while [ ! -e "$O/.soak-stop" ]; do
          { echo "== $(date +%s) $(docker exec flight sh -c 'grep -E "VmRSS|Threads" /proc/1/status' | tr -s ' \t\n' ' ')"
            docker exec jsamp sh -c 'jcmd 1 GC.heap_info | sed -n 2,4p; jcmd 1 PerfCounter.print | grep -E "sun.gc.collector.[0-9].(name|invocations|time)=|sun.os.hrt.frequency=|sun.rt.safepointTime="' 2>&1
          } >> "$O/soak-jvm.txt"; sleep 10; done ) & local jp=$!
      ( q=q01; i=0; while [ ! -e "$O/.soak-stop" ]; do
          mkdir -p "$O/soakq-$q"; cp "$QUERIES/$q.sql" "$O/soakq-$q/"
          mkdir -p "$O/soak-$q-$i"
          cl timeout 900 $PY -W ignore "$HERE/clients/tpch_adbc.py" "$ADBC_URI" "$O/soakq-$q" 1 "$O/soak-$q-$i" > "$O/soak-$q-$i/runner.txt" 2>&1
          awk -F'\t' -v q=$q -v i=$i -v t="$(date +%s)" 'NR==2{print "soak-heavy", q, i, $2, $5, $3, $4, t}' "$O/soak-$q-$i/summary.tsv" >> "$O/soak-heavy.txt"
          i=$((i + 1)); [ $q = q01 ] && q=q18 || q=q01; done ) & local hp=$!
      for seg in 1 2 3 4 5 6; do
        cl env SMALL_CLASSES=$LOAD_CLASSES timeout 600 $PY -W ignore "$HERE/clients/load.py" "$ADBC_URI" 32 $([ $seg = 1 ] && echo 10 || echo 0) 300 \
          "$O/soak-seg$seg.csv" 2>"$O/soak-seg$seg.err" | tee "$O/soak-seg$seg.stdout" | grep '^adbc' | sed "s/^/soak seg=$seg /" >> "$O/result.txt"
        alive soak-seg$seg || break
      done
      touch "$O/.soak-stop"; wait $jp $hp; rm -f "$O/.soak-stop"; owned_remove jsamp > /dev/null 2>&1
      step soak end; mem soak ;;
    cluster)  # Report 3, ours only: 3-node cluster on this runner (SF10 on S3: a complete answer
              # needs storage every node reads; on local disks the server refuses it): node stopped (graceful) before a query, node killed
              # (SIGKILL) during q18/q21, time until node 1 answers correctly again, time for a node to rejoin; answers vs reference
      case $SERVER in up-*|upstream) echo "cluster: n/a (upstream: no tested multi-node mode, ours only)" >> "$O/result.txt"; continue;; esac
      step cluster begin
      docker logs flight > "$O/server-before-cluster.log" 2>&1; owned_remove flight > /dev/null 2>&1
      local cdd; cdd=$(data_dir $layout sf10)
      # shellcheck disable=SC2086
      for i in 1 2 3; do cluster_node $i "$cdd" $flags; done
      echo "cluster start: all 3 nodes started in $(cluster_wait flight flight2 flight3)s" >> "$O/result.txt"
      for n in flight flight2 flight3; do docker logs $n 2>&1 | grep -m3 -iE 'nodes connected|members|Hosts:' | cut -c1-200 | sed "s/^/  $n: /"; done >> "$O/cluster.txt"
      mkdir -p "$O/cq-quick" "$O/cq-kill"; cp "$QUERIES/q06.sql" "$O/cq-quick/"; cp "$QUERIES/q18.sql" "$QUERIES/q21.sql" "$O/cq-kill/"
      cluster_check all-up "$QUERIES"
      docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}}' flight flight2 flight3 >> "$O/cluster.txt" 2>&1
      local ts=$(date +%s%N); docker stop -t 30 flight3 > /dev/null
      echo "cluster stop-node3: docker stop took $(awk -v a=$ts -v b=$(date +%s%N) 'BEGIN{printf "%.1f", (b - a) / 1e9}')s" >> "$O/result.txt"
      cluster_check node3-stopped "$QUERIES"
      docker logs flight3 > "$O/cluster-flight3-stopped.log" 2>&1
      # shellcheck disable=SC2086
      cluster_node 3 "$cdd" $flags; echo "cluster rejoin-node3 (new container): $(cluster_wait flight3)s" >> "$O/result.txt"
      cluster_check node3-back "$QUERIES"
      mkdir -p "$O/cluster-kill"
      ( cl timeout 900 $PY -W ignore "$HERE/clients/tpch_adbc.py" grpc://localhost:32010 "$O/cq-kill" 1 "$O/cluster-kill" > "$O/cluster-kill/runner.txt" 2>&1 ) & local kp=$!
      sleep 3; local tk=$(date +%s%N); docker kill flight2 > /dev/null
      wait $kp
      echo "cluster kill-node2-mid-query: $(awk -F'\t' 'NR>1{printf "%s=%s ", $1, $2}' "$O/cluster-kill/summary.tsv" 2>/dev/null) $(head -c 250 "$O"/cluster-kill/*.error 2>/dev/null | tr '\n' ' ')" >> "$O/result.txt"
      local rec=; for k in $(seq 1 180); do
        rm -rf "$O/cluster-rec"; cl timeout 60 $PY -W ignore "$HERE/clients/tpch_adbc.py" grpc://localhost:32010 "$O/cq-quick" 1 "$O/cluster-rec" > /dev/null 2>&1
        if awk -F'\t' 'NR==FNR{r[$1]=$3"/"$4; next} FNR>1 && $2=="ok" && r[$1]==$3"/"$4{f=1} END{exit !f}' "$OUT/ref/adbc10/summary.tsv" "$O/cluster-rec/summary.tsv" 2>/dev/null; then
          rec=$(awk -v a=$tk -v b=$(date +%s%N) 'BEGIN{printf "%.1f", (b - a) / 1e9}'); break; fi
        sleep 1
      done
      echo "cluster recover-after-kill: first correct q06 through node 1 after ${rec:-never (>180 s)}s, attempts=$k" >> "$O/result.txt"
      cluster_check node2-dead "$QUERIES"
      # shellcheck disable=SC2086
      docker logs flight2 > "$O/cluster-flight2-killed.log" 2>&1
      # shellcheck disable=SC2086
      cluster_node 2 "$cdd" $flags; echo "cluster restart-node2: $(cluster_wait flight2)s" >> "$O/result.txt"
      cluster_check node2-back "$QUERIES"
      for n in flight flight2 flight3; do docker logs $n > "$O/cluster-$n.log" 2>&1
        docker inspect -f "$n exit={{.State.ExitCode}} oom={{.State.OOMKilled}} running={{.State.Running}}" $n >> "$O/container.txt" 2>/dev/null; done
      grep -hE 'WARN|ERROR' "$O"/cluster-flight*.log | cut -c1-250 | sort | uniq -c | sort -rn | head -15 > "$O/cluster-warn.txt"
      owned_remove flight2 >/dev/null 2>&1
      owned_remove flight3 > /dev/null 2>&1
      # shellcheck disable=SC2086
      start_server "$cdd" $flags > "$O/restart-after-cluster.txt" 2>&1
      step cluster end ;;
    sf1|adbc1|trino)
      step $w begin
      if [ -z "$sf1started" ]; then
        docker logs flight > "$O/server-sf10.log" 2>&1
        # shellcheck disable=SC2086
        if start_server "$(data_dir $layout sf1)" $flags > "$O/start-sf1.txt" 2>&1; then sf1started=1; else sf1started=failed; fi
      fi
      if [ "$sf1started" = 1 ]; then
        case $w in sf1) tpch jdbc1 sf1 3;; adbc1) tpch_adbc adbc1 3;; trino) trino_run;; esac; mem $w
      else
        echo "START FAILED $w" >> "$O/result.txt"
        [[ ${EGRET_FULL_COMPARE:-0} == 1 ]] && OBS_FAILURES=$((OBS_FAILURES + 1))
      fi
      step $w end ;;
    esac
    if ! alive "$w"; then
      [[ ${EGRET_FULL_COMPARE:-0} == 1 ]] && OBS_FAILURES=$((OBS_FAILURES + 1))
      start_server "$(data_dir $layout "$([ "$sf1started" = 1 ] && echo sf1 || echo sf10)")" $flags > "$O/restart.txt" 2>&1
    fi
  done
  docker logs flight > "$O/server-last.log" 2>&1
  grep -cE 'ERROR|OutOfMemory|SIGSEGV' "$O"/server-*.log | awk -F: '{s+=$NF} END{print s+0}' > "$O/server-errors.txt"
  step end end
  touch "$O/.stats-stop"; wait "$statspid" 2>/dev/null; rm -f "$O/.stats-stop"
  docker inspect -f 'container exit={{.State.ExitCode}} oom={{.State.OOMKilled}} running={{.State.Running}}' flight >> "$O/container.txt" 2>/dev/null
  [[ ${EGRET_FULL_COMPARE:-0} == 1 ]] && observe_end
  owned_remove flight >/dev/null 2>&1
}

for r in $(seq "${FIRST_ROUND:-1}" "$ROUNDS"); do
  if [[ ${EGRET_FULL_COMPARE:-0} == 1 && -n $SERVER_C ]]; then
    case $(((r - 1) % 3)) in
      0) sides=(A B C);;
      1) sides=(B C A);;
      2) sides=(C A B);;
    esac
    POSITION=0
    for s in "${sides[@]}"; do
      POSITION=$((POSITION + 1))
      side "$s" "$r"
    done
  elif [ -n "$SERVER_C" ]; then
    if [ $((r % 2)) = 1 ]; then side A "$r"; side B "$r"; side C "$r"; else side C "$r"; side B "$r"; side A "$r"; fi
  elif [ $((r % 2)) = 1 ]; then side A "$r"; side B "$r"; else side B "$r"; side A "$r"; fi
done
owned_remove client >/dev/null 2>&1
owned_remove s3 >/dev/null 2>&1
log "done"
if [[ ${EGRET_FULL_COMPARE:-0} == 1 && $OBS_FAILURES -gt 0 ]]; then exit 1; fi
