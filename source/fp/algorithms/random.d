/// Seeded pseudo-random numbers (xoshiro256**) and shuffling, for tests and simulations that replay from a seed.
/// It is not for secrets: its output is predictable.
///
/// Examples:
/// ---
/// Random random = createRandom(7);
/// assert(randomBelow(random, 6) < 6);
/// int[4] values = [0, 1, 2, 3];
/// shuffle(random, values[]);
/// ---
module fp.algorithms.random;

static import core.bitop;
static import fp.lifecycle;


@nogc nothrow:


/// A seeded pseudo-random generator (xoshiro256**), for tests and simulations that replay from a seed.
/// It is not for secrets: its output is predictable.
/// Make one with `createRandom`: a default-initialized one is all zeros, which would only ever yield zero, so `nextRandom` asserts against it.
///
/// Examples:
/// ---
/// Random first = createRandom(7), second = createRandom(7);
/// assert(nextRandom(first) == nextRandom(second));
/// ---
struct Random {
	/// Internal 256-bit xoshiro256** generator state.
	ulong[4] state;
}

/// A generator whose sequence `seed` alone decides, the same on every platform.
/// Every seed, zero included, gives a usable one (SplitMix64 fills the state).
///
/// Params:
///   seed = Pseudo-random generator seed.
///
/// Returns: Deterministically seeded `Random` generator.
///
/// Examples:
/// ---
/// Random random = createRandom(0);
/// assert(nextRandom(random) == 0x99EC5F36CB75F2B4);
/// ---
Random createRandom(ulong seed) {
	Random random;
	foreach (ref word; random.state) {
		seed += 0x9E3779B97F4A7C15;
		ulong mixed = seed;
		mixed = (mixed ^ (mixed >> 30)) * 0xBF58476D1CE4E5B9;
		mixed = (mixed ^ (mixed >> 27)) * 0x94D049BB133111EB;
		word = mixed ^ (mixed >> 31);
	}

	// xoshiro256** never leaves the all-zero state, so a seed that reached it would give only zeros.
	assert(validateInvariants(random), "PRNG state must never be all zeros");
	return random;
}

/// The next 64 bits of `random`'s sequence.
///
/// Params:
///   random = Pseudo-random generator state.
///
/// Returns: Next 64-bit pseudorandom unsigned integer.
///
/// Examples:
/// ---
/// Random random = createRandom(1);
/// assert(nextRandom(random) != nextRandom(random));
/// ---
ulong nextRandom(ref Random random) {
	assert(validateInvariants(random), "Random not made by createRandom");

	immutable result = core.bitop.rol(random.state[1] * 5, 7) * 9;
	immutable shifted = random.state[1] << 17;
	random.state[2] ^= random.state[0];
	random.state[3] ^= random.state[1];
	random.state[1] ^= random.state[2];
	random.state[0] ^= random.state[3];
	random.state[2] ^= shifted;
	random.state[3] = core.bitop.rol(random.state[3], 45);

	assert(validateInvariants(random), "PRNG state must never be all zeros");
	return result;
}

/// A number from 0 up to but not including `bound`, each equally likely; `bound` must not be zero.
///
/// Params:
///   random = Pseudo-random generator state.
///   bound = Nonzero exclusive upper bound.
///
/// Returns: Uniformly distributed integer in `0 .. bound`.
///
/// Examples:
/// ---
/// Random random = createRandom(1);
/// assert(randomBelow(random, 6) < 6);
/// ---
size_t randomBelow(ref Random random, size_t bound) {
	assert(bound != 0, "a range of no numbers has none to draw");

	// The lowest `2^64 % bound` values are rejected so every remainder is as likely.
	immutable ulong rejected = (0 - cast(ulong) bound) % bound;
	// Not a loop over input: each draw is kept with probability over a half, so it ends with certainty, after two draws on average.
	for (;;) {
		immutable drawn = nextRandom(random);
		if (drawn >= rejected) return cast(size_t) (drawn % bound);
	}
}

/// True `numerator` times in `denominator`, which must not be zero or less than `numerator`.
///
/// Params:
///   random = Pseudo-random generator state.
///   numerator = Number of favorable outcomes (at most `denominator`).
///   denominator = Nonzero total number of equally likely outcomes.
///
/// Returns: True with probability `numerator / denominator`.
///
/// Examples:
/// ---
/// Random random = createRandom(1);
/// assert(randomChance(random, 1, 1));
/// assert(!randomChance(random, 0, 4));
/// ---
bool randomChance(ref Random random, size_t numerator, size_t denominator) {
	assert(numerator <= denominator, "a chance is at most certain");
	assert(denominator > 0, "a chance needs outcomes to choose among");

	return randomBelow(random, denominator) < numerator;
}

/// A number from 0 to 1, both included, drawn from 2^53 evenly spaced values so every one is exactly representable as a `double`.
///
/// Params:
///   random = Pseudo-random generator state.
///
/// Returns: Uniformly distributed `double` in `[0, 1]`.
///
/// Examples:
/// ---
/// Random random = createRandom(1);
/// immutable fraction = randomFraction(random);
/// assert(fraction >= 0);
/// assert(fraction <= 1);
/// ---
double randomFraction(ref Random random) {
	enum mantissaBits = double.mant_dig;
	enum ulong largest = (1UL << mantissaBits) - 1;
	immutable drawn = nextRandom(random) >> (64 - mantissaBits);
	immutable fraction = cast(double) drawn / cast(double) largest;

	assert(fraction >= 0, "a fraction is at least 0");
	assert(fraction <= 1, "a fraction is at most 1");
	return fraction;
}

/// Randomly permutes `values` in place (Fisher-Yates), drawing from `random`.
/// It cannot fail.
///
/// Params:
///   random = Pseudo-random generator state.
///   values = Slice shuffled in place.
///
/// Examples:
/// ---
/// Random random = createRandom(1);
/// int[4] values = [0, 1, 2, 3];
/// shuffle(random, values[]);
/// ---
void shuffle(T)(ref Random random, T[] values) {
	if (values.length <= 1) return;
	foreach_reverse (i; 1 .. values.length) {
		immutable other = randomBelow(random, i + 1);
		fp.lifecycle.swapInto(values[i], values[other]);
	}
}

/// Whether `random` holds a usable non-zero xoshiro256** state (as `createRandom` produces).
///
/// Params:
///   random = Pseudo-random generator state to validate.
///
/// Returns: True if at least one state word is non-zero.
///
/// Examples:
/// ---
/// assert(!validateInvariants(Random.init));
/// assert(validateInvariants(createRandom(0)));
/// ---
bool validateInvariants(const Random random) {
	return (random.state[0] | random.state[1] | random.state[2] | random.state[3]) != 0;
}


// --- tests -------------------------------------------------------------------

@system unittest {
	Random random = createRandom(0);
	assert(random.state[0] == 0xE220A8397B1DCDAF, "SplitMix64 fills the state from the seed");
	assert(nextRandom(random) == 0x99EC5F36CB75F2B4, "the sequence matches reference xoshiro256**");
	assert(nextRandom(random) == 0xBF6E1F784956452A, "the sequence matches reference xoshiro256**");

	Random same = createRandom(0), other = createRandom(1);
	cast(void) nextRandom(same);
	cast(void) nextRandom(same);
	assert(nextRandom(same) == nextRandom(random), "the same seed gives the same sequence");
	assert(nextRandom(same) != nextRandom(other), "different seeds give different sequences");

	size_t[7] seen;
	foreach (i; 0 .. 7000)
		++seen[randomBelow(random, 7)];
	foreach (count; seen) {
		assert(count > 800, "each value comes up about as often as the others");
		assert(count < 1200, "each value comes up about as often as the others");
	}
	foreach (i; 0 .. 100)
		assert(randomBelow(random, 1) == 0, "a bound of 1 allows only 0");
	assert(randomBelow(random, size_t.max) < size_t.max, "the largest bound is respected");

	size_t hits = 0;
	foreach (i; 0 .. 4000) {
		assert(randomChance(random, 3, 3), "a certain chance always hits");
		assert(!randomChance(random, 0, 3), "an impossible chance never hits");
		hits += randomChance(random, 1, 4);
	}
	assert(hits > 800, "a one-in-four chance hits about a quarter of the time");
	assert(hits < 1200, "a one-in-four chance hits about a quarter of the time");

	size_t[10] tenths;
	double sum = 0;
	foreach (i; 0 .. 10_000) {
		immutable fraction = randomFraction(random);
		assert(fraction >= 0, "a fraction is at least 0");
		assert(fraction <= 1, "a fraction is at most 1");
		++tenths[fraction == 1 ? 9 : cast(size_t) (fraction * 10)];
		sum += fraction;
	}
	foreach (count; tenths) {
		assert(count > 850, "fractions spread evenly over the tenths");
		assert(count < 1150, "fractions spread evenly over the tenths");
	}
	assert(sum / 10_000 > 0.48, "fractions average about a half");
	assert(sum / 10_000 < 0.52, "fractions average about a half");

	// nextRandom returns rol(state[1] * 5, 7) * 9, so inverting 5 and 9 mod 2^64 picks the state giving each endpoint.
	ulong inverse(ulong odd) {
		ulong guess = odd;
		foreach (i; 0 .. 6)
			guess *= 2 - odd * guess;
		return guess;
	}
	Random lowest = createRandom(0), highest = createRandom(0);
	lowest.state[1] = 0;
	highest.state[1] = core.bitop.ror(ulong.max * inverse(9), 7) * inverse(5);
	assert(randomFraction(lowest) == 0, "the lowest draw gives exactly 0");
	assert(randomFraction(highest) == 1, "the highest draw gives exactly 1");

	int[8] deck = [0, 1, 2, 3, 4, 5, 6, 7];
	shuffle(random, deck[]);
	bool[8] present;
	foreach (card; deck)
		present[card] = true;
	foreach (isPresent; present)
		assert(isPresent, "a shuffle keeps every card");
	int[1] single = [42];
	shuffle(random, single[]);
	assert(single[0] == 42, "shuffling one value leaves it");
}
