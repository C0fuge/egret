#!/usr/bin/env bash
# setup-compare.sh <assets-dir>: servers for the compare workflow, each under <assets>/srv/<server>/ (server.jar, libs/,
# plugins/). SERVERS = space-separated kestrel pre-release ids (server-1.0.0-<id>) and/or "up-<name>" (jar + libs from
# the upstream job, artifact upstream-up-<name> under UPSTREAM_DIR), and "ours-build" from OURS_BUILD_DIR.
# DuckDB 1.5.6: the kestrel extension set (release ci-assets) in
# <assets>/duckdb156/extensions/v1.5.6/linux_amd64/, the official httpfs 1.5.6 for upstream in
# <assets>/duckdb-upstream/extensions/v1.5.6/linux_amd64/ (its DuckDB home). "gizmo" = GizmoSQL release (pinned below). Plus the JDBC driver and the Python venv.
set -euo pipefail
A=${1:?}; SERVERS=${SERVERS:?}
K=https://github.com/C0fuge/kestrel/releases/download
GIZMO_VERSION=v1.42.2   # gizmosql_cli_linux_amd64.zip of that release
GIZMO_SHA256=c94adef7f7a1a168bb392ef529bdf5c2d3380607cf391ca7b870e1ea2e0a46a9
mkdir -p "$A/dl" "$A/srv"
cd "$A/dl"
for B in $SERVERS; do
  S="$A/srv/$B"; mkdir -p "$S"
  case $B in gizmo)
    # GizmoSQL (github.com/gizmodata/gizmosql, Apache-2.0): pinned release build, DuckDB backend (embeds DuckDB v1.5.6,
    # its CMakeLists DUCKDB_STABLE_VERSION at the tag); its own DuckDB home with the official httpfs 1.5.6 (filled below)
    curl -fsSL --retry 3 -o gizmo.zip "https://github.com/gizmodata/gizmosql/releases/download/$GIZMO_VERSION/gizmosql_cli_linux_amd64.zip"
    echo "$GIZMO_SHA256  gizmo.zip" | sha256sum -c
    unzip -oq gizmo.zip -d "$S"; chmod +x "$S"/gizmosql_*; rm gizmo.zip
    echo "gizmo $GIZMO_VERSION sha256=$GIZMO_SHA256 $("$S/gizmosql_server" --version 2>&1 | head -1) duckdb=$("$S/gizmosql_server" --print-duckdb-version 2>&1 | tail -1)" | tee "$S/REF.txt"
    continue;;
  ours-build)
    : "${OURS_BUILD_DIR:?}" "${OURS_BUILD_REF:?}"
    (cd "$OURS_BUILD_DIR" && sha256sum --quiet -c SHA256SUMS)
    read -r label commit _ < "$OURS_BUILD_DIR/REF.txt"
    [ "$label" = ours-build ] && [ "$commit" = "$OURS_BUILD_REF" ] || exit 1
    cp "$OURS_BUILD_DIR"/{server.jar,REF.txt} "$S/"
    cp -r "$OURS_BUILD_DIR"/{libs,plugins} "$S/"
    continue;;
  upstream|up-*)
    : "${UPSTREAM_DIR:?}"; U="$UPSTREAM_DIR/upstream-$B"; [ -d "$U" ] || U=$UPSTREAM_DIR   # up-<name>: artifact upstream-up-<name>
    (cd "$U" && sha256sum --quiet -c SHA256SUMS)
    cp "$U"/{server.jar,REF.txt} "$S/"; cp -r "$U/libs" "$S/libs"; cat "$S/REF.txt"
    continue;;
  esac
  mkdir -p "$B"
  for f in SHA256SUMS arrow-flight-server-1.0.0-$B-linux.jar flight-plugins-1.0.0-$B.tar.zst flight-server-libs-1.0.0-$B.tar.zst; do
    curl -fsSL --retry 3 -o "$B/$f" "$K/server-1.0.0-$B/$f"
  done
  (cd "$B" && sha256sum --check --ignore-missing SHA256SUMS)
  if [ "${EGRET_FULL_COMPARE:-0}" = 1 ] && [ "$B" = 06d6468b17c5 ]; then
    # Match the historical x86 package's member payloads. ZIP offsets and compression may vary.
    (
      cd "$B"
      sha256sum -c <<'MANIFEST'
03063b4fe366c458317609e992bbed79adce3636b51a59d9928a1966b6a0d3c2  arrow-flight-server-1.0.0-06d6468b17c5-linux.jar
01ae4f6cd4319179dbc969e759da291ffee458859c4fa65bbba70d30fb83f92b  flight-plugins-1.0.0-06d6468b17c5.tar.zst
87d796d155d41113b49385cbaa7ad57656285273f0ed43c76a3fe38968d85d56  flight-server-libs-1.0.0-06d6468b17c5.tar.zst
MANIFEST
    )
    python3 - "$B/arrow-flight-server-1.0.0-$B-linux.jar" "$S/server.jar" <<'PY' > "$S/REF.txt"
import hashlib
import sys
import zipfile

omitted = "libduckdb_java.so_linux_arm64"
with zipfile.ZipFile(sys.argv[1]) as source, zipfile.ZipFile(sys.argv[2], "x", compresslevel=1) as target:
    names = source.namelist()
    if len(names) != 59130 or len(set(names)) != len(names) or omitted not in names:
        raise SystemExit("Historical package member inventory differs")
    members = {}
    for member in source.infolist():
        if member.filename != omitted:
            data = source.read(member)
            members[member.filename] = hashlib.sha256(data).hexdigest()
            target.writestr(member, data, compresslevel=1)
    digest = hashlib.sha256()
    for name, payload_sha in sorted(members.items()):
        digest.update(name.encode() + b"\x00" + payload_sha.encode() + b"\n")
    actual = digest.hexdigest()
    if actual != "02e65171d663556ca66eebc9ee6f2ebc0f4ec31aad62249719510ee22d2837d6":
        raise SystemExit(f"Historical package member digest differs: {actual}")
    print(f"06d6468b17c5e3269c5b672edfd1f8402fd88290 historical package member SHA256={actual}")
PY
  else
    cp "$B/arrow-flight-server-1.0.0-$B-linux.jar" "$S/server.jar"
    printf 'kestrel release server-1.0.0-%s\n' "$B" > "$S/REF.txt"
  fi
  tar --zstd -xf "$B/flight-plugins-1.0.0-$B.tar.zst" -C "$S"
  tar --zstd -xf "$B/flight-server-libs-1.0.0-$B.tar.zst" -C "$S"
  (cd "$S/libs" && sha256sum --quiet -c SHA256SUMS)
done
curl -fsSL --retry 3 -o ci-SHA256SUMS "$K/ci-assets/SHA256SUMS"
curl -fsSL --retry 3 -o duckdb-extensions-v1.5.6.tar.zst "$K/ci-assets/duckdb-extensions-v1.5.6.tar.zst"
grep ' duckdb-extensions-v1.5.6.tar.zst$' ci-SHA256SUMS | sha256sum -c
mkdir -p ext156 "$A/duckdb156/extensions/v1.5.6" && tar --zstd -xf duckdb-extensions-v1.5.6.tar.zst -C ext156
X=$(find ext156 -type d -path '*v1.5.6/linux_amd64' | head -1); [ -n "$X" ] || { find ext156 | head -20; exit 1; }
mv "$X" "$A/duckdb156/extensions/v1.5.6/linux_amd64"; ls -l "$A/duckdb156/extensions/v1.5.6/linux_amd64"
if [ "${EGRET_FULL_COMPARE:-0}" = 1 ]; then
  curl -fsSL --retry 3 -o hadoopfs-v1.5.6-afc8.duckdb_extension "$K/ci-assets/hadoopfs-v1.5.6-afc8.duckdb_extension"
  echo '78fdd5d7b9621f6eb1e77cfd9d3f3abd54207bb4d34990c42d0341f6af96dcef  hadoopfs-v1.5.6-afc8.duckdb_extension' | sha256sum -c
  cp hadoopfs-v1.5.6-afc8.duckdb_extension "$A/duckdb156/extensions/v1.5.6/linux_amd64/hadoopfs.duckdb_extension"
fi
U="$A/duckdb-upstream/extensions/v1.5.6/linux_amd64"; mkdir -p "$U"
curl -fsSL --retry 3 "https://extensions.duckdb.org/v1.5.6/linux_amd64/httpfs.duckdb_extension.gz" | gunzip > "$U/httpfs.duckdb_extension"
ls -l "$U"
G="$A/duckdb-gizmo/extensions/v1.5.6/linux_amd64"; mkdir -p "$G"; cp "$U/httpfs.duckdb_extension" "$G/"
curl -fsSL --retry 3 -o "$A/flight-sql-jdbc-driver-18.0.0.jar" \
  https://maven-central.storage-download.googleapis.com/maven2/org/apache/arrow/flight-sql-jdbc-driver/18.0.0/flight-sql-jdbc-driver-18.0.0.jar
python3 -m venv "$A/venv"
"$A/venv/bin/pip" install -q --disable-pip-version-check adbc-driver-flightsql==1.12.0 pyarrow==26.0.0 duckdb==1.4.1
rm -rf "$A/dl"
du -sh "$A"/srv/*
