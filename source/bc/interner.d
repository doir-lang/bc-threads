/// Thread-safe sharded interning table mapping distinct sequences of `T` to dense zero-based integer ids, with lock-free id-to-slice lookups.
///
/// Every interned copy is terminated with a trailing `T.init`, so an `Interner!char` entry is also a valid NUL-terminated C string.
/// Inserts are partitioned across hash shards protected by spinlocks so concurrent threads rarely contend, while stored chunks and lookup pages never relocate so `items(id)` reads without taking any lock.
///
/// Examples:
/// ---
/// Interner!char names;
/// scope(exit) free(names);
/// immutable first = names.intern("a");
/// immutable second = names.intern("b");
/// assert(first != second);
/// assert(names.intern("a") == first);
/// assert(names.items(second) == "b");
/// assert(names.find("c") == notInterned);
/// assert(names.count == 2);
/// ---
module bc.interner;

static import bc.platform;
import bc.platform : asShared;
static import bc.spinlock;
import bc.spinlock : lockForReading, lockForWriting, unlockForReading, unlockForWriting;
static import core.atomic;
static import core.checkedint;
static import fp.algorithms;
static import fp.dynarray;
import fp.dynarray : insert, pushBack, size, slice;
static import fp.hashtable;
import fp.hashtable : occupied;
static import fp.lifecycle;
static import fp.pointer;

@nogc nothrow:


// --- types and layout --------------------------------------------------------

/// Sentinel id returned by `find` when a sequence has not been interned.
enum uint notInterned = uint.max;

/// Sentinel id returned by `intern` when memory allocation fails.
enum uint refused = uint.max - 1;

/// Evaluates to `true` if `Id` is `uint` or a single-field struct wrapping a `uint` (for strongly typed interned ids).
///
/// Params:
///   Id = Candidate identifier type.
///
/// Examples:
/// ---
/// static struct Name { uint value; }
/// static assert(isId!uint);
/// static assert(isId!Name);
/// static assert(!isId!ulong);
/// ---
template isId(Id) {
	static if (is(Id == struct)) enum bool isId = Id.tupleof.length == 1 && is(typeof(Id.tupleof[0]) == uint);
	else enum bool isId = is(Id == uint);
}

/// Sharded interning table for plain-data sequences of `T`, returning dense ids of type `Id` (`uint` or a single-field `uint` wrapper struct).
/// Ready to use in its default `.init` state; call `free` from a single thread once all concurrent users have finished.
///
/// Params:
///   T = Plain-data element type of interned sequences.
///   Id = Identifier type satisfying `isId`.
///
/// Examples:
/// ---
/// Interner!ulong keys;
/// scope(exit) free(keys);
/// ulong[2] key = [5, 0];
/// assert(keys.intern(key[]) == keys.find(key[]));
///
/// static struct Name { uint value = uint.max; }
/// Interner!(char, Name) names;
/// scope(exit) free(names);
/// Name name = names.intern("x");
/// assert(name.value == 0);
/// assert(names.find("y") == Name(notInterned));
/// ---
struct Interner(T, Id = uint) if (isId!Id) {
	static assert(fp.lifecycle.isBitMoveable!T, "T must be plain data without lifecycle hooks");
	static assert(maxIds <= refused, "ids would reach the sentinels");
	/// Array of hash-partitioned shards, allocated on first intern.
	Shard!T* shards = null;
	/// Directory of pages mapping ids `i << pageBits` upward to interned slices.
	const(T)[]** pages = null;
	/// Next identifier to hand out.
	shared uint next = 0;
	/// Spinlock guarding lazy allocation of shards, directory, and pages.
	bc.spinlock.SpinLock setup;
}


// --- mutation and lifecycle --------------------------------------------------

// wrapper: converts the plain id internRaw gives on every path to Id once
/// The id of `items`, interning a copy of them if they are new.
/// Any thread may call it at once with any other.
///
/// Params:
///   T = Element type of `interner`.
///   Id = Identifier type of `interner`.
///   interner = Interner to insert into or look up in.
///   items = Sequence to intern.
///
/// Returns: Identifier for `items`, or `refused` if an allocation is refused (having taken no id and left every interned sequence as it was).
///
/// Examples:
/// ---
/// Interner!char names;
/// scope(exit) free(names);
/// assert(names.intern("x") == 0);
/// assert(names.intern("y") == 1);
/// assert(names.intern("x") == 0);
/// ---
Id intern(T, Id)(ref Interner!(T, Id) interner, const(T)[] items) @trusted {
	return toId!Id(interner.internRaw(items));
}

/// Releases everything `interner` holds, leaving it empty and reusable.
/// No other thread may be using it.
///
/// Params:
///   T = Element type of `interner`.
///   Id = Identifier type of `interner`.
///   interner = Interner to release.
///
/// Examples:
/// ---
/// Interner!char names;
/// cast(void) names.intern("a");
/// free(names);
/// assert(names.count == 0);
/// ---
void free(T, Id)(ref Interner!(T, Id) interner) @trusted {
	assert(interner.validateInvariants, "free needs a valid interner");

	if (interner.shards !is null) {
		foreach (i; 0 .. shardCount) {
			auto shard = &interner.shards[i];
			foreach (chunk; shard.chunks.slice) fp.pointer.free(chunk);
			fp.dynarray.free(shard.chunks);
			fp.hashtable.free(shard.table);
		}
		cast(void) fp.pointer.allocator(interner.shards, 0);
	}
	if (interner.pages !is null) {
		foreach (i; 0 .. directoryEntries)
			if (interner.pages[i] !is null) cast(void) fp.pointer.allocator(cast(void*) interner.pages[i], 0);
		cast(void) fp.pointer.allocator(interner.pages, 0);
	}
	interner = Interner!(T, Id).init;

	assert(interner.validateInvariants, "free leaves the interner valid");
	assert(interner.count == 0, "freed interner is empty");
}


// --- queries -----------------------------------------------------------------

// wrapper: reads an internal counter atomically
/// The number of ids handed out.
///
/// Params:
///   T = Element type of `interner`.
///   Id = Identifier type of `interner`.
///   interner = Interner to query.
///
/// Returns: Count of interned sequences.
///
/// Examples:
/// ---
/// Interner!char names;
/// assert(names.count == 0);
/// ---
size_t count(T, Id)(ref const Interner!(T, Id) interner) @trusted {
	immutable total = core.atomic.atomicLoad((cast(Interner!(T, Id)*) &interner).next);

	assert(total <= maxIds, "interned count within maxIds");
	return total;
}

/// The sequence interned as `id`, which must have come from `intern` on `interner`.
/// It takes no lock.
///
/// Params:
///   T = Element type of `interner`.
///   Id = Identifier type of `interner`.
///   interner = Interner holding `id`.
///   id = Identifier `intern` returned for the sequence.
///
/// Returns: Slice of the interned sequence.
///
/// Examples:
/// ---
/// Interner!ulong keys;
/// scope(exit) free(keys);
/// ulong[2] key = [3, 0];
/// assert(keys.items(keys.intern(key[])) == key[]);
/// ---
const(T)[] items(T, Id)(ref const Interner!(T, Id) interner, Id id) @trusted {
	immutable raw = id.rawOf;
	assert(raw < interner.count, "id is within interned count");
	assert(interner.pages !is null, "page directory is allocated");
	assert(interner.pages[raw >> pageBits] !is null, "page for id is allocated");

	auto result = interner.pages[raw >> pageBits][raw & pageMask];

	assert(result.ptr !is null || result.length == 0, "non-empty slice has non-null pointer");
	return result;
}

/// The id of `items`, or `notInterned` if they were never interned.
///
/// Params:
///   T = Element type of `interner`.
///   Id = Identifier type of `interner`.
///   interner = Interner to search.
///   items = Sequence to look up.
///
/// Returns: Existing identifier for `items`, or `notInterned`.
///
/// Examples:
/// ---
/// Interner!char names;
/// scope(exit) free(names);
/// assert(names.find("a") == notInterned);
/// ---
Id find(T, Id)(ref const Interner!(T, Id) interner, const(T)[] items) @trusted {
	assert(items.length <= uint.max, "sequence length fits in uint");

	if (core.atomic.atomicLoad(interner.shards.asShared) is null) return toId!Id(notInterned);
	immutable hash = fp.algorithms.hashBytes(items.bytesOf);
	auto shard = interner.shardOf(hash);
	shard.lock.lockForReading();
	scope(exit) shard.lock.unlockForReading();
	assert(shard.shardValid, "find needs a valid shard");
	if (shard.table.isNull) return toId!Id(notInterned);
	auto found = fp.hashtable.find(Ids!(T, Id)(&interner), shard.table, Probe!T(items, cast(uint) hash));

	assert(found is null || found.id < interner.count, "found id is within count");
	return toId!Id(found is null ? notInterned : found.id);
}


/// Whether every invariant of `interner` holds: every shard table is valid, every stored id is below `count`, and the total stored ids equal `count`.
/// Call from one thread while no other mutates `interner`.
///
/// Params:
///   T = Element type of `interner`.
///   Id = Identifier type of `interner`.
///   interner = Interner to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// Interner!char names;
/// scope(exit) free(names);
/// assert(names.validateInvariants);
/// cast(void) names.intern("a");
/// assert(names.validateInvariants);
/// ---
bool validateInvariants(T, Id)(ref const Interner!(T, Id) interner) @trusted {
	if (!bc.spinlock.validateInvariants(interner.setup)) return false;
	immutable total = interner.count;
	if (total > maxIds) return false;
	if (interner.shards is null) return interner.pages is null && total == 0;
	if (interner.pages is null) return false;
	size_t seen = 0;
	foreach (i; 0 .. shardCount) {
		auto shard = &interner.shards[i];
		if (!bc.spinlock.validateInvariants(shard.lock)) return false;
		if (!fp.dynarray.validateInvariants(shard.chunks)) return false;
		if (shard.table.isNull) continue;
		if (!fp.hashtable.validateInvariants(Ids!(T, Id)(&interner), shard.table)) return false;
		foreach (slot; shard.table.occupied) {
			if (slot.id >= total) return false;
			if (interner.pages[slot.id >> pageBits] is null) return false;
			++seen;
		}
	}
	return seen == total;
}


// --- helpers -----------------------------------------------------------------

private enum size_t shardBits = 6;
private enum size_t shardCount = size_t(1) << shardBits;
private enum size_t pageBits = 14;
private enum size_t pageEntries = size_t(1) << pageBits;
private enum size_t pageMask = pageEntries - 1;
private enum size_t directoryBits = 14;
private enum size_t directoryEntries = size_t(1) << directoryBits;
// Ids are below this, so a page and a slot in it are found by shifting, and `notInterned` and `refused` are never ids.
private enum size_t maxIds = pageEntries * directoryEntries;
private enum size_t chunkBytes = 1 << 12;

// A shard's slot: an id plus low hash bits so probes reject mismatches and growth avoids reading items.
private struct Slot {
	uint id;
	uint hash;
}

// A sequence of items with the low bits of its hash: what a shard's table is looked up by.
private struct Probe(T) {
	const(T)[] items;
	uint hash;
}

private struct Shard(T) {
	align(bc.platform.cacheLineBytes) bc.spinlock.SpinLock lock;
	fp.hashtable.HashTable!Slot table; // the ids interned on this shard, looked up by their items through `Ids`
	fp.dynarray.DynamicArray!(T*) chunks; // where this shard's sequences live; each is a block of `chunkBytes`, or one sequence larger than that
	size_t used; // items used in the last chunk
}

private struct ShardCopy(T) {
	T* ptr;
	bool oversized;
}

// A shard's slots as an `fp.hashtable` view, keyed by the items each id names; a `notInterned` slot stands for `pending`, the copy being placed.
private struct Ids(T, Id) {
	alias Slot = .Slot;
	alias Key = Probe!T;
	const(Interner!(T, Id))* interner;
	const(T)[] pending;

	Probe!T keyOf(ref const Slot slot) const {
		const items = slot.id == notInterned ? pending : (*interner).items(toId!Id(slot.id));
		return Probe!T(items, slot.hash);
	}

	size_t hash(ref const Probe!T key) const {
		return key.hash;
	}

	bool equal(ref const Probe!T first, ref const Probe!T second) const {
		if (first.hash != second.hash) return false;
		return first.items.bytesOf == second.items.bytesOf;
	}
}

private Id toId(Id)(uint raw) {
	static if (is(Id == uint)) return raw;
	else {
		Id id;
		id.tupleof[0] = raw;
		return id;
	}
}

private uint rawOf(Id)(Id id) {
	static if (is(Id == uint)) return id;
	else return id.tupleof[0];
}

private const(ubyte)[] bytesOf(T)(const(T)[] items) @trusted {
	assert(items.ptr !is null || items.length == 0, "non-empty slice has non-null pointer");
	assert(items.length <= size_t.max / T.sizeof, "byte length does not overflow");

	return (cast(const(ubyte)*) items.ptr)[0 .. items.length * T.sizeof];
}

// The shard `hash` selects, from its top bits: a shard's table indexes by its low ones, which a shard chosen from them would cluster.
private Shard!T* shardOf(T, Id)(ref const Interner!(T, Id) interner, ulong hash) @trusted {
	auto shards = cast(Shard!T*) core.atomic.atomicLoad(interner.shards.asShared);
	assert(shards !is null, "shards are allocated");
	assert((hash >> (64 - shardBits)) < shardCount, "shard index within shardCount");

	return &shards[hash >> (64 - shardBits)];
}

// Allocates the shards and the directory if no thread has yet.
// False on refusal.
private bool ready(T, Id)(ref Interner!(T, Id) interner) @trusted {
	if (core.atomic.atomicLoad(interner.shards.asShared) !is null) return true;
	interner.setup.lockForWriting();
	scope(exit) interner.setup.unlockForWriting();
	if (interner.shards !is null) return true;
	auto directory = cast(const(T)[]**) fp.pointer.allocator(null, directoryEntries * (const(T)[]*).sizeof);
	if (directory is null) return false;
	fp.lifecycle.fill((cast(ubyte*) directory)[0 .. directoryEntries * (const(T)[]*).sizeof], cast(ubyte) 0);
	auto shards = cast(Shard!T*) fp.pointer.allocator(null, shardCount * Shard!T.sizeof);
	if (shards is null) {
		cast(void) fp.pointer.allocator(directory, 0);
		return false;
	}
	foreach (i; 0 .. shardCount) shards[i] = Shard!T.init;
	interner.pages = directory;
	// Published last: a thread that sees the shards sees the directory too.
	core.atomic.atomicStore(interner.shards.asShared, cast(shared(Shard!T*)) shards);

	assert(interner.pages !is null, "page directory allocated");
	assert(interner.shards !is null, "shards allocated");
	return true;
}

// O(1) structural check on a shard held under its read or write lock.
private bool shardValid(T)(const Shard!T* shard) @trusted {
	if (shard is null) return false;
	if (!shard.table.isNull && !fp.hashtable.valid(shard.table)) return false;
	if (shard.chunks.size == 0) return shard.used == 0;
	return shard.used <= fp.pointer.size(shard.chunks[shard.chunks.size - 1]);
}

// Takes the next id, allocating its page if no thread has yet; `refused`, taking no id, if refused or out of ids.
private uint takeId(T, Id)(ref Interner!(T, Id) interner) @trusted {
	assert(interner.pages !is null, "page directory is allocated");

	for (;;) {
		immutable id = core.atomic.atomicLoad(interner.next);
		if (id >= maxIds) return refused;
		auto page = &interner.pages[id >> pageBits];
		if (core.atomic.atomicLoad((*page).asShared) is null) {
			interner.setup.lockForWriting();
			if (*page is null) {
				immutable bytes = pageEntries * (const(T)[]).sizeof;
				auto fresh = cast(const(T)[]*) fp.pointer.allocator(null, bytes);
				if (fresh is null) {
					interner.setup.unlockForWriting();
					return refused;
				}
				fp.lifecycle.fill((cast(ubyte*) fresh)[0 .. bytes], cast(ubyte) 0);
				core.atomic.atomicStore((*page).asShared, cast(shared(const(T)[]*)) fresh);
			}
			interner.setup.unlockForWriting();
		}
		assert(interner.pages[id >> pageBits] !is null, "page for id is allocated");
		if (core.atomic.cas(&interner.next, id, id + 1)) {
			assert(id < maxIds, "claimed id within maxIds");
			return id;
		}
	}
}

// Allocates storage in `shard` for `items` plus a trailing `T.init`, returning its pointer and whether a dedicated chunk was used.
private ShardCopy!T copyIntoShard(T)(Shard!T* shard, const(T)[] items) @trusted {
	assert(shard !is null, "shard is non-null");
	assert(bc.spinlock.isLockedForWriting(shard.lock), "shard lock is write-held");
	assert(shard.shardValid, "copyIntoShard needs a valid shard");

	bool overflow;
	overflow = false;
	immutable needItems = core.checkedint.addu(items.length, 1, overflow);
	immutable needBytes = core.checkedint.mulu(needItems, T.sizeof, overflow);
	if (overflow) return ShardCopy!T.init;
	immutable oversized = needBytes > chunkBytes;
	T* copy;
	if (oversized) {
		auto dedicated = fp.pointer.allocate!T(needItems);
		if (dedicated is null) return ShardCopy!T.init;
		// Insert before the active tail chunk so its remaining space stays usable.
		immutable inserted = shard.chunks.size > 0
			? shard.chunks.insert(0, dedicated)
			: shard.chunks.pushBack(dedicated);
		if (!inserted) {
			fp.pointer.free(dedicated);
			return ShardCopy!T.init;
		}
		if (shard.chunks.size == 1) shard.used = needItems;
		copy = dedicated;
	} else {
		immutable chunks = shard.chunks.size;
		immutable fresh = chunks == 0 || shard.used + needItems > fp.pointer.size(shard.chunks[chunks - 1]);
		if (fresh) {
			auto chunk = fp.pointer.allocate!T(chunkBytes / T.sizeof);
			if (chunk is null) return ShardCopy!T.init;
			if (!shard.chunks.pushBack(chunk)) {
				fp.pointer.free(chunk);
				return ShardCopy!T.init;
			}
			shard.used = 0;
		}
		copy = shard.chunks[shard.chunks.size - 1] + shard.used;
		assert(shard.used + needItems <= fp.pointer.size(shard.chunks[shard.chunks.size - 1]), "copy fits in tail chunk");
	}
	if (items.length) fp.lifecycle.copy(copy[0 .. items.length], items);
	copy[items.length] = T.init;

	assert(copy[items.length] == T.init, "trailing terminator written");
	assert(shard.shardValid, "copyIntoShard leaves the shard valid");
	return ShardCopy!T(copy, oversized);
}

// `intern`, giving the id as a plain number.
private uint internRaw(T, Id)(ref Interner!(T, Id) interner, const(T)[] items) @trusted {
	assert(items.length < uint.max, "sequence length below uint.max");

	if (!interner.ready()) return refused;
	immutable hash = fp.algorithms.hashBytes(items.bytesOf);
	auto shard = interner.shardOf(hash);
	// Most interning finds what another thread interned, which readers do side by side.
	shard.lock.lockForReading();
	assert(shard.shardValid, "internRaw needs a valid shard");
	if (!shard.table.isNull)
		if (auto found = fp.hashtable.find(Ids!(T, Id)(&interner), shard.table, Probe!T(items, cast(uint) hash))) {
			immutable id = found.id;
			shard.lock.unlockForReading();
			return id;
		}
	shard.lock.unlockForReading();
	shard.lock.lockForWriting();
	scope(exit) shard.lock.unlockForWriting();
	assert(shard.shardValid, "internRaw needs a valid shard");
	if (!shard.table.isNull)
		if (auto found = fp.hashtable.find(Ids!(T, Id)(&interner), shard.table, Probe!T(items, cast(uint) hash)))
			return found.id;
	if (shard.table.isNull) {
		shard.table = fp.hashtable.create!Slot();
		if (shard.table.isNull) return refused;
	}

	auto copied = shard.copyIntoShard(items);
	if (copied.ptr is null) return refused;
	// One lookup finds the sequence or places it: a placed slot is `notInterned`, standing for the copy, until the id is taken.
	auto view = Ids!(T, Id)(&interner, copied.ptr[0 .. items.length]);
	auto stored = fp.hashtable.insert(view, shard.table, Slot(notInterned, cast(uint) hash));
	if (stored is null) return refused;
	assert(stored.id == notInterned, "duplicate found after write-lock check");
	immutable id = interner.takeId();
	if (id == refused) {
		fp.hashtable.remove(view, shard.table, Probe!T(view.pending, cast(uint) hash));
		return refused;
	}
	// The page is written first, since the view resolves a stored id through it.
	interner.pages[id >> pageBits][id & pageMask] = copied.ptr[0 .. items.length];
	stored.id = id;
	if (!copied.oversized) shard.used += items.length + 1;

	assert(shard.shardValid, "internRaw leaves the shard valid");
	assert(id < interner.count, "assigned id within count");
	assert(id < maxIds, "assigned id within maxIds");
	assert(interner.pages[id >> pageBits][id & pageMask] == items, "stored page entry matches items");
	return id;
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	static import bc.threadpool;
	import bc.threadpool : run;
	static import fp.testing;

	// More allocations than any one interning takes, so a loop raising the budget always ends.
	private enum size_t budgetLimit = 64;

	private struct Interning {
		Interner!ulong* keys;
		ulong from;
		uint[512] ids;
	}

	private void internMany(void* argument) @trusted {
		auto job = cast(Interning*) argument;
		foreach (i, ref id; job.ids) {
			ulong[2] key = [(job.from + i) % 700, 0];
			id = (*job.keys).intern(key[]);
		}
	}
}

@system unittest {
	Interner!ulong keys;
	scope(exit) free(keys);
	auto pool = bc.threadpool.create(4);
	assert(pool !is null, "thread pool created");
	scope(exit) bc.threadpool.free(pool);
	Interning[8] jobs;
	bc.threadpool.Job[8] work;
	foreach (i, ref job; jobs) {
		job.keys = &keys;
		job.from = i * 100;
		work[i] = bc.threadpool.Job(&internMany, &job);
	}
	assert(pool.run(work[]), "pool ran all interning jobs");
	assert(keys.count == 700, "all 700 distinct keys interned");
	assert(keys.validateInvariants, "parallel interning leaves the interner valid");
	foreach (ref job; jobs)
		foreach (i, id; job.ids) {
			assert(id != refused, "interning succeeded");
			assert(keys.items(id)[0] == (job.from + i) % 700, "interned item matches key");
			ulong[2] key = [(job.from + i) % 700, 0];
			assert(keys.find(key[]) == id, "find returns matching id");
		}
}

@system unittest {
	Interner!char names;
	scope(exit) free(names);
	// Longer than a chunk, yet within WASI's 64 KiB default stack.
	char[10_000] long_ = 'x';
	immutable big = names.intern(long_[]), empty = names.intern("");
	assert(names.items(big) == long_[], "oversized sequence round-trips");
	assert(names.items(empty).length == 0, "empty sequence has zero length");
	assert(names.intern("") == empty, "re-interning empty returns same id");
	assert(names.validateInvariants, "oversized and empty sequences leave the interner valid");

	// A fresh table per budget refuses each allocation of a first interning in turn, including its page and a long sequence's chunk and chunk-list slot.
	foreach (attempt; 0 .. 2) {
		const(char)[] sequence = attempt == 0 ? "a" : long_[];
		for (size_t budget = 0;; ++budget) {
			assert(budget < budgetLimit, "some budget lets the first interning succeed");
			Interner!char fresh;
			scope(exit) free(fresh);
			auto previous = fp.testing.limitAllocations(budget);
			immutable id = fresh.intern(sequence);
			fp.testing.restoreAllocator(previous);
			if (id != refused) {
				assert(id == 0, "first interned id is 0");
				assert(fresh.items(id) == sequence, "interned sequence matches input");
				assert(fresh.validateInvariants, "a budgeted interning leaves the interner valid");
				break;
			}
			assert(fresh.count == 0, "refused intern leaves count at 0");
			assert(fresh.find(sequence) == notInterned, "refused sequence not found");
			assert(fresh.validateInvariants, "a refused interning leaves the interner valid");
			assert(fresh.intern(sequence) == 0, "subsequent intern succeeds after refusal");
		}
	}

	Interner!char rationed;
	scope(exit) free(rationed);
	foreach (i; 0 .. 50) {
		char[8] name;
		foreach (letter; 0 .. 8) name[letter] = cast(char) ('a' + (i >> (letter % 4)) % 26);
		name[7] = cast(char) ('0' + i % 10);
		for (size_t budget = 0;; ++budget) {
			assert(budget < budgetLimit, "some budget lets the interning succeed");
			immutable before = rationed.count;
			auto previous = fp.testing.limitAllocations(budget);
			immutable id = rationed.intern(name[]);
			fp.testing.restoreAllocator(previous);
			if (id != refused) {
				assert(rationed.items(id) == name[], "interned name matches");
				break;
			}
			assert(rationed.count == before, "refused intern leaves count unchanged");
			assert(rationed.find(name[]) == notInterned, "refused name not found");
		}
	}
	assert(rationed.validateInvariants, "rationed interning leaves the interner valid");
}
