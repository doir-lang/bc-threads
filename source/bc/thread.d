/// OS threads: pthreads on Linux, macOS and WASI, Win32 threads on Windows.
module bc.thread;

static import bc.platform;
public import bc.platform : threadingSupported;
static import core.stdc.stdlib;
debug static import fp.testing;
static import std.meta;
static import std.traits;
static import std.typecons;

@nogc nothrow:

mixin(bc.platform.backendSelection);

// `Posix`, not `PthreadBackend`: imports resolve before the mixin above declares it.
version(Posix) static import core.sys.posix.pthread;
version(Posix) static import core.sys.posix.time;
version(Windows) static import core.sys.windows.windows;


// --- scheduling and time -------------------------------------------------------

/// Yields the calling thread's remaining CPU time slice so other runnable threads can make progress (`sched_yield` on POSIX/WASI, `SwitchToThread` on Windows, or a no-op when threading is unsupported).
///
/// Examples:
/// ---
/// yield();
/// ---
void yield() @trusted {
	version(Posix) {
		static import core.sys.posix.sched;
		cast(void) core.sys.posix.sched.sched_yield();
	} else version(WASI) {
		static import core.sys.wasi.sched;
		cast(void) core.sys.wasi.sched.sched_yield();
	} else version(Windows) {
		static import core.sys.windows.winbase;
		cast(void) core.sys.windows.winbase.SwitchToThread();
	}
}

/// Suspends the calling thread until `monotonicNanoseconds` has advanced by at least `nanoseconds`, sleeping again for what remains when a signal interrupts it or the platform wakes it early, and falling back to yielding in a loop on platforms without an OS sleep.
/// Returns false only if an OS sleep call reports a failure other than an interruption.
///
/// NOTE: Windows rounds up to whole milliseconds.
///
/// Params:
///   nanoseconds = Minimum duration to sleep, in nanoseconds.
///
/// Returns: True if the sleep completed, false if the OS sleep reported an error.
///
/// Examples:
/// ---
/// immutable before = monotonicNanoseconds();
/// assert(sleep(1_000_000));
/// assert(monotonicNanoseconds() - before >= 1_000_000);
/// ---
bool sleep(ulong nanoseconds) @trusted {
	immutable start = monotonicNanoseconds();
	ulong elapsed = 0;
	// Bounded by the clock: each pass sleeps for what remains, and the clock only moves forward.
	while (elapsed < nanoseconds) {
		if (!sleepOnce(nanoseconds - elapsed)) return false;
		elapsed = monotonicNanoseconds() - start;
	}

	assert(elapsed >= nanoseconds, "the clock saw the whole duration pass");
	return true;
}

/// A point in wall-clock time since the Unix epoch (1970-01-01 00:00:00 UTC), split into whole seconds and sub-second nanoseconds.
struct WallTime {
	ulong seconds; /// Whole seconds since 1970-01-01 00:00:00 UTC.
	ulong nanoseconds; /// Sub-second nanoseconds, strictly below 1_000_000_000.
}

/// Returns the current wall-clock time since 1970-01-01 00:00:00 UTC (`CLOCK_REALTIME` on POSIX/WASI, `GetSystemTimeAsFileTime` on Windows).
/// Unlike `monotonicNanoseconds`, wall-clock time may step backwards if the system clock is adjusted.
///
/// Returns: Current UTC timestamp as `WallTime`.
///
/// Examples:
/// ---
/// immutable now = wallClock();
/// assert(now.nanoseconds < 1_000_000_000);
/// ---
WallTime wallClock() @trusted {
	version(Posix) {
		core.sys.posix.time.timespec now;
		version(OSX) immutable read = clock_gettime(darwinClockRealtime, &now);
		else immutable read = core.sys.posix.time.clock_gettime(core.sys.posix.time.CLOCK_REALTIME, &now);

		assert(read == 0, "no realtime clock");
		assert(now.tv_nsec >= 0, "wall-clock nanoseconds are non-negative");
		assert(now.tv_nsec < 1_000_000_000, "wall-clock nanoseconds below one second");
		immutable seconds = now.tv_sec >= 0 ? cast(ulong) now.tv_sec : 0;
		return WallTime(seconds, cast(ulong) now.tv_nsec);
	} else version(Windows) {
		static import core.sys.windows.winbase;
		static import core.sys.windows.windef;
		core.sys.windows.windef.FILETIME fileTime;
		core.sys.windows.winbase.GetSystemTimeAsFileTime(&fileTime);
		immutable ticks = (cast(ulong) fileTime.dwHighDateTime << 32) | cast(ulong) fileTime.dwLowDateTime;
		enum ulong windowsToUnixEpoch = 116_444_736_000_000_000UL;
		if (ticks <= windowsToUnixEpoch) return WallTime(0, 0);
		immutable unixTicks = ticks - windowsToUnixEpoch;
		return WallTime(unixTicks / 10_000_000, (unixTicks % 10_000_000) * 100);
	} else {
		static import core.stdc.time;
		immutable seconds = core.stdc.time.time(null);
		return WallTime(seconds > 0 ? cast(ulong) seconds : 0, 0);
	}
}

/// Returns a monotonic timestamp in nanoseconds from an arbitrary process-local epoch, suitable for measuring elapsed durations and deadlines (not wall-clock dates).
/// Falls back to CPU clock time on platforms without a monotonic clock.
///
/// Returns: Monotonic timestamp in nanoseconds.
///
/// Examples:
/// ---
/// immutable start = monotonicNanoseconds();
/// assert(monotonicNanoseconds() >= start);
/// ---
ulong monotonicNanoseconds() @trusted {
	version(Posix) {
		core.sys.posix.time.timespec now;
		version(OSX) immutable read = clock_gettime(darwinClockMonotonic, &now);
		else immutable read = core.sys.posix.time.clock_gettime(core.sys.posix.time.CLOCK_MONOTONIC, &now);

		assert(read == 0, "no monotonic clock");
		assert(now.tv_sec >= 0, "monotonic seconds are non-negative");
		assert(now.tv_nsec >= 0, "monotonic nanoseconds are non-negative");
		assert(now.tv_nsec < 1_000_000_000, "monotonic nanoseconds below one second");
		return cast(ulong) now.tv_sec * 1_000_000_000 + cast(ulong) now.tv_nsec;
	} else version(Windows) {
		static import core.sys.windows.winbase;
		static import core.sys.windows.winnt;
		core.sys.windows.winnt.LARGE_INTEGER counter, frequency;
		// Neither fails on Windows XP or later.
		cast(void) core.sys.windows.winbase.QueryPerformanceCounter(&counter);
		cast(void) core.sys.windows.winbase.QueryPerformanceFrequency(&frequency);
		assert(frequency.QuadPart > 0, "performance counter frequency is positive");
		assert(counter.QuadPart >= 0, "performance counter value is non-negative");
		immutable ticks = cast(ulong) counter.QuadPart;
		immutable freq = cast(ulong) frequency.QuadPart;
		return ticks / freq * 1_000_000_000 + (ticks % freq) * 1_000_000_000 / freq;
	} else {
		static import core.stdc.time;
		assert(core.stdc.time.CLOCKS_PER_SEC > 0, "CLOCKS_PER_SEC is positive");
		return cast(ulong) core.stdc.time.clock() * 1_000_000_000 / core.stdc.time.CLOCKS_PER_SEC;
	}
}


static if (threadingSupported) {

	/// The entry point `create` runs on a new thread: `extern(C)` returning `void*` with pthreads, `extern(Windows)` returning `DWORD` on Windows.
	version(PthreadBackend) alias ThreadFunction = extern(C) void* function(void*) @nogc nothrow;
	else version(Windows) {
		/// Ditto
		alias ThreadFunction = extern(Windows) core.sys.windows.windows.DWORD function(void*) @nogc nothrow;
	}

	/// A started thread, to be joined exactly once with `join`.
	///
	/// Examples:
	/// ---
	/// static void work() @nogc nothrow {}
	/// auto thread = bc.thread.create(&work);
	/// assert(!thread.isNull);
	/// Thread handle = thread.get;
	/// handle.join();
	/// ---
	version(PthreadBackend) struct Thread {
		/// Underlying pthread handle.
		core.sys.posix.pthread.pthread_t handle;
	} else version(Windows) {
		/// Ditto
		struct Thread {
			/// Underlying Windows thread handle.
			core.sys.windows.windows.HANDLE handle;
		}
	}


	/// Starts `entry(argument)` on a new thread.
	/// Several `bc` modules define `create`, so call it fully qualified, as `bc.thread.create`; after `import bc;` an unqualified call is ambiguous.
	///
	/// Params:
	///   entry = Thread entry function to invoke.
	///   argument = Untyped argument pointer passed to `entry`.
	///
	/// Returns: Started `Thread` handle, or an empty `Nullable` if the OS cannot start one.
	///
	/// Examples:
	/// ---
	/// version(Windows) static extern(Windows) uint entry(void* argument) @nogc nothrow { *cast(int*) argument = 1; return 0; }
	/// else static extern(C) void* entry(void* argument) @nogc nothrow { *cast(int*) argument = 1; return null; }
	///
	/// int ran = 0;
	/// auto thread = bc.thread.create(&entry, &ran);
	/// assert(!thread.isNull);
	/// thread.get.join();
	/// assert(ran == 1);
	/// ---
	std.typecons.Nullable!Thread create(ThreadFunction entry, void* argument) @trusted {
		assert(entry !is null, "thread entry function is non-null");

		debug if (fp.testing.acquisitionRefused()) return std.typecons.Nullable!Thread.init;
		Thread thread;
		version(PthreadBackend) {
			if (core.sys.posix.pthread.pthread_create(&thread.handle, null, entry, argument) != 0) return std.typecons.Nullable!Thread.init;
		} else version(Windows) {
			thread.handle = core.sys.windows.windows.CreateThread(null, 0, entry, argument, 0, null);
			if (thread.handle is null) return std.typecons.Nullable!Thread.init;
		}
		return std.typecons.Nullable!Thread(thread);
	}

	/// Starts `entry(arguments)` on a new thread, passing it a heap copy of `arguments` that the thread frees once `entry` returns.
	/// Several `bc` modules define `create`, so call it fully qualified, as `bc.thread.create`; after `import bc;` an unqualified call is ambiguous.
	///
	/// Params:
	///   F = Callable type for `entry`.
	///   Arguments = Argument types forwarded to `entry`.
	///   entry = Function to invoke on the new thread.
	///   arguments = Arguments copied to the heap for the new thread.
	///
	/// Returns: Started `Thread` handle, or an empty `Nullable` (having freed the copy) if allocation fails or the OS cannot start a thread.
	///
	/// Examples:
	/// ---
	/// static void add(int* sum, int left, int right) @nogc nothrow { *sum = left + right; }
	///
	/// int sum = 0;
	/// auto thread = bc.thread.create(&add, &sum, 3, 4);
	/// assert(!thread.isNull);
	/// thread.get.join();
	/// assert(sum == 7);
	/// ---
	std.typecons.Nullable!Thread create(F, Arguments...)(F entry, Arguments arguments) @trusted if (is(typeof(entry(arguments))) && !is(F == ThreadFunction)) {
		assert(entry !is null, "thread entry function is non-null");

		alias closureType = Closure!(F, Arguments);
		// The copy is malloc'd, not taken from `fp.pointer`, so the budget is charged by hand.
		debug if (fp.testing.acquisitionRefused()) return std.typecons.Nullable!Thread.init;
		auto closure = cast(closureType*) core.stdc.stdlib.malloc(closureType.sizeof);
		if (closure is null) return std.typecons.Nullable!Thread.init;
		*closure = closureType(entry, arguments);
		auto thread = create(&closureTrampoline!(F, Arguments), closure);
		if (thread.isNull) core.stdc.stdlib.free(closure);
		return thread;
	}


	/// Waits for `thread` to finish, then releases it.
	///
	/// Params:
	///   thread = Thread handle to join.
	///
	/// Examples:
	/// ---
	/// static void work() @nogc nothrow {}
	/// auto thread = bc.thread.create(&work);
	/// assert(!thread.isNull);
	/// thread.get.join();
	/// ---
	void join(ref Thread thread) @trusted {
		version(PthreadBackend) {
			immutable joined = core.sys.posix.pthread.pthread_join(thread.handle, null);
			assert(joined == 0, "thread already joined or detached, or this thread itself");
		} else version(Windows) {
			cast(void) core.sys.windows.windows.WaitForSingleObject(thread.handle, core.sys.windows.windows.INFINITE);
			cast(void) core.sys.windows.windows.CloseHandle(thread.handle);
		}
	}

	/// Lets `thread` run unjoined, releasing it when it finishes, for a thread nothing will wait for.
	/// Call this or `join` on a thread, once, not both.
	///
	/// Params:
	///   thread = Thread handle to detach.
	///
	/// Examples:
	/// ---
	/// static void work() @nogc nothrow {}
	/// auto thread = bc.thread.create(&work);
	/// assert(!thread.isNull);
	/// thread.get.detach();
	/// ---
	void detach(ref Thread thread) @trusted {
		version(PthreadBackend) {
			immutable detached = core.sys.posix.pthread.pthread_detach(thread.handle);
			assert(detached == 0, "thread already joined or detached");
		} else version(Windows) cast(void) core.sys.windows.windows.CloseHandle(thread.handle);
	}

}


// --- helpers -------------------------------------------------------------------

// druntime binds neither `clock_gettime` nor `CLOCK_MONOTONIC` on macOS, though libSystem has had both since 10.12.
version(OSX) {
	private extern(C) int clock_gettime(int clock, core.sys.posix.time.timespec* time);
	private enum int darwinClockRealtime = 0;
	private enum int darwinClockMonotonic = 6;
}

// Sleeps once for about `nanoseconds`, or yields without an OS sleep; false only on an OS sleep error other than `EINTR`.
private bool sleepOnce(ulong nanoseconds) @trusted {
	version(Posix) {
		static import core.stdc.errno;
		core.sys.posix.time.timespec request = {
			tv_sec: cast(typeof(core.sys.posix.time.timespec.tv_sec))(nanoseconds / 1_000_000_000),
			tv_nsec: cast(typeof(core.sys.posix.time.timespec.tv_nsec))(nanoseconds % 1_000_000_000),
		};
		assert(request.tv_nsec >= 0, "nanoseconds component is non-negative");
		assert(request.tv_nsec < 1_000_000_000, "nanoseconds component is below one second");

		if (core.sys.posix.time.nanosleep(&request, null) == 0) return true;
		return core.stdc.errno.errno == core.stdc.errno.EINTR;
	} else version(Windows) {
		static import core.sys.windows.winbase;
		// `Sleep` takes whole milliseconds, so round up rather than wake before the duration.
		immutable milliseconds = nanoseconds / 1_000_000 + (nanoseconds % 1_000_000 != 0);
		core.sys.windows.winbase.Sleep(milliseconds > uint.max - 1 ? uint.max - 1 : cast(uint) milliseconds);
		return true;
	} else {
		yield();
		return true;
	}
}

static if (threadingSupported) {
	// The C heap, not `fp.pointer`: its `allocator` is per thread, so the new thread could not free with the creator's.
	private struct Closure(F, Arguments...) {
		F entry;
		// Unqualified, since a `const` or `immutable` argument would make the closure impossible to assign into its heap copy.
		std.meta.staticMap!(std.traits.Unqual, Arguments) arguments;
	}

	version(PthreadBackend) {
		private extern(C) void* closureTrampoline(F, Arguments...)(void* argument) {
			assert(argument !is null, "closure pointer is non-null");

			auto closure = cast(Closure!(F, Arguments)*) argument;
			closure.entry(closure.arguments);
			core.stdc.stdlib.free(closure);
			return null;
		}
	} else version(Windows) {
		private extern(Windows) core.sys.windows.windows.DWORD closureTrampoline(F, Arguments...)(void* argument) {
			assert(argument !is null, "closure pointer is non-null");

			auto closure = cast(Closure!(F, Arguments)*) argument;
			closure.entry(closure.arguments);
			core.stdc.stdlib.free(closure);
			return 0;
		}
	}
}


// --- tests ---------------------------------------------------------------------

@system unittest {
	// Every sleep lasts its full duration by the monotonic clock, on every platform, WASI included, where the host may wake it early.
	foreach (attempt; 0 .. 20) {
		immutable before = monotonicNanoseconds();
		assert(sleep(2_000_000), "a short sleep completes");
		assert(monotonicNanoseconds() - before >= 2_000_000, "the sleep lasted its full duration");
	}
	assert(sleep(0), "a zero-length sleep returns at once");
}

@system unittest {
	// The monotonic clock never runs backwards, and the wall clock has valid sub-second nanoseconds.
	immutable nanoseconds = monotonicNanoseconds();
	assert(monotonicNanoseconds() >= nanoseconds, "monotonic clock does not go backwards");
	immutable wall = wallClock();
	assert(wall.nanoseconds < 1_000_000_000, "wall clock nanoseconds are strictly below one second");
	assert(wall.seconds >= 1_577_836_800, "wall clock reports a post-2020 Unix timestamp");

	static if (threadingSupported) {
		static void add(int* sum, int left, int right) @nogc nothrow { *sum = left + right; }

		int sum = 0;
		immutable three = 3;
		auto thread = create(&add, &sum, three, 4);
		assert(!thread.isNull, "closure thread created");
		thread.get.join();
		assert(sum == 7, "closure thread computed sum");

		// The first fails copying the arguments, the second starting the thread.
		debug foreach (budget; 0 .. 2) {
			const previous = fp.testing.limitAllocations(budget);
			immutable refused = create(&add, &sum, 1, 2).isNull;
			fp.testing.restoreAllocator(previous);
			assert(refused, "a spent budget rejects thread creation");
		}
		assert(sum == 7, "failed thread creation did not modify sum");

		// A budget on this thread does not reach the thread it starts.
		debug {
			static import bc.semaphore;
			static void acquire(bool* acquired) @nogc nothrow {
				auto semaphore = bc.semaphore.create();
				*acquired = semaphore !is null;
				bc.semaphore.free(semaphore);
			}
			bool acquired = false;
			const previous = fp.testing.limitAllocations(2);
			auto acquiring = create(&acquire, &acquired);
			immutable spent = fp.testing.acquisitionRefused();
			fp.testing.restoreAllocator(previous);
			assert(!acquiring.isNull, "the copy and the thread take the whole budget");
			acquiring.get.join();
			assert(acquired, "the started thread acquires outside the budget");
			assert(spent, "the budget is spent on this thread alone");
		}

		// A thread's own `fp.pointer.allocator` must free everything it allocated; the creator's stays untouched.
		static import core.atomic;
		static import fp.pointer;
		__gshared fp.pointer.Allocator underlying;
		static shared ptrdiff_t live = 0;
		static shared ptrdiff_t calls = 0;
		static void* counting(void* pointer, size_t size) @nogc nothrow {
			core.atomic.atomicOp!"+="(calls, 1);
			if (size == 0) core.atomic.atomicOp!"-="(live, 1);
			else if (pointer is null) core.atomic.atomicOp!"+="(live, 1);
			return underlying(pointer, size);
		}
		static void allocateAndFree(void*) @nogc nothrow {
			fp.pointer.allocator = &counting;
			int* pointer = fp.pointer.allocate!int(1);
			if (pointer !is null) fp.pointer.free(pointer);
		}
		underlying = fp.pointer.allocator;
		thread = create(&allocateAndFree, null);
		assert(!thread.isNull, "allocator test thread created");
		thread.get.join();
		assert(calls == 2, "child allocator saw one alloc and one free");
		assert(core.atomic.atomicLoad(live) == 0, "no leaked allocations in child");
		assert(fp.pointer.allocator is underlying, "parent allocator unchanged");

		// A detached thread runs to the end without anyone joining it.
		static shared bool finished = false;
		static void finish() @nogc nothrow { core.atomic.atomicStore(finished, true); }
		thread = create(&finish);
		assert(!thread.isNull, "detached thread created");
		thread.get.detach();
		while (!core.atomic.atomicLoad(finished)) bc.platform.nap(1);
	}
}

// WASI has no signals to interrupt a sleep.
version(WASI) {} else
version(Posix)
@system unittest {
	static import core.sys.posix.signal;
	static import core.sys.posix.sys.time;

	// druntime does not define `ITIMER_REAL` on macOS; `<sys/time.h>` has it as 0, like every other platform.
	version(OSX) enum itimerReal = 0;
	else enum itimerReal = core.sys.posix.sys.time.ITIMER_REAL;

	static extern(C) void onAlarm(int) @nogc nothrow {}

	// The handler only has to exist for the signal not to kill the process.
	core.sys.posix.signal.sigaction_t action, previous;
	assert(core.sys.posix.signal.sigemptyset(&action.sa_mask) == 0, "sigemptyset succeeds");
	action.sa_handler = &onAlarm;
	assert(core.sys.posix.signal.sigaction(core.sys.posix.signal.SIGALRM, &action, &previous) == 0, "installing SIGALRM handler succeeds");

	core.sys.posix.sys.time.itimerval timer;
	timer.it_value.tv_usec = 2_000;
	timer.it_interval.tv_usec = 2_000;
	assert(core.sys.posix.sys.time.setitimer(itimerReal, &timer, null) == 0, "arming interval timer succeeds");

	immutable start = monotonicNanoseconds();
	immutable finished = sleep(30_000_000);
	immutable elapsed = monotonicNanoseconds() - start;

	// Stop the timer and put the old handler back before asserting anything.
	core.sys.posix.sys.time.itimerval off;
	immutable stopped = core.sys.posix.sys.time.setitimer(itimerReal, &off, null) == 0;
	immutable restored = core.sys.posix.signal.sigaction(core.sys.posix.signal.SIGALRM, &previous, null) == 0;
	assert(stopped, "disarming interval timer succeeds");
	assert(restored, "restoring previous SIGALRM handler succeeds");

	assert(finished, "sleep completes across signal interruptions");
	// A loaded machine can only oversleep, never undersleep, so the bound is loose.
	assert(elapsed >= 25_000_000, "elapsed time meets minimum sleep duration");
	yield();
}
