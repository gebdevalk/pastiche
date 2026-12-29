const std = @import("std");
const Io = std.Io;
const root = @import("pastiche");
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
    try evalWhole(&vm, src);
    return testing.allocator.dupe(u8, aw.written());
}

/// `vm.eval`, failing also for what it lets pass: a task or thread that failed, and a
/// definition or bracket left open.
fn evalWhole(vm: *root.Vm, src: []const u8) !void {
    const before = root.background_failures.load(.monotonic);
    try vm.eval(src);
    if (vm.incomplete()) return error.Unterminated;
    if (root.background_failures.load(.monotonic) != before) return error.TaskOrThreadFailed;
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
    try evalWhole(&vm, src);
    try testing.expectEqualStrings(expected, aw.written());
}

/// what a program prints when a task of it fails, which is expected here
fn expectTaskFailure(expected: []const u8, src: []const u8) !void {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    const before = root.background_failures.load(.monotonic);
    try vm.eval(src);
    try testing.expectEqual(before + 1, root.background_failures.load(.monotonic));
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
    try expectOut("yes", "true if \"yes\" print | \"no\" print end");
    try expectOut("no", "false if \"yes\" print | \"no\" print end");
    try expectOut("1 ", "true if 1 . end false if 2 . end");
    try expectOut("3 ", "0 <box> constant c 0 3 for _ => c @ 1 + c ! end c @ .");
    try expectOut("8 ", "5 '( 3 + ) curry call .");
}

test "words" {
    try expectOut("120 ", ": fact dup 1 <= if drop 1 | dup 1 - fact * end ; 5 fact .");
    try expectOut("55 ", ": fib dup 2 < not if dup 1 - fib swap 2 - fib + end ; 10 fib .");
}

test "locals" {
    try expectOut("25 ", ": sq ( x -- y )  x => x x * ; 5 sq .");
    try expectOut("5 ", ": hyp ( a b -- c )  a b => a a * b b * + ; 1 2 hyp .");
    // created and assigned inside a word
    try expectOut("6 ", ": f 1 to x x 5 + to x x ; f .");
    // arguments are popped top-first
    try expectOut("1 ", ": sub2 ( a b -- c )  a b => a b - ; 3 2 sub2 .");
    // top-level locals
    try expectOut("11 ", "10 to n n 1 + .");
    try expectOut("20 ", "10 to n 20 to n n .");
    // data can go in by curry
    try expectOut("8 ", ": adder ( n -- q )  n => n '( + ) curry ; 5 3 adder call .");
    try expectErr(error.Syntax, ": f 1 to x '( 2 to x ) call ; f");
    try expectErr(error.Syntax, "1 to x '( '( 2 to x ) ) drop");
    // a definition has its own names, whatever the prompt has
    try expectOut("2 1 ", "1 to x : f 2 to x x ; f . x .");
    // a header names the inputs, last name from the top of the stack
    try expectOut("7 ", "10 3 '( a b => a b - ) call .");
    try expectOut("25 ", "5 '( x => x x * ) call .");
    try expectOut("[1 4 9] ", "[ 1 2 3 ] '( n => n n * ) map .");
    // no `|` means no header
    try expectOut("7 ", "5 '( 2 + ) call .");
    try expectOut("3 ", "1 2 '( + ) call .");
    // locals declared inside a quotation get their own frame per call
    try expectOut("4 6 ", "2 '( to k k 2 * . ) call 3 '( to k k 2 * . ) call");
}

test "defining words" {
    try expectOut("42 ", "42 constant answer answer .");
    try expectOut("5 ", "0 <box> constant x 5 x ! x @ .");
    try expectOut("7 ", "0 <box> constant x 5 x ! x @ 2 + x ! x @ .");
    try expectOut("hi ", "\"greet\" '( \"hi\" ) define greet .");
}

test "vectors never change" {
    try expectOut("20 ", "[ 10 20 30 ] 1 get .");
    try expectOut("[1 2] [1 2 3] ", "[ 1 2 ] dup 3 add swap . .");
    try expectOut("[1 2] [9 2] ", "[ 1 2 ] dup 0 9 assoc swap . .");
    try expectOut("[1] 2 [1 2] ", "[ 1 2 ] dup pop swap . . .");
    try expectOut("2 2 :Vec ", "[ 1 2 ] dup length . dup 1 get . type-of .");
    try expectOut("true false ", "[ 1 2 ] [ 1 2 ] = . [ ] [ 1 ] = .");
    try expectOut("[2 4 6] ", "[ 1 2 3 ] '( 2 * ) map .");
    try expectOut("[2 3] 6 ", "[ 1 2 3 ] '( 1 > ) filter . [ 1 2 3 ] sum .");
    try expectOut("[1 2 3 4] ", "[ 1 2 ] [ 3 4 ] concat .");
    try expectOut("3 ", "5 iota 3 get .");
    try expectOut("[] ", "0 iota .");
    // across many leaves, and through a collection
    try expectOut("5000 0 4999 ", "5000 iota constant v gc v length . v 0 get . v 4999 get .");
    try expectErr(error.OutOfRange, "[ ] 0 get");
    try expectErr(error.OutOfRange, "[ ] pop");
}

test "boxes" {
    try expectOut("5 ", "5 <box> to b b @ .");
    try expectOut("7 ", "5 <box> to b 7 b ! b @ .");
    // boxes are shared, so state a quotation mutates is passed in explicitly
    try expectOut("3 ", "0 <box> to b 0 3 for _ => b @ 1 + b ! end b @ .");
    try expectOut("3 ", ": count-up ( num -- num ) to n 0 <box> to b 0 n for _ => b @ 1 + b ! end b @ ; 3 count-up .");
}

test "maps never change" {
    try expectOut("1 2 ", "{ :a 1 } dup :a 2 assoc swap :a get . :a get .");
    try expectOut("true false ", "{ :a 1 } dup :a remove :a has? swap :a has? . .");
    try expectOut("{:a 1} {} ", "{ :a 1 } dup :a remove swap . .");
    try expectOut("false nil ", "<map> \"z\" has? . <map> \"z\" nil at-or .");
    try expectOut("2 :Map 9 ", "{ :a 1 :b 2 } dup length . dup type-of . :z 9 at-or .");
    try expectOut("true false ", "{ 1 5 } dup 1 has? . 2 has? .");
    try expectOut("true false ", "{ :a 1 :b 2 } { :b 2 :a 1 } = . { :a 1 } { :a 2 } = .");
    try expectOut("3 3 ", "{ :a 1 :b 2 } dup keys length 1 + . values sum .");
    try expectOut("1 ", "{ true 1 } true get .");
    try expectOut("3000 2999 false ", "<map> constant e : fill ( -- m ) e 0 3000 for i => i i assoc end ; fill constant m gc m length . m 2999 get . m 3000 has? .");
    try expectErr(error.TypeMismatch, "<map> '( ) 1 assoc");
}

test "errors" {
    try expectErr(error.StackUnderflow, "drop");
    try expectErr(error.UnknownWord, "nope");
    try expectErr(error.TypeMismatch, "\"a\" 1 +");
    try expectErr(error.DivideByZero, "1 0 /");
    try expectErr(error.CallDepth, ": loop loop 1 drop ; loop");
    try expectErr(error.Syntax, ")");
    try expectErr(error.TypeMismatch, "5 @");
    try expectErr(error.OutOfRange, "[ 1 ] 5 get");
    try expectErr(error.OutOfRange, "[ ] pop");
    try expectErr(error.OutOfRange, "{ 1 }");
    try expectErr(error.TypeMismatch, "<map> '( ) 1 assoc");
    try expectErr(error.Syntax, "]");
    try expectErr(error.OutOfRange, "[ 1 ] -2 get");
    try expectErr(error.OutOfRange, "-1 sleep");
}

test "stacks are fixed size" {
    try expectErr(error.StackOverflow, ": f 1 f ; f");
    try expectErr(error.StackOverflow, ": g 1 g ; g");
}

test "arithmetic fast paths keep the slow-path semantics" {
    try expectErr(error.DivideByZero, "1 0 /");
    try expectErr(error.DivideByZero, "1 0 mod");
    try expectErr(error.TypeMismatch, "1 true +");
    try expectErr(error.StackUnderflow, "1 +");
    try expectOut("true false ", "\"a\" \"a\" = . 1 2 = .");
    try expectOut("-3 ", "7 -2 / . ");
    // a later redefinition is seen by code compiled earlier
    try expectOut("-1 ", ": g + ; : f 3 4 g ; : g - ; f .");
    // but one that takes a library word's name hides it, and leaves the library alone
    try expectOut("7 -1 6 ", ": f 3 4 + ; : + - ; f . 3 4 + . [ 1 2 3 ] sum .");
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
    try expectOut("1 ", "in: lib : fa 1 ; in: user : ga use: lib fa unuse: lib ; ga .");
    try expectErr(error.UnknownWord, "in: lib : fa 1 ; in: user : ga use: lib fa unuse: lib ; fa");
    // a word calls the vocabulary word it was compiled against
    try expectOut("1 ", "in: lib : fa 1 ; in: user use: lib : ga fa ; unuse: lib ga .");
    // defining in a vocabulary shadows, it does not redefine, the kernel word
    try expectOut("6 ", "in: mx : dup drop 7 ; in: kernel 6 dup drop .");
    // a recursive word finds itself in its own vocabulary
    try expectOut("3 ", "in: m : count dup 3 < if 1 + count end ; 0 count .");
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
    try testing.expect(vm.current != vm.home);
    try testing.expectEqual(@as(usize, 1), vm.order.items.len);
    vm.restoreVocabs(saved);
    try testing.expect(vm.current == vm.kernel);
    try testing.expectEqual(@as(usize, 0), vm.order.items.len);
    // reset() after an error goes back to just the kernel
    try vm.eval("use: lib in: other");
    vm.reset();
    try testing.expect(vm.current == vm.home);
    try testing.expectEqual(@as(usize, 0), vm.order.items.len);
}

test "syntax is words" {
    // quotations are '( ... ), and need no spaces next to the delimiters
    try expectOut("3 ", "1 2 '(+) call .");
    try expectOut("[3 4] ", "[1 2] '(2 +) map .");
    // << and >> mean nothing to the kernel, so a vocabulary can have them
    try expectErr(error.UnknownWord, "<< 1 >>");
    try expectOut("3 ", "in: m : << 1 ; : >> 2 ; in: kernel use: m << >> + .");
    // the same goes for the syntax words: a vocabulary's own ( wins over the comment
    try expectOut("1 ", "( a comment -- ) 1 .");
    try expectOut("5 ", "in: m : ( 5 ; in: kernel use: m ( .");
    // ...and kernel/( reaches the real one again
    try expectOut("1 ", "in: m : ( 5 ; in: kernel use: m kernel/( a comment -- ) 1 .");
    // a syntax word can't be run
    try expectErr(error.Syntax, "'( ; ) call");
    try expectErr(error.Syntax, ")");
}

test "keywords" {
    // interned: the same name is the same keyword, and a usable map key
    try expectOut("true false ", ":a :a = . :a :b = .");
    try expectOut("1 ", "{ :a 1 } :a get .");
    try expectOut(":seq :i64 :kw ", ":seq . 5 type-of . :x type-of .");
    try expectOut(":s1 ", "\"s\" \"1\" concat >kw .");
    try expectOut("seq ", ":seq kw>str .");
    // `:` `::` `to` are still the syntax
    try expectOut("3 ", ": f 3 ; f .");
}

test "words defined in the language can run while compiling" {
    // postpone compiles a call to the named word into whatever is being compiled
    try expectOut("5 ", ": plus postpone + ; immediate : f 2 3 plus ; f .");
    try expectOut("12 ", ": double postpone dup postpone + ; immediate : f 6 double ; f .");
    // a vocabulary can use that to give << >> a meaning
    try expectOut("[1 2] ", "in: m : << postpone mark ; immediate : >> postpone mark>vec ; immediate in: kernel use: m << 1 2 >> .");
    try expectErr(error.UnknownWord, "<< 1 2 >>");
}

test "rationals" {
    // literals reduce, and a whole result is an int
    try expectOut("1/2 3/4 2/1 -1/2 ", "2/4 . 3/4 . 4/2 . 1/-2 .");
    try expectOut(":r128 :r128 :i64 ", "1/2 type-of . 4/2 type-of . 4 type-of .");
    // exact arithmetic, mixed with ints
    try expectOut("3/4 ", "1/4 1/2 + .");
    // a whole fraction stays a fraction, and equals the int of the same value
    try expectOut("1/1 true true ", "1/4 3/4 + . 4/2 2 = . 2 4/2 = .");
    try expectOut(":r128 :i64 ", "1/2 1/2 + type-of . 1 1 + type-of .");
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
    try expectOut("1 :two ", "{ 1/2 1 } 1/2 get . { 2 :two } 4/2 get .");
    try expectOut("2/1 ", "[ 1/2 1/2 1/2 1/2 ] sum .");
    // gcd and lcm
    try expectOut("6 36 5 0 ", "12 18 gcd . 12 18 lcm . 0 5 gcd . 0 4 lcm .");
    // errors
    try expectErr(error.DivideByZero, "1/0");
    try expectErr(error.DivideByZero, "1 0 ratio");
    try expectErr(error.DivideByZero, "1/2 0 /");
    try expectErr(error.TypeMismatch, "1/2 \"a\" +");
    try expectErr(error.OutOfRange, "1/9223372036854775807 1/9223372036854775806 *");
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
    try expectOut("[1 2 3] [\"a\" \"b\"] [:a :b] [1/3 1/2] ", "[ 3 1 2 ] sort . [ \"b\" \"a\" ] sort . [ :b :a ] sort . [ 1/2 1/3 ] sort .");
    try expectOut("true false ", "\"a\" \"b\" < . :b :a < .");
    try expectErr(error.TypeMismatch, "[ 1 \"a\" ] sort");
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
    try testing.expect(!root.run(&vm, "1 2 +\n  nosuch", "f.pstc"));
    try testing.expectEqualStrings("f.pstc:2:3: unknown word: 'nosuch'\n", aw.written());
    aw.clearRetainingCapacity();
    try testing.expect(!root.run(&vm, "\n\n  +", "g.pstc"));
    try testing.expectEqualStrings("g.pstc:3:3: stack underflow (near '+')\n", aw.written());
    aw.clearRetainingCapacity();
    // the prompt's own name has no position
    try testing.expect(!root.run(&vm, "1 2 3 +  nosuch", "error"));
    try testing.expectEqualStrings("error: unknown word: 'nosuch'\n", aw.written());
}

test "equality of maps and vectors is by what they hold" {
    try expectOut("true ", "[ 1 [ 2 3 ] ] [ 1 [ 2 3 ] ] = .");
    try expectOut("true ", "{ :k [ 1 ] } { :k [ 1 ] } = .");
}

test "words that were never exercised" {
    // stack words and the return stack
    try expectOut("2 ", "1 2 depth .");
    try expectOut("2 1 2 ", "1 2 tuck . . .");
    // short arithmetic words and comparisons
    try expectOut("true 6 4 true false ", "0 0= . 5 1+ . 5 1- . 1 2 <> . 2 2 <> .");
    // conditionals and loops
    try expectOut("7 ", "false not if 7 . end true not if 8 . end");
    try expectOut("3 2 1 ", "3 while dup 0 > ? dup . 1 - end drop");
    try expectOut("", "0 while dup 0 > ? dup . 1 - end drop");
    // dataflow
    // output words
    try expectOut("1 \n2 ", "1 . cr 2 .");
    try expectOut("A", "65 emit");
    try expectOut("<2> 1 \"a\" \n", "1 \"a\" .s");
    try expectErr(error.OutOfRange, "300 emit");
    try expectOut("5 ", "0 <box> constant v 5 v ! v @ .");
    try expectOut("user kernel\n", "vocabs");
    try expectOut("m user kernel\n", "in: m in: kernel use: m vocabs");
    // strings to numbers
    try expectOut("42 -7 ", "\"42\" str>int . \"-7\" str>int .");
    try expectOut("error.invalid-number ", "\"x\" str>int .");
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
    // delimiters are words of their own; `name/[` is one word
    try expectOut("[1 2] ", "[1 2] .");
    try expectOut("[1 2] ", "kernel/[ 1 2 kernel/] .");
    // an apostrophe is only a quotation start before a paren
    try expectOut("3 ", "1 2 '(+) call .");
    // comments
    try expectOut("2 ", "\\ one\n2 . \\ three");
    try expectOut("1 ", "( a ( nested ) comment -- ) 1 .");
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
    // a refused definition leaves no name
    try testing.expectError(error.UnknownWord, vm.eval("broken"));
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
    try expectErr(error.StackOverflow, ": deep ( a b c d -- )  a b c d => 1 2 3 4 deep 1 drop ; 1 2 3 4 deep");
    // open `{` marks
    try expectErr(error.StackOverflow, "[ " ** 1025);
    try expectOut("[] ", "[ " ** 40 ++ "] " ** 40 ++ "drop [ ] .");
    // the return stack
    try expectErr(error.StackOverflow, ": r 1 r ; r");
    // the data stack
    try expectErr(error.StackOverflow, "0 16385 for _ => 1 end");
    try expectOut("1 ", "0 16384 for _ => 1 end .");
    try expectErr(error.StackOverflow, "[ " ++ "1 " ** 16385 ++ "]");
    try expectOut("16384 ", "[ " ++ "1 " ** 16384 ++ "] length .");
}


test "refer: an alias for a vocabulary" {
    try expectOut("3 ", "refer kernel as k k/[ 1 2 3 k/] length .");
    try expectOut("7 ", "refer kernel as k : f ( -- n ) 3 4 k/+ ; f .");
    try expectOut("1/2 ", "refer kernel as k 1/2 .");
    try expectOut("5 ", "in: far : five 5 ; in: kernel refer far as f f/five .");
    try expectErr(error.UnknownVocab, "refer nowhere as n");
    try expectErr(error.Syntax, "refer kernel k");
    try expectErr(error.Syntax, "refer kernel as 2");
    try expectErr(error.UnknownWord, "k/dup");
}

test "data lists" {
    try expectOut("[1 -2 1/2 :a \"x\" nil true] ", "'[ 1 -2 1/2 :a \"x\" nil true ] .");
    try expectOut("[] [[1] (2 3)] ", "'[] . '[ '[ 1 ] ( 2 3 ) ] .");
    try expectOut("[7 7] ", "'[ 7 ./. ] .");
    // it may run over lines
    try expectOut("[60 (64 67)] ", "'[ 60\n \\ a comment\n ( 64 67 ) ] .");
    // a new list each time, in a definition and in a quotation
    // pushing into one does not change what is written
    try expectOut("[1 2] ", ": f ( -- a ) '[ 1 2 ] ; f 9 add drop f .");
    try expectOut("[3] ", "'( '[ 3 ] ) call .");
    try expectErr(error.UnknownWord, "'[ dup ]");
    try expectErr(error.Syntax, "'[ 1 )");
}

test "gc frees what nothing reaches, and mem says what is in use" {
    // what a constant, the stack, a local and a word's own literal hold is kept
    try expectOut("[1 2] ab [3] word ", "[ 1 2 ] constant kept \"a\" \"b\" concat : w ( -- s ) \"word\" ; [ 3 ] gc kept . swap . . w .");
    // the same work again, after collecting, needs no more than before
    try expectOut("true ", ": churn 0 2000 for _ => { :a 1 } drop \"x\" \"y\" concat drop end ; churn gc mem churn gc mem swap - 4096 < .");
    try expectOut("3 ", ": f (  -- ) [ 1 2 3 ] to x gc x length . ; f");
}

test "collecting in turns, beside tasks that change what boxes hold" {
    const src =
        \\{ } <box> constant shared
        \\0 <box> constant done
        \\: change ( num -- ) k =>
        \\  0 400 for i =>
        \\    shared @ i 40 mod [ k i ] assoc shared !
        \\    i 50 mod 0 = if 1 sleep end
        \\  end
        \\  done @ 1 + done ! ;
        \\'( 1 change ) spawn '( 2 change ) spawn '( 3 change ) spawn run-tasks
        \\done @ . shared @ length .
        \\0 40 for i => shared @ i get 1 get i 360 + = not if "lost" . end end
    ;
    // with a check of every collection; all in one go; and where the system cannot say
    // what was written to
    for ([_]root.How{ .check, .stop, .turns }) |how| {
        var heap: root.Heap = .{ .how = how, .floor = 1 << 10 };
        defer heap.deinit();
        if (how == .turns) heap.watch.tried = true;
        var aw: Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var vm = try root.Vm.init(heap.allocator(), &aw.writer);
        vm.heap = &heap;
        try root.loadPrelude(&vm);
        heap.limit = 1;
        heap.due = 1;
        try evalWhole(&vm, src);
        try testing.expectEqualStrings("3 40 ", aw.written());
        try testing.expect(heap.epoch > 0);
    }
}

test "a decimal is a decimal" {
    try expectOut("0.5 -0.7 1.0 0.25 1.5 ", "0.5 . -0.7 . 1.0 . .25 . 0.5 3 * .");
    // arithmetic with one gives one; a ratio alone stays exact
    try expectOut("0.75 0.1 3/4 :f64 ", "1 4 ratio 0.5 + . 1.0 10 / . 1 4 ratio 2 * 1 4 ratio + . 0.5 type-of .");
    try expectOut("true true true false ", "0.5 1 2 ratio = . 2.0 2 = . 0.4 1 2 ratio < . 0.1 0.2 + 0.3 = .");
    try expectOut("3 -4 2 9/10 3 ", "3.7 floor . -3.7 floor . 2.0 exact . 0.9 exact . 2.6 nearest .");
    try expectOut("[0.5 -0.7] ", "'[0.5 -0.7] .");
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
    try expectOut("user/sq  ( n -- n2 )\n  the square\n  of n\n  fast\n", "\\ ---- maths ----\n\\ the square\n\\ of n\n: sq ( n -- n2 ) dup * ; \\ fast\nhelp sq");
    // a `\` in a string is no comment, and a redefinition takes its own
    try expectOut("user/q\n", ": q \"a \\\\ b\" ; help q");
    try expectOut("user/sq\n  new\n", ": sq ( -- ) ; \\ old\n: sq ; \\ new\nhelp sq");
    try expectOut("user/zzz1  ( a -- )  zebra\n", ": zzz1 ( a -- ) drop ; \\ zebra\napropos ZEBRA");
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
    try expectOut("user/k\n  seven\nuser/v\n  a box\n", "7 constant k \\ seven\nhelp k\n\\ a box\n0 <box> constant v\nhelp v");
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


test "for counts, by a step if given one" {
    try expectOut("0 1 2 ", "0 3 for i => i . end");
    try expectOut("10 ", "0 0 5 for i => i + end .");
    try expectOut("0 10 1 11 ", "0 2 for i => 0 2 for j => j 10 * i + . end end");
    try expectOut("5 4 3 2 1 ", "5 0 -1 +for i => i . end");
    try expectOut("0 3 6 9 ", "0 10 3 +for i => i . end");
    try expectOut("", "0 0 for i => i . end 3 0 for i => i . end");
    // loops of one kind inside another keep apart, and a quotation reads the index
    try expectOut("0 0 1 1 ", ": f 0 2 for i => 0 2 for _ => i . end end ; f");
    // changing the name does not change how often it goes round
    try expectOut("0 1 2 ", ": f 0 3 for i => i . 99 to i end ; f");
    // the largest numbers end the loop and do not wrap
    try expectOut("1 ", "0 to n 9223372036854775806 9223372036854775807 for i => n 1+ to n end n .");
    // a block's name is its own, even where one outside has it
    try expectOut("0 1 9 ", "9 to i '( 0 2 for i => i . end ) call i .");
    try expectErr(error.Syntax, ": f 0 2 for i => 0 2 for i => end end ;");
    try expectErr(error.OutOfRange, "0 1 0 +for i => end");
    try expectErr(error.UnknownWord, "i");
}

test "a quotation names its inputs before =>" {
    try expectOut("[1 4] 7 ", "[ 1 2 ] '( x => x x * ) map . 10 3 '( a b => a b - ) call .");
    // the arrow of a block inside it is the block's own
    try expectOut("0 1 ", "2 '( 0 swap for i => i . end ) call");
    try expectOut("8 ", "1 '( while dup 5 < ? 2 * end ) call .");
    try expectOut("3 ", "union U n num none ; 3 U.n '( match | :n v ? v | :none ? 0 end ) call .");
    try expectOut(":big :small ", ": f ( num -- ) '( n => cond | n 9 > ? :big | _ :small end ) call . ; 10 f 1 f");
    try expectErr(error.Syntax, "[ 1 ] '( x | x ) map");
    try expectErr(error.Syntax, "'( 1 => 2 )");
}

test "struct and union declare without a colon" {
    try expectOut("#P{1} 2 ", "struct P x num ; union U n num none ; #P{ 1 } . 2 U.n match | :n v ? v . | :none ? end");
    try expectErr(error.UnknownWord, "struct: P x num ;");
    try expectErr(error.UnknownWord, "union: U n num ;");
}

test "a tick makes a quotation of one word" {
    try expectOut("6 [2 3] ", "[ 1 2 3 ] 0 '+ fold . [ 1 2 ] '1+ map .");
    try expectOut("[1 4] ", ": sq dup * ; : f ( -- v ) [ 1 2 ] 'sq map ; f .");
    // the word as it is when called, and a field or variant word too
    try expectOut("[5] ", "struct P x num ; [ #P{ 5 } ] '.x map .");
    try expectOut("2 ", ": w 1 ; : f ( -- n ) 'w call ; : w 2 ; f .");
    try expectOut("f ( -- Vec )\n", ": f [ 1 ] '1+ map ; type f");
    try expectErr(error.UnknownWord, "'nosuch");
    try expectErr(error.Syntax, "'if");
    try expectErr(error.Syntax, ": f ( sum -- ) to sum 'sum drop ;");
    try expectErr(error.Syntax, ": 'x 1 ;");
    try expectErr(error.TypeMismatch, ": bad \"a\" '1+ call ;");
}

test "if, cond and while are blocks in the code around them" {
    try expectOut("a b ", ": f ( flag -- ) if \"a\" | \"b\" end print \" \" print ; true f false f");
    try expectOut("1 ", "true if 1 . end false if 2 . end");
    // they change the locals of the word they are in, and nest
    try expectOut("pos zero neg ", ": s ( x -- s ) to x cond | x 0 > ? \"pos\" | x 0 = ? \"zero\" | _ \"neg\" end ; " ++
        "3 s print \" \" print 0 s print \" \" print -3 s print \" \" print");
    // a case that leaves a value needs an `else` that leaves one too
    try expectErr(error.TypeMismatch, ": s ( x -- s ) to x cond | x 0 > ? 1 end ;");
    try expectOut("10 ", ": f ( -- n ) 0 to t 0 to n while n 5 < ? n t + to t n 1+ to n end t ; f .");
    try expectOut("8 ", "1 to v while v 5 < ? v 2 * to v end v .");
    // inside a quotation and brackets, where its `=>` names no inputs
    try expectOut("[:a :b] ", "1 to x [ '( cond | x 0 > ? :a | _ :z end ) call x 0 = if :c | :b end ] .");
    // `try` leaves the word from inside a block
    try expectOut("error.no ", ": f ( -- x ) 0 3 for i => i 1 = if error.no try end end 7 ; f .");
    // the last call of a branch is the last call of the word
    try expectOut("done", ": f ( n -- ) dup 0 = if drop \"done\" print | 1- f end ; 1000000 f");
    try expectErr(error.Syntax, ": f true if ;");
    try expectErr(error.Syntax, ": f true if | | end ;");
    try expectErr(error.Syntax, ": f cond | true end ;");
    try expectErr(error.Syntax, ": f cond | ? end ;");
    try expectErr(error.Syntax, ": f cond end ;");
    try expectErr(error.Syntax, ": f cond true ? 1 end ;");
    try expectErr(error.Syntax, ": f cond | _ 1 end ;");
    try expectErr(error.Syntax, ": f cond | true ? 1 | false end ;");
    try expectErr(error.Syntax, ": f cond | true ? 1 | _ 2 | true ? 3 end ;");
    try expectErr(error.UnknownWord, "when");
    try expectErr(error.Syntax, ": f while true end ;");
    try expectErr(error.Syntax, ": f 0 1 for i end ;");
    try expectErr(error.TypeMismatch, "1 if 2 end");
    try expectErr(error.TypeMismatch, ": bad 1 if 2 end ;");
    try expectErr(error.TypeMismatch, ": bad 0 3 for i => i \"x\" concat drop end ;");
    try expectErr(error.UnknownWord, "else");
}

test "types are inferred" {
    try expectOut("sq ( num -- num )\n", ": sq dup * ; type sq");
    try expectOut("g ( str -- str )\n", ": g \"hi \" swap concat ; type g");
    try expectOut("max ( a a -- a )\n", "type max");
    try expectOut("rot ( a b c -- b c a )\n", "type rot");
    // a recursive word takes its type from the way out
    try expectOut("f ( num -- num )\n", ": f dup 1 <= if drop 1 | dup 1 - f * end ; type f");
    // a combinator is followed with the quotation it is given
    try expectOut("h ( -- Vec )\n", ": h [ 1 2 ] '( 1 + ) map ; type h");
    // what one branch needs does not bind the other
    try expectOut("e ( a bool -- b )\n", ": e if 1 + | \"x\" concat end ; type e");
}

test "a definition that can never work is refused" {
    try expectErr(error.TypeMismatch, ": bad \"a\" 1 + ;");
    try expectErr(error.TypeMismatch, ": bad 1 if 2 | 3 end ;");
    try expectErr(error.TypeMismatch, ": one 1 ; : bad one \"x\" concat ;");
    try expectErr(error.TypeMismatch, ": bad 0 3 for _ => \"a\" 1 + drop end ;");
}

test "what cannot be followed is refused, unless `any` says so" {
    for ([_][]const u8{
        ": twice dup call call ;",
        ": f if 1 2 | 1 end ;",
        ": f ( n -- ) pick drop ;",
        ": f '( call ) spawn ;",
        ": g ( Quot -- ) call ;",
    }) |src| try expectErr(error.TypeMismatch, src);
    try expectOut("1 ", ": f ( any -- any ) if 1 2 | 1 end ; false f .");
    try expectOut("7 ", ": g ( any -- ) call ; '(7 .) g");
    // at the prompt nothing is checked
    try expectOut("1 ", "true if 1 2 | 1 end drop .");
}


test "types: collections are deepest" {
    try expectOut("f ( a -- a )\n", ": f 1 add ; type f");
    try expectOut("g ( a -- a )\n", ": g 0 9 assoc ; type g");
    try expectOut("h ( Map -- a )\n", ": h :k nil at-or ; type h");
    try expectErr(error.TypeMismatch, ": bad [ 1 ] :a 0 at-or ;");
    try expectErr(error.TypeMismatch, ": bad <map> 2 add ;");
}


test "literals: vectors run their contents, maps are written as maps" {
    try expectOut("[3] {:a 2} ", "[ 1 2 + ] . { :a 1 1 + } .");
    try expectOut("[[1] {:k [2]}] ", "[ [ 1 ] { :k [ 2 ] } ] .");
    try expectOut("[1 2] ", ": f ( -- v ) [ 1 2 ] ; f .");
    try expectErr(error.Syntax, "[ 1 }");
    try expectErr(error.Syntax, "{ 1 ]");
    // a bracket closes in the body that opened it
    try expectErr(error.Syntax, ": f [ 1 ;");
    try expectErr(error.Syntax, "'( { :a 1 ) call");
    try expectErr(error.Syntax, "[ : f ] ;");
    try expectOut("[1] ", "[ : f 1 ; f ] .");
}

test "structs" {
    const note = "struct Note pitch num dur num ; ";
    try expectOut("#Note{60 1/4} 60 ", note ++ "#Note{ 60 1/4 } dup . .pitch .");
    try expectOut("#Note{60 1} #Note{62 1} :Note ", note ++ "#Note{ 60 1 } dup :pitch 62 assoc swap . dup . type-of .");
    try expectOut("true false ", note ++ "#Note{ 1 2 } #Note{ 1 2 } = . #Note{ 1 2 } #Note{ 1 3 } = .");
    try expectOut("low ( -- num )\n", note ++ ": low #Note{ 60 1/4 } .dur ; type low");
    try expectErr(error.TypeMismatch, note ++ "#Note{ \"x\" 1 }");
    try expectErr(error.TypeMismatch, note ++ ": a #Note{ \"x\" 1 } ;");
    try expectErr(error.TypeMismatch, note ++ ": b #Note{ 60 } ;");
    try expectErr(error.TypeMismatch, note ++ "struct Rest dur num ; : c #Note{ 60 1 } .dur drop #Note{ 60 1 } :vel 1 assoc ;");
    try expectErr(error.UnknownWord, "#Nope{ 1 }");
    // declaring a name again leaves what is compiled as it was
    try expectOut("#P{1} #P{2 3} ", "struct P x num ; : mk #P{ 1 } ; struct P x num y num ; mk . #P{ 2 3 } .");
    try expectErr(error.TypeMismatch, note ++ ": d #Note{ 60 1 } :pitch \"x\" assoc ;");
    try expectOut("#Note{62 1} ", note ++ ": e #Note{ 60 1 } :pitch 62 assoc ; e .");
}

test "a refused redefinition leaves the old word as it was" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    try vm.eval(": m postpone dup ; immediate");
    const m = vm.lookup("m").?;
    const doc = m.doc;
    // refused by the type check, and part way through the body
    try testing.expectError(error.TypeMismatch, vm.eval(": m \"x\" 1 + ;"));
    try testing.expect(m.imm);
    try testing.expectEqualStrings(doc, m.doc);
    vm.reset();
    try testing.expectError(error.UnknownWord, vm.eval(": m nope ;"));
    vm.reset();
    try testing.expect(m.imm);
    try testing.expectEqualStrings(doc, m.doc);
}

test "a loop body may change what kind a value is" {
    try expectOut("xy ", ": f 0 0 1 for _ => drop \"x\" end \"y\" concat ; f .");
    try expectOut("xy ", ": f 0 to r 0 1 for i => \"x\" to r end r \"y\" concat ; f .");
    // one that keeps the kind is still checked
    try expectErr(error.TypeMismatch, ": f 0 0 3 for _ => 1 + end \"y\" concat ;");
}

test "a refused struct leaves no field words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    try testing.expectError(error.Syntax, vm.eval("struct P x num s num ;"));
    try testing.expect(vm.lookup(".x") == null);
}

test "data lists hold vectors written as [ ]" {
    try expectOut("[[1 2] :a] ", "'[ [ 1 2 ] :a ] .");
    try expectOut("[[[3]]] ", "'[[[3]]] .");
    try expectErr(error.Syntax, "'[ [ 1 ) ]");
}

test "types have capitals, and case tells names apart" {
    try expectOut("2 1 ", ": Sq 1 ; : sq 2 ; Sq sq . .");
    try expectOut(":bool :nil ", "true type-of . nil type-of .");
    try expectErr(error.Syntax, "struct note pitch num ;");
    try expectErr(error.Syntax, "struct :Note pitch num ;");
    try expectErr(error.UnknownWord, "struct Note pitch :num ;");
}

test "append-file adds to the end" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/log", .{tmp.sub_path});
    var src: [1024]u8 = undefined;
    try expectFileOut("one two ", try std.fmt.bufPrint(&src, "\"one \" \"{s}\" append-file \"two\" \"{s}\" append-file \"{s}\" read-file .", .{ path, path, path }));
}

test "tasks take turns at yield" {
    try expectOut("1 2 1 2 1 ", "'( 0 3 for _ => 1 . yield end ) spawn '( 0 2 for _ => 2 . yield end ) spawn run-tasks");
    // each has its own stack, locals and loop index; curry hands it values
    try expectOut("10 20 11 21 0 ", ": count ( from -- )  from => 0 2 for i => end from . yield from 1 + . ; 10 '( count ) curry spawn 20 '( count ) curry spawn run-tasks depth .");
    try expectOut("0 0 1 1 ", "'( 0 2 for i => i . yield end ) spawn '( 0 2 for i => i . yield end ) spawn run-tasks");
    // a task may spawn more, and they share boxes
    try expectOut("2 ", "0 <box> constant n '( '( n @ 1 + n ! ) spawn yield n @ 1 + n ! ) spawn run-tasks n @ .");
    // outside a task there is nothing to give way to
    try expectOut("1 2 ", "1 . yield 2 . run-tasks");
}

test "tasks sleep on their own and wake in order of time" {
    try expectOut("b a c ", "'( 30 sleep \"a \" print ) spawn '( 10 sleep \"b \" print 40 sleep \"c \" print ) spawn run-tasks");
    try expectOut("b a ", "clock-start '( 20 sleep-until \"a \" print ) spawn '( 10 sleep-until \"b \" print ) spawn run-tasks");
}

test "an error ends only its own task" {
    try expectTaskFailure("task: type mismatch\non ", "'( \"x\" 1 + ) spawn '( yield \"on \" print ) spawn run-tasks");
    try expectTaskFailure("task: syntax error (near 'run-tasks inside a task')\n", "'( run-tasks ) spawn run-tasks");
}

test "a task that never yields is interrupted" {
    const flag = "0 <box> constant done ";
    try expectOut("seen ", flag ++ "'( while done @ 0 = ? end \"seen \" print ) spawn '( 1 done ! ) spawn run-tasks");
    try expectOut("seen ", flag ++ ": wait done @ 0 = if wait | \"seen \" print end ; '( wait ) spawn '( 1 done ! ) spawn run-tasks");
}

test "a word that ends by calling itself runs in constant depth" {
    const count = ": count dup 0 > if 1 - count | . end ; ";
    try expectOut("0 ", count ++ "100000 count");
    try expectOut("0 ", count ++ "'( 100000 count ) spawn run-tasks");
}

test "tasks survive a collection" {
    try expectFileOut("[1 2] [1 2] ", "'( [ 1 2 ] yield . ) spawn '( [ 1 2 ] gc yield gc . ) spawn run-tasks");
}

test "an error is a named value" {
    try expectOut("error.no-note :error true false ", "error.no-note dup . dup type-of . error? . 1 error? .");
    try expectOut("true false ", "error.a error.a = . error.a error.b = .");
    try expectOut("[error.a] ", "'[ error.a ] .");
}

test "try leaves the word, catch puts a value in place of an error" {
    const half = ": half dup 0 < if drop error.negative | 2 / end ; : more half try 1 + ; ";
    try expectOut("6 error.negative ", half ++ "10 more . -1 more .");
    try expectOut("0 6 ", half ++ "-1 more '( drop 0 ) catch . 10 more '( drop 0 ) catch .");
    // the handler is given the error
    try expectOut("error.negative 0 ", half ++ "-1 more '( . 0 ) catch .");
    // only the word with `try` is left: its caller goes on
    try expectOut("error.negative on ", half ++ ": f -1 more . \"on \" print ; f");
    try expectErr(error.Syntax, ": f '( 1 try ) call ;");
    try expectErr(error.Syntax, ": f [ 1 try ] ;");
    try expectErr(error.Syntax, "1 try");
    try expectErr(error.TypeMismatch, ": f error.x 1 + ;");
}

test "read-file returns an error" {
    try expectFileOut("error.file-not-found ", "\"no/such/file\" read-file .");
    try expectFileOut("none ", ": load ( path -- text )  path => path read-file try \"loaded \" print ; \"no/such/file\" load '( drop \"none \" ) catch print");
}

test "memory is collected without being asked" {
    // millions of vectors, one in ten thousand kept
    try expectFileOut("true 300 true ", "[ ] <box> constant kept 0 3000000 for i => i 10000 mod 0 = if kept @ i add kept ! | [ i i i ] drop end end " ++
        "mem 200000000 < . kept @ length . kept @ last 2990000 = .");
}

test "words that can fail leave ok or an error" {
    try expectFileOut("error.file-not-found ", "\"x\" \"no/such/dir/file\" write-file .");
    try expectFileOut("saved ", ": save ( path -- r )  path => \"x\" path write-file try \"saved \" print ok ; \".zig-cache/tmp/w\" save '( drop ) catch");
    try expectOut("ok :ok 1 ", "ok dup . type-of . 1 ok '( drop 2 ) catch .");
    // nothing is left by `try` when all went well
    try expectOut("1 ", ": f ok try 1 ; f .");
}

test "split, join, trim and lines" {
    try expectOut("[\"a\" \"b\" \"\"] a+b+ ", "\"a,b,\" \",\" split dup . \"+\" join .");
    try expectOut("[\"a\" \"b\"] ", "\"a\\nb\\n\" lines .");
    try expectOut("[] [\"a\" \"b\"] x ", "\"\" lines . \"ab\" \"\" split . \"  x \" trim .");
}

test "read-line reads lines until the input ends" {
    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(0, std.c.pipe(&fds));
    const text = "one\ntwo";
    _ = std.c.write(fds[1], text, text.len);
    _ = std.c.close(fds[1]);
    defer _ = std.c.close(fds[0]);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    vm.input = fds[0];
    try vm.eval("read-line . read-line . read-line .");
    try testing.expectEqualStrings("one two error.end-of-input ", aw.written());
}

test "load runs a file, and files it loads are found from where it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.pstc", .data = "\"b.pstc\" load : twice double double ;" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.pstc", .data = ": double 2 * ;" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "open.pstc", .data = ": never-ended 1" });
    var buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var src: [1024]u8 = undefined;
    try expectFileOut("12 ", try std.fmt.bufPrint(&src, "\"{s}/a.pstc\" load 3 twice .", .{dir}));
    var src2: [1024]u8 = undefined;
    try testing.expectError(error.Syntax, expectFileOut("", try std.fmt.bufPrint(&src2, "\"{s}/open.pstc\" load", .{dir})));
    try testing.expectError(error.FileFailed, expectFileOut("", "\"no/such.pstc\" load"));
}

test "a tagged union is one of its variants, and match picks by it" {
    const shape = "union Shape circle num label str none ; " ++
        ": show ( Shape -- ) match | :circle ? dup * . | :label ? print | :none ? \"-\" print end ; ";
    try expectOut("9 hi-", shape ++ "3 Shape.circle show \"hi\" Shape.label show Shape.none show");
    try expectOut("3 Shape.circle :Shape Shape.none true false ", shape ++
        "3 Shape.circle dup . type-of . Shape.none . 3 Shape.circle 3 Shape.circle = . 3 Shape.circle Shape.none = .");
    try expectOut("1 Shape.none ", shape ++ "Shape.none match | :circle ? drop | _ 1 . . end");
    try expectErr(error.TypeMismatch, shape ++ "\"x\" Shape.circle");
    try expectErr(error.Failed, shape ++ "Shape.none match | :circle ? | :label ? end");
    try expectErr(error.Failed, shape ++ "Shape.none match | :square ? | _ end");
    try expectErr(error.TypeMismatch, shape ++ "#Shape{ 1 }");
    try expectErr(error.TypeMismatch, shape ++ "1 Shape.circle :circle 2 assoc");
    try expectErr(error.Syntax, "union shape a ;");
}

test "struct fields may be named, and left out if they have a default" {
    const n = "struct N  dur r128 = 1/4  pitch u7  tag any  set Map = { :a 1 } ; ";
    try expectOut("#N{1/4 60 nil {:a 1}} ", n ++ "#N{ pitch: 60 } .");
    // any order, by position as before, and inside a definition
    try expectOut("#N{1/2 61 :x {}} #N{1/8 62 nil {}} ", n ++ "#N{ set: { } tag: :x pitch: 60 1+ dur: 1/2 } . #N{ 1/8 62 nil { } } .");
    try expectOut("#N{1/4 7 nil {:a 1}} ", n ++ ": f ( p -- n ) to p #N{ pitch: p } ; 7 f .");
    // one inside another of its kind
    try expectOut("#T{#T{nil 1} 2} ", "struct T  left any  v num ; #T{ left: #T{ v: 1 } v: 2 } .");
    // every field with a default, so none need be given
    try expectOut("#D{3 \"a b\"} #D{3 \"a b\"} ", "struct D  x num = 3  label str = \"a b\" ; #D{ } . : f ( -- d ) #D{ } ; f .");
    try expectOut("[1 2] ", "struct V  xs Vec = [ 1 2 ] ; #V{ } .xs .");
    try expectErr(error.Syntax, n ++ "#N{ tag: 1 }");
    try expectErr(error.Syntax, n ++ "#N{ 60 pitch: 1 }");
    try expectErr(error.Syntax, n ++ ": f #N{ 1 pitch: 2 } ;");
    try expectErr(error.Syntax, n ++ "#N{ pitch: 1 pitch: 2 }");
    try expectErr(error.Syntax, n ++ "#N{ pich: 1 }");
    try expectErr(error.Failed, n ++ "#N{ pitch: 1 2 }");
    try expectErr(error.Failed, n ++ "0 #N{ pitch: tag: 1 2 }");
    try expectErr(error.TypeMismatch, n ++ "#N{ pitch: :x }");
    try expectErr(error.TypeMismatch, n ++ ": f #N{ pitch: :x } ;");
    try expectErr(error.OutOfRange, n ++ "#N{ 60 }");
    try expectErr(error.TypeMismatch, "struct B  x num = :a ;");
    try expectErr(error.Syntax, "struct B  x num = ;");
}

test "match arms are code in the body around them" {
    const u = "union U n i64 none ; ";
    // an arm may name the value, and change a local of the definition
    try expectOut("6 0 ", u ++ ": f ( u -- n ) 0 to t match | :n x ? x 1+ to t | :none ? end t ; 5 U.n f . U.none f .");
    // a keyword that no `=>` follows is a value; `else` is given the union
    try expectOut(":a U.none ", u ++ ": f ( U -- ) match | :n ? drop :a . | _ . end ; 1 U.n f U.none f");
    // nested, in a quotation that reads a local from around it, and at the top
    try expectOut("8 ", u ++ ": f ( a u -- x ) to u to a '( u match | :n ? a + | :none ? a end ) call ; 3 5 U.n f .");
    try expectOut("3 ", u ++ "1 U.n match | :n ? 2 U.n match | :n ? + | :none ? end | :none ? 0 end .");
    try expectOut("7 ", u ++ "7 U.n match | :n v ? v to kept | :none ? end kept .");
    // `try` leaves the word from inside an arm
    try expectOut("error.no 1 ", u ++ ": f ( u -- x ) match | :n ? drop error.no try 2 | :none ? 1 end ; 0 U.n f . U.none f .");
    // the last call of an arm is the last call of the word
    try expectOut("done", u ++ ": f ( U -- ) match | :n ? dup 0 = if drop \"done\" print | 1- U.n f end | :none ? end ; " ++
        ": g ( U -- ) match | :n ? dup 0 = if drop U.none | 1- U.n end g | :none ? \"done\" print end ; 1000000 U.n g");
    try expectErr(error.Syntax, u ++ ": f match | :n ? ;");
    try expectErr(error.Syntax, u ++ ": f match 1 | :n ? end ;");
    try expectErr(error.Syntax, u ++ ": f match end ;");
    try expectErr(error.Syntax, u ++ ": f match | :n ? | :n ? end ;");
    try expectErr(error.Failed, u ++ "U.none match | :n ? | :none x ? end");
    try expectErr(error.TypeMismatch, "1 match | :n ? end");
    try expectErr(error.UnknownWord, "=>");
    try expectErr(error.UnknownWord, "end");
}

test "what a later quotation and a vector's items are is checked" {
    const bad = error.TypeMismatch;
    try expectErr(bad, ": f '( 1 \"a\" + drop ) spawn ;");
    try expectErr(bad, ": f '( 1 + drop ) spawn ;");
    try expectErr(bad, ": f error.x '( 1 + ) catch ;");
    try expectErr(bad, ": f [ \"a\" \"b\" ] 0 get 1 + ;");
    try expectErr(bad, ": f [ ] \"a\" add 0 get 1 + ;");
    try expectErr(bad, ": f [ 1 2 ] pop nip \"x\" concat ;");
    try expectErr(bad, "union U n num ; : f \"x\" U.n ;");
    // mixed items, and vectors a branch or a loop changes, are left alone
    try expectOut("2 ", ": f [ 1 \"a\" ] 0 get 1 + ; f .");
    try expectOut("b", ": f if [ 1 ] | [ \"b\" ] end 0 get ; false f print");
    try expectOut("a!", ": f [ 1 ] 0 1 for _ => \"a\" add end 1 get \"!\" concat ; f print");
    try expectOut("", ": f '( 1 drop ) spawn error.x '( drop 0 ) catch drop ; f run-tasks");
}

test "pure refuses a word that has an effect" {
    try expectOut("9 [1 4] 6 ", ": sq dup * ; pure : squares '( sq ) map ; pure : total 0 '( + ) fold ; pure " ++
        "3 sq . [ 1 2 ] squares . [ 1 2 3 ] total .");
    try expectOut("0 ", ": down dup 0 = not if 1 - down end ; pure 5 down .");
    try expectErr(error.Failed, ": say \"x\" print ; pure");
    try expectErr(error.Failed, ": f '( . ) call ; pure");
    try expectErr(error.Failed, ": say . ; : f say ; pure");
    try expectErr(error.Failed, "0 <box> constant n : f n @ ; pure");
    try expectErr(error.Failed, ": f [ 1 ] '( drop cr ) each ; pure");
}

test "words written in the language, and the names types may not take" {
    try expectOut("true false false true ", "\"abc\" \"ab\" starts-with? . \"abc\" \"b\" starts-with? . \"a\" \"ab\" starts-with? . \"a\" \"\" starts-with? .");
    try expectOut("[1 2] true {} ", "{ :a 1 :b 2 } values sort . error.x error? . <map> .");
    try expectErr(error.Syntax, "union U num ;");
    try expectErr(error.Syntax, "struct Set x num ;");
    try expectOut("true true :Box ", "0 <box> dup is Box . '( ) is Quot . type-of .");
}

test "a quotation reads the locals around it, as they were when it was made" {
    try expectOut("8 ", ": adder ( n -- q )  n => '( n + ) ; 5 3 adder call .");
    try expectOut("1 ", "1 to x '( x . ) call");
    // several, in order, beside its own header and locals
    try expectOut("7 3 10 ", ": f ( a b -- )  a b => 10 '( x => x to y a . b . y . ) call ; 7 3 f");
    // through quotations between
    try expectOut("5 ", ": f ( a -- )  a => '( '( '( a . ) call ) call ) call ; 5 f");
    try expectOut("[11 12 13] ", ": f ( n -- v )  n => [ 1 2 3 ] '( n + ) map ; 10 f .");
    try expectOut("1 2 ", ": f 1 to x '( x ) 2 to x x swap call . . ; f");
    // inside brackets, and in a loop's body
    try expectOut("[3 3] 3 3 ", ": f ( n -- )  n => [ '( n ) call n ] . 0 2 for _ => n . end ; 3 f");
    // reading is all: `to` cannot change it, before or after reading
    try expectErr(error.Syntax, ": f 1 to x '( x 1 + to x ) call ; f");
    // a definition still sees nothing of the prompt's
    try expectErr(error.UnknownWord, "1 to x : f x ;");
    // a header's name is the quotation's own
    try expectOut("2 1 ", ": f ( x -- )  x => 2 '( x => x 0 + to x x . ) call x . ; 1 f");
    // a captured value's type is followed
    try expectErr(error.TypeMismatch, ": f \"a\" to s '( s 1 + ) call ;");
    try expectOut("6 ", ": sum-by ( v k -- n )  v k => v 0 '( k * + ) fold ; pure [ 1 1 1 ] 2 sum-by .");
}

test "see prints a definition as it was written" {
    try expectOut("\\ doubles\n: dbl  2 * ; pure\n", "\\ doubles\n: dbl  2 * ; pure\nsee dbl");
    try expectOut("see is built in\n", "see see");
    try expectOut("struct P x num ;\n", "struct P x num ; see P");
    try expectOut("120 constant tempo\n", "120 constant tempo\nsee tempo");
    try expectOut(": a  1 ; immediate\n", ": a  1 ; immediate see a");
}

test "a definition over several inputs keeps all of its text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    try vm.eval("1 drop : f");
    try vm.eval("  dup *");
    try vm.eval("; see f");
    try testing.expectEqualStrings(": f\n  dup *\n;\n", aw.written());
}

/// Run `steps` in one VM with `editor` as the editor, and compare all it printed.
fn expectEdit(expected: []const u8, editor: []const u8, steps: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    vm.io = testing.io;
    try root.loadPrelude(&vm);
    for (steps) |s| {
        vm.editor = editor;
        try vm.eval(s);
    }
    try testing.expectEqualStrings(expected, aw.written());
}

test "edit reads the word back, and callers see the new one" {
    try expectEdit("6 9 : sq  dup * ;\n", "sed -i 's/dup +/dup */'", &.{ ": sq  dup + ; : f sq ; 3 f .", "edit sq 3 f . see sq" });
    // the stack is kept, and what is not changed is left alone
    try expectEdit("unchanged\n7 ", "true", &.{": g ; 7 edit g ."});
    // a new word, from the template
    try expectEdit("42 ", "sed -i 's/^    $/    42/'", &.{"edit answer answer ."});
    // in the vocabulary it came from
    try expectEdit("5 ", "sed -i 's/4/5/'", &.{ "in: v : n 4 ; in: kernel", "edit v/n v/n ." });
}

test "a mistake in an edit costs neither the stack nor the old word" {
    try expectEdit(
        "error: unknown word: 'nope'\n  in edit:1:6\n`edit` takes it up again\n1 1 2 ",
        "sed -i 's/ 1 / nope /;t;s/nope/2/'",
        &.{ ": g  1 ; 1 edit g . g .", "edit g g ." },
    );
}

test "a failing editor changes nothing" {
    try testing.expectError(error.Failed, expectEdit("", "false", &.{": g 1 ; edit g"}));
    try testing.expectError(error.Failed, expectEdit("", "true", &.{"edit dup"}));
}

test "save writes a file that loads again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/s.pstc", .{tmp.sub_path});
    var one: [1024]u8 = undefined;
    // `a` is redefined to call a word made after it, which must then come first
    const src = try std.fmt.bufPrint(&one, "struct P x num ; : a 1 ; : b a a + ; 0 <box> constant n 5 n ! : c n @ ; " ++
        "in: v : d 10 ; in: user use: v : e d b + ; : a c ; save \"{s}\"", .{path});
    var two: [1024]u8 = undefined;
    var out: [1024]u8 = undefined;
    try expectFileOut(try std.fmt.bufPrint(&out, "7 definitions saved to {s}\n", .{path}), src);
    try expectFileOut("20 #P{3} ", try std.fmt.bufPrint(&two, "\"{s}\" load 0 n ! 5 n ! e . #P{{ 3 }} .", .{path}));
    // only a file save wrote is written over
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mine.pstc", .data = "1 drop\n" });
    try testing.expectError(error.Failed, expectFileOut("", try std.fmt.bufPrint(&two, "save \".zig-cache/tmp/{s}/mine.pstc\"", .{tmp.sub_path})));
}

test "an error inside words says which called which, and what was on the stack" {
    try expectOutAndError(
        "  in / \u{2190} inner \u{2190} outer\n  stack: 1 2",
        ": inner 0 / ; : outer inner 1 + ; 1 2 5 outer",
    );
    try expectOutAndError("  in / \u{2190} q\n  stack: 3", ": q dup 0 = if 0 / end ; 3 0 q");
    // nothing to add outside a definition
    try expectOutAndError("", "1 0 /");
}

test "time runs a quotation and says how long it took" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    try vm.eval(": w '( 1 2 + ) time ; w .");
    const out = aw.written();
    try testing.expect(std.mem.endsWith(u8, out, " ms\n3 "));
}

/// What a refused `src` adds after the line naming the error.
fn expectOutAndError(expected: []const u8, src: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    try testing.expect(!root.run(&vm, src, "error"));
    const out = std.mem.trimEnd(u8, aw.written(), "\n");
    const rest = if (std.mem.indexOfScalar(u8, out, '\n')) |i| out[i + 1 ..] else "";
    try testing.expectEqualStrings(expected, rest);
}

test "text to numbers and back" {
    try expectOut("42 -0.7 3/4 error.invalid-number ", "\"42\" str>num . \"-0.7\" str>num . \"3/4\" str>num . \"x\" str>num .");
    try expectOut("ABC abc a+b 2 -1 ", "\"abc\" upper . \"ABC\" lower . \"a-b\" \"-\" \"+\" replace . \"hello\" \"ll\" index-of . [ 1 ] 2 index-of .");
    try expectOut("3.14 7.00 0.50|  é|é  |", "3.14159 2 fixed print \" \" print 7 2 fixed print \" \" print 1 2 ratio 2 fixed print \"|\" print \"é\" 3 pad-left print \"|\" print \"é\" 3 pad-right print \"|\" print");
}

test "looking through and reshaping vectors and maps" {
    try expectOut("[2 3] [] [3 2 1] [1 2] [1 2 3] [] [2 3] [1 2 3] ", "[ 1 2 3 ] tail . [ ] tail . [ 1 2 3 ] reverse . [ 1 2 3 ] 2 take . [ 1 2 3 ] 9 take . [ 1 2 3 ] -1 take . [ 1 2 3 ] 1 skip . [ 1 2 3 ] -1 skip .");
    try expectOut("2 nil 1 true false true true ", "[ 1 2 3 ] '( 1 > ) find . [ 1 ] '( 5 > ) find . [ 1 2 3 ] '( 1 > ) find-index . [ 1 2 ] '( 2 = ) any? . [ 1 2 ] '( 1 > ) all? . [ ] '( 1 > ) all? . \"abc\" \"b\" has? .");
    try expectOut("[[1 :a] [2 :b]] 2 3 11 1 ", "[ 1 2 3 ] [ :a :b ] zip . { :a 1 } { :a 2 :b 3 } merge dup :a get . :b get . { :a 1 } :a '( 10 + ) update :a get . { } :n '( drop 1 ) update :n get .");
}

test "files, the environment and programs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var src: [2048]u8 = undefined;
    const d = try std.fmt.bufPrint(&src, ".zig-cache/tmp/{s}/d", .{tmp.sub_path});
    var buf: [2048]u8 = undefined;
    try expectFileOut("false ok true ok [\"f\"] ok error.file-not-found ", try std.fmt.bufPrint(&buf,
        \\: t ( str -- )  d => d "/f" concat to f
        \\    d exists? . d make-dir . d exists? . "x" f write-file . d list-dir . f delete-file . f delete-file . ;
        \\"{s}" t
    , .{d}));
    try expectFileOut("hi\n0 true true ", "[ \"echo\" \"hi\" ] run-program dup :out get print :status get . \"HOME\" env nil = not . date-time :year get 2000 > .");
}

test "require loads once, and .pstc may be left off" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "m.pstc", .data = "\"loaded \" print\n" });
    var buf: [512]u8 = undefined;
    const p = try std.fmt.bufPrint(&buf, "\".zig-cache/tmp/{s}/m\"", .{tmp.sub_path});
    var src: [2048]u8 = undefined;
    try expectFileOut("loaded loaded ", try std.fmt.bufPrint(&src, "{s} require {s} require {s} load", .{ p, p, p }));
}

test "assertions say what was expected" {
    try expectOut("", "true assert 1 2 + 3 assert=");
    try expectErr(error.Failed, "false assert");
    try expectErr(error.Failed, "[ 1 ] [ 2 ] assert=");
}

test "tail and skip give the rest of a vector, which can still be changed" {
    try expectOut("[2 3 4] [3] [2 3 9] [1 2 3] ", "[ 1 2 3 ] dup tail 4 add . dup 2 skip . dup tail 9 add . .");
    try expectOut("4999950000 ", ": total ( v -- n )  v => 0 <box> to s v <box> to left while left @ length 0 > ? left @ first s @ + s ! left @ tail left ! end s @ ; 100000 iota total .");
}

test "threads work on copies and answer by message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    // its own box and map, the words and types it uses, and values both ways
    try vm.eval("0 <box> constant v 5 v ! : sq dup * ; 10 constant ten struct P x num ;");
    try vm.eval("'( 9 v !  parent v @ sq #P{ ten } .x + send  parent { :a [ 1 1/3 \"s\" ] } send ) thread wait");
    try vm.eval("receive . v @ . receive .");
    try vm.eval("'( parent receive sq send ) thread dup 7 send wait receive .");
    try vm.eval(": work (  -- n ) 0 0 20 for _ => 1000 iota sum + end ; 8 iota '( drop '( parent work send ) thread ) map '( wait ) each");
    try vm.eval("0 8 iota '( drop receive + ) each . poll . .");
    try testing.expectEqualStrings("91 5 {:a [1 1/3 \"s\"]} 49 79920000 false nil ", aw.written());
    // code and boxes are not for sending
    try testing.expectError(error.TypeMismatch, vm.eval("0 '( 1 ) send"));
}

test "sized fields are checked when stored" {
    const s = "struct N pitch u7 pan i8 gain f32 dur r128 ; ";
    try expectOut("127 -128 1/4 :i64 ", s ++ "#N{ 127 -128 0.5 1/4 } dup .pitch . dup .pan . dup .dur . .pitch type-of .");
    try expectErr(error.OutOfRange, s ++ "#N{ 128 0 0.5 1/4 }");
    try expectErr(error.OutOfRange, s ++ "#N{ -1 0 0.5 1/4 }");
    try expectErr(error.OutOfRange, s ++ "#N{ 1 0 0.5 1/4 } :pan 128 assoc");
    try expectErr(error.TypeMismatch, s ++ "#N{ 1 0 1 1/4 }");
    try expectErr(error.OutOfRange, "union V b u8 ; 256 V.b");
    try expectOut("#B{18446 0} ", "struct B big u64 small u4 ; #B{ 18446 0 } .");
}

test "is tests a value against a type by name" {
    try expectOut("true false true true ", "{ } is Map . 200 is u7 . 200 is u8 . 1/2 is num .");
    try expectOut("true false true ", "struct P x num ; #P{ 1 } is P . 1 is P . '( ) is Quot .");
    try expectOut("true false ", ": m? ( x -- ? ) is Map ; { } m? . [ ] m? .");
    try expectErr(error.UnknownWord, "1 is thing");
}

test "a set holds each value once, and sets combine" {
    // members have no order, so they are sorted to be shown
    const s = "#{ 1 2 3 } to a #{ 3 4 } to b ";
    try expectOut("[1 2 3 4] [3] [1 2] [4] ", s ++
        "a b concat members sort . a b intersect members sort . a b difference members sort . b a difference members sort .");
    try expectOut("[1 2 3] [3 4] ", s ++ "a b concat drop a members sort . b members sort .");
    try expectOut("#{} #{:a} 0 1 ", "#{ } . <set> :a add . #{ } length . #{ 1 1 1 } length .");
    try expectOut("true false true false true ", s ++
        "a 2 has? . a 9 has? . #{ 1 } a subset? . a b subset? . a 2 remove 3 remove 1 remove #{ } = .");
    try expectOut("true true :Set true ", "#{ 1 2 } #{ 2 1 } = . [ 2 1 2 ] >set #{ 1 2 } = . <set> type-of . <set> is Set .");
    try expectOut("true true false ", "[ 1 2 ] 2 has? . \"abc\" \"b\" has? . [ ] 2 has? .");
    try expectOut("2 ", ": put ( s x -- s' ) add ; #{ 1 } 2 put length .");
    try expectOut("3 ", "struct C notes Set ; #C{ #{ 0 4 7 } } .notes length .");
    try expectOut("#{60} ", "0 <box> constant v #{ 60 } v ! '( parent v @ send ) thread wait receive .");
    try expectErr(error.TypeMismatch, "#{ { } }");
    try expectErr(error.TypeMismatch, "#{ 1 } [ 1 ] concat");
    try expectErr(error.TypeMismatch, ": f \"x\" 1 add ;");
    try expectErr(error.TypeMismatch, ": f [ 1 ] #{ 1 } concat ;");
}

test "an array holds sized numbers and never changes" {
    try expectOut("#u8[144 60 100] 60 3 :Array true ", "#u8[ 144 60 100 ] dup . dup 1 get . dup length . dup type-of . is Array .");
    try expectOut("#u8[64] #i16[-1 300] #f32[0.5 1.0] ", "#u8[ 60 4 + ] . #i16[ -1 300 ] . #f32[ 0.5 1.0 ] .");
    try expectOut("#u8[1 2 3] #u8[1 9 3] #u8[2 3] 3 ", "#u8[ 1 2 3 ] to a a 1 9 assoc a . . a 1 skip . a 2 get .");
    try expectOut("#u7[5 6] [5 6] true false ", "[ 5 6 ] >array u7 dup . >vec . #u8[ 1 ] #u8[ 1 ] = . #u8[ 1 ] #u16[ 1 ] = .");
    try expectOut("#u8[11 22] #u8[2 4] #f32[0.5 1.0] ", "#u8[ 10 20 ] #u8[ 1 2 ] array+ . #u8[ 1 2 ] 2 array* . #f32[ 1.0 2.0 ] 0.5 array* .");
    try expectOut("#u64[5] 9223372036854775807 ", "#u64[ 5 ] . #i64[ 9223372036854775807 ] 0 get .");
    // as long as inference can see it, in a definition
    try expectOut("2 9 ", ": f #u8[ 1 2 3 ] 1 skip ; f length . : g #u8[ 9 ] 0 get ; g .");
    try expectOut("#u8[3] ", ": k #u8[ 1 2 + ] ; k .");
    // a bracket that reaches below itself cannot be followed
    try expectErr(error.TypeMismatch, ": h ( n -- a ) #u8[ rot ] ;");
    try expectErr(error.OutOfRange, "#u8[ 256 ]");
    try expectErr(error.OutOfRange, "#u7[ 1 ] 0 200 assoc");
    try expectErr(error.OutOfRange, "#u8[ 200 ] #u8[ 100 ] array+");
    try expectErr(error.OutOfRange, "#u8[ 1 ] 1 get");
    try expectErr(error.TypeMismatch, "#f32[ 1 ]");
    try expectErr(error.TypeMismatch, ": f #u8[ \"a\" ] ;");
    try expectErr(error.TypeMismatch, ": f #u8[ 1 ] \"x\" concat ;");
    try expectErr(error.UnknownWord, "#str[ 1 ]");
}

test "a buffer is changed in place, and freeze takes a copy of it" {
    try expectOut("*u7[60 64 0 0] :Buffer #u7[60 64 0 0] *u7[1 64 0 0] ", "4 buffer u7 to b b 0 60 set! b 1 64 set! b . b type-of . b freeze to a b 0 1 set! a . b .");
    try expectOut("*f32[0.5 0.5] 2 ", "2 buffer f32 dup 0.5 fill! dup . length .");
    try expectOut("#u8[1 2] *u8[9 2] ", "#u8[ 1 2 ] to a a thaw dup 0 9 set! a . .");
    // each run of a literal makes a new one, and two buffers are two things
    try expectOut("*u8[1] *u8[0] false ", ": z *u8[ 0 ] ; z dup 0 1 set! . z . z z = .");
    try expectOut("3 ", ": tally ( n -- x ) 1 buffer u8 to b 0 swap for _ => b 0 b 0 get 1+ set! end b 0 get ; 3 tally .");
    try expectOut("7 5 ", "*u8[ 5 ] to b '( b 0 7 set! parent b freeze send ) thread wait receive 0 get . b 0 get .");
    try expectErr(error.TypeMismatch, "0 *u8[ 1 ] send");
    try expectErr(error.TypeMismatch, "#u8[ 1 ] 0 1 set!");
    try expectErr(error.OutOfRange, "2 buffer u8 2 1 set!");
    try expectErr(error.OutOfRange, "2 buffer u8 0 256 set!");
    try expectErr(error.TypeMismatch, "1 buffer u8 thaw");
}

test "get, has?, add, remove and concat work on every collection they fit" {
    const s = "struct P x num ; ";
    try expectOut("2 2 2 5 7 ", s ++ "[ 1 2 ] 1 get . #u8[ 1 2 ] 1 get . *u8[ 1 2 ] 1 get . { :a 5 } :a get . #P{ 7 } :x get .");
    try expectOut("true true true true true true false ",
        "[ 1 2 ] 2 has? . #{ 1 } 1 has? . #u8[ 9 ] 9 has? . *u8[ 9 ] 9 has? . { :a 1 } :a has? . \"abc\" \"b\" has? . [ ] 1 has? .");
    try expectOut("[1 2] #{3} [1 3] #{} {:b 2} ", "[ 1 ] 2 add . #{ } 3 add . [ 1 2 3 2 ] 2 remove . #{ 1 } 1 remove . { :a 1 :b 2 } :a remove .");
    try expectOut("ab [1 2 3] #u8[1 2] true true ",
        "\"a\" \"b\" concat print \" \" print [ 1 ] [ 2 3 ] concat . #u8[ 1 ] #u8[ 2 ] concat . " ++
        "{ :a 1 } { :a 2 :b 3 } concat { :a 2 :b 3 } = . #{ 1 2 } #{ 2 3 } concat #{ 1 2 3 } = .");
    // inside definitions, where types are inferred
    try expectOut("3 2 [1 2] ", ": f [ 1 2 3 ] 2 get ; f . : g #{ 1 } 2 add length ; g . : h ( a b -- c ) concat ; [ 1 ] [ 2 ] h .");
    try expectErr(error.OutOfRange, "[ 1 ] 1 get");
    try expectErr(error.OutOfRange, "{ :a 1 } :b get");
    try expectErr(error.TypeMismatch, "1 0 get");
    try expectErr(error.TypeMismatch, "\"a\" [ 1 ] concat");
    try expectErr(error.TypeMismatch, "#u8[ 1 ] #u16[ 1 ] concat");
    try expectErr(error.TypeMismatch, ": f \"a\" 1 concat ;");
    try expectErr(error.TypeMismatch, ": f [ 1 ] :a get ;");
    try expectErr(error.TypeMismatch, ": f [ \"a\" ] 0 get 1 + ;");
}

test "deq and pop shrink a vector and give the item" {
    try expectOut("1 [2 3] 3 [1 2] [1 2 3] ", "[ 1 2 3 ] to v v deq . . v pop . . v .");
    try expectOut("ann [\"bob\"] ", "0 <box> constant q [ \"ann\" \"bob\" ] q ! q @ deq to who q ! who print \" \" print q @ .");
    try expectErr(error.OutOfRange, "[ ] deq");
}

test "a vector of keys is a set's member and a map's key" {
    const s = "#{ [ 0 4 7 ] [ 2 5 9 ] } to chords ";
    try expectOut("true false 2 true ", s ++ "chords [ 0 4 7 ] has? . chords [ 7 4 0 ] has? . chords [ 2 5 9 ] add length . chords [ 0 4 7 ] remove [ 0 4 7 ] has? not .");
    try expectOut("C Dm false nil ", "{ [ 0 4 7 ] \"C\" [ 2 5 9 ] \"Dm\" } to names names [ 0 4 7 ] get print \" \" print names [ 2 5 9 ] get print \" \" print names [ 1 ] has? . names [ 1 ] nil at-or .");
    // equal numbers are one key, inside a vector as outside it
    try expectOut("1 true ", "#{ [ 1 2 ] [ 1.0 2/1 ] } length . #{ [ [ 1 ] \"a\" :b ] } [ [ 1.0 ] \"a\" :b ] has? .");
    // longer than one leaf, built in two ways
    try expectOut("true ", "#{ 100 iota } 99 iota 99 add has? .");
    try expectOut("true ", "#{ [ 1 2 ] } to a '( parent receive send ) thread to t t a send receive [ 1 2 ] has? . t wait");
    try expectErr(error.TypeMismatch, "#{ [ 1 { } ] }");
    try expectErr(error.TypeMismatch, "0 <box> to b #{ [ b ] }");
    try expectErr(error.TypeMismatch, "{ [ '( ) ] 1 }");
}

test "an int and a decimal are equal only when they are exactly" {
    try expectOut("false false true ", "9007199254740993 9007199254740992.0 = . 9007199254740993 9007199254740992.0 < . 9007199254740992.0 9007199254740993 < .");
    try expectOut("true true ", "{ 4611686018427387904 :a } 4611686018427387904.0 has? . 4611686018427387904 4611686018427387904.0 = .");
    try expectOut("true true false ", "2 2.0 = . 1/2 0.5 = . 3 2.5 < .");
}

test "values nested too deeply are an error, not a crash" {
    try expectOut("true ", ": deep [ ] 0 5000 for _ => to x [ x ] end ; deep deep = .");
    const big = ": deep [ ] 0 100000 for _ => to x [ x ] end ; ";
    try expectErr(error.TooDeep, big ++ "deep deep = .");
    try expectErr(error.TooDeep, big ++ "deep deep < .");
    try expectErr(error.TooDeep, big ++ "#{ deep }");
    try expectErr(error.TooDeep, big ++ "self deep send");
    try expectOut("true ", "1 1 = .");
}

test "a failed definition leaves no name" {
    try expectErr(error.UnknownWord, ": f nosuch ;");
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    var heap: root.Heap = .{};
    defer heap.deinit();
    var vm = try root.Vm.init(heap.allocator(), &buf.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    try std.testing.expect(!root.run(&vm, ": f nosuch ;", "error"));
    buf.clearRetainingCapacity();
    try std.testing.expect(!root.run(&vm, "f", "error"));
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "unknown word") != null);
    // one that was there stays
    try std.testing.expect(root.run(&vm, ": g 1 ;", "error"));
    try std.testing.expect(!root.run(&vm, ": g nosuch ;", "error"));
    buf.clearRetainingCapacity();
    try std.testing.expect(root.run(&vm, "g .", "error"));
    try std.testing.expectEqualStrings("1 ", buf.written());
}

test "a pure mark is looked at again" {
    try expectErr(error.Failed, ": a 1 drop ; : b a ; pure : a \"x\" print ; : c b ; pure");
}

test "a large negative power of -1 is found at once" {
    try expectOut("1/1 ", "use: math -1 -4000000000000 pow .");
}

test "a thread has its parent's args and numbers of its own" {
    try expectOut("false ", "self to me '( random parent swap send ) thread to t '( random parent swap send ) thread to u receive receive = . t wait u wait");
}

test "the test helpers see what eval lets pass" {
    try testing.expectError(error.TaskOrThreadFailed, output("'( 1 0 / ) spawn run-tasks"));
    try testing.expectError(error.Unterminated, output(": f 1"));
}

test "stack, choice and random words" {
    try expectOut("5 ", "5 1 2 3 3drop .");
    try expectOut("1 3 ", "1 2 3 2 pick . 0 pick . drop drop drop");
    try expectOut("7 7 ", "3 7 max . 7 3 max . ");
    try expectOut("true false 7 ", "false true or . false false or . 5 3 or .");
    try expectOut("2 1 -2 ", "7 5 floor-mod . -4 5 floor-mod . -7 5 mod .");
    try expectOut("1 2 ", "true 1 2 pick-one . false 1 2 pick-one .");
    try expectOut("[0 3] ", "\"abca\" \"a\" chars-at .");
    try expectOut("true ", "7 seed random random 7 seed random random to d to c to b to a a c = b d = and .");
    try expectOut("[\"c\" \"a\" \"b\"] ", "[ \"a\" \"b\" \"c\" ] [ 2 3 1 ] sort-by .");
    try expectErr(error.OutOfRange, "[ 1 ] [ ] sort-by");
}

test "words that make words and names" {
    try expectOut("{:a 1} ", "[ :a 1 ] >map .");
    try expectOut("abc ", "\"A-b_ C\" str-loose print \" \" print");
    try expectOut("42 ", ": answer 6 7 * compile-literal ; immediate : f answer ; f .");
    // the name is seen and left in the input, where it is then compiled
    try expectOut("1 1 ", ": see-next peek-name print \" \" print ; immediate : f see-next 1 ; f .");
    try expectErr(error.Failed, "\"no\" fail");
    try expectErr(error.Quit, "3 exit");
    try expectErr(error.OutOfRange, "256 exit");
}

test "math: angles, logarithms and constants" {
    const near = "use: math : near ( a b -- ? ) - dup 0 < if negate end 0.000001 < ; ";
    try expectOut("true true true ", near ++ "0 sin 0 near . 0 tan 0 near . pi cos -1 near .");
    try expectOut("true true true ", near ++ "1 asin pi 2 / near . 1 acos 0 near . 1 atan pi 4 / near .");
    try expectOut("true true true ", near ++ "1 1 atan2 pi 4 / near . 0 cosh 1 near . 0 sinh 0 tanh + 0 near .");
    try expectOut("true true true true ", near ++ "8 log2 3 near . 81 3 log-base 4 near . 8 cbrt 2 near . 5 gamma 24 near .");
    try expectOut("true true ", near ++ "e ln 1 near . tau pi 2 * near .");
    try expectErr(error.Failed, "use: math 2 asin");
}

test "a thread has its parent's args" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    vm.args = &.{ "one", "two" };
    try root.loadPrelude(&vm);
    try evalWhole(&vm, "'( parent args send ) thread receive . wait");
    try testing.expectEqualStrings("[\"one\" \"two\"] ", aw.written());
}

test "C functions of a shared library" {
    try expectOut("5 ", "c-function c-abs \"libc.so.6\" \"abs\" ( i32 -- i32 ) -5 c-abs .");
    try expectOut("1.0 8.0 ", "c-function c-cos \"libm.so.6\" \"cos\" ( f64 -- f64 ) c-function c-pow \"libm.so.6\" \"powf\" ( f32 f32 -- f32 ) 0 c-cos . 2 3 c-pow .");
    // decimals and whole numbers go their own ways, whatever their order
    try expectOut("12.0 ", "c-function c-ldexp \"libm.so.6\" \"ldexp\" ( f64 i32 -- f64 ) 1.5 3 c-ldexp .");
    try expectOut("5 nil ", "c-function c-len \"\" \"strlen\" ( str -- u64 ) c-function c-env \"\" \"getenv\" ( str -- str ) \"hello\" c-len . \"NO_SUCH_VARIABLE_HERE\" c-env .");
    try expectOut("*u8[7 7 7] ", "c-function c-set \"\" \"memset\" ( ptr i32 u64 -- ) *u8[ 0 0 0 ] to b b 7 3 c-set b .");
    // through a definition, a quotation and a thread
    try expectOut("3 ", "c-function c-abs \"libc.so.6\" \"abs\" ( i32 -- i32 ) self to me : f -3 c-abs ; '( parent f send ) thread receive . wait");
    try expectErr(error.TypeMismatch, "c-function c-abs \"libc.so.6\" \"abs\" ( i32 -- i32 ) \"x\" c-abs");
    try expectErr(error.OutOfRange, "c-function c-abs \"libc.so.6\" \"abs\" ( i32 -- i32 ) 3000000000 c-abs");
    try expectErr(error.Failed, "c-function f \"libnosuch.so\" \"f\" ( -- )");
    try expectErr(error.Failed, "c-function f \"libc.so.6\" \"nosuchsymbol\" ( -- )");
    try expectErr(error.Failed, "c-function f \"libc.so.6\" \"abs\" ( int -- )");
}

test "fractions have 64-bit parts and calls go deep" {
    try expectOut("10000000000/1 1/10000000000 ", "10000000000 1 ratio . 1 10000000000 ratio .");
    try expectOut("20000000001/2 ", "10000000000 1/2 + .");
    try expectErr(error.OutOfRange, "1 4000000000000 ratio 1 4000000000001 ratio *");
    try expectOut("20000 ", ": down ( n -- n ) dup 0 = not if 1- down 1+ end ; 20000 down .");
    try expectOut("5000 ", "0 5000 for i => i end depth .");
}

test "structs inside unions and structs" {
    const types = "struct Note pitch u7 dur r128 ; struct Cue at i64 note Note ; union Event note Note cue Cue rest ; ";
    try expectOut("60 ", types ++ "#Note{ 60 1/4 } Event.note match | :note ? .pitch . | :cue ? drop | _ drop end");
    try expectOut("62 ", types ++ "#Cue{ 0 #Note{ 62 1/8 } } .note .pitch .");
    try expectOut("true ", types ++ "#Note{ 60 1/4 } Event.note is Event .");
    try expectErr(error.TypeMismatch, types ++ "5 Event.note");
    try expectErr(error.TypeMismatch, types ++ "#Cue{ 0 5 }");
    try expectErr(error.TypeMismatch, types ++ "#Note{ 1 1/4 } Event.cue");
    try expectErr(error.TypeMismatch, types ++ "#Cue{ 0 #Note{ 1 1/4 } } :note 5 assoc");
    try expectErr(error.UnknownWord, "struct A x Nothing ;");
    // a copy in another thread is checked the same
    try expectOut("60 ", types ++ "self to me '( parent #Note{ 60 1/4 } Event.note send ) thread receive match | :note ? .pitch . | _ drop end wait");
}

test "square roots of large numbers" {
    try expectOut("65536 3037000499 ", "use: math 4294967296 sqrt . 9223372030926249001 sqrt .");
    try expectOut("true ", "use: math 9223372036854775807 sqrt 3037000499.0 > .");
}

test "a union may hold itself" {
    const tree = "union Tree leaf num node Tree ; ";
    try expectOut("1 ", tree ++ ": depth ( t -- n ) match | :leaf ? drop 0 | :node ? depth 1+ end ; 1 Tree.leaf Tree.node depth .");
    try expectErr(error.TypeMismatch, tree ++ "5 Tree.node");
}

test "a misspelled type in a union is refused" {
    try expectErr(error.UnknownWord, "struct Note x i64 ; union E note Nte ;");
    try expectErr(error.UnknownWord, "union E Nte ;");
}

test "a field keeps the type it was declared with" {
    const old = "struct N x i64 ; struct W n N ; ";
    try expectErr(error.TypeMismatch, old ++ "struct N y str ; #W{ #N{ \"a\" } }");
    // the old values still fit, and so does a declaration that says the same again
    try expectOut("1 2 ", old ++ "#N{ 1 } to v struct N y str ; #W{ v } .n .x . struct N x i64 ; #W{ #N{ 2 } } .n .x .");
    try expectErr(error.TypeMismatch, "struct N x i64 ; union E one N ; struct N x str ; #N{ \"a\" } E.one");
    try expectErr(error.TypeMismatch, "union T leaf num node T ; 1 T.leaf to v union T leaf str node T ; v T.node");
    // copied to another thread the check is the same
    try expectOut("3 ", old ++ "self to me '( parent #W{ #N{ 3 } } send ) thread receive .n .x . wait");
}

test "a union variant that looks like a misspelled kind is warned about" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    try vm.eval("struct Note x i64 ;\nunion E\n  note strr ;");
    try testing.expectEqual(1, vm.warnings.items.len);
    try testing.expectEqual(3, vm.warnings.items[0].line);
    try testing.expectEqual(8, vm.warnings.items[0].column);
    try testing.expect(std.mem.indexOf(u8, vm.warnings.items[0].message, "kind of `note`: str?") != null);
    // each of these is one too: a type in small letters, a size there is none of, swapped letters
    for ([_][]const u8{ "union A x note ;", "union B x i46 ;", "union C x nmu ;", "union D x vec ;" }) |src| {
        const had = vm.warnings.items.len;
        try vm.eval(src);
        try testing.expectEqual(had + 1, vm.warnings.items.len);
    }
    // plain variants, a variant with a kind, and the first word of all are not
    const had = vm.warnings.items.len;
    try vm.eval("union F none some num ; union G strr stop go rest ; union H x num strr num ; union I on off ;");
    try testing.expectEqual(had, vm.warnings.items.len);
}

test "a local that hides a built-in word is warned about" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    try testing.expectEqual(0, vm.warnings.items.len);
    try vm.eval(": f ( word depth -- )  word depth =>\n  depth drop ;");
    try testing.expectEqual(1, vm.warnings.items.len);
    try testing.expectEqual(1, vm.warnings.items[0].line);
    try testing.expectEqual(29, vm.warnings.items[0].column);
    try testing.expect(std.mem.indexOf(u8, vm.warnings.items[0].message, "`depth`") != null);
    // `to`, a quotation's header, and a word of the prelude
    try vm.eval(": g 1 to dup ;");
    try vm.eval(": h '( swap => swap ) drop ;");
    try vm.eval(": kk 1 to nip ;");
    try testing.expectEqual(4, vm.warnings.items.len);
    // once a local, and not for names of one's own
    try vm.eval(": m 1 to dup 2 to dup ;");
    try testing.expectEqual(5, vm.warnings.items.len);
    try vm.eval(": shout ; : n 1 to shout 2 to mine ;");
    try testing.expectEqual(5, vm.warnings.items.len);
}

test "a definition names its inputs before =>" {
    try expectOut("2 1 ", ": f ( num num -- ) a b => b . a . ; 1 2 f");
    try expectOut("2 1 ", ": f a b => b . a . ; 1 2 f");
    try expectOut("8 ", ": h ( n -- ) \\ a note\n  ( more -- )\n  n => n . ; 8 h");
    // without names the body is read as it stands, comments too
    try expectOut("9 ", ": k ( x -- ) ( y -- )\n  . ; : l ; l 9 k");
    try expectOut("0 1 2 ", "0 2 for _ => 0 2 for _ => end end 0 3 for i => i . end");
}

test "a stack comment that does not match the code is warned about" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    // right, passing through, no comment, open counts, prose, and code that cannot be followed
    try vm.eval(": a ( x y -- z ) + ; : b ( x y -- x z ) 1 + ; : c 1 ; : d ( ... -- n ) 1 ;");
    try vm.eval(": e \\ not an effect\n 1 ; : f ( '(--) -- ) call ; : g ( \"name\" -- ) parse-name drop ;");
    try testing.expectEqual(0, vm.warnings.items.len);
    try vm.eval(": h ( a -- b ) + ;");
    try testing.expectEqual(1, vm.warnings.items.len);
    try testing.expectEqual(5, vm.warnings.items[0].column);
    try testing.expectEqualStrings("`h` says ( a -- b ) but the code does ( num num -- num )", vm.warnings.items[0].message);
    try vm.eval(": i ( a b -- c ) a b => a b ; : j ( item -- ) drop 1 ; : k \\ note\n ( item -- ) 1 ;");
    try testing.expectEqual(4, vm.warnings.items.len);
}

test "a signature of types binds the word and its callers" {
    try expectOut("true ", ": between ( num num num -- bool )  x lo hi => x lo >= x hi <= and ; 5 1 9 between .");
    try expectOut("63 ", "struct Note pitch u7 ; : up ( Note num -- Note )  n by => n :pitch n .pitch by + assoc ; #Note{ 60 } 3 up .pitch .");
    try expectOut("[\"1\" \"2\"] 3 ", ": s ( [num] -- [str] ) '(>str) map ; [ 1 2 ] s . : t ( num '(num -- num) -- num ) call ; 1 '(2 +) t .");
    for ([_][]const u8{
        ": bad ( num -- str ) 1 + ;",
        ": bad ( a -- a ) 1 + ;",
        ": bad ( num -- num ) + ;",
        ": bad ( num -- num num ) ;",
        ": g ( [num] -- num ) 0 get ; : h ( -- num ) [ \"a\" ] g ;",
        ": s ( [str] -- [num] ) '(1 +) map ;",
        ": sq ( num -- num ) dup * ; : k \"a\" sq ;",
        "union E a num b ; : u ( E -- num ) match | :a x ? x end ;",
        "union E a num b ; : u ( E -- num ) match | :a x ? x | :b ? \"no\" end ;",
    }) |src| try expectErr(error.TypeMismatch, src);
}

test "a value cannot be a name" {
    for ([_][]const u8{
        ": 5 6 ;",                ": 1/2 6 ;",            ": -0.5 6 ;",        ": :k 6 ;",
        ": error.x 6 ;",          "1 to 5",                ": f ( 5 -- )  5 => ;",   "'( 1 => ) drop",
        "1 constant 7",                       "\"9\" '( ) define", "'( 1 + => ) drop",
        "'( x [ ] => ) drop",      "c-function 3 \"\" \"abs\" ( i32 -- i32 )",
    }) |src| try expectErr(error.Syntax, src);
    // names with digits and marks in them are names
    try expectOut("1 2 3 ", ": 2nd 1 ; : x5 2 ; 3 to 1+x 2nd . x5 . 1+x .");
    try expectOut("[3 7] ", "[ [ 1 2 ] [ 3 4 ] ] '( pair_1 => pair_1 sum ) map .");
}

test "a definition that takes a built-in word's name is warned about" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    try root.loadPrelude(&vm);
    try vm.eval(": mine 1 ; : mine 2 ;");
    try testing.expectEqual(0, vm.warnings.items.len);
    try vm.eval(": dup 1 ;");
    try testing.expectEqual(1, vm.warnings.items.len);
    try testing.expectEqual(3, vm.warnings.items[0].column);
    try testing.expect(std.mem.indexOf(u8, vm.warnings.items[0].message, "hides the built-in word `dup`") != null);
    try vm.eval("in: own : print 1 ; in: user 5 constant drop");
    try testing.expectEqual(3, vm.warnings.items.len);
    try testing.expect(std.mem.indexOf(u8, vm.warnings.items[1].message, "hides") != null);
}

test "a word of whole numbers runs as machine code, to the same results and errors" {
    try expectOut("6765 ", ": fib  dup 2 kernel/< not if dup 1 - fib swap 2 - fib + end ; 20 fib .");
    try expectOut("499500 -3 3 ", ": s ( num -- num ) n => 0 to t 0 n for i => t i + to t end t ; 1000 s . -7 2 / . 7 2 / .");
    try expectOut("10000000 ", ": up ( num num -- num ) i n => i n < if i 1 + n up | i end ; 0 10000000 up .");
    // what is out of the ordinary is left to the interpreter
    try expectErr(error.OutOfRange, ": sq dup * ; 4000000000 sq .");
    try expectErr(error.DivideByZero, ": q ( num num -- num ) / ; 1 0 q .");
    try expectErr(error.CallDepth, ": deep ( num -- num ) n => n 0 = if 0 | n 1 - deep 1 + end ; 100000 deep .");
    try expectOut("6.25 true ", ": sq dup * ; 2.5 sq . : n ( bool -- bool ) not ; false n .");
    // a word redefined is compiled again
    try expectOut("3 21 ", ": r 1 + ; : twice r r ; 1 twice . : r 10 + ; 1 twice .");
}

test "a loop outside a definition runs as machine code, boxes and all" {
    try expectOut("512198 ", "0 <box> to acc 0 100 for _ => acc @ 3 + 7 * 1000003 mod acc ! end acc @ .");
    // two names for one box, which no copy of each would do for
    try expectOut("55 55 ", "0 <box> to a a to b 0 5 for i => a @ 1 + a ! b @ 10 + b ! end a @ . b @ .");
    try expectOut("4974 ",
        \\: bump ( <num> -- ) b => b @ 1 + b ! ; 0 <box> to c
        \\: many ( <num> num -- ) b m => 0 m for i => b @ i + b ! end ; c 100 many
        \\0 24 for _ => c bump end c @ .
    );
    // given up part of the way, nothing has been done twice
    try expectErr(error.OutOfRange, "1 <box> to p 0 100 for _ => p @ 2 * p ! end");
}

test "a box a word makes for itself is one of its locals in machine code" {
    try expectOut("45 16.0 ",
        \\: a ( -- num ) 0 <box> to x 0 10 for i => x @ i + x ! end x @ ; a .
        \\: c ( -- num ) 0.5 <box> to x 0 5 for _ => x @ 2.0 * x ! end x @ ; c .
    );
    // one box under two names
    try expectOut("8 ", ": b ( num -- num ) n => n <box> to x x to y x @ 1 + y ! x @ ; 7 b .");
    // a new box every turn, and one that leaves its word: left to the interpreter
    try expectOut("3 9 ",
        \\: e ( -- num ) 0 <box> to t 0 3 for i => i <box> to x x @ t @ + t ! end t @ ; e .
        \\: m ( num -- <num> ) n => n <box> to x x ; 9 m @ .
    );
    try expectErr(error.OutOfRange, ": g ( num -- num ) n => n <box> to x x @ x @ * x ! x @ ; 4000000000 g .");
}

test "native code gives a flag as a flag, however the word ends" {
    try expectOut("true false ", ": t ( num -- bool ) 2 <= ; 1 t . 5 t .");
    try expectOut("true false ", ": e 2 mod 0 = ; : f e ; 4 f . 3 f .");
    try expectOut("false true ", ": g ( num num -- bool ) a b => a b <= if a b = | true end ; 1 2 g . 3 2 g .");
}

test "iota, map, filter and fold run as one loop where the quotation allows" {
    try expectOut("3333366666 ", "100000 iota '(2 *) map '(3 mod 0 =) filter 0 '(+) fold .");
    try expectOut("[true true false] 4950 ", "100 iota '(2 <) map 3 take . 100 iota sum .");
    try expectOut("[10 11 12] ", "10 to k 100 iota '(k +) map 3 take .");
    // what the loop cannot do is left to the words as they are written
    try expectErr(error.TypeMismatch, "200 iota '(2 <=) map 0 '+ fold .");
    try expectErr(error.DivideByZero, "200 iota '(1 swap /) map .");
    try expectOut("[1.5 2.5] ", "[ 0.5 1.5 ] '(1 +) map .");
}

test "a chain of vector words runs as one loop, across words" {
    try expectOut("3333366666 ",
        \\: doubled '(2 *) map ; : thirds '(3 mod 0 =) filter ;
        \\: work 100000 iota doubled thirds sum ; work .
    );
    try expectOut("50 328350 ",
        \\: a 100 iota '(1 +) map '(dup *) map '(2 mod 0 =) filter length ; a .
        \\: c ( num -- num ) n => n iota '(x => x x *) map sum ; 100 c .
    );
    try expectOut("12 39800 0 ", ": d ( [num] -- num ) '(2 *) map sum ; [ 1 2 3 ] d . 200 iota d . [ ] d .");
    try expectOut("49 ", ": k ( num -- num ) to n 101 iota '(n =) filter '(n *) map sum ; 7 k .");
    // a vector that is kept is built as ever, and what is thrown away still fails
    try expectOut("[0 2 4] ", ": g ( -- [num] ) 3 iota '(2 *) map ; g .");
    try expectErr(error.DivideByZero, ": k 100 iota '(0 swap /) map drop ; k");
    try expectErr(error.DivideByZero, ": l 100 iota '(50 - 1 swap /) map sum ; l .");
}

test "decimals run as machine code, to the same results and errors" {
    try expectOut("1498.4999999998852 ",
        \\: work ( num -- num )  n => 0.0 to a 0 n for i => a 1.5 + 0.999 * to a end a ;
        \\3000000 work .
    );
    try expectOut("3.5 3 ", ": s ( num num -- num ) + ; 1.5 2 s . 1 2 s .");
    try expectOut("false false false ", ": n ( num -- bool bool bool ) x => x x = x 1.0 < 1.0 x < ; 1000000000000000000000.0 to h 0 20 for i => h h * to h end h h - n . . .");
    // a whole number and a decimal are compared exactly
    try expectOut("false ", ": e ( num num -- bool ) = ; 9007199254740993 9007199254740992.0 e .");
    try expectOut("2475.0 0 ", ": t ( [num] -- num ) 0 '+ fold ; 100 iota '(0.5 *) map t . [ ] t .");
    try expectErr(error.DivideByZero, ": d ( num num -- num ) / ; 1.0 0.0 d .");
}

test "a struct that is only read is never built" {
    try expectOut("2000003000000 ",
        \\struct P x num y num ;
        \\: work ( num -- num )  n => 0 to a 0 n for i => #P{ x: i y: 2 } to p a p .x + p .y + to a end a ;
        \\2000000 work .
    );
    // what a name holds is its own, whatever is read before it is given another
    try expectOut("12 ",
        \\struct P x num y num = 10 ;
        \\: k ( num -- num ) to v #P{ x: v } to p p .x #P{ x: 2 y: 0 } to p p .x + p .y + ;
        \\10 k .
    );
    try expectErr(error.OutOfRange, "struct B x u8 ; : m ( num -- num ) to v #B{ x: v } .x ; 7 m . 300 m .");
}

test "ratios run as machine code, to the same results and errors" {
    try expectOut("18452437/63 ",
        \\: work ( num -- num )  n => 0 1 ratio to a 1 n for i => a 1 i 10 mod 1 + ratio + to a end a ;
        \\1000000 work .
    );
    try expectOut("2/1 7/4 true false true true ",
        \\: c ( num num -- bool ) = ; : l ( num num -- bool ) < ; : d ( num num -- num ) / ; : a ( num num -- num ) + ;
        \\1/2 3/2 a . 7/2 2 d . 2/1 2 c . 1/2 2/3 c . 1/3 1/2 l . 1/2 2/4 c .
    );
    try expectErr(error.DivideByZero, ": m ( num num -- num ) ratio ; 1 2 m . 1 0 m .");
    try expectErr(error.OutOfRange, ": sq ( num -- num ) dup * ; 1/3 sq . 1/9223372036854775807 sq .");
}

test "a ratio with a part beyond 32 bits is left to the interpreter" {
    try expectOut("4611686014132420609/1 2147483647/1 2147483648/1 ",
        \\: a ( num num -- num ) + ; : sq ( num -- num ) dup * ;
        \\2147483647/1 sq . 2147483646/1 1 a . 2147483647/1 1 a .
    );
    try expectOut("4/1 [3/2 5/2] ", ": k ( [num] -- [num] num ) '(1 +) map dup sum ; [ 1/2 3/2 ] k . .");
}

test "r64 holds a ratio whose parts fit in 32 bits, r128 any" {
    try expectOut("true true false true :r128 ", "1/2 is r64 . 1/2 is r128 . 2147483648/1 is r64 . 2147483648/1 is r128 . 1/2 type-of .");
    try expectErr(error.OutOfRange, "struct D d r64 ; #D{ 1/2 } drop #D{ 1/2147483648 }");
}

test "r32 holds a ratio whose parts fit in 16 bits, in compiled code too" {
    try expectOut("true true true false false false false ", "1/4 is r32 . 32767/2 is r32 . -32768/1 is r32 . 32768/1 is r32 . -32769/1 is r32 . 1/32768 is r32 . 5 is r32 .");
    // it is the fraction in its lowest terms that counts
    try expectOut("true ", "40000/80000 is r32 .");
    try expectOut("#D{1/4} 1/2 ", "struct D d r32 ; #D{ 1/4 } . : f ( r32 -- r32 ) 2 * ; 1/4 f .");
    try expectErr(error.OutOfRange, "struct D d r32 ; #D{ 1/32768 }");
    try expectErr(error.TypeMismatch, "struct D d r32 ; #D{ 1 }");
    const make = "struct D d r32 ; : mk ( num num -- D ) a b => #D{ a b ratio } ; " ++
        ": lots ( num num -- num ) from-a from-b => 0 to s 0 200 for i => from-a i + from-b i + mk .d to d s d 0 > if 1 | -1 end + to s end s ; ";
    try sameCompiled(make ++ "1 1 lots . -500 1 lots . 32567 1 lots . 1 32567 lots . -32768 1 lots .");
    // one past each end, reached only after the loop is running
    for ([_][]const u8{ "32570 1 lots", "1 32570 lots", "-32769 1 lots" }) |src| {
        const text = try std.fmt.allocPrint(testing.allocator, "{s}{s}", .{ make, src });
        defer testing.allocator.free(text);
        try expectErr(error.OutOfRange, text);
    }
}

test "buffers are read and written by machine code, to the same results and errors" {
    try expectOut("348513 ",
        \\: work ( num -- num )  n => n buffer u8 to b 0 to c 2 n for i => b i get 0 = if c 1 + to c i i * to j while j n < ? b j 1 set! j i + to j end end end c ;
        \\5000000 work .
    );
    // a word that gives up has not written: the interpreter does it once, from the start
    try expectOut("*u8[11 21 31] ",
        \\: inc ( Buffer -- ) to b 0 b length for i => b i b i get 1 + set! end ;
        \\*u8[ 10 20 30 ] to g g inc g .
    );
    // given up deep down, after it had written
    try expectOut("30000 *u8[1] ",
        \\: down ( num -- num ) dup 0 = not if 1 - down 1 + end ;
        \\: go ( Buffer -- num ) to b b 0 b 0 get 1 + set! 30000 down ;
        \\*u8[ 0 ] to g g go . g .
    );
}


/// `src` with test/vocab among the folders modules come from
fn vocabOutput(src: []const u8, expected: anyerror![]const u8) !void {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    vm.io = testing.io;
    vm.search = &.{"test/vocab"};
    try root.loadPrelude(&vm);
    if (expected) |text| {
        try evalWhole(&vm, src);
        try testing.expectEqualStrings(text, aw.written());
    } else |e| try testing.expectError(e, evalWhole(&vm, src));
}

test "a Zig vocabulary: values cross both ways" {
    try vocabOutput("use: kit  200 100 add-u8 .  3 halve .  true flip .  \"abc\" shout print", "300 1.5 false ABC");
    try vocabOutput("use: kit  4 even? .  7 2 div-mod . .  no-such-word", error.UnknownWord);
    try vocabOutput("use: kit  4 even? .  7 2 div-mod . .", "true 1 3 ");
    try vocabOutput("use: kit  8 half .  7 half .", "4 nil ");
    try vocabOutput("use: kit  \"42\" parse-num .  \"x\" parse-num .", "42 error.invalid-character ");
    try vocabOutput("use: kit  1 check-positive .  0 check-positive .", "ok error.not-positive ");
}

test "a Zig vocabulary: arrays and buffers" {
    try vocabOutput("use: kit  \"four\" count-bytes .  #u8[ 1 2 ] count-bytes .  5 squares .", "4 2 #i32[0 1 4 9 16] ");
    try vocabOutput("use: kit  #i64[ 1 2 3 ] total .", "6 ");
    try vocabOutput(
        \\use: kit  2 buffer f32 to out  2 buffer f32 to in  in 0 2.0 set!  in 1 4.0 set!
        \\out in 0.5 add-scaled  out 1 get .  out 0 get .
    , "2.0 1.0 ");
    // an array is not to be written in, and the kind of number must be right
    try vocabOutput("use: kit  #f32[ 1.0 ] #f32[ 1.0 ] 1 add-scaled", error.TypeMismatch);
    try vocabOutput("use: kit  #i32[ 1 ] total", error.TypeMismatch);
}

test "a Zig vocabulary: what does not fit" {
    try vocabOutput("use: kit  256 0 add-u8", error.OutOfRange);
    try vocabOutput("use: kit  biggest", error.OutOfRange);
    try vocabOutput("use: kit  -1 squares", error.OutOfRange);
    try vocabOutput("use: kit  : f ( -- num )  \"a\" 1 add-u8 ;", error.TypeMismatch);
    try vocabOutput("use: kit  helper", error.UnknownWord);
}

test "a Zig vocabulary: helpers, Pastiche beside it, refer and threads" {
    try vocabOutput("use: kit  5 twice .  5 quad .  : f ( -- num ) 3 quad 1 0 add-u8 + ;  f .", "10 20 13 ");
    try vocabOutput("refer kit as k  2 k/twice .", "4 ");
    // a thread that printed would write to the test runner's own output
    try vocabOutput("use: kit  '( 21 twice 42 assert= ) thread wait  \"done\" print", "done");
}

/// the warnings `src` gives, with test/vocab among the folders modules come from
fn expectWarnings(src: []const u8, expected: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(arena.allocator(), &aw.writer);
    vm.io = testing.io;
    vm.search = &.{"test/vocab"};
    try root.loadPrelude(&vm);
    try vm.eval(src);
    for (expected, 0..) |part, i| {
        if (i >= vm.warnings.items.len) return error.WarningMissing;
        const got = vm.warnings.items[i].message;
        if (std.mem.indexOf(u8, got, part) == null) {
            std.debug.print("warning {d} is: {s}\n", .{ i, got });
            return error.OtherWarning;
        }
    }
    try testing.expectEqual(expected.len, vm.warnings.items.len);
}

test "a name that means two things is warned about" {
    try expectWarnings("use: left use: right", &.{"`shared` of right hides `shared` of left"});
    try expectWarnings(": own 2 ; use: left", &.{"`own` of left is hidden by your own `own`"});
    try expectWarnings("use: clash", &.{ "`add` of clash.zig hides the built-in word `add`", "`hi` replaces the Zig word" });
}

test "a file that is not read is warned about, once" {
    try expectWarnings("in: left : x 1 ; in: user use: left use: left", &.{"left.pstc is not read"});
    // a vocabulary with no file of its name is nothing to say
    try expectWarnings("in: nofile : x 1 ; in: user use: nofile", &.{});
    try expectWarnings("use: left use: left", &.{});
}

test "a module does not see the words of the program that uses it" {
    try vocabOutput("use: left own .", "1 ");
    try vocabOutput(": quad-helper 1 ; use: kit 1 quad .", "4 ");
    try expectOut("2 ", ": top 1 ; in: m : f top 1 + ; f .");
}

/// The same program compiled and interpreted, with a heap that collects.
fn sameCompiled(src: []const u8) !void {
    var texts: [2][]u8 = undefined;
    for (&texts, [_]bool{ true, false }) |*text, native| {
        var heap: root.Heap = .{};
        defer heap.deinit();
        var aw: Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var vm = try root.Vm.init(heap.allocator(), &aw.writer);
        vm.heap = &heap;
        vm.native = native;
        try root.loadPrelude(&vm);
        try evalWhole(&vm, src);
        text.* = try testing.allocator.dupe(u8, aw.written());
    }
    defer for (texts) |t| testing.allocator.free(t);
    try testing.expectEqualStrings(texts[1], texts[0]);
}

test "strings run as machine code, to the same results and errors" {
    try expectOut("item 5 x 8 ", ": f ( num -- str ) n => \"item \" n >str concat \" x\" concat ; 5 f . 5 f length .");
    try sameCompiled(
        \\: join ( num -- str ) n => "" to s 0 n for i => s i >str concat "," concat to s end s ;
        \\0 join . 12 join . 3000 join length .
        \\: w ( any -- str ) >str ; 1 w . 2.0 w . 2.5 w . true w . 1/3 w . "s" w .
        \\: e ( any any -- bool ) = ; "a" "a" e . "a" "ab" e . 1 "a" e . 1 1 e .
        \\: l ( str str -- bool ) < ; "a" "b" l . "ab" "a" l . "a" "a" l .
        \\: u ( str -- str ) upper "x" concat lower ; "Hello" u .
        \\: c ( num -- str ) n => n 0 < if "neg" | "pos" end ; 0 1 - c . 1 c .
        \\: r ( num -- str ) n => n 0 = if "" | n 1 - r n >str concat end ; 30 r .
        \\: m ( num -- num ) iota '(>str length) map 0 '+ fold ; 1000 m .
        \\200 iota '(>str "!" concat) map 199 get .
        \\"" to s 0 10 for i => s i >str concat to s end s .
        \\"z" <box> to b 0 5 for i => b @ i >str concat b ! end b @ .
        \\struct N  name str n num ;
        \\: k ( str num -- str ) s n => #N{ s n } to p p .name p .n >str concat ; "bob" 3 k .
    );
    try expectErr(error.TypeMismatch, ": a ( any any -- any ) + ; \"a\" \"b\" a .");
    try expectErr(error.DivideByZero, ": g ( num -- str ) n => n >str 10 n / >str concat ; 0 g .");
}

test "a string added to does not change under those who have it" {
    try sameCompiled(
        \\: g ( str -- str str ) s => s "-a" concat s "-b" concat ;
        \\"root" g . . "x" "y" concat g . . "" g . . 7 >str g . .
        \\: h ( str -- str ) dup concat dup concat ; "ab" h . "abcdefghijklmnop" h .
        \\5 >str "wxyz" concat to a a 0 2 substr "Q" concat . a . a 1 4 substr "R" concat .
        \\a "S" concat . a "T" concat . a .
    );
}

test "strings native code holds outlive a collection" {
    try sameCompiled(
        \\: ch ( num -- str ) n => n >str "-first" concat to keep
        \\  0 n for i => i >str "-abcdefghijklmnopqrstuvwxyz" concat drop end keep ;
        \\2000000 ch . 1500000 ch 1000000 ch . .
        \\0 to t 0 1500000 for i => i >str "-abcdefghijklmnopqrstuvwxyz" concat "=" concat length t + to t end t .
    );
}

test "constants, true and false are compiled in" {
    try sameCompiled(
        \\7 constant seven 0.5 constant half "ab" constant text 1/3 constant third true constant yes
        \\: a ( num -- num ) n => 0 to s 0 n for i => s seven + to s end s ; 10 a . 10 a .
        \\: b ( -- any ) half 2 * ; b . : c ( str -- str ) text concat ; "x" c . : d ( -- any ) third third + ; d .
        \\: e ( num -- num ) n => 0 to s 0 n for i => yes if s i + to s end false if 99 to s end end s ; 10 e .
        \\: f ( num -- bool ) 3 < if true | false end ; 1 f . 5 f .
        \\0 <box> constant count : g ( -- ) count @ 1 + count ! ; g g count @ .
        \\8 constant seven 10 a .
    );
}

test "division by a number written in the word, for every sort of number" {
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    try src.appendSlice(testing.allocator,
        \\: hash ( num num -- num ) a b => a 1000003 mod 31 * b 1000000007 mod + ;
        \\
    );
    // the largest and the smallest, those around 0, and some of every size
    const from = [_][]const u8{ "9223372036854775807 i -", "i -9223372036854775807 + 1 -", "i 20 -", "i 1 - 4611686018427387904 +", "i 987654321987 * 5 -", "i -123456789123456 * 3 +" };
    for ([_]i64{ 1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12, 25, 64, 100, 125, 641, 4096, 1000003, 1073741824, 2147483646, 2147483647, 2147483648, 10000000000, -1, -2, -7, -64, -2147483648 }, 0..) |k, n| {
        for (from, 0..) |x, m| {
            // the smallest number has no opposite
            if (k == -1 and m == 1) continue;
            try src.print(testing.allocator,
                \\: w{0d}-{1d} ( num num -- num ) lo hi => 0 to s lo hi for i => {2s} to x s x {3d} / hash x {3d} mod hash x {3d} mod 0 = if 1 + end to s end s ; 0 40 w{0d}-{1d} .
                \\
            , .{ n, m, x, k });
        }
    }
    try sameCompiled(src.items);
    const loop = ": w ( num -- num ) n => 0 to s 1 n for i => s ";
    try expectErr(error.DivideByZero, loop ++ "i 0 / + to s end s ; 5 w");
    try expectErr(error.DivideByZero, loop ++ "i 0 mod + to s end s ; 5 w");
    // too large, with a number written in the word
    try expectErr(error.OutOfRange, loop ++ "9223372036854775807 + 1 + to s end s ; 5 w");
    try expectErr(error.OutOfRange, loop ++ "drop i -9223372036854775807 swap - to s end s ; 5 w");
}

test "conditions that jump at once" {
    try sameCompiled(
        \\: a ( num num -- num ) x n => 0 to s 0 n for i => i x < if s 1 + to s end i x < not if s 100 + to s end i x = not if s 10000 + to s end end s ;
        \\3 7 a . -1 7 a . 9 7 a .
        \\: b ( num -- num ) n => 0 to s 0 n for i => i 3 < i 5 = or i 6 = not and if s i + to s end 3 i < if s 100 + to s end end s ; 9 b .
        \\: c ( num num -- num ) x n => 0 to s 0 n for i => x i 1.0 * < if s 1 + to s end x i 1.0 * < not if s 100 + to s end x x = if s 10000 + to s end end s ;
        \\2.5 5 c . : big ( -- num ) 1.0 to x 0 400 for _ => x 10 * to x end x ; big big - 5 c .
        \\: d ( num -- num ) n => 0 to s 0 n for i => i 4 mod 0 = if s 1 + to s | i 4 mod 3 = not if s 100 + to s end end end s ; 11 d . -3 d .
        \\: e ( num -- bool ) n => false to f 0 n for i => i 2 = to f end f not ; 3 e . 5 e .
        \\: f ( num -- num ) n => 0 to s while n 0 = not ? n 2 mod 0 = to even n 1 - to n even if s n + to s end end s ; 9 f .
    );
}

test "values that go straight from one word to the next" {
    try sameCompiled(
        \\: a ( num -- num ) n => 1 to s 0 n for i => i dup * i swap - s + dup 7 mod swap over - + to s end s ; 20 a .
        \\: b ( num -- num ) n => 0 to s 0 n for i => s i to s i 1 + s * + s - to s end s ; 20 b .
        \\: c ( num -- num num ) n => 0 to s 0 to t 0 n for i => s t to s 1 + to t end s t ; 9 c . .
        \\: d ( num -- num ) n => 0 to s 0 n for i => i 1 + to j i j < if j | i end s + to s i j + s + to s end s ; 9 d .
        \\: e ( num -- num ) n => 0 to s 0 n for i => 5 i - i 5 - * 3 and i or s + to s end s ; 9 e .
        \\: f ( num num -- num ) n by => 0 to s 0 n by +for i => s i + to s i 9 for j => s j + to s end end s ; 9 2 f . 9 1 f . -9 -2 f .
    );
}

test "maps in compiled words" {
    try sameCompiled(
        \\: sq ( num -- num ) n => <map> to m 0 n for i => m i 7 mod i assoc to m end 0 to a 0 n for i => a m i 7 mod get + to a end a ; 100 sq .
        \\: own ( num -- Map ) n => <map> to m 0 n for i => m i 5 * i assoc to m end m ; 40 own . 0 own . 3 own length .
        \\: freq ( num -- Map ) n => <map> to m 0 n for i => m i 10 mod >str m i 10 mod >str 0 at-or 1 + assoc to m end m ; 100 freq .
        \\: words ( num -- Map ) n => <map> to m 0 n for i => m i i >str "." concat assoc to m end m ; 20 words .
        \\: names ( num -- str ) n => <map> to m 0 n for i => m i >str m i 1 - >str "" at-or i >str concat assoc to m end m n 1 - >str get ; 12 names .
        \\: decs ( num -- num ) n => <map> to m 0 n for i => m i 3 mod i 0.5 * assoc to m end m 1 get m length + ; 10 decs .
        \\: has ( num -- num ) n => <map> to m 0 to a 0 n for i => m i 3 * i assoc to m m i has? if a 1 + to a end end a ; 50 has .
        \\: old ( -- num num ) <map> to m 0 9 for i => m i i assoc to m end m to o m 5 99 assoc to m o 5 get m 5 get ; old . .
        \\: held ( -- num ) <map> to m m 1 1 assoc to m 0 3 for i => end m m 1 2 assoc to m 1 get ; held .
        \\: again ( num -- num ) n => 0 to a 0 n for i => <map> to m 0 i for j => m j i assoc to m end a m length + to a end a ; 30 again .
        \\: two ( num -- num ) n => <map> to m <map> to k 0 n for i => m i i assoc to m k i 4 mod m i get assoc to k end k 2 get m length + ; 30 two .
        \\: given ( Map num -- num ) m n => 0 to a 0 n for i => a m i 3 mod get + to a end a ;
        \\{ 0 5 1 6 2 7 } 10 given . { 0 0.5 1 1.5 2 2.5 } 10 given . { } 0 given . { 0 5 1 6 2 7 } 3 9 assoc 10 given .
        \\: grow ( Map num -- Map ) m n => 0 n for i => m i i assoc to m end m ; { } 40 grow length . { 1 2 } dup 5 grow . .
        \\: lit ( num -- num ) n => 0 to a 0 n for i => { 1 i 2 n } to m a m 1 get + m 2 get + to a end a ; 9 lit .
        \\: inner ( Map num -- Map ) m k => m k k assoc ; : outer ( num -- Map ) n => <map> to m 0 n for i => m i inner to m end m ; 9 outer .
        \\: keys ( num -- num ) n => <map> to m 0 n for i => m i 0.5 * i assoc to m end m 2.0 get m 2 get + ; 9 keys .
        \\: whole ( num -- num ) n => <map> to m 0 n for i => m i i assoc to m end m 2.0 get ; 9 whole .
        \\: flags ( num -- num ) n => <map> to m 0 n for i => m i 2 mod 0 = i assoc to m end m true get ; 9 flags .
        \\: mixed ( num -- any ) n => <map> to m 0 n for i => m i i assoc to m end m "a" 1.5 assoc to m m "a" get ; 9 mixed .
        \\{ } <box> constant b : boxed ( Box num -- ) c n => 0 n for i => c @ i i assoc c ! end ; b 30 boxed b @ length .
        \\: text ( Map num -- str ) m n => "" to s 0 n for i => s m >str concat to s end s ; { 1 2 } 2 text .
        \\: same ( Map num -- bool ) m n => false to f 0 n for i => m m = to f end f ; { 1 2 } 2 same .
        \\: many ( num -- num ) n => <map> to m 0 n for i => m i >str i >str assoc to m end 0 to a 0 n for i => a m i >str get length + to a end a ; 20000 many .
        \\'( 20000 many . 100 freq . 300 again . ) spawn '( 50 has . 300 own length . ) spawn run-tasks
        \\'( 0 200000 for i => { 1 2 } i 3 assoc to z end 7 . ) spawn run-tasks
    );
    const w = ": w ( num -- num ) n => <map> to m 0 n for i => m i i assoc to m end m n get ; ";
    try expectErr(error.OutOfRange, w ++ "5 w");
    try expectErr(error.OutOfRange, ": g ( Map num -- num ) m n => 0 to a 0 n for i => a m i get + to a end a ; { 0 1 } 5 g");
}

test "maps are compiled, and not left to the interpreter" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    if (@import("builtin").cpu.arch != .x86_64 or @import("builtin").os.tag != .linux) return;
    try evalWhole(&vm,
        \\: count ( num -- num ) n => <map> to m 0 n for i => m i >str m i >str 0 at-or 1 + assoc to m end m length ;
        \\: given ( Map num -- num ) m n => 0 to a 0 n for i => a m i 2 mod get + to a end a ;
        \\: grow ( Map num -- Map ) m n => 0 n for i => m i i assoc to m end m ;
        \\9 count . { 0 1 1 2 } 9 given . { } 9 grow length .
    );
    for ([_][]const u8{ "count", "given", "grow" }) |name| {
        const w = vm.lookup(name).?;
        try testing.expect(w.jit == .units and w.jit.units.nmade == 1);
    }
    try testing.expectEqualStrings("9 13 9 ", aw.written());
}

test "unions and structs run as machine code, to the same results" {
    try sameCompiled(
        \\union Shape  circle num square num none ;
        \\struct Note pitch u7 dur num ;
        \\union Event  note Note chord Vec rest num word str flag bool stop ;
        \\: area ( Shape -- num ) match | :circle r ? r r * 3 * | :square s ? s s * | :none ? 0 end ;
        \\: work ( num -- num ) n => 0 to t 0 n for i => i 3 mod 0 = if i 7 mod Shape.circle | i 5 mod Shape.square end area t + to t end t ;
        \\200 work . 5 Shape.circle area . 1.5 Shape.square area . Shape.none area . 1/2 Shape.circle area . 5 Shape.circle area .
        \\: len ( Event -- num ) match | :note n ? n .dur | :chord v ? v length | :rest d ? d | :word s ? s length | :flag f ? f if 1 | 0 end | :stop ? 9 end ;
        \\#Note{ 60 4 } Event.note len . [ 1 2 3 ] Event.chord len . 7 Event.rest len . "abcd" Event.word len . Event.stop len . #Note{ 61 1/4 } Event.note len . 8 Event.rest len .
        \\: ev ( num -- Event ) i => i 4 mod 0 = if #Note{ pitch: i dur: 2 } Event.note | i 4 mod 1 = if i Event.rest | i 4 mod 2 = if i >str Event.word | Event.stop end end end ;
        \\: song ( num -- num ) n => 0 to t 0 n for i => t i ev match | :note x ? x .pitch x .dur + | :rest d ? d | :word s ? s length | _ drop 100 end + to t end t ;
        \\100 song . 0 ev . 1 ev . 2 ev . 3 ev .
        \\: up ( Event -- Event ) match | :note n ? #Note{ pitch: n .pitch 1 + dur: n .dur } Event.note | _ end ;
        \\5 ev up . 4 ev up . 4 ev up 4 ev up = . 4 ev up 4 ev = .
        \\[ 0 ev 1 ev 2 ev 3 ev ] to all  all '(up) map .
        \\: mk ( num num -- Note ) p d => #Note{ p d } ; : sum2 ( Note -- num ) n => n .pitch n .dur + ; 60 2 mk sum2 . 60 0.5 mk sum2 . 60 2 mk .
    );
    try sameCompiled(
        \\struct Pair l any r any ;
        \\union Tree  leaf num node Pair ;
        \\: make ( num -- Tree ) d => d 0 = if 1 Tree.leaf | #Pair{ l: d 1 - make r: d 1 - make } Tree.node end ;
        \\: total ( Tree -- num ) match | :leaf n ? n | :node p ? p .l total p .r total + end ;
        \\9 make total . 3 make dup = . 3 make 4 make = . 2 make .
        \\#Pair{ 5 Tree.leaf 0.5 Tree.leaf } Tree.node total . #Pair{ 5 Tree.leaf 7 Tree.leaf } Tree.node total .
        \\union Any  one any two any none ;
        \\: hold ( Any -- any ) match | :one x ? x | :two x ? x | :none ? nil end ;
        \\3 Any.one hold . "a" Any.one hold . 4 Any.one hold . "b" Any.two hold . nil Any.two hold . 1/3 Any.one hold . { 1 2 } Any.one hold . Any.none hold .
        \\union Odd  small u7 big r64 deep r128 map Map flag bool f f32 self Odd list Vec ;
        \\: o ( Odd -- any ) match | :small x ? x 1 + | :big x ? x 1/2 + | :deep x ? x 1/2 + | :map m ? m 1 get | :flag f ? f not | :f x ? x 2 * | :self y ? y o | :list l ? l length end ;
        \\126 Odd.small o . 1/3 Odd.big o . 10000000000/3 Odd.deep o . 1/3 Odd.deep o . { 1 5 } Odd.map o . { 1 0.5 } Odd.map o . { 1 "x" } Odd.map o . { 1 7 } Odd.map o . true Odd.flag o . 0.5 Odd.f o .
        \\126 Odd.small Odd.self Odd.self o . [ 1 2 ] Odd.list o . [ 1 2 ] Odd.list Odd.self o . 3 Odd.small o .
        \\: wide ( num -- num ) n => 0 to t 0 n for i => t i 100 mod Odd.small Odd.self o + to t end t ; 300 wide .
        \\: rest? ( Odd -- bool ) match | :small ? drop true | _ drop false end ; 1 Odd.small rest? . true Odd.flag rest? .
        \\5 Odd.small constant five : usefive ( num -- num ) n => 0 to t 0 n for i => t five o + to t end t ; 9 usefive .
        \\{ 1 2 } constant mm : usemap ( num -- num ) n => 0 to t 0 n for i => t mm 1 get + to t end t ; 9 usemap .
        \\5 Odd.small <box> constant b : inbox ( Box num -- ) c n => 0 n for i => i Odd.small c ! end ; b 9 inbox b @ .
        \\: last ( num -- Odd ) n => 0 Odd.small to x 0 n for i => i 100 mod Odd.small to x end x ; 1000 last . 20000 last o .
        \\[ 1 Odd.small 2 Odd.small 1/2 Odd.big ] '(o) map . 200 iota '(100 mod Odd.small) map '(o) map sum .
        \\struct S a num b str c Vec ; : s ( num -- S ) n => #S{ n "q" [ n ] } ; 4 s . : sa ( S -- num ) x => x .a x .b length + ; 4 s sa . 4.5 s sa . 5 s sa .
        \\struct T t num u num ; : t ( num -- T ) n => #T{ n 2 } ; : tt ( num -- num ) n => 0 to s 0 n for i => s i t .t + to s end s ; 50 tt . 3 t 3 t = . 3 t 4 t = . 3 t .
        \\: same ( T T -- bool ) = ; 3 t 3 t same . 3 t 5 t same .
        \\: bothways ( num -- str ) n => n 2 mod 0 = if n t >str | n Odd.small >str end ; 2 bothways . 3 bothways .
        \\0 <box> constant r1 0 <box> constant r2 \ which task ends first is a matter of time
        \\'( 60000 last o 30000 wide + r1 ! ) spawn '( 200 wide 12 make total + r2 ! ) spawn run-tasks r1 @ . r2 @ .
    );
    // these are found before anything runs
    const u = "union U  a num b num c ; : loop ( num -- num ) n => 0 to t 0 n for i => i 5 = if U.c | i U.a end ";
    try expectErr(error.TypeMismatch, u ++ "match | :a x ? x | :b x ? x end t + to t end t ; 9 loop");
    try expectErr(error.TypeMismatch, u ++ "match | :a x ? x | :c x ? 1 | _ drop 0 end t + to t end t ; 9 loop");
    try expectErr(error.TypeMismatch, u ++ "match | :a x ? x | :d ? 1 | _ drop 0 end t + to t end t ; 9 loop");
    try expectErr(error.OutOfRange, "union U  a u7 ; : f ( num -- U ) n => 0 U.a to x 0 n for i => i U.a to x end x ; 200 f");
    try expectErr(error.TypeMismatch, "union U  a str ; : f ( any -- U ) n => \"\" U.a to x 0 5 for i => n U.a to x end x ; 200 f");
}

test "a union is compiled for a word it is given to, and taken apart there" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    if (@import("builtin").cpu.arch != .x86_64 or @import("builtin").os.tag != .linux) return;
    try evalWhole(&vm,
        \\union Shape  circle num square num list Vec none ;
        \\struct Pt x num y num ;
        \\: area ( Shape -- num ) match | :circle r ? r r * 3 * | :square s ? s s * | :list v ? v length | :none ? 0 end ;
        \\: made ( num -- Shape ) n => n 2 mod 0 = if n Shape.circle | Shape.none end ;
        \\: pt ( num -- Pt ) n => #Pt{ n 1 } ; : sum ( Pt -- num ) p => p .x p .y + ;
        \\2 Shape.circle area . [ 1 2 3 ] Shape.list area . 4 made area . 3 Shape.square area . 5 pt sum .
    );
    // one with a vector in it was left to the interpreter, without giving up on the rest
    for ([_][]const u8{ "area", "made", "pt", "sum" }) |name| {
        const w = vm.lookup(name).?;
        try testing.expect(w.jit == .units and w.jit.units.nmade == 1);
    }
    try testing.expectEqualStrings("12 3 48 9 6 ", aw.written());
}

test "a small word is interpreted until what it calls has grown" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    vm.native_small = false;
    try root.loadPrelude(&vm);
    try evalWhole(&vm,
        \\: r ( num -- num ) 1 + ; : f ( num -- num ) r ; 2 f . 3 f .
        \\: long ( num -- num ) n => 0 to s 0 n for i => s i + to s end s ; 4 long .
    );
    try testing.expect(vm.lookup("f").?.jit == .small);
    try testing.expect(vm.lookup("long").?.jit == .units);
    try evalWhole(&vm, ": r ( num -- num ) n => 0 to s 0 n for i => s i + to s end s ; 5 f .");
    try testing.expect(vm.lookup("f").?.jit == .units);
    try testing.expectEqualStrings("3 4 6 10 ", aw.written());
}

test "a word is compiled for each kind of values it is given" {
    try sameCompiled(
        \\: w ( any num -- any ) z n => z to s 0 n for i => s 1 + to s end s ;
        \\0 3 w . 0.5 3 w . 1/2 3 w . 0 3 w . 0.5 3 w . 10000000000/3 3 w . 1/2 3 w .
        \\: x ( any -- num ) v => 0 to s 0 5 for i => s 1 + to s end s ;
        \\nil x . 5 x . "a" x . [ ] x . [ 1 ] x . [ 1.5 ] x . [ 1 2.5 ] x . { 1 2 } x . 5 x . true x . 2.5 x . 1/2 x . :a x . 5 x .
        \\: e ( any any -- bool ) = ; 1 "a" e . 1 1 e . nil nil e . "a" "a" e . 1 1.0 e . 1.5 1.5 e .
        \\: b ( any -- any ) c => c @ 1 + c ! c @ ; 1 <box> b . 1.5 <box> b . 1/2 <box> b . 1 <box> b .
        \\: r 1 + ; : t ( any -- any ) r r ; 1 t . 1.5 t . : r 10 + ; 1 t . 1.5 t .
    );
}

test "tasks run compiled words, which stop and go on" {
    const w = ": w ( num num -- num ) z n => z to s 0 n for i => s i + 1000003 mod to s end s ; ";
    const t = ": t ( num num -- str ) z n => \"\" to s 0 n for i => i z + >str \"-abcdefghijkl\" concat to s end s ; ";
    try sameCompiled(w ++ t ++
        \\'( 1 3000000 w . ) spawn run-tasks
        \\'( 5 1000000 t . 5 10 w . ) spawn run-tasks
        \\[ ] <box> constant got
        \\: go ( num -- ) k => '( k 400000 w k 200000 t length + got @ swap add got ! ) spawn ;
        \\1 go 2 go 3 go 4 go run-tasks got @ length . got @ 0 '+ fold .
        \\: up ( num num -- num ) i n => i n < if i 1 + n up | i end ; '( 0 2000000 up . ) spawn run-tasks
        \\'( 200000 iota '(2 *) map '(3 mod 0 =) filter sum . ) spawn run-tasks
        \\: many ( num -- num ) n => n iota '(2 *) map '(3 mod 0 =) filter sum ; '( 3000000 many . ) spawn run-tasks
        \\: buf ( num -- num ) n => 8 buffer i64 to b 0 n for i => b i 8 mod i set! end b 3 get ; '( 1000000 buf . ) spawn run-tasks
        \\: add-up ( vec num -- num ) v n => 0 to s 0 n for i => v length s + to s end s ; '( [ 1 2 ] 500000 add-up . ) spawn run-tasks
        \\: q ( num num -- num ) d n => 0 to s 0 n for i => s i + to s end s 10 d / + ; '( 2 1000000 q . ) spawn run-tasks
    );
    // the others get their turn while it works, and a box is seen to change
    try expectOut("quick 0 slow ", w ++ "'( 1 30000000 w drop \"slow \" print ) spawn '( yield \"quick \" print 0 . ) spawn run-tasks");
    try expectOut("seen ", "0 <box> constant done : wait ( box -- ) b => while b @ 0 = ? end ; '( done wait \"seen \" print ) spawn '( 1 done ! ) spawn run-tasks");
    // an error after it had stopped ends the task as ever
    try expectTaskFailure(
        "task: divide by zero\n  in / \u{2190} q\n  stack: 499999500000\n",
        ": q ( num num -- num ) d n => 0 to s 0 n for i => s i + to s end s 10 d / + ; '( 0 1000000 q ) spawn run-tasks",
    );
}

test "a closed vocabulary takes no new word and changes none" {
    try expectErr(error.Failed, "in: m : a 1 ; close: m : a 2 ;");
    try expectErr(error.Failed, "in: m close: m : b 2 ;");
    try expectErr(error.Failed, "in: m close: m 5 constant k");
    try expectErr(error.Failed, "in: m close: m '( 1 ) \"w\" swap define");
    try expectErr(error.Failed, "close: user : b 2 ;");
    try expectErr(error.UnknownVocab, "close: nothing");
    // its words are used as before, and other vocabularies are not touched
    try expectOut("1 2 ", "in: m : a 1 ; close: m in: user : b 2 ; use: m a . b .");
    // the library is closed from the start
    try expectErr(error.Failed, "in: kernel : mine 1 ;");
    try expectErr(error.Failed, "use: math in: math : mine 1 ;");
    try expectOut("1 ", "in: kernel 1 .");
}

/// `words`, run by the interpreter and then translated to Zig, must print the same
fn sameInZig(words: []const u8, names: []const u8, use: []const u8) !void {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(testing.allocator);
    var zig: std.ArrayList(u8) = .empty;
    defer zig.deinit(testing.allocator);
    try plain.print(testing.allocator, "{s} {s}", .{ words, use });
    try zig.print(testing.allocator, "{s}", .{words});
    var it = std.mem.tokenizeScalar(u8, names, ' ');
    while (it.next()) |n| try zig.print(testing.allocator, " to-zig!: {s}", .{n});
    try zig.print(testing.allocator, " {s}", .{use});
    var texts: [2][]u8 = undefined;
    for (&texts, [_][]const u8{ plain.items, zig.items }) |*text, src| {
        var heap: root.Heap = .{};
        defer heap.deinit();
        var aw: Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var vm = try root.Vm.init(heap.allocator(), &aw.writer);
        vm.heap = &heap;
        vm.io = testing.io;
        try root.loadPrelude(&vm);
        try evalWhole(&vm, src);
        text.* = try testing.allocator.dupe(u8, aw.written());
    }
    defer for (texts) |t| testing.allocator.free(t);
    try testing.expectEqualStrings(texts[0], texts[1]);
}

test "words translated to Zig say what they said interpreted" {
    try sameInZig(
        \\: sq ( num -- num ) dup * ;
        \\: total ( num -- num ) n => 0 to s 0 n for i => s i sq + 7 mod to s end s ;
        \\: fib ( num -- num ) n => n 2 < if n | n 1- fib n 2 - fib + end ;
        \\: half ( f64 -- f64 ) 2.0 / ;
        \\: greet ( str -- str ) name => "hi " name concat upper ;
        \\: label ( num -- str ) v => v 50 < if "soft " | "loud " end v >str concat ;
        \\: price ( {str num} str -- num ) get 2 * ;
        \\: count-up ( num -- num ) n => { "x" 0 } to m 0 n for i => m "x" m "x" get 1+ assoc to m end m "x" get ;
    ,
        "total fib half greet label price count-up",
        \\100 total . 12 fib . 3.0 half . "you" greet . 20 label . 90 label . { "a" 3 } "a" price . 50 count-up .
    );
    try sameInZig(": sq ( num -- num ) dup * ;", "sq", "3037000499 sq .");
    // what the code cannot finish, the interpreter says
    try testing.expectError(error.OutOfRange, sameInZig(": sq ( num -- num ) dup * ;", "sq", "4000000000 sq ."));
    // a word written into the code and redefined: the code is out of date
    try sameInZig(": one ( num -- num ) 1 + ; : f ( num -- num ) one ;", "f", "1 f . : one ( num -- num ) 10 + ; 1 f .");
}

test "translated words use every kind of value and construct" {
    try sameInZig(
        \\struct P  x num  y num ;
        \\union S  circle num  square num  none ;
        \\: vecs ( num -- Vec ) n => [ ] to v 0 n for i => v i i * add to v end v '( 3 * ) map '( 2 mod 0 = ) filter ;
        \\: curried ( num -- Vec ) k => [ 1 2 3 ] '( k + ) map ;
        \\: called ( num -- num ) '( 1 + ) call ;
        \\: field ( num -- num ) n => #P{ n n 1 + } to p p .x p .y * ;
        \\: area ( S -- num ) match | :circle r ? r r * 3 * | :square ? dup * | _ drop 0 end ;
        \\: areas ( num -- num ) n => n S.circle area n S.square area + S.none area + ;
        \\: buffers ( num -- num ) n => n :i64 new-buffer to b 0 n for i => b i i i * set! end 0 to s 0 n for i => s b i get + to s end s ;
        \\: say ( num -- ) n => 0 n for i => i . end "done" print cr ;
        \\: boxed ( num -- num ) n => 0 <box> to b 0 n for i => b @ i + b ! end b @ ;
        \\: either ( num num -- num ) + ;
        \\: down ( num -- num ) n => n 0 = if 0 | n 1 - down 1 + end ;
        \\: across ( num num -- num ) n acc => n 0 = if acc | n 1 - acc 1 + across end ;
        \\: pos ( num -- str ) n => cond | n 0 < ? "neg" | _ "pos" end ;
    ,
        "vecs curried called field areas buffers say boxed either down across pos",
        \\10 vecs . 10 curried . 4 called . 6 field . 3 areas . 100 buffers . 3 say 100 boxed . 1.5 2 either . 1 2 either .
        \\20000 down . 1000000 0 across . -1 pos . 1 pos .
    );
    // an error stops the word where it happens, after what it did before
    try testing.expectError(error.DivideByZero, sameInZig(": f ( num -- num ) dup . 10 swap / ;", "f", "0 f ."));
}

test "a word translated in the background runs before and after" {
    try sameInZig(": f ( num -- num ) 1 + ;", "", "zig-later: f 1 f . zig-wait 1 f .");
}

test "to-zig: leaves a word the compiler does better with" {
    try sameInZig(": f ( num -- num ) n => n buffer u8 to b 0 n for i => b i 1 set! end b length ;", "", "to-zig: f 100 f .");
}

test "translated sequences, buffers, structs, fractions and tables" {
    try sameInZig(
        \\struct P  x num  y num ;
        \\: summed ( num -- num ) iota '( 2 * ) map '( 3 mod 0 = ) filter sum ;
        \\: floats ( -- num ) 10 iota '( 0.5 * ) map sum ;
        \\: folded ( num -- num ) iota 100 '( - ) fold ;
        \\: bytes ( num -- num ) n => n buffer i16 to b 0 n for i => b i i 3 * set! end b n 1 - get b length + ;
        \\: made ( num -- Buffer ) n => n buffer u8 to b b 0 7 set! b ;
        \\: parts ( num -- r128 ) n => 0/1 to a 1 n for i => a 1 i ratio + 2/3 * i - to a end a ;
        \\: add2 ( P -- num ) p => p .x p .y + ;
        \\: records ( num -- num ) n => 0 to a 0 n for i => a #P{ i 2 } add2 + to a end a ;
        \\: point ( num -- P ) n => #P{ x: n y: 1 } ;
        \\: table ( num -- num ) n => <map> to m 0 n for i => m i 10 mod m i 10 mod 0 at-or 1 + assoc to m end m 3 get m length + ;
        \\: shared ( num -- num ) n => <map> to m m 1 n assoc to m m to k m 1 99 assoc to m k 1 get m 1 get + ;
    ,
        "summed floats folded bytes made parts add2 records point table shared",
        \\100 summed . floats . 10 folded . 100 bytes . 3 made . 10 parts . 100 records . #P{ 1.5 4 } add2 . 5 point . 1000 table . 5 shared .
    );
    try testing.expectError(error.OutOfRange, sameInZig(": f ( num -- num ) n => n buffer u8 to b b 0 n set! b 0 get ;", "f", "255 f . 256 f ."));
}

test "a failure in a translated callee stops the word there" {
    const words =
        \\: down ( num -- num ) n => n 0 = if 10 0 / | n . n 1 - down 1 + end ;
        \\: loop ( num -- ) n => 0 n for i => i . i 2 = if 1 0 / . end end ;
        \\: ten ( num -- num ) 10 swap / ;
        \\: fused ( num -- num ) iota '( ten ) map sum ;
        \\: said ( num -- str ) n => n . "try (again) return error.Range" ;
    ;
    for ([_][]const u8{ "3 down .", "5 loop", "3 fused ." }) |use| {
        try testing.expectError(error.DivideByZero, sameInZig(words, "down loop ten fused said", use));
    }
    try sameInZig(words, "said", "1 said .");
}

test "a translated word is used in a thread, and keeps to its own machine code" {
    const words =
        \\struct P  x num  y num ;
        \\union S  circle num  none ;
        \\: k ( num -- num ) n => n to s s ;
        \\: sq ( num -- num ) dup * ;
        \\: area ( S -- num ) match | :circle r ? r sq | _ drop 0 end ;
        \\: f ( num -- num ) n => 0 to s 0 n for i => s i S.circle area + #P{ i 2 } .y + to s end s ;
        \\: deep ( num -- num ) n => n 0 = if 0 | n 1 - deep 1 + end ;
    ;
    try sameInZig(words, "k f area deep", "'( 2.5 k drop 10 f drop 5000 deep drop ) thread wait 2.5 k . 2.5 k . 10 f . 5000 deep .");
    // compiled before it was translated, and run with what the translation does not take
    try sameInZig(
        \\: f ( num -- num ) n => 0 to s n 3 * s + to s n 4 * s + to s n 5 * s + to s n 6 * s + to s s ;
        \\: g ( num -- num ) n => 0 to s n 3 * s + to s n 4 * s + to s n 5 * s + to s n 6 * s + to s n 7 * s + to s n 8 * s + to s s ;
        \\5 f .
    , "f", "5 f . 5 g . 0.5 f . 5 g .");
}

test "errors go through translated words as values" {
    try sameInZig(
        \\struct P  x i64 ;
        \\: made ( num -- P ) n => n 0 = if error.zero try end "a" "b" = if 1 . end #P{ n } ;
        \\: a ( num -- P ) made ;
        \\: said ( num -- str ) n => n 0 = if error.zero try end n '( >str ) call ;
        \\: b ( num -- str ) said ;
        \\: last ( str num -- str ) 0 = if drop "/tmp" end read-file try ;
        \\: only ( str -- str ) read-file try ;
        \\: written ( str -- num ) "x" swap write-file try 5 ;
        \\: maybe ( num -- any ) dup 0 = if drop error.zero end try 1 + ;
        \\: nothing ( num -- num ) dup 5 = if end ;
    , "a b last only written maybe nothing",
        \\3 a . 0 a . 3 b . 0 b . "/nonexistent/x" 1 last . "/nonexistent/x" only . "/nonexistent/x" written .
        \\5 maybe . 0 maybe . 3 nothing . 5 nothing .
    );
}

test "translated words answer as the interpreter does at the edges" {
    try sameInZig(
        \\: dropped ( -- num ) <map> to m m 1 2 assoc drop m length ;
        \\: both ( -- num ) <map> to m m 1 2 assoc length m length + ;
        \\: fused ( Vec bool -- num ) if drop 5 iota end '( 2 * ) map sum ;
        \\: none ( num bool -- num ) if drop 5 end iota '( 0.5 * ) map sum ;
        \\: inverted ( num num -- num ) gcd not ;
        \\: bits ( num num -- num ) n m => n m and n m or n not + + ;
        \\: loose ( any any -- any ) and ;
        \\: same ( num f64 -- bool ) = ;
        \\: under ( num f64 -- bool ) < ;
        \\: over? ( f64 num -- bool ) < ;
        \\: at ( {num num} num -- num ) get ;
    , "dropped both fused none inverted bits loose same under over? at",
        \\dropped . both . [ 1 2 ] true fused . [ 1 2 ] false fused . 0 false none . 0 true none .
        \\6 4 inverted . 6 3 bits . 6 3 loose . true false loose .
        \\9007199254740993 9007199254740992.0 same . 3 3.0 same . 9007199254740995 9007199254740996.0 under .
        \\3 3.5 under . 9007199254740996.0 9007199254740997 over? . 3.5 3 over? .
        \\{ 1 2 } 1 at . { 1 2.5 } 1 at . { "a" 1 1 3 } 1 at .
    );
    // what looks at the whole stack would find another stack
    try expectErr(error.Failed, ": d ( num -- num ) depth 1 = if 1 + end ; : f ( num num -- num ) + d ; to-zig!: f");
}

test "a translated word leaves its callers pure and compiled" {
    try sameInZig(": sq ( num -- num ) dup * ; pure", "sq", ": f ( num -- num ) sq 1 + ; pure 3 f .");
    // a word called by one already translated can be translated after it
    try sameInZig(": g ( num -- num ) 3 + ; : f ( num -- num ) g 2 * ;", "f g", "3 f . 3 g . : g ( num -- num ) 5 + ; 3 f .");
    // two builds of the same code at once
    try sameInZig("in: a : f ( num -- num ) 41 + ; in: b : f ( num -- num ) 41 + ; in: user", "", "zig-later: a/f zig-later: b/f zig-wait 1 a/f . 1 b/f .");
}

test "translated words run in tasks, which stop and go on" {
    try sameInZig(
        \\: w ( num num -- num ) z n => z to s 0 n for i => s i + 1000003 mod to s end s ;
        \\: t ( num num -- str ) z n => "" to s 0 n for i => i z + >str "-abcdefghijkl" concat to s end s ;
        \\: m ( num -- num ) n => <map> to m 0 n for i => m i 100 mod i assoc to m end 0 to a 0 100 for i => a m i get + to a end a ;
        \\: b ( <num> num -- ) c n => 0 n for i => c @ i + 1000003 mod c ! end ;
        \\: y ( num -- ) n => 0 n for i => n . yield end ;
        \\: z ( num num -- ) n d => 0 n for i => d . d sleep end ;
        \\: up ( num num -- num ) i n => i n < if i 1 + n up | i end ;
        \\: q ( num -- num ) n => n iota '(3 *) map '(2 mod 0 =) filter sum ;
        \\: h ( num -- str ) n => "" to s 0 n for i => [ i 1 ] >str to s end s ;
        \\: g ( num -- num ) k => 0 to a 0 k for i => a 3000 h length + to a end a ;
        \\0 <box> constant sum
        \\: go ( num -- ) k => '( k 60000 w k 20000 t length + k 1000 * m + sum @ + sum ! ) spawn ;
    , "w t m b y z up q g",
        \\1 40 for i => i go end run-tasks sum @ .
        \\'( sum 3000000 b sum @ . ) spawn run-tasks
        \\'( 2 y ) spawn '( 3 y ) spawn run-tasks '( 3 20 z ) spawn '( 2 50 z ) spawn run-tasks
        \\'( 0 9000000 up . ) spawn '( 5 . ) spawn run-tasks
        \\'( 100 q . 9000000 q . 20 g . ) spawn run-tasks 5 1000 w .
    );
    // the others get their turn while it works
    const long = ": w ( num num -- num ) z n => z to s 0 n for i => s i + 1000003 mod to s end s ; to-zig!: w ";
    try expectFileOut("0 1 2 slow ", long ++ "'( 1 100000000 w drop \"slow \" print ) spawn '( 0 3 for i => i . yield end ) spawn run-tasks");
    // and an error ends the task it is in
    try expectFileOut("9 ", ": q ( num num -- num ) d n => 0 to s 0 n for i => s i + to s end s 10 d / + ; to-zig!: q '( 3 3000000 q drop 9 . ) spawn run-tasks");
}

/// Run `src` with busy words looked for and without: the same is printed, and `names` have
/// come to run as Zig.
fn sameAuto(src: []const u8, names: []const u8) !void {
    return sameAutoFrom(true, src, names);
}
/// The same for words with maps, which as machine code are too quick to be found busy: they
/// are interpreted until then.
fn sameAutoMaps(src: []const u8, names: []const u8) !void {
    return sameAutoFrom(false, src, names);
}
fn sameAutoFrom(native: bool, src: []const u8, names: []const u8) !void {
    var texts: [2][]u8 = undefined;
    for (&texts, [_][]const u8{ "false auto-zig ", "true auto-zig " }, 0..) |*text, first, n| {
        var heap: root.Heap = .{};
        defer heap.deinit();
        var aw: Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var vm = try root.Vm.init(heap.allocator(), &aw.writer);
        vm.heap = &heap;
        vm.native = native;
        vm.io = testing.io;
        try root.loadPrelude(&vm);
        try evalWhole(&vm, first);
        try evalWhole(&vm, src);
        text.* = try testing.allocator.dupe(u8, aw.written());
        if (n == 0) continue;
        aw.clearRetainingCapacity();
        try evalWhole(&vm, "zig-wait zig-words");
        var it = std.mem.tokenizeScalar(u8, names, ' ');
        while (it.next()) |name| {
            var had = std.mem.tokenizeAny(u8, aw.written(), " \n");
            while (had.next()) |x| {
                if (std.mem.eql(u8, x, name)) break;
            } else {
                std.debug.print("{s} is not among: {s}\n", .{ name, aw.written() });
                return error.TestUnexpectedResult;
            }
        }
    }
    defer for (texts) |t| testing.allocator.free(t);
    try testing.expectEqualStrings(texts[0], texts[1]);
}

test "auto-zig times a translation, and keeps what is faster" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    vm.native = false; // too quick to be found busy
    vm.io = testing.io;
    try root.loadPrelude(&vm);
    try evalWhole(&vm, "true auto-zig : count n => <map> to m 0 n for i => m i 100 mod i assoc to m end m 5 get ; " ++
        "0 40 for i => 20000 count drop end zig-wait");
    const count = vm.lookup("count").?;
    const trial = count.gear.?.trial.?;
    // it may have been judged already, where it was built before
    trial.* = .{};
    count.heat.open = true;
    // calls that end with an error, or that a task does not come to the end of, count for nothing
    try testing.expectError(error.DivideByZero, evalWhole(&vm, "0 9 for i => 5 0 / count drop end"));
    try testing.expectEqual([2]u32{ 0, 0 }, trial.calls);
    try evalWhole(&vm, "'( 0 99 for i => 20000 count drop end ) spawn '( 0 99 for i => 20000 count drop 1 sleep end ) spawn run-tasks");
    try testing.expect(trial.verdict == .zig and !count.heat.open);
    try testing.expect(trial.calls[0] >= 5 and trial.calls[1] >= 5);
    aw.clearRetainingCapacity();
    // found slower, it is not used, nor made again
    trial.verdict = .old;
    try evalWhole(&vm, "0 40 for i => 20000 count drop end zig-wait zig-words 20000 count .");
    try testing.expectEqualStrings("\n19905 ", aw.written());
    try testing.expect(count.gear.?.trial.? == trial);
}

test "to-zig: a word that calls one that calls itself and has no signature" {
    try sameInZig(
        \\: w n => n 1 < if "" | n 1 - w n >str concat end ;
        \\: r ( num -- str ) n => "" 0 n for i => drop 6 w end ;
    , "r", "3 r .");
}

test "auto-zig translates the words a program spends its time in" {
    // called by a loop outside any word, by a word, and by tasks
    const count = ": count ( num -- num ) n => <map> to m 0 n for i => m i 100 mod i assoc to m end m 5 get ; ";
    try sameAutoMaps(count ++ "0 40 for i => 20000 count drop end zig-wait 20000 count . 0 40 for i => 20000 count drop end 9000 count .", "count");
    try sameAutoMaps(count ++ ": rounds ( -- ) 0 200 for i => 5000 count i + >str drop end ; rounds rounds zig-wait rounds 5000 count .", "count");
    try sameAutoMaps(count ++ "'( 0 60 for i => 9000 count drop 3 sleep end 9000 count . ) spawn '( 0 40 for i => 3 sleep end 7 . ) spawn run-tasks", "count");
    // one task that never sleeps
    try sameAutoMaps(count ++ "'( 0 90 for i => 9000 count drop end 9000 count . ) spawn run-tasks", "count");
    // defined again, the new one runs, and is found again
    const again = "0 40 for i => 20000 count drop end zig-wait 20000 count . ";
    try sameAutoMaps(count ++ again ++ ": count ( num -- num ) n => <map> to m 0 n for i => m i 50 mod i assoc to m end m 6 get ; " ++ again, "count");
    // with no signature, what it is given says what it takes, and other kinds get their own
    try sameAutoMaps(": w x n => <map> to m 0 n for i => m i 50 mod x assoc to m end m 7 get x + ; " ++
        "'( 0 40 for i => 1 20000 w drop end zig-wait 0 40 for i => 1.5 20000 w drop end zig-wait 0 40 for i => 1/3 20000 w drop end zig-wait ) spawn run-tasks " ++
        "1 60 w . 1.5 60 w . 1/3 60 w . 2 60 w .", "w");
    try sameAutoMaps(": w m n => 0 to s 0 n for i => s m i 3 mod get + to s end s ; " ++
        "0 40 for i => { 0 5 1 6 2 7 } 90000 w drop end zig-wait { 0 5 1 6 2 7 } 100 w . { 0 0.5 1 6 2 7 } 100 w . { } 0 w .", "w");
    try sameAuto("struct Pt  x num y num ; : w p n => 0 to s 0 n for i => s p .x + p .y i * + 1000003 mod to s end s ; " ++
        "0 60 for i => #Pt{ 3 4 } 200000 w drop end zig-wait #Pt{ 3 4 } 100 w . 0 60 for i => #Pt{ 3 4 } 200000 w drop end #Pt{ 3 9 } 10 w .", "w");
    // calling itself: it says nowhere that it leaves numbers
    try sameAuto(": w n => n 2 < if n | n 1 - w n 2 - w + end ; 0 900 for i => 23 w drop end zig-wait 20 w . 2.5 w .", "");
    // given what its signature does not say
    try sameAuto(": w ( num num -- num ) x n => x to s 0 n for i => s 0.5 + 3 / to s end s ; 0 60 for i => 2.5 300000 w drop end zig-wait 2.5 90 w . 0 60 for i => 2.5 300000 w drop end 4 10 w .", "w");
    // and nothing is said of one that cannot be translated
    try sameAuto(": bad ( num -- any ) n => 0 to s 0 n for i => [ i 1 ] length s + to s depth drop end s ; 0 60 for i => 20000 bad drop end 9 bad .", "");
}

test "to-zig: builds nothing while a source is only read" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    vm.io = testing.io;
    try root.loadPrelude(&vm);
    vm.dry = true;
    try evalWhole(&vm, ": f ( num -- num ) 77 + ; to-zig!: f");
    try testing.expect(vm.lookup("f").?.gear == null);
    try testing.expectError(error.UnknownWord, evalWhole(&vm, "to-zig: nothing"));
}
test "vectors run as machine code, to the same results" {
    try sameCompiled(
        \\struct P x num y num ; union U a num b v Vec t str ;
        \\: squares ( num -- [num] ) n => [ ] to out 0 n for i => out i i * add to out end out ;
        \\: total ( [num] -- num ) v => 0 to s 0 v length for i => s v i get + to s end s ;
        \\0 squares . 1 squares . 100 squares total . 1100 squares dup length . total . [ 0.5 1.5 ] total . [ 1/2 1/3 ] total . [ 1 0.5 ] total . [ 2 1/2 ] total .
        \\: words ( num -- [str] ) n => [ ] to v 0 n for i => v i >str add to v end v ; 40 words . 40 words "39" has? . 40 words "x" has? .
        \\: ps ( num -- [P] ) n => [ ] to v 0 n for i => v #P{ i i 2 * } add to v end v ; 3 ps . : px ( [P] -- num ) v => 0 to s 0 v length for i => s v i get .y + to s end s ; 50 ps px .
        \\: up ( [P] -- [P] ) v => v to out 0 v length for i => v i get to p out i #P{ p .x 1 + p .y } assoc to out end out ; 40 ps to old old up px . old up first . old first .
        \\: ends ( [num] -- num ) v => v first v last - v tail first + v 2 skip length + ; 70 squares ends . 70 squares tail ends .
        \\: queue ( num -- num ) n => [ 1 2 3 4 5 ] to q 0 to t 0 n for i => q deq to x to q t x + to t q x 1 + 7 mod add to q end t ; 900 queue .
        \\: stack ( num -- num ) n => [ ] to s 0 to t 0 n for i => s i add i 1 + add to s s pop to x to s t x + to t end t s length + ; 900 stack .
        \\: shared ( num -- [num] [num] ) n => [ ] to a 0 n for i => a i add to a end a to b a 0 99 assoc to a b 7 add to b a b ; 5 shared . . 40 shared . .
        \\: joined ( num -- [num] ) n => [ n 1 ] [ 2 n ] concat ; 5 joined . 5 joined 5 joined = . 5 joined 6 joined = .
        \\: twice ( [num] -- [num] ) '(2 *) map ; : big ( num -- [num] ) iota '(3 >) filter twice ; 9 big . 100 big length . 100 big total . 2 big .
        \\: later ( num -- num ) n => n iota '(1 +) map to v  v length v 3 get + ; 9 later .
        \\: list ( num -- U ) n => [ n n ] U.v ; : len ( U -- num ) match | :v v ? v length | :a x ? x | :t s ? s length | :b ? 0 end ; 4 list len . 5 U.a len . [ "a" 1 ] U.v len . 4 list .
        \\: mixed ( num -- Vec ) n => [ n "a" 0.5 ] ; 3 mixed . 3 mixed length .
        \\: rows ( num -- num ) n => 0 to t 0 n for i => [ [ i 1 ] [ 2 i ] ] to m t m 1 get 1 get + to t end t ; 50 rows .
        \\: none ( -- [str] ) [ ] ; none . none length . none "a" add .
        \\0 <box> constant r1 0 <box> constant r2 \ which task ends first is a matter of time
        \\'( 3000 squares total 900 stack + r1 ! ) spawn '( 900 queue 40 ps px + r2 ! ) spawn run-tasks r1 @ . r2 @ .
    );
    try expectErr(error.OutOfRange, ": f ( num -- num ) n => [ ] to v 0 n for i => v i add to v end v n get ; 20 f");
    try expectErr(error.OutOfRange, ": f ( num -- num ) n => [ ] to v 0 n for i => v i add to v end v 0 21 - get ; 20 f");
    try expectErr(error.OutOfRange, ": f ( [num] -- num ) v => 0 to s 0 99 for i => s v i get + to s end s ; [ 1 2 3 ] f");
    try expectErr(error.OutOfRange, ": f ( num -- [num] ) n => [ ] to v 0 n for i => v i add to v end v n 5 assoc ; 20 f");
    try expectErr(error.OutOfRange, ": f ( [num] -- [num] num ) v => 0 to s 0 9 for i => v pop to s to v end v s ; [ 1 2 3 ] f");
}

test "a word given a vector is compiled, whether it goes through it or keeps it" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    if (@import("builtin").cpu.arch != .x86_64 or @import("builtin").os.tag != .linux) return;
    vm.native_small = true;
    try evalWhole(&vm,
        \\struct Pt x num y num ;
        \\: total ( [num] -- num ) v => 0 to s 0 v length for i => s v i get + to s end s ;
        \\: more ( [num] -- [num] ) v => v 1 add ;
        \\: points ( num -- [Pt] ) n => [ ] to v 0 n for i => v #Pt{ i 1 } add to v end v ;
        \\: names ( num -- [str] ) n => [ ] to v 0 n for i => v "a" add to v end v ;
        \\[ 1 2 ] total . [ 1 2 ] more . 2 points length . 3 names .
    );
    for ([_][]const u8{ "total", "more", "points", "names" }) |name| {
        const w = vm.lookup(name).?;
        try testing.expect(w.jit == .units and w.jit.units.nmade == 1);
    }
    try testing.expectEqualStrings("3 [1 2 1] 2 [\"a\" \"a\" \"a\"] ", aw.written());
}

test "what is only on the stack is kept by the collector" {
    try expectOut("[7 8] ab ",
        \\: work ( num -- [num] str ) n => [ n n 1 + ] "a" "b" concat 0 200 for i => 2000 iota '(1 +) map drop end gc ;
        \\7 work swap . .
    );
}

test "tasks share one stack, and each finds there what it left" {
    try expectOut("[1 2] 6000 ",
        \\0 <box> constant c
        \\: one ( num -- ) [ 1 ] yield swap yield add length yield c @ + c ! ;
        \\1 to a [ a 2 ] 0 30 for i => 0 100 for j => '(j one) spawn end run-tasks end . c @ .
    );
    // what waits is set aside: together they have more than the stack has room for
    try expectOut("3 40000 ",
        \\0 <box> constant c
        \\3 0 20 for i => '(0 2000 for j => 1 end yield 0 1999 for j => + end c @ + c !) spawn end run-tasks . c @ .
    );
    // with collections between, also of what a waiting task has
    try expectOut("5 5 5 ",
        \\'([ 1 ] [ 2 3 4 5 ] yield concat length .) spawn '([ 1 ] yield [ 2 3 4 5 ] concat length .) spawn
        \\'([ 1 ] yield 0 100 for i => 2000 iota '(1 +) map drop end gc yield [ 2 3 4 5 ] concat length .) spawn run-tasks
    );
    // one that fails leaves nothing behind for the others or the caller
    try expectTaskFailure("1 task: stack underflow\n9 ", "9 '(1 yield .) spawn '(5 6 yield drop drop drop) spawn run-tasks .");
    // the caller's part counts: there is one stack
    try expectErr(error.StackOverflow, "0 16360 for _ => 1 end [ " ++ "1 " ** 30 ++ "]");
    try expectTaskFailure("task: stack overflow\n7 ", "0 16360 for _ => 7 end '([ " ++ "1 " ** 30 ++ "]) spawn run-tasks .");
}

test "quotations put into a chain's loop give the same results and errors" {
    try sameCompiled(
        \\: sq ( num -- num ) dup * ; : neg ( num -- num ) 0 swap - ;
        \\: a ( num -- num ) iota '(0.5 *) map '(dup *) map sum ; 100 a . 0 a .
        \\: b ( num -- num ) n => n iota '(sq 1 +) map '(2 mod 0 =) filter '(neg) map 0 '+ fold ; 50 b .
        \\: c ( num num -- num ) n k => n iota '(k * k +) map sum ; 10 3 c .
        \\: d ( num -- [num] ) iota '(dup over swap drop +) map ; 6 d .
        \\: e ( num -- num ) iota '(3 < not) filter 1 '(swap 1000003 mod swap over * 1000003 mod swap drop) fold ; 8 e .
        \\: f ( num -- num ) iota 0.0 '(swap drop 2 /) fold ; 9 f .
        \\: g ( num -- [num] ) iota '(1 2 ratio +) map ; 4 g .
        \\: h ( num -- [bool] ) iota '(dup 2 = swap 4 < and) map ; 6 h .
        \\: j ( num -- num ) n => 0 to t 0 n for i => t 10 iota '(1 +) map sum + to t end t ; 100 j .
    );
    try expectErr(error.DivideByZero, ": f ( num -- num ) iota '(10 swap /) map sum ; 5 f");
    try expectErr(error.OutOfRange, ": f ( num -- num ) iota '(9000000000000000000 +) map '(9000000000000000000 +) map sum ; 5 f");
}

test "get, set, append, rem, index and their kin" {
    const out = try output(
        \\[ 10 20 30 ] 0 get . [ 10 20 30 ] -1 get .
        \\[ 10 20 30 ] 99 2 set . [ 10 20 30 ] 99 -1 set .
        \\{ :a 1 } 2 :a set :a get .
        \\[ 1 2 ] 3 append . [ 10 20 30 ] 0 rem . [ 10 20 30 ] -1 rem .
        \\{ :a 1 } :a rem len . #{ 5 6 } 5 rem 5 has? .
        \\[ 10 20 ] 20 index . [ 10 20 ] 7 index . { :a 1 :b 2 } 2 index . "abc" "c" index .
        \\#u8[ 7 8 ] -1 get . #u8[ 7 8 ] 8 index . 2 buffer u8 5 -1 set 1 get .
        \\[ 1 2 ] peek . [ 1 2 ] first . [ 1 2 ] last . [ 1 2 ] pop . .
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("10 30 [10 20 99] [10 20 99] 2 [1 2 3] [20 30] [10 20] 0 false 1 nil :b 2 8 1 5 2 1 2 2 [1] ", out);
}

test "the short words are typed, and a hot loop may count from the end" {
    const out = try output(
        \\: bump ( [num] -- [num] )  v => v  v 0 get 1 +  0 set ;
        \\: trim-ends ( [num] -- [num] )  0 rem -1 rem ;
        \\[ 1 2 3 ] bump . [ 1 2 3 4 ] trim-ends .
        \\struct P x num ; : move ( P -- P )  p => p  p :x get 1 +  :x set ;  #P{ 1 } move .x .
        \\: ends ( num -- num )  n => [ 1 2 3 ] to v 0 to a n 0 > if 0 n for i => a v -1 get + to a end end a ;
        \\100000 ends . 100000 ends .
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("[2 2 3] [2 3] 2 300000 300000 ", out);
}

test "push and enq name add for stacks and queues" {
    try expectOut("3 2 ", "[ 1 2 ] 3 push pop . peek .");
    try expectOut("1 [2 3] ", "[ 1 2 ] 3 enq deq . .");
}

test "Stack and Queue are other names for Vec" {
    try expectOut("true true ", "[ 1 ] is Stack . [ 1 ] is Queue .");
    try expectOut("[1 2] ", ": f ( Stack num -- Stack ) push ; [ 1 ] 2 f .");
    try expectOut("2 ", "struct Job  waiting Queue ; #Job{ [ 1 2 ] } .waiting len .");
    try expectErr(error.TypeMismatch, "struct Job  waiting Queue ; #Job{ 1 }");
    try expectErr(error.Syntax, "struct Stack  a num ;");
}

test "loop steps its names until the test fails" {
    try expectOut("6 12 ", "loop i 6 | i 20 < ? | i 2 * | i . end");
    try expectOut("6 9 7 8 ", "loop i 6 j 9 | i j < ? | i 1 + j 1 - | i . j . end");
    // a step that carries from one name into another walks a matrix
    try expectOut("0 0 0 1 0 2 1 0 1 1 1 2 ",
        \\: walk ( -- ) loop i 0 j 0 | i 2 < ? | j 1 + 3 < if i j 1 + | i 1 + 0 end | i . j . end ;
        \\walk
    );
    // long enough to be compiled
    try expectOut("4999950000 ", ": total ( num -- num ) n => 0 to t loop i 0 | i n < ? | i 1 + | t i + to t end t ; 100000 total .");
    try expectOut("", "loop i 5 | i 0 < ? | i | i . end");
    try expectErr(error.Syntax, ": f loop | true ? | end ;");
    try expectErr(error.Syntax, ": f loop i 0 | i 3 < ? | i . end ;");
    try expectErr(error.Syntax, ": f loop i | true ? | 1 | end ;");
}

test "what set and assoc put in a collection is checked" {
    const bad = error.TypeMismatch;
    for ([_][]const u8{
        ": f ( [num] -- [num] ) \"a\" 0 set ;",
        ": f ( [num] -- [num] ) 0 \"a\" assoc ;",
        ": f ( {str num} -- {str num} ) \"x\" \"k\" set ;",
        ": f ( {str num} -- {str num} ) 1 2 assoc ;",
        ": f ( -- num ) [ 1 2 ] 5 0 set 0 get \"x\" concat ;",
        ": f ( -- [num] ) [ \"a\" ] \"b\" 0 set ;",
        ": f ( Buffer -- Buffer ) \"a\" 0 set ;",
        ": f ( Array -- Array ) 0 \"a\" assoc ;",
        ": f ( [a] -- [a] ) 1 0 set ;",
        ": f ( [a] -- [a] ) 1 add ;",
    }) |src| try expectErr(bad, src);
    try expectOut("[5] [6] ", ": f ( [num] -- [num] ) 5 0 set ; : g ( [num] -- [num] ) 0 6 assoc ; [ 1 ] f . [ 1 ] g .");
    try expectOut("2 3 ", ": f ( {str num} -- {str num} ) \"k\" 2 assoc 3 \"j\" set ; <map> f dup \"k\" get . \"j\" get .");
    try expectOut("[7 7] ", ": f ( [a] a -- [a] ) v x => v x 0 set ; [ 1 7 ] 7 f .");
    // mixed items, `Vec` and `any` are left alone
    try expectOut("a! ", ": f ( -- str ) [ 1 2 ] \"a\" 0 set 0 get \"! \" concat ; f print");
    try expectOut("[\"a\"] [\"a\"] ", ": f ( Vec -- Vec ) \"a\" 0 set ; : g ( [any] -- [any] ) \"a\" 0 set ; [ 1 ] f . [ 1 ] g .");
}

test "if', when' and while' take the quotations after them" {
    try expectOut("yes no ", "5 0 > if' '(\"yes \") '(\"no \") print -5 0 > if' '(\"yes \") '(\"no \") print");
    try expectOut("1 ", "true when' '(1 .) false when' '(2 .)");
    try expectOut("128 ", "1 while' '(100 <) '(2 *) .");
    // any number of values, and the locals around it, which it can read
    try expectOut("2 1 7 ", ": f ( num bool -- num num ) n b => b if' '(1 2) '(n dup) ; 0 true f . . 7 false f . drop");
    // a quotation may be a name
    try expectOut("6 -5 ", ": f ( num '(num -- num) '(num -- num) -- num ) x p q => x x 0 > if' p q ; 5 '(1+) 'negate f . 0 5 - '(1+) '(0 +) f .");
    try expectOut("4 ", "3 true if' '1+ '1- .");
    // inside one another, in brackets, over several lines and with comments
    try expectOut("[:b 1] ", "[ false if' '(:a) '(true if' '(:b) '(:c)) 1 ] .");
    try expectOut("middle ",
        \\: f ( num -- )
        \\    dup 10 < if'
        \\        '(drop "low " print)       \ the first
        \\        ( the rest -- )
        \\        '(15 = if' '("middle " print) '("near " print)) ;
        \\15 f
    );
    try expectOut("done", ": f ( num -- ) dup 0 = if' '(drop \"done\" print) '(1- f) ; 1000 f");
    // long enough to be compiled
    try expectOut("250000 333 ", ": f ( num -- num ) n => 0 to t 0 n for i => i 2 mod 0 = if' '(1) '(4) t + to t end t ; 100000 f . " ++
        ": g ( num -- num ) while' '(3 >) '(3 -) ; 0 to c 0 333 for i => 1000 g drop c 1+ to c end c .");
    // the types of both sides are held to each other
    try expectErr(error.TypeMismatch, ": f ( bool -- num ) if' '(1) '(\"a\") ;");
    try expectErr(error.TypeMismatch, ": f ( bool -- num ) if' '(1) '(1 2) ;");
    try expectErr(error.TypeMismatch, ": f ( num -- num ) while' '(3 <) '(\"a\" concat) ;");
    for ([_][]const u8{
        ": f true if' '(1) ;",
        ": f true if' '(1) end ;",
        ": f true if' | ;",
        "'(true if' '(1))",
    }) |src| try expectErr(error.Syntax, src);
}

test "what concat and merge join is checked" {
    for ([_][]const u8{
        ": f ( [num] [str] -- [num] ) concat ;",
        ": f ( [num] -- [num] ) [ \"a\" ] concat ;",
        ": f ( -- [num] ) [ ] [ \"a\" ] concat ;",
        ": f ( [a] -- [a] ) [ 1 ] concat ;",
        ": f ( #{num} #{str} -- #{num} ) concat ;",
        ": f ( #{num} -- #{num} ) #{ \"a\" } concat ;",
        ": f ( {str num} {num str} -- {str num} ) concat ;",
        ": f ( {str num} -- {str num} ) { 1 \"a\" } concat ;",
        ": f ( {str num} {num str} -- {str num} ) merge ;",
        ": f ( {str num} -- {str num} ) { 1 \"a\" } merge ;",
        ": f ( {str num} -- {str num} ) { \"a\" \"b\" } merge ;",
        ": f ( -- {str num} ) { 1 2 } ;",
    }) |src| try expectErr(error.TypeMismatch, src);
    try expectOut("[1 2] [1] [2] ", ": f ( [num] [num] -- [num] ) concat ; [ 1 ] [ 2 ] f . [ 1 ] [ ] f . [ ] [ 2 ] f .");
    try expectOut("[1 2] [2 1] ", ": f ( [num] -- [num] ) [ ] concat [ 2 ] concat ; : g ( [num] -- [num] ) [ 2 ] swap concat ; [ 1 ] f . [ 1 ] g .");
    try expectOut("[1 2] ", ": f ( [a] [a] -- [a] ) concat ; [ 1 ] [ 2 ] f .");
    try expectOut("2 2 ", ": f ( {str num} -- {str num} ) { \"b\" 2 } merge ; : g ( {str num} -- {str num} ) { \"b\" 2 } concat ; { \"a\" 1 } f len . { \"a\" 1 } g len .");
    // maps and vectors that hold different things are left alone
    try expectOut("2 x ", ": f ( -- Map ) { :a 1 } { :b \"x \" } merge ; f len . f :b get print");
    try expectOut("[1 \"a\"] [1 \"a\"] ", ": f ( -- Vec ) [ 1 ] [ \"a\" ] concat ; : g ( Vec -- Vec ) [ \"a\" ] concat ; f . [ 1 ] g .");
    try expectOut("[0 0 1 1] ", ": f ( num -- [num] ) n => [ ] to v 0 n for i => v [ i i ] concat to v end v ; 2 f .");
    // one that was empty before a loop or a branch need not be so after it
    try expectOut("[0 1 9] ", ": f ( num -- [num] ) n => [ ] to v 0 n for i => v i add to v end v [ 9 ] concat ; 2 f .");
    try expectOut("[0 \"a\"] ", ": f ( num -- [num] ) n => [ ] to v 0 n for i => v i add to v end v [ \"a\" ] concat ; 1 f .");
    try expectOut("[1 \"a\"] ", ": f ( bool -- [num] ) [ ] to v if v 1 add to v end v [ \"a\" ] concat ; true f .");
}

test "a list is added to at the front, and never changes" {
    try expectOut("(1 2 3) (0 1 2 3) (1 2 3) ", "( 1 2 3 ) dup 0 add swap dup . swap . .");
    try expectOut("3 1 3 2 3 ", "( 1 2 3 ) to l l len . l first . l last . l 1 get . l -1 get .");
    try expectOut("(2 3) () 1 (2 3) 1 ", "( 1 2 3 ) to l l tail . l 5 skip . l pop . . l peek .");
    try expectOut("(1 9 3) (1 9 3) (1 3) (1 3) ", "( 1 2 3 ) to l l 9 1 set . l 1 9 assoc . l 1 rem . l 2 remove .");
    try expectOut("1 nil true false ", "( 1 2 3 ) to l l 2 index . l 7 index . l 3 has? . l 4 has? .");
    try expectOut("(1 2 3 4) (1 2 3 4) [3 4 1 2] ", "( 1 2 ) ( 3 4 ) concat . ( 1 2 ) [ 3 4 ] concat . [ 3 4 ] ( 1 2 ) concat .");
    // the words for vectors read one, and make vectors
    try expectOut("[2 4 6] 6 [3 2 1] [1 2 3] #u8[1 2] ", "( 1 2 3 ) to l l '(2 *) map . l sum . l reverse . ( 3 1 2 ) sort . ( 1 2 ) >array u8 .");
    try expectOut("(1 2) [1 2] :List true false ", "[ 1 2 ] >list dup . dup >vec . dup type-of . dup is List . is Vec .");
    // equal to a vector of the same items
    try expectOut("true true false false ", "( 1 2 ) [ 1 2 ] = . [ 1 2 ] ( 1 2 ) = . ( 1 2 ) ( 2 1 ) = . ( ) ( 1 ) = .");
    try expectErr(error.OutOfRange, "( ) pop");
    try expectErr(error.OutOfRange, "( 1 ) 1 get");
    try expectErr(error.Syntax, "( 1 }");
    try expectOut("200000 199999 0 100000 ", "( ) to l 0 200000 for i => l i add to l end l len . l first . l last . l 99999 get .");
}

test "a sorted map keeps its keys in order" {
    const m = "#sorted-map{ 4 :d 1 :a 3 :c 2 :b } to m ";
    try expectOut("#sorted-map{1 :a 2 :b 3 :c 4 :d} [1 2 3 4] [:a :b :c :d] 4 ", m ++ "m . m keys . m values . m len .");
    try expectOut(":c true false nil 9 3 ", m ++ "m 3 get . m 1 has? . m 9 has? . m 9 nil at-or . m \"x\" 9 at-or . m :c index .");
    try expectOut("#sorted-map{1 :a 2 :z 3 :c 4 :d} #sorted-map{0 :o 1 :a 2 :b 3 :c 4 :d} #sorted-map{1 :a 3 :c 4 :d} ", m ++ "m :z 2 set . m 0 :o assoc . m 2 rem .");
    // the part between two keys, and the next one
    try expectOut("#sorted-map{2 :b 3 :c} #sorted-map{3 :c 4 :d} 3 1 4 3 ", m ++ "m 2 from 4 until . m 2 after . m 2 after lowest . m lowest . m highest . m 2.5 from lowest .");
    try expectOut("#sorted-map{} #sorted-map{} ", m ++ "m 9 from . m 0 until .");
    try expectOut("#sorted-map{1 2 3 4} {3 4} #sorted-map{1 :x 5 6} ", "#sorted-map{ 3 4 } { 1 2 } concat . { } #sorted-map{ 3 4 } concat . #sorted-map{ 1 2 } #sorted-map{ 5 6 1 :x } merge .");
    try expectOut("#sorted-map{\"a\" 1 \"b\" 2} #sorted-map{[1 2] 0 [1 3] 0 [2] 0} ", "{ \"b\" 2 \"a\" 1 } >sorted-map . #sorted-map{ [ 2 ] 0 [ 1 3 ] 0 [ 1 2 ] 0 } .");
    try expectOut("1 10 2 20 ", "#sorted-map{ 2 20 1 10 } '(k v => k . v .) each-pair");
    try expectOut("true true :SortedMap true false ", m ++ "m { 1 :a 2 :b 3 :c 4 :d } = . { 1 :a 2 :b 3 :c 4 :d } m = . m type-of . m is SortedMap . m is Map .");
    // keys that are in no order with one another
    try expectErr(error.TypeMismatch, "#sorted-map{ 1 2 \"a\" 3 }");
    try expectErr(error.TypeMismatch, "#sorted-map{ true 1 }");
    try expectErr(error.OutOfRange, m ++ "m 9 get");
    try expectErr(error.OutOfRange, "#sorted-map{ } lowest");
    try expectErr(error.TypeMismatch, "{ 1 2 } 1 from");
}

test "a sorted set keeps its members in order" {
    const s = "#sorted-set{ 5 1 3 1 } to s ";
    try expectOut("#sorted-set{1 3 5} 3 [1 3 5] true false ", s ++ "s . s len . s members . s 3 has? . s 4 has? .");
    try expectOut("#sorted-set{1 2 3 5} #sorted-set{1 5} #sorted-set{1 3} 1 5 ", s ++ "s 2 add . s 3 rem . s 5 remove . s lowest . s highest .");
    try expectOut("#sorted-set{3 5} #sorted-set{5} #sorted-set{1} ", s ++ "s 3 from . s 3 after . s 3 until .");
    try expectOut("#sorted-set{1 3} #sorted-set{5} #sorted-set{1 3 5 7} true true ", s ++ "s #{ 1 3 9 } intersect . s #sorted-set{ 1 3 } difference . s #{ 7 } concat . #{ 1 5 } s subset? . s #{ 5 3 1 } = .");
    try expectOut("#sorted-set{\"a\" \"b\"} #sorted-set{1 2} ", "[ \"b\" \"a\" \"b\" ] >sorted-set . #{ 2 1 } >sorted-set .");
    // each time the lowest, as from a queue in which some go first
    try expectOut("[1 1] [1 2] [2 0] ", "#sorted-set{ [ 2 0 ] [ 1 2 ] [ 1 1 ] } to q while q len 0 > ? q lowest dup . q swap rem to q end");
}

test "lists and sorted collections in definitions, structs, tasks and threads" {
    try expectOut("#sorted-map{4 :b} 8 ", ": next ( {num kw} num -- num ) after lowest ; : part ( {num kw} num -- {num kw} ) from ; #sorted-map{ 4 :b 0 :a } 2 part . #sorted-map{ 8 :b 0 :a } 2 next .");
    try expectOut("6 (0 1 2 3) ", ": f ( [num] -- num ) sum ; : g ( [num] -- [num] ) 0 add ; ( 1 2 3 ) f . ( 1 2 3 ) g .");
    for ([_][]const u8{
        ": f ( {num kw} -- {num kw} ) \"a\" from ;",
        ": f ( {num kw} -- str ) lowest ;",
        ": f ( #{num} -- str ) highest ;",
        ": f ( -- [num] ) ( \"a\" ) ;",
        ": f ( -- {num num} ) #sorted-map{ \"a\" 1 } ;",
        ": f ( [num] -- [num] ) 1 from ;",
    }) |src| try expectErr(error.TypeMismatch, src);
    try expectOut("#Song{#sorted-map{0 60} (1)} ", "struct Song  notes SortedMap  tags List ; #Song{ #sorted-map{ 0 60 } ( 1 ) } .");
    try expectErr(error.TypeMismatch, "struct Song  notes SortedMap ; #Song{ { 0 60 } }");
    try expectErr(error.Syntax, "struct List  a num ;");
    try expectOut("(1 [2]) #sorted-map{1 \"a\"} #sorted-set{1 2} ", "self to me '( parent ( 1 [ 2 ] ) send parent #sorted-map{ 1 \"a\" } send parent #sorted-set{ 2 1 } send ) thread to t receive . receive . receive . t wait");
    try expectOut("4950 ", "'( ( ) to l 0 100 for i => l i add to l end l sum . ) spawn run-tasks");
}

test "lists and sorted collections give compiled words the same results" {
    try sameCompiled(
        \\: total ( [num] -- num ) v => 0 to s 0 v length for i => s v i get + to s end s ;
        \\: ends ( [num] -- num ) v => v first v last + ;
        \\: grow ( [num] num -- [num] ) v n => 0 n for i => v i add to v end v ;
        \\: take-all ( [num] -- num ) v => 0 to s while v length 0 > ? v pop s + to s to v end s ;
        \\: count ( {num num} num -- {num num} ) m n => 0 n for i => m i 7 mod m i 7 mod 0 at-or 1 + assoc to m end m ;
        \\: seen ( #{num} num -- num ) s n => 0 to c 0 n for i => s i has? if c 1 + to c end end c ;
        \\[ 1 2 3 ] total . ( 1 2 3 ) total . [ 4 5 ] ends . ( 4 5 ) ends . [ 4 5 ] total .
        \\[ 1 ] 3 grow . ( 1 ) 3 grow . [ 1 2 ] take-all . ( 1 2 ) take-all .
        \\{ } 50 count len . #sorted-map{ } 50 count . { } 50 count len .
        \\#{ 1 3 } 9 seen . #sorted-set{ 1 3 } 9 seen .
        \\: mine ( num -- [num] ) n => ( ) to v 0 n for i => v i add to v end v ; 5 mine . 5 mine first .
        \\: sorted ( num -- {num num} ) n => #sorted-map{ } to m 0 n for i => m n i - i assoc to m end m ; 5 sorted . 5 sorted lowest .
        \\: tops ( [num] num -- num ) v n => 0 to s 0 n for i => s v i add peek + to s end s ;
        \\[ 1 2 ] 9 tops . ( 1 2 ) 9 tops . [ 1 2 ] peek . ( 1 2 ) peek .
        \\( 1 2 3 4 ) '(2 *) map '(4 >) filter . ( 1 2 3 ) 0 '+ fold .
    );
}

test "parentheses are a list, or a comment if there is a -- in them" {
    try expectOut("(1 2 3) () (1 2 3) ", "( 1 2 3 ) . ( ) . (1 2 3) .");
    // what is in one is run, as in the other brackets
    try expectOut("(3 (4 [5]) {:a (6)}) ", "( 1 2 + ( 4 [ 5 ] ) { :a ( 6 ) } ) .");
    try expectOut("5 (1 2) ", "( a b -- c ) 5 . (a -- b) ( 1 ( x -- y ) 2 ) .");
    // a -- that is not its own makes no comment of it
    try expectOut("(\"a -- b\" 1) (1 2) ", "( \"a -- b\" 1 ) . ( 1 \\ one -- two )\n 2 ) .");
    try expectOut("(\"--\") (3 -1) 1 ", "( \"--\" ) . ( 3 -1 ) . ( 1 '((num -- num) dup) drop ) len .");
    // in quotations and definitions, with and without a signature
    try expectOut("(1 2) [(1) (2)] ", "'( ( 1 2 ) ) call . [ 1 2 ] '( x => ( x ) ) map .");
    try expectOut("(1 2) (7 8) 3 ", ": a ( 1 2 ) ; : b ( num -- [num] ) x => ( x x 1 + ) ; : c ( num num -- num ) ( 1 2 3 ) len nip nip ; a . 7 b . 1 2 c .");
    try expectOut("(1 9) ", "true if ( 1 9 ) | ( ) end .");
    try expectOut("#Song{(1 2)} ", "struct Song  tags List = ( 1 2 ) ; #Song{ } .");
    for ([_][]const u8{ "( 1 ]", "[ 1 )", "( 1 }", "( '( 1 ] )", ": f ( 1 2 ;" }) |src| try expectErr(error.Syntax, src);
    try expectErr(error.UnknownWord, "( the rest )");
}

test "a lazy sequence is worked out as far as it is asked for, and once" {
    try expectOut("(0 1 2 3 4) ", "0 '1+ iterate 5 take .");
    try expectOut("(0 4 16) ", "0 '1+ iterate '(dup *) map '(2 mod 0=) filter 3 take .");
    try expectOut("(0 1 1 2 3 5 8 13) ", ": fibs ( num num -- [num] ) a b => '(b a b + fibs) lazy-seq a add ; 0 1 fibs 8 take .");
    try expectOut("none 1 10 10 2 3 3 (10 20 30) ", "[ 1 2 3 ] lazy-seq '(dup . 10 *) map to s \"none \" print s first . s first . s len . s .");
    // what comes after the last one taken is not asked for
    try expectOut("1 2 (1 2) ", "1 '1+ iterate '(dup .) map 2 take to s s len drop s .");
    try expectOut("(1 2 3 1 2) (7 7) [] ", "[ 1 2 3 ] cycle 5 take . 7 repeat 2 take . [ ] cycle .");
    try expectOut("([:a 0] [:b 1]) (3 4) (1 2 0 1) (0 1 9) ", "[ :a :b ] 0 '1+ iterate zip . 0 '1+ iterate 3 skip 2 take . [ 1 2 ] 0 '1+ iterate concat 4 take . 0 '1+ iterate 2 take [ 9 ] concat .");
    try expectOut("51 true false 7 nil true 100000 ", "0 '1+ iterate to n n '(50 >) find . n '(50 >) any? . n '(50 <) all? . n 7 index . n 3 take 7 index . n 7 has? . n 100000 get .");
    try expectOut("(0 1 2) 5 [1 2] [3 1] [1 2] ", "0 '1+ iterate '(3 <) take-while . 0 '1+ iterate '(5 <) skip-while first . [ 1 2 3 1 ] '(3 <) take-while . [ 1 2 3 1 ] '(3 <) skip-while . [ 1 2 ] '(3 <) take-while .");
    try expectOut("0 1 2 6 [2 1 0] [0 1 2] 2 1 [0 1 2] (0 1 2) 0 (1 2) 0 ", "0 '1+ iterate 3 take to s s '(.) each s 3 '+ fold . s reverse . s sort . s last . s -2 get . s >vec . s >list . s pop . . s peek .");
    try expectOut("(1) (1 2) (2 4 6) () () false true true ", "#{ 1 } lazy-seq . ( 1 2 ) lazy-seq . #u8[ 1 2 3 ] lazy-seq '(2 *) map . nil lazy-seq . '( [ ] ) lazy-seq . 0 '1+ iterate empty? . { } empty? . [ ] lazy-seq empty? .");
    // equal by content, going no further than it must
    try expectOut("true false true true false true ", "0 '1+ iterate to n n 2 take [ 0 1 ] = . [ 0 1 ] n = . [ n 2 take ] [ [ 0 1 ] ] = . { :a n 2 take } { :a ( 0 1 ) } = . n 5 '1+ iterate = . [ [ 0 1 ] ] n 2 take has? .");
    try expectOut(":LazySeq true false (0 1) ", "0 '1+ iterate 2 take to s s type-of . s is LazySeq . s is Vec . s >str print \" \" print");
    // many, one after the other, are not inside one another
    try expectOut("(:end) 100000 ", ": down ( num -- [any] ) n => '( n 0 = if [ :end ] | n 1 - down end ) lazy-seq ; 100000 down . : f ( num -- num ) n => 0 '1+ iterate to s 0 n for _ => s tail to s end s first ; 100000 f .");
    try expectOut("1229 ", ": sieve ( [num] -- [num] ) s => '( s first to p s tail '(p mod 0 <>) filter sieve p add ) lazy-seq ; 2 '1+ iterate sieve 200 get .");
}

test "what goes wrong in a lazy sequence" {
    try expectErr(error.TypeMismatch, "5 lazy-seq");
    try expectErr(error.OutOfRange, "[ 1 ] lazy-seq 1 get");
    try expectErr(error.OutOfRange, "[ ] lazy-seq pop");
    try expectErr(error.DivideByZero, "[ 1 0 ] lazy-seq '(1 swap /) map len");
    try expectErr(error.TooDeep, "0 '1+ iterate to s 0 2000 for _ => s '1+ map to s end s first");
    // one that needs itself, and a quotation that leaves two values
    try expectErr(error.Failed, "nil <box> to b '( b @ first 1 add ) lazy-seq b ! b @ first");
    try expectErr(error.Failed, "0 '1+ iterate '(1 2) map first");
    for ([_][]const u8{
        ": f ( -- [num] ) '( \"a\" ) lazy-seq ;",
        ": f ( -- [num] ) '( [ \"a\" ] ) lazy-seq ;",
        ": f ( -- [str] ) 0 '1+ iterate ;",
        ": f ( -- [num] ) 5 lazy-seq ;",
    }) |src| try expectErr(error.TypeMismatch, src);
}

test "lazy sequences in structs, tasks, threads and compiled words" {
    try expectOut("#S{(0 1)} ", "struct S  xs LazySeq ; #S{ 0 '1+ iterate 2 take } .");
    // a `yield` in one does nothing: what asked for the item is waiting
    try expectOut("(0 2 4) 1 ", "'( 0 '1+ iterate '(yield 2 *) map 3 take . ) spawn '( 1 . ) spawn run-tasks");
    // one that is worked out can be sent; a new thread can have one that is not
    try expectOut("(0 1 2) (0 1 2 3) ", "self to me 0 '1+ iterate to n '( parent 0 '1+ iterate 3 take dup len drop send parent n 4 take dup len drop send ) thread to t receive . receive . t wait");
    try expectOut("(1 1 1) ", "1 repeat 3 take dup len drop to s '( parent s send ) thread to t receive . t wait");
    try sameCompiled(
        \\: total ( [num] -- num ) v => 0 to s 0 v length for i => s v i get + to s end s ;
        \\: more ( [num] -- [num] ) '(1 +) map ;
        \\: big ( [num] num -- [num] ) n => '(n >) filter ;
        \\[ 1 2 3 ] total . 0 '1+ iterate 50 take total . [ 4 5 ] more . 0 '1+ iterate more 3 take .
        \\[ 1 9 ] 5 big . 0 '1+ iterate 5 big 3 take . 300 iota more total . 300 iota lazy-seq more total .
        \\: ones ( num -- num ) n => 1 repeat n take 0 '+ fold ; 200 ones . 0 '1+ iterate 5 take 0 '+ fold .
    );
}

test "going through a long lazy sequence keeps none of it" {
    var heap: root.Heap = .{};
    defer heap.deinit();
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var vm = try root.Vm.init(heap.allocator(), &aw.writer);
    vm.heap = &heap;
    try root.loadPrelude(&vm);
    // in use after the first and the last of these: 48 bytes an item, were they kept
    try evalWhole(&vm, "0 <box> constant one 0 <box> constant two : look ( num -- ) i => i 1000 = if gc mem one ! end i 200000 = if gc mem two ! end ; " ++
        ": f ( -- num ) 0 '1+ iterate '(dup look 200000 >) filter first ; f . two @ one @ - 1000000 < . " ++
        "0 '1+ iterate '(dup look) map 200002 skip first . two @ one @ - 1000000 < .");
    try testing.expectEqualStrings("200001 true 200002 true ", aw.written());
}

test "arrays and buffers of r32 fractions, four bytes each" {
    try expectOut("#r32[1/4 1/8 -3/2] 1/8 -3/2 3 [1/4 1/8 -3/2] ", "#r32[ 1/4 1/8 -3/2 ] to a a . a 1 get . a -1 get . a len . a >vec .");
    // new ones are 0/1
    try expectOut("*r32[0/1 0/1] *r32[1/3 0/1] #r32[1/3 0/1] *r32[1/16 1/16] ", "2 buffer r32 to b b . b 0 1/3 set! b . b freeze . b 1/16 fill! b .");
    try expectOut("#r32[1/4 1/2] #r32[1/8 -3/2] #r32[7/8 1/8] true 1 ", "[ 1/4 40000/80000 ] >array r32 . #r32[ 1/4 1/8 -3/2 ] tail . #r32[ 1/4 1/8 ] to a a 0 7/8 assoc . a 1/8 has? . a 1/8 index .");
    try expectOut("#r32[1/2 1/4] #r32[1/2 1/4] #r32[1/12 1/24] #r32[1/4 1/8 1/1] true (1/2 1/4) ", "#r32[ 1/4 1/8 ] to a a a array+ . a 2 array* . a 1/3 array* . a #r32[ 1/1 ] concat . a #r32[ 1/4 1/8 ] = . a lazy-seq '(2 *) map .");
    // both ends of both parts
    try expectOut("#r32[-32768/1 32767/1 1/32767 -32768/32767 0/1] ", "#r32[ -32768/1 32767/1 1/32767 -32768/32767 0/1 ] .");
    try expectOut("#r32[1/4] ", "self to me '( parent #r32[ 1/4 ] send ) thread to t receive . t wait");
    for ([_][]const u8{ "#r32[ 1/32768 ]", "#r32[ 20000/1 ] dup array+", "#r32[ 1/200 ] 1/200 array*", "2 buffer r32 0 32768/1 set!" }) |src| try expectErr(error.OutOfRange, src);
    for ([_][]const u8{ "#r32[ 1 ]", "#r32[ 0.5 ]", "#r32[ 1/2 ] 0.5 array*", "#r32[ 1/2 ] #f32[ 0.5 ] array+" }) |src| try expectErr(error.TypeMismatch, src);
    const put = ": put ( Buffer num num -- ) b n d => 0 b len for i => b i n d i + ratio set! end ; ";
    try sameCompiled(put ++
        \\: total ( Array -- num ) a => 0/1 to s 0 a len for i => s a i get + to s end s ;
        \\: own ( num -- num ) n => 0/1 to s n buffer r32 to b 0 n for i => b i i 7 - 8 ratio set! end 0 n for i => s b i get + to s end s ;
        \\#r32[ 1/4 1/8 1/8 1/2 ] total . 5 buffer r32 total . #r32[ -32768/1 1/32767 -1/3 ] total . 300 own .
        \\200 buffer r32 to b b -32768 1 put b . b 7 32567 put b . b freeze 199 get .
    );
    for ([_][]const u8{ "200 buffer r32 7 32571 put", "200 buffer r32 -32769 1 put" }) |src| {
        const text = try std.fmt.allocPrint(testing.allocator, "{s}{s}", .{ put, src });
        defer testing.allocator.free(text);
        try expectErr(error.OutOfRange, text);
    }
}

test "a word between brackets cannot take what stands before them" {
    // each lost as many of its own values as were taken
    for ([_][]const u8{
        "5 6 ( + 1 2 3 )",                "5 6 [ + 1 2 3 ]",
        "5 6 #{ + 1 2 3 }",               "5 6 { + 1 2 3 }",
        "5 6 #u8[ + 1 2 3 ]",             "5 6 *u8[ + 1 2 3 ]",
        "5 ( dup 1 )",                    "struct P x num y num ; 5 6 #P{ + 1 2 3 }",
        // in a quotation, a loop, a word that takes it, and where the signature has `any`
        "5 6 '( ( + 1 2 3 ) ) call",      "5 6 0 1 for i => ( + 1 2 3 ) . end",
        "5 6 ( 0 1 for i => + end 1 2 )", ": g ( num num -- num num num ) + 1 2 ; 5 6 ( g )",
        ": f ( any any -- any any any ) ( + 1 2 3 ) ;",
    }) |src| try expectErr(error.TypeMismatch, src);
    // seen only when it runs
    try expectErr(error.StackUnderflow, "5 6 '(+) to q ( q call 1 2 3 )");
    // what they hold themselves is theirs
    try expectOut("(6 5 10 0 1 2) [1 5 20 {1 2}] ", "5 to x ( x 1 + x '( x 2 * ) call 0 3 for i => i end ) . [ 1 2 3 + ( 4 5 * ) sum { 1 2 } ] .");
    try expectOut("[0 3] (9 4) (2 1 2) (4) () ", "[ 0 3 for i => i end + ] . ( 1 2 0 5 for i => + i end ) . ( 1 2 swap over ) . ( 3 '(1 +) call ) . ( ) .");
}

test "after `is`, a local of which nothing was known is of that type in that branch" {
    try expectErr(error.TypeMismatch, ": f ( any -- num ) x => x is str if x 1 + | 0 end ;");
    try expectErr(error.TypeMismatch, ": f ( any -- num ) x => cond | x is str ? x 1 + | _ 0 end ;");
    try expectOut("3 0 2 7 ", ": f ( any -- num ) x => cond | x is str ? x length | x is num ? x | _ 0 end ; \"abc\" f . true f . \"ab\" f . 7 f .");
    try expectOut("3 0 ", "struct P a num ; : f ( any -- num ) x => x is P if x .a | 0 end ; #P{ 3 } f . 1 f .");
    // a name given something else is what it was given
    try expectOut("6 ", ": f ( any -- num ) x => x is str if 5 to x x 1 + | 0 end ; \"a\" f .");
}

test "a collection seen to hold more than one kind is refused where a signature names one" {
    for ([_][]const u8{
        ": f ( -- [num] ) [ 1 \"a\" ] ;",             ": f ( -- [num] ) [ 1 2 ] \"a\" add ;",
        ": f ( -- #{num} ) #{ 1 \"a\" } ;",           ": f ( -- {str num} ) { \"a\" 1 \"b\" \"x\" } ;",
        ": f ( -- {str num} ) { \"a\" 1 2 3 } ;",     ": f ( -- [num] ) [ ] 1 add \"a\" add ;",
    }) |src| try expectErr(error.TypeMismatch, src);
    try expectOut("[1 \"a\"] [1 \"a\"] [1 2.5] ", ": f ( -- [any] ) [ 1 \"a\" ] ; f . [ 1 \"a\" ] . : g ( -- [num] ) [ 1 2.5 ] ; g .");
}

test "tostackspeak writes a word with locals in stack words" {
    const locals = ": h ( num num -- num )  a b => a a * b b * + ;";
    try expectOut(": h  ( num num -- num )  dup * swap dup * + ;\n", locals ++ " tostackspeak h");
    try expectOut(": s  swap ;\n", ": s a b => b a ; tostackspeak s");
    try expectOut(": t  ( num -- num num )  dup 1 + tuck * swap ;\n", ": t ( num -- num num )  to n n 1 + to m n m * m ; tostackspeak t");
    // what it writes does what the word did
    try expectOut("44 44 ", ": q ( num num num num -- num )  a b c x => a x * x * b x * + c + ; 3 4 5 3 q . " ++
        ": q2  3 pick over * over * 3 pick rot * + swap rot drop rot drop + ; 3 4 5 3 q2 .");
    try expectErr(error.Failed, ": f a => a 0 > if a | 0 end ; tostackspeak f");
}

test "printing 'name shows the body of the word" {
    try expectOut("a b => a a * b b * + ", ": h ( num num -- num )  a b => a a * b b * + ; 'h .");
    try expectOut("dup * ", ": sq dup * ; 'sq .");
    try expectOut("'(...) ", "'(dup *) .");
}
