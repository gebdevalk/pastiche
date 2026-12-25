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

exit $failed
