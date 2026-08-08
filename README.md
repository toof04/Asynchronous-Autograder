# Asynchronous Autograder

A study of four server architectures in C, built and benchmarked around a single workload: an autograder that accepts a C++ source file over TCP, compiles it, runs it, and diffs its output against an expected result.

Each version fixes a bottleneck the previous one exposed.

---

## The four versions

| | Architecture | Concurrency model | Expected behaviour |
|---|---|---|---|
| v1 | Single-threaded | One client at a time, serially | Throughput and response time flat regardless of load |
| v2 | Multi-threaded | A new thread spawned per request | Throughput rises with clients, then stabilizes as thread overhead dominates |
| v3 | Thread pool | Fixed *n* workers pulling from a shared queue | Throughput scales to *n* clients, then flattens |
| v4 | **Asynchronous** | Thread pool + request IDs; submission decoupled from grading | Client never blocks on grading; polls for results independently |

This repository contains **v4**, the final design.

### Why v4

In v1–v3 the client holds its connection open until grading finishes. Compiling and running submitted code takes seconds, so the client is blocked on work it isn't involved in, and the server holds a socket for the whole duration.

v4 breaks that coupling. Submission returns a request ID immediately; grading happens later on a worker thread; the client polls with that ID whenever it likes, over a fresh connection. Results are also written to disk, so state survives beyond a single connection.

---

## How v4 works


<img width="1092" height="650" alt="image" src="https://github.com/user-attachments/assets/64db9596-f21b-4a5d-910e-5c0134df494e" />



1. **Submit** — the client sends a request type, then a 4-byte file size followed by the file bytes. The server saves it as `file_<reqID>.cpp`, pushes the ID onto a circular queue, records `reqID → {socket, status}` in a table, signals a condition variable, and returns the ID. A mutex around the global request counter prevents two clients from ever receiving the same ID.
2. **Grade** — an idle worker wakes on the condition variable, dequeues, and runs `g++ -w` → execute → `diff` against the expected `output.txt`, updating the status at each stage. Output is written to secondary storage keyed by request ID.
3. **Poll** — the client reconnects with its ID and gets a status back. The submitting connection is long gone by this point.

### Status codes

| Code | Meaning |
|------|---------|
| 1 | Queued (ID returned to client) |
| 2 | Waiting in queue |
| 3 | Dequeued, grading in progress |
| 4 | Compiler error |
| 5 | Runtime error |
| 6 | Ran successfully, wrong output |
| 7 | Ran successfully, correct output |

Unknown IDs get an explicit "not found" response rather than failing silently.

---

## Build and run

```bash
cd src
gcc filecalls.c queuecalls.c gradingServerQ.c -o server -pthread
gcc filecalls.c submitQ.c -o client
```

```bash
./server 5000

./client 127.0.0.1 5000 new solution.cpp
# → 3                     (request ID, returned immediately)

./client 127.0.0.1 5000 status 3
# → Server Response: Your request processing is done, here are the results: PROGRAM RAN CORRECT OUTPUT
```

The expected output to diff against lives in `output.txt` beside the server binary. Requires a POSIX system with `gcc`, `g++`, and pthreads.

---

## Benchmarking

`loadtest.sh` spawns N concurrent clients, each submitting a file and polling until completion, and times each request end to end.

```bash
./loadtest.sh solution.cpp 2 4     # file, polling interval (s), number of clients
```

Measured average response time held around 2–4 seconds from 2 to 8 concurrent clients — roughly flat through 4–6 clients, then climbing at 7–8. That inflection is the thread pool saturating: with four workers, the fifth-and-beyond concurrent submission waits in the queue rather than starting immediately, exactly the ceiling v3 predicted and v4 inherits.

Polling interval is the other lever. Shorter intervals cut perceived latency but consume accept-loop capacity with status checks that mostly return "still waiting."

---

## Repository layout

| File | Purpose |
|------|---------|
| `src/gradingServerQ.c` | Server: accept loop, thread pool, dispatch, grading pipeline |
| `src/submitQ.c` | Client: submit a file or query a request ID |
| `src/filecalls.c/.h` | Length-prefixed file transfer over a stream socket |
| `src/queuecalls.c/.h` | Circular queue shared between accept loop and workers |
| `src/loadtest.sh` | Concurrent load generator and timing harness |


## Design notes

- **Length-prefixed transfer.** TCP is a byte stream with no message boundaries, so every transfer sends a 4-byte size header first and the receiver loops on `recv()` until it has exactly that many bytes.
- **Condition variable over busy-waiting.** Workers block on `pthread_cond_wait` while the queue is empty, so an idle server costs no CPU.
- **Lock released before the slow path.** Workers unlock the mutex *before* the `system()` calls, so a multi-second compile on one thread never blocks enqueueing on another.

## Known limitations

- Submissions are compiled and executed via `system()` with no sandbox, resource limits, or timeouts — fine for a controlled assignment, unsafe for untrusted input.
- Request IDs are sequential and unauthenticated, so any client can read another's status.
