#!/usr/bin/env bash
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
project="$(dirname "$here")"
bridge="${CENTIPEDE_BRIDGE_RUNTIME:?Set CENTIPEDE_BRIDGE_RUNTIME to the pinned bridge runtime directory}"
runtime="$here/run"
server="$runtime/sbin/ns-slapd"
driver="$runtime/ns-ds-centipede-driver"
config="$runtime/etc/dirsrv/slapd-centipede-pilot"
pidfile="$runtime/run/dirsrv/slapd-centipede-pilot.pid"
corpus="${DS389_CENTIPEDE_CORPUS:-$project/corpus}"
workdir="${DS389_CENTIPEDE_WORKDIR:-$runtime/workdir}"
runs="${DS389_CENTIPEDE_RUNS:-64}"
batch="${DS389_CENTIPEDE_BATCH_SIZE:-8}"
seed="${DS389_CENTIPEDE_SEED:-0}"
[[ "$runs" =~ ^[1-9][0-9]*$ ]] || { echo 'DS389_CENTIPEDE_RUNS must be positive' >&2; exit 2; }
[[ "$batch" =~ ^[1-9][0-9]*$ ]] || { echo 'DS389_CENTIPEDE_BATCH_SIZE must be positive' >&2; exit 2; }
[[ "$seed" =~ ^[0-9]+$ ]] || { echo 'DS389_CENTIPEDE_SEED must be nonnegative' >&2; exit 2; }
[[ -x "$server" && -x "$driver" && -x "$bridge/centipede" && -d "$config" ]] || {
    echo 'Build the bridge and 389 DS pilot, then run centipede/setup.sh' >&2
    exit 1
}
mkdir -p "$runtime/logs" "$runtime/tables" "$corpus" "$workdir"
python3 "$project/generate-interesting-corpus.py" > "$runtime/logs/seed-generation.log"
if [[ "$corpus" != "$project/corpus" &&
      -z "$(find "$corpus" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    cp -n -- "$project"/corpus/* "$corpus/"
fi
export DS389_CENTIPEDE_SHM="/ds389-centipede-$(id -u)-$$"
export DS389_CENTIPEDE_TABLES="$runtime/tables"
export DS389_CENTIPEDE_PORT=5661
export DS389_TEST_CASE_LOG="$runtime/logs/testcases.log"
export ASAN_OPTIONS="detect_leaks=0:halt_on_error=0:abort_on_error=0:log_path=$runtime/logs/asan"
export UBSAN_OPTIONS="halt_on_error=0:abort_on_error=0:print_stacktrace=1:log_path=$runtime/logs/ubsan"
export CENTIPEDE_RUNNER_FLAGS=':use_pc_features:use_counter_features:use_cmp_features:use_auto_dictionary:path_level=4:callstack_level=4:'
setsid "$server" -D "$config" -i "$pidfile" -d errors \
    > "$runtime/logs/server.log" 2>&1 &
server_pid=$!
cleanup() {
    trap - EXIT INT TERM
    kill -TERM -- "-$server_pid" 2>/dev/null || true
    for _ in {1..100}; do
        kill -0 -- "-$server_pid" 2>/dev/null || break
        sleep 0.1
    done
    kill -KILL -- "-$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    rm -f -- "/dev/shm/${DS389_CENTIPEDE_SHM#/}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in {1..300}; do
    kill -0 "$server_pid" 2>/dev/null || {
        echo '389 DS exited during startup; see server.log' >&2
        exit 1
    }
    [[ -e "$pidfile" ]] && break
    sleep 0.1
done
[[ -e "$pidfile" ]] || { echo '389 DS did not create its PID file' >&2; exit 1; }
ready=0
deadline=$((SECONDS + 150))
while ((SECONDS < deadline)); do
    kill -0 "$server_pid" 2>/dev/null || {
        echo '389 DS exited before LDAP readiness' >&2
        exit 1
    }
    if timeout 2 ldapwhoami -x -H 'ldap://[::1]:5661' \
        -D 'cn=directory manager' -w secRet_passWord >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done
[[ "$ready" == 1 ]] || { echo '389 DS did not pass LDAP readiness' >&2; exit 1; }
extra=()
if [[ -s "$runtime/tables/pc-table" && -s "$runtime/tables/dso-table" ]]; then
    extra+=("--worker_coverage_dirs=$runtime/tables" --save_binary_info)
fi
"$bridge/centipede" --binary="$driver" --workdir="$workdir" \
    --corpus_dir="$corpus" --num_runs="$runs" --batch_size="$batch" --seed="$seed" \
    --num_threads=1 --max_len=65000 --timeout_per_input=12 \
    --timeout_per_batch="$((batch * 12))" \
    --use_counter_features --path_level=4 --callstack_level=4 \
    --norequire_pc_table --nopopulate_binary_info \
    --exit_on_crash --skip_batch_triage "${extra[@]}" \
    > "$runtime/logs/centipede.log" 2>&1
kill -0 "$server_pid" 2>/dev/null || {
    echo '389 DS exited during the Centipede run' >&2
    exit 1
}
[[ -s "$runtime/tables/pc-table" && -s "$runtime/tables/dso-table" ]] || {
    echo '389 DS did not export its DSO coverage tables' >&2
    exit 1
}
echo "389 DS Centipede run complete: $workdir"
