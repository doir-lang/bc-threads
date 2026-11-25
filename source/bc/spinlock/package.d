/// Reader-writer spinlock that starts unlocked in its default `.init` state, so it needs no initialization and works directly in `__gshared` globals.
module bc.spinlock;

static import core.atomic;

@nogc nothrow:

/// Lightweight reader-writer spinlock suited for very short critical sections (use `bc.mutex` for longer waits so threads sleep instead of spinning).
/// Never copy a lock while it is held.
/// Waiting writers do not block incoming readers, so heavy continuous read traffic can starve writers.
///
/// Examples:
/// ---
/// SpinLock lock;
/// lock.lockForWriting();
/// assert(lock.isLockedForWriting);
/// lock.unlockForWriting();
/// ---
struct SpinLock {
	/// Lock state: 0 when free, reader count while read-held, -1 while write-held.
	shared int state = 0;
}


/// Takes a shared hold on `self` without waiting; returns false, taking nothing, if a writer holds it.
///
/// Params:
///   self = Spinlock to acquire for reading.
///
/// Returns: True if a shared hold was taken, false if a writer holds `self`.
///
/// Examples:
/// ---
/// SpinLock lock;
/// assert(lock.tryLockForReading());
/// assert(lock.tryLockForReading());
/// lock.unlockForReading();
/// lock.unlockForReading();
/// ---
bool tryLockForReading(ref SpinLock self) @trusted {
	int current = core.atomic.atomicLoad!(core.atomic.MemoryOrder.raw)(self.state);
	// A failed `cas` stores the value it found in `current`, so the loop retries against that.
	while (current >= 0) {
		assert(current < int.max, "more readers than the count holds");
		if (core.atomic.cas!(core.atomic.MemoryOrder.acq, core.atomic.MemoryOrder.raw)(&self.state, &current, current + 1)) return true;
	}

	assert(current == -1, "lock state is neither readers nor one writer");
	return false;
}

/// Spins until no writer holds `self`, then takes a shared hold on it.
///
/// Params:
///   self = Spinlock to lock for reading.
///
/// Examples:
/// ---
/// SpinLock lock;
/// lock.lockForReading();
/// assert(!lock.tryLockForWriting());
/// lock.unlockForReading();
/// ---
void lockForReading(ref SpinLock self) @trusted {
	// Spin on plain loads so waiters share the cache line, rather than each `cas` stealing it from the holder.
	while (!self.tryLockForReading())
		while (core.atomic.atomicLoad!(core.atomic.MemoryOrder.raw)(self.state) < 0) core.atomic.pause();

	assert(core.atomic.atomicLoad!(core.atomic.MemoryOrder.raw)(self.state) > 0, "read hold left the lock unheld");
}

/// Releases a shared hold on `self`, which must be read-held.
///
/// Params:
///   self = Spinlock whose shared hold to release.
///
/// Examples:
/// ---
/// SpinLock lock;
/// lock.lockForReading();
/// lock.unlockForReading();
/// assert(!lock.isLocked);
/// ---
void unlockForReading(ref SpinLock self) @trusted {
	immutable previous = core.atomic.atomicFetchSub!(core.atomic.MemoryOrder.rel)(self.state, 1);

	assert(previous > 0, "lock is not read-held");
}


/// Takes the exclusive hold on `self` without waiting; returns false, taking nothing, if anyone holds it.
///
/// Params:
///   self = Spinlock to acquire exclusively.
///
/// Returns: True if the exclusive hold was taken, false if anyone holds `self`.
///
/// Examples:
/// ---
/// SpinLock lock;
/// assert(lock.tryLockForWriting());
/// assert(!lock.tryLockForWriting());
/// lock.unlockForWriting();
/// ---
bool tryLockForWriting(ref SpinLock self) @trusted {
	immutable taken = core.atomic.cas!(core.atomic.MemoryOrder.acq, core.atomic.MemoryOrder.raw)(&self.state, 0, -1);

	assert(!taken || core.atomic.atomicLoad!(core.atomic.MemoryOrder.raw)(self.state) == -1, "write hold left the lock unheld");
	return taken;
}

/// Spins until nobody holds `self`, then takes the exclusive hold on it.
/// Not reentrant: a thread already holding `self` spins forever.
///
/// Params:
///   self = Spinlock to lock exclusively.
///
/// Examples:
/// ---
/// SpinLock lock;
/// lock.lockForWriting();
/// assert(!lock.tryLockForReading());
/// lock.unlockForWriting();
/// ---
void lockForWriting(ref SpinLock self) @trusted {
	while (!self.tryLockForWriting())
		while (core.atomic.atomicLoad!(core.atomic.MemoryOrder.raw)(self.state) != 0) core.atomic.pause();

	assert(core.atomic.atomicLoad!(core.atomic.MemoryOrder.raw)(self.state) == -1, "write hold left the lock unheld");
}

/// Releases the exclusive hold on `self`, which must be write-held.
///
/// Params:
///   self = Spinlock whose exclusive hold to release.
///
/// Examples:
/// ---
/// SpinLock lock;
/// lock.lockForWriting();
/// lock.unlockForWriting();
/// assert(!lock.isLocked);
/// ---
void unlockForWriting(ref SpinLock self) @trusted {
	assert(core.atomic.atomicLoad!(core.atomic.MemoryOrder.raw)(self.state) == -1, "lock is not write-held");

	core.atomic.atomicStore!(core.atomic.MemoryOrder.rel)(self.state, 0);
}


/// Whether readers or a writer hold `self`.
///
/// Params:
///   self = Spinlock to inspect.
///
/// Returns: True if any reader or writer holds `self`.
///
/// Examples:
/// ---
/// SpinLock lock;
/// assert(!lock.isLocked);
/// lock.lockForReading();
/// assert(lock.isLocked);
/// lock.unlockForReading();
/// ---
bool isLocked(ref const SpinLock self) @trusted {
	immutable state = core.atomic.atomicLoad(self.state);

	assert(state >= -1, "corrupted lock state");
	return state != 0;
}

/// Whether a writer holds `self`.
///
/// Params:
///   self = Spinlock to inspect.
///
/// Returns: True if a writer holds `self`.
///
/// Examples:
/// ---
/// SpinLock lock;
/// lock.lockForWriting();
/// assert(lock.isLockedForWriting);
/// lock.unlockForWriting();
/// ---
bool isLockedForWriting(ref const SpinLock self) @trusted {
	immutable state = core.atomic.atomicLoad(self.state);

	assert(state >= -1, "corrupted lock state");
	return state < 0;
}

/// Whether readers hold `self`.
///
/// Params:
///   self = Spinlock to inspect.
///
/// Returns: True if one or more readers hold `self`.
///
/// Examples:
/// ---
/// SpinLock lock;
/// lock.lockForReading();
/// assert(lock.isLockedForReading);
/// lock.unlockForReading();
/// ---
bool isLockedForReading(ref const SpinLock self) @trusted {
	immutable state = core.atomic.atomicLoad(self.state);

	assert(state >= -1, "corrupted lock state");
	return state > 0;
}

/// Whether `self` holds a valid lock state (`-1` for write-held, `0` for unlocked, or a positive reader count).
///
/// Params:
///   self = Spinlock to validate.
///
/// Returns: True if `self.state >= -1`.
///
/// Examples:
/// ---
/// SpinLock lock;
/// assert(lock.validateInvariants);
/// ---
bool validateInvariants(ref const SpinLock self) @trusted {
	return core.atomic.atomicLoad(self.state) >= -1;
}


// --- tests ---------------------------------------------------------------------

@system unittest {
	SpinLock lock;
	assert(!lock.isLocked, "fresh spinlock is unlocked");
	assert(lock.tryLockForReading(), "first read try-lock succeeds");
	lock.lockForReading();
	assert(lock.isLocked, "read-held lock reports locked");
	assert(lock.isLockedForReading, "read-held lock reports read-locked");
	assert(!lock.isLockedForWriting, "read-held lock is not write-locked");
	assert(!lock.tryLockForWriting(), "write try-lock fails while read-held");
	lock.unlockForReading();
	lock.unlockForReading();
	assert(!lock.isLocked, "lock is free after releasing both readers");

	lock.lockForWriting();
	assert(lock.isLockedForWriting, "write-held lock reports write-locked");
	assert(!lock.isLockedForReading, "write-held lock is not read-locked");
	assert(!lock.tryLockForReading(), "read try-lock fails while write-held");
	assert(!lock.tryLockForWriting(), "write try-lock fails while write-held");
	lock.unlockForWriting();

	static import bc.platform;
	static if (bc.platform.threadingSupported) {
		static import bc.thread;
		import bc.thread : join;
		enum Hold { reading, writing }
		static void takeAndRelease(SpinLock* lock, Hold hold) @nogc nothrow {
			if (hold == Hold.writing) {
				(*lock).lockForWriting();
				(*lock).unlockForWriting();
			} else {
				(*lock).lockForReading();
				(*lock).unlockForReading();
			}
		}

		// Another thread takes `lock` the other way while this one holds it, so must spin until the release.
		static immutable Hold[2] contending = [Hold.reading, Hold.writing];
		foreach (hold; contending) {
			if (hold == Hold.writing) lock.lockForReading();
			else lock.lockForWriting();
			auto contender = bc.thread.create(&takeAndRelease, &lock, hold);
			assert(!contender.isNull, "contender thread created");
			// Nothing shows when the thread starts spinning; one that starts late still passes.
			bc.platform.nap(10);
			if (hold == Hold.writing) lock.unlockForReading();
			else lock.unlockForWriting();
			contender.get.join();
		}
	}
	assert(!lock.isLocked, "spinlock is unlocked at end of test");
}
