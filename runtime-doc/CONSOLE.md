# TclWire Console

TclWire starts a Unix-domain console socket for runtime inspection and control.
The global configuration key is `unix_socket`; it defaults to
`/tmp/tclwire.sock`.
Use `unix_socket_group` and `unix_socket_permissions` to override the socket's
group and mode after it is created. For a systemd service, setting these to
`adm` and `0660` respectively allows members of `adm` to connect, provided the
service account belongs to that group and the socket directory is traversable.
The global configuration key `debug_connection` defaults to `false`. When it
is `true`, closed connection records are retained in the shared accounting
store for diagnostic console output.

The same value can be set from the command line:

```sh
tclsh tcl/tclwire.tcl --unix-socket /tmp/tclwire.sock
```

The console protocol is line-oriented. A client writes one command line and
receives one newline-terminated JSON response.

## Commands

### `STATUS`

Returns formatted runtime uptime, PID, service count, application worker totals,
and separate counts of connection agents and connection worker threads. The
client prints these above a table of application IDs, virtual-host aliases,
worker counts (`Threads`), and busy worker counts (`Busy`). Host aliases share
one application pool. Configured applications with no workers remain visible.

The client follows the application table with a chore report. It shows each
registered chore's stable name and description, followed by its own vertical
field/value report. Descriptions default to the implementing class. Counters,
wakeup fields, and registered instance variables are shown individually with
typed formatting; long values and multiline errors wrap to 80 characters.
See [CHORES.md](CHORES.md) for the reporting API and reusable formatter.

`Threads` includes created, idle, allocated, and running workers; `Busy` includes
allocated and running workers. Terminating workers are excluded. Connection
agents include open/closing agents, excluding console clients, pending accepts
without agents, and retained closed/failed records. One connection worker may
host several agents. Uptime begins at successful runtime startup.

Arguments: none. Commands are case-insensitive. The JSON table response adds a
`summary` object, a `chores` array, and uses
`application_id hosts threads busy_threads` columns. Chore rows contain
`name`, `description`, and a `fields` array containing `name`, `type`, and raw
string `value` for each measurement. Legacy `runs` and `last_status` keys are
retained for existing clients. The command takes sequential snapshots and
synchronously queries the pool broker and chore scheduler; it is not an
independent watchdog.

### `PS`

Returns thread accounting data from the shared accounting store.

Arguments:

- none: return all thread records;
- `-family <family>`: return only one thread family.

The console client renders the PS columns with shorter labels:

- `Thread`: thread id;
- `Status`: current state;
- `Family`: protocol or execution family;
- `Workload`: current running workload;
- `Cumulative WL`: historical workload;
- `Run ms`: last completed run duration in milliseconds;
- `Last Run`: last run start time;
- `Created`: accounting record creation time;
- `Command`: current or most recent command;
- `Host`: current or most recent HTTP Host value.

### `SERVICES`

Returns the configured running services with their service id, protocol, port,
and service description.

Arguments: none.

### `CONN`

Returns active connection accounting data from the shared connection store.
Closed connections are removed from this store unless `debug_connection` is
enabled. Console socket connections are recorded with protocol `console`, so
they appear in this output while active.

Arguments:

- none: return all connection records;
- `-port <portn>`: return connections for a listener port;
- `-remote <remote-ip>`: return connections for a remote address.

The console client renders the CONN columns with shorter labels:

- `Connection`: connection accounting key;
- `Status`: current connection state;
- `Protocol`: protocol family;
- `Service`: service id;
- `Port`: listener port;
- `Host`: remote peer host;
- `Remote Port`: remote peer port;
- `Worker`: assigned worker thread id;
- `Last Transaction`: current or most recent transaction id;
- `Command`: current or most recent protocol command;
- `Count`: request count;
- `Input`: bytes received;
- `Output`: bytes sent;
- `Started`: connection open time.

When `debug_connection` is enabled by configuration, the response includes
retained closed or failed rows and the close diagnostics `closed_at`,
`close_reason`, and `transport_error`. Table responses also include a
`configuration` object containing `debug_connection`, so clients can infer the
shape from the server-provided configuration metadata.

### `CWORK`

Returns connection worker thread workload rows. This is a connection-focused
view over thread accounting and connection accounting.

Arguments: none.

Columns:

- `worker_id`: connection worker thread id;
- `connection_state`: `active` when at least one live connection is assigned
  to the worker, otherwise `idle`;
- `family`: protocol family, such as `http`, `ftp`, or `proxy`;
- `active_connections`: live connection records currently assigned to the
  worker;
- `cumulative_connections`: accepted connection count since worker creation;
- `combined_workload`: current CWI used by pool selection;
- `connection_keys`: space-separated accounting keys for those live
  connections.

### `CONF`

Client-local command. Loads the configured TOML file and prints a configuration
as an ASCII tree.

The configuration is rebuilt from the local file and runtime defaults on each
invocation. Use `SERVERCONF` to inspect the running server's configuration.

Arguments:

- none: print the effective global runtime settings, excluding service,
  application, and environment configuration branches; when `--application <id>`
  is supplied, print that application configuration instead;
- `<name>`: print the application configuration for application id `<name>`;
  if no application with that id exists, print the environment configuration
  named `<name>`.

The client accepts these options for local configuration inspection:

- `--config <path>`: TOML configuration file to load; when omitted, the client
  uses the connected server's `config_file` value when available, otherwise it
  falls back to `tclwire.toml.example`;
- `--application <id>`: optional application id to inspect instead of global settings.

This command does not require a live server connection. If the client can
connect to the console socket and `--config` was not supplied, it asks the
server for `SERVERCONF` and derives the local TOML path from the server's
`global config_file` row. If the client cannot connect, it reports the
connection error and continues so `CONF`, `APPS`, `ENVS`, `HELP`, and `EXIT`
remain available.

Examples:

```sh
tclsh utils/tclwire_console.tcl --config tclwire.toml.example --command CONF
tclsh utils/tclwire_console.tcl --config tclwire.toml.example --application hello --command CONF
tclsh utils/tclwire_console.tcl --config tclwire.toml.example --command "CONF hello"
```

### `APPS`

Client-local command. Lists configured application names in alphabetical order,
including disabled applications, one name per line. Accepts no arguments and
uses the same configuration file discovery as `CONF`. No live server connection
is required. Use `CONF <name>` to inspect one of the listed applications.

```sh
tclsh utils/tclwire_console.tcl --config tclwire.toml.example --command APPS
```

### `ENVS`

Client-local command. Lists configured environment names in alphabetical order,
one name per line. Accepts no arguments and uses the same configuration file
discovery as `CONF`. No live server connection is required. Use `CONF <name>`
to inspect an environment's configuration.

```sh
tclsh utils/tclwire_console.tcl --config tclwire.toml.example --command ENVS
```

### `SERVERCONF`

Returns the effective runtime configuration as a table. Rows use `scope` to
separate global values from `service:<id>` and `host:<host>` values.

Arguments: none.

### `LOGROTATE`

Asks the logger agent to close and reopen the configured access and error log
files. This is intended for use after an external log rotation tool has renamed
the active files.

Arguments: none.

### `SHUT`

Requests an orderly runtime shutdown.

Arguments: none.

### `HELP`

Lists the available commands with a brief description. `HELP` is handled by
the client and does not require a connection to the server.

Arguments: none.

## JSON Responses

Table-style inspection commands return:

```json
{
  "ok": true,
  "type": "table",
  "command": "PS",
  "columns": ["thread_id", "status"],
  "rows": [
    {"thread_id": "tid0x...", "status": "idle"}
  ]
}
```

Successful control commands return:

```json
{
  "ok": true,
  "type": "ok",
  "command": "LOGROTATE",
  "message": "logs reopened"
}
```

Errors return:

```json
{
  "ok": false,
  "type": "error",
  "command": "CONN",
  "error": {
    "code": "bad_arguments",
    "message": "CONN accepts no arguments, '-port <portn>', or '-remote <remote-ip>'"
  }
}
```

## Client

The interactive client is:

```sh
tclsh utils/tclwire_console.tcl --unix-socket /tmp/tclwire.sock
```

It uses `tclreadline` for the prompt and renders tabular output with
CRT-style ASCII borders.
Interactive command history is loaded from and saved to `~/.tclwire-history`;
the file is trimmed to the most recent 200 commands.
Use `HELP` to list commands and `EXIT` or Ctrl-D to leave the interactive client.
Single commands can be sent non-interactively:

```sh
tclsh utils/tclwire_console.tcl --command PS
tclsh utils/tclwire_console.tcl --command "CONN -port 8990"
tclsh utils/tclwire_console.tcl --command CWORK
tclsh utils/tclwire_console.tcl --command SERVERCONF
tclsh utils/tclwire_console.tcl --config tclwire.toml.example --command CONF
tclsh utils/tclwire_console.tcl --config tclwire.toml.example --command APPS
tclsh utils/tclwire_console.tcl --config tclwire.toml.example --command ENVS
tclsh utils/tclwire_console.tcl PS
tclsh utils/tclwire_console.tcl CONN -port 8990
tclsh utils/tclwire_console.tcl CWORK
tclsh utils/tclwire_console.tcl SERVERCONF
tclsh utils/tclwire_console.tcl LOGROTATE
tclsh utils/tclwire_console.tcl SHUT
```

## Inspecting configuration from `tclsh`

The configuration loader and tree viewer can also be used directly from an
interactive `tclsh`, without loading the console client or starting the server.
Set `auto_path` to your TclWire checkout and select the TOML file to inspect:

```tcl
lappend auto_path /path/to/tclwire
package require tclwire::runtime 0.1

set config [::tclwire::runtime prepare_config {--config /tmp/tclwire.toml}]
```

`prepare_config` returns a dictionary of effective runtime settings, including
defaults, service descriptors, applications, and environment configurations.
Load the tree viewer separately and pass it a dictionary:

```tcl
package require tclwire::configuration_tree 0.1

# Complete configuration tree
puts [::tclwire::configuration tree $config]

# Global settings, as shown by bare CONF
puts [::tclwire::configuration tree \
    [dict remove $config applications environment_configs services]]
```

Use Tcl's dictionary commands to examine values and select branches. Replace
`hello` and `rivetweb` with names present in your configuration:

```tcl
dict keys $config
dict get $config docroot

# Names listed by APPS and ENVS
lsort [dict keys [dict get $config applications]]
lsort [dict keys [dict get $config environment_configs]]

puts [::tclwire::configuration tree [dict get $config applications hello]]
puts [::tclwire::configuration tree [dict get $config environment_configs rivetweb]]
puts [::tclwire::configuration tree [dict get $config services]]
```

To inspect the effective application configuration object used by `CONF hello`,
create an application dispatcher. Its package is already loaded by the runtime:

```tcl
set dispatcher [::tclwire::ApplicationDispatcher new $config]
try {
    set app [$dispatcher application_configuration hello]

    puts [$app get docroot]
    puts [::tclwire::configuration tree [$app snapshot]]

    # Include the type, version, and application ID, as CONF hello does
    puts [::tclwire::configuration tree [$app serialize]]
} finally {
    $dispatcher destroy
}
```

The dispatcher owns the application configuration objects and destroys them
when it is destroyed. The tree viewer accepts dictionaries returned by
`snapshot` or `serialize`; it does not inspect an object command directly.
