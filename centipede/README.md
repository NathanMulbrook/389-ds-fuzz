# 389 DS Centipede network pilot

This pilot builds 389 DS 3.3.1 with the original public and private patch sets,
then runs an external LDAP packet sender against a foreground server on IPv6
loopback port 5661. It preserves the leading bind, multipacket and
wait-for-response flags from the `multipacket` branch. Multipacket inputs have
up to 64 nonempty big-endian 16-bit length-prefixed messages; the single
packet lane sends its payload as raw bytes.

The source change is a connection worker hook before LDAP parsing and at
connection completion. The instance uses one operation worker so the same
thread prepares and finalizes coverage across a complete connection. The
server's C objects and plugins carry sanitizer coverage instrumentation. The
worker returns a native Centipede result over a shared control block, and
the sender submits it under the matching input ID. A validated LDAP bind
response proves readiness before fuzzing starts; the probe allows 150 seconds
for the instrumented server to initialize. C and Rust code use the same
inline counter coverage mode so their combined PC tables register correctly.
The pilot collects PC, counter and comparison feedback. Load tracing is left
off because its callback dominated execution in the database cache path.
The isolated instance disables host-memory cache autosizing and sets 16 MiB
entry and 32 MiB DN caches. This bounds the cache table scan on rollback for
small fuzz fixtures.
Feedback counters are process-wide, so background server work may contribute
to a connection's coverage window. Persistent searches hand work to an
asynchronous sender; a connection that cannot drain that work fails the input
and stops the pilot for replay.
At the first measured input,
the worker exports PC and DSO tables from the loaded server and plugins.

Build the pinned coverage bridge in the sibling `fuzzers` repository, then:

```sh
export CENTIPEDE_BRIDGE_RUNTIME=/path/to/fuzzers/tools/centipede/build/runtime
./centipede/build.sh
./centipede/setup.sh
DS389_CENTIPEDE_RUNS=64 ./centipede/run.sh
```

Set `LLVM_ROOT` to LLVM 23.1.1 if it is not under this repository's toolchain
directory. The build uses 389 DS source `59009c84`, public patches `8332d163`
and private patches `bd578ad1`. The build fetches these repositories if
needed; set `DS389_SOURCE_REPO`, `DS389_PATCH_REPO` and
`DS389_PRIVATE_REPO` to reuse existing checkouts. Access to the private patch
repository is required. The build reads patch files from those exact commits
through `git archive`. The legacy `main.c.patch` is omitted because the fuzzer
no longer runs inside the
server. The legacy `configure.ac.patch` has misordered hunks; explicit build
flags and the base configure logic supply the sanitizer settings instead.

The run uses one Centipede thread and eight inputs per batch by default;
`DS389_CENTIPEDE_BATCH_SIZE` changes the batch size for measurements, and
`DS389_CENTIPEDE_SEED` fixes the mutation seed. Existing corpus
files are read and retained through `--corpus_dir`; set
`DS389_CENTIPEDE_CORPUS` and `DS389_CENTIPEDE_WORKDIR` to move the data.
The launcher budgets up to 12 seconds per input and the full sum for a batch;
Centipede's default collective timeout is tuned for much faster targets and
can falsely mark a completed LDAP batch as failed.
Recoverable ASan and UBSan findings are written to per-process files under
`centipede/run/logs/` while fuzzing continues. The exact input bytes are
logged there for replay. A fatal server failure or missing worker result
stops the run. The launcher cleans up the server process group and shared
control object on exit.
On a fatal batch failure, the run stops and retains the suspect input and
exact testcase log for manual replay against a fresh server.
