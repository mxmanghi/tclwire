# Internals

This chapter will collect implementation details that are useful to maintainers
but should not be treated as stable public API unless explicitly stated.

## Scope

- Request descriptors.
- Transaction descriptors.
- Output events.
- Agent dictionaries.
- Shared accounting state.
- Thread-pool records.
- Internal compatibility notes.

## Source Material

- `runtime-doc/AGENT_DATA_STRUCTURES.md`
- `runtime-doc/INTER_THREAD_COMMUNICATION.md`
- `tcl/transaction_descriptor.tcl`
- `tcl/threads_shared_db.tcl`

## Package dependencies

Declare dependencies with `package require` in the implementation file that uses
those facilities. The package index maps package names to source files; it should
not preload implementation dependencies. Keep a requirement even when another
required package currently loads it indirectly. Dependencies used only by an
optional operation may be required inside that operation.

Application code must require the helpers it calls. Requiring
`tclwire::application` supplies the application classes, but does not preload
`tclwire::application::tools`, `tclwire::http::application::io`,
`tclwire::http::redirect`, or `tclwire::http::request`. For example, code using
`::tclwire::http::io header` requires `tclwire::http::application::io 0.1`.
The CGA requires both application I/O and tools because it manages their
request-scoped state.
