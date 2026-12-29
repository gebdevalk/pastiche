# Pastiche language reference

Pastiche is a stack language: words take their inputs from a stack and leave their results
there. `3 4 + .` prints `7`. Every word is listed in [words.md](words.md); at the prompt
`help name` and `apropos text` do the same.

## Running

    pastiche                      a prompt
    pastiche a.pstc b.pstc          run files, in order
    pastiche -i a.pstc             run, then go on at the prompt
    pastiche a.pstc -- x y         `args` gives [ "x" "y" ]

For projects (`new`, `run`, `check`, `build`, dependencies), calling C and the language
server, see [Projects in Pastiche](projects.md).

A file that starts with `#!` is a script: all that follows its name is its arguments.
`exit` ends the program with a status. An error in a file says `file:line:column` and ends
with status 1.

`"path" load` runs another source file, and `"path" require` does so only the first time.
A relative path is looked for beside the file that asks, then in the folders of
`$PASTICHE_PATH`, then in `~/.local/share/pastiche/lib`; `.pstc` may be left off. A loaded
file's `use:` and `in:` end with it.

## Values

| Write | Type | |
|---|---|---|
| `42` `-7` | `:i64` | whole number; also `i8` `i16` `i32`, `u4` `u7` `u8` `u16` `u32` `u64` |
| `1/4` | `:r128` | exact fraction; also `r32` `r64` |
| `0.5` | `:f64` | decimal; also `f32`. Arithmetic with one gives one, `exact` makes a fraction |
| `true` `false` | `:bool` | |
| `"text"` | `:str` | |
| `:name` | `:kw` | keyword |
| `[ 1 2 3 ]` | `:Vec` | vector |
| `{ :pitch 60 }` | `:Map` | keys and values in turn |
| `#{ 60 64 67 }` | `:Set` | each value once, in no order |
| `( 1 2 3 )` | `:List` | list, added to at the front |
| `'( ... ) lazy-seq` | `:LazySeq` | lazy sequence, whose items are worked out when asked for |
| `#sorted-map{ 4 :b 0 :a }` | `:SortedMap` | a map in the order of its keys |
| `#sorted-set{ 3 1 2 }` | `:SortedSet` | a set in order |
| `#u8[ 144 60 100 ]` | `:Array` | sized numbers, packed: `u8`, any other whole or decimal type, or `r32` |
| `*u8[ 0 0 ]` | `:Buffer` | the same, changed in place |
| `'(dup *)` | `:Quot` | quotation |
| `0 <box>` | `:Box` | holds a value that can be replaced |
| `#Note{ 60 1/4 }` | `:Note` | a struct of your own |
| `2 Shape.circle` | `:Shape` | a tagged union of your own |
| `error.name` | `:error` | an error |
| `ok` | `:ok` | done, with nothing to give |
| `nil` | `:nil` | no value |

The type is what `type-of` gives. A number by itself always has the largest: `i64`, `r128` or
`f64`. The other number types say what a struct field or an array holds, and `is` asks whether a
number fits one:

| Type | Holds |
|---|---|
| `i8` `i16` `i32` `i64` | a whole number of so many bits |
| `u4` `u7` `u8` `u16` `u32` `u64` | one that is not negative; `u7` is 0 to 127, as in MIDI. A `u64` too goes only to the largest `i64` |
| `r32` | a fraction whose numerator is -32768 to 32767 and whose denominator is at most 32767: enough for note lengths |
| `r64` | a fraction whose numerator and denominator have 32 bits each |
| `r128` | a fraction whose numerator and denominator have 64 bits each |
| `f32` `f64` | a decimal of so many bits |
| `num` | any of these |

    1/4 is r32 .  300 is u8 .              \ true false

`r32` is the one fraction an array can hold. `any` is any value at all.

What stands between `[ ]` and `{ }` is run: `[ 1 2 + ]` is `[3]`. `'[ 1 :a "x" ]` is data,
read and not run. Comments are `\` to the end of the line, and `( a b -- c )`:
it is the `--` that makes it a comment, and without one it is a list.

Values never change. `add`, `assoc`, `remove` and `pop` give a new vector or map that
shares most of the old one. The exception is a box: `<box>` makes one, `@` reads it, `!`
writes it. `constant` gives a value a name: `0 <box> constant count` is a named box.
In collection words the collection lies deepest: `( vec i x -- vec' )`.

### Sets

A set's members are what may be a map's key: numbers, bools, strings, keywords and vectors
of these, as in `#{ [ 0 4 7 ] [ 2 5 9 ] }` or `{ [ 0 4 7 ] "C" }`. Like
vectors and maps it never changes: each word gives a new one.

| Word | |
|---|---|
| `#{ ... }`, `<set>`, `>set` | a set of the values, the empty one, a set of a vector's items |
| `add`, `remove` | with a member, without it |
| `has?`, `length` | is it in, how many |
| `concat`, `intersect`, `difference` | in either, in both, in the first only |
| `subset?` | is all of the first in the second |
| `members` | a vector of them, in no particular order |

`map`, `filter` and `each` take vectors, so go through `members`: `s members sort '. each`.

### Sorted maps and sets

`#sorted-map{ ... }` and `#sorted-set{ ... }` keep their keys in the order of `<`, and are shown
and walked in it. All the words for maps and sets work on them, and these besides:

| Word | |
|---|---|
| `from ( c key -- c' )` | what is at key or later |
| `after ( c key -- c' )` | what is later than key |
| `until ( c key -- c' )` | what is before key |
| `lowest`, `highest ( c -- key )` | the key at either end; an error if it is empty |
| `>sorted-map`, `>sorted-set` | from a map, and from a vector or set |

    #sorted-map{ 4 :d 0 :a 2 :b } to events
    events 1 from 4 until .                \ #sorted-map{2 :b}
    events 2 after lowest .                \ 4

None of them looks at every key, so they are quick in a large map. The keys are numbers,
strings, keywords or vectors, and those of one map all of one kind, as others are in no order.
Looking something up is about as quick as in a plain map.

### Lists

A list, `( 1 2 3 )`, is for adding at the front, which copies nothing: `add` and `push` put an item
there, and `pop` and `peek` take from there. A vector does the same at its end, so a list is only
needed when the last one added has to come first. The words for vectors read a list too; `get`
is nearly as quick. `map`, `filter`, `sort` and `reverse` make a vector of it, `>list` a list of a
vector and `>vec` a vector of a list. A list cannot be a map's key.

Between brackets of any kind, words use only what stands there too: `5 6 ( + 1 2 )` is an error,
not a list that took the 5 and the 6. Give such a value a name first: `5 to x ( x 1 )`.

    ( 2 3 ) 1 add dup . first .       \ (1 2 3) 1

As in Clojure, a list is equal to a vector of the same items, and a sorted map or set to a plain
one.

### Lazy sequences

As in Clojure, an item of a lazy sequence is worked out when it is first asked for, and then
kept. So one may have no end.

| Word | |
|---|---|
| `iterate ( x quot -- seq )` | x, quot of x, quot of that, and so on |
| `repeat ( x -- seq )` | x over and over |
| `cycle ( coll -- seq )` | the items of coll over and over |
| `lazy-seq ( quot -- seq )` | what quot leaves, a collection, which is run when the first item is asked for |
| `lazy-seq ( coll -- seq )` | the items of a vector, list, set or array |

    0 '1+ iterate '(dup *) map '(2 mod 0=) filter 5 take .   \ (0 4 16 36 64)

    : fibs ( num num -- [num] ) a b => '(b a b + fibs) lazy-seq a add ;
    0 1 fibs 8 take .                                        \ (0 1 1 2 3 5 8 13)

`map`, `filter`, `take`, `take-while`, `skip`, `skip-while`, `tail`, `concat` and `zip` of a lazy
sequence give another and work nothing out yet. Of a vector they give a vector, at once: `lazy-seq`
in front of them makes the difference. `add` puts an item in front, and `pop` and `peek` take from
there. `get`, `first`, `find`, `any?`, `has?` and `index` go as far as they must. `len`, `last`,
`fold`, `sum`, `sort`, `reverse` and `>vec` need all of it, and do not return if there is no end;
nor does `each`, which goes through it item by item. `set` and `rem` do not work on one.

`.` and `>str` work out and write the first 100 items, and `...` if there are more. `.s` and
the prompt work nothing out: `(0 1 ...)` is one of which two items are known.

An item is kept as long as its sequence is. To go through a very long one in little memory, do
not leave it in a local or on the stack. A quotation in one leaves one value, and `yield` and `sleep`
in it do not let other tasks run. Sequences made of one another more than 1000 deep are an error, as
is one that needs its own item. Only one that is all worked out can be sent to a thread, so send
`>vec` of it; a new thread may be given any.

### Arrays and buffers

Both hold numbers of one size, side by side: `i8 i16 i32 i64 u4 u7 u8 u16 u32 u64 f32 f64 r32`.
A `u8` takes one byte and an `r32` four, where a vector spends sixteen or more on each item. An **array** never
changes; a **buffer** is changed in place, like a box, so fill one and `freeze` it.

| Word | |
|---|---|
| `#u8[ ... ]`, `*u8[ ... ]` | an array, a buffer, of the values |
| `64 buffer f32` | a buffer of 64 zeros |
| `v >array u8`, `>vec` | a vector's items as an array, and back |
| `get`, `length` | an item, how many |
| `assoc` | a copy of an array with one item changed |
| `skip` | an array without its first n, sharing the memory |
| `array+`, `array*` | two arrays added, an array times a number: new arrays |
| `set!`, `fill!` | change one item of a buffer, or all |
| `thaw`, `freeze` | a buffer copied from an array, and the other way |

A value that does not fit is refused, as in a struct field, and nothing is converted:
`#f32[ 1.0 ]`, not `#f32[ 1 ]`. Sums and products that do not fit are `out of range` too.
`array*` takes a whole number for whole-number arrays, and that or a fraction for `r32`. A whole
number in an `r32` array is written `1/1`. An `f32` item keeps only 32 bits, so
`0.1` comes back as `0.10000000149011612`. `map`, `filter` and `each` take vectors: go
through `>vec`. Arrays can be sent to threads; buffers, like boxes, cannot.

    #r32[ 1/4 1/8 1/8 1/2 ] to durs
    durs 1 get .                           \ 1/8
    durs 2/3 array* .                      \ #r32[1/6 1/12 1/12 1/3]

### Words for every collection

Five words do what fits the collection they are given. The collection lies deepest.

| Word | `Vec` | `Map` | `Set` | `Array`, `Buffer` | struct |
|---|---|---|---|---|---|
| `get ( coll key -- x )` | at a position | under a key | | at a position | a field |
| `has? ( coll x -- ? )` | an item | a key | a member | an item | |
| `add ( coll x -- coll' )` | at the end | | put in | | |
| `remove ( coll x -- coll' )` | every item equal to x | the key | the member | | |
| `concat ( a b -- c )` | joined | joined, `b` wins | both | arrays of one kind | |

`get` stops the program if there is nothing there; `at-or` gives a default instead. `has?`
and `concat` work on strings too: a part of one, and two joined. `join` is for something
else: it puts a separator between the strings of a vector.

`at-or` gives a default when the key is missing, `assoc` replaces an item, and for sets `concat`
goes with `intersect` and `difference`. A sorted map or set does as `Map` and `Set`, and a list as
`Vec`, but that `add` puts x at its front. What `concat` makes is as the first of the two: sorted if
that is.

### Short words

One set of words for every collection. The collection lies deepest, and a value comes
before the index or key it goes to.

| Word | | Works on |
|---|---|---|
| `get ( c k -- x )` | read | vector, map, struct, array, buffer |
| `set ( c x k -- c' )` | store | vector, map, struct, array, buffer |
| `append ( c x -- c' )` | add, as `add` | vector, set |
| `push ( v x -- v' )` | onto a stack, as `add`; `peek` and `pop` take from the end | vector |
| `enq ( v x -- v' )` | into a queue, as `add`; `deq` takes from the front | vector |
| `pop ( v -- v' x )` | take the last item | vector |
| `peek ( v -- x )` | the item `pop` would take | vector |
| `rem ( c k -- c' )` | remove at an index or key, or a member | vector, map, set |
| `has? ( c x -- ? )` | is it there | vector, map (a key), set, array, buffer, string |
| `index ( c x -- k )` | index or key of x, or `nil` | vector, map, array, buffer, string |
| `len ( c -- n )` | how many, as `length` | all of them, and strings |
| `first`, `last` | the ends | vector, array, buffer |

    [ 10 20 30 ] -1 get .                  \ 30
    [ 10 20 30 ] 99 0 set .                \ [99 20 30]
    { :a 1 :b 2 } 2 index .                \ :b

An index below 0 counts from the end. `rem` removes a vector's item by its index, where
`remove` removes every item equal to a value. Only `set` on a buffer changes what it is
given, and it leaves the buffer on the stack; so `set` is not allowed in a `pure` word. When
several keys of a map hold x, `index` gives one of them.

## Words and locals

    : square ( num -- num )  dup * ;
    : between ( num num num -- bool )  x lo hi =>  x lo >=  x hi <=  and ;
    : twice  dup + to d  d ;
    : count  ( -- num )  0 to n  n 1 + to n  n ;

As in a quotation, the names before `=>` take the inputs: `: name ( num num -- num ) a b => ... ;`.
The stack comment is only a comment. And `x to name` sets a local inside a word, making it the
first time. A quotation reads the locals around it but cannot set them; share a box for that.

A number, a keyword or an `error.name` cannot be a name, and what stands before the `=>` of a
quotation must be names. A definition that takes a built-in word's name is allowed, with a
warning.

A local may have the name of a built-in word; the word is then out of reach where the local
is, and Pastiche warns where the local is made.

## Quotations and control

`'(...)` holds code back; `call` runs it, and `'word` is short for `'(word)`. A quotation reads the locals around it, with the
value they had when it was made, and cannot set them. Names before `=>` take
its inputs from the stack, and `curry` puts a value in front of what it takes:

    : scale ( [num] num -- [num] )  v k =>  v '(k *) map ;
    [ 1 2 3 ] '(x => x x *) map .

    5 0 > if "yes" | "no" end print
    cond | x 0 > ? "+" | x 0 < ? "-" | _ "0" end
    0 3 for i => i . end                      \ 0 1 2
    5 0 -1 +for i => i . end                  \ 5 4 3 2 1
    1 while dup 100 < ? 2 * end
    0 3 for _ => "la " print end
    loop i 6 j 9 | i j < ? | i 1 +  j 1 - | i . j . end   \ 6 9 7 8
    [ 1 2 3 ] '(2 *) map .              \ also filter, fold, each

`if`, `cond`, `match`, `while`, `for` and `loop` are blocks closed by `end`. In them `|`
separates the parts and leads each arm, `?` ends a test, and `_` is the arm for the rest:

| Block | Written |
|---|---|
| `if` | `flag if yes \| no end`; the `\| no` may be left out |
| `cond` | `cond \| test ? code \| test ? code \| _ code end` |
| `match` | `match \| :name x ? code \| :name ? code \| _ code end` |
| `while` | `while test ? body end` |
| `for` | `start limit for i => body end` |
| `loop` | `loop i 0 j 9 \| test ? \| step \| body end` |

`loop` names its values, each starting from a single number or name. While the test is true it
runs the body, then the step, which leaves one new value for each name, in the order they were
given. A step can carry from one name into another, as an odometer does, to walk a matrix.
Locals first set in the body are not visible in the step.

### With quotations

`if'`, `when'` and `while'` do the same with quotations, which come after the word and
need no `end`:

    5 0 > if' '("yes") '("no") print
    5 0 > when' '("more" print)
    1 while' '(100 <) '(2 *) .             \ 128

The test of a `while'` is given a copy of the value, and the step the value itself. Where a quotation stands there may also be `'word`, or the name of
something that holds one, so a word can be handed its branches.

Use the blocks, unless the branches are handed to you or the whole fits on one line. A quotation
cannot set the locals around it.

What is in a block is part of the code around it: it can set that code's locals and use `try`. A quotation is for code that is
handed to something, as to `map`.

## Types

Built-in types of single values have lowercase names (`i64`, `r128`, `str`). Types that
hold other things have a capital: `Vec`, `Map`, `Set`, `List`, `LazySeq`, `SortedMap`, `SortedSet`, `Quot`, `Box`, `Array`, `Buffer`, and your own (`Note`). `Stack` and
`Queue` are other names for `Vec`, to say how a vector is used: `( Queue -- Queue )`, `x is Stack`. `type-of` gives a value's type as a keyword (`:i64`, `:Note`), and `x is Map` tests
one by name.

### Structs

    struct Note  pitch num  dur num ;
    #Note{ 60 1/4 } .pitch .               \ 60
    #Note{ 60 1/4 } :pitch 62 assoc .      \ #Note{62 1/4}

A literal gives the fields by position, or by name in any order. A field may be left out of
a named one if it has a default or is `any`, which gets `nil`:

    struct Tone  pitch u7  dur r64 = 1/4  tag any ;
    #Tone{ pitch: 60 } .                   \ #Tone{60 1/4 nil}
    #Tone{ tag: :mf  pitch: 62 } .         \ #Tone{62 1/4 :mf}

A default is one value, such as `1/4`, `:mf`, `"x"`, `{ }` or a constant. It is worked out
once, when the struct is declared. Each name takes exactly one value, and names are not
mixed with positions.

A field's kind is one of:

| Kind | Holds |
|---|---|
| `i8 i16 i32 i64` | a whole number that fits in that many bits, signed |
| `u4 u7 u8 u16 u32 u64` | one that is not negative and fits; `u7` is 0 to 127 |
| `f32` `f64` | a decimal number |
| `r32` | a fraction whose numerator and denominator each fit in 16 bits |
| `r64` | the same, in 32 bits |
| `r128` | any fraction: 64 bits for each |
| `num` | any of the above |
| `bool str kw error` | a value of that type |
| `Vec List LazySeq Map SortedMap Set SortedSet Quot Box Array Buffer` | the same; what holds other things has a capital |
| `any` | anything |
| the name of a struct or union | a value of that type, as in `struct Cue at i64 note Note ;`; declaring the name again does not change what the field takes |

A value is checked when it is stored: a number too big is `out of range`, another type is a
`type mismatch`. The sizes are for stored data only: on the stack a whole number is an `i64`
and a decimal an `f64`, so arithmetic needs no conversions. Nothing is converted either: an
`f64` field wants `1.0`, an `r64` field `1/1`. For now `f32` checks only the range.

`x is u7` asks the same question without storing. It works with every kind above, `word nil ok` and your own types.

### Tagged unions

    union Shape  circle num  square num  none ;

A variant's kind may be the union itself, which makes trees: `union Tree leaf num node Tree ;`.
Variants are written without a capital; a capitalised word that is no type is refused. A
variant that looks like a misspelled kind of the one before it (`note strr`) is accepted with
a warning that says where.

A variant has a value of a kind, or none. `Name.variant` makes one:
`2 Shape.circle`, `Shape.none`. `match ... end` runs the arm for the value's variant:

    : area ( Shape -- num )
        match
            | :circle r ? r r * 3 *
            | :square   ? dup *
            | :none     ? 0
        end ;
    2 Shape.circle area .                  \ 12

An arm starts `| :variant ?`, with what the variant carries on the stack, or
`| :variant name ?`, which puts it in a local. A keyword anywhere else is an ordinary value. An arm is part of the code around it, not a quotation: it can set that code's locals
and use `try`.

Every variant needs an arm, unless `| _` takes the rest; it gets the whole union. A
missing arm, or one that names no variant, stops the program, whichever variant was matched.

### What is checked

A definition's types are inferred as it is made; `type name` shows them:

    : square dup * ;  type square          \ square ( num -- num )

A definition is **refused** when it can never work, as `: bad "a" 1 + ;`, and also when the
checker cannot follow it. That happens when a word

- runs a quotation it was handed without saying what the quotation takes and leaves,
- leaves a different number of values on different ways through it, or on each pass of a loop,
- takes a `pick` or a field name that is computed, or reaches below an open bracket.

A signature settles the first. An `any` anywhere in the signature lets the body go unchecked:
such a word is checked while it runs, and its callers still take the signature at its word.

After `name is Type`, the branch it leads to takes the name to be of that type, so there
`x is str if x 1 + | 0 end` is refused.

A collection seen to hold more than one kind of value, `[ 1 "a" ]`, is refused where a signature
says it holds one, as in `[num]`. Say `[any]` for a mixed one.

    : twice ( '(--) -- )  q =>  q call q call ;
    : run   ( any -- )  call ;

A `( ... -- ... )` that starts a definition and holds only types is its **signature**. The body
must do what it says, and every caller is checked against it:

    : between ( num num num -- bool )  x lo hi =>  x lo >=  x hi <=  and ;
    : up      ( Note num -- Note )  n by =>  n :pitch  n .pitch by +  assoc ;

| Written | Means |
|---|---|
| `num` `bool` `str` `kw` `ok` `error` | one value of that kind; `u7`, `i64`, `r64` and the like are `num` |
| `[x]` `#{x}` `<x>` `{k v}` | a vector, set, box or map of those |
| `Vec` `Map` `Set` `Box` `Quot` `Array` `Buffer` | the same, contents not said |
| `List` `LazySeq` `SortedMap` `SortedSet` | as `Vec`, `Vec`, `Map` and `Set`: see below |
| `'(a -- b)` | a quotation that takes and leaves those |
| `Note` | that struct or union |
| `a` ... `z` | any type, the same wherever the letter stands |
| `any` | anything, checked while running |

The checker does not tell a list or lazy sequence from a vector, or a sorted map or set from a plain one: `[a]` is
any of the three, and so is `List`. Giving a plain map to `from` is an error only when it runs. The fields of a
struct are held to it: one declared `SortedMap` takes no other.

A comment with other words in it, or with a letter only on the output side, stays a comment.
Then only the numbers of values are compared, with a warning when they differ. Not yet
checked: what a box holds unless a signature says it, a vector, set or map of mixed things or
one said to be just `Vec`, `Set` or `Map`, so such a value is accepted wherever it goes, and
code at the prompt or at the top of a file.

## Machine code

On x86-64 Linux, a word that only computes with whole numbers, decimals, ratios, flags, strings, vectors, maps, structs and unions is compiled to
machine code the first time it is called: arithmetic, comparisons, `dup drop swap over`,
locals, `@` and `!` on boxes of numbers, flags or strings, `if`, `cond`, `while`, `for`, `loop`, and calls of
words that are the same. A `for`, `while` or `loop` outside any definition is compiled too. It gives
the same results and errors: when something is out of the ordinary, such as a number too
large, the interpreter runs the code again from the start, and no box has been written to.

A word is compiled for the kinds of values it is given, and again when it is given others,
such as decimals where it first had whole numbers: up to six ways, after which any new kind is
interpreted. So is a call with something machine code does not hold, such as `nil` or a set.
Constants that are numbers, flags or strings are compiled into the words that use them.

In a task, compiled code stops when the task has had its share, as interpreted code does, and
goes on from there later. Code that works on a box, a buffer or a vector it was given, or that
makes a buffer, cannot stop part of the way: when it takes longer than a task's share of one
millisecond, the interpreter does it instead, there and from then on.

A word translated with `to-zig:` runs as Zig in a task too. It stops at the end of a pass of a
loop, whatever it works on, as interpreted code does: another task may then see a box or a
buffer it has not finished with. `yield` and `sleep` in it work as ever.

`true auto-zig` has Pastiche choose the words itself. It notes where the time goes, and a
word that has taken 50 ms and is called again and again is translated in the background, at
low priority, one word at a time; among tasks that starts while they sleep. The next call
after that runs the Zig. A loop already running goes on as it was, so a word called only
once gains nothing. Its first calls are timed, some as Zig and some as it was, and the
faster is kept. A word that cannot be translated stays as it is, as does every word where
there is no `zig`. The first build on a computer takes seconds, later ones about a tenth of
one, and what was built is kept for the next run. The word needs no signature here: what it
is given says what kinds of values the translation is for, and if it is later kept busy with
other kinds, those get a translation of their own, up to four in all. `zig-words` lists the
words that run as Zig, `false auto-zig` stops the search, and a program made with `pastiche
build` does not search.

A ratio is compiled while its numerator and denominator each fit in 32 bits. A larger one,
or a result that grows larger, is left to the interpreter, which has 64 bits for each: the
results are the same, only slower. So is a ratio mixed with a decimal.

Of strings, `concat`, `>str`, `length`, `upper`, `lower`, `=` and `<` are compiled. Adding to the
end of the string made last copies only what is added, so text can be built up in a loop.

Of maps, `<map>`, `{ ... }`, `assoc`, `get`, `at-or`, `has?` and `length` are compiled, for a
map whose values are all whole numbers, all decimals or all strings. One that starts empty in a
word and always goes back to the same name is changed in place, which nothing can notice, and
becomes an ordinary map when the word returns it:

    : count ( num -- Map )  n => <map> to m 0 n for i => m i 10 mod i assoc to m end m ;

Of vectors, `[ ... ]`, `add`, `get`, `first`, `last`, `tail`, `skip`, `pop`, `deq`, `assoc`,
`concat`, `has?`, `length` and `=` are compiled, for one whose items are all of one kind: whole
numbers, decimals, ratios, flags, strings, maps, vectors, or one type of struct or union. One
with mixed items is interpreted. As with maps, one that starts as `[ ]` in a word and always
goes back to the same name is added to in place, and is an ordinary vector when it is returned:

    : squares ( num -- [num] )  n => [ ] to out 0 n for i => out i i * add to out end out ;

With `add`, `assoc`, `get`, `length` and a chain that is so; a word that also takes from it, with
`pop` or `tail`, makes a new version each time, still in machine code.

A struct that is built, read with `.field` and dropped is never made: its fields are held as
locals are, and checked as the struct checks them.

    struct P  x num  y num ;
    : work ( num -- num )  n => 0 to a 0 n for i => #P{ x: i y: 2 } to p a p .x + p .y + to a end a ;

This holds inside a definition, for fields that are numbers, flags or strings. A struct that is
returned, handed to a word with names of its own or put in a union is built then, still in
machine code, and `.field` reads it there. A word that stores or prints one is interpreted.

Unions are compiled too: making one, `match`, which is a jump on the variant like a `switch` in
Zig, and `=`. What a field or a variant of kind `num`, `any` or `Map` holds the first time says
what the code is made for; a word given one that holds something else is interpreted for that
call. So it is for a variant with something machine code does not hold, such as a set.

Buffers are compiled too: `get`, `set!`, `length` and `n buffer u8`, on a buffer made in the
word or given to it, and `get` and `length` on an array. When such a word gives up, what it
wrote is put back before the interpreter starts over. A word that hands a buffer to one with
names of its own is interpreted, as are `fill!`, buffer literals and buffers named outside a
definition.

A chain of vector words runs as one loop that builds no vector, however long it is and
however it is split into words:

    : doubled  '(2 *) map ;
    : thirds   '(3 mod 0 =) filter ;
    : work     100000 iota doubled thirds sum ;

It starts at `iota` or a vector argument, goes through any number of `map` and `filter`, and
ends in `fold`, `sum` or `length`, inside a definition or a loop. The items must be
all of one kind, and the quotations ones that could be compiled. Words with names of their own
(`v =>`) or with blocks are not put into a chain. Where the vector is given a name, returned or
handed to such a word, the loop builds it. Outside a definition it is built step by step, each
step a native loop.

Everything else is interpreted, as is all code under the debugger and the profiler. So is a loop that
hands a box to a word too large to be put in its place, and code where two names it uses hold
one box. `PASTICHE_JIT=0` turns it off.

A word of up to four operations and no loop is interpreted when interpreted code calls
it, as that is quicker than going into machine code and back. In a compiled word it is
compiled like any other. `PASTICHE_JIT=all` compiles the smallest too.

## Pure words

    : cube  dup dup * * ; pure

`pure` refuses the word just defined if anything it runs has an effect: output, input,
files, time, tasks, chance or boxes. A quotation written in the word is checked too. One the
word is handed is not: a pure word is as pure as the quotations it is given. The check is
made once; redefining a word it calls does not repeat it.

## Errors

As in Zig, an error is a value with a name, `error.no-note`, and there are no exceptions. A
word that can fail leaves its result or an error; with nothing to give it leaves `ok`.

    : announce ( str -- ok )  path =>  path read-file try  print  ok ;
    "no-such-file" announce  '(drop "nothing to read\n" print) catch

`try` leaves the word at once when the top is an error, keeping the stack as it is, and
drops an `ok`. It stands directly in a definition, not in `'()` or `[ ]`. `catch` replaces
an error by what its quotation gives, drops an `ok`, and leaves other values alone.

The stack is one array of 16,384 cells, each of which holds any value. More is `stack overflow`.
Tasks share it: what a waiting task has there is set aside until it goes on. The items of a
literal such as `[ 1 2 3 ]` are on the stack until its end, so a literal has at most 16,384
of them, or 8,192 pairs in a map; `add`, `map` and `iota` make longer ones.

Values nested more than 10000 deep cannot be compared, used as keys or sent, and files
may `load` one another 64 deep: both end in an error.

`read-file`, `write-file`, `append-file`, `read-line` and `str>int` leave errors. A mistake
in the program (a wrong type, an empty stack, an index out of range, `fail`) stops it.

## Text and input

`concat`, `substr`, `split`, `join`, `trim`, `lines`, `starts-with?`, `>str` and `str>int`
work on strings. `length` and `substr` count bytes. `read-line` gives a line of input, or
`error.end-of-input`:

    : echo ( -- )  read-line dup error? if drop | print cr echo end ;

`str>num` reads a number as it is written in a program (`42`, `-0.7`, `3/4`). `upper` and
`lower` change case, `replace ( s old new )` replaces, and `index-of` says where a part is,
or -1. For output, `fixed ( n places )` gives that many decimals and `pad-left`,
`pad-right ( s width )` make columns:

    "total" 8 pad-right print  3.14159 2 fixed 6 pad-left print cr

## Vectors and maps

`reverse`, `take ( v n )`, `skip ( v n )`, `tail` (all but the first), `take-while` and `skip-while ( v quot )`, `empty?`, `find ( v quot )` (or nil), `find-index` (or -1),
`any?`, `all?`, `has?`, `index-of` and `zip` look through or reshape a vector; they make
new ones. `merge ( a b )` joins maps, b winning, and `update ( m key quot )` applies quot to
one value.

## Files and the system

`read-file`, `write-file`, `append-file`, `list-dir`, `exists?`, `make-dir` and
`delete-file` work on files, and give an `error.name` value when they cannot. A relative path
is from the folder pastiche was started in.

`"HOME" env` is an environment variable or nil. `date-time` is a map with `:year` `:month`
`:day` `:hour` `:minute` `:second` and `:weekday` (Monday is 1). `[ "ls" "-l" ] run-program`
runs a program, without a shell, and gives `:out`, `:err` and `:status`.

## Windows

`zig build -Dgui` adds windows, and needs SDL2 (`libsdl2-dev` on Debian).

`"." browse` opens a file browser there and leaves the path picked, or nil if it is closed
without one (`error.no-display` when there is no screen). Click to select and click again to
open; `Open` with nothing selected picks the folder shown. The arrows, Enter, Backspace (up)
and Esc work too. The font is Ubuntu, Noto or DejaVu; `PASTICHE_FONT` names another `.ttf`. Tasks do not run while the window is open.

## Testing

`? assert` and `got expected assert=` stop with an error when they do not hold.
`pastiche test` runs every `.pstc` file of the folder `tests` on its own and says which
failed; name other files or folders after `test`. It ends with status 1 if any failed.

## Tasks

`spawn` makes a task of a quotation and `run-tasks` runs the tasks until each has ended:

    '(0 4 for _ => "kick " print 500 sleep end) spawn
    '(0 8 for _ => "hat " print 250 sleep end) spawn
    run-tasks

A task starts with an empty stack (`curry` hands it values); tasks share through boxes. They
take turns at `yield`, `sleep` and `sleep-until`, and one that runs for more than a
millisecond is interrupted between loop passes or at a word's last call. In a task `sleep`
counts from when the task last meant to wake, so voices do not drift. An error ends the task
it happens in; the others go on.

A word whose last act is to call a word takes no extra depth, so it may call itself for ever.

## Threads

`'(...) thread` runs a quotation at the same time, on another core, and leaves the
thread's number. Each thread has its own memory and shares nothing: it starts with copies of
the words, types, variables and values it uses, and changing them there changes nothing here.
They talk by sending copies:

    '(parent receive dup * send) thread      \\ a worker: number -> its square
    dup 7 send  receive .                       \\ 49
    wait

`send ( id x )` puts x in a thread's mailbox, `receive` takes the oldest message and waits
for one, `poll ( -- x ? )` does not wait, `self` and `parent` give numbers (the first thread
is 0) and `wait ( id )` waits for a thread to end. Anything can be sent but quotations,
words, boxes and buffers.

A program ends when the first thread does, so `wait` for threads whose work you need. An
error ends only its own thread and is printed. Two threads that each wait for the other hang.
A thread takes a few milliseconds to start. Its printing can appear after the prompt.

[Threads in Pastiche](threads.md) has the details, patterns and pitfalls.

Tasks and threads differ: tasks take turns on one core and share everything; threads run at
once and share nothing.

## Vocabularies

`in: name` puts new words in a vocabulary, `use: name` searches one, `unuse:` stops.
`vocab/word` names a word of any vocabulary, and after `refer vocab as k` so does `k/word`.
`private`, and `<private ... private>`, keep words from being exported. `use: math` brings in
the mathematical words.

The library's words are in the vocabulary `kernel`. What you define goes into `user`, so a
definition that takes a library word's name hides it from your own words and leaves the
library as it was: after `: + - ;` your `+` subtracts and `sum` still adds. `kernel/+` is
the original. `in: user` returns there. A module loaded by `use:` does not see the words of
the program that uses it.

`close: name` closes a vocabulary: from then on no word of it can be added or changed, by
`:`, `constant`, `define` or any other way, and it cannot be opened again. Its words are used
as before. `kernel` and `math` are closed from the start. A module may end by closing itself.

A warning says when a name comes to mean something else: two vocabularies in use, or a
program's own word and one of a vocabulary it uses, share a name; a Zig word takes a
built-in's name, or a `.pstc` word takes a Zig word's; and `use:` finds a vocabulary already
there, so that the file of that name is not read.

A vocabulary that is not there yet is loaded from files: `use: music.chords` reads
`music/chords.pstc`, Pastiche, or `music/chords.zig`, Zig, or both.

### Vocabularies in Zig

Every `pub fn` of a `name.zig` file is a word. A `_` in its name is a `-` in the word, and
`@"even?"` gives `even?`. A function that is not `pub` is a helper. With a `name.pstc` beside
it, the two make one vocabulary: the Zig words come first, and the Pastiche can use them.

    // dsp.zig
    pub fn midi_hz(note: u7) f64 {
        return 440.0 * @exp2((@as(f64, @floatFromInt(note)) - 69.0) / 12.0);
    }

    \ dsp.pstc
    : a4 ( -- num )  69 midi-hz ;

The parameters are taken from the stack, the last from the top, and the types are checked as
any signature is.

| Zig | Takes | Gives |
|---|---|---|
| `i8` to `i64`, `u4` to `u64` | a whole number that fits | a whole number |
| `f32`, `f64` | any number | a decimal |
| `bool` | a bool | a bool |
| `[]const u8` | a string, or a `u8` array or buffer | a string (also `[]u8`) |
| `[]const T`, `T` a number type | an array or buffer of `T` | an array of `T` |
| `[]T` | a buffer of `T`, changed where it is | |
| `!T` | | `T`, or an error: `FileNotFound` is `error.file-not-found`; `!void` gives `ok` |
| `?T` | | `T` or `nil` |
| `struct { A, B }` | | two values |

A first parameter `std.mem.Allocator` takes nothing from the stack: it is scratch memory,
good until the word is called again. Do not keep it, or a slice you were given, after the
function returns. Any other type, and a generic function, is refused when the vocabulary is
built; a helper that has one is not to be `pub`.

A safety check that fails in Zig (an overflow, an index out of range) ends the program with
`panic in a Zig word: ...`. It cannot be caught.

The first `use:` runs `zig` (from the `PATH`, or `PASTICHE_ZIG`) to build the file, which
takes a moment; the library is kept in `~/.cache/pastiche/native` until the file or
something it imports changes. It is built with Zig 0.16.0's safety checks on.

## Editing at the prompt

`see name` prints the source of a word, `see Name` of a struct or union. `edit name` opens
that source in `$VISUAL` or `$EDITOR` (else `vi`) and loads what you save; a new name starts
from a template. With VS Code, use `EDITOR="code --wait"`.

`'name .` prints just the body of your word `name`. Any other quotation prints as `'(...)`.

`tostackspeak name` prints a word that uses locals again in stack words only:

    : h ( num num -- num )  a b => a a * b b * + ;
    tostackspeak h          \ : h  ( num num -- num )  dup * swap dup * + ;

It works on a straight line of words: no `if`, loops, `match`, `try` or quotations. It does not
change the word. With many values in play the result can be long and hard to read.

    edit area          \ change the word, save, quit
    edit               \ the last one again

A mistake in the new text is reported and leaves the stack and the old word as they were;
`edit` then reopens your text. Words that call an edited word use the new one, but are not
type-checked again.

`save "song.pstc"` writes the structs, unions, words, constants and variables defined so far,
in an order that loads. It does not keep the values variables have now, nor code typed outside
a definition, nor comments typed on their own line at the prompt. It writes over only a file
that `save` wrote.

## Debugging and timing

An error inside a definition says where it was, innermost first, and what was left on the
stack:

    pstc<0> : inner 0 / ;  : outer inner 1 + ;
    pstc<0> 1 2 5 outer
    error: divide by zero (near 'outer')
      in / ← inner ← outer
      stack: 1 2

`'() in q` is a quotation written in `q`. A word that ends by calling another is gone from
the chain, as its frame is dropped before the call. The stack is still emptied after the
report.

`break name`, `unbreak name` and `'(...) debug` step through a program, and
`'(...) profile` lists the words that took the time.

`'(...) time` runs a quotation and prints how long it took. `.s` shows the stack, `see`
the source of a word.

## Memory

Memory is collected by itself as it grows. `gc` collects at once and `mem` gives the bytes in
use.

The collector takes turns with the program, as a task does: it works for a fraction of a
millisecond and goes on later. While tasks sleep it uses their gaps, and it starts early when there
is one. Among tasks that are always busy, and in a program without any, it has a turn now and then
as more memory is asked for. At the end comes one pause for what changed meanwhile, mostly under a
millisecond, however much data is alive. `gc` does all of it at once, which takes longer the more
there is.

This needs Linux 6.7 or later, which tells what was written to. Elsewhere, or where a container does
not allow it, everything is done in one pause, in a gap between the tasks when one is long enough.
`PASTICHE_GC=stop` asks for that, and `PASTICHE_GC=check` collects nearly all the time and stops the
program if a collection in turns missed anything.
