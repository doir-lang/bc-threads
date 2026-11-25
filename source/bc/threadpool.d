/// Fork-join thread pool where worker threads pull `Job`s from a shared LIFO stack (most recently submitted jobs run first).
/// On platforms without threading support, jobs run inline on the calling thread automatically.
module bc.threadpool;

static import bc.mutex;
import bc.mutex : lockForWriting, unlockForWriting;
static import bc.platform;
public import bc.platform : threadingSupported;
static import bc.semaphore;
static import bc.thread;
static import core.atomic;
static import fp.dynarray;
import fp.dynarray : back, grow, growToSize, removeLast, size;
static import fp.pointer;

@nogc nothrow:

mixin(bc.platform.backendSelection);
static if (threadingSupported) {
	import bc.semaphore : post;
	import bc.thread : join;
}
version(Windows) static import core.sys.windows.windows;


/// The function a `Job` runs, called with the job's `argument` on a worker thread.
alias JobFunction = void function(void*) @nogc nothrow;

/// One unit of work: a worker calls `work(argument)`.
///
/// Examples:
/// ---
/// static void setOne(void* argument) @nogc nothrow { *cast(int*) argument = 1; }
/// int value = 0;
/// Job job = Job(&setOne, &value);
/// job.work(job.argument);
/// assert(value == 1);
/// ---
struct Job {
	/// Function executed by a worker thread.
	JobFunction work;
	/// Untyped argument pointer passed to `work`.
	void* argument;
}


static if (threadingSupported) {

	/// A pool of worker threads sharing one job stack, used through the pointer `create` returns.
	/// Its fields belong to the implementation.
	///
	/// Examples:
	/// ---
	/// static void setOne(void* argument) @nogc nothrow { *cast(int*) argument = 1; }
	/// ThreadPool* pool = bc.threadpool.create(2);
	/// assert(pool !is null);
	/// scope(exit) free(pool);
	/// int value = 0;
	/// Job[1] jobs = [Job(&setOne, &value)];
	/// assert(pool.run(jobs[]));
	/// assert(value == 1);
	/// ---
	struct ThreadPool {
		/// Semaphore signaled to wake idle workers when jobs are pushed or stopping.
		bc.semaphore.Semaphore* wake;
		/// Semaphore signaled to wake threads waiting for outstanding jobs to reach zero.
		bc.semaphore.Semaphore* done;

		/// LIFO stack of queued jobs.
		fp.dynarray.DynamicArray!Job stack;
		/// Mutex guarding `stack` and `waiters`.
		bc.mutex.Mutex* stackLock;

		/// Count of submitted jobs not yet finished.
		shared ptrdiff_t outstanding = 0;
		// Threads blocked, or about to block, in `wait`, guarded by `stackLock`; whoever posts `done` takes one off, so no post outlives its waiter.
		/// Number of threads waiting on `done`.
		size_t waiters = 0;
		// Threads inside `wait` or `waitUntilPending`, so `free` can wait for them to leave before destroying what they read.
		/// Number of threads currently inside `wait` or `waitUntilPending`.
		shared ptrdiff_t users = 0;

		/// Worker thread handles.
		fp.dynarray.DynamicArray!(bc.thread.Thread) handles;
		/// Number of worker threads.
		size_t count = 0;

		/// Whether `free` has initiated shutdown.
		shared bool stopping = false;
	}


	/// Starts a pool of `workerCount` workers, or `bc.platform.processorCount()` of them if it is 0.
	/// Starting threads is the costly part, so create a pool once and reuse it.
	/// Several `bc` modules define `create`, so call it fully qualified, as `bc.threadpool.create`; after `import bc;` an unqualified call is ambiguous.
	///
	/// Params:
	///   workerCount = Number of workers to start, or 0 for `processorCount()`.
	///
	/// Returns: Pointer to a new thread pool, or null (having stopped and freed whatever it started) if allocation or creating a semaphore, lock or thread fails.
	///
	/// Examples:
	/// ---
	/// ThreadPool* pool = bc.threadpool.create(2);
	/// assert(pool !is null);
	/// scope(exit) free(pool);
	/// assert(pool.workerCount == 2);
	/// ---
	ThreadPool* create(size_t workerCount = 0) @trusted {
		auto pool = fp.pointer.allocate!ThreadPool(1);
		if (pool is null) return null;
		*pool = ThreadPool.init;

		pool.wake = bc.semaphore.create();
		pool.done = bc.semaphore.create();
		pool.stackLock = bc.mutex.create();
		immutable count = workerCount > 0 ? workerCount : bc.platform.processorCount();
		// `free` takes a pool with no workers and any of these null, so it can undo a partial `create`.
		if (pool.wake is null || pool.done is null || pool.stackLock is null || pool.handles.growToSize(count) is null) {
			free(pool);
			return null;
		}
		foreach (i; 0 .. count) {
			const worker = bc.thread.create(&workerMain, pool);
			if (worker.isNull) {
				free(pool);
				return null;
			}
			pool.handles[i] = worker.get;
			pool.count = i + 1;
		}

		assert(pool.validateInvariants, "create leaves the pool valid");
		assert(pool.count == count, "pool started requested worker count");
		assert(core.atomic.atomicLoad(pool.outstanding) == 0, "new pool has zero outstanding jobs");
		return pool;
	}

	/// Pushes a copy of each of `jobs` onto the job stack and returns without waiting for them; without threads, runs them first.
	/// They start in the order given, but before any jobs left from earlier submits.
	/// A job may call it on its own pool to fork more work, which `wait` and `run` then wait for too.
	///
	/// Params:
	///   pool = Thread pool to submit jobs to.
	///   jobs = Slice of jobs to enqueue.
	///
	/// Returns: True if all jobs were enqueued, false (pushing none) if the stack could not grow.
	///
	/// Examples:
	/// ---
	/// static void touch(void* argument) @nogc nothrow { *cast(int*) argument = 1; }
	///
	/// auto pool = bc.threadpool.create(2);
	/// assert(pool !is null);
	/// scope(exit) free(pool);
	/// int touched = 0;
	/// Job[1] jobs = [Job(&touch, &touched)];
	/// assert(pool.submit(jobs[]));
	/// pool.wait();
	/// assert(touched == 1);
	/// ---
	bool submit(ThreadPool* pool, scope Job[] jobs) @trusted {
		assert(pool !is null, "pool is non-null");
		foreach (ref job; jobs) assert(job.work !is null, "job function is non-null");

		if (jobs.length == 0) return true;
		pool.stackLock.lockForWriting();
		assert(pool.validateInvariants, "submit needs a valid pool");
		immutable base = pool.stack.size;
		immutable pushed = pool.stack.grow(jobs.length) !is null;
		if (pushed) {
			// Workers pop from the top, so push in reverse to have `jobs[0]` claimed first.
			foreach (i, ref job; jobs) pool.stack[base + jobs.length - 1 - i] = job;
			// Count the jobs before unlocking: a worker woken for an earlier job could claim one, finish it, and let `wait` return too early.
			core.atomic.atomicOp!"+="(pool.outstanding, cast(ptrdiff_t) jobs.length);
			assert(pool.validateInvariants, "submit leaves the pool valid");
		}
		pool.stackLock.unlockForWriting();
		if (!pushed) return false;

		assert(!core.atomic.atomicLoad(pool.stopping), "submitting to a pool being freed");
		foreach (_; 0 .. jobs.length) pool.wake.post();
		return true;
	}


	/// Sleeps until every job submitted to `pool`, by anyone, has finished, or until `pool` is being freed, whose queued jobs then never run.
	/// Several threads may wait at once.
	/// A job must never call it on its own pool: the job is itself unfinished, so it would wait forever.
	///
	/// Params:
	///   pool = Thread pool to wait on.
	///
	/// Examples:
	/// ---
	/// auto pool = bc.threadpool.create(2);
	/// assert(pool !is null);
	/// scope(exit) free(pool);
	/// pool.wait();
	/// ---
	void wait(ThreadPool* pool) @trusted {
		assert(pool !is null, "pool is non-null");
		version(assert) assert(servingPool !is pool, "job waiting on its own pool would wait forever");

		core.atomic.atomicOp!"+="(pool.users, 1);
		while (true) {
			// The last job decrements `outstanding` before taking the lock, so one checked under it cannot miss that job's posts.
			pool.stackLock.lockForWriting();
			assert(pool.validateInvariants, "wait needs a valid pool");
			if (core.atomic.atomicLoad(pool.outstanding) <= 0 || core.atomic.atomicLoad(pool.stopping)) {
				pool.stackLock.unlockForWriting();
				break;
			}
			pool.waiters++;
			pool.stackLock.unlockForWriting();
			bc.semaphore.wait(pool.done);
		}

		assert(core.atomic.atomicLoad(pool.users) > 0, "left a pool more often than entered");
		core.atomic.atomicOp!"-="(pool.users, 1);
	}

	/// Spins, rather than sleeping like `wait`, until at most `count` jobs submitted to `pool` have not finished, or until `pool` is being freed, whose queued jobs then never run.
	///
	/// Params:
	///   pool = Thread pool to wait on.
	///   count = Maximum number of unfinished jobs allowed before returning.
	///
	/// Examples:
	/// ---
	/// auto pool = bc.threadpool.create(2);
	/// assert(pool !is null);
	/// scope(exit) free(pool);
	/// pool.waitUntilPending(0);
	/// ---
	void waitUntilPending(ThreadPool* pool, size_t count) @trusted {
		assert(pool !is null, "pool is non-null");

		core.atomic.atomicOp!"+="(pool.users, 1);
		while (!core.atomic.atomicLoad(pool.stopping)) {
			immutable pending = core.atomic.atomicLoad(pool.outstanding);
			if (pending <= 0 || cast(size_t) pending <= count) break;
			core.atomic.pause();
		}

		assert(core.atomic.atomicLoad(pool.users) > 0, "left a pool more often than entered");
		core.atomic.atomicOp!"-="(pool.users, 1);
	}

	/// Submits `jobs`, then sleeps until they and every other job submitted to `pool` have finished.
	/// Like `wait`, a job must never call it on its own pool.
	///
	/// Params:
	///   pool = Thread pool to run jobs on.
	///   jobs = Slice of jobs to run.
	///
	/// Returns: True if all jobs were submitted and completed, false (running none) if `submit` failed.
	///
	/// Examples:
	/// ---
	/// static void touch(void* argument) @nogc nothrow { *cast(int*) argument = 1; }
	///
	/// auto pool = bc.threadpool.create(2);
	/// assert(pool !is null);
	/// scope(exit) free(pool);
	/// int[3] touched;
	/// Job[3] jobs = [Job(&touch, &touched[0]), Job(&touch, &touched[1]), Job(&touch, &touched[2])];
	/// assert(pool.run(jobs[]));
	/// assert(touched == [1, 1, 1]);
	/// ---
	bool run(ThreadPool* pool, scope Job[] jobs) @trusted {
		assert(pool !is null, "pool is non-null");

		if (!pool.submit(jobs)) return false;
		pool.wait();
		return true;
	}


	/// Stops and joins every worker once its current job returns, then frees `pool`; does nothing if `pool` is null.
	/// Jobs still on the stack never run, so `wait` first to finish them.
	/// Threads blocked in `wait` or spinning in `waitUntilPending` are woken, and nothing is destroyed until all of them have returned, so freeing a pool others are waiting on is safe.
	/// A job must never call it on its own pool: it would join its own worker, so wait forever.
	/// Freeing `pool` twice is undefined.
	///
	/// Params:
	///   pool = Thread pool to stop and free, or null.
	///
	/// Examples:
	/// ---
	/// free(bc.threadpool.create(2));
	/// free(null);
	/// ---
	void free(ThreadPool* pool) @trusted {
		if (pool is null) return;
		version(assert) assert(servingPool !is pool, "job freeing its own pool would join its own worker");
		assert(pool.count <= pool.handles.size, "worker count within handles array");

		// `create` can leave `stackLock` null on a partial failure, and nobody can be waiting without it.
		if (pool.stackLock !is null) {
			pool.stackLock.lockForWriting();
			core.atomic.atomicStore(pool.stopping, true);
			immutable woken = pool.waiters;
			pool.waiters = 0;
			pool.stackLock.unlockForWriting();
			foreach (_; 0 .. woken) pool.done.post();
		} else core.atomic.atomicStore(pool.stopping, true);
		foreach (i; 0 .. pool.count) pool.wake.post();
		foreach (i; 0 .. pool.count) pool.handles[i].join();
		// A woken waiter still reads the pool, so it must leave before any part of it is destroyed.
		while (core.atomic.atomicLoad(pool.users) > 0) core.atomic.pause();
		assert(pool.waiters == 0, "thread still waits on a stopped pool");
		bc.semaphore.free(pool.wake);
		bc.semaphore.free(pool.done);
		bc.mutex.free(pool.stackLock);
		fp.dynarray.free(pool.stack);
		fp.dynarray.free(pool.handles);
		fp.pointer.free(pool);
	}


	/// Whether every structural invariant of `pool` holds: positive worker count, live synchronization primitives, and stack/handle consistency.
	/// Call while holding `pool.stackLock`, or when no other thread mutates `pool`.
	///
	/// Params:
	///   pool = Thread pool to validate.
	///
	/// Returns: True if all structural invariants hold.
	///
	/// Examples:
	/// ---
	/// auto pool = bc.threadpool.create(2);
	/// assert(pool !is null);
	/// scope(exit) free(pool);
	/// assert(pool.validateInvariants);
	/// ---
	bool validateInvariants(const ThreadPool* pool) @trusted {
		if (pool is null || pool.count == 0 || pool.stackLock is null) return false;
		if (!fp.dynarray.validateInvariants(pool.stack) || !fp.dynarray.validateInvariants(pool.handles)) return false;
		immutable outstanding = core.atomic.atomicLoad(pool.outstanding);
		if (outstanding < 0 || pool.stack.size > cast(size_t) outstanding) return false;
		if (core.atomic.atomicLoad(pool.users) < 0) return false;
		return !pool.handles.isNull && pool.handles.size >= pool.count && pool.wake !is null && pool.done !is null;
	}

	// wrapper: reads a field of an opaque pool
	/// How many worker threads `pool` has; always 1 without threads.
	///
	/// Params:
	///   pool = Thread pool to query.
	///
	/// Returns: Number of worker threads.
	///
	/// Examples:
	/// ---
	/// auto pool = bc.threadpool.create(3);
	/// assert(pool !is null);
	/// scope(exit) free(pool);
	/// assert(pool.workerCount == 3);
	/// ---
	size_t workerCount(const ThreadPool* pool) {
		assert(pool !is null, "pool is non-null");

		return pool.count;
	}

	// wrapper: reads a field of an opaque pool
	/// How many jobs submitted to `pool`, waiting or running, have not finished; always 0 without threads.
	///
	/// Params:
	///   pool = Thread pool to query.
	///
	/// Returns: Number of unfinished jobs.
	///
	/// Examples:
	/// ---
	/// auto pool = bc.threadpool.create(2);
	/// assert(pool !is null);
	/// scope(exit) free(pool);
	/// assert(pool.pendingJobs == 0);
	/// ---
	size_t pendingJobs(const ThreadPool* pool) @trusted {
		assert(pool !is null, "pool is non-null");

		immutable outstanding = core.atomic.atomicLoad(pool.outstanding);

		assert(outstanding >= 0, "more jobs finished than were submitted");
		return cast(size_t) outstanding;
	}



	// --- helpers ---------------------------------------------------------------

	// The pool the calling thread works for, if it is a worker: a job waiting on or freeing it would wait on itself.
	version(assert) private ThreadPool* servingPool;

	private Job claimJob(ThreadPool* pool) @trusted {
		assert(pool !is null, "pool is non-null");

		pool.stackLock.lockForWriting();
		assert(pool.validateInvariants, "claimJob needs a valid pool");
		assert(pool.stack.size > 0, "woken for a job the stack does not hold");
		Job job = *pool.stack.back;
		cast(void) pool.stack.removeLast();
		assert(pool.validateInvariants, "claimJob leaves the pool valid");
		pool.stackLock.unlockForWriting();

		assert(job.work !is null, "claimed job function is non-null");
		return job;
	}

	private void workerLoop(ThreadPool* pool) @trusted {
		assert(pool !is null, "pool is non-null");
		assert(pool.wake !is null, "wake semaphore is non-null");
		assert(pool.done !is null, "done semaphore is non-null");
		assert(pool.stackLock !is null, "stackLock is non-null");

		version(assert) servingPool = pool;
		while (true) {
			// Every post to `wake` either stops the pool or follows one pushed job, so the stack is not empty here.
			bc.semaphore.wait(pool.wake);
			if (core.atomic.atomicLoad(pool.stopping)) return;
			Job job = pool.claimJob();
			job.work(job.argument);
			immutable left = core.atomic.atomicOp!"-="(pool.outstanding, cast(ptrdiff_t) 1);
			assert(left >= 0, "more jobs finished than were submitted");
			if (left == 0) {
				pool.stackLock.lockForWriting();
				immutable woken = pool.waiters;
				pool.waiters = 0;
				pool.stackLock.unlockForWriting();
				foreach (_; 0 .. woken) pool.done.post();
			}
		}
	}

	version(PthreadBackend) {
		private extern(C) void* workerMain(void* argument) {
			assert(argument !is null, "worker argument is non-null");

			(cast(ThreadPool*) argument).workerLoop();
			return null;
		}
	} else version(Windows) {
		private extern(Windows) core.sys.windows.windows.DWORD workerMain(void* argument) {
			assert(argument !is null, "worker argument is non-null");

			(cast(ThreadPool*) argument).workerLoop();
			return 0;
		}
	}

} else {

	/// Ditto
	struct ThreadPool {}


	// wrapper: the threadless build keeps the threaded API
	/// Ditto
	ThreadPool* create(size_t = 0) @trusted {
		return fp.pointer.allocate!ThreadPool(1);
	}


	/// Ditto
	bool submit(ThreadPool* pool, scope Job[] jobs) {
		assert(pool !is null, "pool is non-null");

		foreach (ref job; jobs) {
			assert(job.work !is null, "job function is non-null");
			job.work(job.argument);
		}
		return true;
	}


	/// Ditto
	void wait(ThreadPool* pool) {
		assert(pool !is null, "pool is non-null");
	}

	/// Ditto
	void waitUntilPending(ThreadPool* pool, size_t) {
		assert(pool !is null, "pool is non-null");
	}

	// wrapper: the threadless build keeps the threaded API
	/// Ditto
	bool run(ThreadPool* pool, scope Job[] jobs) {
		return pool.submit(jobs);
	}

	// wrapper: the threadless build keeps the threaded API
	/// Ditto
	void free(ThreadPool* pool) @trusted {
		fp.pointer.free(pool);
	}


	// wrapper: the threadless build keeps the threaded API
	/// Ditto
	bool validateInvariants(const ThreadPool* pool) {
		return pool !is null;
	}

	// wrapper: reads a field of an opaque pool
	/// Ditto
	size_t workerCount(const ThreadPool* pool) {
		assert(pool !is null, "pool is non-null");

		return 1;
	}

	// wrapper: reads a field of an opaque pool
	/// Ditto
	size_t pendingJobs(const ThreadPool* pool) {
		assert(pool !is null, "pool is non-null");

		return 0;
	}


}


// --- tests ---------------------------------------------------------------------

@system unittest {
	import bc.platform : asShared;
	static import fp.testing;
	static void bump(void* argument) @nogc nothrow { core.atomic.atomicOp!"+="((*cast(int*) argument).asShared, 1); }
	// Fails each acquisition in turn: pool, each semaphore and its OS object, the lock and any rwlock, the handles, then each worker.
	static if (!threadingSupported) enum acquisitions = 1;
	else version(PthreadBackend) enum acquisitions = 10;
	else enum acquisitions = 9;
	debug foreach (budget; 0 .. acquisitions) {
		const previous = fp.testing.limitAllocations(budget);
		immutable refused = create(2) is null;
		fp.testing.restoreAllocator(previous);
		assert(refused, "a spent budget rejects pool creation");
	}
	free(null);

	auto pool = create(2);
	assert(pool !is null, "thread pool created");
	scope(exit) free(pool);
	assert(pool.workerCount == (threadingSupported ? 2 : 1), "workerCount matches platform");

	shared int runs = 0;
	Job[3] jobs = Job(&bump, cast(void*) &runs);
	// The stack has never held a job, so must grow, and a refused allocation fails the `run` before it pushes anything.
	static if (threadingSupported) {
		const refusing = fp.testing.limitAllocations(0);
		immutable ranWithoutGrowth = pool.run(jobs[]);
		fp.testing.restoreAllocator(refusing);
		assert(!ranWithoutGrowth, "run fails when stack growth is refused");
		assert(pool.pendingJobs == 0, "failed run leaves zero pending jobs");
	}
	assert(pool.run(jobs[]), "run executes all jobs");
	assert(core.atomic.atomicLoad(runs) == 3, "three jobs ran");
	assert(pool.submit(jobs[]), "submit queues all jobs");
	pool.waitUntilPending(0);
	assert(core.atomic.atomicLoad(runs) == 6, "six jobs ran in total");
	// Nobody was in `wait` as the last job finished, so no post may be left to make a later `wait` spin.
	static if (threadingSupported) version(linux) assert(bc.semaphore.value(pool.done) == 0, "no stale done posts");

	// With one worker, jobs from one submit run one at a time in the order given.
	__gshared size_t[3] order;
	static shared size_t finished = 0;
	static void record(void* argument) @nogc nothrow { order[core.atomic.atomicOp!"+="(finished, 1) - 1] = cast(size_t) argument; }
	auto serial = create(1);
	assert(serial !is null, "single-worker pool created");
	scope(exit) free(serial);
	Job[3] ordered = [Job(&record, cast(void*) 0), Job(&record, cast(void*) 1), Job(&record, cast(void*) 2)];
	assert(serial.run(ordered[]), "serial pool runs ordered jobs");
	assert(order == [0, 1, 2], "single worker runs jobs in submitted order");

	static if (threadingSupported) {
		static void gate(void* argument) @nogc nothrow { while (!core.atomic.atomicLoad((*cast(bool*) argument).asShared)) {} }
		static void waitOn(ThreadPool* pool) @nogc nothrow { pool.wait(); }

		// Two threads wait on one job, so the one its `done` wakes must wake the other.
		// One that starts late still passes.
		shared bool open = false;
		Job[1] gated = Job(&gate, cast(void*) &open);
		assert(pool.submit(gated[]), "gated job submitted");
		auto first = bc.thread.create(&waitOn, pool);
		auto second = bc.thread.create(&waitOn, pool);
		assert(!first.isNull, "first waiter thread created");
		assert(!second.isNull, "second waiter thread created");
		bc.platform.nap(10);
		core.atomic.atomicStore(open, true);
		first.get.join();
		second.get.join();

		// `free` wakes a thread blocked in `wait` and waits for it to return before destroying the semaphore it was blocked on.
		static shared bool returned;
		static void waitAndMark(ThreadPool* pool) @nogc nothrow {
			pool.wait();
			core.atomic.atomicStore(returned, true);
		}
		static shared size_t slowRuns;
		static void slow(void*) @nogc nothrow {
			bc.platform.nap(1);
			core.atomic.atomicOp!"+="(slowRuns, 1);
		}
		auto closing = create(1);
		assert(closing !is null, "closing pool created");
		Job[100] queued;
		foreach (ref job; queued) job = Job(&slow, null);
		assert(closing.submit(queued[]), "100 slow jobs submitted");
		auto blocked = bc.thread.create(&waitAndMark, closing);
		assert(!blocked.isNull, "blocked waiter thread created");
		bc.platform.nap(10);
		free(closing);
		blocked.get.join();
		assert(core.atomic.atomicLoad(returned), "waiter returned after free");
		assert(core.atomic.atomicLoad(slowRuns) < queued.length, "jobs still queued at free never run");
	}
}
