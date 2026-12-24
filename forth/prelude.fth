\ Prelude: everything that can be written in the language itself.
\ The Zig kernel only provides what cannot be: the core stack words, `if`,
\ `times`, `while`, arithmetic, `<` and `=`, and the data types' primitives.

\ Stack words built from the kernel's dup drop swap over >r r>
: rot   ( a b c -- b c a )  >r swap r> swap ;

\ Comparisons all derive from `<`, `=` and `not`
: >   ( a b -- ? )  swap < ;
\ a and b differ
: <>  ( a b -- ? )  = not ;
\ a is not greater than b
: <=  ( a b -- ? )  > not ;
\ a is not less than b
: >=  ( a b -- ? )  < not ;

\ remove the second item
: nip   swap drop ;
\ copy the top item below the second
: tuck  swap over ;
\ copy the top two
: 2dup  over over ;
\ remove the top two
: 2drop drop drop ;
\ remove the top three
: 3drop drop drop drop ;

\ Factor-style dataflow combinators
: dip   ( x quot -- x )         swap >r call r> ;
\ run quot on x, then put x back on top
: keep  ( x quot -- x )         over >r call r> ;
\ apply p and then q to the same x
: bi    ( x p q -- px qx )  '( keep ) dip call ;
\ apply p, q and r to the same x
: tri   ( x p q r -- ... )      '( '( keep ) dip keep ) dip call ;

\ Conditionals are quotation based
: when    ( cond quot -- )  swap '( call ) '( drop ) if ;
\ run quot when cond is false
: unless  ( cond quot -- )  swap '( drop ) '( call ) if ;

\ one more
: 1+ 1 + ;
\ one less
: 1- 1 - ;
\ change the sign
: negate 0 swap - ;
\ x is zero
: 0= 0 = ;
\ the value without its sign
: abs dup 0 < '( negate ) when ;
\ the larger of two
: max 2dup > '( drop ) '( nip ) if ;
\ the smaller of two
: min 2dup < '( drop ) '( nip ) if ;

\ Boxes are the mutable cells. `variable` makes a word that pushes its box,
\ and `@` `!` `+!` read and write it. Boxes are shared by reference, so they
\ are also how a quotation mutates state it closes over.
: @    ( box -- x )     unbox ;
\ store x in a box
: !    ( x box -- )     set-box ;
\ add n to what a box holds
: +!   ( n box -- )     swap over @ + swap ! ;
\ print what a box holds
: ?    ( box -- )       @ . ;

\ `parse-name` reads the next token and `define` makes a word from a name and
\ a quotation, so a defining word is a few lines of the language.
: constant  ( n "name" -- )  parse-name swap '( ) curry define ;
\ `variable name`: a box called name, holding 0
: variable  ( "name" -- )    parse-name 0 <box> '( ) curry define ;

\ Sequence combinators. A quotation sees only the stack and its own locals, so
\ state is handed to it with `curry` (which pushes the value before the body
\ runs) and picked up again with a header (`'( a b | ... )` is `'( :> b :> a ... )`). The loop index lives in a box.

\ run quot on every item
:: each  ( arr quot -- )
    0 <box> :> i
    arr length
    arr quot i '( arr quot i |
        arr i unbox nth  quot call  i unbox 1 + i set-box ) curry curry curry
    times ;

\ Vectors never change, so what builds one keeps the latest in a box.

\ a new vector of quot applied to each item
:: map  ( vec quot -- vec' )
    [ ] <box> :> out
    vec  quot out '( quot out |  quot call  out unbox swap conj  out set-box ) curry curry  each
    out unbox ;

\ the items for which quot leaves true
:: filter  ( vec quot -- vec' )
    [ ] <box> :> out
    vec  quot out '( x quot out |
        x quot call  out x '( o y | o unbox y conj o set-box ) curry curry  when ) curry curry  each
    out unbox ;

\ combine the items, starting from init
:: fold  ( arr init quot -- acc )
    init <box> :> acc
    arr  acc quot '( x acc quot |  acc unbox x quot call  acc set-box ) curry curry  each
    acc unbox ;

\ a, then the items of b
: append  ( a b -- c )    swap '( conj ) fold ;

\ run quot ( value key -- ) for every entry of a map
:: each-pair  ( m quot -- )
    m keys  m quot '( k m quot |  k  m k at drop  quot call ) curry curry  each ;

\ Collections
: key?    ( map key -- ? )         at nip ;
\ the value under key, or default
: at-or   ( map key default -- v ) >r at r> swap '( drop ) '( nip ) if ;
\ the first item
: first   ( arr -- x )             0 nth ;
\ the last item
: last    ( arr -- x )             dup length 1 - nth ;
\ the lines of a text; a last newline ends the last line and starts no other
: lines ( str -- vec )  "\n" split dup last "" = '( pop-last drop ) when ;
\ an empty map
: <map>  ( -- map )  { } ;
\ the values, in the order of `keys`
: values ( map -- vec )  dup keys swap '( swap over swap at drop nip ) curry map ;
\ s begins with prefix
: starts-with? ( s prefix -- ? )
    over length over length <
    '( 2drop false )  '( dup length >r swap 0 r> substr = )  if ;
\ is it an error, `error.name`
: error?  ( x -- ? )  type-of :Error = ;

\ the items added up
: sum     ( arr -- n )             0 '( + ) fold ;
\ the numbers 0 to n-1
:: iota   ( n -- vec )
    [ ] <box> :> out
    n 0  out '( out |  out unbox i conj  out set-box ) curry  loop
    out unbox ;

\ rounding: `floor` towards minus infinity, `nearest` to the closest whole number
: floor-mod ( a b -- r )  dup >r mod r@ + r> mod ;
\ the nearest whole number
: nearest   ( x -- n )  1 2 ratio + floor ;

: chars-at  ( s c -- arr )                  \ where the character c is in s
    >r dup length iota swap r> '( i s c | s i 1 substr c = ) curry curry filter ;
\ a when the flag is true, else b
: pick-one  ( ? a b -- a|b )   rot '( drop ) '( nip ) if ;
