/// Counting semaphores: POSIX semaphores on Linux and WASI, Mach semaphores on macOS, and semaphore objects on Windows.
module bc.semaphore;

static import bc.platform;
static import fp.pointer;
debug static import fp.testing;

@nogc nothrow:

version(linux) version = PosixSemaphore;
else version(WASI) version = PosixSemaphore;

version(linux) {
	static import core.stdc.errno;
	static import core.sys.posix.semaphore;
} else version(WASI) {
	static import core.stdc.config;
	static import core.stdc.errno;
} else version(OSX) {
	// macOS declares unnamed POSIX semaphores, but `sem_init` always fails with ENOSYS.
	static import core.sys.darwin.mach.kern_return;
	static import core.sys.darwin.mach.semaphore;
} else version(Windows) {
	static import core.sys.windows.windows;
}


static if (bc.platform.threadingSupported) {

	/// The largest count a semaphore can hold on every platform.
	enum uint maxCount = int.max;

	/// Heap-allocated counting semaphore managed through the pointer returned by `create`.
	/// Always pass by pointer rather than copying, because POSIX semaphores cannot be waited on or posted through a copy.
	///
	/// Examples:
	/// ---
	/// Semaphore* semaphore = bc.semaphore.create();
	/// assert(semaphore !is null);
	/// scope(exit) free(semaphore);
	/// semaphore.post();
	/// semaphore.wait();
	/// ---
	version(linux) struct Semaphore {
		/// Underlying POSIX semaphore handle.
		core.sys.posix.semaphore.sem_t handle;
	} else version(WASI) {
		/// Ditto
		struct Semaphore {
			/// Underlying WASI semaphore handle.
			WasiSemaphore handle;
		}
	} else version(OSX) {
		/// Ditto
		struct Semaphore {
			/// Underlying Mach semaphore handle.
			core.sys.darwin.mach.semaphore.semaphore_t handle;
		}
	} else version(Windows) {
		/// Ditto
		struct Semaphore {
			/// Underlying Windows semaphore handle.
			core.sys.windows.windows.HANDLE handle;
		}
	}


	/// Allocates a semaphore whose count starts at `initial`, which must not exceed `maxCount`.
	/// Several `bc` modules define `create`, so call it fully qualified, as `bc.semaphore.create`; after `import bc;` an unqualified call is ambiguous.
	///
	/// Params:
	///   initial = Starting semaphore count, at most `maxCount`.
	///
	/// Returns: Pointer to a new semaphore, or null (having freed what it allocated) if allocation fails or the OS cannot create one.
	///
	/// Examples:
	/// ---
	/// Semaphore* semaphore = bc.semaphore.create(1);
	/// assert(semaphore !is null);
	/// scope(exit) free(semaphore);
	/// semaphore.wait();
	/// ---
	Semaphore* create(uint initial = 0) @trusted {
		assert(initial <= maxCount, "initial count within maxCount");

		auto semaphore = fp.pointer.allocate!Semaphore(1);
		if (semaphore is null) return null;
		*semaphore = Semaphore.init;
		bool failed = false;
		debug failed = fp.testing.acquisitionRefused();
		if (!failed) {
			version(linux) failed = core.sys.posix.semaphore.sem_init(&semaphore.handle, 0, initial) != 0;
			else version(WASI) failed = sem_init(&semaphore.handle, 0, initial) != 0;
			else version(OSX) failed = core.sys.darwin.mach.semaphore.semaphore_create(core.sys.darwin.mach.semaphore.mach_task_self(), &semaphore.handle, core.sys.darwin.mach.semaphore.SYNC_POLICY_FIFO, cast(int) initial) != core.sys.darwin.mach.kern_return.KERN_SUCCESS;
			else version(Windows) {
				semaphore.handle = core.sys.windows.windows.CreateSemaphoreA(null, cast(int) initial, maxCount, null);
				failed = semaphore.handle is null;
			}
		}
		if (failed) {
			fp.pointer.free(semaphore);
			return null;
		}

		version(unittest) version(linux) assert(semaphore.value == initial, "initial semaphore value matches");
		return semaphore;
	}

	/// Destroys and frees `semaphore`, which no thread may still be waiting on; does nothing if `semaphore` is null.
	/// Freeing `semaphore` twice is undefined.
	///
	/// Params:
	///   semaphore = Semaphore to destroy and free, or null.
	///
	/// Examples:
	/// ---
	/// free(bc.semaphore.create());
	/// free(null);
	/// ---
	void free(Semaphore* semaphore) @trusted {
		if (semaphore is null) return;
		version(linux) {
			immutable destroyed = core.sys.posix.semaphore.sem_destroy(&semaphore.handle);
			assert(destroyed == 0, "destroying a semaphore that is not live");
		} else version(WASI) {
			immutable destroyed = sem_destroy(&semaphore.handle);
			assert(destroyed == 0, "destroying a semaphore that is not live");
		} else version(OSX) cast(void) core.sys.darwin.mach.semaphore.semaphore_destroy(core.sys.darwin.mach.semaphore.mach_task_self(), semaphore.handle);
		else version(Windows) cast(void) core.sys.windows.windows.CloseHandle(semaphore.handle);
		fp.pointer.free(semaphore);
	}


	/// Blocks until the count of `semaphore` is above zero, then decrements it.
	///
	/// Params:
	///   semaphore = Semaphore to wait on.
	///
	/// Examples:
	/// ---
	/// Semaphore* semaphore = bc.semaphore.create();
	/// assert(semaphore !is null);
	/// scope(exit) free(semaphore);
	/// semaphore.post();
	/// semaphore.wait();
	/// ---
	void wait(Semaphore* semaphore) @trusted {
		assert(semaphore !is null, "semaphore is non-null");

		// A signal interrupts the wait without a post, so retry; any other failure means `semaphore` is not a live semaphore.
		version(linux) {
			int result;
			while ((result = core.sys.posix.semaphore.sem_wait(&semaphore.handle)) != 0 && core.stdc.errno.errno == core.stdc.errno.EINTR) {}
			assert(result == 0, "waiting on a semaphore that is not live");
		} else version(WASI) {
			int result;
			while ((result = sem_wait(&semaphore.handle)) != 0 && core.stdc.errno.errno == core.stdc.errno.EINTR) {}
			assert(result == 0, "waiting on a semaphore that is not live");
		} else version(OSX) while (core.sys.darwin.mach.semaphore.semaphore_wait(semaphore.handle) == core.sys.darwin.mach.kern_return.KERN_ABORTED) {}
		else version(Windows) cast(void) core.sys.windows.windows.WaitForSingleObject(semaphore.handle, core.sys.windows.windows.INFINITE);
	}

	/// Increments the count of `semaphore`, waking one thread blocked in `wait` on it, if any.
	/// A post that would raise the count above `maxCount` is lost.
	///
	/// Params:
	///   semaphore = Semaphore to post to.
	///
	/// Examples:
	/// ---
	/// Semaphore* semaphore = bc.semaphore.create();
	/// assert(semaphore !is null);
	/// scope(exit) free(semaphore);
	/// semaphore.post();
	/// semaphore.post();
	/// semaphore.wait();
	/// semaphore.wait();
	/// ---
	void post(Semaphore* semaphore) @trusted {
		assert(semaphore !is null, "semaphore is non-null");

		version(linux) {
			immutable posted = core.sys.posix.semaphore.sem_post(&semaphore.handle);
			assert(posted == 0, "semaphore is not live or past maxCount");
		} else version(WASI) {
			immutable posted = sem_post(&semaphore.handle);
			assert(posted == 0, "semaphore is not live or past maxCount");
		} else version(OSX) cast(void) core.sys.darwin.mach.semaphore.semaphore_signal(semaphore.handle);
		else version(Windows) cast(void) core.sys.windows.windows.ReleaseSemaphore(semaphore.handle, 1, null);
	}

	version(unittest) version(linux) {
		/// The count of `semaphore`, for tests to check that no post is left over; only Linux can report it.
		package int value(Semaphore* semaphore) @trusted {
			assert(semaphore !is null, "semaphore is non-null");

			int count;
			immutable failed = core.sys.posix.semaphore.sem_getvalue(&semaphore.handle, &count) != 0;

			assert(!failed, "sem_getvalue succeeded");
			return count;
		}
	}


	// --- helpers -------------------------------------------------------------------

	version(WASI) {
		// druntime binds no semaphores for WASI, so declare wasi-libc's from its semaphore.h.
		private struct WasiSemaphore { int[4 * core.stdc.config.c_long.sizeof / int.sizeof] words; }
		static assert(WasiSemaphore.sizeof == 16, "WASI sem_t layout is 16 bytes");
		extern(C) private {
			int sem_init(WasiSemaphore*, int, uint);
			int sem_destroy(WasiSemaphore*);
			int sem_wait(WasiSemaphore*);
			int sem_post(WasiSemaphore*);
		}
	}


	// --- tests ---------------------------------------------------------------------

	@system unittest {
		free(null);
		// The first fails the allocation, the second creating the OS semaphore.
		debug foreach (budget; 0 .. 2) {
			const previous = fp.testing.limitAllocations(budget);
			immutable refused = create() is null;
			fp.testing.restoreAllocator(previous);
			assert(refused, "a spent budget rejects semaphore creation");
		}

		auto semaphore = create(2);
		assert(semaphore !is null, "semaphore created");
		scope(exit) free(semaphore);
		semaphore.wait();
		semaphore.wait();
		semaphore.post();
		semaphore.post();
		version(linux) assert(semaphore.value == 2, "two posts yield count 2");
		semaphore.wait();
		semaphore.wait();
		version(linux) assert(semaphore.value == 0, "two waits drain count to 0");

		static import bc.thread;
		import bc.thread : join;
		static import core.atomic;
		static void waitThenMark(Semaphore* semaphore, shared bool* passed) @nogc nothrow {
			semaphore.wait();
			core.atomic.atomicStore(*passed, true);
		}

		// The count is zero, so the thread cannot pass its `wait` until this one posts, however long it is given.
		shared bool passed = false;
		auto waiter = bc.thread.create(&waitThenMark, semaphore, &passed);
		assert(!waiter.isNull, "waiter thread created");
		bc.platform.nap(10);
		assert(!core.atomic.atomicLoad(passed), "waiter blocks before post");
		semaphore.post();
		waiter.get.join();
		assert(core.atomic.atomicLoad(passed), "waiter proceeds after post");
	}

}
