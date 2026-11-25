/// Stop-the-world synchronization gate: many threads may enter concurrently in shared mode while a single exclusive thread can pause them all at explicit safepoints to mutate shared structure.
/// Sharing threads only pause when they call `yieldToExclusive`, ensuring structural changes never happen mid-operation.
///
/// Unlike a plain reader-writer lock, a waiting exclusive thread blocks new sharers (preventing writer starvation), and a sharing thread can upgrade to exclusive mode directly via `GateRole.sharing`.
/// The gate tracks counts only; callers track whether they currently hold a shared entry and pass that as `GateRole`.
///
/// Examples:
/// ---
/// Gate gate;
/// gate.enterShared();
/// gate.yieldToExclusive(); // a safepoint: lets a waiting exclusive holder in
/// gate.beginExclusive(GateRole.sharing);
/// gate.endExclusive(GateRole.sharing);
/// gate.leaveShared();
/// ---
module bc.gate;

static import bc.platform;
import bc.platform : asShared;
static import bc.spinlock;
import bc.spinlock : isLockedForWriting, lockForWriting, unlockForWriting;
static import bc.thread;
static import core.atomic;

@nogc nothrow:


/// Whether a thread calling `beginExclusive` or `endExclusive` already shares the gate.
///
/// Examples:
/// ---
/// Gate gate;
/// gate.beginExclusive(GateRole.outside);
/// gate.endExclusive(GateRole.outside);
/// gate.enterShared();
/// gate.beginExclusive(GateRole.sharing);
/// gate.endExclusive(GateRole.sharing);
/// gate.leaveShared();
/// ---
enum GateRole {
	/// The caller is outside the gate and does not hold a shared entry.
	outside,
	/// The caller already holds a shared entry, which `beginExclusive` temporarily yields and `endExclusive` re-enters.
	sharing,
}

/// The gate: how many threads are inside it sharing, how many wait for or hold it exclusively, and the lock exclusive holders take in turn.
/// Its `.init` is open and empty.
///
/// Examples:
/// ---
/// Gate gate;
/// gate.enterShared();
/// gate.leaveShared();
/// ---
struct Gate {
	// Both counts in one word, so a sharer enters only if no thread waits to hold the gate exclusively, checked and counted in one step.
	/// Packed sharer count in the low 32 bits and exclusive waiter count in the high 32 bits.
	ulong counts;
	/// Spinlock serializing exclusive holders.
	bc.spinlock.SpinLock exclusive;
}

/// Enters the gate to share it, first waiting out every thread that waits for or holds it exclusively.
///
/// Params:
///   gate = Gate to enter.
///
/// Examples:
/// ---
/// Gate gate;
/// gate.enterShared();
/// gate.leaveShared();
/// ---
void enterShared(ref Gate gate) {
	assert(gate.validateInvariants, "enterShared needs a valid gate");

	for (;;) {
		immutable counts = core.atomic.atomicLoad(gate.counts.asShared);
		immutable exclusiveWaiting = counts >> countBits;
		if (exclusiveWaiting != 0) {
			bc.thread.yield();
			continue;
		}
		assert((counts & countMask) < countMask, "sharer count would wrap");
		if (core.atomic.cas(&gate.counts.asShared, counts, counts + oneSharer)) return;
	}
}

/// Leaves the gate, which the calling thread shares.
///
/// Params:
///   gate = Gate to leave.
///
/// Examples:
/// ---
/// Gate gate;
/// gate.enterShared();
/// gate.leaveShared();
/// ---
void leaveShared(ref Gate gate) {
	assert(gate.validateInvariants, "leaveShared needs a valid gate");
	assert(gate.sharers > 0, "leaving a gate no thread shares");

	core.atomic.atomicOp!"-="(gate.counts.asShared, oneSharer);
}

/// Safepoint for a thread currently inside the gate in shared mode: if an exclusive holder is waiting, temporarily steps out until it finishes and then re-enters.
/// Call this at points where your work can safely tolerate the shared data structure changing.
///
/// Params:
///   gate = Gate the calling thread currently shares.
///
/// Examples:
/// ---
/// Gate gate;
/// gate.enterShared();
/// gate.yieldToExclusive(); // no one waits, so it returns at once
/// gate.leaveShared();
/// ---
void yieldToExclusive(ref Gate gate) {
	assert(gate.sharers > 0, "yielding a share this thread does not hold");

	if (gate.exclusiveWaiters == 0) return;
	gate.leaveShared();
	gate.enterShared();

	assert(gate.sharers > 0, "came back from yielding without a share");
}

/// Acquires exclusive access to `gate`, blocking new sharers and waiting until all active sharing threads leave or pause at `yieldToExclusive`.
/// Pass `GateRole.sharing` if the calling thread already holds a shared entry (it will temporarily step out), or `GateRole.outside` otherwise.
/// Exclusive holds do not nest; track reentrant calls externally if needed.
///
/// Params:
///   gate = Gate to acquire exclusively.
///   role = Whether the caller currently holds a shared entry.
///
/// Examples:
/// ---
/// Gate gate;
/// gate.beginExclusive(GateRole.outside);
/// gate.endExclusive(GateRole.outside);
/// ---
void beginExclusive(ref Gate gate, GateRole role) {
	assert(role == GateRole.outside || gate.sharers > 0, "giving up a share this thread does not hold");
	assert(gate.exclusiveWaiters < countMask, "exclusive waiter count would wrap");

	// A sharing caller trades its share for a place in line in one step, so no sharer can enter between the two.
	immutable change = role == GateRole.sharing ? oneExclusiveWaiter - oneSharer : oneExclusiveWaiter;
	core.atomic.atomicOp!"+="(gate.counts.asShared, change);
	gate.exclusive.lockForWriting();
	while (gate.sharers != 0) bc.thread.yield();

	assert(gate.exclusive.isLockedForWriting, "exclusive spinlock is held");
	assert(gate.exclusiveWaiters > 0, "exclusive waiter count includes the holder");
	assert(gate.sharers == 0, "a sharer entered while a thread waited to hold the gate exclusively");
}

/// Releases the exclusive hold `beginExclusive` took; with `GateRole.sharing`, as passed to it, the calling thread enters the gate to share it again.
///
/// Params:
///   gate = Gate to release.
///   role = Whether the caller should re-enter as a sharer.
///
/// Examples:
/// ---
/// Gate gate;
/// gate.enterShared();
/// gate.beginExclusive(GateRole.sharing);
/// gate.endExclusive(GateRole.sharing);
/// gate.leaveShared();
/// ---
void endExclusive(ref Gate gate, GateRole role) {
	assert(gate.validateInvariants, "endExclusive needs a valid gate");
	assert(gate.exclusive.isLockedForWriting, "ending an exclusive hold that was not begun");
	assert(gate.exclusiveWaiters > 0, "ending an exclusive hold no thread began");
	assert(gate.sharers == 0, "a sharer entered during an exclusive hold");

	gate.exclusive.unlockForWriting();
	core.atomic.atomicOp!"-="(gate.counts.asShared, oneExclusiveWaiter);
	if (role == GateRole.sharing) gate.enterShared();
}

/// Whether `gate`'s exclusive spinlock holds a valid state and is never held for reading.
///
/// Params:
///   gate = Gate to validate.
///
/// Returns: True if the exclusive spinlock is valid and not read-held.
///
/// Examples:
/// ---
/// Gate gate;
/// assert(gate.validateInvariants);
/// ---
bool validateInvariants(ref const Gate gate) @trusted {
	return bc.spinlock.validateInvariants(gate.exclusive) && !bc.spinlock.isLockedForReading(gate.exclusive);
}


// --- helpers -------------------------------------------------------------------

// The low half of `Gate.counts` counts sharers, the high half exclusive waiters and the holder.
private enum size_t countBits = 32;
private enum ulong oneSharer = 1;
private enum ulong oneExclusiveWaiter = ulong(1) << countBits;
private enum ulong countMask = oneExclusiveWaiter - 1;

private size_t sharers(ref const Gate gate) @trusted {
	immutable counts = core.atomic.atomicLoad(gate.counts.asShared);
	return cast(size_t)(counts & countMask);
}

private size_t exclusiveWaiters(ref const Gate gate) @trusted {
	immutable counts = core.atomic.atomicLoad(gate.counts.asShared);
	return cast(size_t)(counts >> countBits);
}


// --- tests ---------------------------------------------------------------------

version(unittest) {
	static import bc.threadpool;
	import bc.threadpool : run;

	private struct Shared {
		Gate gate;
		size_t[2] pair; // an exclusive holder changes both halves together; sharers check they always match
	}

	private void work(void* argument) @trusted {
		auto state = cast(Shared*) argument;
		state.gate.enterShared();
		foreach (i; 0 .. 2000) {
			immutable first = core.atomic.atomicLoad(state.pair[0].asShared);
			assert(first == core.atomic.atomicLoad(state.pair[1].asShared), "a sharer saw an exclusive change half-made");
			if (i % 50 == 0) {
				state.gate.beginExclusive(GateRole.sharing);
				++state.pair[0];
				bc.thread.yield(); // widen the window a sharer would see a half-changed pair in
				++state.pair[1];
				state.gate.endExclusive(GateRole.sharing);
			}
			state.gate.yieldToExclusive();
		}
		state.gate.leaveShared();
	}

	private void churn(void* argument) @trusted {
		auto gate = cast(Gate*) argument;
		foreach (i; 0 .. 20_000) {
			(*gate).enterShared();
			(*gate).leaveShared();
			if (i % 16 != 0) continue;
			(*gate).beginExclusive(GateRole.outside);
			(*gate).endExclusive(GateRole.outside);
		}
	}
}

@system unittest {
	static if (bc.platform.threadingSupported) {
		Shared state;
		auto pool = bc.threadpool.create(4);
		assert(pool !is null, "thread pool created");
		scope(exit) bc.threadpool.free(pool);
		bc.threadpool.Job[4] jobs;
		foreach (ref job; jobs) job = bc.threadpool.Job(&work, &state);
		assert(pool.run(jobs[]), "pool ran all work jobs");
		assert(state.pair[0] == 4 * 40, "every exclusive increment applied to first half");
		assert(state.pair[1] == state.pair[0], "both halves match after all jobs");
		assert(state.gate.sharers == 0, "no sharers remain");
		assert(state.gate.exclusiveWaiters == 0, "no exclusive waiters remain");
	}
}

@system unittest {
	static if (bc.platform.threadingSupported) {
		Gate gate;
		auto pool = bc.threadpool.create(4);
		assert(pool !is null, "thread pool created");
		scope(exit) bc.threadpool.free(pool);
		bc.threadpool.Job[4] jobs;
		foreach (ref job; jobs) job = bc.threadpool.Job(&churn, &gate);
		assert(pool.run(jobs[]), "pool ran all churn jobs");
		assert(gate.sharers == 0, "no sharers remain after churn");
		assert(gate.exclusiveWaiters == 0, "no exclusive waiters remain after churn");
	}
}
