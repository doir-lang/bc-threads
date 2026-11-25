/// Fixed-size array of cache-line-padded locks indexed by key.
/// Use lock striping to protect many fine-grained items with a small fixed set of locks without false sharing between adjacent stripes.
///
/// Examples:
/// ---
/// static import bc.spinlock;
/// import bc.spinlock : lockForWriting, unlockForWriting;
/// Striped!(bc.spinlock.SpinLock, 8) locks;
/// locks.stripeFor(42).lockForWriting();
/// locks.stripeFor(42).unlockForWriting();
/// ---
module bc.spinlock.striped;

static import bc.platform;

@nogc nothrow:


/// Fixed array of `stripes` locks of type `Lock`, each padded to `bc.platform.cacheLineBytes`.
/// Starts with `Lock.init` in every stripe, making it ideal for locks that start unlocked such as `bc.spinlock.SpinLock`.
///
/// Params:
///   Lock = Lock type stored in each stripe.
///   stripes = Number of cache-line-padded stripes.
///
/// Examples:
/// ---
/// static import bc.spinlock;
/// Striped!(bc.spinlock.SpinLock, 4) locks;
/// assert(&locks.stripeFor(1) !is &locks.stripeFor(2));
/// assert(&locks.stripeFor(1) is &locks.stripeFor(5));
/// ---
struct Striped(Lock, size_t stripes) {
	static assert(stripes > 0, "Striped needs at least one stripe");

	/// Cache-line-aligned wrapper around one stripe lock.
	static struct Padded {
		/// Lock instance for this stripe.
		align(bc.platform.cacheLineBytes) Lock lock;
	}
	/// Array of padded stripe locks.
	Padded[stripes] padded;
}

/// Returns the lock stripe assigned to `key` (keys equal modulo `stripes` share the same lock).
/// Keep critical sections brief because unrelated keys that map to the same stripe will wait on this lock.
///
/// Params:
///   Lock = Lock type stored in each stripe.
///   stripes = Number of stripes in `striped`.
///   striped = Striped lock table to index.
///   key = Key mapped modulo `stripes`.
///
/// Returns: Reference to the stripe lock guarding `key`.
///
/// Examples:
/// ---
/// static import bc.spinlock;
/// Striped!(bc.spinlock.SpinLock, 2) locks;
/// assert(&locks.stripeFor(0) is &locks.stripeFor(2));
/// ---
ref inout(Lock) stripeFor(Lock, size_t stripes)(return ref inout Striped!(Lock, stripes) striped, size_t key) {
	return striped.padded[key % stripes].lock;
}


// --- tests ---------------------------------------------------------------------

@system unittest {
	static import bc.spinlock;
	import bc.spinlock : lockForWriting, tryLockForWriting, unlockForWriting;
	Striped!(bc.spinlock.SpinLock, 3) locks;
	immutable first = cast(size_t) &locks.stripeFor(0), second = cast(size_t) &locks.stripeFor(1);
	assert(second - first >= bc.platform.cacheLineBytes, "adjacent stripes are at least one cache line apart");
	assert(first % bc.platform.cacheLineBytes == 0, "first stripe is cache-line aligned");
	locks.stripeFor(0).lockForWriting();
	assert(locks.stripeFor(1).tryLockForWriting(), "holding stripe 0 does not block stripe 1");
	locks.stripeFor(1).unlockForWriting();
	locks.stripeFor(0).unlockForWriting();
}
