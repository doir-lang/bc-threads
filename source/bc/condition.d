/// Exclusive locks and condition variables that sleep while waiting: pthread mutexes and condition variables on Linux, macOS and WASI, Win32 SRW locks and condition variables on Windows, and spinlock fallbacks where there are no OS threads.
///
/// Examples:
/// ---
/// Lock* lock = createLock();
/// Condition* condition = createCondition();
/// assert(lock !is null);
/// assert(condition !is null);
/// scope(exit) freeCondition(condition);
/// scope(exit) freeLock(lock);
/// lock.acquire();
/// condition.wakeOne();
/// lock.release();
/// ---
module bc.condition;

static import bc.platform;
static import fp.pointer;
debug static import fp.testing;

@nogc nothrow:

mixin(bc.platform.backendSelection);

version(Posix) static import core.sys.posix.pthread;
else version(Windows) static import core.sys.windows.windows;


static if (bc.platform.threadingSupported) {

	/// Heap-allocated exclusive lock managed through the pointer returned by `createLock`.
	/// Always pass by pointer rather than copying or moving, since OS locks may be pinned to their address.
	///
	/// Examples:
	/// ---
	/// Lock* lock = createLock();
	/// assert(lock !is null);
	/// scope(exit) freeLock(lock);
	/// lock.acquire();
	/// lock.release();
	/// ---
	version(PthreadBackend) struct Lock {
		/// Underlying pthread mutex handle.
		core.sys.posix.pthread.pthread_mutex_t handle;
	} else version(Windows) {
		/// Ditto
		struct Lock {
			/// Underlying Windows slim reader-writer lock handle used exclusively.
			SRWLOCK handle;
		}
	}

	/// Heap-allocated condition variable managed through the pointer returned by `createCondition`, paired with a `Lock`.
	///
	/// Examples:
	/// ---
	/// Condition* condition = createCondition();
	/// assert(condition !is null);
	/// scope(exit) freeCondition(condition);
	/// condition.wakeAll();
	/// ---
	version(PthreadBackend) struct Condition {
		/// Underlying pthread condition variable handle.
		core.sys.posix.pthread.pthread_cond_t handle;
	} else version(Windows) {
		/// Ditto
		struct Condition {
			/// Underlying Windows condition variable handle.
			CONDITION_VARIABLE handle;
		}
	}

	/// Allocates and initializes an unlocked exclusive `Lock`.
	///
	/// Returns: Pointer to a new `Lock`, or null if allocation or OS initialization fails.
	///
	/// Examples:
	/// ---
	/// Lock* lock = createLock();
	/// assert(lock !is null);
	/// freeLock(lock);
	/// ---
	Lock* createLock() @trusted {
		auto lock = fp.pointer.allocate!Lock(1);
		if (lock is null) return null;
		*lock = Lock.init;
		version(PthreadBackend) {
			bool failed = false;
			debug failed = fp.testing.acquisitionRefused();
			if (failed || core.sys.posix.pthread.pthread_mutex_init(&lock.handle, null) != 0) {
				fp.pointer.free(lock);
				return null;
			}
		} else version(Windows) {
			InitializeSRWLock(&lock.handle);
		}
		return lock;
	}

	/// Destroys and frees `lock`, which no thread may hold; does nothing if `lock` is null.
	///
	/// Params:
	///   lock = Lock to destroy and free, or null.
	///
	/// Examples:
	/// ---
	/// freeLock(createLock());
	/// freeLock(null);
	/// ---
	void freeLock(Lock* lock) @trusted {
		if (lock is null) return;
		version(PthreadBackend) {
			immutable destroyed = core.sys.posix.pthread.pthread_mutex_destroy(&lock.handle);
			assert(destroyed == 0, "destroying a lock that is held");
		}
		fp.pointer.free(lock);
	}

	/// Waits until no other thread holds `lock`, then acquires it exclusively; a thread may not re-acquire a lock it already holds.
	///
	/// Params:
	///   lock = Lock to acquire.
	///
	/// Examples:
	/// ---
	/// Lock* lock = createLock();
	/// assert(lock !is null);
	/// scope(exit) freeLock(lock);
	/// lock.acquire();
	/// lock.release();
	/// ---
	void acquire(Lock* lock) @trusted {
		assert(lock !is null, "lock is non-null");

		version(PthreadBackend) {
			immutable acquired = core.sys.posix.pthread.pthread_mutex_lock(&lock.handle);
			assert(acquired == 0, "acquiring an invalid or already-held lock");
		} else version(Windows) {
			AcquireSRWLockExclusive(&lock.handle);
		}
	}

	/// Releases `lock`, which the calling thread holds.
	///
	/// Params:
	///   lock = Lock to release.
	///
	/// Examples:
	/// ---
	/// Lock* lock = createLock();
	/// assert(lock !is null);
	/// scope(exit) freeLock(lock);
	/// lock.acquire();
	/// lock.release();
	/// ---
	void release(Lock* lock) @trusted {
		assert(lock !is null, "lock is non-null");

		version(PthreadBackend) {
			immutable released = core.sys.posix.pthread.pthread_mutex_unlock(&lock.handle);
			assert(released == 0, "releasing a lock this thread does not hold");
		} else version(Windows) {
			ReleaseSRWLockExclusive(&lock.handle);
		}
	}

	/// Allocates and initializes a new `Condition`.
	///
	/// Returns: Pointer to a new `Condition`, or null if allocation or OS initialization fails.
	///
	/// Examples:
	/// ---
	/// Condition* condition = createCondition();
	/// assert(condition !is null);
	/// freeCondition(condition);
	/// ---
	Condition* createCondition() @trusted {
		auto condition = fp.pointer.allocate!Condition(1);
		if (condition is null) return null;
		*condition = Condition.init;
		version(PthreadBackend) {
			bool failed = false;
			debug failed = fp.testing.acquisitionRefused();
			if (failed || core.sys.posix.pthread.pthread_cond_init(&condition.handle, null) != 0) {
				fp.pointer.free(condition);
				return null;
			}
		} else version(Windows) {
			InitializeConditionVariable(&condition.handle);
		}
		return condition;
	}

	/// Destroys and frees `condition`, which no thread may be waiting on; does nothing if `condition` is null.
	///
	/// Params:
	///   condition = Condition variable to destroy and free, or null.
	///
	/// Examples:
	/// ---
	/// freeCondition(createCondition());
	/// freeCondition(null);
	/// ---
	void freeCondition(Condition* condition) @trusted {
		if (condition is null) return;
		version(PthreadBackend) {
			immutable destroyed = core.sys.posix.pthread.pthread_cond_destroy(&condition.handle);
			assert(destroyed == 0, "destroying a condition variable with waiters");
		}
		fp.pointer.free(condition);
	}

	/// Atomically releases `lock`, which the calling thread holds, sleeps until woken on `condition`, and re-acquires `lock` before returning.
	/// May wake spuriously, so always wait in a loop checking the predicate.
	///
	/// Params:
	///   condition = Condition variable to wait on.
	///   lock = Exclusive lock currently held by the calling thread.
	///
	/// Examples:
	/// ---
	/// static assert(__traits(compiles, wait(cast(Condition*) null, cast(Lock*) null)));
	/// ---
	void wait(Condition* condition, Lock* lock) @trusted {
		assert(condition !is null, "condition is non-null");
		assert(lock !is null, "lock is non-null");

		version(PthreadBackend) {
			immutable waited = core.sys.posix.pthread.pthread_cond_wait(&condition.handle, &lock.handle);
			assert(waited == 0, "condition wait failed");
		} else version(Windows) {
			immutable waited = SleepConditionVariableSRW(&condition.handle, &lock.handle, core.sys.windows.windows.INFINITE, 0);
			assert(waited != 0, "condition wait failed");
		}
	}

	/// Wakes at least one thread currently waiting on `condition`, if any.
	///
	/// Params:
	///   condition = Condition variable to signal.
	///
	/// Examples:
	/// ---
	/// Condition* condition = createCondition();
	/// assert(condition !is null);
	/// scope(exit) freeCondition(condition);
	/// condition.wakeOne();
	/// ---
	void wakeOne(Condition* condition) @trusted {
		assert(condition !is null, "condition is non-null");

		version(PthreadBackend) {
			immutable signaled = core.sys.posix.pthread.pthread_cond_signal(&condition.handle);
			assert(signaled == 0, "signaling condition variable failed");
		} else version(Windows) {
			WakeConditionVariable(&condition.handle);
		}
	}

	/// Wakes every thread currently waiting on `condition`, if any.
	///
	/// Params:
	///   condition = Condition variable to broadcast.
	///
	/// Examples:
	/// ---
	/// Condition* condition = createCondition();
	/// assert(condition !is null);
	/// scope(exit) freeCondition(condition);
	/// condition.wakeAll();
	/// ---
	void wakeAll(Condition* condition) @trusted {
		assert(condition !is null, "condition is non-null");

		version(PthreadBackend) {
			immutable broadcast = core.sys.posix.pthread.pthread_cond_broadcast(&condition.handle);
			assert(broadcast == 0, "broadcasting condition variable failed");
		} else version(Windows) {
			WakeAllConditionVariable(&condition.handle);
		}
	}

} else {

	static import bc.spinlock;

	/// Ditto
	struct Lock {
		/// Underlying spinlock for targets without OS threads.
		bc.spinlock.SpinLock spin;
	}

	/// Ditto
	struct Condition {
		/// Placeholder byte for targets without OS threads.
		ubyte placeholder;
	}

	/// Ditto
	Lock* createLock() @trusted {
		auto lock = fp.pointer.allocate!Lock(1);
		if (lock is null) return null;
		*lock = Lock.init;
		return lock;
	}

	/// Ditto
	void freeLock(Lock* lock) @trusted {
		assert(lock is null || !bc.spinlock.isLocked(lock.spin), "freeing a lock that is held");

		fp.pointer.free(lock);
	}

	/// Ditto
	void acquire(Lock* lock) @trusted {
		assert(lock !is null, "lock is non-null");

		bc.spinlock.lockForWriting(lock.spin);
	}

	/// Ditto
	void release(Lock* lock) @trusted {
		assert(lock !is null, "lock is non-null");
		assert(bc.spinlock.isLockedForWriting(lock.spin), "releasing a lock that is not held");

		bc.spinlock.unlockForWriting(lock.spin);
	}

	/// Ditto
	Condition* createCondition() @trusted {
		auto condition = fp.pointer.allocate!Condition(1);
		if (condition is null) return null;
		*condition = Condition.init;
		return condition;
	}

	// wrapper: matches the threaded freeCondition signature on single-threaded targets
	/// Ditto
	void freeCondition(Condition* condition) @trusted {
		fp.pointer.free(condition);
	}

	/// Ditto
	void wait(Condition* condition, Lock* lock) @trusted {
		assert(condition !is null, "condition is non-null");
		assert(lock !is null, "lock is non-null");
		assert(bc.spinlock.isLockedForWriting(lock.spin), "waiting without holding lock");

		bc.spinlock.unlockForWriting(lock.spin);
		bc.spinlock.lockForWriting(lock.spin);
	}

	/// Ditto
	void wakeOne(Condition* condition) @trusted {
		assert(condition !is null, "condition is non-null");
	}

	/// Ditto
	void wakeAll(Condition* condition) @trusted {
		assert(condition !is null, "condition is non-null");
	}

}


// --- helpers -----------------------------------------------------------------

version(Windows) {
	// druntime does not bind Windows SRWLOCK or CONDITION_VARIABLE APIs, so declare them from synchapi.h.
	private struct SRWLOCK { void* ptr = null; }
	private struct CONDITION_VARIABLE { void* ptr = null; }
	extern(Windows) private {
		void InitializeSRWLock(SRWLOCK*);
		void AcquireSRWLockExclusive(SRWLOCK*);
		void ReleaseSRWLockExclusive(SRWLOCK*);
		void InitializeConditionVariable(CONDITION_VARIABLE*);
		core.sys.windows.windows.BOOL SleepConditionVariableSRW(CONDITION_VARIABLE*, SRWLOCK*, core.sys.windows.windows.DWORD, core.sys.windows.windows.ULONG);
		void WakeConditionVariable(CONDITION_VARIABLE*);
		void WakeAllConditionVariable(CONDITION_VARIABLE*);
	}
}


// --- tests -------------------------------------------------------------------

@system unittest {
	Lock* lock = createLock();
	Condition* condition = createCondition();
	assert(lock !is null, "lock created");
	assert(condition !is null, "condition created");
	scope(exit) freeCondition(condition);
	scope(exit) freeLock(lock);

	lock.acquire();
	condition.wakeOne();
	condition.wakeAll();
	lock.release();
	freeLock(null);
	freeCondition(null);

	// Test allocation and OS-initialization refusal paths.
	static if (!bc.platform.threadingSupported) enum acquisitions = 1;
	else version(PthreadBackend) enum acquisitions = 2;
	else enum acquisitions = 1;
	debug foreach (budget; 0 .. acquisitions) {
		const previous = fp.testing.limitAllocations(budget);
		immutable refusedLock = createLock() is null;
		fp.testing.restoreAllocator(previous);
		assert(refusedLock, "a spent budget rejects lock creation");

		const previousCondition = fp.testing.limitAllocations(budget);
		immutable refusedCondition = createCondition() is null;
		fp.testing.restoreAllocator(previousCondition);
		assert(refusedCondition, "a spent budget rejects condition creation");
	}

	static if (bc.platform.threadingSupported) {
		static import bc.thread;
		import bc.thread : join;

		static struct SignalState {
			Lock* lock;
			Condition* condition;
			bool ready;
			int woken;
		}

		// Single waiter woken by `wakeOne`.
		static void signaler(SignalState* state) @nogc nothrow {
			bc.platform.nap(5);
			state.lock.acquire();
			state.ready = true;
			state.condition.wakeOne();
			state.lock.release();
		}

		SignalState single = SignalState(lock, condition, false, 0);
		auto worker = bc.thread.create(&signaler, &single);
		assert(!worker.isNull, "signaler thread created");
		lock.acquire();
		while (!single.ready) condition.wait(lock);
		lock.release();
		worker.get.join();
		assert(single.ready, "waiter observed ready state after wakeOne");

		// Multiple waiters woken together by `wakeAll`.
		static void waiter(SignalState* state) @nogc nothrow {
			state.lock.acquire();
			while (!state.ready) state.condition.wait(state.lock);
			++state.woken;
			state.lock.release();
		}

		SignalState broadcast = SignalState(lock, condition, false, 0);
		bc.thread.Thread[3] waiters;
		foreach (ref thread; waiters) {
			const created = bc.thread.create(&waiter, &broadcast);
			assert(!created.isNull, "waiter thread created");
			thread = created.get;
		}
		bc.platform.nap(10);
		lock.acquire();
		broadcast.ready = true;
		condition.wakeAll();
		lock.release();
		foreach (ref thread; waiters) thread.join();
		assert(broadcast.woken == 3, "wakeAll released all three waiters");
	} else {
		lock.acquire();
		condition.wait(lock);
		lock.release();
	}
}
