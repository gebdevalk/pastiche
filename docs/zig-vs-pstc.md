# Which Zig could be written in Pastiche?

A trial, not a change: the candidates were written in `.pstc` under names ending in `*`
(listed at the end), checked against the Zig words on a few inputs, and timed. Nothing in the
interpreter was altered.

## Short answer

Little is worth moving. The words that move at small cost are a handful of one-liners. The
words with real code in them become 6 to 100 times slower, and several lose type checking. All the candidates together are about 80 lines of Zig out of about 5,900.

## Measured

Time for one call, ReleaseFast, best of 5, with the empty loop subtracted. The smallest
figures are within a few nanoseconds of noise.

| Word | Input | Zig | Pastiche | Slower by |
|---|---|---|---|---|
| `over` | | 17 ns | 25 ns | 1.5x |
| `r@` | | 21 ns | 36 ns | 1.7x |
| `not` | a boolean | 12 ns | 28 ns | 2.3x |
| `join` | 10 short strings | 174 ns | 1.0 us | 6x |
| `catch` | a value that is no error | 11 ns | 82 ns | 8x |
| `gcd` | 1071 462 | 21 ns | 238 ns | 11x |
| `lcm` | 1071 462 | 23 ns | 375 ns | 17x |
| `split` | 10 parts | 792 ns | 14 us | 17x |
| `trim` | 8 blanks | 41 ns | 1.9 us | 47x |
| `trim` | 400 blanks | 1.2 us | 78 us | 64x |
| `sort` | 1000 numbers | 0.14 ms | 13.9 ms | 98x |

`cr` (`10 emit`) was not timed: printing dwarfs the call.

## Three groups

### 1. Could move: small cost, as clear or clearer

| Word | In Pastiche | Catch |
|---|---|---|
| `over` | `1 pick` | used everywhere, so 1.5x is felt |
| `r@` | `r> dup >r` | |
| `cr` | `10 emit` | |
| `ceiling` (math) | `negate floor negate` | not timed |
| `trunc` (math) | floor or ceiling by sign | not timed |
| `pi` `tau` `e` | constants | `e` and `pi` lose nothing if written in full |

### 2. Can move, at a price

`gcd` `lcm` `not` `catch` `trim` `join` `split` `sort` `sort-by` `>map` `ident?`
`str-loose`. (`sort-by`, `>map`, `ident?` and `str-loose` were not written or timed.)

### 3. Cannot move as the language stands

| Zig | Needs what Pastiche lacks |
|---|---|
| `vm`, `lexer`, `heap` | it is the machine |
| `pvec`, `pmap`, `rational`, strings | raw memory and bits |
| `dup` `drop` `swap` `pick` `>r` `if` `call` `curry` | the base the rest is built on |
| files, time, `read-line`, `exit` | system calls |
| `tasks` | swapping stacks |
| `types`, `pure`, `help` | reading compiled words and listing them |
| `struct:` `union:` | a primitive that makes a type |
| `match` | a primitive that gives a value's variant name |

`times`, `while` and `loop` could be written as words that call themselves, but `i`, `j`, `k`
and task interruption depend on the loop frames.

## Readability

It goes both ways. `gcd` is better in Pastiche:

```forth
: gcd* ( a b -- g )  dup 0 = '( drop abs ) '( swap over mod gcd* ) if ;
```

`split` was the worst case. When this trial was first made a quotation could not see the
locals around it, and it took layers of `curry` to hand them in; that version was also 30 times
slower than Zig. Quotations now read the locals around them, and it is about as readable as its
12 lines of Zig:

```forth
:: split* ( s sep -- v )
    [ ] <box> to out   0 <box> to start
    s length sep length - 1+  0
    '( i start @ >=  s i sep length substr sep =  and
       '( out @  s start @  i start @ -  substr  conj out !
          i sep length + start ! ) when )
    loop
    out @  s start @ s length start @ - substr  conj ;
```

`merge` and `join*` in the trial code below were written before that and still use `curry`.

## What else would change

- **Type checking gets weaker.** The checker has a signature for each Zig word. It infers
  `join*` as `( a b -- c )` and `sort*` as `( a -- a )`, where it knows `:Vec` and `:Str` for
  the originals, and it cannot infer `catch*` at all. Every definition that used `catch`
  would go unchecked.
- **`pure` would refuse some.** `split` and `sort` as written build their result in a
  box, so they would need to be on the trusted list in `src/pure.zig`.
- **Behaviour differs.** `not`, `and` and `or` also work on the bits of whole numbers; the
  Pastiche `not*` takes only booleans, and the bit forms cannot reasonably be written.
- **Error messages** name the word where things went wrong, which may be a helper inside
  rather than the word you called.

## Recommendation

Keep the Zig. If the aim is more of the language in itself, `r@`, `cr`, `ceiling`, `trunc` and
the constants are harmless to move, for hardly any gain. Closures, which this trial first
recommended, are done. They do not change the speed verdict.

## The trial code

```forth
: over* ( a b -- a b a )  1 pick ;
: r@*  ( -- x )  r> dup >r ;
: cr*  ( -- )  10 emit ;
: not* ( ? -- ? )  '( false ) '( true ) if ;
: gcd* ( a b -- g )  dup 0 = '( drop abs ) '( swap over mod gcd* ) if ;
:: lcm* ( a b -- l )  a b gcd* to g  a b * abs  g  g 0 = '( drop ) '( / ) if ;
: catch* ( x quot -- x' )
    over type-of dup :Error =
    '( drop call ) '( :Ok = '( 2drop ) '( drop ) if ) if ;

: blank? ( c -- ? )  dup " " = over "\t" = or swap "\n" = or ;
: trim-left ( s -- s )
    dup length 0 > '( dup 0 1 substr blank? ) '( false ) if
    '( 1 over length 1- substr trim-left ) '( ) if ;
: trim-right ( s -- s )
    dup length 0 > '( dup dup length 1- 1 substr blank? ) '( false ) if
    '( 0 over length 1- substr trim-right ) '( ) if ;
: trim* ( s -- s )  trim-left trim-right ;

:: join-rest ( v sep -- s )
    v 0 nth  v length 1  sep v '( sep v | sep concat v i nth concat ) curry curry loop ;
: join* ( v sep -- s )  over length 0 = '( 2drop "" ) '( join-rest ) if ;

:: cut ( s start end out -- )  out @  s  start @  end  start @ -  substr  conj  out ! ;
:: split* ( s sep -- v )
    [ ] <box> to out   0 <box> to start
    s length sep length - 1+  0
    '( i start @ >=  s i sep length substr sep =  and
       '( out @  s start @  i start @ -  substr  conj out !
          i sep length + start ! ) when )
    loop
    out @  s start @ s length start @ - substr  conj ;

:: slice ( v lo hi -- w )  [ ]  hi lo  v '( v | v i nth conj ) curry  loop ;
:: take ( v i out -- )  out @  v i @ nth  conj out !  1 i +! ;
:: rest-of ( v i out -- )  out @  v i @ v length slice  append  out ! ;
:: merge ( a b -- c )
    [ ] <box> to out   0 <box> to i   0 <box> to j
    a i b j '( a i b j | i @ a length <  j @ b length <  and ) curry curry curry curry
    a i b j out '( a i b j out |
        b j @ nth  a i @ nth  <
        b j out '( take ) curry curry curry
        a i out '( take ) curry curry curry
        if ) curry curry curry curry curry
    while
    a i out rest-of   b j out rest-of
    out @ ;
: sort* ( v -- v )
    dup length 2 <
    '( )
    '( dup 0 over length 2 / slice sort*  swap dup length 2 / over length slice sort*  merge )
    if ;
```
