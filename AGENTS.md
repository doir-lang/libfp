# Agent guidelines for libfp

`libfp` is the bottom of the DOIR stack: fat pointers, dynamic arrays, strings, hash tables, files, ropes, and lifecycle helpers under `-betterC` on LDC.
Read `STYLE.md` before writing or reviewing code.

## Commands

| Check | Command |
| --- | --- |
| Unittests | `dub test --compiler=ldc2` |
| Documentation examples | `python3 tools/doctest.py` |
| Layering, naming, style | `python3 tools/lint.py` |
| Coverage | `python3 tools/coverage.py` |
| wasm32-wasi | `python3 tools/wasi.py --node` |

`tools/lint.py` and `tools/doctest.py` enforce the mechanical rules (imports, naming (in DDoc examples and README code too), assert messages, member functions and `private` members, `bool` and `out` parameters, test annotations and module order, packed conditionals, tab indentation, layering, 70-line functions, recursion bounds, comment formatting and length, Python docstrings and ordering, and public DDoc examples); `python3 tools/lint.py --review` also lists, without failing, findings that need a reader's judgment.

## Toolchain and `-betterC` gotchas

- **LDC only.** `fp.pointer` refuses DMD with a `static assert`.
- **`tests/runner.d` is explicit.** `-betterC` has no unittest runner, so add every new module with unittests to `tests/runner.d` or its tests silently do not run.
- **No `Nullable` of a slice.** Return `std.typecons.Nullable` only of a struct or pointer, never a slice or non-aggregate value; otherwise `toHash` pulls in druntime and breaks `-betterC` / MSVC linking.
- **`@nogc nothrow:` propagation.** Do not repeat `@nogc nothrow` on declarations covered by a label (including inside `version` and `static if`), but members of non-template structs/unions and hooks of non-template structs inside functions or `unittest` must state them explicitly.

## Layering

`libfp` is the bottom of the stack: `bc-threads` builds on it; `libdiagnose`, `libECRS`, `Mizu` and `bc-fetch` on those; `DOIRcore` and `DOIR` on all of them.

- Put code in the lowest library that has everything it needs.
- Only `libfp`, `bc-threads`, `bc-fetch` and Mizu's FFI layer (`mizu.ffi`) import `core.sys.*` or `core.stdc.*`, or call OS APIs; everything above reaches the OS and C runtime through `libfp`.
- Hold owned raw `fp.pointer` memory in a struct through `fp.lifecycle.Owned` rather than hand-written `finalize` and `copyTo` hooks; typed containers (`DynamicArray!T`, `String`, `HashTable!T`, `Rope`) declare their own lifecycle hooks directly.
- Compare and hash values through `fp.lifecycle.equal` and `fp.lifecycle.contentHash`, never `memcmp` or hashing raw struct bytes (padding is in them).
- When a pattern moves into a lower library, add the old pattern to `PUSHED` in every package's `tools/lint.py` with the replacement as its hint.

## Verification and bugs

- Give every data structure with invariants a `validateInvariants` function asserted at write and read boundaries (`python3 tools/lint.py --report` prints asserts per function).
- Give every stateful structure or input function a seeded test using `fp.algorithms.Random` and `fp.testing.limitAllocations`, checking against a simple model and verifying refused calls leave arguments unchanged.
- Put test-only helpers inside `version(unittest)` in D and in test files in Python; prefer merging new cases into existing tests covering the same section.
- Keep test coverage as close to 100% as possible (`python3 tools/coverage.py`); every uncovered line needs a reason.
- If you find a bug while working, fix it with a test that would have caught it rather than only reporting it, unless the fix would take a long time.
