#!/usr/bin/env bash
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
project="$(dirname "$here")"
bridge="${CENTIPEDE_BRIDGE_RUNTIME:?Set CENTIPEDE_BRIDGE_RUNTIME to the pinned bridge runtime directory}"
source_repo="${DS389_SOURCE_REPO:-$project/389-ds-base}"
patch_repo="${DS389_PATCH_REPO:-$project/389-ds-patches}"
private_repo="${DS389_PRIVATE_REPO:-$project/389-ds-private}"
source_commit=59009c84a7408948974688a78367505615cbf3d8
patch_commit=8332d163c745a4732ef1954e257f2e8347b3aad9
private_commit=bd578ad16dde42da37e670ce4c60e0e9ca8f257d
source_root="$here/build/source"
object_root="$here/build/objects"
public_patch_root="$here/build/public-patches"
private_patch_root="$here/build/private-patches"
jobs="${DS389_CENTIPEDE_JOBS:-8}"

source "$project/toolchain/use-llvm.sh"
verify_rust_llvm
runtime="$here/run"
[[ -f "$bridge/libcentipede_runner_static.a" &&
   -f "$bridge/libcentipede_runner_no_main_static.a" &&
   -f "$bridge/multiprocess_coverage.h" ]] || {
    echo 'Build the pinned Centipede bridge first' >&2
    exit 1
}
ensure_repo() {
    local path="$1" url="$2" commit="$3"
    if [[ ! -d "$path/.git" ]]; then
        mkdir -p "$(dirname "$path")"
        git clone --filter=blob:none --no-checkout "$url" "$path"
    fi
    if ! git -C "$path" cat-file -e "$commit^{commit}" 2>/dev/null; then
        git -C "$path" fetch origin "$commit"
    fi
    git -C "$path" cat-file -e "$commit^{commit}"
}
ensure_repo "$source_repo" https://github.com/389ds/389-ds-base.git "$source_commit"
ensure_repo "$patch_repo" git@github.com:NathanMulbrook/389-ds-patches.git "$patch_commit"
ensure_repo "$private_repo" git@github.com:NathanMulbrook/389-ds-private.git "$private_commit"
mkdir -p "$here/build" "$runtime" "$runtime/logs"
rm -rf -- "$source_root" "$object_root" "$public_patch_root" "$private_patch_root"
mkdir -p "$source_root" "$object_root" "$public_patch_root" "$private_patch_root"
git -C "$source_repo" archive "$source_commit" | tar -xf - -C "$source_root"
git -C "$patch_repo" archive "$patch_commit" | tar -xf - -C "$public_patch_root"
git -C "$private_repo" archive "$private_commit" | tar -xf - -C "$private_patch_root"

export GIT_CEILING_DIRECTORIES="$project${GIT_CEILING_DIRECTORIES:+:$GIT_CEILING_DIRECTORIES}"
for patch_file in "$public_patch_root"/patches/*.patch; do
    [[ "${patch_file##*/}" == main.c.patch ||
       "${patch_file##*/}" == configure.ac.patch ]] && continue
    echo "Applying $(basename "$patch_file") from public patch set"
    (cd "$source_root" && git apply --check "$patch_file" &&
        git apply --whitespace=nowarn "$patch_file")
done
for patch_file in "$private_patch_root"/patches/*.patch; do
    echo "Applying $(basename "$patch_file") from private patch set"
    (cd "$source_root" && git apply --check --ignore-space-change \
        --ignore-whitespace "$patch_file" &&
        git apply --ignore-space-change --ignore-whitespace \
        --whitespace=nowarn "$patch_file")
done
(cd "$source_root" && git apply --check "$here/connection.patch" &&
    git apply --whitespace=nowarn "$here/connection.patch")
cp -- "$here/worker.c" "$source_root/ldap/servers/slapd/centipede_worker.c"
cp -- "$here/worker.h" "$source_root/ldap/servers/slapd/centipede_worker.h"
cp -- "$here/ipc.h" "$source_root/ldap/servers/slapd/centipede_ipc.h"
cp -- "$bridge/multiprocess_coverage.h" "$source_root/ldap/servers/slapd/"
python3 - "$source_root" "$bridge/libcentipede_runner_no_main_static.a" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
makefile = root / 'Makefile.am'
configure = root / 'configure.ac'
text = makefile.read_text()
changes = {
    'ldap/servers/slapd/fuzzer.c \\': 'ldap/servers/slapd/centipede_worker.c \\',
    '$(FUZZER_NO_MAIN)': '-Wl,--whole-archive $(FUZZER_NO_MAIN) -Wl,--no-whole-archive -Wl,-E',
    '-Wno-implicit-function-declaration':
        '-Wno-implicit-function-declaration -fsanitize-coverage=inline-8bit-counters,pc-table,trace-cmp',
}
for old, new in changes.items():
    if old not in text:
        raise SystemExit(f'389 DS Makefile context missing: {old}')
    text = text.replace(old, new)
lines = text.splitlines()
profile_flags = ('-fprofile-instr-generate', '-fcoverage-mapping')
for flag in profile_flags:
    if sum(line.lstrip().startswith(flag) for line in lines) != 2:
        raise SystemExit(f'389 DS profile flag context changed: {flag}')
lines = [line for line in lines
         if not any(line.lstrip().startswith(flag) for flag in profile_flags)]
for i, line in enumerate(lines):
    if line.startswith('FUZZER_NO_MAIN :='):
        lines[i] = f'FUZZER_NO_MAIN := {sys.argv[2]}'
        break
else:
    raise SystemExit('389 DS runner link context missing')
makefile.write_text('\n'.join(lines) + '\n')
for path in (makefile, configure):
    text = path.read_text()
    path.write_text(text.replace('-fsanitize=fuzzer-no-link,address,undefined',
                                 '-fsanitize=address,undefined'))
PY

export CFLAGS='-g -O0 -fno-omit-frame-pointer -fsanitize=address,undefined -fsanitize-recover=all -fsanitize-coverage=inline-8bit-counters,pc-table,trace-cmp'
export CXXFLAGS="$CFLAGS"
export ASAN_OPTIONS=detect_leaks=0:halt_on_error=0:abort_on_error=0
export UBSAN_OPTIONS=halt_on_error=0:abort_on_error=0:print_stacktrace=1
export LSAN_OPTIONS=detect_leaks=0
export PATH="$HOME/.cargo/bin:$PATH"
(cd "$source_root" && ./autogen.sh) > "$here/build/autogen.log" 2>&1
(cd "$object_root" && "$source_root/configure" --enable-asan --enable-ubsan \
    --enable-clang --enable-debug --with-openldap \
    --disable-dependency-tracking --with-localrundir="$runtime/run" \
    --exec-prefix="$runtime" --prefix="$runtime") \
    > "$here/build/configure.log" 2>&1
make -C "$object_root" -j "$jobs" > "$here/build/make.log" 2>&1
make -C "$object_root" -j1 install > "$here/build/install.log" 2>&1

"$CXX" -g -O1 -fsanitize=address,undefined -fsanitize-recover=all \
    -I"$here" -I"$bridge" -x c "$here/driver.c" -x none \
    "$bridge/libcentipede_runner_static.a" -o "$runtime/ns-ds-centipede-driver" \
    -ldl -pthread
printf '%s\n' "389 DS server: $runtime/sbin/ns-slapd" \
    "Centipede driver: $runtime/ns-ds-centipede-driver"
