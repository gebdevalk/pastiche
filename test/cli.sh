#!/bin/sh
# The program as it is run: exit statuses, files and piped input. `zig build test` runs
# this with the built program as its argument.
pstc=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
dir=$(mktemp -d) || exit 1
trap 'rm -rf "$dir"' EXIT
cd "$dir" || exit 1
failed=0

# check NAME STATUS TEXT command...: the status, and TEXT somewhere in what is printed
check() {
    name=$1 status=$2 text=$3
    shift 3
    out=$(timeout 20 "$@" 2>&1)
    got=$?
    case $out in *"$text"*) found=yes ;; *) found=no ;; esac
    [ "$got" = "$status" ] && [ $found = yes ] && return
    printf 'FAIL %s: status %s (wanted %s), printed:\n%s\n' "$name" "$got" "$status" "$out" >&2
    failed=1
}
# the same, with a file as the input
piped() {
    input=$1
    shift
    check "$@" <"$input"
}

echo '1 2 + . cr' >ok.pstc
echo "'( 1 0 / ) thread wait \"after\" print cr" >thread.pstc
echo "'( 1 0 / ) spawn run-tasks \"after\" print cr" >task.pstc
echo '1 0 /' >bad.pstc
echo '"self.pstc" load' >self.pstc

check 'a file runs' 0 3 "$pstc" ok.pstc
check 'an error' 1 'divide by zero' "$pstc" bad.pstc
check 'a failed thread' 1 after "$pstc" thread.pstc
check 'a failed task' 1 after "$pstc" task.pstc
check 'a file that loads itself' 1 'call depth exceeded' "$pstc" self.pstc
check 'a missing file' 1 'cannot read nofile.pstc' "$pstc" nofile.pstc
check 'the version' 0 'pastiche ' "$pstc" --version
check 'help' 0 'usage:' "$pstc" --help

mkdir suite failing
cp ok.pstc suite/
echo '0 exit' >suite/quits.pstc
cp thread.pstc task.pstc bad.pstc failing/
check 'tests that pass' 0 '2 passed, 0 failed' "$pstc" test suite
check 'tests that fail' 1 '0 passed, 3 failed' "$pstc" test failing
check 'a missing test' 1 'FAIL nofile.pstc' "$pstc" test nofile.pstc

echo 'args . cr' >args.pstc
echo "'( args . cr ) thread wait" >targs.pstc
printf '#!/usr/bin/env pstc\nargs . cr\n' >script.pstc
check 'arguments after --' 0 '["a" "b"]' "$pstc" args.pstc -- a b
check 'arguments in a thread' 0 '["a" "b"]' "$pstc" targs.pstc -- a b
check 'arguments of a script' 0 '["a" "b"]' "$pstc" script.pstc a b

mkdir lib sub
echo ': lib-word "from the library" print cr ;' >lib/helper.pstc
echo '"beside" print cr' >sub/beside.pstc
echo '"beside" load' >sub/main.pstc
echo '"helper" require lib-word' >uses.pstc
check 'load from the folder of the file' 0 beside "$pstc" sub/main.pstc
check 'require from PASTICHE_PATH' 0 'from the library' env PASTICHE_PATH="$dir/lib" "$pstc" uses.pstc

printf 'x .\nbye\n' >in
echo '7 to x' >def.pstc
piped in '-i goes on at the prompt' 0 '7' "$pstc" -i def.pstc
{
    printf '\\ %05000d\n' 0
    printf '"still here" print\nbye\n'
} >in
piped in 'a long line' 0 'still here' "$pstc"
printf 'read-line print\nthe line itself\nbye\n' >in
piped in 'read-line takes the next line' 0 'the line itself' "$pstc"
printf '1 0 /\n"goes on" print\nbye\n' >in
piped in 'an error at the prompt' 0 'goes on' "$pstc"
printf '7 exit\n' >in
piped in 'exit at the prompt' 7 '' "$pstc"

# projects
check 'new' 0 'made app' "$pstc" new app
check 'new, over one that is there' 1 'is there already' "$pstc" new app
check 'no project' 1 'no project.pstc' "$pstc" run
cd app || exit 1
check 'run' 0 'hello world' "$pstc" run
check 'the tests of a project' 0 '1 passed, 0 failed' "$pstc" test
check 'check' 0 '2 modules checked' "$pstc" check
mkdir src/music
echo ': major ( -- v ) [ 0 4 7 ] ;' >src/music/chords.pstc
printf 'use: music.chords\n: main  major . music.chords/major length . args . cr ;\n' >src/main.pstc
check 'a module in a folder' 0 '[0 4 7] 3 ["x"]' "$pstc" run -- x
check 'build' 0 'built' "$pstc" build
cp build/app ../app-built
cd ..
check 'a built program elsewhere' 0 '[0 4 7] 3 ["run" "-h"]' ./app-built run -h
cd app || exit 1
echo ': oops nosuch ;' >src/bad.pstc
check 'check finds a bad module' 1 "unknown word: 'nosuch'" "$pstc" check
check 'and it is not built' 1 'not built' "$pstc" build
echo 'use: two' >src/bad.pstc
echo 'use: bad' >src/two.pstc
check 'modules that use one another' 1 'modules use one another' "$pstc" check
rm src/two.pstc
echo ': hid greeting ;' >src/bad.pstc
check 'a module sees only what it uses' 1 "unknown word: 'greeting'" "$pstc" check
cd ..

printf ': inner  1 0 / ;\n: outer\n    inner\n    "after" print ;\nouter\n' >trace.pstc
check 'a trace names file and line' 1 'inner (trace.pstc:1) ← outer (trace.pstc:3)' "$pstc" trace.pstc

printf ': sq dup * ;\n: go 0 1000 for _ => 3 sq drop end ;\n%s( go ) profile\n' "'" >prof.pstc
check 'profile' 0 '1000' "$pstc" prof.pstc
printf ': f 1 2 + . ;\n%s( f ) debug\ns\nn\nn\nn\nc\nbye\n' "'" >in
piped in 'debug steps through a word' 0 'in f, next: +' "$pstc"
printf ': f 1 2 + . ;\nbreak f\nf\nc\nunbreak f\nf\nbye\n' >in
piped in 'break stops at a word' 0 'next: f' "$pstc"

printf '  : f\n1\n;\n' >ugly.pstc
check 'fmt --check' 1 ugly.pstc "$pstc" fmt --check ugly.pstc
check 'fmt' 0 ugly.pstc "$pstc" fmt ugly.pstc
check 'fmt leaves it formatted' 0 '' "$pstc" fmt --check ugly.pstc
check 'what fmt wrote' 0 '    1' cat ugly.pstc

# dependencies: a folder, and a git repository at one commit
"$pstc" new lib2 >/dev/null
echo ': shout ( -- s ) "from git" ;' >lib2/src/fromgit.pstc
rm lib2/src/main.pstc lib2/src/greet.pstc
git -C lib2 init -q && git -C lib2 add . && git -C lib2 -c user.name=t -c user.email=t@example.invalid commit -qm x
rev=$(git -C lib2 rev-parse HEAD)
mkdir -p near/src
echo '{ :name "near" }' >near/project.pstc
echo ': here ( -- s ) "from a folder" ;' >near/src/nearby.pstc
"$pstc" new user >/dev/null
cd user || exit 1
printf '{ :name "user" :deps [ { :name "lib2" :git "%s/lib2" :rev "%s" } { :name "near" :path "../near" } ] }\n' "$dir" "$rev" >project.pstc
printf 'use: fromgit\nuse: nearby\n: main  shout print " and " print here print cr ;\n' >src/main.pstc
check 'not yet fetched' 1 'pastiche fetch' "$pstc" run
check 'fetch' 0 'ready' "$pstc" fetch
check 'modules of dependencies' 0 'from git and from a folder' "$pstc" run
echo ': here ( -- s ) "mine" ;' >src/nearby.pstc
check 'a clash of module names' 1 'module nearby is in' "$pstc" check
rm src/nearby.pstc
printf '{ :name "user" :deps [ { :name "x" :git "ext::sh -c true" :rev "%s" } ] }\n' "$rev" >project.pstc
check 'an address that would run a program' 1 'full commit hash' "$pstc" fetch
printf '{ :name "user" :deps [ { :name "x" :git "%s/lib2" :rev "main" } ] }\n' "$dir" >project.pstc
check 'a branch is not a commit' 1 'full commit hash' "$pstc" fetch
cd ..

# the language server: mistakes, completion, hover, definition, and nothing is run
message() {
    printf 'Content-Length: %d\r\n\r\n%s' ${#1} "$1"
}
doc="file://$dir/edited.pstc"
{
    message '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
    message '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"'"$doc"'","text":"c-function sys \"\" \"system\" ( str -- i32 )\n\"touch ran-by-lsp\" sys drop\n\"ran-by-lsp\" \"x\" swap write-file drop\nsave \"ran-by-lsp\"\n: helper ( -- n ) \\ gives one\n    1 ;\n: user helper nosuch ;\n"}}}'
    message '{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"'"$doc"'"},"contentChanges":[{"text":": helper ( -- n ) \\ gives one\n    1 ;\nhelp"}]}}'
    message '{"jsonrpc":"2.0","id":2,"method":"textDocument/completion","params":{"textDocument":{"uri":"'"$doc"'"},"position":{"line":2,"character":3}}}'
    message '{"jsonrpc":"2.0","id":3,"method":"textDocument/hover","params":{"textDocument":{"uri":"'"$doc"'"},"position":{"line":0,"character":3}}}'
    message '{"jsonrpc":"2.0","id":4,"method":"textDocument/definition","params":{"textDocument":{"uri":"'"$doc"'"},"position":{"line":0,"character":3}}}'
    message '{"jsonrpc":"2.0","id":5,"method":"textDocument/formatting","params":{"textDocument":{"uri":"'"$doc"'"}}}'
    message '{"jsonrpc":"2.0","id":6,"method":"shutdown"}'
    message '{"jsonrpc":"2.0","method":"exit"}'
} >in
piped in 'lsp: a mistake, with its line' 0 "unknown word (near 'nosuch')" "$pstc" lsp
piped in 'lsp: completion' 0 '"label":"helper"' "$pstc" lsp
piped in 'lsp: hover' 0 'gives one' "$pstc" lsp
piped in 'lsp: definition' 0 'edited.pstc","range":{"start":{"line":1' "$pstc" lsp
piped in 'lsp: formatting' 0 '"newText"' "$pstc" lsp
check 'lsp runs nothing of what it reads' 1 '' test -e ran-by-lsp

# a variant that looks like a misspelled kind: warned about, with where
printf 'union E\n  note strr ;\n"ran" print cr\n' >warn.pstc
check 'a warning says where' 0 'warn.pstc:2:8: warning: `strr`' "$pstc" warn.pstc
{
    message '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"'"$doc"'","text":"union E\n  note strr ;\n"}}}'
    message '{"jsonrpc":"2.0","method":"exit"}'
} >warnin
piped warnin 'lsp: a warning' 1 '"start":{"line":1,"character":7},"end":{"line":1,"character":11}},"severity":2' "$pstc" lsp

# a project file is data: it cannot call into C
mkdir evil
printf 'c-function sys "" "system" ( str -- i32 ) "touch %s/ran-by-project" sys drop { :name "e" }\n' "$dir" >evil/project.pstc
(cd evil && check 'a project file cannot call C' 1 'only describes' "$pstc" run)
check 'and did not' 1 '' test -e ran-by-project

# a dependency edited in place is said, and is not built into a program
"$pstc" new lib3 >/dev/null
echo ': pin ( -- s ) "pinned" ;' >lib3/src/pinned.pstc
rm lib3/src/main.pstc lib3/src/greet.pstc
git -C lib3 init -q && git -C lib3 add . && git -C lib3 -c user.name=t -c user.email=t@example.invalid commit -qm x
rev=$(git -C lib3 rev-parse HEAD)
"$pstc" new holder >/dev/null
cd holder || exit 1
printf '{ :name "holder" :deps [ { :name "lib3" :git "%s/lib3" :rev "%s" } ] }\n' "$dir" "$rev" >project.pstc
printf 'use: pinned\n: main pin print cr ;\n' >src/main.pstc
"$pstc" fetch >/dev/null
check 'an unedited dependency' 0 'pinned' "$pstc" run
echo ': pin ( -- s ) "edited" ;' >deps/lib3/src/pinned.pstc
check 'an edited dependency is said' 0 'has been edited' "$pstc" run
check 'and is not built in' 1 'has been edited' "$pstc" build
cd ..

# projects that use one another share no module twice
mkdir -p ring/a/src ring/b/src
echo '{ :name "a" :deps [ { :name "b" :path "../b" } ] }' >ring/a/project.pstc
echo '{ :name "b" :deps [ { :name "a" :path "../a" } ] }' >ring/b/project.pstc
printf 'use: other\n: main other print cr ;\n' >ring/a/src/main.pstc
echo ': other ( -- s ) "from b" ;' >ring/b/src/other.pstc
(cd ring/a && check 'projects that use one another' 0 'modules checked' "$pstc" check)

# a vocabulary written in Zig: checked, run, and packed into a program that needs no Zig
"$pstc" new native >/dev/null
cd native || exit 1
printf 'pub fn treble(x: i64) i64 {\n    return x * 3;\n}\n' >src/trio.zig
printf 'use: trio\n: main ( -- ) 14 treble . cr ;\n' >src/main.pstc
check 'a Zig vocabulary is checked' 0 '3 modules checked' "$pstc" check
check 'and runs' 0 42 "$pstc" run
check 'and is built in' 0 'built' "$pstc" build
check 'and the program needs no Zig' 0 42 env -i ./build/native
printf ': treble ( num -- num ) 3 * ;\nto-zig!: treble\n: main ( -- ) 14 treble . cr ;\n' >src/main.pstc
check 'a translated word is built in' 0 'built' "$pstc" build
check 'and that program needs no Zig' 0 42 env -i ./build/native
printf 'use: trio\n: main ( -- ) 14 treble . cr ;\n' >src/main.pstc
printf 'pub fn treble(x: i64) i64 { return x * ; }\n' >src/trio.zig
check 'a Zig mistake is shown' 1 'zig could not build' "$pstc" run
cd ..

exit $failed
