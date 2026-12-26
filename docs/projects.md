# Projects in Pastiche

## Install

From a copy of the source, with Zig 0.16.0:

    zig build -p ~/.local

This puts `pastiche` in `~/.local/bin`. Linux is what it is written and tested for.

## A project

    pastiche new tune
    cd tune
    pastiche run

`new` makes:

    project.pstc        what the project is
    src/main.pstc       where it starts: `: main ( -- ) ... ;`
    src/greet.pstc      a module
    tests/greet.pstc    its tests
    .gitignore

`project.pstc` is one map, written in Pastiche:

    { :name "tune"
      :version "0.1.0"
      :main "main"            \ the module that has `main`
      :source [ "src" ]
      :test "tests" }

Only `:name` is needed. The commands work from any folder inside the project.

| Command | Does |
|---|---|
| `pastiche run [args]` | loads the main module and calls `main`; `args` gives the arguments |
| `pastiche test [names]` | runs the test files |
| `pastiche check` | loads and type-checks every module, without calling `main` |
| `pastiche build` | writes `build/<name>`, a program that runs by itself |
| `pastiche fetch` | brings in what the project depends on |
| `pastiche fmt [--check] [paths]` | sets the indentation; with `--check` only says which files differ |
| `pastiche lsp` | the language server, for an editor |
| `pastiche` | a prompt that can `use:` the project's modules |

`check` runs what stands outside definitions in each module, as loading does.

## Modules

A file is a module, and its name is the vocabulary it makes: `src/music/chords.pstc` is
`music.chords`. `use: music.chords` loads it the first time and searches it from then on;
`refer music.chords as c` gives `c/word`. Words are public unless `private` says otherwise.

A module is looked for in the project's source folders, those of its dependencies, the
folders of `$PASTICHE_PATH`, and `~/.local/share/pastiche/lib`. Modules that use one another
in a circle are refused. `check` reports a module name that two source folders have.

A module may be written in Zig: `src/dsp.zig` is the module `dsp`, and every `pub fn` in it
a word ([Vocabularies in Zig](reference.md#vocabularies-in-zig)). `src/dsp.pstc` beside it
adds words in Pastiche to the same module. A `.zig` file that another imports is its helper,
and `check` does not take it for a module.

## Dependencies

A dependency is another project: a folder, or a git repository at one commit.

    { :name "tune"
      :deps [ { :name "chords" :git "https://example.org/chords.git"
                :rev "0123456789abcdef0123456789abcdef01234567" }
              { :name "drums" :path "../drums" } ] }

`pastiche fetch` clones into `deps/` and checks out the commit. The commit is written in
full, so what is built does not change under you; to move on, write the new one and fetch
again. A file edited or added under `deps/` is used as it is, with a warning, and `build`
refuses it. What a dependency depends on comes with it, and two different dependencies of one
name are an error. Their code runs as your program does: use what you trust.

## A program that runs by itself

`pastiche build` copies the interpreter and adds the modules the program loads. The result
needs no source, no installed Pastiche and no Zig, and all its arguments are the program's.
The library of each Zig module is packed in, built for this kind of machine. Pastiche code is
not compiled ahead, and C libraries it calls must be on the machine that runs it.
A module loaded only while running (by `load` on a name made then) is not packed in.

## Calling C

`c-function` makes a word from a function of a shared library:

    c-function cos "libm.so.6" "cos" ( f64 -- f64 )
    c-function strlen "" "strlen" ( str -- u64 )
    0 cos .                 \ 1.0
    "four" strlen .         \ 4

The first string is the library (empty for the C library the program has), the second the
function. The types are `i32 i64 u32 u64 f32 f64 str ptr`, with at most one result.

| Type | Takes | Gives |
|---|---|---|
| `i32 i64 u32 u64` | a whole number that fits | a whole number |
| `f32 f64` | any number | a decimal |
| `str` | a string; C gets a copy | a string, or `nil` for no pointer |
| `ptr` | a buffer (C may write in it), an address, or `nil` | an address, as a whole number |

Limits: at most six whole numbers and pointers and eight decimals; no variadic functions
(`printf`), no structs by value, no callbacks from C; x86-64 and arm64. Nothing checks that
the declaration matches the function: a wrong one can crash the program. A function that
keeps a pointer to a buffer after it returns must not be given one.

## Finding mistakes and time

An error says where it was, with the file and line of each step:

    in / ← inner (src/main.pstc:4) ← outer (src/main.pstc:7)

`break name` stops whenever that word is called, and `'(...) debug` steps through a
quotation: Enter or `s` for the next step, `n` over a call, `c` to go on, `q` to stop.
`unbreak name` takes a break away. `'(...) profile` lists the words that took the time,
`'(...) time` says how long it took.

## In an editor

`pastiche lsp` speaks the Language Server Protocol on its standard input and output: mistakes
as you type, completion, what a word does, going to its definition, and formatting. It reads
your code without running it. So it does not see words that are only made by running
something, and words of your own that run while compiling are skipped.

In Helix, `languages.toml`:

    [language-server.pastiche]
    command = "pastiche"
    args = ["lsp"]

    [[language]]
    name = "pastiche"
    scope = "source.pastiche"
    file-types = ["pstc"]
    language-servers = ["pastiche"]

The [VS Code extension](../editor/vscode-pastiche/README.md) does not start the server yet.

## What is stable

The version is below 1.0: any word and any syntax may still change between versions. A
program that must keep working should keep the Pastiche it was written for, and pin its
dependencies by commit as above.
