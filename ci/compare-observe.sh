#!/usr/bin/env bash
# Sourced by the hosted three-way comparison. All named containers are scoped to this job.

observe_init() {
  if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted ]]; then
    echo 'Full comparison requires an isolated GitHub-hosted runner' >&2
    return 1
  fi
  local name
  for name in flight flight2 flight3 client s3 trino jsamp; do
    if docker container inspect "$name" >/dev/null 2>&1; then
      echo "Named container already exists: $name" >&2
      return 1
    fi
  done
  OBS_OWNER="${GITHUB_RUN_ID:?}.${GITHUB_RUN_ATTEMPT:?}.${VARIANT:?}.${STORAGE:?}"
  OBS_PID=
  OBS_SEQ=0
  OBS_FAILURES=0
  declare -gA OBS_DEST=()
  TLS_DIR="$GZDIR/tls"
  mkdir -p "$OUT/setup" "$TLS_DIR"
  lscpu > "$OUT/setup/lscpu.txt"
  uname -a > "$OUT/setup/kernel.txt"
  cp /proc/meminfo "$OUT/setup/meminfo.txt"
  docker version > "$OUT/setup/docker-version.txt" 2>&1
  local server
  for server in "$SERVER_A" "$SERVER_B" "$SERVER_C"; do
    [[ -n "$server" ]] || continue
    (
      cd "$ASSETS/srv/$server" || exit 1
      find . -type f -print0 | sort -z | xargs -0r sha256sum
    ) > "$OUT/setup/server-$server.sha256" || return 1
  done
  (cd "$DATA" && find default -type f -printf '%p\t%s\n' | sort) > "$OUT/setup/data-inventory.tsv"
  (cd "$QUERIES" && sha256sum -- *.sql) > "$OUT/setup/queries.sha256"
  sha256sum "$JDBC" > "$OUT/setup/jdbc.sha256"
  if [[ ${EGRET_JFR:-1} == 1 ]]; then
    jfr configure --input "${JAVA_HOME:?}/lib/jfr/profile.jfc" --output "$OUT/setup/recording.jfc" \
      jdk.InitialEnvironmentVariable#enabled=false jdk.InitialSystemProperty#enabled=false \
      > "$OUT/setup/jfr-configuration.log" 2>&1 || return 1
  fi
  printf 'round\tposition\tside\tserver\tstarted_ns\n' > "$OUT/order.tsv"
  trap observe_exit EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
}

owned_run() {
  if [[ ${EGRET_FULL_COMPARE:-0} == 1 ]]; then
    docker run --label "egret.owner=$OBS_OWNER" "$@"
  else
    docker run "$@"
  fi
}

observe_snapshot() {
  local name=$1 pid path file
  printf '\n== %s %s\n' "$(date +%s%N)" "$name"
  pid=$(docker inspect -f '{{.State.Pid}}' "$name" 2>/dev/null) || return 0
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 0
  grep -E '^Vm(RSS|HWM|Size|Swap):|^Threads:' "/proc/$pid/status" 2>/dev/null || true
  for file in stat io; do
    printf '%s: ' "$file"
    cat "/proc/$pid/$file"
  done
  path=$(sed -n 's/^0:://p' "/proc/$pid/cgroup" 2>/dev/null)
  if [[ $path == /* && $path != *..* ]]; then
    for file in cpu.stat cpu.max cpuset.cpus.effective memory.current memory.peak memory.max memory.events \
        memory.stat memory.swap.current memory.swap.max pids.current pids.peak pids.max io.stat cpu.pressure memory.pressure io.pressure; do
      printf '== %s\n' "$file"
      cat "/sys/fs/cgroup$path/$file"
    done
  fi
}

observe_instance() {
  local name=$1
  OBS_SEQ=$((OBS_SEQ + 1))
  OBS_CAPTURE="$O/instances/$OBS_SEQ-$name"
  mkdir -p "$OBS_CAPTURE"
  OBS_DEST[$name]=$OBS_CAPTURE
  OBS_JVM=('-Xlog:gc*,safepoint:file=/evidence/gc.log:time,uptime,level,tags:filecount=0')
  OBS_MOUNT=(-v "$OBS_CAPTURE":/evidence)
  if [[ ${EGRET_JFR:-1} == 1 ]]; then
    OBS_JVM+=('-XX:StartFlightRecording=name=egret,settings=/recording.jfc,filename=/evidence/server.jfr,disk=true,maxsize=64m,dumponexit=true')
    OBS_MOUNT+=(-v "$OUT/setup/recording.jfc":/recording.jfc:ro)
  fi
}

owned_remove() {
  local name=$1 dest owner
  if [[ ${EGRET_FULL_COMPARE:-0} != 1 ]]; then
    docker rm -f "$name"
    return $?
  fi
  owner=$(docker inspect -f '{{index .Config.Labels "egret.owner"}}' "$name" 2>/dev/null) || return 0
  if [[ $owner != "$OBS_OWNER" ]]; then
    printf 'Refused removal of unrelated container %s\n' "$name" >> "$OUT/cleanup.tsv"
    return 1
  fi
  dest=${OBS_DEST[$name]:-$OUT/setup/$name}
  mkdir -p "$dest"
  observe_snapshot "$name" > "$dest/last-snapshot.txt" 2>&1
  local inspect_fields='id={{.Id}} image={{.Image}} memory={{.HostConfig.Memory}} memorySwap={{.HostConfig.MemorySwap}} cpuSet={{.HostConfig.CpusetCpus}} cpuNano={{.HostConfig.NanoCpus}}'
  # The S3 fixture stores its ephemeral auth pair in argv. JVM arguments are safe to retain.
  [[ $name == s3 ]] || inspect_fields+=' cmd={{json .Config.Cmd}}'
  docker inspect -f "$inspect_fields" "$name" > "$dest/config.txt" 2>&1
  # SIGTERM lets HotSpot finish GC logs and the exit recording. Capture raw output before removal.
  timeout 40 docker stop -t 25 "$name" > "$dest/stop.txt" 2>&1
  printf 'stop_status=%s\n' "$?" >> "$dest/stop.txt"
  docker logs --timestamps "$name" 2>&1 \
    | sed -e "s/$S3_KEY/[fixture-key]/g" -e "s/$S3_SECRET/[fixture-secret]/g" \
          -e "s/${TOKEN:-TOKEN_NOT_GENERATED}/[fixture-token]/g" -e "s/$GZ_PASS/[fixture-password]/g" \
    > "$dest/container.log"
  grep -Ei '\b(warn(ing)?|error)\b|OutOfMemory|SIGSEGV' "$dest/container.log" > "$dest/warnings-errors.log" || true
  docker inspect -f '{{json .State}}' "$name" > "$dest/state.json" 2>&1
  docker rm -f "$name" > "$dest/remove.txt" 2>&1
  local result=$? absent=false
  docker inspect "$name" >/dev/null 2>&1 || absent=true
  printf '%s\t%s\t%s\t%s\n' "$(date +%s%N)" "$name" "$result" "$absent" >> "$OUT/cleanup.tsv"
  [[ $result == 0 && $absent == true ]]
}

observe_begin() {
  local side=$1 round=$2 position=$3 server=$4
  printf '%s\t%s\t%s\t%s\t%s\n' "$round" "$position" "$side" "$server" "$(date +%s%N)" >> "$OUT/order.tsv"
  (
    while [[ ! -e $O/.observe-stop ]]; do
      for name in flight flight2 flight3 client; do
        observe_snapshot "$name"
      done
      sleep 3
    done
  ) > "$O/resources.txt" 2>&1 &
  OBS_PID=$!
}

observe_end() {
  if [[ -n ${OBS_PID:-} ]]; then
    touch "$O/.observe-stop"
    wait "$OBS_PID" || true
    rm -f "$O/.observe-stop"
    OBS_PID=
  fi
}

observe_exit() {
  local status=$? failed=0 name
  trap - EXIT
  observe_end
  for name in flight flight2 flight3 jsamp trino s3 client; do
    owned_remove "$name" || failed=1
  done
  # Contain the ephemeral TLS private key and SQL credentials outside uploaded evidence.
  rm -f "$TLS_DIR/key.pem" "$TLS_DIR/cert.pem" "$GZDIR/init.sql"
  rmdir "$TLS_DIR" "$GZDIR" 2>/dev/null || true
  printf 'benchmark_shell_status=%s\ncleanup_status=%s\n' "$status" "$failed" > "$OUT/final-status.txt"
  (( status != 0 )) && exit "$status"
  exit "$failed"
}
