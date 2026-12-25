# Words

Written by `docs/gen-words.py` from what `help` says.

## Words

| Word | Takes and leaves | |
|---|---|---|
| `!` | `( x box -- )` | store x in a box |
| `#{` | `( -- )` | start a set: #{ 60 64 67 } |
| `'(` | `( -- quot )` | start a quotation; it reads the locals around it, but cannot set them |
| `'[` | `( -- arr )` | start a data list, read as written |
| `(` | `( -- )` | a comment up to `)` |
| `)` | `( -- )` | end a quotation |
| `*` | `( a b -- product )` | multiply |
| `+` | `( a b -- sum )` | add |
| `+!` | `( n box -- )` | add n to what a box holds |
| `+loop` | `( limit start step quot -- )` | loop by a step, not 0; a negative one counts down: 0 5 -1 '( i . ) +loop |
| `-` | `( a b -- diff )` | subtract |
| `.` | `( x -- )` | print, then a space |
| `.s` | `( -- )` | show the stack |
| `/` | `( a b -- q )` | divide; two whole numbers give a whole number (`7 2 /` is 3) |
| `0=` |  | x is zero |
| `1+` |  | one more |
| `1-` |  | one less |
| `2drop` |  | remove the top two |
| `2dup` |  | copy the top two |
| `3drop` |  | remove the top three |
| `:` | `( -- )` | `: name ... ;` defines a word |
| `::` | `( -- )` | `:: name ( a b -- c ) ... ;` defines a word with named inputs |
| `;` | `( -- )` | end a definition |
| `<` | `( a b -- ? )` | a is less than b |
| `<=` | `( a b -- ? )` | a is not greater than b |
| `<>` | `( a b -- ? )` | a and b differ |
| `<box>` | `( x -- box )` | a place for a value that changes |
| `<map>` | `( -- map )` | an empty map |
| `<private` | `( -- )` | the words defined up to `private>` are private |
| `<set>` | `( -- set )` | the empty set |
| `=` | `( a b -- ? )` | equal in value |
| `>` | `( a b -- ? )` | Comparisons all derive from `<`, `=` and `not` |
| `>=` | `( a b -- ? )` | a is not less than b |
| `>array` | `( vec -- array )` | `v >array u8` |
| `>kw` | `( str -- kw )` | a string as a keyword |
| `>map` | `( vec -- map )` | keys and values in turn |
| `>r` | `( x -- )` | move the top item to the return stack |
| `>set` | `( vec -- set )` | the items, each once |
| `>str` | `( x -- s )` | as `.` would print it |
| `>vec` | `( array -- vec )` | the items of an array or buffer |
| `?` | `( box -- )` | print what a box holds |
| `@` | `( box -- x )` | Boxes are the mutable cells. `variable` makes a word that pushes its box, and `@` `!` `+!` read and write it. Boxes are shared by reference, so they are also how a quotation mutates state it closes over. |
| `[` | `( -- )` | start a vector: [ 1 2 3 ] |
| `\` | `( -- )` | a comment to the end of the line |
| `]` | `( -- )` | end a vector |
| `abs` |  | the value without its sign |
| `add` | `( coll x -- coll' )` | a vector with x at the end, or a set with x in it |
| `all?` | `( vec quot -- ? )` | is quot true of every item |
| `and` | `( a b -- c )` | both |
| `any?` | `( vec quot -- ? )` | is quot true of some item |
| `append` | `( a b -- c )` | a, then the items of b |
| `append-file` | `( text path -- ok\|error )` | add to the end of a file |
| `apropos` | `( -- )` | `apropos text` lists words whose name or description holds text |
| `args` | `( -- vec )` | what the program was given on its command line |
| `array*` | `( a x -- b )` | every item times x |
| `array+` | `( a b -- c )` | two arrays added item by item |
| `assert` | `( ? -- )` | fail unless true |
| `assert=` | `( got expected -- )` | fail, showing both, unless they are equal |
| `assoc` | `( coll key x -- new )` | an item of a vector or array, a key of a map or a field of a struct, replaced |
| `at` | `( map key -- val ? )` | val is nil when the key is missing |
| `at-or` | `( map key default -- v )` | the value under key, or default |
| `bi` | `( x p q -- px qx )` | apply p and then q to the same x |
| `break` | `( -- )` | `break name` stops before every call of that word |
| `browse` | `( dir -- path )` | pick a file in a window, or nil (needs zig build -Dgui) |
| `buffer` | `( n -- buf )` | `64 buffer f32`: n zeros that can be changed |
| `bye` | `( -- )` | leave |
| `c-call` | `( ... n -- x )` | call the C function a word was declared for |
| `c-function` | `( -- )` | `c-function name "lib.so" "symbol" ( i32 -- f64 )` makes a word that calls C |
| `call` | `( quot -- )` | run a quotation |
| `catch` | `( x quot -- x' )` | if x is an error, quot ( err -- value ) gives a value for it |
| `chars-at` | `( s c -- arr )` | where the character c is in s |
| `clock-start` | `( -- )` | now is time 0 for `sleep-until` |
| `compile-literal` | `( x -- )` | append a push of x to the body being compiled |
| `compile-word` | `( word -- )` | append a call to the body being compiled |
| `concat` | `( a b -- c )` | two strings, vectors, arrays, maps or sets joined |
| `conj` | `( coll x -- coll' )` | a vector with x at the end, or a set with x in it |
| `constant` | `( n "name" -- )` | `parse-name` reads the next token and `define` makes a word from a name and a quotation, so a defining word is a few lines of the language. |
| `contains?` | `( coll x -- ? )` | whether x is in a vector or set, or a part of a string |
| `cr` | `( -- )` | new line |
| `curry` | `( x quot -- quot' )` | quot' pushes x, then runs quot |
| `date-time` | `( -- map )` | now: :year :month :day :hour :minute :second :weekday |
| `debug` | `( quot -- )` | run it a step at a time: enter steps, n goes over, c goes on, q stops |
| `define` | `( name quot -- )` | create or redefine a word at run time |
| `delete-file` | `( path -- ok )` | remove a file |
| `denominator` | `( n -- int )` | the lower part of a fraction |
| `depth` | `( -- n )` | how many items are on the stack |
| `deq` | `( vec -- vec' x )` | dequeue: the vector without its first item, and that item |
| `difference` | `( a b -- set )` | in a and not in b |
| `dip` | `( x quot -- x )` | Factor-style dataflow combinators |
| `disj` | `( set x -- set' )` | without x |
| `dissoc` | `( map key -- map' )` | a new map without the key |
| `drop` | `( x -- )` | remove the top item |
| `dup` | `( x -- x x )` | copy the top item |
| `each` | `( arr quot -- )` | run quot on every item |
| `each-pair` | `( m quot -- )` | run quot ( key value -- ) for every entry of a map |
| `edit` | `( -- )` | `edit name` opens it in $VISUAL or $EDITOR and loads what you save |
| `emit` | `( n -- )` | print the character with code n |
| `env` | `( name -- str )` | an environment variable, or nil |
| `error?` | `( x -- ? )` | is it an error, `error.name` |
| `exact` | `( x -- x' )` | a decimal as the fraction it stands for (0.9 is 9/10) |
| `exists?` | `( path -- ? )` | is there a file or folder of this name |
| `exit` | `( n -- )` | end the program with status n |
| `fail` | `( msg -- )` | stop with an error |
| `false` | `( -- ? )` | falsehood |
| `field` | `( struct key -- x )` | a field of a struct |
| `fill!` | `( buf x -- )` | make every item x |
| `filter` | `( vec quot -- vec' )` | the items for which quot leaves true |
| `find` | `( vec quot -- x )` | the first item that quot says true of, or nil |
| `find-index` | `( vec quot -- i )` | where the first item that quot says true of is, or -1 |
| `first` | `( arr -- x )` | the first item |
| `fixed` | `( n places -- s )` | a number with that many decimals |
| `floor` | `( x -- n )` | the whole number not above x |
| `floor-mod` | `( a b -- r )` | rounding: `floor` towards minus infinity, `nearest` to the closest whole number |
| `fold` | `( arr init quot -- acc )` | combine the items, starting from init |
| `freeze` | `( buf -- array )` | a copy that cannot |
| `gc` | `( -- )` | free what nothing can reach any more |
| `gcd` | `( a b -- g )` | greatest common divisor |
| `get` | `( coll key -- x )` | at a position, under a key or in a field; an error if nothing |
| `has?` | `( coll x -- ? )` | a member of a vector, set or array, a key of a map, a part of a string |
| `help` | `( -- )` | `help name` shows what a word does |
| `i` | `( -- n )` | the index of the loop running now (loop, +loop) |
| `ident?` | `( str -- ? )` | a name: a letter, then letters, digits and _ |
| `if` | `( flag then else -- )` | run one of two quotations |
| `immediate` | `( -- )` | make the word just defined run while compiling |
| `in:` | `( -- )` | `in: name` puts new words there |
| `index-of` | `( coll x -- i )` | where x is in a string or vector, or -1 |
| `intersect` | `( a b -- set )` | in both |
| `iota` | `( n -- vec )` | the numbers 0 to n-1 |
| `is` | `( x -- ? )` | `x is Map`: whether x is of that type, or fits it: `200 is u7` |
| `is-type?` | `( x kw -- ? )` | what `is name` runs |
| `j` | `( -- n )` | the index of the loop around the one running now |
| `join` | `( vec sep -- str )` | the strings with sep between them |
| `k` | `( -- n )` | the index of the loop two around the one running now |
| `keep` | `( x quot -- x )` | run quot on x, then put x back on top |
| `key?` | `( map key -- ? )` | Collections |
| `keys` | `( map -- vec )` | the keys, in no particular order |
| `kw>str` | `( kw -- str )` | a keyword as a string |
| `last` | `( arr -- x )` | the last item |
| `lcm` | `( a b -- l )` | least common multiple |
| `length` | `( seq -- n )` | items in a string, vector, map, set, array or buffer |
| `lines` | `( str -- vec )` | the lines of a text; a last newline ends the last line and starts no other |
| `list-dir` | `( path -- vec )` | the names in a folder, sorted |
| `load` | `( path -- )` | run a source file, found from the file that loads it |
| `loop` | `( limit start quot -- )` | run quot for each number from start up to, not including, limit; i gives it: 3 0 '( i . ) loop |
| `lower` | `( s -- s' )` | in small letters (ASCII) |
| `make-dir` | `( path -- ok )` | make a folder, and those above it |
| `map` | `( vec quot -- vec' )` | a new vector of quot applied to each item |
| `mark` | `( -- )` | start collecting values |
| `mark>array` | `( x ... kind -- array )` | what `#u8[ ... ]` runs |
| `mark>buffer` | `( x ... kind -- buf )` | what `*u8[ ... ]` runs |
| `mark>map` | `( k v ... -- map )` | keys and values since the mark |
| `mark>set` | `( x ... -- set )` | the values since the mark |
| `mark>struct` | `( ... of -- struct )` | the fields since the mark |
| `mark>vec` | `( ... -- vec )` | what was pushed since the mark |
| `match` | `( union map -- ... )` | run the quotation for the variant, `:else` for the rest |
| `max` |  | the larger of two |
| `mem` | `( -- n )` | bytes in use |
| `members` | `( set -- vec )` | in no particular order; `sort` puts them in one |
| `merge` | `( a b -- map )` | one map with the entries of both; b wins where both have a key |
| `min` |  | the smaller of two |
| `mod` | `( a b -- r )` | remainder of whole numbers |
| `nearest` | `( x -- n )` | the nearest whole number |
| `negate` |  | change the sign |
| `new-buffer` | `( n kind -- buf )` | what `buffer kind` runs |
| `nil` | `( -- nil )` | no value |
| `nip` |  | remove the second item |
| `not` | `( a -- b )` | the opposite |
| `nth` | `( seq i -- x )` | the item at i, from 0 |
| `numerator` | `( n -- int )` | the upper part of a fraction |
| `ok` | `( -- ok )` | done, with nothing to give; `try` and `catch` drop it |
| `or` | `( a b -- c )` | either |
| `over` | `( a b -- a b a )` | copy the second item to the top |
| `pad-left` | `( s width -- s' )` | spaces before, up to width characters |
| `pad-right` | `( s width -- s' )` | spaces after, up to width characters |
| `parent` | `( -- id )` | the thread that started this one |
| `parse-name` | `( -- name )` | read the next token from the input |
| `peek-name` | `( -- name )` | the next token, left in the input |
| `pick` | `( n -- x )` | copy the item n below the top: 0 pick is dup |
| `pick-one` | `( ? a b -- a\|b )` | a when the flag is true, else b |
| `poll` | `( -- x ? )` | a message if there is one |
| `pop` | `( vec -- vec' x )` | a new vector without the last item, and that item |
| `postpone` | `( -- )` | `postpone name`: when this word runs, it compiles name |
| `print` | `( x -- )` | print |
| `private` | `( -- )` | `use:` does not export the word just defined |
| `private>` | `( -- )` | end of a private section |
| `profile` | `( quot -- )` | run it, then print the calls and time of each word |
| `pure` | `( -- )` | check that the word just defined has no effect |
| `r>` | `( -- x )` | take it back from the return stack |
| `r@` | `( -- x )` | copy the top of the return stack |
| `random` | `( -- r )` | a fraction in [0, 1) |
| `ratio` | `( n d -- n/d )` | the exact fraction |
| `read-file` | `( path -- text )` | a whole file, or an error such as error.file-not-found |
| `read-line` | `( -- line )` | a line of input, or error.end-of-input |
| `receive` | `( -- x )` | the next message, waiting for it |
| `refer` | `( -- )` | `refer name as k` allows k/word |
| `remove` | `( coll x -- coll' )` | without a set's member, a map's key, or a vector's items equal to x |
| `replace` | `( s old new -- s' )` | every old part replaced by new |
| `require` | `( path -- )` | `load` a file the first time only |
| `reverse` | `( vec -- vec' )` | the items in the opposite order |
| `rot` | `( a b c -- b c a )` | Stack words built from the kernel's dup drop swap over >r r> |
| `run-program` | `( vec -- map )` | run a program and arguments: :out :err :status |
| `run-tasks` | `( -- )` | run the spawned tasks until each has come to its end |
| `save` | `( -- )` | `save "file"` writes what has been defined to a file |
| `see` | `( -- )` | `see name` shows the source of a word, `see Name` of a type |
| `seed` | `( n -- )` | the same n gives the same random numbers |
| `self` | `( -- id )` | this thread; the first is 0 |
| `send` | `( id x -- )` | put a copy of x in that thread's mailbox |
| `set!` | `( buf i x -- )` | change one item |
| `set-box` | `( x box -- )` | change what it holds |
| `skip` | `( seq n -- seq' )` | a vector or array without its first n, without copying |
| `sleep` | `( ms -- )` | wait; in a task only the task waits |
| `sleep-until` | `( ms -- )` | wait until ms after `clock-start`, without drifting |
| `sort` | `( vec -- sorted )` | in the order of `<` |
| `sort-by` | `( vec keys -- vec' )` | the items in the order of their keys; equal keys keep their order |
| `spawn` | `( quot -- )` | a new task that will run quot, with stacks of its own |
| `split` | `( str sep -- vec )` | the parts between each sep |
| `starts-with?` | `( s prefix -- ? )` | s begins with prefix |
| `str-loose` | `( s -- s' )` | lower case without - _ or spaces, to compare names loosely |
| `str>int` | `( s -- n )` | read a whole number |
| `str>num` | `( s -- n )` | a number as written in a program, 42 -0.7 3/4, or error.invalid-number |
| `struct:` | `( -- )` | `struct: Name field kind ... ;` declares a struct and `.field` words |
| `subset?` | `( a b -- ? )` | whether every member of a is in b |
| `substr` | `( s start len -- sub )` | part of a string |
| `sum` | `( arr -- n )` | the items added up |
| `swap` | `( a b -- b a )` | exchange the top two |
| `tail` | `( vec -- vec' )` | all but the first item; empty stays empty |
| `take` | `( vec n -- vec' )` | the first n items, or all there are |
| `thaw` | `( array -- buf )` | a copy that can be changed |
| `thread` | `( quot -- id )` | run quot in a thread with a copy of what it needs |
| `time` | `( quot -- )` | run it, then print how long it took |
| `times` | `( n quot -- )` | run quot n times |
| `to` | `( x -- )` | `x to name` sets a local, making it the first time |
| `to-array` | `( vec kind -- array )` | what `>array kind` runs |
| `tri` | `( x p q r -- ... )` | apply p, q and r to the same x |
| `trim` | `( str -- str )` | without blanks at either end |
| `true` | `( -- ? )` | truth |
| `try` | `( x -- x )` | in a definition: if x is an error, leave the word with it |
| `tuck` |  | copy the top item below the second |
| `type` | `( -- )` | `type name` shows the inferred types of what a word takes and leaves |
| `type-of` | `( x -- kw )` | :i64 :ratio :f64 :bool :str :Quot :Vec :Set :Box :Array :Buffer :Map :kw :word :nil, or a struct's name |
| `unbox` | `( box -- x )` | what it holds |
| `unbreak` | `( -- )` | `unbreak name` stops doing that |
| `union` | `( a b -- set )` | in either |
| `union:` | `( -- )` | `union: Name variant kind bare ... ;` declares a tagged union and `Name.variant` words |
| `unless` | `( cond quot -- )` | run quot when cond is false |
| `unuse:` | `( -- )` | `unuse: name` stops searching it |
| `update` | `( map key quot -- map' )` | the map with quot applied to the value under key, which is nil if there is none |
| `upper` | `( s -- s' )` | in capitals (ASCII) |
| `use:` | `( -- )` | `use: name` searches a vocabulary's words |
| `values` | `( map -- vec )` | the values, in the order of `keys` |
| `variable` | `( "name" -- )` | `variable name`: a box called name, holding 0 |
| `variant` | `( x of -- union )` | what a `Name.variant` word runs |
| `vocabs` | `( -- )` | print the search order |
| `wait` | `( id -- )` | wait until a thread has ended |
| `when` | `( cond quot -- )` | Conditionals are quotation based |
| `while` | `( cond-quot body-quot -- )` | run the body for as long as the condition leaves true |
| `words` | `( -- )` | list the words in reach |
| `write-file` | `( text path -- ok\|error )` | write a file |
| `yield` | `( -- )` | in a task: let the others that are due run first |
| `zip` | `( a b -- vec )` | pairs of the items of a and b, as long as the shorter |
| `{` | `( -- )` | start a map, keys and values in turn: { :a 1 } |
| `}` | `( -- )` | end a map, or a struct |

## `math`

| Word | Takes and leaves | |
|---|---|---|
| `acos` | `( x -- y )` | arc cosine |
| `asin` | `( x -- y )` | arc sine |
| `atan` | `( x -- y )` | arc tangent |
| `atan2` | `( y x -- angle )` | the angle of the point x,y |
| `cbrt` | `( x -- root )` | cube root |
| `ceiling` | `( x -- n )` | the whole number not below x |
| `cos` | `( x -- y )` | cosine, in radians |
| `cosh` | `( x -- y )` | hyperbolic cosine |
| `e` | `( -- x )` | 2.71828... |
| `exp` | `( x -- y )` | e to the x |
| `gamma` | `( x -- y )` | the gamma function |
| `hypot` | `( a b -- c )` | the long side of a right triangle |
| `ln` | `( x -- y )` | natural logarithm |
| `log-base` | `( x base -- y )` | logarithm to any base |
| `log10` | `( x -- y )` | logarithm to base 10 |
| `log2` | `( x -- y )` | logarithm to base 2 |
| `pi` | `( -- x )` | 3.14159... |
| `pow` | `( x n -- x^n )` | power, exact for a whole exponent |
| `sin` | `( x -- y )` | sine, in radians |
| `sinh` | `( x -- y )` | hyperbolic sine |
| `sqrt` | `( x -- root )` | square root, exact for a square |
| `tan` | `( x -- y )` | tangent, in radians |
| `tanh` | `( x -- y )` | hyperbolic tangent |
| `tau` | `( -- x )` | two pi |
| `trunc` | `( x -- n )` | x without its fraction |
