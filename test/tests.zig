const std = @import("std");
const Io = std.Io;
const root = @import("stolz");
const testing = std.testing;

/// Run `src` in a fresh VM (with prelude) and return what it printed.
fn output(src: []const u8) ![]u8 {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    try vm.eval(src);
    return testing.allocator.dupe(u8, aw.written());
}

/// like expectOut, in a program that has a file system
fn expectFileOut(expected: []const u8, src: []const u8) !void {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    vm.io = testing.io;
    try root.loadPrelude(&vm);
    try vm.eval(src);
    try testing.expectEqualStrings(expected, aw.written());
}

fn expectOut(expected: []const u8, src: []const u8) !void {
    const got = try output(src);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

fn expectErr(expected: root.Error, src: []const u8) !void {
    if (output(src)) |got| {
        testing.allocator.free(got);
        return error.ExpectedError;
    } else |e| try testing.expectEqual(expected, e);
}

test "arithmetic and stack words" {
    try expectOut("7 ", "3 4 + .");
    try expectOut("3 2 1 ", "1 2 3 . . .");
    try expectOut("1 2 1 ", "1 2 over . . .");
    try expectOut("1 3 2 ", "1 2 3 rot . . .");
    try expectOut("2 2 ", "2 dup . .");
    try expectOut("2 ", "1 2 nip .");
    try expectOut("-3 ", "3 negate .");
}

test "strings" {
    try expectOut("hello world", "\"hello \" \"world\" concat print");
    try expectOut("5 ", "\"hello\" length .");
    try expectOut("ell", "\"hello\" 1 3 substr print");
    try expectOut("a\"b\n", "\"a\\\"b\\n\" print");
    try expectOut("42", "42 >str print");
    try expectOut("true ", "\"a\" \"a\" = .");
}

test "quotations and control" {
    try expectOut("25 ", "5 '( dup * ) call .");
    try expectOut("yes", "true '( \"yes\" print ) '( \"no\" print ) if");
    try expectOut("no", "false '( \"yes\" print ) '( \"no\" print ) if");
    try expectOut("1 ", "true '( 1 . ) when false '( 2 . ) when");
    try expectOut("3 ", "variable c 3 '( c @ 1 + c ! ) times c @ .");
    try expectOut("8 ", "5 '( 3 + ) curry call .");
    try expectOut("14 8 ", "7 '( 1 + ) '( 2 * ) bi . .");
}

test "words" {
    try expectOut("120 ", ": fact dup 1 <= '( drop 1 ) '( dup 1 - fact * ) if ; 5 fact .");
    try expectOut("55 ", ": fib dup 2 < '( ) '( dup 1 - fib swap 2 - fib + ) if ; 10 fib .");
}

test "locals" {
    try expectOut("25 ", ":: sq ( x -- y ) x x * ; 5 sq .");
    try expectOut("5 ", ":: hyp ( a b -- c ) a a * b b * + ; 1 2 hyp .");
    // created and assigned inside a word
    try expectOut("6 ", ": f 1 :> x x 5 + x! x ; f .");
    // arguments are popped top-first
    try expectOut("1 ", ":: sub2 ( a b -- c ) a b - ; 3 2 sub2 .");
    // top-level locals
    try expectOut("11 ", "10 :> n n 1 + .");
    try expectOut("20 ", "10 :> n 20 n! n .");
    // a quotation sees only the stack and its own locals; data goes in by curry
    try expectOut("8 ", ":: adder ( n -- q ) n '( + ) curry ; 5 3 adder call .");
    try expectErr(error.UnknownWord, ":: adder ( n -- q ) '( n + ) ;");
    try expectErr(error.UnknownWord, "1 :> x '( x ) call");
    try expectErr(error.UnknownWord, ": f 1 :> x '( x! ) call ; f");
    // a header names the inputs, last name from the top of the stack
    try expectOut("7 ", "10 3 '( a b | a b - ) call .");
    try expectOut("25 ", "5 '( x | x x * ) call .");
    try expectOut("'[1 4 9] ", "{ 1 2 3 } '( n | n n * ) map .");
    // no `|` means no header
    try expectOut("7 ", "5 '( 2 + ) call .");
    try expectOut("3 ", "1 2 '( + ) call .");
    // nested quotations do not see each other's locals either
    try expectErr(error.UnknownWord, "'( :> a '( a ) call ) drop");
    // locals declared inside a quotation get their own frame per call
    try expectOut("4 6 ", "2 '( :> k k 2 * . ) call 3 '( :> k k 2 * . ) call");
}

test "defining words" {
    try expectOut("42 ", "42 constant answer answer .");
    try expectOut("5 ", "variable x 5 x ! x @ .");
    try expectOut("7 ", "variable x 5 x ! 2 x +! x @ .");
    try expectOut("hi ", "\"greet\" '( \"hi\" ) define greet .");
}

test "arrays" {
    try expectOut("3 ", "{ 1 2 3 } length .");
    try expectOut("0 ", "{ } length .");
    try expectOut("20 ", "{ 10 20 30 } 1 nth .");
    try expectOut("2 ", "{ 1 1 + 3 } length .");
    try expectOut("2 ", "{ { 1 2 } { 3 } } length .");
    try expectOut("9 ", "{ 1 2 3 } :> a a 0 9 set-nth a 0 nth .");
    try expectOut("2 5 ", "{ 1 } :> a a 5 push a length . a pop .");
    try expectOut("6 ", "{ 1 2 3 } '( 2 * ) map :> r r 2 nth .");
    try expectOut("1 2 3 ", "{ 1 2 3 } '( . ) each");
    try expectOut("2 ", "{ 1 2 3 4 } '( 2 mod 0 = ) filter length .");
    try expectOut("10 ", "{ 1 2 3 4 } 0 '( + ) fold .");
    try expectOut("4 ", "{ 1 2 } { 3 4 } append length .");
    try expectOut("3 ", "{ 1 2 3 } clone length .");
    try expectOut("true false ", "{ 1 2 } { 1 2 } = . { 1 2 } { 1 3 } = .");
    try expectOut("0 0 0 ", "3 <array> '( . ) each");
    try expectOut("3 ", "5 iota :> a a 3 nth .");
    try expectOut("6 ", "4 iota sum .");
    try expectOut("'[1 \"a\" '[2]]", "{ 1 \"a\" { 2 } } >str print");
}

test "boxes" {
    try expectOut("5 ", "5 <box> :> b b unbox .");
    try expectOut("7 ", "5 <box> :> b 7 b set-box b unbox .");
    // boxes are shared, so state a quotation mutates is passed in explicitly
    try expectOut("3 ", "0 <box> :> b 3 b '( :> c c unbox 1 + c set-box ) curry times b unbox .");
    try expectOut("3 ", ": count-up ( n -- n ) 0 <box> :> b b '( :> c c unbox 1 + c set-box ) curry times b unbox ; 3 count-up .");
}

test "hash maps" {
    try expectOut("true 1 ", "<map> :> m m \"a\" 1 set-at m \"a\" at . .");
    try expectOut("false nil ", "<map> :> m m \"z\" at . .");
    try expectOut("9 ", "<map> :> m m \"z\" 9 at-or .");
    try expectOut("2 ", "<map> :> m m \"a\" 1 set-at m \"b\" 2 set-at m length .");
    try expectOut("2 ", "<map> :> m m \"a\" 1 set-at m \"a\" 2 set-at m \"a\" at drop .");
    try expectOut("1 ", "<map> :> m m \"a\" 1 set-at m \"b\" 2 set-at m \"a\" delete-at m length .");
    try expectOut("true false ", "{ 1 5 } >map :> m m 1 key? . m 2 key? .");
    try expectOut("true 2 ", "{ \"a\" 1 \"b\" 2 } >map :> m m \"b\" at . .");
    try expectOut("1 a 2 b ", "{ \"a\" 1 \"b\" 2 } >map '( . . ) each-pair");
    try expectOut("2 ", "{ \"a\" 1 \"b\" 2 } >map keys length .");
    try expectOut("3 ", "{ \"a\" 1 \"b\" 2 } >map values sum .");
    try expectOut("1 ", "{ true 1 } >map :> m m true at drop .");
}

test "errors" {
    try expectErr(error.StackUnderflow, "drop");
    try expectErr(error.UnknownWord, "nope");
    try expectErr(error.TypeMismatch, "\"a\" 1 +");
    try expectErr(error.DivideByZero, "1 0 /");
    try expectErr(error.CallDepth, ": loop loop ; loop");
    try expectErr(error.Syntax, ")");
    try expectErr(error.TypeMismatch, "5 @");
    try expectErr(error.OutOfRange, "{ 1 } 5 nth");
    try expectErr(error.OutOfRange, "{ } pop");
    try expectErr(error.OutOfRange, "{ 1 } >map");
    try expectErr(error.TypeMismatch, "<map> '( ) 1 set-at");
    try expectErr(error.Syntax, "}");
    try expectErr(error.OutOfRange, "-1 <array>");
    try expectErr(error.OutOfRange, "-1 sleep");
}

test "stacks are fixed size" {
    try expectErr(error.StackOverflow, ": f 1 f ; f");
    try expectErr(error.StackOverflow, ": g 1 >r g ; g");
}

test "arithmetic fast paths keep the slow-path semantics" {
    try expectErr(error.DivideByZero, "1 0 /");
    try expectErr(error.DivideByZero, "1 0 mod");
    try expectErr(error.TypeMismatch, "1 true +");
    try expectErr(error.StackUnderflow, "1 +");
    try expectOut("true false ", "\"a\" \"a\" = . 1 2 = .");
    try expectOut("-3 ", "7 -2 / . ");
    // a later redefinition is seen by code compiled earlier
    try expectOut("-1 ", ": f 3 4 + ; : + - ; f .");
}

test "vocabularies" {
    // words defined in a vocabulary are invisible until it is used
    try expectErr(error.UnknownWord, "in: lib : hi 1 ; in: kernel hi");
    try expectOut("1 ", "in: lib : hi 1 ; in: kernel use: lib hi .");
    // a qualified name always reaches its vocabulary
    try expectOut("1 ", "in: lib : hi 1 ; in: kernel lib/hi .");
    try expectErr(error.UnknownWord, "in: lib : hi 1 ; in: kernel lib/nosuch");
    // a vocabulary can shadow a kernel word; kernel: reaches the original
    try expectOut("8 ", "in: lib : + - ; in: kernel 5 3 + .");
    try expectOut("2 ", "in: lib : + - ; in: kernel use: lib 5 3 + .");
    try expectOut("8 ", "in: lib : + - ; in: kernel use: lib 5 3 kernel/+ .");
    try expectOut("8 ", "in: lib : + - ; in: kernel use: lib unuse: lib 5 3 + .");
    // the one used last is searched first, and using it again moves it up
    const defs = "in: a : fa 1 ; in: b : fa 2 ; in: kernel ";
    try expectOut("2 ", defs ++ "use: a use: b fa .");
    try expectOut("1 ", defs ++ "use: a use: b use: a fa .");
    // use: and unuse: work inside a definition, at compile time
    try expectOut("1 ", "in: lib : fa 1 ; in: kernel : ga use: lib fa unuse: lib ; ga .");
    try expectErr(error.UnknownWord, "in: lib : fa 1 ; in: kernel : ga use: lib fa unuse: lib ; fa");
    // a word calls the vocabulary word it was compiled against
    try expectOut("1 ", "in: lib : fa 1 ; in: kernel use: lib : ga fa ; unuse: lib ga .");
    // defining in a vocabulary shadows, it does not redefine, the kernel word
    try expectOut("6 ", "in: mx : dup drop 7 ; in: kernel 6 dup drop .");
    // a recursive word finds itself in its own vocabulary
    try expectOut("3 ", "in: m : count dup 3 < '( 1 + count ) '( ) if ; 0 count .");
    // errors
    try expectErr(error.UnknownVocab, "use: nosuch");
    try expectErr(error.UnknownVocab, "unuse: nosuch");
    try expectErr(error.Syntax, "unuse: kernel");
    try expectErr(error.Syntax, ": f in: lib ;");
    // unuse: of the vocabulary being defined into sends definitions home
    try expectOut("1 ", "in: lib : fa 1 ; unuse: lib : ga 1 ; ga .");
    try expectErr(error.UnknownWord, "in: lib : fa 1 ; unuse: lib fa");
}

test "vocabulary state can be saved and restored" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    try vm.eval("in: lib : hi 1 ; in: kernel");
    const saved = try vm.saveVocabs();
    try vm.eval("use: lib in: other");
    try testing.expect(vm.current != vm.kernel);
    try testing.expectEqual(@as(usize, 1), vm.order.items.len);
    vm.restoreVocabs(saved);
    try testing.expect(vm.current == vm.kernel);
    try testing.expectEqual(@as(usize, 0), vm.order.items.len);
    // reset() after an error goes back to just the kernel
    try vm.eval("use: lib in: other");
    vm.reset();
    try testing.expect(vm.current == vm.kernel);
    try testing.expectEqual(@as(usize, 0), vm.order.items.len);
}

test "syntax is words" {
    // quotations are '( ... ), and need no spaces next to the delimiters
    try expectOut("3 ", "1 2 '(+) call .");
    try expectOut("'[3 4] ", "{1 2} '(2 +) map .");
    // [ and ] mean nothing to the kernel, so a vocabulary can have them
    try expectErr(error.UnknownWord, "[ 1 ]");
    try expectOut("3 ", "in: m : [ 1 ; : ] 2 ; in: kernel use: m [ ] + .");
    // the same goes for the syntax words: a vocabulary's own ( wins over the comment
    try expectOut("1 ", "( a comment ) 1 .");
    try expectOut("5 ", "in: m : ( 5 ; in: kernel use: m ( .");
    // ...and kernel/( reaches the real one again
    try expectOut("1 ", "in: m : ( 5 ; in: kernel use: m kernel/( a comment ) 1 .");
    // a syntax word can't be run
    try expectErr(error.Syntax, "'( ; ) call");
    try expectErr(error.Syntax, ")");
}

test "keywords" {
    // interned: the same name is the same keyword, and a usable map key
    try expectOut("true false ", ":a :a = . :a :b = .");
    try expectOut("1 ", "{ :a 1 } >map :a at drop .");
    try expectOut(":seq :int :kw ", ":seq . 5 type-of . :x type-of .");
    try expectOut(":s1 ", "\"s\" \"1\" concat >kw .");
    try expectOut("seq ", ":seq kw>str .");
    // `:` `::` `:>` are still the syntax
    try expectOut("3 ", ": f 3 ; f .");
}

test "words defined in the language can run while compiling" {
    // postpone compiles a call to the named word into whatever is being compiled
    try expectOut("5 ", ": plus postpone + ; immediate : f 2 3 plus ; f .");
    try expectOut("12 ", ": double postpone dup postpone + ; immediate : f 6 double ; f .");
    // a vocabulary can use that to give [ ] their own meaning
    try expectOut("'[1 2] ", "in: m : [ postpone kernel/{ ; immediate : ] postpone kernel/} ; immediate in: kernel use: m [ 1 2 ] .");
    try expectErr(error.UnknownWord, "[ 1 2 ]");
}

test "rationals" {
    // literals reduce, and a whole result is an int
    try expectOut("1/2 3/4 2/1 -1/2 ", "2/4 . 3/4 . 4/2 . 1/-2 .");
    try expectOut(":rat :rat :int ", "1/2 type-of . 4/2 type-of . 4 type-of .");
    // exact arithmetic, mixed with ints
    try expectOut("3/4 ", "1/4 1/2 + .");
    // a whole fraction stays a fraction, and equals the int of the same value
    try expectOut("1/1 true true ", "1/4 3/4 + . 4/2 2 = . 2 4/2 = .");
    try expectOut(":rat :int ", "1/2 1/2 + type-of . 1 1 + type-of .");
    try expectOut("1/4 ", "3/4 1/2 - .");
    try expectOut("3/8 ", "3/4 1/2 * .");
    try expectOut("3/2 ", "3/4 1/2 / .");
    try expectOut("5/2 ", "2 1/2 + .");
    try expectOut("2/1 ", "1 1/2 1/2 + + 0 + 1/1 * .");
    try expectOut("7/4 ", "7 2 ratio 2 / .");
    // ints still divide whole
    try expectOut("3 -3 ", "7 2 / . 7 -2 / .");
    try expectOut("1/3 ", "1 3 ratio .");
    // comparison and equality
    try expectOut("true false true true ", "1/3 1/2 < . 1/2 1/3 < . 1/2 2/4 = . 1 1/2 > .");
    try expectOut("1/2 ", "1/2 3/4 min .");
    try expectOut("1/2 ", "-1/2 abs .");
    try expectOut("3 4 ", "3/4 numerator . 3/4 denominator .");
    try expectOut("5 1 4 ", "5 numerator . 5 denominator . 8/2 numerator .");
    // usable as a map key and a sum
    try expectOut("1 :two ", "{ 1/2 1 } >map 1/2 at drop . { 2 :two } >map 4/2 at drop .");
    try expectOut("2/1 ", "{ 1/2 1/2 1/2 1/2 } sum .");
    // gcd and lcm
    try expectOut("6 36 5 0 ", "12 18 gcd . 12 18 lcm . 0 5 gcd . 0 4 lcm .");
    // errors
    try expectErr(error.DivideByZero, "1/0");
    try expectErr(error.DivideByZero, "1 0 ratio");
    try expectErr(error.DivideByZero, "1/2 0 /");
    try expectErr(error.TypeMismatch, "1/2 \"a\" +");
    try expectErr(error.OutOfRange, "1/2147483647 1/2147483646 *");
}

test "private words are not exported by use:" {
    // a private word works inside its vocabulary, is hidden by use:, and is reachable by name
    const defs = "in: m : helper 1 ; private : api helper 1 + ; in: kernel ";
    try expectOut("2 ", defs ++ "use: m api .");
    try expectErr(error.UnknownWord, defs ++ "use: m helper");
    try expectErr(error.UnknownWord, defs ++ "helper");
    try expectOut("1 ", defs ++ "m/helper .");
    // while in the vocabulary itself everything is visible
    try expectOut("1 ", "in: m : helper 1 ; private helper .");
    // sections
    const sect = "in: m <private : a 1 ; : b a 1 + ; private> : c b 1 + ; in: kernel ";
    try expectOut("3 ", sect ++ "use: m c .");
    try expectErr(error.UnknownWord, sect ++ "use: m b");
    try expectErr(error.UnknownWord, sect ++ "use: m a");
    // redefining a word outside the section makes it public again
    try expectOut("2 ", "in: m <private : a 1 ; private> : a 2 ; in: kernel use: m a .");
    // a private word of a used vocabulary does not hide a kernel word of the same name
    try expectOut("3 ", "in: m : + - ; private in: kernel use: m 1 2 + .");
}

test "sorting and ordering strings" {
    try expectOut("'[1 2 3] '[\"a\" \"b\"] '[:a :b] '[1/3 1/2] ", "{ 3 1 2 } sort . { \"b\" \"a\" } sort . { :b :a } sort . { 1/2 1/3 } sort .");
    try expectOut("true false ", "\"a\" \"b\" < . :b :a < .");
    try expectErr(error.TypeMismatch, "{ 1 \"a\" } sort");
    try expectErr(error.TypeMismatch, "1 \"a\" <");
    try expectOut("true false false ", "\"a_1\" ident? . \"1a\" ident? . \"\" ident? .");
}

test "a file's error says where" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    try testing.expect(!root.run(&vm, "1 2 +\n  nosuch", "f.fth"));
    try testing.expectEqualStrings("f.fth:2:3: unknown word: 'nosuch'\n", aw.written());
    aw.clearRetainingCapacity();
    try testing.expect(!root.run(&vm, "\n\n  +", "g.fth"));
    try testing.expectEqualStrings("g.fth:3:3: stack underflow (near '+')\n", aw.written());
    aw.clearRetainingCapacity();
    // the prompt's own name has no position
    try testing.expect(!root.run(&vm, "1 2 3 +  nosuch", "error"));
    try testing.expectEqualStrings("error: unknown word: 'nosuch'\n", aw.written());
}

test "equality of maps and arrays is by what they hold" {
    try expectOut("true false true false ",
        "{ :a 1 :b { 2 3 } } >map { :b { 2 3 } :a 1 } >map = . { :a 1 } >map { :a 2 } >map = . { { 1 } } { { 1 } } = . { :a 1 } >map { :a 1 :b 2 } >map = .");
    // same? asks for the very same one
    try expectOut("true false ", "{ 1 } dup same? . { 1 } { 1 } same? .");
    // a deep copy shares nothing that can change
    try expectOut("'[1 2] '[1 9] ", "{ 1 2 } :> a a deep-clone :> b b 1 9 set-nth a . b .");
    try expectOut("1 ", "{ :k { 1 } } >map :> m m deep-clone :> c c :k at drop 0 5 set-nth m :k at drop first .");
}

test "words that were never exercised" {
    // stack words and the return stack
    try expectOut("2 ", "1 2 depth .");
    try expectOut("2 1 2 ", "1 2 tuck . . .");
    try expectOut("5 5 ", "5 >r r@ . r> .");
    // short arithmetic words and comparisons
    try expectOut("true 6 4 true false ", "0 0= . 5 1+ . 5 1- . 1 2 <> . 2 2 <> .");
    // conditionals and loops
    try expectOut("7 ", "false '( 7 . ) unless true '( 8 . ) unless");
    try expectOut("3 2 1 ", "3 '( dup 0 > ) '( dup . 1 - ) while drop");
    try expectOut("", "0 '( dup 0 > ) '( dup . 1 - ) while drop");
    // dataflow
    try expectOut("15 10 6 ", "5 '( 1 + ) '( 2 * ) '( 10 + ) tri . . .");
    // output words
    try expectOut("1 \n2 ", "1 . cr 2 .");
    try expectOut("A", "65 emit");
    try expectOut("<2> 1 \"a\" \n", "1 \"a\" .s");
    try expectErr(error.OutOfRange, "300 emit");
    try expectOut("5 ", "variable v 5 v ! v ?");
    try expectOut("kernel\n", "vocabs");
    try expectOut("m kernel\n", "in: m in: kernel use: m vocabs");
    // strings to numbers
    try expectOut("42 -7 ", "\"42\" str>int . \"-7\" str>int .");
    try expectErr(error.TypeMismatch, "\"x\" str>int");
    // leaving
    try expectErr(error.Quit, "1 bye 2");
}

test "words lists what is visible" {
    const got = try output("in: zz : zzword 1 ; : zzhidden 2 ; private in: kernel words");
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, " dup ") != null);
    try testing.expect(std.mem.indexOf(u8, got, "zzword") == null); // not used yet
    const used = try output("in: zz : zzword 1 ; : zzhidden 2 ; private in: kernel use: zz words");
    defer testing.allocator.free(used);
    try testing.expect(std.mem.indexOf(u8, used, " zzword ") != null);
    try testing.expect(std.mem.indexOf(u8, used, "zzhidden") == null);
}

test "the lexer" {
    // string escapes
    try expectOut("a\nb\tc\"d\\e ", "\"a\\nb\\tc\\\"d\\\\e\" .");
    try expectOut("A\x00B", "\"A\\0B\" print");
    // a string may hold delimiters and spaces
    try expectOut("[ a ] ", "\"[ a ]\" .");
    // delimiters are words of their own; `name/{` is one word
    try expectOut("'[1 2] ", "{1 2} .");
    try expectOut("'[1 2] ", "kernel/{ 1 2 kernel/} .");
    // an apostrophe is only a quotation start before a paren
    try expectOut("3 ", "1 2 '(+) call .");
    // comments
    try expectOut("2 ", "\\ one\n2 . \\ three");
    try expectOut("1 ", "( a ( comment ) 1 .");
    // the end of the input inside a string
    try expectErr(error.UnterminatedString, "\"abc");
    try expectErr(error.UnterminatedString, "1 . \"abc\\");
}

test "errors and what they leave behind" {
    // a word whose definition failed stays undefined
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    try testing.expectError(error.UnknownWord, vm.eval(": broken nosuchword ;"));
    vm.reset();
    try testing.expectError(error.UndefinedWord, vm.eval("broken"));
    vm.reset();
    // the interpreter goes on, and reset leaves the stacks empty
    try vm.eval("1 2 +");
    try testing.expectEqual(@as(usize, 1), vm.stack.items.len);
    try testing.expectError(error.StackUnderflow, vm.eval("drop drop"));
    vm.reset();
    try testing.expectEqual(@as(usize, 0), vm.stack.items.len);
    // an input that is not finished says so
    try vm.eval(": half 1");
    try testing.expect(vm.incomplete());
    try vm.eval("2 + ;");
    try testing.expect(!vm.incomplete());
    try vm.eval("half");
    // a name for what went wrong
    try testing.expectEqualStrings("syntax error", root.vm.errorMessage(error.Syntax));
    try testing.expectEqualStrings("unterminated string", root.vm.errorMessage(error.UnterminatedString));
}

test "the fixed capacities" {
    // the locals of all live frames together
    try expectErr(error.StackOverflow, ":: deep ( a b c d -- ) 1 2 3 4 deep ; 1 2 3 4 deep");
    // open `{` marks
    try expectErr(error.StackOverflow, "{ " ** 65);
    try expectOut("'[] ", "{ " ** 40 ++ "} " ** 40 ++ "drop { } .");
    // the return stack
    try expectErr(error.StackOverflow, ": r 1 >r r ; r");
    // the data stack
    try expectErr(error.StackOverflow, "1100 '( 1 ) times");
}


test "refer: an alias for a vocabulary" {
    try expectOut("3 ", "refer kernel as k k/{ 1 2 3 k/} length .");
    try expectOut("7 ", "refer kernel as k : f ( -- n ) 3 4 k/+ ; f .");
    try expectOut("1/2 ", "refer kernel as k 1/2 .");
    try expectOut("5 ", "in: far : five 5 ; in: kernel refer far as f f/five .");
    try expectErr(error.UnknownVocab, "refer nowhere as n");
    try expectErr(error.Syntax, "refer kernel k");
    try expectErr(error.Syntax, "refer kernel as 2");
    try expectErr(error.UnknownWord, "k/dup");
}

test "data lists" {
    try expectOut("'[1 -2 1/2 :a \"x\" nil true] ", "'[ 1 -2 1/2 :a \"x\" nil true ] .");
    try expectOut("'[] '['[1] '[2 3]] ", "'[] . '[ '[ 1 ] ( 2 3 ) ] .");
    try expectOut("'[7 7] ", "'[ 7 ./. ] .");
    // it may run over lines
    try expectOut("'[60 '[64 67]] ", "'[ 60\n \\ a comment\n ( 64 67 ) ] .");
    // a new list each time, in a definition and in a quotation
    // pushing into one does not change what is written
    try expectOut("'[1 2] ", ": f ( -- a ) '[ 1 2 ] ; f 9 push f .");
    try expectOut("'[3] ", "'( '[ 3 ] ) call .");
    try expectErr(error.UnknownWord, "'[ dup ]");
    try expectErr(error.Syntax, "'[ 1 )");
}

test "gc frees what nothing reaches, and mem says what is in use" {
    // what a constant, the stack, a local and a word's own literal hold is kept
    try expectOut("'[1 2] ab '[3] word ", "{ 1 2 } constant kept \"a\" \"b\" concat : w ( -- s ) \"word\" ; { 3 } gc kept . swap . . w .");
    // the same work again, after collecting, needs no more than before
    try expectOut("true ", ": churn 2000 '( { :a 1 } >map drop \"x\" \"y\" concat drop ) times ; churn gc mem churn gc mem swap - 4096 < .");
    try expectOut("3 ", ":: f ( -- ) { 1 2 3 } :> x gc x length . ; f");
}

test "a decimal is a decimal" {
    try expectOut("0.5 -0.7 1.0 0.25 1.5 ", "0.5 . -0.7 . 1.0 . .25 . 0.5 3 * .");
    // arithmetic with one gives one; a ratio alone stays exact
    try expectOut("0.75 0.1 3/4 :float ", "1 4 ratio 0.5 + . 1.0 10 / . 1 4 ratio 2 * 1 4 ratio + . 0.5 type-of .");
    try expectOut("true true true false ", "0.5 1 2 ratio = . 2.0 2 = . 0.4 1 2 ratio < . 0.1 0.2 + 0.3 = .");
    try expectOut("3 -4 2 9/10 3 ", "3.7 floor . -3.7 floor . 2.0 exact . 0.9 exact . 2.6 nearest .");
    try expectOut("'[0.5 -0.7] ", "'[0.5 -0.7] .");
    try expectErr(error.UnknownWord, "1.2.3");
    try expectErr(error.UnknownWord, "1.-5");
}

test "the math vocabulary" {
    // exact where it can be, from exact numbers
    try expectOut("3 3/2 1024 1/8 9/4 ", "use: math 9 sqrt . 9 4 ratio sqrt . 2 10 pow . 2 -3 pow . 3 2 ratio 2 pow .");
    // else a decimal
    try expectOut("3.141592653589793 1.4142135623730951 2.25 ", "use: math pi . 2 sqrt . 1.5 2 pow .");
    try expectOut("1.0 0.0 3.0 5.0 ", "use: math 0 cos . 1 ln . 1000 log10 . 3 4 hypot .");
    try expectOut("4 -3 -3 4 ", "use: math 7 2 ratio ceiling . -7 2 ratio ceiling . -3.5 trunc . 16 math/sqrt .");
    try expectErr(error.Failed, "use: math -1 sqrt");
    try expectErr(error.OutOfRange, "use: math 1000 exp");
    try expectErr(error.UnknownWord, "9 sqrt");
}

test "help shows a word's comments, apropos finds it" {
    try expectOut("kernel/dup  ( x -- x x )\n  copy the top item\n", "help dup");
    try expectOut("kernel/sq  ( n -- n2 )\n  the square\n  of n\n  fast\n", "\\ ---- maths ----\n\\ the square\n\\ of n\n: sq ( n -- n2 ) dup * ; \\ fast\nhelp sq");
    // a `\` in a string is no comment, and a redefinition takes its own
    try expectOut("kernel/q\n", ": q \"a \\\\ b\" ; help q");
    try expectOut("kernel/sq\n  new\n", ": sq ( -- ) ; \\ old\n: sq ; \\ new\nhelp sq");
    try expectOut("kernel/zzz1  ( a -- )  zebra\n", ": zzz1 ( a -- ) drop ; \\ zebra\napropos ZEBRA");
    try expectErr(error.UnknownWord, "help nosuchword");
}

test "every public word of the vocabularies says what it does" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    var missing: u32 = 0;
    var vocabs = vm.vocabs.valueIterator();
    while (vocabs.next()) |v| {
        var words = v.*.words.valueIterator();
        while (words.next()) |w| {
            if (w.*.private or root.help.described(w.*)) continue;
            std.debug.print("{s}/{s} has no help text\n", .{ v.*.name, w.*.name });
            missing += 1;
        }
    }
    try testing.expectEqual(0, missing);
}

test "a constant is described by the comment on its line or above it" {
    try expectOut("kernel/k\n  seven\nkernel/v\n  a box\n", "7 constant k \\ seven\nhelp k\n\\ a box\nvariable v\nhelp v");
}

test "every primitive has a description" {
    var heap: root.vm.Heap = .{};
    defer heap.deinit();
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    var vocabs = vm.vocabs.valueIterator();
    while (vocabs.next()) |v| {
        var words = v.*.words.valueIterator();
        while (words.next()) |w| {
            if (w.*.impl != .prim and w.*.impl != .immediate) continue;
            std.testing.expect(w.*.doc.len > 0) catch |e| {
                std.debug.print("no description: {s}/{s}\n", .{ v.*.name, w.*.name });
                return e;
            };
        }
    }
}

test "integers that do not fit are an error, not a crash or a wrapped value" {
    try expectErr(error.OutOfRange, "9223372036854775807 1 + .");
    try expectErr(error.OutOfRange, "-9223372036854775808 -1 / .");
    try expectOut("0 ", "-9223372036854775808 -1 mod .");
}


test "loop and +loop, with i j k" {
    try expectOut("0 1 2 ", "3 0 '( i . ) loop");
    try expectOut("10 ", "0 5 0 '( i + ) loop .");
    try expectOut("0 1 2 10 11 12 ", "2 0 '( 3 0 '( i j 10 * + . ) loop ) loop");
    try expectOut("000 001 ", "1 0 '( 1 0 '( 2 0 '( k >str j >str concat i >str concat print \" \" print ) loop ) loop ) loop");
    try expectOut("5 4 3 2 1 ", "0 5 -1 '( i . ) +loop");
    try expectOut("0 3 6 9 ", "10 0 3 '( i . ) +loop");
    try expectOut("", "0 0 '( i . ) loop 0 3 '( i . ) loop");
    // times and each have no index of their own: i is the loop's
    try expectOut("7 7 ", "8 7 '( 2 '( i . ) times ) loop");
    // a word sees the loop it is called in
    try expectOut("0 1 ", ": at-i i . ; 2 0 '( at-i ) loop");
    try expectErr(error.Failed, "i");
    try expectErr(error.Failed, "2 0 '( j ) loop");
    try expectErr(error.OutOfRange, "1 0 0 '( ) +loop");
}

// Keep this last: with `zig build coverage` it prints the library words no test ran.
test "zz coverage report" {
    if (!root.coverage.enabled) return;
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try root.coverage.report(&aw.writer, &.{"kernel"});
    std.debug.print("\n{s}", .{aw.written()});
}

test "types are inferred" {
    try expectOut("sq ( num -- num )\n", ": sq dup * ; type sq");
    try expectOut("g ( str -- str )\n", ": g \"hi \" swap concat ; type g");
    try expectOut("max ( a a -- a )\n", "type max");
    try expectOut("rot ( a b c -- b c a )\n", "type rot");
    // a recursive word takes its type from the way out
    try expectOut("f ( num -- num )\n", ": f dup 1 <= '( drop 1 ) '( dup 1 - f * ) if ; type f");
    // a combinator is followed with the quotation it is given
    try expectOut("h ( -- arr )\n", ": h { 1 2 } '( 1 + ) map ; type h");
    // what one branch needs does not bind the other
    try expectOut("e ( a bool -- b )\n", ": e '( 1 + ) '( \"x\" concat ) if ; type e");
}

test "a definition that can never work is refused" {
    try expectErr(error.TypeMismatch, ": bad \"a\" 1 + ;");
    try expectErr(error.TypeMismatch, ": bad 1 '( 2 ) '( 3 ) if ;");
    try expectErr(error.TypeMismatch, ": one 1 ; : bad one \"x\" concat ;");
    try expectErr(error.TypeMismatch, ": bad 3 '( \"a\" 1 + drop ) times ;");
}

test "what cannot be inferred still runs" {
    try expectOut("twice: not inferred: it runs a quotation that is not known here\n", ": twice dup dip call ; type twice");
    try expectOut("1 ", ": f '( 1 2 ) '( 1 ) if ; false f .");
}

test "vectors do not change" {
    try expectOut("<vec 1 2> <vec 1 2 3> ", "{ 1 2 } >vec dup 3 conj swap . .");
    try expectOut("<vec 1 2> <vec 9 2> ", "{ 1 2 } >vec dup 0 9 assoc swap . .");
    try expectOut("<vec 1> 2 <vec 1 2> ", "{ 1 2 } >vec dup pop-last swap . . .");
    try expectOut("2 2 :vec ", "{ 1 2 } >vec dup length . dup 1 nth . type-of .");
    try expectOut("true false ", "{ 1 2 } >vec { 1 2 } >vec = . <vec> { 1 } >vec = .");
    // the prelude's combinators read them as they do arrays
    try expectOut("'[2 3] 6 ", "{ 1 2 } >vec '( 1 + ) map . { 1 2 3 } >vec sum .");
    // an array made from one is its own
    try expectOut("<vec 1> '[1 2] ", "{ 1 } >vec dup vec>arr dup 2 push swap . .");
    // a deep clone copies what is inside
    try expectOut("<vec '[1]> ", "{ { 1 } } >vec dup deep-clone 0 nth 2 push .");
    // across many leaves, and through a collection
    try expectOut("5000 0 4999 ", "<vec> constant e : fill ( -- v ) e 5000 0 '( i conj ) loop ; fill constant v gc v length . v 0 nth . v 4999 nth .");
    try expectErr(error.OutOfRange, "<vec> 0 nth");
    try expectErr(error.OutOfRange, "<vec> pop-last");
    try expectErr(error.TypeMismatch, "<vec> 1 push");
}

test "types: collections are deepest, and vectors have their own" {
    try expectOut("f ( vec -- vec )\n", ": f 1 conj ; type f");
    try expectOut("g ( arr -- )\n", ": g 0 9 set-nth ; type g");
    try expectOut("h ( map -- a bool )\n", ": h :k at ; type h");
    try expectErr(error.TypeMismatch, ": bad { 1 } 2 conj ;");
    try expectErr(error.TypeMismatch, ": bad <vec> 2 push ;");
}
