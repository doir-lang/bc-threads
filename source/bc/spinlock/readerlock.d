/// Sharded reader-writer spinlock optimized for read-heavy data.
/// Each thread locks only its own cache-line-aligned shard when reading so readers do not contend on a shared cache line, while writers acquire all shards in order.
///
/// Satisfies `bc.monitor.isLock`, so it can be used directly with `bc.monitor.Monitor!(T, ReaderLock)`.
///
/// Examples:
/// ---
/// static import bc.monitor;
/// import bc.monitor : read, write;
/// bc.monitor.Monitor!(int, ReaderLock) monitor;
/// monitor.write.value = 3;
/// assert(monitor.read.value == 3);
/// ---
module bc.spinlock.readerlock;

static import bc.monitor;
static import bc.platform;
static import bc.spinlock;
static import core.atomic;

@nogc nothrow:


/// How many shards a `ReaderLock` has.
enum size_t readerShards = 16;

/// A reader-writer lock whose `.init` is unlocked.
/// A thread already holding it must not take it again.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// lock.lockForReading();
/// lock.unlockForReading();
/// ---
struct ReaderLock {
	/// Cache-line-aligned wrapper around one reader shard spinlock.
	static struct Shard {
		/// Spinlock for this shard.
		align(bc.platform.cacheLineBytes) bc.spinlock.SpinLock lock;
	}
	/// Per-shard spinlocks indexed by thread shard.
	Shard[readerShards] shards;
}


/// Spins until no writer holds `self`, then takes a shared hold on the calling thread's shard.
///
/// Params:
///   self = Reader lock to acquire for reading.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// lock.lockForReading();
/// assert(!lock.tryLockForWriting());
/// lock.unlockForReading();
/// ---
void lockForReading(ref ReaderLock self) {
	auto shard = &self.shardOf;
	bc.spinlock.lockForReading(*shard);

	assert(bc.spinlock.isLockedForReading(*shard), "shard is read-held");
}

/// Releases the calling thread's shared hold on `self`.
///
/// Params:
///   self = Reader lock whose shared hold to release.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// lock.lockForReading();
/// lock.unlockForReading();
/// assert(lock.tryLockForWriting());
/// lock.unlockForWriting();
/// ---
void unlockForReading(ref ReaderLock self) {
	auto shard = &self.shardOf;
	assert(bc.spinlock.isLockedForReading(*shard), "shard is read-held");

	bc.spinlock.unlockForReading(*shard);
}

/// Takes a shared hold on the calling thread's shard without waiting; returns false, taking nothing, if a writer holds `self`.
///
/// Params:
///   self = Reader lock to acquire for reading.
///
/// Returns: True if the shared hold was taken, false if a writer holds `self`.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// assert(lock.tryLockForReading());
/// lock.unlockForReading();
/// ---
bool tryLockForReading(ref ReaderLock self) {
	auto shard = &self.shardOf;
	immutable taken = bc.spinlock.tryLockForReading(*shard);

	assert(!taken || bc.spinlock.isLockedForReading(*shard), "acquired shard is read-held");
	return taken;
}


/// Spins until nobody holds `self`, then acquires every shard exclusively in order to prevent deadlocks between competing writers.
///
/// Params:
///   self = Reader lock to acquire exclusively.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// lock.lockForWriting();
/// assert(!lock.tryLockForReading());
/// lock.unlockForWriting();
/// ---
void lockForWriting(ref ReaderLock self) {
	foreach (ref shard; self.shards) bc.spinlock.lockForWriting(shard.lock);

	foreach (ref shard; self.shards) assert(bc.spinlock.isLockedForWriting(shard.lock), "every shard is write-held");
}

/// Releases the exclusive hold on `self`.
///
/// Params:
///   self = Reader lock whose exclusive hold to release.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// lock.lockForWriting();
/// lock.unlockForWriting();
/// assert(lock.tryLockForReading());
/// lock.unlockForReading();
/// ---
void unlockForWriting(ref ReaderLock self) {
	foreach (ref shard; self.shards) assert(bc.spinlock.isLockedForWriting(shard.lock), "every shard is write-held");

	foreach (ref shard; self.shards) bc.spinlock.unlockForWriting(shard.lock);
}

/// Takes every shard exclusively without waiting; returns false, taking nothing, if anyone holds `self`.
///
/// Params:
///   self = Reader lock to acquire exclusively.
///
/// Returns: True if every shard was taken exclusively, false otherwise.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// assert(lock.tryLockForWriting());
/// assert(!lock.tryLockForWriting());
/// lock.unlockForWriting();
/// ---
bool tryLockForWriting(ref ReaderLock self) {
	foreach (i, ref shard; self.shards) {
		if (!bc.spinlock.tryLockForWriting(shard.lock)) {
			foreach (ref taken; self.shards[0 .. i]) bc.spinlock.unlockForWriting(taken.lock);
			return false;
		}
	}

	foreach (ref shard; self.shards) assert(bc.spinlock.isLockedForWriting(shard.lock), "every shard is write-held");
	return true;
}


/// Whether any shard of `self` is held by a reader or writer.
///
/// Params:
///   self = Reader lock to inspect.
///
/// Returns: True if any shard is locked for reading or writing.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// assert(!lock.isLocked);
/// lock.lockForReading();
/// assert(lock.isLocked);
/// lock.unlockForReading();
/// ---
bool isLocked(ref const ReaderLock self) @trusted {
	foreach (ref shard; self.shards)
		if (bc.spinlock.isLocked(shard.lock)) return true;
	return false;
}

/// Whether any shard of `self` is held by a writer.
///
/// Params:
///   self = Reader lock to inspect.
///
/// Returns: True if a writer holds or is acquiring `self`.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// lock.lockForWriting();
/// assert(lock.isLockedForWriting);
/// assert(!lock.isLockedForReading);
/// lock.unlockForWriting();
/// ---
bool isLockedForWriting(ref const ReaderLock self) @trusted {
	foreach (ref shard; self.shards)
		if (bc.spinlock.isLockedForWriting(shard.lock)) return true;
	return false;
}

/// Whether any shard of `self` is held by a reader.
///
/// Params:
///   self = Reader lock to inspect.
///
/// Returns: True if at least one reader holds `self`.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// lock.lockForReading();
/// assert(lock.isLockedForReading);
/// assert(!lock.isLockedForWriting);
/// lock.unlockForReading();
/// ---
bool isLockedForReading(ref const ReaderLock self) @trusted {
	foreach (ref shard; self.shards)
		if (bc.spinlock.isLockedForReading(shard.lock)) return true;
	return false;
}

/// Whether every shard spinlock of `self` holds a valid state.
///
/// Params:
///   self = Reader lock to validate.
///
/// Returns: True if every shard satisfies `bc.spinlock.validateInvariants`.
///
/// Examples:
/// ---
/// ReaderLock lock;
/// assert(lock.validateInvariants);
/// ---
bool validateInvariants(ref const ReaderLock self) @trusted {
	foreach (ref shard; self.shards)
		if (!bc.spinlock.validateInvariants(shard.lock)) return false;
	return true;
}


// --- helpers -------------------------------------------------------------------

private shared size_t shardsGiven; // threads given a shard, round-robin
private enum size_t noShard = size_t.max;
private size_t ownShard = noShard; // module scope, so one per thread; the shard this thread reads under

private ref bc.spinlock.SpinLock shardOf(return ref ReaderLock self) {
	if (ownShard == noShard) ownShard = core.atomic.atomicOp!"+="(shardsGiven, 1) % readerShards;

	assert(ownShard < readerShards, "shard index within readerShards");
	return self.shards[ownShard].lock;
}


// --- tests ---------------------------------------------------------------------

@system unittest {
	static assert(bc.monitor.isLock!ReaderLock, "ReaderLock satisfies isLock");
	ReaderLock lock;
	lock.lockForReading();
	assert(!lock.tryLockForWriting(), "write try-lock fails while read-held");
	lock.unlockForReading();
	// Held on the last shard, a write hold fails after taking every other, and gives them back.
	bc.spinlock.lockForReading(lock.shards[$ - 1].lock);
	assert(!lock.tryLockForWriting(), "write try-lock fails when last shard is read-held");
	foreach (ref shard; lock.shards) assert(!bc.spinlock.isLockedForWriting(shard.lock), "failed write try-lock released earlier shards");
	bc.spinlock.unlockForReading(lock.shards[$ - 1].lock);
	assert(lock.tryLockForWriting(), "write try-lock succeeds when unheld");
	assert(!lock.tryLockForReading(), "read try-lock fails while write-held");
	assert(!lock.tryLockForWriting(), "second write try-lock fails while write-held");
	lock.unlockForWriting();
	lock.lockForWriting();
	lock.unlockForWriting();
	foreach (ref shard; lock.shards) assert(!bc.spinlock.isLocked(shard.lock), "all shards unlocked");
	assert(!lock.isLocked, "unheld lock reports unlocked");
	assert(!lock.isLockedForWriting, "unheld lock is not write-locked");
	assert(!lock.isLockedForReading, "unheld lock is not read-locked");
	assert(lock.validateInvariants, "an unheld lock is valid");

	static if (bc.platform.threadingSupported) {
		import bc.monitor : read, write;
		static import bc.thread;
		import bc.thread : join;
		enum threads = 4, rounds = 10_000;
		static struct Pair { long first, second; }
		static void bump(bc.monitor.Monitor!(Pair, ReaderLock)* monitor) @nogc nothrow {
			foreach (i; 0 .. rounds) {
				auto writing = (*monitor).write;
				++writing.value.first;
				++writing.value.second;
			}
		}
		bc.monitor.Monitor!(Pair, ReaderLock) monitor;
		typeof(bc.thread.create(&bump, &monitor).get())[threads] handles;
		foreach (ref handle; handles) {
			const made = bc.thread.create(&bump, &monitor);
			assert(!made.isNull, "writer thread created");
			handle = made.get;
		}
		// Each writer moves both halves in one hold, so a reader on any shard never sees them apart.
		foreach (i; 0 .. rounds) {
			const reading = monitor.read;
			assert(reading.value.first == reading.value.second, "reader observes atomic pair update");
		}
		foreach (ref handle; handles) handle.join();
		assert(monitor.read.value.first == threads * rounds, "all writer increments recorded");
	}
}
