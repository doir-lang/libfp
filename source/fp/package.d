/// libfp: fat pointers and the containers built on them, for `-betterC` D.
/// `import fp;` pulls in every module; each can also be imported on its own.
/// Several modules define the same names — `append`, `back`, `capacity`, `clear`, `clone`, `concatenate`, `contains`, `copy`, `create`, `empty`, `equal`, `find`, `free`, `grow`, `insert`, `isView`, `lineBreakCount`, `lineEnd`, `lineOf`, `lineStart`, `map`, `mapForWriting`, `pushBack`, `removeLast`, `reserve`, `resize`, `shrinkToFit`, `size`, `slice`, `split`, `Split`, `valid`, `validateInvariants` — so an unqualified call to one of them is ambiguous and must be qualified with its module.
///
/// Examples:
/// ---
/// import fp;
///
/// fp.dynarray.DynamicArray!int numbers;
/// assert(numbers.pushBack(1));
/// numbers.free();
///
/// auto text = fp.string.clone("hi").get;
/// assert(text.size == 2);
/// text.free();
///
/// assert(hashBytes(cast(const(ubyte)[]) "hi") != hashShortBytes(cast(const(ubyte)[]) "hi"));
/// ---
module fp;

public import fp.algorithms;
public import fp.algorithms.diff;
public import fp.algorithms.hash;
public import fp.algorithms.random;
public import fp.algorithms.search;
public import fp.algorithms.sort;
public import fp.dynarray;
public import fp.hashtable;
public import fp.io;
public import fp.io.console;
public import fp.io.descriptor;
public import fp.io.file;
public import fp.io.reader;
public import fp.lifecycle;
public import fp.pagedarray;
public import fp.pointer;
public import fp.rope;
public import fp.string;
public import fp.string.ascii;
public import fp.string.numbers;
public import fp.string.utf;
public import fp.testing;
public import fp.tree;
