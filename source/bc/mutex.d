/// Reader-writer locks that sleep while they wait: pthread rwlocks on Linux, macOS and WASI, slim reader/writer locks on Windows, and `bc.spinlock` where there are no OS locks.
module bc.mutex;

static import bc.platform;
static import fp.pointer;
debug static import fp.testing;

@nogc nothrow:

mixin(bc.platform.backendSelection);

// `Posix`, not `PthreadBackend`: imports resolve before the mixin above declares it.
version(Posix) static import core.sys.posix.pthread;
else version(Windows) static import core.sys.windows.windows;


static if (bc.platform.threadingSupported) {

	/// Heap-allocated reader-writer lock managed through the pointer returned by `create`.
	/// Always pass by pointer rather than copying or moving, because OS rwlocks (notably on macOS) are bound to their memory address.
	///
	/// Examples:
	/// ---
	/// Mutex* mutex = bc.mutex.create();
	/// assert(mutex !is null);
	/// scope(exit) free(mutex);
	/// mutex.lockForWriting();
	/// mutex.unlockForWriting();
	/// ---
	version(PthreadBackend) struct Mutex {
		/// Underlying pthread reader-writer lock handle.
		core.sys.posix.pthread.pthread_rwlock_t handle;
	} else version(Windows) {
		/// Ditto
		struct Mutex {
			/// Underlying Windows slim reader-writer lock handle.
			SRWLOCK handle;
		}
	}


	/// Allocates an unlocked mutex.
	/// Several `bc` modules define `create`, so call it fully qualified, as `bc.mutex.create`; after `import bc;` an unqualified call is ambiguous.
	///
	/// Returns: Pointer to a new unlocked mutex, or null (having freed what it allocated) if allocation or initialization fails.
	///
	/// Examples:
	/// ---
	/// Mutex* mutex = bc.mutex.create();
	/// assert(mutex !is null);
	/// scope(exit) free(mutex);
	/// ---
	Mutex* create() @trusted {
		auto mutex = fp.pointer.allocate!Mutex(1);
		if (mutex is null) return null;
		*mutex = Mutex.init;
		version(PthreadBackend) {
			bool failed = false;
			debug failed = fp.testing.acquisitionRefused();
			if (failed || core.sys.posix.pthread.pthread_rwlock_init(&mutex.handle, null) != 0) {
				fp.pointer.free(mutex);
				return null;
			}
		} else version(Windows) InitializeSRWLock(&mutex.handle);

		version(assert) {
			immutable unheld = mutex.tryLockForWriting();
			if (unheld) mutex.unlockForWriting();
			assert(unheld, "new mutex is already held");
		}
		return mutex;
	}

	/// Destroys and frees `mutex`, which no thread may hold; does nothing if `mutex` is null.
	/// Freeing `mutex` twice is undefined.
	///
	/// Params:
	///   mutex = Mutex to destroy and free, or null.
	///
	/// Examples:
	/// ---
	/// free(bc.mutex.create());
	/// free(null);
	/// ---
	void free(Mutex* mutex) @trusted {
		if (mutex is null) return;
		version(PthreadBackend) {
			immutable destroyed = core.sys.posix.pthread.pthread_rwlock_destroy(&mutex.handle);
			assert(destroyed == 0, "destroying a mutex that is held");
		}
		fp.pointer.free(mutex);
	}


	/// Takes a shared hold on `mutex` without waiting; returns false, taking nothing, if a writer holds it.
	///
	/// Params:
	///   mutex = Mutex to acquire for reading.
	///
	/// Returns: True if the shared hold was taken, false if a writer holds `mutex`.
	///
	/// Examples:
	/// ---
	/// Mutex* mutex = bc.mutex.create();
	/// assert(mutex !is null);
	/// scope(exit) free(mutex);
	/// assert(mutex.tryLockForReading());
	/// mutex.unlockForReading();
	/// ---
	bool tryLockForReading(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		version(PthreadBackend) return core.sys.posix.pthread.pthread_rwlock_tryrdlock(&mutex.handle) == 0;
		else version(Windows) return TryAcquireSRWLockShared(&mutex.handle) != 0;
	}

	/// Waits until no writer holds `mutex`, then takes a shared hold on it.
	/// The calling thread must not already hold `mutex`: Windows forbids a second shared hold, and a writer-preferring rwlock deadlocks on one.
	///
	/// Params:
	///   mutex = Mutex to lock for reading.
	///
	/// Examples:
	/// ---
	/// Mutex* mutex = bc.mutex.create();
	/// assert(mutex !is null);
	/// scope(exit) free(mutex);
	/// mutex.lockForReading();
	/// mutex.unlockForReading();
	/// ---
	void lockForReading(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		version(PthreadBackend) {
			immutable result = core.sys.posix.pthread.pthread_rwlock_rdlock(&mutex.handle);
			assert(result == 0, "read hold the thread may not take, as one it already has");
		} else version(Windows) AcquireSRWLockShared(&mutex.handle);
	}

	/// Releases a shared hold on `mutex` that the calling thread took.
	///
	/// Params:
	///   mutex = Mutex whose shared hold to release.
	///
	/// Examples:
	/// ---
	/// Mutex* mutex = bc.mutex.create();
	/// assert(mutex !is null);
	/// scope(exit) free(mutex);
	/// mutex.lockForReading();
	/// mutex.unlockForReading();
	/// assert(mutex.tryLockForWriting());
	/// mutex.unlockForWriting();
	/// ---
	void unlockForReading(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		version(PthreadBackend) {
			immutable result = core.sys.posix.pthread.pthread_rwlock_unlock(&mutex.handle);
			assert(result == 0, "unlocking a lock this thread does not hold");
		} else version(Windows) ReleaseSRWLockShared(&mutex.handle);
	}


	/// Takes the exclusive hold on `mutex` without waiting; returns false, taking nothing, if anyone holds it.
	///
	/// Params:
	///   mutex = Mutex to acquire exclusively.
	///
	/// Returns: True if the exclusive hold was taken, false if anyone holds `mutex`.
	///
	/// Examples:
	/// ---
	/// Mutex* mutex = bc.mutex.create();
	/// assert(mutex !is null);
	/// scope(exit) free(mutex);
	/// assert(mutex.tryLockForWriting());
	/// assert(!mutex.tryLockForReading());
	/// mutex.unlockForWriting();
	/// ---
	bool tryLockForWriting(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		version(PthreadBackend) return core.sys.posix.pthread.pthread_rwlock_trywrlock(&mutex.handle) == 0;
		else version(Windows) return TryAcquireSRWLockExclusive(&mutex.handle) != 0;
	}

	/// Waits until nobody holds `mutex`, then takes the exclusive hold on it.
	/// The calling thread must not already hold `mutex`.
	///
	/// Params:
	///   mutex = Mutex to lock exclusively.
	///
	/// Examples:
	/// ---
	/// Mutex* mutex = bc.mutex.create();
	/// assert(mutex !is null);
	/// scope(exit) free(mutex);
	/// mutex.lockForWriting();
	/// mutex.unlockForWriting();
	/// ---
	void lockForWriting(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		version(PthreadBackend) {
			immutable result = core.sys.posix.pthread.pthread_rwlock_wrlock(&mutex.handle);
			assert(result == 0, "write hold the thread may not take, as one it already has");
		} else version(Windows) AcquireSRWLockExclusive(&mutex.handle);
	}

	/// Releases the exclusive hold on `mutex` that the calling thread took.
	///
	/// Params:
	///   mutex = Mutex whose exclusive hold to release.
	///
	/// Examples:
	/// ---
	/// Mutex* mutex = bc.mutex.create();
	/// assert(mutex !is null);
	/// scope(exit) free(mutex);
	/// mutex.lockForWriting();
	/// mutex.unlockForWriting();
	/// assert(mutex.tryLockForReading());
	/// mutex.unlockForReading();
	/// ---
	void unlockForWriting(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		version(PthreadBackend) {
			immutable result = core.sys.posix.pthread.pthread_rwlock_unlock(&mutex.handle);
			assert(result == 0, "unlocking a lock this thread does not hold");
		} else version(Windows) ReleaseSRWLockExclusive(&mutex.handle);
	}

} else {

	static import bc.spinlock;

	// A struct of its own, not an alias of `SpinLock`, so `bc.monitor` finds this module's functions for a `Mutex*`.
	/// Ditto
	struct Mutex {
		/// Underlying spinlock for targets without OS locks.
		bc.spinlock.SpinLock lock;
	}


	/// Ditto
	Mutex* create() @trusted {
		auto mutex = fp.pointer.allocate!Mutex(1);
		if (mutex is null) return null;
		*mutex = Mutex.init;

		assert(!bc.spinlock.isLocked(mutex.lock), "new mutex is already held");
		return mutex;
	}

	/// Ditto
	void free(Mutex* mutex) @trusted {
		assert(mutex is null || !bc.spinlock.isLocked(mutex.lock), "freeing a mutex that is held");

		fp.pointer.free(mutex);
	}


	/// Ditto
	bool tryLockForReading(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		immutable taken = bc.spinlock.tryLockForReading(mutex.lock);

		assert(!taken || bc.spinlock.isLockedForReading(mutex.lock), "acquired read lock is read-held");
		return taken;
	}

	/// Ditto
	void lockForReading(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		bc.spinlock.lockForReading(mutex.lock);

		assert(bc.spinlock.isLockedForReading(mutex.lock), "lock is read-held");
	}

	/// Ditto
	void unlockForReading(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");
		assert(bc.spinlock.isLockedForReading(mutex.lock), "lock is read-held");

		bc.spinlock.unlockForReading(mutex.lock);
	}


	/// Ditto
	bool tryLockForWriting(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		immutable taken = bc.spinlock.tryLockForWriting(mutex.lock);

		assert(!taken || bc.spinlock.isLockedForWriting(mutex.lock), "acquired write lock is write-held");
		return taken;
	}

	/// Ditto
	void lockForWriting(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");

		bc.spinlock.lockForWriting(mutex.lock);

		assert(bc.spinlock.isLockedForWriting(mutex.lock), "lock is write-held");
	}

	/// Ditto
	void unlockForWriting(Mutex* mutex) @trusted {
		assert(mutex !is null, "mutex is non-null");
		assert(bc.spinlock.isLockedForWriting(mutex.lock), "lock is write-held");

		bc.spinlock.unlockForWriting(mutex.lock);
	}

}


// --- helpers -------------------------------------------------------------------

version(Windows) {
	// druntime does not bind the slim reader/writer lock API, so declare it from synchapi.h.
	private struct SRWLOCK { void* ptr = null; }
	extern(Windows) private {
		void InitializeSRWLock(SRWLOCK*);
		void AcquireSRWLockShared(SRWLOCK*);
		core.sys.windows.windows.BOOLEAN TryAcquireSRWLockShared(SRWLOCK*);
		void ReleaseSRWLockShared(SRWLOCK*);
		void AcquireSRWLockExclusive(SRWLOCK*);
		core.sys.windows.windows.BOOLEAN TryAcquireSRWLockExclusive(SRWLOCK*);
		void ReleaseSRWLockExclusive(SRWLOCK*);
	}
}


// --- tests ---------------------------------------------------------------------

@system unittest {
	auto mutex = create();
	assert(mutex !is null, "mutex created");
	scope(exit) free(mutex);

	mutex.lockForReading();
	static if (bc.platform.threadingSupported) {
		// Windows forbids taking a shared SRW lock twice on one thread, so a second thread takes the other hold.
		static import bc.thread;
		import bc.thread : join;
		static void tryRead(Mutex* mutex, bool* acquired) @nogc nothrow {
			*acquired = mutex.tryLockForReading();
			if (*acquired) mutex.unlockForReading();
		}
		bool acquired = false;
		auto reader = bc.thread.create(&tryRead, mutex, &acquired);
		assert(!reader.isNull, "reader thread created");
		reader.get.join();
		assert(acquired, "second thread acquires shared read hold");
	} else {
		assert(mutex.tryLockForReading(), "second shared read hold succeeds");
		mutex.unlockForReading();
	}
	assert(!mutex.tryLockForWriting(), "writer cannot acquire read-held mutex");
	mutex.unlockForReading();

	mutex.lockForWriting();
	assert(!mutex.tryLockForReading(), "reader cannot acquire write-held mutex");
	mutex.unlockForWriting();
	assert(mutex.tryLockForWriting(), "writer acquires unlocked mutex");
	mutex.unlockForWriting();

	free(null);
	// The first fails the allocation, the second (on pthreads) initializing the rwlock.
	static if (!bc.platform.threadingSupported) enum acquisitions = 1;
	else version(PthreadBackend) enum acquisitions = 2;
	else enum acquisitions = 1;
	debug foreach (budget; 0 .. acquisitions) {
		const previous = fp.testing.limitAllocations(budget);
		immutable refused = create() is null;
		fp.testing.restoreAllocator(previous);
		assert(refused, "a spent budget rejects mutex creation");
	}
}
