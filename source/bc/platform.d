/// Platform detection shared by every `bc` module.
module bc.platform;

version(linux) {
	static import core.sys.linux.sched;
	static import core.sys.posix.unistd;
} else version(OSX) {
	static import core.sys.darwin.sys.sysctl;
} else version(Windows) {
	static import core.sys.windows.windows;
}

@nogc nothrow:

/// Whether the target has OS threads, semaphores and locks.
/// Where it does not, pools run jobs inline and `bc.mutex` spins.
version(linux) enum bool threadingSupported = true;
else version(OSX) {
	/// Ditto
	enum bool threadingSupported = true;
} else version(Windows) {
	/// Ditto
	enum bool threadingSupported = true;
} else version(WASI) {
	// wasm has threads only when built with shared memory and atomics, as for `wasm32-wasip1-threads`.
	/// Ditto
	enum bool threadingSupported = __traits(targetHasFeature, "atomics");
} else {
	/// Ditto
	enum bool threadingSupported = false;
}

/// Padding size in bytes that keeps independent atomic variables on separate CPU cache lines (64 bytes on x86-64 and ARM).
enum size_t cacheLineBytes = 64;

/// Mixin string that defines `version(PthreadBackend)` on Linux, macOS, and WASI.
/// Because D version identifiers are module-local, each module that branches on `PthreadBackend` mixes this in.
enum string backendSelection = q{
	version(linux) version = PthreadBackend;
	else version(OSX) version = PthreadBackend;
	else version(WASI) version = PthreadBackend;
};


/// The number of logical processors this process may run on (on Linux, those its CPU affinity allows), or 1 if the OS reports none or the platform has no threads.
///
/// Returns: Available logical processor count, always at least 1.
///
/// Examples:
/// ---
/// assert(processorCount() >= 1);
/// ---
size_t processorCount() @trusted {
	version(linux) {
		immutable allowed = allowedProcessorCount();
		return allowed > 0 ? allowed : onlineProcessorCount();
	} else version(OSX) {
		uint count;
		size_t size = count.sizeof;
		if (core.sys.darwin.sys.sysctl.sysctlbyname("hw.logicalcpu", &count, &size, null, 0) != 0) return 1;
		return count > 0 ? cast(size_t) count : 1;
	} else version(Windows) {
		core.sys.windows.windows.SYSTEM_INFO system;
		core.sys.windows.windows.GetSystemInfo(&system);
		return system.dwNumberOfProcessors > 0 ? cast(size_t) system.dwNumberOfProcessors : 1;
	} else
		return 1;
}


// --- atomics -------------------------------------------------------------------

// wrapper: names the shared view core.atomic needs of a field declared without `shared`
/// Returns a `shared` reference to `value` for use with `core.atomic` (`atomicLoad`, `atomicStore`, `atomicOp`, `cas`).
/// While other threads may access the field, all reads and writes must go through atomic operations rather than plain loads or stores.
/// A `const` field yields a `shared(const)` reference suitable for atomic loads.
///
/// Params:
///   T = Type of the field.
///   value = Field to view as `shared`.
///
/// Returns: Reference to `value` qualified as `shared(T)`.
///
/// Examples:
/// ---
/// static import core.atomic;
/// bool flag;
/// core.atomic.atomicStore(flag.asShared, true);
/// const bool* view = &flag;
/// assert(core.atomic.atomicLoad((*view).asShared));
/// ---
ref shared(T) asShared(T)(return ref T value) @trusted {
	return *cast(shared(T)*) &value;
}


// --- test support --------------------------------------------------------------

version(unittest) {
	version(Windows) static import core.sys.windows.winbase;
	else version(WASI) private extern(C) int usleep(uint);
	else static import core.sys.posix.unistd;

	/// Sleeps the calling thread for about `milliseconds` milliseconds, for tests that give another thread time to act.
	/// It exists only in unittest builds.
	package void nap(uint milliseconds) {
		version(Windows) core.sys.windows.winbase.Sleep(milliseconds);
		else version(WASI) cast(void) usleep(milliseconds * 1_000);
		else cast(void) core.sys.posix.unistd.usleep(milliseconds * 1_000);
	}
}


// --- helpers -------------------------------------------------------------------

// The processors this process may run on, or 0 if Linux cannot say, as on machines beyond `cpu_set_t`'s 1024 CPUs.
version(linux) private size_t allowedProcessorCount() @trusted {
	core.sys.linux.sched.cpu_set_t set;
	immutable queried = core.sys.linux.sched.sched_getaffinity(0, set.sizeof, &set) == 0;
	return queried ? cast(size_t) core.sys.linux.sched.CPU_COUNT(&set) : 0;
}

// Every online processor, for when Linux cannot say which this process may run on.
version(linux) private size_t onlineProcessorCount() @trusted {
	immutable online = core.sys.posix.unistd.sysconf(core.sys.posix.unistd._SC_NPROCESSORS_ONLN);
	assert(online != 0, "no processors online");

	return online > 0 ? cast(size_t) online : 1;
}


// --- tests ---------------------------------------------------------------------

@system unittest {
	assert(processorCount() >= 1, "at least one processor reported");
	version(linux) {
		// Pinned to one CPU it may run on, this thread must count only that one.
		core.sys.linux.sched.cpu_set_t original, pinned;
		assert(core.sys.linux.sched.sched_getaffinity(0, original.sizeof, &original) == 0, "sched_getaffinity succeeds");
		size_t cpu = 0;
		while (!core.sys.linux.sched.CPU_ISSET(cpu, &original)) cpu++;
		cast(void) core.sys.linux.sched.CPU_SET(cpu, &pinned);
		assert(core.sys.linux.sched.sched_setaffinity(0, pinned.sizeof, &pinned) == 0, "pinning to one CPU succeeds");
		immutable pinnedCount = processorCount();
		assert(core.sys.linux.sched.sched_setaffinity(0, original.sizeof, &original) == 0, "restoring original affinity succeeds");
		assert(pinnedCount == 1, "pinned thread sees one processor");
		assert(allowedProcessorCount() == processorCount(), "allowed count matches processorCount");
		assert(onlineProcessorCount() >= processorCount(), "online count is at least allowed count");
	}

	static import core.atomic;
	static struct Plain { ubyte small; ulong wide; void* pointer; }
	Plain plain;
	core.atomic.atomicStore(plain.small.asShared, cast(ubyte) 7);
	assert(core.atomic.cas(&plain.wide.asShared, 0UL, 9UL), "initial CAS succeeds");
	assert(plain.wide == 9, "wide field updated by CAS");
	assert(plain.small == 7, "small field preserved");
	int target;
	core.atomic.atomicStore(plain.pointer.asShared, cast(shared(void*)) &target);
	assert(plain.pointer is &target, "pointer field stored atomically");
	const Plain frozen = plain;
	assert(core.atomic.atomicLoad(frozen.wide.asShared) == 9, "const view loads wide field");
	nap(1);
}

debug @system unittest {
	failAfter(3);
	failAfter(0);
	assert(fp.pointer.allocate!int(1) is null, "armed failure rejects first allocation");
	int* p = fp.pointer.allocate!int(1);
	assert(p !is null, "allocation after failure succeeds");
	fp.pointer.free(p);

	failAfter(1);
	int* q = fp.pointer.allocate!int(1);
	assert(q !is null, "first allocation before armed failure succeeds");
	assert(simulatedFailure(), "second acquisition triggers simulated failure");
	assert(!simulatedFailure(), "simulated failure disarms after firing");
	fp.pointer.free(q);
}
