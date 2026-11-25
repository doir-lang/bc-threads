/// Pairs a value with the reader-writer lock protecting it so the value can only be accessed through RAII lock guards (`read` for shared `const` access, `write` for exclusive mutable access).
///
/// Works with any lock type satisfying `isLock`, such as `bc.spinlock.SpinLock` (default), `bc.spinlock.readerlock.ReaderLock`, or `bc.mutex.Mutex*`.
///
/// Examples:
/// ---
/// Monitor!int counter;
/// { auto writing = counter.write; writing.value += 1; }
/// { auto reading = counter.read; assert(reading.value == 1); }
/// ---
module bc.monitor;

static import bc.platform;
static import bc.spinlock;
static import fp.lifecycle;
static import fp.pointer;

@nogc nothrow:


// --- the lock concept --------------------------------------------------------

/// Evaluates to `true` if `L` provides the reader-writer lock interface required by `Monitor`.
/// The module declaring `L` (or its pointee type when `L` is a pointer) must define `@nogc nothrow` functions `lockForReading`, `unlockForReading`, `lockForWriting`, and `unlockForWriting`, plus `create()` if `L` is a pointer type.
/// Defining `tryLockForReading`, `tryLockForWriting`, and `free` enables `tryRead`, `tryWrite`, and automatic lock cleanup in `Monitor.finalize`.
///
/// Examples:
/// ---
/// static assert(isLock!(bc.spinlock.SpinLock));
/// static assert(isLock!(bc.mutex.Mutex*));
/// static assert(!isLock!(bc.mutex.Mutex));
/// static assert(!isLock!int);
/// ---
enum bool isLock(L) = __traits(compiles, lockScope!L) && createsLock!L && hasLockFunctions!L;


// --- types and layout --------------------------------------------------------

/// Wraps a value of type `T` together with a `Lock` (satisfying `isLock`) so callers must acquire a `ReadGuard` or `WriteGuard` to touch the data.
///
/// With value locks like `bc.spinlock.SpinLock`, `.init` is immediately usable (including in `__gshared` globals); pointer locks like `bc.mutex.Mutex*` must be initialized with `bc.monitor.create`.
/// Never copy a held monitor, and do not re-acquire the same monitor on a thread that already holds it.
///
/// Params:
///   T = Type of the guarded value.
///   Lock = Reader-writer lock type satisfying `isLock`.
///
/// Examples:
/// ---
/// __gshared Monitor!int shared_;
/// { auto writing = shared_.write; writing.value = 5; }
/// assert(shared_.read.value == 5);
/// ---
struct Monitor(T, Lock = bc.spinlock.SpinLock) {
	static assert(isLock!Lock, Lock.stringof ~ " is not a lock; see `isLock` for the functions its module must define");

	/// Reader-writer lock guarding `value`.
	Lock lock;
	/// Guarded value accessed through `ReadGuard` and `WriteGuard`.
	T value;

	/// Ends the value's lifetime and frees the lock if `Lock`'s scope defines `free`, leaving the monitor empty; libfp calls it when it ends a monitor's lifetime, as `fp.pointer.free` does.
	/// No thread may hold the monitor.
	///
	/// Examples:
	/// ---
	/// auto monitor = bc.monitor.create!(bc.mutex.Mutex*)(1);
	/// static import fp.pointer;
	/// fp.pointer.free(monitor); // calls `finalize`
	/// ---
	void finalize() {
		static if (__traits(compiles, lockScope!Lock.isLocked(lock))) assert(!lockScope!Lock.isLocked(lock), "ending a monitor while it is held");

		fp.lifecycle.endLifetime(value);
		static if (hasFree!Lock) lockScope!Lock.free(lock);
		lock = Lock.init;
	}
}

/// A shared hold on a monitor, released when the guard is destroyed, giving `const` access to its value.
/// An empty guard, from a failed `tryRead`, holds nothing and converts to `false`.
/// The `ref` that `value` returns must not outlive the guard, and a temporary guard, as in `monitor.read.value`, holds until the end of the whole expression.
///
/// Params:
///   T = Type of the guarded value.
///   Lock = Lock type of the guarded monitor.
///
/// Examples:
/// ---
/// Monitor!int monitor;
/// ReadGuard!(int, bc.spinlock.SpinLock) reading = monitor.read;
/// assert(reading);
/// assert(reading.value == 0);
/// ---
struct ReadGuard(T, Lock) {
	/// Pointer to the held monitor, or null if empty.
	Monitor!(T, Lock)* monitor = null;

	@disable this(this);

	/// Releases the shared hold on `monitor` if non-null.
	~this() {
		if (monitor !is null) {
			static if (__traits(compiles, lockScope!Lock.isLockedForReading(monitor.lock)))
				assert(lockScope!Lock.isLockedForReading(monitor.lock), "releasing a read guard without a read hold");
			lockScope!Lock.unlockForReading(monitor.lock);
		}
	}

	// wrapper: the guarded value, as the alias this target
	/// The guarded value, which a shared hold may only read.
	///
	/// Returns: Const reference to the guarded value.
	///
	/// Examples:
	/// ---
	/// Monitor!int monitor;
	/// assert(monitor.read.value == 0);
	/// ---
	@property ref const(T) value() const return {
		assert(monitor !is null, "reading through a guard that holds nothing");

		return monitor.value;
	}

	alias value this;

	/// Whether the guard holds the monitor.
	///
	/// Params:
	///   B = Boolean target type for conversion.
	///
	/// Returns: True if this guard holds a monitor, false if empty.
	///
	/// Examples:
	/// ---
	/// Monitor!int monitor;
	/// assert(monitor.read);
	/// ---
	bool opCast(B : bool)() const { return monitor !is null; }
}

/// The exclusive hold on a monitor, released when the guard is destroyed, giving mutable access to its value.
/// An empty guard, from a failed `tryWrite`, holds nothing and converts to `false`.
/// The `ref` that `value` returns must not outlive the guard, and a temporary guard, as in `monitor.write.value = 1`, holds until the end of the whole expression.
///
/// Params:
///   T = Type of the guarded value.
///   Lock = Lock type of the guarded monitor.
///
/// Examples:
/// ---
/// Monitor!int monitor;
/// WriteGuard!(int, bc.spinlock.SpinLock) writing = monitor.write;
/// writing.value = 3;
/// ---
struct WriteGuard(T, Lock) {
	/// Pointer to the held monitor, or null if empty.
	Monitor!(T, Lock)* monitor = null;

	@disable this(this);

	/// Releases the exclusive hold on `monitor` if non-null.
	~this() {
		if (monitor !is null) {
			static if (__traits(compiles, lockScope!Lock.isLockedForWriting(monitor.lock)))
				assert(lockScope!Lock.isLockedForWriting(monitor.lock), "releasing a write guard without a write hold");
			lockScope!Lock.unlockForWriting(monitor.lock);
		}
	}

	// wrapper: the guarded value, as the alias this target
	/// The guarded value, which the exclusive hold may change.
	///
	/// Returns: Mutable reference to the guarded value.
	///
	/// Examples:
	/// ---
	/// Monitor!int monitor;
	/// monitor.write.value = 2;
	/// assert(monitor.read.value == 2);
	/// ---
	@property ref T value() return {
		assert(monitor !is null, "writing through a guard that holds nothing");

		return monitor.value;
	}

	alias value this;

	/// Whether the guard holds the monitor.
	///
	/// Params:
	///   B = Boolean target type for conversion.
	///
	/// Returns: True if this guard holds a monitor, false if empty.
	///
	/// Examples:
	/// ---
	/// Monitor!int monitor;
	/// assert(monitor.write);
	/// ---
	bool opCast(B : bool)() const { return monitor !is null; }
}


// --- creation ----------------------------------------------------------------

/// Allocates a monitor holding `value`, which is moved in, under a lock from `Lock`'s `create`, or `Lock.init` if it has none.
/// Free it with `fp.pointer.free`, which ends the value's lifetime and frees the lock through `Monitor.finalize`, once no thread holds it.
///
/// Params:
///   Lock = Reader-writer lock type satisfying `isLock`.
///   T = Type of the initial value.
///   value = Initial value moved into the monitor.
///
/// Returns: Pointer to a new monitor, or null (having freed what it allocated and leaving `value` as it was) if allocation is refused or `Lock` is a pointer and its `create` returns null.
///
/// Examples:
/// ---
/// auto monitor = bc.monitor.create!(bc.mutex.Mutex*)(1);
/// assert(monitor !is null);
/// scope(exit) fp.pointer.free(monitor);
/// assert((*monitor).read.value == 1);
/// ---
Monitor!(T, Lock)* create(Lock = bc.spinlock.SpinLock, T)(T value) @trusted if (isLock!Lock) {
	alias monitorType = Monitor!(T, Lock);
	auto monitor = fp.pointer.allocate!monitorType(1);
	if (monitor is null) return null;
	// Copy `.init`'s bytes rather than assign it, which would run `T`'s destructor on the uninitialized block.
	auto blank = __traits(initSymbol, monitorType);
	auto raw = (cast(ubyte*) monitor)[0 .. monitorType.sizeof];
	if (blank.ptr is null) fp.lifecycle.fill(raw, cast(ubyte) 0);
	else fp.lifecycle.copy(raw, cast(const(ubyte)[]) blank[0 .. monitorType.sizeof]);

	static if (hasCreate!Lock) monitor.lock = lockScope!Lock.create();
	static if (is(Lock == P*, P)) {
		if (monitor.lock is null) {
			fp.pointer.free(monitor);
			return null;
		}
	}
	fp.lifecycle.moveInto(monitor.value, value);

	static if (__traits(compiles, lockScope!Lock.isLocked(monitor.lock))) assert(!lockScope!Lock.isLocked(monitor.lock), "new monitor is already held");
	return monitor;
}


// --- taking holds ------------------------------------------------------------

/// Waits until no writer holds `monitor`, then takes a shared hold on it, which the returned guard releases.
///
/// Params:
///   T = Type of the guarded value.
///   Lock = Lock type of `monitor`.
///   monitor = Monitor to lock for reading.
///
/// Returns: `ReadGuard` holding a shared lock on `monitor`.
///
/// Examples:
/// ---
/// Monitor!int monitor;
/// auto reading = monitor.read;
/// assert(reading.value == 0);
/// assert(!monitor.tryWrite);
/// ---
ReadGuard!(T, Lock) read(T, Lock)(return ref Monitor!(T, Lock) monitor) @trusted {
	static if (is(Lock == P*, P)) assert(monitor.lock !is null, "reading a monitor whose pointer lock was not created");

	lockScope!Lock.lockForReading(monitor.lock);

	static if (__traits(compiles, lockScope!Lock.isLockedForReading(monitor.lock))) assert(lockScope!Lock.isLockedForReading(monitor.lock), "read guard without a read hold");
	return ReadGuard!(T, Lock)(&monitor);
}

/// Takes a shared hold on `monitor` without waiting; returns an empty guard, taking nothing, if a writer holds it.
/// Defined only for a lock whose scope has `tryLockForReading`.
///
/// Params:
///   T = Type of the guarded value.
///   Lock = Lock type of `monitor`.
///   monitor = Monitor to try locking for reading.
///
/// Returns: `ReadGuard` holding a shared lock on `monitor`, or an empty guard if a writer holds it.
///
/// Examples:
/// ---
/// Monitor!int monitor;
/// if (auto reading = monitor.tryRead) assert(reading.value == 0);
/// else assert(false);
/// ---
ReadGuard!(T, Lock) tryRead(T, Lock)(return ref Monitor!(T, Lock) monitor) @trusted if (hasTryLocks!Lock) {
	static if (is(Lock == P*, P)) assert(monitor.lock !is null, "reading a monitor whose pointer lock was not created");

	if (!lockScope!Lock.tryLockForReading(monitor.lock)) return ReadGuard!(T, Lock).init;

	static if (__traits(compiles, lockScope!Lock.isLockedForReading(monitor.lock))) assert(lockScope!Lock.isLockedForReading(monitor.lock), "read guard without a read hold");
	return ReadGuard!(T, Lock)(&monitor);
}


/// Waits until nobody holds `monitor`, then takes the exclusive hold on it, which the returned guard releases.
///
/// Params:
///   T = Type of the guarded value.
///   Lock = Lock type of `monitor`.
///   monitor = Monitor to lock exclusively.
///
/// Returns: `WriteGuard` holding the exclusive lock on `monitor`.
///
/// Examples:
/// ---
/// Monitor!int monitor;
/// auto writing = monitor.write;
/// writing.value = 4;
/// assert(!monitor.tryRead);
/// ---
WriteGuard!(T, Lock) write(T, Lock)(return ref Monitor!(T, Lock) monitor) @trusted {
	static if (is(Lock == P*, P)) assert(monitor.lock !is null, "writing a monitor whose pointer lock was not created");

	lockScope!Lock.lockForWriting(monitor.lock);

	static if (__traits(compiles, lockScope!Lock.isLockedForWriting(monitor.lock))) assert(lockScope!Lock.isLockedForWriting(monitor.lock), "write guard without a write hold");
	return WriteGuard!(T, Lock)(&monitor);
}

/// Takes the exclusive hold on `monitor` without waiting; returns an empty guard, taking nothing, if anyone holds it.
/// Defined only for a lock whose scope has `tryLockForWriting`.
///
/// Params:
///   T = Type of the guarded value.
///   Lock = Lock type of `monitor`.
///   monitor = Monitor to try locking exclusively.
///
/// Returns: `WriteGuard` holding the exclusive lock on `monitor`, or an empty guard if anyone holds it.
///
/// Examples:
/// ---
/// Monitor!int monitor;
/// if (auto writing = monitor.tryWrite) writing.value = 1;
/// assert(monitor.read.value == 1);
/// ---
WriteGuard!(T, Lock) tryWrite(T, Lock)(return ref Monitor!(T, Lock) monitor) @trusted if (hasTryLocks!Lock) {
	static if (is(Lock == P*, P)) assert(monitor.lock !is null, "writing a monitor whose pointer lock was not created");

	if (!lockScope!Lock.tryLockForWriting(monitor.lock)) return WriteGuard!(T, Lock).init;

	static if (__traits(compiles, lockScope!Lock.isLockedForWriting(monitor.lock))) assert(lockScope!Lock.isLockedForWriting(monitor.lock), "write guard without a write hold");
	return WriteGuard!(T, Lock)(&monitor);
}


// --- helpers -----------------------------------------------------------------

// Where a lock's functions live: the scope declaring it, or its pointee for a pointer lock.
private template lockScope(L) {
	static if (is(L == P*, P)) alias lockScope = __traits(parent, P);
	else alias lockScope = __traits(parent, L);
}

private enum bool hasCreate(L) = __traits(compiles, lockScope!L.create());

// A lock with `create` must get itself from it; one without must be a value, since nothing would make a pointee.
private template createsLock(L) {
	static if (hasCreate!L) enum bool createsLock = is(typeof(lockScope!L.create()) == L);
	else enum bool createsLock = !is(L == P*, P);
}

private enum bool hasLockFunctions(L) = __traits(compiles, (ref L lock) @nogc nothrow {
	lockScope!L.lockForReading(lock);
	lockScope!L.unlockForReading(lock);
	lockScope!L.lockForWriting(lock);
	lockScope!L.unlockForWriting(lock);
});

private enum bool hasTryLocks(L) = __traits(compiles, (ref L lock) @nogc nothrow {
	bool reading = lockScope!L.tryLockForReading(lock);
	bool writing = lockScope!L.tryLockForWriting(lock);
});

private enum bool hasFree(L) = __traits(compiles, (ref L lock) @nogc nothrow { lockScope!L.free(lock); });


// --- tests -------------------------------------------------------------------

version(unittest) {
	// A lock with only the required functions, declared in a struct to show any scope serves, not only a module.
	private struct ToyLock {
		@nogc nothrow:
		static struct Lock { int readers = 0; bool writer = false; }

		static void lockForReading(ref Lock lock) {
			assert(!lock.writer, "no writer holds toy lock");

			++lock.readers;
		}

		static void unlockForReading(ref Lock lock) {
			assert(lock.readers > 0, "reader holds toy lock");

			--lock.readers;
		}

		static void lockForWriting(ref Lock lock) {
			assert(!lock.writer, "no writer holds toy lock");
			assert(lock.readers == 0, "no reader holds toy lock");

			lock.writer = true;
		}

		static void unlockForWriting(ref Lock lock) {
			assert(lock.writer, "writer holds toy lock");

			lock.writer = false;
		}
	}

	private struct Tracked {
		int* ends = null;
		~this() @nogc nothrow { if (ends !is null) ++*ends; }
	}

	private struct Finalized {
		int* ends = null;
		void finalize() @nogc nothrow {
			if (ends !is null) ++*ends;
			ends = null;
		}
	}

	private struct Pair { long first = 0, second = 0; }
}

@system unittest {
	static import bc.mutex;
	static assert(isLock!(bc.spinlock.SpinLock), "SpinLock is a lock");
	static assert(isLock!(bc.mutex.Mutex*), "Mutex* is a lock");
	static assert(isLock!(ToyLock.Lock), "ToyLock.Lock is a lock");
	static assert(!isLock!(bc.mutex.Mutex), "Mutex by value is not a lock");
	static assert(!isLock!int, "int is not a lock");
	static assert(!isLock!(int*), "int* is not a lock");
	static assert(hasTryLocks!(bc.spinlock.SpinLock), "SpinLock supports try-locks");
	static assert(hasTryLocks!(bc.mutex.Mutex*), "Mutex* supports try-locks");
	static assert(!hasTryLocks!(ToyLock.Lock), "ToyLock.Lock lacks try-locks");
	static assert(!hasFree!(bc.spinlock.SpinLock), "SpinLock has no free");
	static assert(hasFree!(bc.mutex.Mutex*), "Mutex* has free");
	static assert(!__traits(compiles, Monitor!(int, int)), "Monitor rejects non-lock");

	Monitor!(int, ToyLock.Lock) toy;
	toy.value = 0;
	{
		auto writing = toy.write;
		assert(toy.lock.writer, "write guard holds writer lock");
		writing.value = 7;
	}
	assert(!toy.lock.writer, "write guard released writer lock");
	{
		const reading = toy.read;
		const alsoReading = toy.read;
		assert(toy.lock.readers == 2, "two read guards hold two reader counts");
		assert(reading.value == 7, "first read guard sees written value");
		assert(alsoReading.value == 7, "second read guard sees written value");
		static assert(!__traits(compiles, reading.value = 1), "read guard forbids mutation");
	}
	assert(toy.lock.readers == 0, "read guards released reader counts");
	static assert(!__traits(compiles, toy.tryRead), "tryRead disabled without tryLockForReading");
	static assert(!__traits(compiles, toy.tryWrite), "tryWrite disabled without tryLockForWriting");

	// `double.init` is NaN, so `create` must copy `.init`'s bytes rather than zero the block.
	auto made = create!(ToyLock.Lock)(1.5);
	assert(made !is null, "heap monitor created");
	assert(made.lock.readers == 0, "new monitor has zero readers");
	assert(!made.lock.writer, "new monitor has no writer");
	assert((*made).read.value == 1.5, "new monitor holds initial value");
	fp.pointer.free(made);
}

@system unittest {
	static import bc.mutex;

	static void check(Lock)(ref Monitor!(Pair, Lock) monitor) {
		{
			auto writing = monitor.write;
			assert(writing, "write guard is non-empty");
			writing.value.first = 1;
			writing.value.second = 1;
			assert(!monitor.tryRead, "tryRead fails while write-held");
			assert(!monitor.tryWrite, "tryWrite fails while write-held");
		}
		{
			const reading = monitor.read;
			assert(reading.value.first == 1, "read guard sees first field");
			assert(reading.value.second == 1, "read guard sees second field");
			static assert(!__traits(compiles, reading.value.first = 2), "read guard value is const");
			assert(!monitor.tryWrite, "tryWrite fails while read-held");
		}
		if (auto writing = monitor.tryWrite) writing.value.first = 2;
		else assert(false, "tryWrite succeeds when unheld");
		if (const reading = monitor.tryRead) assert(reading.value.first == 2, "tryRead sees updated field");
		else assert(false, "tryRead succeeds when unheld");
		const ReadGuard!(Pair, Lock) empty;
		assert(!empty, "default ReadGuard is empty");
	}

	Monitor!Pair spin;
	check(spin);
	assert(!bc.spinlock.isLocked(spin.lock), "spinlock released after check");

	auto mutex = create!(bc.mutex.Mutex*)(Pair.init);
	assert(mutex !is null, "mutex monitor created");
	scope(exit) fp.pointer.free(mutex);
	check(*mutex);

	static if (bc.platform.threadingSupported) {
		static import bc.thread;
		import bc.thread : join;
		enum threads = 4, rounds = 10_000;

		static void bump(Lock)(Monitor!(Pair, Lock)* monitor) @nogc nothrow {
			foreach (i; 0 .. rounds) {
				auto writing = (*monitor).write;
				++writing.value.first;
				++writing.value.second;
			}
		}

		static void race(Lock)(ref Monitor!(Pair, Lock) monitor) {
			monitor.write.value = Pair.init;
			typeof(bc.thread.create(&bump!Lock, &monitor).get())[threads] handles;
			foreach (ref handle; handles) {
				const made = bc.thread.create(&bump!Lock, &monitor);
				assert(!made.isNull, "worker thread created");
				handle = made.get;
			}
			// A writer bumps `first` and `second` in one hold, so a reader never sees them apart.
			foreach (i; 0 .. rounds) {
				const reading = monitor.read;
				assert(reading.value.first == reading.value.second, "reader observes atomic pair update");
			}
			foreach (ref handle; handles) handle.join();
			assert(monitor.read.value.first == threads * rounds, "all increments recorded");
		}

		race(spin);
		race(*mutex);
	}
}

@system unittest {
	static import bc.mutex;

	int ends = 0;
	auto monitor = create(Tracked(&ends));
	assert(monitor !is null, "tracked monitor created");
	assert(ends == 0, "destructor has not run yet");
	fp.pointer.free(monitor);
	assert(ends == 1, "free ran value destructor once");
	assert(monitor is null, "free nulled pointer");
	{
		Monitor!Tracked byValue;
		byValue.write.value.ends = &ends;
	}
	assert(ends == 2, "scope exit ran by-value destructor");

	int finalized = 0;
	auto finalizing = create!(bc.mutex.Mutex*)(Finalized(&finalized));
	assert(finalizing !is null, "finalized monitor created");
	fp.pointer.free(finalizing);
	assert(finalized == 1, "free ran finalize hook once");

	static import fp.testing;
	const refusing = fp.testing.limitAllocations(0);
	immutable refusedSpinning = create(1) is null;
	fp.testing.restoreAllocator(refusing);
	assert(refusedSpinning, "a refused allocation rejects monitor creation");
	// The first fails the monitor, the second the mutex's allocation, the third (on pthreads) its initialization.
	static if (!bc.platform.threadingSupported) enum acquisitions = 2;
	else version(PthreadBackend) enum acquisitions = 3;
	else enum acquisitions = 2;
	debug foreach (budget; 0 .. acquisitions) {
		const previous = fp.testing.limitAllocations(budget);
		immutable refused = create!(bc.mutex.Mutex*)(1) is null;
		fp.testing.restoreAllocator(previous);
		assert(refused, "a spent budget rejects locked monitor creation");
	}
}
