# Pastiche

A Factor-flavoured Forth in Zig 0.16.

    zig build                      the interpreter, zig-out/bin/pastiche (ReleaseSafe; -Doptimize=Debug)
    zig build -p ~/.local          install as ~/.local/bin/pastiche
    zig build -Dreadline=false     without GNU readline: no history or completion
    zig build run                  the REPL (history and Tab completion on a terminal)
    zig build test --summary all   the tests
    zig build coverage             the tests, and the library words that never ran
    zig build -Doptimize=ReleaseFast && bash bench/run.sh 3

Source files end in `.pstc`. `pastiche file.pstc` runs a file (an error says `file:line:col`), no argument is the REPL, and
At the prompt `edit name` opens a word in your editor, `see name` prints it and `save "file"`
keeps what you defined. `pastiche -i file.pstc` runs the file and goes on at the prompt. Needs Zig 0.16 and, unless built
with `-Dreadline=false`, GNU readline (which is GPL).

Start with the [tutorial](docs/tutorial.md). The [language reference](docs/reference.md) says how it works, and [docs/words.md](docs/words.md)
lists every word.

## The language

Stack words, `: name ... ;` with named inputs (`: name a b => ... ;`) and locals (`x to name`), quotations
`'(x => ...)`, rationals (`1/4`, exact), decimals (`0.5`; arithmetic with one gives one, and
`exact` makes a fraction of it), keywords (`:name`), maps, vectors, boxes, vocabularies (`in:`,
`use:`, `<private ... private>`). `vocab/word` names a word of any vocabulary, and after
`refer kernel as k` so does `k/word`; `refer` adds nothing to the search order. A quotation reads
the locals around it, with the value they had when it was made, and cannot set them; `curry` puts
a value in front of what it takes. `words` lists what is visible.

`if … | … end`, `cond | test ? … end`, `while test ? … end`, `start limit for i => … end` and
`loop i 0 | test ? | step | body end` are blocks. What is in one is part of the word around it, so it can set that word's locals.
`if'`, `when'` and `while'` take quotations after them instead, for what is short: `x 0 > if' '("yes") '("no")`.

### Literals

| Write | Means |
|---|---|
| `[ 1 2 3 ]` | vector |
| `{ :pitch 60 :dur 1/4 }` | map: keys and values in turn |
| `#{ 60 64 67 }` | set, each value once; `concat intersect difference` |
| `#u8[ 1 2 ]`, `*u8[ 1 2 ]` | array of sized numbers, and a buffer that can change |
| `#Note{ 60 1/4 }` | struct, after `struct Note pitch num dur num ;` |
| `'(dup *)` | quotation: code held back |
| `'[ 1 :a "x" ]` | data held back: read, not run |
| `"text"` | string |
| `#sorted-map{ 2 :b 1 :a }` `#sorted-set{ 3 1 }` | a map and a set in the order of their keys |
| `( 1 2 3 )` | list, added to at the front; without a `--` in it |
| `0 '1+ iterate` `'( ... ) lazy-seq` | lazy sequences, which may have no end |
| `:name` | keyword |
| `( a -- b )` | signature or comment: there is a `--` in it (`\` comments to the end of the line) |

What stands between `[ ]` and `{ }` is run: `[ 1 2 + ]` is `[3]`.

**Values never change.** `add`, `assoc`, `remove` and `pop` give a new vector or map that
shares all but a few nodes with the old (`src/pvec.zig`, `src/pmap.zig`, `src/ptree.zig`, `src/plist.zig`). The one thing that does
change is a `box` (`<box> @ !`). In these words the collection lies deepest: `( vec i x -- vec' )`,
`( map key -- val ? )`. A map's entries are in no particular order; `<map>` is the empty one and
`>map` makes one from a vector. `'[ ]` also takes `nil`, `true`, `false`, `./.` (the value before
again), inner vectors as `[ ]` and lists as `( )`.

Names are case sensitive. Single values have lowercase types (`num`, `str`); containers and your own types have a capital (`Vec`, `Note`).

**Tagged unions** are one of several variants: `union Shape circle num none ;`,
`2 Shape.circle`, and `match | :circle r ? ... end` runs the arm for the variant.

**Structs** have named fields of a declared kind (`num bool str kw Vec Map Set Array error any`). `.pitch` reads a
field and `:pitch 62 assoc` gives a changed copy. A literal may name its fields
(`#Note{ pitch: 60 }`) and leave out those that have a default or are `any`. A wrong kind or number of fields is an
error, in a definition already when it is made.

### Tasks

`spawn` makes a task of a quotation and `run-tasks` runs the tasks until each has ended. They
take turns at `yield`, `sleep` and `sleep-until`. In a task `sleep` holds up only that task, and
counts from when the task last meant to wake, so voices keep their own time without drifting:

    '(0 4 for _ => "kick " print 500 sleep end) spawn
    '(0 8 for _ => "hat " print 250 sleep end) spawn
    run-tasks

A task starts with an empty stack (`curry` hands it values) and tasks share what they find in
a `box`. One that goes on for more than a millisecond without stopping is interrupted, between
two passes of a loop or at a word's last call, so none can stall the rest; what one pass does is
never cut in two. An error ends the task it happens in, and the others go on.

A word whose last act is to call a word takes no extra depth, so a voice may be written as a
word that calls itself.

### Errors

As in Zig, an error is a value with a name and nothing more, `error.no-note`, and there are no
exceptions: a word that can fail returns either its result or an error. `try` passes an error
on by leaving the word, and `catch` puts a value in its place:

    : slurp ( str -- str )  path => path read-file try  "loaded\n" print ;
    "song.txt" slurp  '(drop "") catch

`try` goes directly in a definition, not inside `'()` or `[ ]`, and leaves the stack as it is,
so keep what you still need in locals. `error?` asks whether a value is an error.

`read-file`, `write-file`, `append-file`, `read-line` and `str>int` return errors. A mistake in the program (a wrong type, an empty stack, an index
out of range, `fail`) still stops it, as a panic does in Zig; in a task it ends that task.

`use: math` (or `math/sqrt`) brings in `sqrt cbrt pow exp ln log10 log2 log-base sin cos tan asin
acos atan atan2 sinh cosh tanh hypot gamma ceiling trunc pi tau e`. From exact numbers a result is
exact where it can be (`9 sqrt` is 3, `2 -3 pow` is 1/8); otherwise it is a decimal.

`help name` shows what a word does and `apropos text` lists the words whose name or description
holds the text. A definition is documented by its own comments: the `\` lines right above it, a
comment on its first line and the `( a -- b )` there. Primitives are described in `src/help.zig`.

Memory is collected as it grows, in short turns between the program's own work; `gc` collects at once
and `mem` gives the bytes in use.

## Projects

`pastiche new tune` makes a project that `pastiche run` runs and `pastiche build` turns into
a program of its own. See [Projects in Pastiche](docs/projects.md).

## Types

A definition's types are inferred as it is made, and `type name` shows them:

    : square dup * ;  type square      square ( num -- num )

A definition that can never work (`: bad "a" 1 + ;`) is refused, and so is one the checker
cannot follow, unless its signature says `any`.

- A signature holds types, as in `( [a] '(a -- b) -- [b] )`; the body and every caller are held to it.
- What a box or map holds is only known where a signature says it, and is otherwise accepted as is.
- A comment that is not a signature of types is only compared by the number of values.
- Code at the prompt is not checked, only definitions; redefining a word does not recheck its callers.

## Layout

    src/vm.zig, lexer.zig, rational.zig   the interpreter
    src/prims.zig                         the primitive words
    src/data.zig                          data lists
    src/record.zig                        structs and tagged unions
    src/edit.zig                          see, edit and save
    src/basics.zig                        text, files, system and assertion words
    src/sets.zig                          sets
    src/collections.zig                   get, has?, add, remove and concat
    src/arrays.zig                        arrays and buffers
    src/threads.zig                       threads, mailboxes, and the copying between them
    src/project.zig                       new, run, check, build, fetch and fmt
    src/ffi.zig                           calling C
    src/debug.zig                         break, debug and profile
    src/fmt.zig, lsp.zig                  the formatter and the language server
    docs/threads.md                       how to use threads
    gui/browse.c                          the `browse` window (`zig build -Dgui`)
    vendor/nuklear/                       Nuklear, the toolkit it is drawn with
    src/pure.zig                          the check behind `pure`
    src/tasks.zig                         tasks taking turns
    src/types.zig                         type inference
    src/pvec.zig, pmap.zig                vectors and maps
    src/heap.zig, help.zig                the collector; the primitives' descriptions
    src/system.zig                        what the collector needs from the system and processor
    src/math.zig                          the `math` vocabulary
    src/line.zig, no_line.zig             readline, and the build without it
    docs/                                 the reference and the word list
    forth/prelude.pstc                     words written in the language
    editor/vscode-pastiche                     VS Code: highlighting, outline, go to definition

## License

pastiche is free software under the GNU General Public License, version 3 or (at your option)
any later version. It comes without any warranty. See `LICENSE`.
