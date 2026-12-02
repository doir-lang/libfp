/// Input and output, organized into `fp.io.file` (paths, whole files, and memory mappings), `fp.io.descriptor` (raw descriptors and pipes), `fp.io.console` (printing, `abort`, and ANSI setup), `fp.io.library` (dynamic shared-library loading and symbol lookup), and `fp.io.reader` (buffered and interactive line/word/token reading).
/// Importing `fp.io` re-exports all five submodules.
///
/// Examples:
/// ---
/// import fp.string : size;
/// auto text = readFile("dub.json");
/// assert(!text.isNull);
/// assert(text.get.size > 0);
/// fp.string.free(text.get);
/// auto mapped = map("dub.json");
/// assert(!mapped.isNull);
/// assert(mapped.get.bytes.length > 0);
/// mapped.get.free();
/// ---
module fp.io;

public import fp.io.console;
public import fp.io.descriptor;
public import fp.io.file;
public import fp.io.library;
public import fp.io.reader;
