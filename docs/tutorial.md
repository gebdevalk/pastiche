# A Pastiche tutorial

Pastiche is a small stack language. This tutorial goes through it one idea at a time. The
examples are run by `docs/check-tutorial.py`, so the output shown is what you get.

Within a chapter, later examples use what earlier ones defined.

## Getting started

Build it with Zig 0.16 and start the prompt:

```bash
zig build
```

```bash
./zig-out/bin/pastiche
```

The prompt `pstc<0>` shows how many values are on the stack. Type a line and press Enter.
To run a file instead, give its name (source files end in `.pstc`):

```bash
./zig-out/bin/pastiche song.pstc
```

At the prompt, `help name` explains a word, `apropos text` searches the words and `bye` leaves.

## The stack

A number puts itself on the stack. A word takes what it needs from the top and leaves its
result there. `.` takes the top value and prints it.

```forth
3 4 + .
```

```text
7
```

So the operator comes after its arguments, and no brackets are needed: `(2 + 3) * 4` is

```forth
2 3 + 4 * .
```

```text
20
```

`.s` shows the whole stack without changing it, the top on the right.

```forth
1 2 3 .s cr
drop drop drop
```

```text
<3> 1 2 3
```

A few words only move values about:

| Word | Before | After |
|---|---|---|
| `dup` | `a` | `a a` |
| `drop` | `a` | |
| `swap` | `a b` | `b a` |
| `over` | `a b` | `a b a` |
| `rot` | `a b c` | `b c a` |
| `nip` | `a b` | `b` |

```forth
1 2 swap . . cr
5 dup * . cr
1 2 3 rot . . .
```

```text
1 2
25
1 3 2
```

A comment runs from `\` to the end of the line, or sits between `(` and `)`.

## Numbers and types

Whole numbers, exact fractions and decimals are different types.

```forth
7 2 / . cr            \ whole numbers give a whole number
7 2 ratio . cr        \ an exact fraction
1/4 1/4 + 1/2 + . cr  \ fractions stay exact
0.5 3 * .             \ a decimal
```

```text
3
7/2
1/1
1.5
```

`type-of` gives a value's type as a keyword. Single values have lowercase types; containers, and your own types, have a capital.

```forth
42 type-of .  1/4 type-of .  "hi" type-of .  :pitch type-of .
true type-of .  [ 1 2 ] type-of .
```

```text
:i64 :r128 :str :kw :bool :Vec
```

`:pitch` is a keyword: a name that stands for itself. `true` and `false` come from
comparisons such as `=`, `<>`, `<`, `>=`, and combine with `and`, `or`, `not`.

```forth
3 4 < .  3 4 = .  true false or .  true not .
```

```text
true false true false
```

## Words

`: name ... ;` defines a word. `( before -- after )` is its signature: the types it takes and
leaves, such as `num`, `str`, `[num]` for a vector of numbers, or a struct's name. The word is
refused if its code does not do what the signature says. The names of the inputs come before `=>`.

```forth
: square ( num -- num )  dup * ;
: sum-of-squares ( num num -- num )  square swap square + ;
3 4 sum-of-squares .
```

```text
25
```

When shuffling the stack gets hard to follow, name the inputs before `=>`, or name a value in
the middle of a word with `to`.

```forth
: hypot2 ( num num -- num )  a b =>  a a *  b b *  + ;
: average ( num num -- num )  + to total  total 2 ratio ;
3 4 hypot2 .  3 4 average .
```

```text
25 7/2
```

`to` makes a local the first time and changes it after that.

## Choosing and repeating

These are blocks: they start with a word and close with `end`. What is inside is ordinary
code of the word around it, so it can change that word's locals and use `try`.

`if` takes a boolean and runs what follows it when that is true, or what follows `|`.

```forth
: sign ( num -- str )
    dup 0 > if drop "positive" | 0 < if "negative" | "zero" end end ;
5 sign .  -2 sign .  0 sign .
```

```text
positive negative zero
```

`cond` is for more than two cases. Each is `| test ? code`, and the first test that is true
decides. `| _` takes the rest.

```forth
: size ( num -- str )
    to n
    cond
        | n 10 <  ? "small"
        | n 100 < ? "middling"
        | _         "large"
    end ;
3 size .  30 size .  300 size .
```

```text
small middling large
```

`for` counts, from a start up to a limit that is not included, and names the number.
`+for` also takes a step, which may be negative. `_` names a number nobody reads.

```forth
0 3 for _ => "la " print end cr
0 4 for i => i . end cr
10 0 -3 +for i => i . end
```

```text
la la la
0 1 2 3
10 7 4 1
```

One loop can go inside another, each with its own name.

```forth
1 3 for i => 1 3 for j => i j * . end cr end
```

```text
1 2
2 4
```

`while` has a test before `?`, and goes round for as long as it leaves true.

```forth
1 while dup 100 < ? 2 * end .
```

```text
128
```

`loop` is for when you choose the next value yourself. After `loop` come names with their
starting values, then the test, the step and the body, separated by `|`. The step leaves the
next value of each name, in order.

```forth
loop i 6 j 9 | i j < ? | i 1 +  j 1 - | i . j . end
```

```text
6 9 7 8
```

`if` and `while` also have a form with a `'` that takes quotations after the word, and no
`end`. `when'` is an `if'` with nothing to do otherwise. Use them for something short, or for
quotations a word is handed; the blocks are for everything else.

```forth
5 0 > if' '("yes") '("no") print cr
1 while' '(100 <) '(2 *) . cr
```

```text
yes
128
```

Because a block is part of the code around it, adding up needs nothing but a local:

```forth
: total ( [num] -- num )  v =>
    0 to sum
    0 v length for i => sum v i get + to sum end
    sum ;
[ 5 6 7 ] total .
```

```text
18
```

A word may also call itself. When that is the last thing it does, it takes no extra room, so
it can go on as long as you like.

```forth
: countdown ( num -- )  dup 0 = if drop "go" print | dup . 1- countdown end ;
3 countdown
```

```text
3 2 1 go
```

## Quotations

A quotation is code held as a value. `call` runs it, and words such as `map`, `filter`,
`fold` and `each` take one.

A quotation of one word can be written with a tick: `'+` is `'(+)`.

```forth
3 4 '+ call .
[ 1 2 3 4 ] '(dup *) map . cr
[ 1 2 3 4 ] '(2 mod 0 =) filter . cr
[ 1 2 3 4 ] 0 '+ fold .
```

```text
7 [1 4 9 16]
[2 4]
10
```

Names before `=>` take what the quotation gets from the stack, as they do in `for` and `match`:

```forth
[ 1 2 3 ] '(x => x x * 1 +) map .
```

```text
[2 5 10]
```

A quotation reads the locals around it, with the value they had when it was made. It cannot
change them.

```forth
: scale ( [num] num -- [num] )  v k =>  v '(k *) map ;
: adder ( num -- '(num -- num) )  n =>  '(n +) ;
[ 1 2 3 ] 10 scale .
100 adder to add100   5 add100 call .
```

```text
[10 20 30] 105
```

`curry` puts a value in front of a quotation.

```forth
5 '(*) curry to times5   6 times5 call .
```

```text
30
```

## Text

```forth
"past" "iche" concat .
"a,b,c" "," split .
[ "x" "y" "z" ] "-" join .
"  trimmed  " trim print "|" print cr
"pastiche" length .  "pastiche" 0 4 substr .
"42" str>int 1 + .  42 >str " items" concat print
```

```text
pastiche ["a" "b" "c"] x-y-z trimmed|
8 past 43 42 items
```

## Vectors and maps

`[ ]` makes a vector and `{ }` a map of keys and values. What stands between them is run.

```forth
[ 1 2 3 ] to v
v length .  v 0 get .  v last .  v sum . cr
{ :pitch 60 :dur 1/4 } to note
note :pitch has? .  note :pitch get .
note :vel 100 at-or .
```

```text
3 1 3 6
true 60 100
```

`at-or` gives the default when the key is missing, and `has?` asks whether it is there.

Vectors and maps **never change**. `add`, `assoc`, `remove` and `pop` give a new one and
leave the old one as it was. The new one shares most of the old, so this is cheap.

```forth
v 4 add . v . cr
v 0 99 assoc . v . cr
note :pitch 62 assoc :pitch get .  note :pitch get . cr
[ 1 2 ] [ 3 4 ] concat .
10 iota .
```

```text
[1 2 3 4] [1 2 3]
[99 2 3] [1 2 3]
62 60
[1 2 3 4] [0 1 2 3 4 5 6 7 8 9]
```

`'[ ]` is a list that is read and not run:

```forth
'[ 1 :a "two" ] .
```

```text
[1 :a "two"]
```

## State

When something really has to change, put it in a box. `@` reads it and `!` writes it.
`constant` gives a value a name, and a box is a value, so `0 <box> constant` makes a named box.

```forth
0 <box> constant beats
120 constant tempo
4 beats !
beats @ 2 + beats !
beats @ .  tempo .
```

```text
6 120
```

A quotation can share a box with the words around it, which is how a loop collects a result:

```forth
: total ( [num] -- num )  v =>  0 <box> to acc  v '(x => acc @ x + acc !) each  acc @ ;
[ 5 6 7 ] total .
```

```text
18
```

## Sets

A set holds each value once and has no order. `concat`, `intersect` and `difference` combine
two, and `members` gives a vector.

```forth
#{ 0 2 4 5 7 9 11 } to major
major 4 has? .  major 3 has? . cr
#{ 0 4 7 } major subset? . cr
#{ 0 4 7 } #{ 0 3 7 } intersect members sort .
#{ 0 4 7 } #{ 0 3 7 } concat members sort .
#{ 0 4 7 } #{ 0 3 7 } difference members sort . cr
```

```text
true false
true
[0 7] [0 3 4 7] [4]
```

## Sorted maps and lists

A map is in no particular order. `#sorted-map{ }` keeps its keys in order, so you can ask for
what lies between two of them, or for the next one. Here the keys are beats:

```forth
#sorted-map{ 4 :snare 0 :kick 6 :hat 2 :hat } to beats
beats . cr
beats 2 from 5 until . cr
beats 4 after lowest . cr
beats 3 :clap assoc keys .
```

```text
#sorted-map{0 :kick 2 :hat 4 :snare 6 :hat}
#sorted-map{2 :hat 4 :snare}
6
[0 2 3 4 6]
```

`#sorted-set{ }` is a set in order. The other words for maps and sets work on these as well.

A list is added to at the front, where a vector is added to at the end.

```forth
( 2 3 ) 1 add dup . first . cr
( 1 2 3 ) '(10 *) map .
```

```text
(1 2 3) 1
[10 20 30]
```

## Lazy sequences

A lazy sequence works an item out when you ask for it. So it can go on for ever, as long as you
take only some of it. `iterate` starts with a value and keeps applying a quotation:

```forth
1 '(2 *) iterate to powers
powers 8 take . cr
powers '(1000 >) find . cr
[ :kick :hat :snare :hat ] cycle 6 take .
```

```text
(1 2 4 8 16 32 64 128)
1024
(:kick :hat :snare :hat :kick :hat)
```

`map`, `filter` and `zip` of a lazy sequence are lazy too:

```forth
[ :a :b :c ] 0 '1+ iterate zip . cr
0 '1+ iterate '(dup *) map '(2 mod 0=) filter 4 take .
```

```text
([:a 0] [:b 1] [:c 2])
(0 4 16 36)
```

To say yourself how one goes on, give `lazy-seq` a quotation. It is run when the next item is
wanted:

```forth
: fibs ( num num -- [num] ) a b => '(b a b + fibs) lazy-seq a add ;
0 1 fibs 10 take .
```

```text
(0 1 1 2 3 5 8 13 21 34)
```

## Arrays and buffers

An array holds numbers of one size, packed side by side: `#u8[ ]` takes a byte for each. It
never changes. A buffer, `*u8[ ]`, is changed in place.

```forth
#u8[ 144 60 100 ] to msg
msg . msg 1 get . msg length . cr
msg 1 64 assoc . msg . cr
4 buffer u7 to b
b 0 60 set!  b 1 64 set!
b . b freeze . cr
#u7[ 200 ]
```

```text
#u8[144 60 100] 60 3
#u8[144 64 100] #u8[144 60 100]
*u7[60 64 0 0] #u7[60 64 0 0]
out of range (near ']')
```

## The same words for every collection

`get`, `has?`, `add`, `remove` and `concat` do what fits the collection they are given.

```forth
[ 60 64 67 ] 1 get .   { :pitch 60 } :pitch get . cr
[ 60 64 67 ] 64 has? .  #{ 0 4 7 } 3 has? . cr
[ 60 64 ] 67 add .  [ 60 64 67 ] 64 remove . cr
{ :pitch 60 :vel 90 } :vel remove . cr
[ 60 ] [ 64 67 ] concat . cr
```

```text
64 60
true false
[60 64 67] [60 67]
{:pitch 60}
[60 64 67]
```

## Stacks and queues

A vector serves as both. You put items in the same way, with `add`; the end you take from
makes the difference. `first` and `last` only look. `deq` and `pop` give you the
shorter vector and the item.

```forth
[ "ann" "bob" ] "cat" add to line
line first print " " print line last print cr
line deq . . cr
line pop . . cr
line . cr
```

```text
ann cat
ann ["bob" "cat"]
cat ["ann" "bob"]
["ann" "bob" "cat"]
```

A vector never changes, so keep the shorter one if you want the item gone:

```forth
0 <box> constant waiting  [ "ann" "bob" ] waiting !
waiting @ deq to who waiting !
who print cr waiting @ . cr
```

```text
ann
["bob"]
```

## Structs

A struct has named fields, each of a declared kind, and a name with a capital. `.field` reads one and `assoc` makes a
changed copy.

```forth
struct Note  pitch num  dur num ;
#Note{ 60 1/4 } to n
n .pitch .  n .dur .
n :pitch 72 assoc .  n .
n type-of .
```

```text
60 1/4 #Note{72 1/4} #Note{60 1/4} :Note
```

A literal can name its fields instead, in any order. A field may then be left out if it has
a default, written `= value` in the declaration, or if it is `any`, which is `nil` when not
given. A literal is all names or all by position.

```forth
struct Tone  pitch u7  dur r64 = 1/4  tag any ;
#Tone{ pitch: 60 } .
#Tone{ tag: :mf  pitch: 62  dur: 1/2 } .
```

```text
#Tone{60 1/4 nil} #Tone{62 1/2 :mf}
```

Fields can be sized, as in Zig: `u7` holds 0 to 127, and a number that does not fit is
refused when it is stored. `is` tests whether a value is of a type, or fits it.

```forth
struct Key  pitch u7  vel u7 ;
#Key{ 60 100 } .
100 is u7 .  200 is u7 .  200 is u8 .
#Key{ 200 100 }
```

```text
#Key{60 100} true false true out of range (near '}')
```

## Tagged unions and match

A union is one of several variants, each with a value or with none. `match ... end` runs
the arm for the variant. An arm starts `| :variant ?` and has the variant's value on the
stack, or `| :variant name ?` to name it. Every variant needs an arm, or give `| _`.

```forth
union Event  note num  chord Vec  rest ;
: describe ( event -- )
    match
        | :note n  ? "note " print n .
        | :chord   ? "chord " print .
        | :rest    ? "rest " print
    end cr ;
60 Event.note describe
[ 60 64 67 ] Event.chord describe
Event.rest describe
```

```text
note 60
chord [60 64 67]
rest
```

## What is checked

A definition's types are worked out as you make it. `type name` shows them.

```forth
: double ( num -- num )  2 * ;
type double
```

```text
double ( num -- num )
```

A definition that can never work is refused:

```forth
: broken "a" 1 + ;
```

```text
type mismatch in 'broken': expected num, found str
```

Code typed straight at the prompt is not checked, and some things cannot be followed; `type`
says so when that is the case.

## Pure words

`pure` after a definition checks that nothing in it has an effect: no printing, files, tasks,
chance or boxes. It refuses the word if something does.

```forth
: cube ( num -- num )  dup dup * * ; pure
3 cube .
```

```text
27
```

```forth
: shout  "hey" print ; pure
```

```text
failed (near 'shout is not pure: print has an effect')
```

## Errors

An error is a value with a name, `error.like-this`. There are no exceptions: a word that can
fail leaves a result or an error, and you decide what to do.

```forth
"abc" str>int .
"abc" str>int '(drop 0) catch .
"12" str>int '(drop 0) catch .
```

```text
error.invalid-number 0 12
```

In a definition, `try` leaves the word at once when the top of the stack is an error.

```forth
: twice-of ( str -- num )  str =>  str str>int try  2 * ;
"21" twice-of .  "x" twice-of .
```

```text
42 error.invalid-number
```

A mistake in the program itself, such as taking from an empty stack, stops it.

```forth
drop
```

```text
stack underflow (near 'drop')
```

## Files and input

`write-file`, `append-file` and `read-file` leave `ok`, the text, or an error.

```forth
"one\ntwo\n" "/tmp/pastiche-tutorial.txt" write-file .
"/tmp/pastiche-tutorial.txt" read-file lines .
"/no/such/file" read-file error? .
```

```text
ok ["one" "two"] true
```

`read-line` reads a line you type, or gives `error.end-of-input`. `"other.pstc" load` runs
another source file, found beside the file that loads it.

```
: greet  "name? " print  read-line "hello " swap concat print cr ;
```

## Tasks

`spawn` makes a task from a quotation and `run-tasks` runs all tasks until they end. A task
that sleeps lets the others go on, so two voices keep their own time:

```forth
'(0 2 for _ => "kick " print 200 sleep end) spawn
'(0 4 for _ => "hat " print 100 sleep end) spawn
run-tasks
```

```text
kick hat hat kick hat hat
```

A task starts with an empty stack. It can read the locals around its quotation, and tasks
share through boxes.

## Threads

A task takes turns; a thread runs at the same time, on another core, with memory of its own.
`thread` starts one from a quotation, and they talk by sending copies:

```forth
'(parent  receive dup *  send) thread to worker
worker 7 send
receive . cr
worker wait
```

```text
49
```

The thread gets copies of the words and variables it uses, so what it changes stays its own.
[Threads in Pastiche](threads.md) covers messages, patterns and pitfalls.

## Vocabularies

Words live in vocabularies. `in:` says where new words go, `use:` searches one, and
`vocab/word` names a word directly. `math` comes with Pastiche.

```forth
in: music
: octave ( num -- num )  12 + ;
in: user
60 music/octave .
use: music
60 octave .
use: math
16 sqrt .  2 10 pow .
```

```text
72 72 4 1024
```

## Working at the prompt

`see` shows how a word was written.

```forth
: area ( num -- num )  dup * 3 * ;
see area
```

```text
: area ( num -- num )  dup * 3 * ;
```

`edit area` opens that text in your editor (`$EDITOR`); save and close, and the new version
is in use. `save "shapes.pstc"` writes what you have defined to a file, for `load` or for the
command line.

## Scripts

A file that starts with `#!` can be run as a program. `args` gives its arguments and `exit`
ends it with a status.

```
#!/usr/bin/env pastiche
args '("hello " print print cr) each
0 exit
```

## Where next

- [Language reference](reference.md): the rules, in short.
- [Every word](words.md): what each takes and leaves.
