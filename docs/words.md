# Words

Written by `docs/gen-words.py` from what `help` says.

## Words

| Word | Takes and leaves | |
|---|---|---|
| `!` | `( x box -- )` | store x in a box; boxes are shared, so a quotation can change one |
| `#{` | `( -- )` | start a set: #{ 60 64 67 } |
| `'(` | `( -- quot )` | start a quotation; it reads the locals around it, but cannot set them |
| `'[` | `( -- arr )` | start a data list, read as written |
| `(` | `( -- )` | start a list, `( 1 2 3 )`; with a `--` in it, `( a -- b )`, a comment |
| `)` | `( -- )` | end a quotation or a list |
| `*` | `( a b -- product )` | multiply |
| `+` | `( a b -- sum )` | add |
| `+for` | `( start limit step -- )` | `for` by a step, not 0; a negative one counts down |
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
| `:` | `( -- )` | `: name ... ;` defines a word; `: name a b => ... ;` names its inputs |
| `;` | `( -- )` | end a definition |
| `<` | `( a b -- ? )` | a is less than b |
| `<=` | `( a a -- bool )` | a is not greater than b |
| `<>` | `( a b -- bool )` | a and b differ |
| `<box>` | `( x -- box )` | a place for a value that changes |
| `<map>` | `( -- Map )` | an empty map |
| `<private` | `( -- )` | the words defined up to `private>` are private |
| `<set>` | `( -- Set )` | the empty set |
| `=` | `( a b -- ? )` | equal in value |
| `>` | `( a a -- bool )` | Comparisons all derive from `<`, `=` and `not` |
| `>=` | `( a a -- bool )` | a is not less than b |
| `>array` | `( vec -- array )` | `v >array u8` |
| `>kw` | `( str -- kw )` | a string as a keyword |
| `>list` | `( vec -- list )` | the same items as a list; `>vec` goes back |
| `>map` | `( vec -- map )` | keys and values in turn |
| `>set` | `( vec -- set )` | the items, each once |
| `>sorted-map` | `( map -- map' )` | the same entries, in the order of their keys |
| `>sorted-set` | `( vec -- set )` | the items of a vector or set, each once, in order |
| `>str` | `( x -- s )` | as `.` would print it |
| `>vec` | `( array -- vec )` | the items of an array, buffer or list |
| `@` | `( box -- x )` | what a box holds; `0 <box> constant name` makes one with a name |
| `[` | `( -- )` | start a vector: [ 1 2 3 ] |
| `\` | `( -- )` | a comment to the end of the line |
| `]` | `( -- )` | end a vector |
| `abs` |  | the value without its sign |
| `add` | `( coll x -- coll' )` | a vector with x at the end, a list with x at the front, or a set with x in it |
| `after` | `( coll key -- coll' )` | of a sorted map or set, what is later than key |
| `all?` | `( [a] '(a -- bool)` | is quot true of every item |
| `and` | `( a b -- c )` | both |
| `any?` | `( [a] '(a -- bool)` | is quot true of some item |
| `append` |  | `add`: x at the end of a vector, at the front of a list, or in a set |
| `append-file` | `( text path -- ok\|error )` | add to the end of a file |
| `apropos` | `( -- )` | `apropos text` lists words whose name or description holds text |
| `args` | `( -- vec )` | what the program was given on its command line |
| `array*` | `( a x -- b )` | every item times x |
| `array+` | `( a b -- c )` | two arrays added item by item |
| `assert` | `( ? -- )` | fail unless true |
| `assert=` | `( got expected -- )` | fail, showing both, unless they are equal |
| `assoc` | `( coll key x -- new )` | an item of a vector or array, a key of a map or a field of a struct, replaced |
| `at-or` | `( map key default -- v )` | the value under key, or default |
| `auto-zig` | `( flag -- )` | look for busy words and translate them to Zig behind, or stop doing so |
| `break` | `( -- )` | `break name` stops before every call of that word |
| `browse` | `( dir -- path )` | pick a file in a window, or nil (needs zig build -Dgui) |
| `buffer` | `( n -- buf )` | `64 buffer f32`: n zeros that can be changed |
| `bye` | `( -- )` | leave |
| `c-call` | `( ... n -- x )` | call the C function a word was declared for |
| `c-function` | `( -- )` | `c-function name "lib.so" "symbol" ( i32 -- f64 )` makes a word that calls C |
| `call` | `( quot -- )` | run a quotation |
| `catch` | `( x quot -- x' )` | if x is an error, quot ( err -- value ) gives a value for it |
| `chars-at` | `( str str -- [num] )` | where the character c is in s |
| `clock-start` | `( -- )` | now is time 0 for `sleep-until` |
| `close:` | `( -- )` | `close: name` lets no word of a vocabulary be added or changed |
| `compile-literal` | `( x -- )` | append a push of x to the body being compiled |
| `compile-word` | `( word -- )` | append a call to the body being compiled |
| `concat` | `( a b -- c )` | two strings, vectors, lists, arrays, maps or sets joined; sorted, or a list, if a is |
| `cond` | `( -- )` | `cond \| test ? ... \| test ? ... \| _ ... end`: the first true test |
| `constant` | `( any "name" -- )` | Boxes are the mutable cells. `0 <box> constant name` makes a named one, and `@` `!` read and write it. Boxes are shared by reference, so they are also how a quotation mutates state it closes over. `parse-name` reads the next token and `define` makes a word from a name and a quotation, so a defining word is a few lines of the language. |
| `cr` | `( -- )` | new line |
| `curry` | `( x quot -- quot' )` | quot' pushes x, then runs quot |
| `cycle` | `( [a] -- [a] )` | the items of coll over and over, without end |
| `date-time` | `( -- map )` | now: :year :month :day :hour :minute :second :weekday |
| `debug` | `( quot -- )` | run it a step at a time: enter steps, n goes over, c goes on, q stops |
| `define` | `( name quot -- )` | create or redefine a word at run time |
| `delete-file` | `( path -- ok )` | remove a file |
| `denominator` | `( n -- int )` | the lower part of a fraction |
| `depth` | `( -- n )` | how many items are on the stack |
| `deq` | `( vec -- vec' x )` | dequeue: the vector without its first item, and that item |
| `difference` | `( a b -- set )` | in a and not in b |
| `drop` | `( x -- )` | remove the top item |
| `dup` | `( x -- x x )` | copy the top item |
| `each` | `( [a] '(a --)` | run quot on every item |
| `each-pair` | `( {k v} '(k v --)` | run quot ( key value -- ) for every entry of a map |
| `edit` | `( -- )` | `edit name` opens it in $VISUAL or $EDITOR and loads what you save |
| `emit` | `( n -- )` | print the character with code n |
| `empty?` | `( coll -- ? )` | is there nothing in it |
| `enq` |  | the queue word for `add`; `deq` takes from the front |
| `env` | `( name -- str )` | an environment variable, or nil |
| `error?` | `( any -- bool )` | is it an error, `error.name` |
| `exact` | `( x -- x' )` | a decimal as the fraction it stands for (0.9 is 9/10) |
| `exists?` | `( path -- ? )` | is there a file or folder of this name |
| `exit` | `( n -- )` | end the program with status n |
| `fail` | `( msg -- )` | stop with an error |
| `false` | `( -- ? )` | falsehood |
| `field` | `( struct key -- x )` | a field of a struct |
| `fill!` | `( buf x -- )` | make every item x |
| `filter` | `( [a] '(a -- bool)` | the items for which quot leaves true |
| `find` | `( [a] '(a -- bool)` | the first item that quot says true of, or nil |
| `find-index` | `( [a] '(a -- bool)` | where the first item that quot says true of is, or -1 |
| `first` | `( [a] -- a )` | Collections the first item |
| `fixed` | `( n places -- s )` | a number with that many decimals |
| `floor` | `( x -- n )` | the whole number not above x |
| `floor-mod` | `( num num -- num )` | rounding: `floor` towards minus infinity, `nearest` to the closest whole number |
| `fold` | `( [a] b '(b a -- b)` | combine the items, starting from init |
| `for` | `( start limit -- )` | `0 3 for i => ... end`: i from start up to, not including, limit |
| `freeze` | `( buf -- array )` | a copy that cannot |
| `from` | `( coll key -- coll' )` | of a sorted map or set, what is at key or later |
| `gc` | `( -- )` | free what nothing can reach any more |
| `gcd` | `( a b -- g )` | greatest common divisor |
| `get` | `( coll key -- x )` | at a position (below 0 from the end), under a key or in a field; an error if nothing |
| `has?` | `( coll x -- ? )` | a member of a vector, set or array, a key of a map, a part of a string |
| `help` | `( -- )` | `help name` shows what a word does |
| `highest` | `( coll -- key )` | the last key of a sorted map, or member of a sorted set |
| `ident?` | `( str -- ? )` | a name: a letter, then letters, digits and _ |
| `if` | `( flag -- )` | `if ... end` or `if ... \| ... end` |
| `if'` | `( flag -- )` | `flag if' '(yes) '(no)`: `if` with quotations, or names of them |
| `immediate` | `( -- )` | make the word just defined run while compiling |
| `in:` | `( -- )` | `in: name` puts new words there |
| `index` | `( coll x -- key )` | the index or a key of x, or where it starts in a string; nil if absent |
| `index-of` | `( coll x -- i )` | where x is in a string or vector, or -1 |
| `intersect` | `( a b -- set )` | in both |
| `iota` | `( num -- [num] )` | the numbers 0 to n-1 |
| `is` | `( x -- ? )` | `x is Map`: whether x is of that type, or fits it: `200 is u7` |
| `is-type?` | `( x kw -- ? )` | what `is name` runs |
| `iterate` | `( a '(a -- a)` | x, then quot applied to x, then quot applied to that, without end |
| `join` | `( vec sep -- str )` | the strings with sep between them |
| `keys` | `( map -- vec )` | the keys, in no particular order |
| `kw>str` | `( kw -- str )` | a keyword as a string |
| `last` | `( [a] -- a )` | the last item |
| `lazy-seq` | `( '( -- coll ) -- seq )` | a sequence the quotation gives when it is first asked for an item; or a collection as such a sequence |
| `lcm` | `( a b -- l )` | least common multiple |
| `len` |  | `length` |
| `length` | `( seq -- n )` | items in any collection, or bytes in a string |
| `lines` | `( str -- [str] )` | the lines of a text; a last newline ends the last line and starts no other |
| `list-dir` | `( path -- vec )` | the names in a folder, sorted |
| `load` | `( path -- )` | run a source file, found from the file that loads it |
| `loop` | `( -- )` | `loop i 0 \| test ? \| step \| body end`: the step leaves the next value of each name |
| `lower` | `( s -- s' )` | in small letters (ASCII) |
| `lowest` | `( coll -- key )` | the first key of a sorted map, or member of a sorted set |
| `make-dir` | `( path -- ok )` | make a folder, and those above it |
| `map` | `( [a] '(a -- b)` | a new vector of quot applied to each item |
| `mark` | `( -- )` | start collecting values |
| `mark>array` | `( x ... kind -- array )` | what `#u8[ ... ]` runs |
| `mark>buffer` | `( x ... kind -- buf )` | what `*u8[ ... ]` runs |
| `mark>list` | `( ... -- list )` | what was pushed since the mark |
| `mark>map` | `( k v ... -- map )` | keys and values since the mark |
| `mark>one` | `( x -- x )` | check that a named field was given one value |
| `mark>set` | `( x ... -- set )` | the values since the mark |
| `mark>sorted-map` | `( k v ... -- map )` | the keys and values since the mark, sorted by key |
| `mark>sorted-set` | `( x ... -- set )` | the values since the mark, sorted |
| `mark>struct` | `( ... of -- struct )` | the fields since the mark |
| `mark>vec` | `( ... -- vec )` | what was pushed since the mark |
| `match` | `( union -- ... )` | `match \| :a ? ... \| :b x ? ... \| _ ... end`: run the arm for the variant |
| `max` |  | the larger of two |
| `mem` | `( -- n )` | bytes in use |
| `members` | `( set -- vec )` | in no particular order, but those of a sorted set in theirs |
| `merge` | `( {k v} {k v} -- {k v} )` | one map with the entries of both; b wins where both have a key |
| `min` |  | the smaller of two |
| `mod` | `( a b -- r )` | remainder of whole numbers |
| `nearest` | `( num -- num )` | the nearest whole number |
| `negate` |  | change the sign |
| `new-buffer` | `( n kind -- buf )` | what `buffer kind` runs |
| `nil` | `( -- nil )` | no value |
| `nip` |  | remove the second item |
| `not` | `( a -- b )` | the opposite |
| `numerator` | `( n -- int )` | the upper part of a fraction |
| `ok` | `( -- ok )` | done, with nothing to give; `try` and `catch` drop it |
| `or` | `( a b -- c )` | either |
| `over` | `( a b -- a b a )` | copy the second item to the top |
| `pad-left` | `( s width -- s' )` | spaces before, up to width characters |
| `pad-right` | `( s width -- s' )` | spaces after, up to width characters |
| `parent` | `( -- id )` | the thread that started this one |
| `parse-name` | `( -- name )` | read the next token from the input |
| `peek` | `( [a] -- a )` | the item `pop` would take: the last of a vector, the first of a list |
| `peek-name` | `( -- name )` | the next token, left in the input |
| `pick` | `( n -- x )` | copy the item n below the top: 0 pick is dup |
| `pick-one` | `( bool a a -- a )` | a when the flag is true, else b |
| `poll` | `( -- x ? )` | a message if there is one |
| `pop` | `( vec -- vec' x )` | a vector without its last item, or a list without its first, and that item |
| `postpone` | `( -- )` | `postpone name`: when this word runs, it compiles name |
| `print` | `( x -- )` | print |
| `private` | `( -- )` | `use:` does not export the word just defined |
| `private>` | `( -- )` | end of a private section |
| `profile` | `( quot -- )` | run it, then print the calls and time of each word |
| `pure` | `( -- )` | check that the word just defined has no effect |
| `push` |  | the stack word for `add`; `pop` takes it off again |
| `random` | `( -- r )` | a fraction in [0, 1) |
| `ratio` | `( n d -- n/d )` | the exact fraction |
| `read-file` | `( path -- text )` | a whole file, or an error such as error.file-not-found |
| `read-line` | `( -- line )` | a line of input, or error.end-of-input |
| `receive` | `( -- x )` | the next message, waiting for it |
| `refer` | `( -- )` | `refer name as k` allows k/word |
| `rem` | `( coll key -- coll' )` | without the item at an index, a map's key or a set's member |
| `remove` | `( coll x -- coll' )` | without a set's member, a map's key, or a vector's items equal to x |
| `repeat` | `( a -- [a] )` | x over and over, without end |
| `replace` | `( s old new -- s' )` | every old part replaced by new |
| `require` | `( path -- )` | `load` a file the first time only |
| `reverse` | `( [a] -- [a] )` | the items in the opposite order |
| `rot` | `( a b c -- b c a )` | Stack words built from the kernel's dup drop swap over |
| `run-program` | `( vec -- map )` | run a program and arguments: :out :err :status |
| `run-tasks` | `( -- )` | run the spawned tasks until each has come to its end |
| `save` | `( -- )` | `save "file"` writes what has been defined to a file |
| `see` | `( -- )` | `see name` shows the source of a word, `see Name` of a type |
| `see-zig:` | `( -- )` | `see-zig: name` prints the Zig a word was translated into |
| `seed` | `( n -- )` | the same n gives the same random numbers |
| `self` | `( -- id )` | this thread; the first is 0 |
| `send` | `( id x -- )` | put a copy of x in that thread's mailbox |
| `set` | `( coll x key -- coll' )` | x at an index, key or field; a buffer is changed and left |
| `set!` | `( buf i x -- )` | change one item |
| `skip` | `( seq n -- seq' )` | a vector or array without its first n, without copying |
| `skip-while` | `( [a] '(a -- bool)` | the items from the first that quot does not say true of |
| `sleep` | `( ms -- )` | wait; in a task only the task waits |
| `sleep-until` | `( ms -- )` | wait until ms after `clock-start`, without drifting |
| `sort` | `( vec -- sorted )` | in the order of `<` |
| `sort-by` | `( vec keys -- vec' )` | the items in the order of their keys; equal keys keep their order |
| `spawn` | `( quot -- )` | a new task that will run quot, with stacks of its own |
| `split` | `( str sep -- vec )` | the parts between each sep |
| `starts-with?` | `( str str -- bool )` | s begins with prefix |
| `str-loose` | `( s -- s' )` | lower case without - _ or spaces, to compare names loosely |
| `str>int` | `( s -- n )` | read a whole number |
| `str>num` | `( s -- n )` | a number as written in a program, 42 -0.7 3/4, or error.invalid-number |
| `struct` | `( -- )` | `struct Name field kind ... ;` declares a struct and `.field` words |
| `subset?` | `( a b -- ? )` | whether every member of a is in b |
| `substr` | `( s start len -- sub )` | part of a string |
| `sum` | `( [num] -- num )` | the items added up |
| `swap` | `( a b -- b a )` | exchange the top two |
| `tail` | `( vec -- vec' )` | all but the first item; empty stays empty |
| `take` | `( [a] num -- [a] )` | the first n items, or all there are |
| `take-while` | `( [a] '(a -- bool)` | the first items, as long as quot says true of them |
| `thaw` | `( array -- buf )` | a copy that can be changed |
| `thread` | `( quot -- id )` | run quot in a thread with a copy of what it needs |
| `time` | `( quot -- )` | run it, then print how long it took |
| `to` | `( x -- )` | `x to name` sets a local, making it the first time |
| `to-array` | `( vec kind -- array )` | what `>array kind` runs |
| `to-zig!:` | `( -- )` | `to-zig!: name` is `to-zig:` for a word it would leave be as too slow |
| `to-zig:` | `( -- )` | `to-zig: name` translates a word to Zig and runs it as that (a trial) |
| `top-index` | `( coll -- i )` | the index of the item `pop` would take: the last, or the first of a list |
| `tostackspeak` | `( -- )` | `tostackspeak name` writes a word that uses locals in stack words only |
| `trim` | `( str -- str )` | without blanks at either end |
| `true` | `( -- ? )` | truth |
| `try` | `( x -- x )` | in a definition: if x is an error, leave the word with it |
| `tuck` |  | copy the top item below the second |
| `type` | `( -- )` | `type name` shows the inferred types of what a word takes and leaves |
| `type-of` | `( x -- kw )` | :i64 :r128 :f64 :bool :str :Quot :Vec :Set :Box :Array :Buffer :Map :kw :word :nil, or a struct's name |
| `unbreak` | `( -- )` | `unbreak name` stops doing that |
| `union` | `( -- )` | `union Name variant kind bare ... ;` declares a tagged union and `Name.variant` words |
| `until` | `( coll key -- coll' )` | of a sorted map or set, what is before key |
| `unuse:` | `( -- )` | `unuse: name` stops searching it |
| `update` | `( {k v} k '(v -- v)` | the map with quot applied to the value under key, which is nil if there is none |
| `upper` | `( s -- s' )` | in capitals (ASCII) |
| `use:` | `( -- )` | `use: name` searches a vocabulary's words |
| `values` | `( {k v} -- [v] )` | the values, in the order of `keys` |
| `variant` | `( x of -- union )` | what a `Name.variant` word runs |
| `vocabs` | `( -- )` | print the search order |
| `wait` | `( id -- )` | wait until a thread has ended |
| `when'` | `( flag -- )` | `flag when' '(body)`: run it when the flag is true |
| `while` | `( -- )` | `while test ? ... end`: for as long as the test leaves true |
| `while'` | `( x -- x' )` | `x while' '(test) '(step)`: the test is given a copy of x, the step x itself |
| `words` | `( -- )` | list the words in reach |
| `write-file` | `( text path -- ok\|error )` | write a file |
| `yield` | `( -- )` | in a task: let the others that are due run first |
| `zig-call` | `( ... n -- x )` | call the Zig function a word was made from |
| `zig-later:` | `( -- )` | `zig-later: name` is `to-zig:` without the wait: built behind, then used |
| `zig-wait` | `( -- )` | wait for what `zig-later:` or `auto-zig` is building |
| `zig-words` | `( -- )` | list the words that run as Zig |
| `zip` | `( [a] [b] -- [Vec] )` | pairs of the items of a and b, as long as the shorter |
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
