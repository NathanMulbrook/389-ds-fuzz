#!/usr/bin/env bash
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
project="$(dirname "$here")"
runtime="$here/run"
source_root="$here/build/source"
instance=centipede-pilot
config="$runtime/etc/dirsrv/slapd-$instance"
pidfile="$runtime/run/dirsrv/slapd-$instance.pid"
port=5661
export ASAN_OPTIONS=detect_leaks=0:halt_on_error=0:abort_on_error=0
export UBSAN_OPTIONS=halt_on_error=0:abort_on_error=0:print_stacktrace=1
export LSAN_OPTIONS=detect_leaks=0

[[ -x "$runtime/sbin/ns-slapd" ]] || { echo 'Build the 389 DS pilot first' >&2; exit 1; }
configure_local_instance() {
    python3 - "$1" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
records = path.read_text().split('\n\n')
updates = {
    'cn=config': {
        'nsslapd-listenhost': '::1',
        'nsslapd-securelistenhost': '::1',
    },
}
if path.name == 'dse.ldif':
    updates['cn=mdb,cn=config,cn=ldbm database,cn=plugins,cn=config'] = {
        'nsslapd-cache-autosize': '0',
    }
    updates['cn=userroot,cn=ldbm database,cn=plugins,cn=config'] = {
        'nsslapd-cachememsize': '16777216',
        'nsslapd-dncachememsize': '33554432',
    }
found = set()
for i, record in enumerate(records):
    lines = record.splitlines()
    if not lines or not lines[0].lower().startswith('dn: '):
        continue
    dn = lines[0][4:].lower()
    if dn not in updates:
        continue
    found.add(dn)
    attributes = updates[dn]
    lines = [line for line in lines if not any(
        line.lower().startswith(name + ':') for name in attributes)]
    lines.extend(f'{name}: {value}' for name, value in attributes.items())
    records[i] = '\n'.join(lines)
if found != set(updates):
    raise SystemExit(f'configuration entries missing from {path}: {set(updates) - found}')
path.write_text('\n\n'.join(records))
PY
}
if [[ -s "$pidfile" ]] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
    echo 'Stop the existing 389 DS pilot instance before setup' >&2
    exit 1
fi
if [[ ! -d "$config" ]]; then
    configure_local_instance "$runtime/share/dirsrv/data/template-dse.ldif"
    sed -e 's/^start = True/start = False/' \
        -e "s/^instance_name = .*/instance_name = $instance/" \
        -e "s/^port = .*/port = $port/" \
        -e 's/^secure_port = .*/secure_port = 5761/' \
        -e "s/^user = .*/user = $(id -un)/" \
        -e "s/^group = .*/group = $(id -gn)/" \
        "$project/dssetup.inf" > "$runtime/dssetup.inf"
    cat >> "$runtime/dssetup.inf" <<EOF
prefix = $runtime/
lock_dir = $runtime/run/lock/dirsrv/slapd-{instance_name}
run_dir = $runtime/run/dirsrv
ldapi = $runtime/run/slapd-{instance_name}.socket
pid_file = $runtime/run/dirsrv/slapd-{instance_name}.pid
tmp_dir = $runtime/tmp
db_home_dir = $runtime/db-home
EOF
    PYTHONPATH="$source_root/src/lib389${PYTHONPATH:+:$PYTHONPATH}" \
        PREFIX="$runtime/" "$source_root/src/lib389/cli/dscreate" \
        -v from-file "$runtime/dssetup.inf"
fi
configure_local_instance "$config/dse.ldif"

server_pid=''
stop_server() {
    [[ -n "$server_pid" ]] || return 0
    kill -TERM -- "-$server_pid" 2>/dev/null || true
    for _ in {1..100}; do
        kill -0 -- "-$server_pid" 2>/dev/null || break
        sleep 0.1
    done
    kill -KILL -- "-$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=''
}
trap stop_server EXIT
start_server() {
    setsid "$runtime/sbin/ns-slapd" -D "$config" -i "$pidfile" -d errors \
        > "$runtime/logs/setup-server.log" 2>&1 &
    server_pid=$!
    local deadline=$((SECONDS + 150))
    while ((SECONDS < deadline)); do
        kill -0 "$server_pid" 2>/dev/null || {
            echo '389 DS exited during instance setup' >&2; return 1;
        }
        if timeout 2 ldapwhoami -x -H "ldap://[::1]:$port" \
            -D 'cn=directory manager' -w secRet_passWord \
            >/dev/null 2>&1; then return 0; fi
        sleep 0.1
    done
    echo '389 DS did not answer the bind readiness check' >&2
    return 1
}
start_server
cat > "$runtime/thread-count.ldif" <<'EOF'
dn: cn=config
changetype: modify
replace: nsslapd-threadnumber
nsslapd-threadnumber: 1
EOF
ldapmodify -x -H "ldap://[::1]:$port" -D 'cn=directory manager' \
    -w secRet_passWord -f "$runtime/thread-count.ldif"
if ldapsearch -x -LLL -H "ldap://[::1]:$port" \
    -D 'cn=directory manager' -w secRet_passWord \
    -b 'uid=fuzz-user,ou=people,dc=example,dc=com' -s base dn \
    2>/dev/null | rg -qi '^dn:'; then
    stop_server
    echo "389 DS Centipede instance ready: $config"
    exit 0
fi
ldapmodify -x -H "ldap://[::1]:$port" -D 'cn=directory manager' \
    -w secRet_passWord -f "$project/fuzz-directory-config.ldif"
stop_server
start_server
ldapmodify -x -H "ldap://[::1]:$port" -D 'cn=directory manager' \
    -w secRet_passWord -f "$project/fuzz-directory.ldif"
stop_server
echo "389 DS Centipede instance ready: $config"
