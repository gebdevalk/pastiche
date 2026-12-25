# Threads in Pastiche

A thread is a second program running at the same time, usually on another core. It has its
own memory and shares nothing with the thread that started it. The two talk by sending each
other copies of values.

The examples here are run by `docs/check-tutorial.py`, so the output shown is what you get.

## Starting a thread

`thread` runs a quotation in a new thread and leaves the thread's number. `wait` waits until
that thread has ended.

```forth
"before " print
'( "inside " print ) thread wait
"after" print cr
```

```text
before inside after
```

The new thread starts with an empty stack. What it needs, it reads from the words and locals
its quotation names.

## Talking

`send ( id x )` puts a copy of `x` in the mailbox of thread `id`. `receive` takes the oldest
message and waits if there is none. Inside a thread, `parent` is the number of the thread
that started it, and `self` its own. The first thread is 0.

```forth
'( parent  receive dup *  send ) thread to worker
worker 7 send
receive . cr
worker wait
```

```text
49
```

`to` at the top level makes a name for the number, so `worker` can be used later.

`poll` does not wait. It leaves a message and `true`, or `nil` and `false`:

```forth
poll . . cr
```

```text
false nil
```

## What a thread starts with

The new thread gets a copy of every word, type, variable and value that its quotation uses,
and everything those use, as they are at that moment.

```forth
variable count  5 count !
: bump ( -- )  1 count +! ;
'( bump bump  parent count @ send ) thread to t
receive . count @ . cr
t wait
```

```text
7 5
```

The thread changed its own `count`. This one's stayed 5. The same holds the other way:
redefining a word or setting a variable after `thread` does not reach a running thread.

Locals are handed over the same way. Use `::` to name a word's inputs:

```forth
:: square-in-thread ( n -- sq )
    '( parent n n * send ) thread to t
    receive
    t wait ;
9 square-in-thread . cr
```

```text
81
```

Only what the quotation's code names is copied. A word it would find only at run time, for
instance in a file it loads itself, is not there.

## What can be sent

Numbers, booleans, strings, keywords, errors, vectors, maps, structs and tagged unions.
Quotations, words, boxes and buffers cannot: they belong to one program.

```forth
struct: Note pitch num dur num ;
'( parent #Note{ 60 1/4 } send  parent [ :a { :b "c" } ] send ) thread to t
receive .pitch . receive . cr
t wait
```

```text
60 [:a {:b "c"}]
```

```forth
0 '( 1 ) send
```

```text
type mismatch (near 'send')
```

Sending copies the whole value, so a very large one takes a moment.

## Patterns

### A worker that stays

A thread that loops over its mail, and stops when told:

```forth
:: serve ( -- )
    true <box> to on
    '( on @ ) '(
        receive to msg
        msg :stop =  '( false on ! )  '( parent msg msg * send )  if
    ) while ;
'( serve ) thread to w
w 3 send  w 4 send
receive . receive . cr
w :stop send  w wait
```

```text
9 16
```

Messages from one thread arrive in the order they were sent.

### Sharing out work

Start several, then collect the answers. They come in whatever order the threads finish, so
add them up, or send something that says which is which.

```forth
: part ( from -- sum )  1000 iota sum + ;
4 iota '( n | '( parent n part send ) thread ) map to workers
0  4 '( receive + ) times  . cr
workers '( wait ) each
```

```text
1998006
```

Sorting by a tag puts the answers back in order:

```forth
3 iota '( n | '( parent [ n n n * ] send ) thread drop ) each
3 iota '( drop receive ) map  dup '( 0 get ) map  sort-by  . cr
```

```text
[[0 0] [1 1] [2 4]]
```

### A chain

Each thread passes its result on. A thread learns who comes next from its first message.

```forth
'( receive to next  next receive 1 + send ) thread to first
'( receive to next  next receive 10 * send ) thread to second
first second send
second 0 send
first 4 send
receive . cr
first wait  second wait
```

```text
50
```

## Errors and endings

An error ends only the thread it happens in. It is printed with the thread's number, and the
others go on:

    thread 1 error: divide by zero (near '/')
      in / ← bad

A thread cannot tell you it failed unless you catch the error and send it.

The program does remember it: when a thread or a task has failed, `pastiche file.pstc` ends
with status 1, and `pastiche test` counts the file as failed. A thread you did not `wait`
for may fail too late to be counted.

A thread has the same `args` as the one that started it. Its `random` numbers are its own,
drawn from its parent's: after `seed`, the same program gets the same numbers again.

The program ends when the first thread does, and takes the others with it. `wait` for every
thread whose work you need.

When the first thread calls `receive` and no other thread is running, it gets
`error.no-threads` and does not hang:

```forth
receive . cr
```

```text
error.no-threads
```

Messages sent to a thread that has ended are thrown away.

## Things that go wrong

- **Both waiting.** A thread that `receive`s while you `wait` for it hangs both. Send it what
  it wants first. Ctrl-C ends the program.
- **A missing answer.** `receive` has no time limit. If one of several workers fails while
  others still run, you wait for an answer that will not come.
- **Printing out of turn.** A thread's output appears when it sends, receives, sleeps, waits
  or ends, and may come after the prompt.
- **Mail piling up.** A mailbox has no limit. A sender much faster than its reader uses more
  and more memory.

## Threads or tasks?

| | Tasks (`spawn`) | Threads (`thread`) |
|---|---|---|
| Run | taking turns on one core | at the same time on several |
| Memory | shared, through boxes | separate, by message |
| Cost to start | tiny | a few milliseconds |
| Good for | voices and timing in one piece of music | heavy work, or work that must not be held up |

A thread can run tasks of its own. `receive` stops all the tasks of its thread, so a task
that shares a thread with others should use `poll`.

## How it works

Each thread is a whole interpreter with its own heap and garbage collector. Because nothing
is shared, the collectors need no locks, and a pause in one thread does not stop another.
The price is that everything crossing between threads is copied.
