# bc-threads

A `-betterC` concurrency library for D: fork-join thread pool, locks, channels, semaphores, stop-the-world gates, and a concurrent interner.

## Mental model and constraints

- **Portable backends with inline fallback:** Uses POSIX threads + unnamed semaphores on Linux and threaded WASI, POSIX threads + Mach semaphores on macOS, and Win32 threads + semaphores on Windows.
  On targets without OS threads (such as single-threaded WASI), `bc.threadpool` runs jobs inline and `bc.mutex` falls back to `bc.spinlock`, so callers do not need platform branches.
- **Qualified factories, UFCS on handles:** Keep types, constructors, and factories qualified (`bc.threadpool.create(4)`, `bc.semaphore.create()`), and use UFCS with selective function imports for operations on handles (`pool.submit(...)`, `pool.wait()`, `s.post()`).
- **Zero-init spinlocks:** `bc.spinlock`'s `.init` is unlocked, so `__gshared` spinlocks need no `create` or lazy initialization.
- **No self-waiting in pools:** A job running on a pool must never call `wait` on that same pool; see the DDoc in [source/bc/threadpool.d](source/bc/threadpool.d) for nested fork-join patterns.
- **LDC only:** Depends on [libfp](https://github.com/doir-lang/libfp), which rejects DMD at compile time (`dub.json` marks DMD unsupported).

## Quick start

```d
static import bc.platform;
static import bc.threadpool;
import bc.threadpool : submit, wait;
static import core.atomic;

void addOne(void* argument) @nogc nothrow {
	auto total = cast(shared int*) argument;
	core.atomic.atomicOp!"+="(*total, 1);
}

extern(C) int main() {
	auto pool = bc.threadpool.create(bc.platform.processorCount());
	if (pool is null) return 1;
	scope(exit) bc.threadpool.free(pool);

	shared int total = 0;
	bc.threadpool.Job[16] jobs;
	foreach (ref job; jobs) job = bc.threadpool.Job(&addOne, cast(void*) &total);
	if (!pool.submit(jobs[])) return 1;

	pool.wait();
	assert(core.atomic.atomicLoad(total) == 16);
	return 0;
}
```

## File map

Files are listed in recommended reading order: platform and OS primitives first, then locks, synchronization, higher-level concurrency structures, and the umbrella re-export.

### Library (`source/bc/`)

| Path | Module | Role |
| --- | --- | --- |
| [source/bc/platform.d](source/bc/platform.d) | `bc.platform` | Backend detection (`threadingSupported`, `backendSelection`), `processorCount`, and `asShared` atomic field view. |
| [source/bc/thread.d](source/bc/thread.d) | `bc.thread` | OS thread creation/joining, `yield`, `sleep`, and `monotonicNanoseconds`. |
| [source/bc/spinlock/package.d](source/bc/spinlock/package.d) | `bc.spinlock` | Zero-initialized reader-writer spinlock. |
| [source/bc/semaphore.d](source/bc/semaphore.d) | `bc.semaphore` | Counting semaphores (POSIX, Mach, Win32). |
| [source/bc/mutex.d](source/bc/mutex.d) | `bc.mutex` | Reader-writer mutex (falls back to `bc.spinlock` without OS locks). |
| [source/bc/spinlock/striped.d](source/bc/spinlock/striped.d) | `bc.spinlock.striped` | Cache-line-padded lock stripes indexed by key. |
| [source/bc/monitor.d](source/bc/monitor.d) | `bc.monitor` | Guards a value behind any `isLock` type, handing out `const` read holds and mutable write holds. |
| [source/bc/spinlock/readerlock.d](source/bc/spinlock/readerlock.d) | `bc.spinlock.readerlock` | Sharded reader-writer spinlock so concurrent readers avoid cache-line contention. |
| [source/bc/channel.d](source/bc/channel.d) | `bc.channel` | Thread-safe channels and single-threaded `LocalChannel` for coroutines. |
| [source/bc/threadpool.d](source/bc/threadpool.d) | `bc.threadpool` | Fork-join worker pool with a LIFO job stack. |
| [source/bc/gate.d](source/bc/gate.d) | `bc.gate` | Stop-the-world safepoint gate: many shared holders, one exclusive holder once others pause. |
| [source/bc/interner.d](source/bc/interner.d) | `bc.interner` | Concurrent sequence interner handing out dense ids with lock-free id-to-sequence reads. |
| [source/bc/package.d](source/bc/package.d) | `bc` | Public re-export of all `bc.*` concurrency modules. |

### Tests and tools

| Path | Role |
| --- | --- |
| [tests/runner.d](tests/runner.d) | `-betterC` unittest runner (add new modules with unittests here). |
| [tools/lint.py](tools/lint.py) | Enforces the rules in [AGENTS.md](AGENTS.md). |
| [tools/doctest.py](tools/doctest.py) | Compiles and runs every DDoc example and checks for missing docs. |
| [tools/coverage.py](tools/coverage.py) | Per-module line coverage for the host's compiled backend. |
| [tools/wasi.py](tools/wasi.py) | Builds and runs tests on `wasm32-wasi` (threaded or `--single-threaded`). |
| [tests/wasi/](tests/wasi/) | Browser and Node WASI worker harness. |

## Building and testing

Requires [dub](https://dub.pm) and LDC.

```sh
dub build --config=library --compiler=ldc2   # static library
dub test --compiler=ldc2                     # build and run unittests
python3 tools/doctest.py                     # compile and run all DDoc examples
python3 tools/lint.py                        # check AGENTS.md rules
python3 tools/coverage.py                    # host-backend coverage (-v for uncovered lines)
```

`dub test` runs [tests/runner.d](tests/runner.d) and logs each module and test index to unbuffered `stderr`, so deadlocks pinpoint the exact test.
Do not use `dub test -c <other-config>` under `-betterC`; build and run non-default configurations directly.

## WebAssembly

```sh
python3 tools/wasi.py --node                     # threaded wasm32-wasip1-threads under Node
python3 tools/wasi.py --node --single-threaded   # inline fallback without atomics
python3 tools/wasi.py --serve                    # threaded browser test runner
```

Threaded WASI builds require an LDC newer than 1.43 (with [ldc-developers/ldc#5268](https://github.com/ldc-developers/ldc/pull/5268) for per-thread TLS on wasm); set `DC` to a newer LDC or pass `--single-threaded`.
On first use, [tools/wasi.py](tools/wasi.py) downloads `wasi-sdk` into `bin/wasi-sdk` (override with `WASI_SYSROOT` and `WASI_BUILTINS`).
Note that `bc.platform.processorCount` always returns `1` on WASI.

## Dependency pinning

`dub.json` pins `libfp` by commit hash rather than branch name to work around dub's git branch bug ([dlang/dub#2697](https://github.com/dlang/dub/issues/2697), [dlang/dub#3047](https://github.com/dlang/dub/issues/3047)).
To check the latest `D` branch commit:

```sh
git ls-remote https://github.com/doir-lang/libfp.git refs/heads/D
```

## Contributing

Read [AGENTS.md](AGENTS.md) for code style, layering, and testing rules.
