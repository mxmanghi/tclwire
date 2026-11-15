# Chores

Chores are TclWire's mechanism for recurring, process-level work. They are a
good fit for tasks such as expiring cached data, refreshing an external
snapshot, emitting periodic metrics, or performing application maintenance.
They are not request handlers, and they do not run in an application's worker
pool.

A chore is a TclOO object owned by one scheduler thread. The scheduler wakes
up at a configurable interval and offers every registered chore the same
timestamped wakeup. Each chore then decides whether that wakeup means it
should run. This separation is important: the scheduler supplies a heartbeat,
while the chore owns its actual schedule and state.

## Execution model

TclWire creates one scheduler thread for all chores. Chore source files are
loaded, objects are constructed, and their methods are called in that thread.
There is no worker thread per chore.

On each scheduler pass TclWire:

1. increments the scheduler sequence number;
2. creates one wakeup dictionary;
3. calls `wakeup` on every registered chore, in registration order;
4. records the result or error for status inspection; and
5. arms the next scheduler wakeup.

The first pass is scheduled immediately when the scheduler starts. Later
passes are scheduled after the preceding pass has completed, so
`chore_interval_ms` is a delay between passes rather than a fixed-rate
deadline. Chores never overlap one another. A slow chore delays every chore
behind it and delays the next pass, so work performed directly by a chore
should be bounded. If a task needs long-running or parallel processing, the
chore should submit that work to another subsystem and return.

An error from one chore is captured at the scheduler boundary and does not
prevent the remaining chores from receiving the same wakeup. Chore objects
remain alive across passes and can keep scheduling state in object variables.
They are destroyed in the scheduler thread when the scheduler stops, making a
destructor the appropriate place to release clients, channels, and other
resources owned by the chore.

Because the object belongs to the scheduler interpreter, do not retain its
object command in another thread. Pass serializable values through TclWire's
subsystem APIs or an explicitly thread-safe facility when a chore must
communicate with the rest of the runtime.

## Defining a chore

The public chore package is `tclwire::chore`:

```tcl
package require tclwire::chore 0.1
```

Every concrete chore inherits, directly or indirectly, from the abstract
`::tclwire::Chore` class and implements `run`:

```tcl
oo::class create CacheCleanupChore {
    superclass ::tclwire::Chore

    variable last_run_ms

    constructor args {
        next {*}$args
        set last_run_ms 0
    }

    method should_run {wakeup} {
        set now_ms [dict get $wakeup now_ms]
        return [expr {
            $last_run_ms == 0 || $now_ms - $last_run_ms >= 60000
        }]
    }

    method run {wakeup} {
        set last_run_ms [dict get $wakeup now_ms]
        # Perform the cleanup here.
        return [dict create removed 0 at_ms $last_run_ms]
    }
}
```

The constructor should forward unconsumed arguments with `next {*}$args`.
TclWire always supplies `-name`, and the contextual subclasses described below
also consume scheduler-supplied options before forwarding the remaining
arguments to `::tclwire::Chore`.

### The wakeup dictionary

The `wakeup` argument has this public shape:

```tcl
sequence            <monotonically-increasing-integer>
now_ms              <clock-milliseconds>
interval_ms         <scheduler-interval-milliseconds>
scheduler_thread_id <thread-id>
```

Use `now_ms` for elapsed-time decisions rather than starting a separate timer.
Use `sequence` when a simple every-N-passes policy is sufficient. The interval
is not a guarantee that exactly that much wall-clock time has elapsed, because
chores execute serially and the process can otherwise be delayed.

### `::tclwire::Chore`

The base class accepts one constructor option:

```tcl
-name <stable-name>
```

If it is omitted, the tail of the concrete class name is used. The public
methods are:

| Method | Purpose |
| --- | --- |
| `name` | Return the stable name assigned to this chore object. |
| `last_result` | Return the value produced by the most recent successful `run` dispatched through `wakeup`. |
| `should_run wakeup` | Decide whether to run on this pass. The default returns true. |
| `run wakeup` | Perform the work. Concrete classes must implement it. |
| `wakeup wakeup` | Apply `should_run`, call `run`, and update object status. Normally called only by the scheduler. |
| `status` | Return the object's current status dictionary. |

The object status begins as:

```tcl
state idle
runs 0
skips 0
failures 0
```

After activity it can also contain:

```tcl
state        idle|skipped|ran|failed
last_wakeup  <wakeup-dictionary>
last_result  <value-returned-by-run>
last_error   <error-message-from-run>
```

`runs`, `skips`, and `failures` count the corresponding outcomes. A false
result from `should_run` increments `skips`; a successful `run` increments
`runs`; and an error from `run` increments `failures`. Result and error fields
are retained as historical information, so use `state` to identify the most
recent outcome.

`last_result` provides semantic access to the latest successful return value
without requiring callers to know how the status dictionary is represented.
It raises an error until `wakeup` has completed a call to `run` successfully
at least once. Calling `run` directly bypasses this bookkeeping. An empty
return value is still a valid result and is therefore distinct from that error.
A later skip or failed run does not discard the last successful result. The
result is stored as an opaque Tcl value; dictionaries are not merged into the
wakeup dictionary or the scheduler's chore descriptor.

### Contextual chore classes

Use `::tclwire::ServerChore` for a runtime-wide chore that needs the server
configuration snapshot. It inherits from `::tclwire::Chore` and adds:

```tcl
method server_config {}
```

The returned value is a registration-time, serialized configuration envelope:

```tcl
type                tclwire.server_configuration
version             1
values              <normalized-server-config-without-applications>
server_chores       <server-chore-specs-without-runtime-context>
application_configs <dict-of-serialized-application-configurations>
```

Use `::tclwire::ApplicationChore` for work attached to one configured
application. It adds:

```tcl
method application_id {}
method application_config {}
method pool_key {}
```

`application_config` is a serialized, immutable
`::tclwire::ApplicationConfiguration` envelope. `pool_key` identifies the
application's thread-pool broker agent pool and is the value to use for TPBA
queries. These values are snapshots or identifiers, not live object handles.

Inheriting from a contextual class opts the chore into context injection. A
server or application chore that does not need this context can inherit
directly from `::tclwire::Chore`.

## Configuring chores

### Server chores

A server chore is registered once for the TclWire runtime. Configure its file
in the `[tclwire]` table:

```toml
[tclwire]
chore = "examples/five_minute_chore.tcl"
chore_class = "FiveMinuteLogChore"
chore_interval_ms = 5000
```

The configured file is searched relative to, in order:

1. the current run directory;
2. the configuration file directory;
3. the global `libdir`, when configured; and
4. the TclWire project or installation root.

TclWire registers this chore as `server:default`. `chore_class` may be omitted
when the file defines exactly one new `::tclwire::Chore` subclass.

#### Concrete case: TclWire's diagnostics chore

TclWire itself uses a server chore to collect runtime diagnostics. Its concrete
class is `::tclwire::DiagnosticChore`, and its implementation is in
`tcl/diagnostics.tcl`. There is no separate `diagnostics_chore.tcl` file.

Enable it through the diagnostics settings rather than configuring
`tcl/diagnostics.tcl` as the generic `chore` file:

```toml
[tclwire]
diagnostics_enabled = true

# Scheduler cadence: the diagnostics chore runs on every scheduler wakeup.
chore_interval_ms = 5000

# Main event-loop heartbeat cadence and maximum acceptable heartbeat age.
diagnostics_interval_ms = 5000
diagnostics_watchdog_max_age_ms = 10000
```

This distinction matters because diagnostics consists of two cooperating
parts. The main TclWire thread updates a heartbeat at
`diagnostics_interval_ms`; the diagnostics chore, running in the scheduler
thread, checks the age of that heartbeat and samples event-loop timing, thread
and connection accounting, and TPBA pool state. Setting
`diagnostics_enabled = true` starts both parts and starts the chore scheduler
automatically. Setting only:

```toml
chore = "tcl/diagnostics.tcl"
chore_class = "::tclwire::DiagnosticChore"
```

would construct the class, but it would not start the corresponding main-thread
heartbeat and the chore would consequently report a missing heartbeat.

The runtime registers the built-in chore with the stable name `diagnostics`.
Its `run` method has this effective shape (abridged from
`tcl/diagnostics.tcl`):

```tcl
method run {wakeup} {
    set heartbeat_status [my check_heartbeat $wakeup]
    set samples [dict create]
    foreach probe $probes {
        set name [$probe name]
        dict set samples $name [my sample_probe $probe $wakeup]
    }

    set snapshot [dict create \
        sequence [dict get $wakeup sequence] \
        now_ms [dict get $wakeup now_ms] \
        heartbeat $heartbeat_status \
        probes $samples]

    ::tsv::set tclwire diagnostics_snapshot $snapshot
    return [dict create ok 1 snapshot $snapshot]
}
```

The real method catches individual probe errors so one unavailable probe does
not discard the rest of the snapshot. It stores the latest snapshot in shared
state and returns it as the chore's last successful result. Therefore:

- `::tclwire::chore status` exposes it under the `diagnostics` record's
  `status last_result` and `last_status result` fields;
- console `STATUS` lists the `diagnostics` chore, its successful run count, and
  latest dispatch status; and
- stale or missing main-thread heartbeats produce a critical diagnostic log
  entry, with repeated alerts for the same heartbeat suppressed.

The default values shown above make the watchdog tolerate two heartbeat
intervals. Choose `diagnostics_watchdog_max_age_ms` comfortably above
`diagnostics_interval_ms` to avoid treating ordinary scheduling jitter as a
blocked event loop. `chore_interval_ms` controls how often the scheduler can
observe the heartbeat; lowering only the heartbeat interval does not make the
chore run more frequently.

### Application chores

An application chore belongs to one application descriptor:

```toml
[http."example.test"]
class = "::example::Application"
package = "example::application"
docroot = "www"
libdir = "lib"
chore = "application_maintenance_chore.tcl"
chore_class = "ApplicationMaintenanceChore"
```

Its file is resolved using the same search path as application files:

1. the current run directory;
2. the application's `docroot`;
3. the effective `libdir`; and
4. the TclWire project or installation root.

The registered name is `application:<application-id>`. As with a server chore,
`chore_class` is optional when the file defines exactly one new chore class.

Chore configuration is intentionally not inherited from the default
application into virtual-host applications. Add `chore` to every application
table that should own one.

The runtime starts the scheduler when it has a configured server chore,
application chore, or diagnostics chore. It also starts an otherwise empty
scheduler when `chores_enabled = true` or `--enable-chores` is used. Therefore,
a configured application or server chore does not require
`chores_enabled = true`. The scheduler interval defaults to 5000 ms and must be
an integer of at least 100 ms; it can be set with `chore_interval_ms` or
`--chore-interval-ms`.

## Loading a file-backed class

Chore files are sourced in the scheduler interpreter inside the
`::tclwire::chores` namespace. Consequently, this declaration:

```tcl
oo::class create CacheCleanupChore {
    superclass ::tclwire::Chore
    # ...
}
```

creates `::tclwire::chores::CacheCleanupChore`. A relative `chore_class` such
as `CacheCleanupChore` is qualified into that namespace; a fully qualified
class name is used as written.

Each normalized file is sourced only once in the scheduler thread, even if
more than one specification uses it. When `chore_class` is absent, TclWire
must find exactly one newly defined subclass in the file. It reports an error
if there are none or if there are several. Specify `chore_class` to remove the
ambiguity when a file defines multiple chore classes.

## Programmatic scheduler API

Most applications only need TOML configuration. Runtime subsystems and
embedders can use the `::tclwire::chore` ensemble directly.

### Chore specifications

Both `start` and `register` accept a list of dictionaries with this public
shape:

| Field | Required | Meaning |
| --- | --- | --- |
| `name` | yes | Stable name passed to the constructor and exposed in status. |
| `class` | unless `file` can identify it | Concrete subclass of `::tclwire::Chore`. |
| `file` | unless `class` is given | Tcl file to source before construction. |
| `package` | no | Package to require before construction. |
| `args` | no | Additional constructor option/value list. |
| `paths` | no | Directories appended to the scheduler interpreter's `auto_path`. |

For example:

```tcl
set specs [list [dict create \
    name cache-cleanup \
    package example::chores \
    class ::example::CacheCleanupChore \
    args [list -maximum-age 3600]]]

::tclwire::chore start [dict create chore_interval_ms 1000] $specs
```

`args` are appended after `-name <name>`. Package loading, file sourcing, and
object construction all happen in the scheduler interpreter.

### Commands

`::tclwire::chore start config ?specs?`
: Start the scheduler and optionally register initial specifications. It
  returns the scheduler thread id and errors if the scheduler is already
  running.

`::tclwire::chore register specs`
: Construct and register more chores in the running scheduler. Registration is
  synchronous and errors if the scheduler is not running.

`::tclwire::chore status`
: Return a serializable snapshot of scheduler and chore state.

`::tclwire::chore stop`
: Cancel the timer, destroy every chore object, and release the scheduler
  thread. It returns the former thread id, or an empty value if no scheduler
  was running.

`::tclwire::chore thread_id`
: Return the recorded scheduler thread id, or an empty value before startup or
  after shutdown.

`::tclwire::chore is_running`
: Return true when the recorded scheduler thread still exists.

## Inspecting status

While the scheduler is running, `::tclwire::chore status` returns:

```tcl
running     1
thread_id   <scheduler-thread-id>
interval_ms <configured-interval>
sequence    <completed-wakeup-count>
chores      <list-of-chore-records>
```

When it is not running, it returns only `running 0`.

Each chore record contains its normalized public specification fields and its
current object `status`. After the first pass it also contains:

```tcl
last_wakeup <wakeup-dictionary>
last_status <dispatch-result>
```

A successful dispatch has this shape:

```tcl
ok     1
result <value-returned-by-wakeup>
status <chore-status-dictionary>
```

A failed dispatch has this shape:

```tcl
ok        0
error     <message>
errorcode <Tcl-error-code>
```

The scheduler's interpreter-local object command is deliberately omitted from
the status response.

## Practical guidance

- Keep `should_run` cheap and side-effect free; put the work in `run`.
- Base elapsed-time policies on `wakeup now_ms`, and update the chore's own
  last-run timestamp only when the work reaches the point your policy regards
  as a run.
- Return small dictionaries from `run`. They make scheduler status useful for
  diagnostics without exposing interpreter-local objects.
- Catch expected operational failures in `run` when the chore can report a
  meaningful degraded result. Let unexpected errors escape so they are
  visible through `last_status` and the failure counter.
- Use `try`/`finally` for per-run resources and a destructor for resources held
  for the lifetime of the chore.
- Make repeated work idempotent where possible. Scheduler timing is
  best-effort, and a process restart creates a fresh chore object with fresh
  in-memory state.
