//! `help name` and `apropos text`. A word defined in the language is documented by its
//! comments: the `\` lines right above it, a `\` comment on its first line and the
//! `( a -- b )` there. A primitive has its line in the table below.
const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Word = vm_mod.Word;
const Error = vm_mod.Error;

const Entry = struct { []const u8, []const u8 };

const kernel = [_]Entry{
    .{ "dup", "( x -- x x )  copy the top item" },
    .{ "drop", "( x -- )  remove the top item" },
    .{ "swap", "( a b -- b a )  exchange the top two" },
    .{ "over", "( a b -- a b a )  copy the second item to the top" },
    .{ "pick", "( n -- x )  copy the item n below the top: 0 pick is dup" },
    .{ "depth", "( -- n )  how many items are on the stack" },
    .{ "+", "( a b -- sum )  add" },
    .{ "-", "( a b -- diff )  subtract" },
    .{ "*", "( a b -- product )  multiply" },
    .{ "/", "( a b -- q )  divide; two whole numbers give a whole number (`7 2 /` is 3)" },
    .{ "mod", "( a b -- r )  remainder of whole numbers" },
    .{ "gcd", "( a b -- g )  greatest common divisor" },
    .{ "lcm", "( a b -- l )  least common multiple" },
    .{ "sort", "( vec -- sorted )  in the order of `<`" },
    .{ "sort-by", "( vec keys -- vec' )  the items in the order of their keys; equal keys keep their order" },
    .{ "ident?", "( str -- ? )  a name: a letter, then letters, digits and _" },
    .{ "ratio", "( n d -- n/d )  the exact fraction" },
    .{ "exact", "( x -- x' )  a decimal as the fraction it stands for (0.9 is 9/10)" },
    .{ "floor", "( x -- n )  the whole number not above x" },
    .{ "numerator", "( n -- int )  the upper part of a fraction" },
    .{ "denominator", "( n -- int )  the lower part of a fraction" },
    .{ "=", "( a b -- ? )  equal in value" },
    .{ "<", "( a b -- ? )  a is less than b" },
    .{ "and", "( a b -- c )  both" },
    .{ "or", "( a b -- c )  either" },
    .{ "not", "( a -- b )  the opposite" },
    .{ "nil", "( -- nil )  no value" },
    .{ "true", "( -- ? )  truth" },
    .{ "false", "( -- ? )  falsehood" },
    .{ "call", "( quot -- )  run a quotation" },
    .{ "curry", "( x quot -- quot' )  quot' pushes x, then runs quot" },
    .{ "length", "( seq -- n )  items in any collection, or bytes in a string" },
    .{ "top-index", "( coll -- i )  the index of the item `pop` would take: the last, or the first of a list" },
    .{ "concat", "( a b -- c )  two strings, vectors, lists, arrays, maps or sets joined; sorted, or a list, if a is" },
    .{ "get", "( coll key -- x )  at a position (below 0 from the end), under a key or in a field; an error if nothing" },
    .{ "set", "( coll x key -- coll' )  x at an index, key or field; a buffer is changed and left" },
    .{ "rem", "( coll key -- coll' )  without the item at an index, a map's key or a set's member" },
    .{ "index", "( coll x -- key )  the index or a key of x, or where it starts in a string; nil if absent" },
    .{ "mark>list", "( ... -- list )  what was pushed since the mark" },
    .{ "mark>sorted-map", "( k v ... -- map )  the keys and values since the mark, sorted by key" },
    .{ "mark>sorted-set", "( x ... -- set )  the values since the mark, sorted" },
    .{ ">list", "( vec -- list )  the same items as a list; `>vec` goes back" },
    .{ ">sorted-map", "( map -- map' )  the same entries, in the order of their keys" },
    .{ ">sorted-set", "( vec -- set )  the items of a vector or set, each once, in order" },
    .{ "lazy-seq", "( '( -- coll ) -- seq )  a sequence the quotation gives when it is first asked for an item; or a collection as such a sequence" },
    .{ "lazy-map", "( seq quot -- seq' )  what `map` does for a lazy sequence" },
    .{ "lazy-filter", "( seq quot -- seq' )  what `filter` does for a lazy sequence" },
    .{ "lazy-take-while", "( seq quot -- seq' )  what `take-while` does for a lazy sequence" },
    .{ "lazy-take", "( seq n -- seq' )  what `take` does for a lazy sequence" },
    .{ "lazy-zip", "( a b -- seq )  what `zip` does for a lazy sequence" },
    .{ "lazy-iterate", "( x quot -- seq )  what `iterate` does" },
    .{ "empty?", "( coll -- ? )  is there nothing in it" },
    .{ "from", "( coll key -- coll' )  of a sorted map or set, what is at key or later" },
    .{ "after", "( coll key -- coll' )  of a sorted map or set, what is later than key" },
    .{ "until", "( coll key -- coll' )  of a sorted map or set, what is before key" },
    .{ "lowest", "( coll -- key )  the first key of a sorted map, or member of a sorted set" },
    .{ "highest", "( coll -- key )  the last key of a sorted map, or member of a sorted set" },
    .{ "has?", "( coll x -- ? )  a member of a vector, set or array, a key of a map, a part of a string" },
    .{ "add", "( coll x -- coll' )  a vector with x at the end, a list with x at the front, or a set with x in it" },
    .{ "remove", "( coll x -- coll' )  without a set's member, a map's key, or a vector's items equal to x" },
    .{ "substr", "( s start len -- sub )  part of a string" },
    .{ ">str", "( x -- s )  as `.` would print it" },
    .{ "str>int", "( s -- n )  read a whole number" },
    .{ ".", "( x -- )  print, then a space" },
    .{ "print", "( x -- )  print" },
    .{ "cr", "( -- )  new line" },
    .{ "emit", "( n -- )  print the character with code n" },
    .{ ".s", "( -- )  show the stack" },
    .{ "assoc", "( coll key x -- new )  an item of a vector or array, a key of a map or a field of a struct, replaced" },
    .{ "pop", "( vec -- vec' x )  a vector without its last item, or a list without its first, and that item" },
    .{ "[", "( -- )  start a vector: [ 1 2 3 ]" },
    .{ "]", "( -- )  end a vector" },
    .{ "{", "( -- )  start a map, keys and values in turn: { :a 1 }" },
    .{ "}", "( -- )  end a map, or a struct" },
    .{ "struct", "( -- )  `struct Name field kind ... ;` declares a struct and `.field` words" },
    .{ "mark", "( -- )  start collecting values" },
    .{ "mark>vec", "( ... -- vec )  what was pushed since the mark" },
    .{ "mark>map", "( k v ... -- map )  keys and values since the mark" },
    .{ "mark>struct", "( ... of -- struct )  the fields since the mark" },
    .{ "mark>one", "( x -- x )  check that a named field was given one value" },
    .{ "field", "( struct key -- x )  a field of a struct" },
    .{ "random", "( -- r )  a fraction in [0, 1)" },
    .{ "seed", "( n -- )  the same n gives the same random numbers" },
    .{ "<box>", "( x -- box )  a place for a value that changes" },
    .{ "@", "( box -- x )  what a box holds; `0 <box> constant name` makes one with a name" },
    .{ "!", "( x box -- )  store x in a box; boxes are shared, so a quotation can change one" },
    .{ ">kw", "( str -- kw )  a string as a keyword" },
    .{ "kw>str", "( kw -- str )  a keyword as a string" },
    .{ "str-loose", "( s -- s' )  lower case without - _ or spaces, to compare names loosely" },
    .{ "type-of", "( x -- kw )  :i64 :r128 :f64 :bool :str :Quot :Vec :Set :Box :Array :Buffer :Map :kw :word :nil, or a struct's name" },
    .{ "is", "( x -- ? )  `x is Map`: whether x is of that type, or fits it: `200 is u7`" },
    .{ "is-type?", "( x kw -- ? )  what `is name` runs" },
    .{ ">map", "( vec -- map )  keys and values in turn" },
    .{ "at-or", "( map key default -- v )  the value under key, or default" },
    .{ "keys", "( map -- vec )  the keys, in no particular order" },
    .{ "define", "( name quot -- )  create or redefine a word at run time" },
    .{ "immediate", "( -- )  make the word just defined run while compiling" },
    .{ "private", "( -- )  `use:` does not export the word just defined" },
    .{ "<private", "( -- )  the words defined up to `private>` are private" },
    .{ "private>", "( -- )  end of a private section" },
    .{ "compile-word", "( word -- )  append a call to the body being compiled" },
    .{ "compile-literal", "( x -- )  append a push of x to the body being compiled" },
    .{ "peek-name", "( -- name )  the next token, left in the input" },
    .{ "parse-name", "( -- name )  read the next token from the input" },
    .{ "fail", "( msg -- )  stop with an error" },
    .{ "words", "( -- )  list the words in reach" },
    .{ "vocabs", "( -- )  print the search order" },
    .{ "bye", "( -- )  leave" },
    .{ "(", "( -- )  start a list, `( 1 2 3 )`; with a `--` in it, `( a -- b )`, a comment" },
    .{ "\\", "( -- )  a comment to the end of the line" },
    .{ ":", "( -- )  `: name ... ;` defines a word; `: name a b => ... ;` names its inputs" },
    .{ ";", "( -- )  end a definition" },
    .{ "to", "( x -- )  `x to name` sets a local, making it the first time" },
    .{ "'(", "( -- quot )  start a quotation; it reads the locals around it, but cannot set them" },
    .{ "'[", "( -- arr )  start a data list, read as written" },
    .{ ")", "( -- )  end a quotation or a list" },
    .{ "use:", "( -- )  `use: name` searches a vocabulary's words" },
    .{ "unuse:", "( -- )  `unuse: name` stops searching it" },
    .{ "close:", "( -- )  `close: name` lets no word of a vocabulary be added or changed" },
    .{ "in:", "( -- )  `in: name` puts new words there" },
    .{ "refer", "( -- )  `refer name as k` allows k/word" },
    .{ "type", "( -- )  `type name` shows the inferred types of what a word takes and leaves" },
    .{ "postpone", "( -- )  `postpone name`: when this word runs, it compiles name" },
    .{ "help", "( -- )  `help name` shows what a word does" },
    .{ "apropos", "( -- )  `apropos text` lists words whose name or description holds text" },
    .{ "gc", "( -- )  free what nothing can reach any more" },
    .{ "mem", "( -- n )  bytes in use" },
    .{ "sleep", "( ms -- )  wait; in a task only the task waits" },
    .{ "time", "( quot -- )  run it, then print how long it took" },
    .{ "c-function", "( -- )  `c-function name \"lib.so\" \"symbol\" ( i32 -- f64 )` makes a word that calls C" },
    .{ "c-call", "( ... n -- x )  call the C function a word was declared for" },
    .{ "to-zig:", "( -- )  `to-zig: name` translates a word to Zig and runs it as that (a trial)" },
    .{ "to-zig!:", "( -- )  `to-zig!: name` is `to-zig:` for a word it would leave be as too slow" },
    .{ "zig-later:", "( -- )  `zig-later: name` is `to-zig:` without the wait: built behind, then used" },
    .{ "zig-wait", "( -- )  wait for what `zig-later:` or `auto-zig` is building" },
    .{ "auto-zig", "( flag -- )  look for busy words and translate them to Zig behind, or stop doing so" },
    .{ "zig-words", "( -- )  list the words that run as Zig" },
    .{ "see-zig:", "( -- )  `see-zig: name` prints the Zig a word was translated into" },
    .{ "zig-call", "( ... n -- x )  call the Zig function a word was made from" },
    .{ "profile", "( quot -- )  run it, then print the calls and time of each word" },
    .{ "debug", "( quot -- )  run it a step at a time: enter steps, n goes over, c goes on, q stops" },
    .{ "break", "( -- )  `break name` stops before every call of that word" },
    .{ "unbreak", "( -- )  `unbreak name` stops doing that" },
    .{ "clock-start", "( -- )  now is time 0 for `sleep-until`" },
    .{ "sleep-until", "( ms -- )  wait until ms after `clock-start`, without drifting" },
    .{ "spawn", "( quot -- )  a new task that will run quot, with stacks of its own" },
    .{ "yield", "( -- )  in a task: let the others that are due run first" },
    .{ "run-tasks", "( -- )  run the spawned tasks until each has come to its end" },
    .{ "try", "( x -- x )  in a definition: if x is an error, leave the word with it" },
    .{ "catch", "( x quot -- x' )  if x is an error, quot ( err -- value ) gives a value for it" },
    .{ "read-file", "( path -- text )  a whole file, or an error such as error.file-not-found" },
    .{ "write-file", "( text path -- ok|error )  write a file" },
    .{ "append-file", "( text path -- ok|error )  add to the end of a file" },
    .{ "union", "( -- )  `union Name variant kind bare ... ;` declares a tagged union and `Name.variant` words" },
    .{ "mark>array", "( x ... kind -- array )  what `#u8[ ... ]` runs" },
    .{ "mark>buffer", "( x ... kind -- buf )  what `*u8[ ... ]` runs" },
    .{ "buffer", "( n -- buf )  `64 buffer f32`: n zeros that can be changed" },
    .{ "new-buffer", "( n kind -- buf )  what `buffer kind` runs" },
    .{ ">array", "( vec -- array )  `v >array u8`" },
    .{ "to-array", "( vec kind -- array )  what `>array kind` runs" },
    .{ ">vec", "( array -- vec )  the items of an array, buffer or list" },
    .{ "thaw", "( array -- buf )  a copy that can be changed" },
    .{ "freeze", "( buf -- array )  a copy that cannot" },
    .{ "set!", "( buf i x -- )  change one item" },
    .{ "fill!", "( buf x -- )  make every item x" },
    .{ "array+", "( a b -- c )  two arrays added item by item" },
    .{ "array*", "( a x -- b )  every item times x" },
    .{ "#{", "( -- )  start a set: #{ 60 64 67 }" },
    .{ "mark>set", "( x ... -- set )  the values since the mark" },
    .{ ">set", "( vec -- set )  the items, each once" },
    .{ "members", "( set -- vec )  in no particular order, but those of a sorted set in theirs" },
    .{ "intersect", "( a b -- set )  in both" },
    .{ "difference", "( a b -- set )  in a and not in b" },
    .{ "subset?", "( a b -- ? )  whether every member of a is in b" },
    .{ "if", "( flag -- )  `if ... end` or `if ... | ... end`" },
    .{ "cond", "( -- )  `cond | test ? ... | test ? ... | _ ... end`: the first true test" },
    .{ "while", "( -- )  `while test ? ... end`: for as long as the test leaves true" },
    .{ "for", "( start limit -- )  `0 3 for i => ... end`: i from start up to, not including, limit" },
    .{ "loop", "( -- )  `loop i 0 | test ? | step | body end`: the step leaves the next value of each name" },
    .{ "if'", "( flag -- )  `flag if' '(yes) '(no)`: `if` with quotations, or names of them" },
    .{ "when'", "( flag -- )  `flag when' '(body)`: run it when the flag is true" },
    .{ "while'", "( x -- x' )  `x while' '(test) '(step)`: the test is given a copy of x, the step x itself" },
    .{ "+for", "( start limit step -- )  `for` by a step, not 0; a negative one counts down" },
    .{ "match", "( union -- ... )  `match | :a ? ... | :b x ? ... | _ ... end`: run the arm for the variant" },
    .{ "variant", "( x of -- union )  what a `Name.variant` word runs" },
    .{ "pure", "( -- )  check that the word just defined has no effect" },
    .{ "tostackspeak", "( -- )  `tostackspeak name` writes a word that uses locals in stack words only" },
    .{ "see", "( -- )  `see name` shows the source of a word, `see Name` of a type" },
    .{ "edit", "( -- )  `edit name` opens it in $VISUAL or $EDITOR and loads what you save" },
    .{ "save", "( -- )  `save \"file\"` writes what has been defined to a file" },
    .{ "ok", "( -- ok )  done, with nothing to give; `try` and `catch` drop it" },
    .{ "split", "( str sep -- vec )  the parts between each sep" },
    .{ "join", "( vec sep -- str )  the strings with sep between them" },
    .{ "trim", "( str -- str )  without blanks at either end" },
    .{ "skip", "( seq n -- seq' )  a vector or array without its first n, without copying" },
    .{ "browse", "( dir -- path )  pick a file in a window, or nil (needs zig build -Dgui)" },
    .{ "thread", "( quot -- id )  run quot in a thread with a copy of what it needs" },
    .{ "send", "( id x -- )  put a copy of x in that thread's mailbox" },
    .{ "receive", "( -- x )  the next message, waiting for it" },
    .{ "poll", "( -- x ? )  a message if there is one" },
    .{ "self", "( -- id )  this thread; the first is 0" },
    .{ "parent", "( -- id )  the thread that started this one" },
    .{ "wait", "( id -- )  wait until a thread has ended" },
    .{ "str>num", "( s -- n )  a number as written in a program, 42 -0.7 3/4, or error.invalid-number" },
    .{ "upper", "( s -- s' )  in capitals (ASCII)" },
    .{ "lower", "( s -- s' )  in small letters (ASCII)" },
    .{ "replace", "( s old new -- s' )  every old part replaced by new" },
    .{ "index-of", "( coll x -- i )  where x is in a string or vector, or -1" },
    .{ "fixed", "( n places -- s )  a number with that many decimals" },
    .{ "pad-left", "( s width -- s' )  spaces before, up to width characters" },
    .{ "pad-right", "( s width -- s' )  spaces after, up to width characters" },
    .{ "list-dir", "( path -- vec )  the names in a folder, sorted" },
    .{ "exists?", "( path -- ? )  is there a file or folder of this name" },
    .{ "delete-file", "( path -- ok )  remove a file" },
    .{ "make-dir", "( path -- ok )  make a folder, and those above it" },
    .{ "env", "( name -- str )  an environment variable, or nil" },
    .{ "date-time", "( -- map )  now: :year :month :day :hour :minute :second :weekday" },
    .{ "run-program", "( vec -- map )  run a program and arguments: :out :err :status" },
    .{ "require", "( path -- )  `load` a file the first time only" },
    .{ "assert", "( ? -- )  fail unless true" },
    .{ "assert=", "( got expected -- )  fail, showing both, unless they are equal" },
    .{ "read-line", "( -- line )  a line of input, or error.end-of-input" },
    .{ "args", "( -- vec )  what the program was given on its command line" },
    .{ "exit", "( n -- )  end the program with status n" },
    .{ "load", "( path -- )  run a source file, found from the file that loads it" },
};

const math = [_]Entry{
    .{ "sqrt", "( x -- root )  square root, exact for a square" },
    .{ "cbrt", "( x -- root )  cube root" },
    .{ "pow", "( x n -- x^n )  power, exact for a whole exponent" },
    .{ "exp", "( x -- y )  e to the x" },
    .{ "ln", "( x -- y )  natural logarithm" },
    .{ "log10", "( x -- y )  logarithm to base 10" },
    .{ "log2", "( x -- y )  logarithm to base 2" },
    .{ "log-base", "( x base -- y )  logarithm to any base" },
    .{ "sin", "( x -- y )  sine, in radians" },
    .{ "cos", "( x -- y )  cosine, in radians" },
    .{ "tan", "( x -- y )  tangent, in radians" },
    .{ "asin", "( x -- y )  arc sine" },
    .{ "acos", "( x -- y )  arc cosine" },
    .{ "atan", "( x -- y )  arc tangent" },
    .{ "atan2", "( y x -- angle )  the angle of the point x,y" },
    .{ "sinh", "( x -- y )  hyperbolic sine" },
    .{ "cosh", "( x -- y )  hyperbolic cosine" },
    .{ "tanh", "( x -- y )  hyperbolic tangent" },
    .{ "hypot", "( a b -- c )  the long side of a right triangle" },
    .{ "gamma", "( x -- y )  the gamma function" },
    .{ "ceiling", "( x -- n )  the whole number not below x" },
    .{ "trunc", "( x -- n )  x without its fraction" },
    .{ "pi", "( -- x )  3.14159..." },
    .{ "tau", "( -- x )  two pi" },
    .{ "e", "( -- x )  2.71828..." },
};

/// Give every primitive its line; call once they are all registered.
pub fn register(vm: *Vm) !void {
    try vm.defImmediate("help", helpP);
    try vm.defImmediate("apropos", aproposP);
    for (kernel) |e| if (vm.kernel.words.get(e[0])) |w| {
        w.doc = e[1];
    };
    if (vm.vocabs.get("math")) |v| for (math) |e| if (v.words.get(e[0])) |w| {
        w.doc = e[1];
    };
}

/// The source of the definition whose `:` is at `at`: the comment lines above it
/// and its first line.
pub fn region(src: []const u8, at: usize) []const u8 {
    var start = lineStart(src, at);
    if (std.mem.trim(u8, src[start..at], " \t").len == 0) while (start > 0) {
        const prev = lineStart(src, start - 1);
        const line = std.mem.trim(u8, src[prev .. start - 1], " \t\r");
        if (!std.mem.startsWith(u8, line, "\\") or isRuler(line)) break;
        start = prev;
    };
    return src[start .. std.mem.indexOfScalarPos(u8, src, at, '\n') orelse src.len];
}

/// The line holding `at` and the comment lines above it.
pub fn lineRegion(src: []const u8, at: usize) []const u8 {
    return region(src, lineStart(src, at));
}

fn lineStart(src: []const u8, at: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, src[0..at], '\n')) |i| i + 1 else 0;
}

/// a section heading, `\ ---- name ----`
fn isRuler(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "---") != null and (std.mem.startsWith(u8, line, "\\ --") or std.mem.endsWith(u8, line, "---"));
}

const Doc = struct {
    effect: []const u8 = "",
    /// comment lines above the definition, `\` still on them
    above: []const u8 = "",
    /// the comment on the first line, or a primitive's description
    inline_: []const u8 = "",

    /// the first line of the description
    fn summary(d: Doc) []const u8 {
        var it = std.mem.splitScalar(u8, d.above, '\n');
        while (it.next()) |l| {
            const t = uncomment(l);
            if (t.len > 0) return t;
        }
        return d.inline_;
    }
};

fn uncomment(line: []const u8) []const u8 {
    var t = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, t, "\\")) t = t[1..];
    return std.mem.trim(u8, t, " \t");
}

fn parse(w: *const Word) Doc {
    var d: Doc = .{};
    const text = w.doc;
    if (text.len == 0) return d;
    if (w.impl == .prim or w.impl == .immediate) {
        const end = std.mem.indexOf(u8, text, " )  ") orelse return .{ .inline_ = text };
        return .{ .effect = text[0 .. end + 2], .inline_ = text[end + 4 ..] };
    }
    const last = lineStart(text, text.len);
    if (last > 0) d.above = text[0 .. last - 1];
    var line = text[last..];
    // past `:` and the name
    var words = std.mem.tokenizeAny(u8, line, " \t\r");
    // a line without one names a constant: only its comment counts
    while (words.next()) |t| if (std.mem.eql(u8, t, ":")) {
        _ = words.next();
        line = std.mem.trimStart(u8, words.rest(), " \t");
        break;
    };
    if (std.mem.startsWith(u8, line, "( ")) if (std.mem.indexOfScalar(u8, line, ')')) |end| {
        if (std.mem.indexOf(u8, line[0..end], "--") != null) {
            d.effect = line[0 .. end + 1];
            line = line[end + 1 ..];
        }
    };
    // a `\` of its own, outside a string
    var in_string = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\') i += 1 else if (c == '"') in_string = false;
        } else if (c == '"') {
            in_string = true;
        } else if (c == '\\' and (i == 0 or line[i - 1] == ' ') and (i + 1 == line.len or line[i + 1] == ' ')) {
            d.inline_ = std.mem.trim(u8, line[i + 1 ..], " \t\r");
            break;
        }
    }
    return d;
}

/// Does `help` have something to say about `w`, beyond its name and stack effect?
pub fn described(w: *const Word) bool {
    return parse(w).summary().len > 0;
}

fn show(vm: *Vm, vocab: []const u8, w: *const Word) Error!void {
    const d = parse(w);
    try vm.out.print("{s}/{s}", .{ vocab, w.name });
    if (d.effect.len > 0) try vm.out.print("  {s}", .{d.effect});
    try vm.out.writeByte('\n');
    var it = std.mem.splitScalar(u8, d.above, '\n');
    while (it.next()) |l| {
        const t = uncomment(l);
        if (t.len > 0) try vm.out.print("  {s}\n", .{t});
    }
    if (d.inline_.len > 0) try vm.out.print("  {s}\n", .{d.inline_});
}

/// `help name`: the word the name means here; else every word so called.
fn helpP(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    const found = vm.lookup(name);
    var shown = false;
    var it = vm.vocabs.valueIterator();
    while (it.next()) |v| {
        var words = v.*.words.valueIterator();
        while (words.next()) |w| {
            const wanted = if (found) |f| w.* == f else std.mem.eql(u8, w.*.name, name);
            if (!wanted) continue;
            try show(vm, v.*.name, w.*);
            shown = true;
        }
    }
    if (!shown) {
        vm.err_token = name;
        return error.UnknownWord;
    }
}

/// A word in a few lines, for an editor's hover: what it takes and leaves and its comment.
pub fn describe(vm: *Vm, w: *const Word, out: *std.Io.Writer) Error!void {
    _ = vm;
    const d = parse(w);
    try out.print("{s}  {s}", .{ w.name, d.effect });
    const what = d.summary();
    if (what.len > 0) try out.print("\n{s}", .{what});
    if (w.file.len > 0) try out.print("\n{s}:{d}", .{ w.file, w.line });
}

fn holds(text: []const u8, part: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(text, part) != null;
}

/// `apropos text`: a line for each public word whose name or description holds it.
fn aproposP(vm: *Vm) Error!void {
    const part = try vm.nextWordToken();
    var lines: std.ArrayList([]const u8) = .empty;
    var it = vm.vocabs.valueIterator();
    while (it.next()) |v| {
        var words = v.*.words.valueIterator();
        while (words.next()) |w| {
            if (w.*.private) continue;
            const d = parse(w.*);
            if (!holds(w.*.name, part) and !holds(d.above, part) and !holds(d.inline_, part)) continue;
            const what = d.summary();
            try lines.append(vm.a, try std.fmt.allocPrint(vm.a, "{s}/{s}{s}{s}{s}{s}", .{
                v.*.name,                        w.*.name,
                if (d.effect.len > 0) "  " else "", d.effect,
                if (what.len > 0) "  " else "",    what,
            }));
        }
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (lines.items) |l| try vm.out.print("{s}\n", .{l});
}
