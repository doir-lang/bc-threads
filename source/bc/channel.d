/// Go-style channels between threads: a fixed ring buffer, or with `dynamicExtent` an unbounded queue.
module bc.channel;

static import bc.mutex;
import bc.mutex : lockForReading, lockForWriting, unlockForReading, unlockForWriting;
static import bc.platform;
static import bc.semaphore;
static import core.atomic;
static import fp.dynarray;
import fp.dynarray : pushBack, reserveAtLeast, takeFrontAmortized;
static import fp.pointer;
static import std.traits;
static import std.typecons;

@nogc nothrow:

mixin(bc.platform.backendSelection);
static if (bc.platform.threadingSupported) import bc.semaphore : post, wait;

/// Evaluates to `true` if `T` is plain data safe to pass through a `Channel!T` (no custom copy constructor, assignment operator, or destructor, since uninitialized ring-buffer slots hold raw bytes).
///
/// Examples:
/// ---
/// static struct Owner { ~this() @nogc nothrow {} }
/// static assert(isChannelable!int);
/// static assert(!isChannelable!Owner);
/// ---
enum bool isChannelable(T) = !std.traits.hasElaborateAssign!T && !std.traits.hasElaborateCopyConstructor!T && !std.traits.hasElaborateDestructor!T;

/// Sentinel capacity for `create` that makes the channel dynamically growable and unbounded, so `send` never blocks waiting for space.
enum size_t dynamicExtent = size_t.max;


static if (bc.platform.threadingSupported) {

	/// A channel of `T` values, used through the pointer `create` returns.
	/// Its fields belong to the implementation.
	/// `T` must satisfy `isChannelable`.
	///
	/// Params:
	///   T = Plain-data value type carried by the channel.
	///
	/// Examples:
	/// ---
	/// Channel!int* channel = bc.channel.create!int(2);
	/// assert(channel !is null);
	/// scope(exit) free(channel);
	/// assert(channel.send(1));
	/// assert(channel.receive.get == 1);
	/// ---
	struct Channel(T) if (isChannelable!T) {
		/// Semaphore signaled when a value becomes available for waiting receivers.
		bc.semaphore.Semaphore* itemAvailable;
		/// Semaphore signaled when space becomes available for waiting senders.
		bc.semaphore.Semaphore* spaceAvailable;

		/// Backing ring buffer or dynamic queue storage.
		fp.dynarray.DynamicArray!T buffer;
		/// Maximum capacity, or `dynamicExtent` for an unbounded channel.
		size_t capacity = 0;
		/// Index of the oldest unread element in `buffer`.
		size_t head = 0;
		/// Number of unread elements currently queued.
		size_t count = 0;
		/// Mutex guarding channel buffer and waiter counts.
		bc.mutex.Mutex* lock;


		// Threads blocked, or about to block, on each semaphore, guarded by `lock`.
		// Whoever posts takes one off, so no post outlives its waiter.
		/// Number of senders waiting on `spaceAvailable`.
		size_t sendersWaiting = 0;
		/// Number of receivers waiting on `itemAvailable`.
		size_t receiversWaiting = 0;

		// Threads inside `send` or `receive`, so `free` can wait for them to leave before destroying what they read.
		/// Number of threads currently executing `send` or `receive`.
		shared ptrdiff_t users = 0;
		/// Whether `close` has been called on this channel.
		shared bool closed = false;
	}


	/// Creates an open, empty channel holding up to `capacity` values, which must be above zero, or any number of them with `dynamicExtent`.
	/// Several `bc` modules define `create`, so call it fully qualified, as `bc.channel.create`; after `import bc;` an unqualified call is ambiguous.
	///
	/// Params:
	///   T = Element type of the channel.
	///   capacity = Maximum buffered items, or `dynamicExtent` for unbounded.
	///
	/// Returns: Pointer to a new channel, or null (having freed what it allocated) if allocation or creating its semaphores or lock fails.
	///
	/// Examples:
	/// ---
	/// auto channel = bc.channel.create!int(4);
	/// assert(channel !is null);
	/// scope(exit) free(channel);
	/// assert(channel.capacity == 4);
	/// ---
	Channel!T* create(T)(size_t capacity) @trusted {
		assert(capacity > 0, "capacity is positive");

		auto channel = fp.pointer.allocate!(Channel!T)(1);
		if (channel is null) return null;
		*channel = Channel!T.init;
		channel.capacity = capacity;
		immutable bounded = capacity != dynamicExtent;
		// A dynamic channel never fills, so no sender can ever wait for room.
		if (bounded) {
			channel.buffer = fp.dynarray.create!T(capacity);
			channel.spaceAvailable = bc.semaphore.create();
		}

		// Both counts start at zero: every waiter rechecks the buffer under the lock, so a semaphore only needs to wake it.
		channel.itemAvailable = bc.semaphore.create();
		channel.lock = bc.mutex.create();
		if ((bounded && (channel.buffer.isNull || channel.spaceAvailable is null)) || channel.itemAvailable is null || channel.lock is null) {
			channel.freeParts();
			return null;
		}

		assert(channel.validateInvariants, "create leaves the channel valid");
		assert(channel.count == 0, "new channel is empty");
		assert(channel.head == 0, "new channel head is 0");
		assert(!core.atomic.atomicLoad(channel.closed), "new channel is open");
		return channel;
	}


	/// Appends `value` to `channel`, first waiting for room if `channel` is full.
	/// Without threads, `channel` never fills, so `send` never waits.
	///
	/// Params:
	///   T = Element type of `channel`.
	///   channel = Channel to send to.
	///   value = Value to enqueue.
	///
	/// Returns: True if `value` was enqueued, false (leaving `channel` unchanged) if `channel` closed or an unbounded buffer could not grow.
	///
	/// Examples:
	/// ---
	/// auto channel = bc.channel.create!int(1);
	/// assert(channel !is null);
	/// scope(exit) free(channel);
	/// assert(channel.send(1));
	/// channel.close();
	/// assert(!channel.send(2));
	/// ---
	bool send(T)(Channel!T* channel, T value) @trusted {
		assert(channel !is null, "channel is non-null");

		immutable dynamic = channel.capacity == dynamicExtent;
		core.atomic.atomicOp!"+="(channel.users, 1);
		bool sent = false;
		while (true) {
			channel.lock.lockForWriting();
			assert(channel.validateInvariants, "send needs a valid channel");
			if (core.atomic.atomicLoad(channel.closed)) {
				channel.lock.unlockForWriting();
				break;
			}
			if (dynamic || channel.count < channel.capacity) {
				if (dynamic && !channel.buffer.pushBack(value)) {
					channel.lock.unlockForWriting();
					break;
				}
				if (!dynamic) {
					immutable tail = channel.head + channel.count;
					channel.buffer[tail >= channel.capacity ? tail - channel.capacity : tail] = value;
				}
				channel.count++;
				assert(channel.validateInvariants, "send leaves the channel valid");
				immutable wake = channel.receiversWaiting > 0;
				if (wake) channel.receiversWaiting--;
				channel.lock.unlockForWriting();
				if (wake) channel.itemAvailable.post();
				sent = true;
				break;
			}
			assert(!dynamic, "waiting for room in a channel that never fills");
			channel.sendersWaiting++;
			channel.lock.unlockForWriting();
			channel.spaceAvailable.wait();
		}

		assert(core.atomic.atomicLoad(channel.users) > 0, "left a channel more often than entered");
		core.atomic.atomicOp!"-="(channel.users, 1);
		return sent;
	}

	/// Removes and returns the oldest value in `channel`, first waiting for one if `channel` is empty.
	/// Without threads an empty `channel` returns an empty `Nullable` at once, since nothing could fill it while `receive` waited.
	///
	/// Params:
	///   T = Element type of `channel`.
	///   channel = Channel to receive from.
	///
	/// Returns: Oldest queued value, or an empty `Nullable` once `channel` is closed and empty.
	///
	/// Examples:
	/// ---
	/// auto channel = bc.channel.create!int(2);
	/// assert(channel !is null);
	/// scope(exit) free(channel);
	/// assert(channel.send(7));
	/// channel.close();
	/// assert(channel.receive.get == 7);
	/// assert(channel.receive.isNull);
	/// ---
	std.typecons.Nullable!T receive(T)(Channel!T* channel) @trusted {
		assert(channel !is null, "channel is non-null");

		immutable dynamic = channel.capacity == dynamicExtent;
		core.atomic.atomicOp!"+="(channel.users, 1);
		std.typecons.Nullable!T value = std.typecons.Nullable!T.init;
		while (true) {
			channel.lock.lockForWriting();
			assert(channel.validateInvariants, "receive needs a valid channel");
			if (channel.count > 0) {
				T taken;
				if (dynamic) taken = channel.buffer.takeFrontAmortized(channel.head);
				else {
					taken = channel.buffer[channel.head];
					// Leaving the copy would keep whatever it references alive until a later send overwrites the slot.
					channel.buffer[channel.head] = T.init;
					if (++channel.head == channel.capacity) channel.head = 0;
				}
				channel.count--;
				assert(channel.validateInvariants, "receive leaves the channel valid");
				immutable wake = channel.sendersWaiting > 0;
				if (wake) channel.sendersWaiting--;
				channel.lock.unlockForWriting();
				if (wake) channel.spaceAvailable.post();
				value = std.typecons.nullable(taken);
				break;
			}
			if (core.atomic.atomicLoad(channel.closed)) {
				channel.lock.unlockForWriting();
				break;
			}
			channel.receiversWaiting++;
			channel.lock.unlockForWriting();
			channel.itemAvailable.wait();
		}

		assert(core.atomic.atomicLoad(channel.users) > 0, "left a channel more often than entered");
		core.atomic.atomicOp!"-="(channel.users, 1);
		return value;
	}


	/// Closes `channel`: later sends fail, and threads waiting in `send` or `receive` on it wake.
	/// Values already in `channel` can still be received.
	///
	/// Params:
	///   T = Element type of `channel`.
	///   channel = Channel to close.
	///
	/// Examples:
	/// ---
	/// auto channel = bc.channel.create!int(1);
	/// assert(channel !is null);
	/// scope(exit) free(channel);
	/// channel.close();
	/// assert(!channel.send(1));
	/// ---
	void close(T)(Channel!T* channel) @trusted {
		assert(channel !is null, "channel is non-null");

		channel.lock.lockForWriting();
		assert(channel.validateInvariants, "close needs a valid channel");
		core.atomic.atomicStore(channel.closed, true);
		immutable senders = channel.sendersWaiting;
		immutable receivers = channel.receiversWaiting;
		channel.sendersWaiting = 0;
		channel.receiversWaiting = 0;
		assert(channel.validateInvariants, "close leaves the channel valid");
		channel.lock.unlockForWriting();
		assert(senders == 0 || channel.spaceAvailable !is null, "senders waiting on a channel that never fills");
		foreach (_; 0 .. senders) channel.spaceAvailable.post();
		foreach (_; 0 .. receivers) channel.itemAvailable.post();

		assert(core.atomic.atomicLoad(channel.closed), "channel reopened");
	}

	/// Closes and frees `channel`; does nothing if `channel` is null.
	/// Threads blocked in `send` or `receive` are woken and waited for before anything is destroyed, so freeing a channel others are blocked on is safe, though starting a new `send` or `receive` on it after is not.
	/// Freeing `channel` twice is undefined.
	///
	/// Params:
	///   T = Element type of `channel`.
	///   channel = Channel to close and free, or null.
	///
	/// Examples:
	/// ---
	/// auto channel = bc.channel.create!int(1);
	/// free(channel);
	/// free!int(cast(Channel!int*) null);
	/// ---
	void free(T)(Channel!T* channel) @trusted {
		if (channel is null) return;
		channel.close();
		// A woken waiter still reads the channel, so it must leave before any part of it is destroyed.
		while (core.atomic.atomicLoad(channel.users) > 0) core.atomic.pause();
		assert(core.atomic.atomicLoad(channel.users) == 0, "thread entered a closed channel after users drained");
		channel.freeParts();
	}


	/// Whether every structural invariant of `channel` holds: positive capacity, live synchronization primitives, and buffer/head/count consistency.
	/// Call while holding `channel.lock`, or when no other thread mutates `channel`.
	///
	/// Params:
	///   T = Element type of `channel`.
	///   channel = Channel to validate.
	///
	/// Returns: True if all structural invariants hold.
	///
	/// Examples:
	/// ---
	/// auto channel = bc.channel.create!int(2);
	/// assert(channel !is null);
	/// scope(exit) free(channel);
	/// assert(channel.validateInvariants);
	/// ---
	bool validateInvariants(T)(const Channel!T* channel) @trusted {
		if (channel is null || channel.capacity == 0) return false;
		if (channel.itemAvailable is null || channel.lock is null) return false;
		if (!fp.dynarray.validateInvariants(channel.buffer)) return false;
		if (core.atomic.atomicLoad(channel.users) < 0) return false;
		if (channel.capacity == dynamicExtent) {
			if (channel.spaceAvailable !is null || channel.sendersWaiting != 0) return false;
			immutable length = fp.dynarray.size(channel.buffer);
			return channel.head <= length && channel.count == length - channel.head;
		}
		if (channel.spaceAvailable is null) return false;
		if (fp.dynarray.size(channel.buffer) != channel.capacity) return false;
		return channel.head < channel.capacity && channel.count <= channel.capacity;
	}

	// wrapper: reads a field of an opaque channel
	/// The capacity `channel` was created with.
	///
	/// Params:
	///   T = Element type of `channel`.
	///   channel = Channel to query.
	///
	/// Returns: Configured capacity, or `dynamicExtent`.
	///
	/// Examples:
	/// ---
	/// auto channel = bc.channel.create!int(dynamicExtent);
	/// assert(channel !is null);
	/// scope(exit) free(channel);
	/// assert(channel.capacity == dynamicExtent);
	/// ---
	size_t capacity(T)(const Channel!T* channel) {
		assert(channel !is null, "channel is non-null");

		return channel.capacity;
	}

	/// How many values `channel` holds.
	///
	/// Params:
	///   T = Element type of `channel`.
	///   channel = Channel to query.
	///
	/// Returns: Current number of queued values.
	///
	/// Examples:
	/// ---
	/// auto channel = bc.channel.create!int(4);
	/// assert(channel !is null);
	/// scope(exit) free(channel);
	/// assert(channel.send(1));
	/// assert(channel.size == 1);
	/// ---
	size_t size(T)(Channel!T* channel) @trusted {
		assert(channel !is null, "channel is non-null");

		channel.lock.lockForReading();
		assert(channel.validateInvariants, "size needs a valid channel");
		immutable count = channel.count;
		channel.lock.unlockForReading();
		return count;
	}

	// wrapper: reads a field of an opaque channel
	/// Whether `close` has been called on `channel`.
	///
	/// Params:
	///   T = Element type of `channel`.
	///   channel = Channel to query.
	///
	/// Returns: True if `channel` is closed.
	///
	/// Examples:
	/// ---
	/// auto channel = bc.channel.create!int(1);
	/// assert(channel !is null);
	/// scope(exit) free(channel);
	/// channel.close();
	/// assert(channel.isClosed);
	/// ---
	bool isClosed(T)(const Channel!T* channel) @trusted {
		assert(channel !is null, "channel is non-null");

		return core.atomic.atomicLoad(channel.closed);
	}




	// --- helpers ---------------------------------------------------------------

	private void freeParts(T)(Channel!T* channel) @trusted {
		assert(core.atomic.atomicLoad(channel.users) == 0, "destroying a channel a thread is still inside");
		assert(channel.sendersWaiting == 0, "destroying a channel with senders waiting");
		assert(channel.receiversWaiting == 0, "destroying a channel with receivers waiting");

		bc.semaphore.free(channel.itemAvailable);
		bc.semaphore.free(channel.spaceAvailable);
		bc.mutex.free(channel.lock);
		fp.dynarray.free(channel.buffer);
		fp.pointer.free(channel);
	}

}


// --- channels within one thread ------------------------------------------------

/// A channel of `T` values that one thread, or coroutines taking turns on one thread, send through: an unbounded queue with the channel's operations, whose `receive` never waits.
/// Without threads it is `Channel`, since nothing could fill an empty channel or drain a full one while a call waited.
/// Used through the pointer `createLocal` returns; its fields belong to the implementation.
///
/// Params:
///   T = Plain-data value type carried by the local channel.
///
/// Examples:
/// ---
/// LocalChannel!int* channel = createLocal!int();
/// assert(channel !is null);
/// scope(exit) free(channel);
/// assert(channel.send(1));
/// assert(channel.send(2));
/// assert(channel.receive.get == 1);
/// assert(channel.size == 1);
/// ---
struct LocalChannel(T) if (isChannelable!T) {
	/// Backing queue storage.
	fp.dynarray.DynamicArray!T buffer;
	/// Index of the oldest unread element in `buffer`.
	size_t head = 0;
	/// Capacity passed to `createLocal`, or `dynamicExtent`.
	size_t capacity = dynamicExtent;
	/// Whether `close` has been called on this channel.
	bool closed = false;
}

/// Creates an open, empty local channel, reserving room for `capacity` values unless it is `dynamicExtent`, the default.
///
/// Params:
///   T = Element type of the local channel.
///   capacity = Initial reservation size, or `dynamicExtent`.
///
/// Returns: Pointer to a new local channel, or null if allocation fails.
///
/// Examples:
/// ---
/// auto channel = createLocal!int(4);
/// assert(channel !is null);
/// scope(exit) free(channel);
/// ---
LocalChannel!T* createLocal(T)(size_t capacity = dynamicExtent) @trusted {
	assert(capacity > 0, "capacity is positive");

	auto channel = fp.pointer.allocate!(LocalChannel!T)(1);
	if (channel is null) return null;
	*channel = LocalChannel!T.init;
	channel.capacity = capacity;
	if (capacity != dynamicExtent && channel.buffer.reserveAtLeast(capacity) is null) {
		fp.pointer.free(channel);
		return null;
	}

	assert(channel.validateInvariants, "createLocal leaves the channel valid");
	assert(channel.size == 0, "new local channel is empty");
	assert(!channel.closed, "new local channel is open");
	return channel;
}

/// Adds `value` to `channel`.
///
/// Params:
///   T = Element type of `channel`.
///   channel = Local channel to send to.
///   value = Value to enqueue.
///
/// Returns: True if `value` was enqueued, false if `channel` is closed or could not grow (leaving it as it was).
///
/// Examples:
/// ---
/// auto channel = createLocal!int();
/// assert(channel !is null);
/// scope(exit) free(channel);
/// assert(channel.send(5));
/// ---
bool send(T)(LocalChannel!T* channel, T value) @trusted {
	assert(channel.validateInvariants, "send needs a valid channel");

	if (channel.closed) return false;
	immutable before = channel.size;
	immutable sent = channel.buffer.pushBack(value);

	assert(channel.validateInvariants, "send leaves the channel valid");
	assert(channel.size == before + sent, "size increases by one on send");
	return sent;
}

/// Removes and returns the oldest value in `channel`, or an empty `Nullable` if it holds none; it never waits.
/// Each costs amortized O(1).
///
/// Params:
///   T = Element type of `channel`.
///   channel = Local channel to receive from.
///
/// Returns: Oldest queued value, or an empty `Nullable` if empty.
///
/// Examples:
/// ---
/// auto channel = createLocal!int();
/// assert(channel !is null);
/// scope(exit) free(channel);
/// assert(channel.receive.isNull);
/// assert(channel.send(7));
/// assert(channel.receive.get == 7);
/// ---
std.typecons.Nullable!T receive(T)(LocalChannel!T* channel) @trusted {
	assert(channel.validateInvariants, "receive needs a valid channel");

	immutable before = channel.size;
	if (before == 0) return std.typecons.Nullable!T.init;
	auto value = std.typecons.nullable(channel.buffer.takeFrontAmortized(channel.head));

	assert(channel.validateInvariants, "receive leaves the channel valid");
	assert(channel.size == before - 1, "size decreases by one on receive");
	return value;
}

/// Closes `channel`: later sends fail, though values already in it can still be received.
///
/// Params:
///   T = Element type of `channel`.
///   channel = Local channel to close.
///
/// Examples:
/// ---
/// auto channel = createLocal!int();
/// assert(channel !is null);
/// scope(exit) free(channel);
/// channel.close();
/// assert(!channel.send(1));
/// ---
void close(T)(LocalChannel!T* channel) {
	assert(channel.validateInvariants, "close needs a valid channel");

	channel.closed = true;
}

/// Frees `channel` and the values it holds; does nothing if `channel` is null.
///
/// Params:
///   T = Element type of `channel`.
///   channel = Local channel to free, or null.
///
/// Examples:
/// ---
/// auto channel = createLocal!int();
/// free(channel);
/// free!int(cast(LocalChannel!int*) null);
/// ---
void free(T)(LocalChannel!T* channel) @trusted {
	if (channel is null) return;
	assert(channel.validateInvariants, "free needs a valid channel");

	fp.dynarray.free(channel.buffer);
	fp.pointer.free(channel);
}


/// Whether every structural invariant of `channel` holds: positive capacity and `head` within the buffer.
///
/// Params:
///   T = Element type of `channel`.
///   channel = Local channel to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// auto channel = createLocal!int();
/// assert(channel !is null);
/// scope(exit) free(channel);
/// assert(channel.validateInvariants);
/// ---
bool validateInvariants(T)(const LocalChannel!T* channel) @trusted {
	if (channel is null || channel.capacity == 0) return false;
	if (!fp.dynarray.validateInvariants(channel.buffer)) return false;
	return channel.head <= fp.dynarray.size(channel.buffer);
}

// wrapper: reads a field of an opaque channel
/// The capacity `channel` was created with; a local channel never makes a sender wait, whatever it is.
///
/// Params:
///   T = Element type of `channel`.
///   channel = Local channel to query.
///
/// Returns: Configured capacity, or `dynamicExtent`.
///
/// Examples:
/// ---
/// auto channel = createLocal!int(3);
/// assert(channel !is null);
/// scope(exit) free(channel);
/// assert(channel.capacity == 3);
/// ---
size_t capacity(T)(const LocalChannel!T* channel) {
	assert(channel.validateInvariants, "capacity needs a valid channel");

	return channel.capacity;
}

/// How many values `channel` holds.
///
/// Params:
///   T = Element type of `channel`.
///   channel = Local channel to query.
///
/// Returns: Current number of queued values.
///
/// Examples:
/// ---
/// auto channel = createLocal!int();
/// assert(channel !is null);
/// scope(exit) free(channel);
/// assert(channel.send(1));
/// assert(channel.size == 1);
/// ---
size_t size(T)(const LocalChannel!T* channel) @trusted {
	assert(channel.validateInvariants, "size needs a valid channel");

	return fp.dynarray.size(channel.buffer) - channel.head;
}

// wrapper: reads a field of an opaque channel
/// Whether `close` has been called on `channel`.
///
/// Params:
///   T = Element type of `channel`.
///   channel = Local channel to query.
///
/// Returns: True if `channel` is closed.
///
/// Examples:
/// ---
/// auto channel = createLocal!int();
/// assert(channel !is null);
/// scope(exit) free(channel);
/// channel.close();
/// assert(channel.isClosed);
/// ---
bool isClosed(T)(const LocalChannel!T* channel) {
	assert(channel.validateInvariants, "isClosed needs a valid channel");

	return channel.closed;
}


static if (!bc.platform.threadingSupported) {
	/// Without threads every channel is a `LocalChannel`, made by `create` as by `createLocal`.
	alias Channel = LocalChannel;
	/// With no threads to share a channel between, `create` makes a `LocalChannel`, exactly as `createLocal` does.
	alias create = createLocal;
}


// --- tests ---------------------------------------------------------------------

@system unittest {
	static import fp.testing;
	// Fails each acquisition in turn: channel, buffer, then with threads each semaphore and its OS object, the lock, and any rwlock.
	static if (!bc.platform.threadingSupported) enum acquisitions = 2;
	else version(PthreadBackend) enum acquisitions = 8;
	else enum acquisitions = 7;
	debug foreach (budget; 0 .. acquisitions) {
		const previous = fp.testing.limitAllocations(budget);
		immutable refused = create!int(1) is null;
		fp.testing.restoreAllocator(previous);
		assert(refused, "a spent budget rejects channel creation");
	}
	free!int(cast(Channel!int*) null);
	static struct Owner { ~this() @nogc nothrow {} }
	static assert(!__traits(compiles, Channel!Owner), "Channel rejects non-channelable type");
	static assert(!__traits(compiles, create!Owner(1)), "create rejects non-channelable type");

	auto queue = create!int(dynamicExtent);
	assert(queue !is null, "unbounded channel created");
	scope(exit) free(queue);
	assert(queue.capacity == dynamicExtent, "unbounded channel reports dynamicExtent");
	const refusing = fp.testing.limitAllocations(0);
	immutable sentWithoutGrowth = queue.send(1);
	fp.testing.restoreAllocator(refusing);
	assert(!sentWithoutGrowth, "send fails when buffer growth is refused");
	assert(queue.size == 0, "failed send leaves channel empty");
	// Receives shift the buffer down twice here, after the second and third, so values must keep their order across both.
	foreach (i; 0 .. 4) assert(queue.send(i + 1), "send into unbounded channel succeeds");
	// The first receive does not shift, so the slot it took must already be cleared.
	assert(queue.receive.get == 1, "first received value is 1");
	assert(queue.buffer[0] == int.init, "consumed slot is cleared");
	foreach (i; 1 .. 3) assert(queue.receive.get == i + 1, "values received in FIFO order");
	assert(queue.send(5), "send after compaction succeeds");
	assert(queue.size == 2, "two values remain queued");
	queue.close();
	assert(queue.isClosed, "channel reports closed");
	assert(!queue.send(6), "send fails on closed channel");
	assert(queue.receive.get == 4, "fourth value drained after close");
	assert(queue.receive.get == 5, "fifth value drained after close");
	assert(queue.receive.isNull, "receive returns null when closed and empty");
	// Nothing waited, so no post may be left to make a later `receive` spin through stale wakeups.
	static if (bc.platform.threadingSupported) version(linux) assert(bc.semaphore.value(queue.itemAvailable) == 0, "no stale itemAvailable posts");

	static if (bc.platform.threadingSupported) {
		static import bc.thread;
		import bc.thread : join;

		static void sendTwo(Channel!int* channel, bool* ok) @nogc nothrow { *ok = channel.send(2); }
		static void receiveOne(Channel!int* channel, bool* ok) @nogc nothrow { *ok = !channel.receive.isNull; }
		static size_t sendersBlocked(Channel!int* channel) @nogc nothrow {
			channel.lock.lockForWriting();
			immutable waiting = channel.sendersWaiting;
			channel.lock.unlockForWriting();
			return waiting;
		}
		static size_t receiversBlocked(Channel!int* channel) @nogc nothrow {
			channel.lock.lockForWriting();
			immutable waiting = channel.receiversWaiting;
			channel.lock.unlockForWriting();
			return waiting;
		}

		auto channel = create!int(1);
		assert(channel !is null, "bounded channel created");
		scope(exit) free(channel);
		assert(channel.send(1), "first send fills channel");

		// The sender waits on the full channel until a receive makes room; the receiver waits on the empty one until `close` wakes it.
		bool sent = false, received = true;
		auto peer = bc.thread.create(&sendTwo, channel, &sent);
		assert(!peer.isNull, "sender thread created");
		while (sendersBlocked(channel) == 0) {}
		assert(channel.receive.get == 1, "receive frees room for waiting sender");
		peer.get.join();
		assert(sent, "waiting sender completed");
		assert(channel.receive.get == 2, "received value from waiting sender");

		peer = bc.thread.create(&receiveOne, channel, &received);
		assert(!peer.isNull, "receiver thread created");
		while (receiversBlocked(channel) == 0) {}
		channel.close();
		peer.get.join();
		assert(!received, "waiting receiver woke with empty result on close");

		auto full = create!int(2);
		assert(full !is null, "capacity-2 channel created");
		scope(exit) free(full);
		foreach (i; 0 .. 2) assert(full.send(i + 1), "send fills capacity-2 channel");
		foreach (i; 0 .. 2) assert(full.receive.get == i + 1, "receive drains capacity-2 channel");
		assert(full.buffer[0] == int.init, "slot 0 cleared after receive");
		assert(full.buffer[1] == int.init, "slot 1 cleared after receive");
		version(linux) {
			assert(bc.semaphore.value(full.itemAvailable) == 0, "no stale itemAvailable posts");
			assert(bc.semaphore.value(full.spaceAvailable) == 0, "no stale spaceAvailable posts");
		}

		// `free` wakes threads blocked in `receive` and waits for them to return before destroying what they read.
		static shared size_t left;
		static void receiveThenMark(Channel!int* channel) @nogc nothrow {
			cast(void) channel.receive;
			core.atomic.atomicOp!"+="(left, 1);
		}
		auto closing = create!int(1);
		assert(closing !is null, "closing test channel created");
		enum waiters = 16;
		std.typecons.Nullable!(bc.thread.Thread)[waiters] blockedThreads;
		foreach (ref waiter; blockedThreads) {
			waiter = bc.thread.create(&receiveThenMark, closing);
			assert(!waiter.isNull, "waiter thread created");
		}
		// Every receiver must be inside `receive` before `free`, since entering it afterwards would touch freed memory.
		while (receiversBlocked(closing) < waiters) {}
		free(closing);
		// Each receiver marks itself only after `receive` returns, so the count is whole once they are joined, not when `free` returns.
		foreach (ref waiter; blockedThreads) waiter.get.join();
		assert(core.atomic.atomicLoad(left) == waiters, "all blocked receivers exited cleanly");
	}
}

@system unittest {
	static import fp.testing;
	auto local = createLocal!int();
	assert(local !is null, "local channel created");
	scope(exit) free(local);
	foreach (round; 0 .. 3) {
		foreach (i; 0 .. 10) assert(local.send(round * 10 + i), "local send succeeds");
		foreach (i; 0 .. 10) assert(local.receive.get == round * 10 + i, "local receive preserves FIFO order");
	}
	assert(local.receive.isNull, "empty local channel returns null");
	assert(local.size == 0, "local channel size is 0");
	local.close();
	assert(local.isClosed, "local channel reports closed");
	assert(!local.send(1), "closed local channel rejects send");
	foreach (budget; 0 .. 2) {
		const previous = fp.testing.limitAllocations(budget);
		immutable refused = createLocal!int(4) is null;
		fp.testing.restoreAllocator(previous);
		assert(refused, "a spent budget rejects local channel creation");
	}
}
