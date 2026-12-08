#!/usr/bin/env bash
# Give every comparison role the same isolated HDFS TCP fixture and use the standard client runner.
set -euo pipefail

[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || {
  echo 'This fixture requires a disposable GitHub-hosted runner.' >&2
  exit 2
}
: "${ASSETS:?}" "${DATA:?}" "${OUT:?}" "${RUNNER_TEMP:?}" "${WORKLOADS:?}" "${JAVA_HOME_21_X64:?}"
[[ ${STORAGE:-} == hdfs ]] || exit 2

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(realpath -e "$DATA/default")
assets=$(realpath -e "$ASSETS")
mkdir -p "$OUT"
out=$(realpath -e "$OUT")/hdfs-fixture
mkdir "$out"
scratch=$(mktemp -d "$RUNNER_TEMP/egret-hdfs.XXXXXXXX")
slot=${scratch##*.}
prefix="egret-hdfs-${slot,,}"
network="$prefix"
base_image="$prefix-base"
server_image="$prefix-server"
hadoop_image=apache/hadoop:3.4.1
address=172.31.0.10
datanode=172.31.0.12
root_uri="hdfs://$address:8020"
stand_sha=4e51c23be63c089d523513cfed18b339f8ae3ff5
extension_sha=78fdd5d7b9621f6eb1e77cfd9d3f3abd54207bb4d34990c42d0341f6af96dcef
extension_path=extensions/v1.5.6/linux_amd64/hadoopfs.duckdb_extension

nn= dn= network_id=
capture_stop() {
  local id=$1 role=$2 stop_status=0 rm_status=0 remaining=0
  [[ -n "$id" ]] || return 0
  docker inspect -f '{{json .State}}' "$id" > "$out/$role-state-before-stop.json" 2>&1 || true
  docker stop -t 25 "$id" > "$out/$role-stop.log" 2>&1 || stop_status=$?
  docker logs --timestamps "$id" > "$out/$role.log" 2>&1 || true
  docker inspect -f '{{json .State}}' "$id" > "$out/$role-state.json" 2>&1 || true
  docker rm -f "$id" > "$out/$role-remove.log" 2>&1 || rm_status=$?
  if docker inspect "$id" >/dev/null 2>&1; then remaining=1; fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$role" "$id" "$stop_status" "$rm_status" "$remaining" >> "$out/cleanup.tsv"
  (( rm_status == 0 && remaining == 0 ))
}

cleanup() {
  local status=$? failed=0
  trap - EXIT INT TERM
  printf 'object\tid\tstop_status\tremove_status\tstill_present\n' > "$out/cleanup.tsv"
  capture_stop "$dn" datanode || failed=1
  capture_stop "$nn" namenode || failed=1
  if [[ -n "$network_id" ]]; then
    local rm_status=0 remaining=0
    docker network rm "$network_id" > "$out/network-remove.log" 2>&1 || rm_status=$?
    if docker network inspect "$network_id" >/dev/null 2>&1; then remaining=1; fi
    printf 'network\t%s\t-\t%s\t%s\n' "$network_id" "$rm_status" "$remaining" >> "$out/cleanup.tsv"
    (( rm_status == 0 && remaining == 0 )) || failed=1
  fi
  for tag in "$server_image" "$base_image"; do
    if docker image inspect "$tag" >/dev/null 2>&1; then
      docker image rm "$tag" >> "$out/images-remove.log" 2>&1 || failed=1
    fi
  done
  rm -rf -- "$scratch"
  (( failed == 0 )) || status=1
  printf 'exit_status=%s\ncleanup_failed=%s\n' "$status" "$failed" > "$out/final-status.txt"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Acquire a known OpenSSL 1.1 / HDFS native compatible server image recipe from the pinned fork.
git init -q "$scratch/stand"
git -C "$scratch/stand" fetch --quiet --depth 1 --no-tags https://github.com/C0fuge/kestrel.git "$stand_sha"
[[ $(git -C "$scratch/stand" rev-parse FETCH_HEAD) == "$stand_sha" ]]
git -C "$scratch/stand" show "$stand_sha:tools/ci/server-image.sh" > "$out/server-image.sh"
sha256sum "$out/server-image.sh" > "$out/server-image.sha256"
printf 'stand_commit=%s\nhadoop_image=%s\nhdfs_root=%s/data\nmode=tcp\n' "$stand_sha" "$hadoop_image" "$root_uri" > "$out/fixture.txt"
bash "$out/server-image.sh" "$scratch/base-image" "$base_image" libxml2 libkrb5-3 libgssapi-krb5-2 libgsasl7 libuuid1 > "$out/base-build.log" 2>&1
mkdir "$scratch/server-image"
cp -a "$(realpath -e "$JAVA_HOME_21_X64")" "$scratch/server-image/jdk"
cat > "$out/Dockerfile" <<EOF
FROM $base_image
COPY jdk /opt/java/bench-jdk
ENV JAVA_HOME=/opt/java/bench-jdk PATH=/opt/java/bench-jdk/bin:\$PATH
EOF
docker build --progress=plain --tag "$server_image" --file "$out/Dockerfile" "$scratch/server-image" > "$out/server-build.log" 2>&1
docker run --rm --entrypoint java "$server_image" -version > "$out/java-version.txt" 2>&1
docker image inspect -f '{{.Id}} {{json .RepoDigests}}' "$server_image" > "$out/server-image.txt"
docker run --rm --entrypoint dpkg-query "$server_image" -W libssl1.1 libxml2 libkrb5-3 libgssapi-krb5-2 libgsasl7 libuuid1 > "$out/native-package-versions.tsv"

# The assets step already verified the published native extension. Use those bytes for every role.
(
  cd "$assets"
  printf '%s  %s\n' "$extension_sha" "duckdb156/$extension_path" | sha256sum --check --quiet
  mkdir -p "$(dirname "duckdb-upstream/$extension_path")"
  install -m 0644 "duckdb156/$extension_path" "duckdb-upstream/$extension_path"
  sha256sum "duckdb156/$extension_path" "duckdb-upstream/$extension_path"
) > "$out/hadoopfs.sha256"
docker run --rm --entrypoint ldd -v "$assets/duckdb156/$extension_path:/extension.so:ro" "$server_image" /extension.so \
  > "$out/hadoopfs-ldd.txt" 2>&1
if grep -q 'not found' "$out/hadoopfs-ldd.txt"; then exit 1; fi

cat > "$out/hdfs-site.xml" <<EOF
<?xml version="1.0"?>
<configuration>
  <property><name>fs.defaultFS</name><value>$root_uri</value></property>
  <property><name>dfs.replication</name><value>1</value></property>
  <property><name>dfs.permissions.enabled</name><value>false</value></property>
  <property><name>dfs.namenode.rpc-bind-host</name><value>0.0.0.0</value></property>
  <property><name>dfs.namenode.http-bind-host</name><value>0.0.0.0</value></property>
  <property><name>dfs.namenode.name.dir</name><value>/tmp/bench-nn</value></property>
  <property><name>dfs.datanode.data.dir</name><value>/tmp/bench-dn</value></property>
  <property><name>dfs.datanode.address</name><value>0.0.0.0:9866</value></property>
  <property><name>dfs.namenode.datanode.registration.ip-hostname-check</name><value>false</value></property>
  <property><name>dfs.client.read.shortcircuit</name><value>false</value></property>
  <!-- Upstream's Java client enables short-circuit reads during startup and requires a path.
       The DataNode IP belongs to a different namespace. No UNIX socket is mounted in the benchmark server. -->
  <property><name>dfs.domain.socket.path</name><value>/var/run/egret-hdfs/dn._PORT</value></property>
</configuration>
EOF
cp "$out/hdfs-site.xml" "$out/core-site.xml"
network_id=$(docker network create --internal --subnet 172.31.0.0/24 "$network")
docker pull "$hadoop_image" > "$out/hadoop-pull.log" 2>&1
docker image inspect -f '{{.Id}} {{json .RepoDigests}}' "$hadoop_image" > "$out/hadoop-image.txt"
common=(--network "$network" --cpuset-cpus=2,3 --memory=2g --memory-swap=2g
  -e HADOOP_HEAPSIZE_MAX=768m
  -v "$out/core-site.xml:/opt/hadoop/etc/hadoop/core-site.xml:ro"
  -v "$out/hdfs-site.xml:/opt/hadoop/etc/hadoop/hdfs-site.xml:ro")
nn=$(docker run -d --name "$prefix-nn" --ip "$address" --hostname nn "${common[@]}" \
  -v "$fixture:/fixture:ro" "$hadoop_image" bash -ec 'hdfs namenode -format -nonInteractive && exec hdfs namenode')
dn=$(docker run -d --name "$prefix-dn" --ip "$datanode" --hostname dn "${common[@]}" "$hadoop_image" hdfs datanode)
ready=0
deadline=$((SECONDS + 180))
while (( SECONDS < deadline )); do
  if timeout 8 docker exec "$nn" hdfs dfsadmin -report > "$out/hdfs-report-before.txt" 2>&1 &&
    grep -q 'Live datanodes (1)' "$out/hdfs-report-before.txt" &&
    timeout 8 docker exec "$nn" hdfs dfsadmin -safemode get > "$out/hdfs-safemode.txt" 2>&1 &&
    grep -q 'Safe mode is OFF' "$out/hdfs-safemode.txt"; then
    ready=1
    break
  fi
  if [[ $(docker inspect -f '{{.State.Running}}' "$nn") != true || $(docker inspect -f '{{.State.Running}}' "$dn") != true ]]; then
    break
  fi
  sleep 1
done
(( ready == 1 ))
for socket in "$address:8020" "$datanode:9866"; do
  timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "${socket%:*}" "${socket#*:}"
  printf '%s reachable from runner host\n' "$socket" >> "$out/tcp-probes.txt"
done
docker exec "$nn" hdfs version > "$out/hadoop-version.txt"
docker exec "$nn" hdfs dfs -mkdir -p /data
scales=(sf10)
if [[ " $WORKLOADS " == *' sf1 '* || " $WORKLOADS " == *' adbc1 '* ]]; then scales+=(sf1); fi
(
  cd "$fixture"
  find "${scales[@]}" -type f -name '*.parquet' -print0 | sort -z | xargs -0 -r sha256sum
) > "$out/fixture-parquet.sha256"
[[ -s "$out/fixture-parquet.sha256" ]]
for scale in "${scales[@]}"; do
  timeout 600 docker exec "$nn" hdfs dfs -put "/fixture/$scale" /data/ >> "$out/upload.log" 2>&1
done
docker exec "$nn" hdfs dfs -ls -R /data > "$out/hdfs-files-before.txt"
[[ $(grep -c '^-' "$out/hdfs-files-before.txt") == $(wc -l < "$out/fixture-parquet.sha256") ]]
docker exec "$nn" hdfs dfs -count -q /data > "$out/hdfs-count-before.txt"

jmx_snapshot() {
  local phase=$1
  date -u +%FT%T.%NZ > "$out/jmx-$phase.timestamp"
  for node in namenode datanode; do
    local endpoint query jmx_status=0
    if [[ $node == namenode ]]; then
      endpoint="http://$address:9870/jmx"
      query=Hadoop:service=NameNode,name=NameNodeActivity
    else
      endpoint="http://$datanode:9864/jmx"
      query='Hadoop:service=DataNode,name=DataNodeActivity-*'
    fi
    curl --noproxy '*' --fail --silent --show-error --max-time 5 --get --data-urlencode "qry=$query" \
      --output "$out/$node-jmx-$phase.json" "$endpoint" 2> "$out/$node-jmx-$phase.log" || jmx_status=$?
    printf '%s\n' "$jmx_status" > "$out/$node-jmx-$phase.exit"
  done
}

# Keep HDFS service evidence separate from the per-actor results and collect it even on a workload failure.
jmx_snapshot before
status=0
EGRET_FULL_COMPARE=1 EGRET_SERVER_IMAGE="$server_image" EGRET_HDFS_CONF="$out" EGRET_HDFS_URI="$root_uri/data" \
  bash "$here/ci/ab.sh" || status=$?
jmx_snapshot after
timeout 20 docker exec "$nn" hdfs dfsadmin -report > "$out/hdfs-report-after.txt" 2>&1 || status=1
timeout 20 docker exec "$nn" hdfs dfs -ls -R /data > "$out/hdfs-files-after.txt" 2>&1 || status=1
cmp "$out/hdfs-files-before.txt" "$out/hdfs-files-after.txt" || status=1
exit "$status"
