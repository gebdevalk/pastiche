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
| `dup` `drop` `swap` `pick` `>r` `call` `curry`, the blocks | the base the rest is built on |
| files, time, `read-line`, `exit` | system calls |
| `tasks` | swapping stacks |
| `types`, `pure`, `help` | reading compiled words and listing them |
| `struct:` `union:` | a primitive that makes a type |
| `match` | a jump to another place in the body |

The blocks (`if`, `cond`, `while`, `for`) are compiled into jumps, which only the compiler
can make.

## Readability

It goes both ways. `gcd` is better in Pastiche:

```forth
: gcd* ( a b -- g )  dup 0 = if drop abs else swap over mod gcd* end ;
```

`split` was the worst case. When this trial was first made a quotation could not see the
locals around it, and it took layers of `curry` to hand them in; that version was also 30 times
slower than Zig. With loops that are part of the word, it is about as readable as its 12 lines
of Zig:

```forth
:: split* ( s sep -- v )
    [ ] to out   0 to start
    0  s length sep length - 1+  for i =>
        i start >=  s i sep length substr sep =  and
        if
            out  s start  i start -  substr  add to out
            i sep length + to start
        end
    end
    out  s start  s length start -  substr  add ;
```

The times above were measured with the trial code as first written; it has been rewritten
since, for the language as it now is.

## What else would change

- **Type checking gets weaker.** The checker has a signature for each Zig word. It infers
  `join*` as `( a b -- c )` and `sort*` as `( a -- a )`, where it knows `vec` and `str` for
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
: not* ( ? -- ? )  if false else true end ;
: gcd* ( a b -- g )  dup 0 = if drop abs else swap over mod gcd* end ;
:: lcm* ( a b -- l )  a b gcd* to g  a b * abs  g  g 0 = if drop else / end ;
: catch* ( x quot -- x' )
    over type-of dup :error =
    if drop call else :ok = if 2drop else drop end end ;

: blank? ( c -- ? )  dup " " = over "\t" = or swap "\n" = or ;
: trim-left ( s -- s )
    dup length 0 > if dup 0 1 substr blank? else false end
    if 1 over length 1- substr trim-left end ;
: trim-right ( s -- s )
    dup length 0 > if dup dup length 1- 1 substr blank? else false end
    if 0 over length 1- substr trim-right end ;
: trim* ( s -- s )  trim-left trim-right ;

:: join* ( v sep -- s )
    "" to out
    0 v length for i =>
        i 0 > if out sep concat to out end
        out v i get concat to out
    end
    out ;

:: split* ( s sep -- v )
    [ ] to out   0 to start
    0  s length sep length - 1+  for i =>
        i start >=  s i sep length substr sep =  and
        if
            out  s start  i start -  substr  add to out
            i sep length + to start
        end
    end
    out  s start  s length start -  substr  add ;

:: slice ( v lo hi -- w )
    [ ] to w
    lo hi for i => w v i get add to w end
    w ;
:: merge* ( a b -- c )
    [ ] to out   0 to i   0 to j
    while i a length <  j b length <  and =>
        b j get  a i get  <
        if
            out b j get add to out   j 1+ to j
        else
            out a i get add to out   i 1+ to i
        end
    end
    out  a i a length slice concat  b j b length slice concat ;
: sort* ( v -- v )
    dup length 2 < not if
        dup 0 over length 2 / slice sort*  swap dup length 2 / over length slice sort*  merge*
    end ;
```
