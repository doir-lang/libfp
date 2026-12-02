# libfp

A `-betterC` D library of fat-pointer containers and systems primitives.
Allocations hide a small header (a pointer-type tag, size, and for dynarrays/hash tables, capacity/config) immediately before the first element.
Containers are exposed as zero-cost 1-word typed handles (`DynamicArray!T`, `String`, `HashTable!T`, `Rope`) operated on by free functions with explicit `scope(exit) free(...)` cleanup, while `fp.pointer` provides the raw `T*` fat-pointer allocator underneath.

## File Map

Files are listed in recommended reading order: foundational primitives first, building up to higher-level containers, I/O, and the umbrella re-export.

### Core Library (`source/fp/`)

| File | Module | What Lives Here |
| --- | --- | --- |
| [source/fp/pointer.d](source/fp/pointer.d) | `fp.pointer` | Low-level fat-pointer allocator: `allocate`, `resize`, `free`, stack storage (`Array!(T, N)`, `allocateOnStack`), and `valid`/`validateInvariants`/`size`. |
| [source/fp/lifecycle.d](source/fp/lifecycle.d) | `fp.lifecycle` | Element lifetime protocol (`isBitMoveable`, `moveInto`, `copyInto`, `swapInto`, `endLifetime`), `-betterC` `copy`/`fill`, structural `equal`/`contentHash` (padding-safe), and `Owned!T` for raw `fp.pointer` allocations. |
| [source/fp/dynarray.d](source/fp/dynarray.d) | `fp.dynarray` | Growable contiguous array `DynamicArray!T` (`create`, `reserve`, `pushBack`, `pushFront`, `insert`, `removeAt`, `removeRange`, `swapRemove`, `takeFrontAmortized`, `retain`, `unique`, `clone`, `free`). |
| [source/fp/algorithms/package.d](source/fp/algorithms/package.d) | `fp.algorithms` | Alignment (`alignUp`), float bit helpers (`floatToBits`, `floatFromBits`), and umbrella re-export of `fp.algorithms.*`. |
| [source/fp/algorithms/hash.d](source/fp/algorithms/hash.d) | `fp.algorithms.hash` | Hashing (`chainStart`, `hashShortBytes`, `combine`, `hashBytes`). |
| [source/fp/algorithms/random.d](source/fp/algorithms/random.d) | `fp.algorithms.random` | Seeded `Random` (xoshiro256**), `createRandom`, `nextRandom`, `randomBelow`, `randomChance`, `randomFraction`, and `shuffle`. |
| [source/fp/algorithms/search.d](source/fp/algorithms/search.d) | `fp.algorithms.search` | Linear (`find`, `findIf`, `contains`) and binary (`lowerBound`, `upperBound`, `findSorted`) searching. |
| [source/fp/algorithms/sort.d](source/fp/algorithms/sort.d) | `fp.algorithms.sort` | Sorting (`sortUnique`, `radixSort`) and permutations (`applyPermutation`, `invertPermutation`). |
| [source/fp/algorithms/diff.d](source/fp/algorithms/diff.d) | `fp.algorithms.diff` | Myers' O(ND) linear-space `commonSubsequence`. |
| [source/fp/pagedarray.d](source/fp/pagedarray.d) | `fp.pagedarray` | Address-stable growable array of fixed-size pages (`PagedArray`, `PagedArrayOf!T`) whose elements never move on append. |
| [source/fp/hashtable.d](source/fp/hashtable.d) | `fp.hashtable` | Hopscotch-hashing open-addressing hash table `HashTable!T` parameterized by a key `View` (`Set!T` or handle views). |
| [source/fp/string/ascii.d](source/fp/string/ascii.d) | `fp.string.ascii` | ASCII character classes (`isDigit`, `isHexDigit`, `isLetter`, `isWhitespace`) and case-folding / case-insensitive comparison. |
| [source/fp/string/utf.d](source/fp/string/utf.d) | `fp.string.utf` | UTF-8 `encode`/`decode`, validation, UTF-16 conversion (`utf16`, `fromUtf16`), codepoint iteration, and Unicode range tables. |
| [source/fp/string/numbers.d](source/fp/string/numbers.d) | `fp.string.numbers` | Integer and floating-point formatting into a buffer (`formatUnsigned`, `formatSigned`, `formatHex`) or a `String` (`appendUnsigned`, `appendSigned`, `appendHex`, `appendFloat`), and parsing (`parseUnsigned`, `parseSigned`, `parseFloat`, `hexDigitValue`). |
| [source/fp/string/package.d](source/fp/string/package.d) | `fp.string` | Null-terminated dynamic `String` on top of `fp.dynarray`: `isStringLike`, `slice`, `sliceTerminated`, searching, trimming, splitting, line breaks, `clone`, `joined`, `format`, `append`, `replace*`. |
| [source/fp/tree.d](source/fp/tree.d) | `fp.tree` | Bounded tree traversals over any tree `View` (`walk`, and `nodes` in pre-, in- or postorder), `ancestors`, depth/height/count, `find`, structural `equal`, `copySubtree`, `removeSubtree`, `validateInvariants`, and AVL `balance`/`join`/`split`. |
| [source/fp/rope.d](source/fp/rope.d) | `fp.rope` | Persistent immutable text `Rope` with reference-counted leaves and O(log n) edits and line lookups. |
| [source/fp/io/package.d](source/fp/io/package.d) | `fp.io` | Umbrella re-export of `fp.io.file`, `fp.io.descriptor`, `fp.io.console`, `fp.io.library`, and `fp.io.reader`. |
| [source/fp/io/file.d](source/fp/io/file.d) | `fp.io.file` | Paths (`directoryOf`, `joinPath`), whole-file I/O (`OpenMode`, `readFile`, `writeFile`, `removeFile`), and memory-mapped files (`MappedFile` from `map`, `WritableMappedFile` from `mapForWriting`, `sync`, `free`). |
| [source/fp/io/descriptor.d](source/fp/io/descriptor.d) | `fp.io.descriptor` | Raw descriptors (`openFile`, `readSome`, `writeSome`, `writeAll`, `rewind`, `close`) and `Pipe` / `createPipe`. |
| [source/fp/io/console.d](source/fp/io/console.d) | `fp.io.console` | Standard descriptors (`Console`), `print`, `abort`, and `enableAnsiColorsAndUTF8`. |
| [source/fp/io/library.d](source/fp/io/library.d) | `fp.io.library` | Dynamic shared-library loading (`Library`, `loadShared`, `loadFirstFound`, `loadCurrentExecutable`, `lookup`, `close`), reporting failure through `lastError`. |
| [source/fp/io/reader.d](source/fp/io/reader.d) | `fp.io.reader` | Buffered line/word/token `Reader`, `Split`, `History`, and interactive terminal line editing. |
| [source/fp/testing.d](source/fp/testing.d) | `fp.testing` | `-betterC` test runner (`runTests`), allocation-refusal testing (`limitAllocations`), abort and breakpoint testing, and temporary/scratch file helpers. |
| [source/fp/package.d](source/fp/package.d) | `fp` | Public umbrella import re-exporting every `fp.*` module. |

### Tests & Tooling (`tests/`, `tools/`)

| File | What Lives Here |
| --- | --- |
| [tests/runner.d](tests/runner.d) | Explicit module list passed to `fp.testing.runTests` under `-betterC` (and druntime `main` when `LibfpCoverage` is set). |
| [tools/lint.py](tools/lint.py) | Enforces `AGENTS.md` rules (layering, naming, wrappers, function size, recursion bounds, comment formatting). |
| [tools/doctest.py](tools/doctest.py) | Compiles and runs every DDoc `---` example under `-betterC` and checks documentation completeness. |
| [tools/coverage.py](tools/coverage.py) | Builds plain D with `-cov` and prints per-module line coverage. |
| [tools/wasi.py](tools/wasi.py) | Builds and runs the `wasm32-wasip1-threads` unittest suite under Node or a local server. |
| [tests/wasi/](tests/wasi/) | Browser and Node WASI test harness (`run.mjs`, `node.mjs`, `main.mjs`, `env.mjs`, `thread.mjs`, `index.html`). |

## Imports

`import fp;` brings in every module, so `fp.dynarray.pushBack(arr, 1)` and `fp.string.free(text)` both work.
The names several modules share (`free`, `size`, `create`, `capacity`, `find`, `insert`, ...) are ambiguous unqualified and must be written with their module (or a short module alias such as `import str = fp.string;`).
Importing one module on its own, `import fp.dynarray;`, gives its names unqualified but leaves the other layers out of scope until they are imported too.

## Building

Requires [dub](https://dub.pm) and LDC.
DMD is refused at compile time by a `static assert` in `fp.pointer`, which covers everything built on libfp too: the stack it serves (Mizu, and the DOIR compiler on top of it) is LDC-only, and the `allocateOnStack` mixin needs a real `alloca()` call that DMD cannot emit under `-betterC` ([dlang/dmd#18276](https://github.com/dlang/dmd/issues/18276)).
`-version=FpAllowDMD` lowers the error for tools that only analyse the sources (`dmd -o-` syntax checks, ddoc) and never run what they build.

```sh
dub build --config=library --compiler=ldc2   # build the static library
dub test --compiler=ldc2                     # build and run the unittests
```

## Testing

`-betterC` has no unittest runner of its own, so [tests/runner.d](tests/runner.d) hands its module list to `fp.testing.runTests`, which walks each with `__traits(getUnitTests)` and calls the tests itself.
It reports each module and test index to `stderr` as it goes — `stderr` is unbuffered, so a test that hangs or aborts still leaves a record of how far the run got — and prints the total at the end.

The `unittest` configuration is the default for `dub test`, so a bare `dub test --compiler=ldc2` picks up the runner.
Note that `dub test -c` with a *non-default* configuration substitutes dub's own druntime-based `main`, which registers nothing under `-betterC` and then reports success having run no tests; build and run such a configuration directly instead.

## WebAssembly

```sh
python3 tools/wasi.py --serve    # build for wasm32-wasi and serve a page that runs the tests in a browser
python3 tools/wasi.py --node     # build and run the same tests headlessly under Node
```

The script builds the unittests with LDC for `wasm32-wasip1-threads`, linking against [wasi-sdk](https://github.com/WebAssembly/wasi-sdk)'s libc, which it downloads into `bin/wasi-sdk` on first use (or set `WASI_SYSROOT` and `WASI_BUILTINS`).
The tests run through [@bjorn3/browser_wasi_shim](https://github.com/bjorn3/browser_wasi_shim)'s WASI, whose in-memory filesystem gives the file tests an empty `/tmp`, and [@emnapi/wasi-threads](https://github.com/toyobayashi/emnapi/tree/main/packages/wasi-threads); the script installs both into `bin/wasi`, where the page and [tests/wasi/node.mjs](tests/wasi/node.mjs) import them alike, so CI covers the browser path's WASI layer too.
[tests/wasi/run.mjs](tests/wasi/run.mjs) runs the tests on a worker, which reports its output and exit status over a `BroadcastChannel`, and `--serve` sends the cross-origin isolation headers that the build's shared memory needs.
Output arrives a line at a time.
A failed assertion aborts, which in wasm is a trap; the runner reports it as exit status 134.

## Coverage

```sh
python3 tools/coverage.py        # per-module summary
python3 tools/coverage.py -v     # ... and every uncovered line
```

`-cov` records its line counts through druntime, which `-betterC` does not have, so the script builds the same sources and the same tests as ordinary D — `tests/runner.d` supplies a druntime `main` when `LibfpCoverage` is set, and disables druntime's own test pass so the tests still run exactly once.
It asks `dub describe` where the sources and import paths are rather than repeating `dub.json`, and drops any dependency's `.lst` files from the report so the numbers cover libfp only.

## Checks

`python3 tools/doctest.py` compiles and runs every documentation example and reports public definitions missing documentation or an example.
`python3 tools/lint.py` checks the layering, naming and wrapper rules of [AGENTS.md](AGENTS.md); every library built on libfp keeps a copy with its own `CONFIG`.
Both run in CI.
