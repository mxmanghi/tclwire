# console_protocol.tcl --
#
# Line-oriented TclWire console command protocol and JSON response helpers.

package require tclwire::diagnostics 0.1
package require json
package require json::write
package require tclwire::constants 0.1
package require tclwire::accounting 1.2
package require tclwire::chore 0.1
package require tclwire::logger::control 0.1
package require tclwire::tpba::control 0.1

namespace eval ::tclwire::console {
    ::tclwire::define_constant ps_columns {
        thread_id status family running_workload cumulative_workload
        run_time_ms last_run_start created_on command http_host
    }
    ::tclwire::define_constant connection_columns {
        connection_key status protocol service_id listener_port peer_host peer_port
        worker_thread_id current_transaction_id current_command request_count
        bytes_in bytes_out opened_at
    }
    ::tclwire::define_constant connection_debug_columns {
        closed_at close_reason transport_error
    }
    ::tclwire::define_constant connection_worker_columns {
        worker_id connection_state family active_connections
        cumulative_connections combined_workload connection_keys
    }
    ::tclwire::define_constant service_columns {
        service_id protocol port description
    }
    ::tclwire::define_constant conf_columns {
        scope name value
    }
    ::tclwire::define_constant diagnostic_columns {
        probe metric value
    }
    variable active_config {}

    proc configure {config} {
        variable active_config
        set active_config $config
        return
    }

    proc configuration_metadata {} {
        return [dict create \
            debug_connection [expr {[debug_connection_configured] ? "true" : "false"}]]
    }

    proc debug_connection_configured {} {
        variable active_config
        set debug_connection [::tclwire::accounting debug_connection_enabled]
        if {[dict exists $active_config debug_connection]} {
            set debug_connection [dict get $active_config debug_connection]
        }
        return [expr {$debug_connection ? 1 : 0}]
    }

    proc json_string {value} {
        return [::json::write::string $value]
    }

    proc json_value {value} {
        if {$value eq {}} {
            return null
        }
        if {[string is wideinteger -strict $value]} {
            return $value
        }
        if {[string is double -strict $value]} {
            return $value
        }
        if {$value in {true false}} {
            return $value
        }
        return [json_string $value]
    }

    proc json_object {dict_value} {
        set parts {}
        dict for {key value} $dict_value {
            lappend parts "[json_string $key]:[json_value $value]"
        }
        return "\{[join $parts ,]\}"
    }

    proc json_array_strings {values} {
        set encoded {}
        foreach value $values {
            lappend encoded [json_string $value]
        }
        return "\[[join $encoded ,]\]"
    }

    proc json_array_objects {rows} {
        set encoded {}
        foreach row $rows {
            lappend encoded [json_object $row]
        }
        return "\[[join $encoded ,]\]"
    }

    proc ok_message {command message} {
        return "\{[join [list \
            "\"ok\":true" \
            "\"type\":\"ok\"" \
            "\"command\":[json_string $command]" \
            "\"message\":[json_string $message]"] ,]\}"
    }

    proc table_message {command columns rows {extra {}} {object_extra {}} \
            {object_array_extra {}} {encoded_extra {}}} {
        set fields [list \
            "\"ok\":true" \
            "\"type\":\"table\"" \
            "\"command\":[json_string $command]" \
            "\"columns\":[json_array_strings $columns]" \
            "\"rows\":[json_array_objects $rows]"]
        dict for {key value} $extra {
            lappend fields "[json_string $key]:[json_value $value]"
        }
        dict for {key value} $object_extra {
            lappend fields "[json_string $key]:[json_object $value]"
        }
        dict for {key value} $object_array_extra {
            lappend fields "[json_string $key]:[json_array_objects $value]"
        }
        # Callers use dedicated serializers for structured reports whose rows
        # themselves contain arrays. Values here must already be encoded JSON.
        dict for {key value} $encoded_extra {
            lappend fields "[json_string $key]:$value"
        }
        return "\{[join $fields ,]\}"
    }

    proc error_message {command code message} {
        set error [json_object [dict create code $code message $message]]
        return "\{[join [list \
            "\"ok\":false" \
            "\"type\":\"error\"" \
            "\"command\":[json_string $command]" \
            "\"error\":$error"] ,]\}"
    }

    proc row_from_dict {columns source} {
        set row [dict create]
        foreach column $columns {
            if {[dict exists $source $column]} {
                dict set row $column [dict get $source $column]
            } else {
                dict set row $column {}
            }
        }
        return $row
    }

    proc ps_run_time_ms {account} {
        set start [dict get $account last_run_start]
        set end [dict get $account last_run_end]
        if {$start eq {} || $end eq {}} {
            return {}
        }
        if {![string is wideinteger -strict $start] ||
                ![string is wideinteger -strict $end]} {
            return {}
        }
        if {$start == 0 || $end == 0} {
            return {}
        }
        set duration [expr {$end - $start}]
        if {$duration < 0} {
            return {}
        }
        if {$start < 100000000000 && $end < 100000000000} {
            set duration [expr {$duration * 1000}]
        }
        return $duration
    }

    proc compare_ps_rows {left right} {
        foreach column {family thread_id} {
            set comparison [string compare \
                [dict get $left $column] [dict get $right $column]]
            if {$comparison != 0} {
                return $comparison
            }
        }
        return 0
    }

    proc compare_connection_worker_rows {left right} {
        foreach column {family worker_id} {
            set comparison [string compare \
                [dict get $left $column] [dict get $right $column]]
            if {$comparison != 0} {
                return $comparison
            }
        }
        return 0
    }

    proc ps_rows {{filter {}}} {
        variable ps_columns
        set rows {}
        dict for {thread_id account} [::tclwire::accounting get_threads_database] {
            if {[dict exists $filter family] &&
                    [dict get $account family] ne [dict get $filter family]} {
                continue
            }
            dict set account thread_id $thread_id
            dict set account run_time_ms [ps_run_time_ms $account]
            lappend rows [row_from_dict $ps_columns $account]
        }
        return [lsort -command ::tclwire::console::compare_ps_rows $rows]
    }

    proc parse_ps_args {args} {
        set filter [dict create]
        for {set i 0} {$i < [llength $args]} {incr i} {
            set option [lindex $args $i]
            switch -exact -- $option {
                -family {
                    incr i
                    if {$i >= [llength $args]} {
                        error "missing value after -family"
                    }
                    set family [::tclwire::accounting normalize_family \
                        [lindex $args $i]]
                    if {$family eq {}} {
                        error "family must not be empty"
                    }
                    dict set filter family $family
                }
                default {
                    error "unknown PS option: $option"
                }
            }
        }
        return $filter
    }

    proc connection_rows {{filter {}}} {
        variable connection_columns
        variable connection_debug_columns
        set columns $connection_columns
        set include_closed [debug_connection_configured]
        if {$include_closed} {
            set columns [concat $columns $connection_debug_columns]
        }
        set rows {}
        dict for {connection_key record} \
                [::tclwire::accounting get_connections_database] {
            if {!$include_closed &&
                    [dict get $record status] in {closed failed}} {
                continue
            }
            if {[dict exists $filter port] &&
                    [dict get $record listener_port] ne [dict get $filter port]} {
                continue
            }
            if {[dict exists $filter remote] &&
                    [dict get $record peer_host] ne [dict get $filter remote]} {
                continue
            }
            lappend rows [row_from_dict $columns $record]
        }
        return $rows
    }

    proc connection_table {filter} {
        variable connection_columns
        variable connection_debug_columns
        set columns $connection_columns
        set debug_connection [debug_connection_configured]
        if {$debug_connection} {
            set columns [concat $columns $connection_debug_columns]
        }
        return [table_message CONN $columns [connection_rows $filter] \
            [dict create] [dict create configuration [configuration_metadata]]]
    }

    proc connection_worker_connection_counts {} {
        set counts [dict create]
        dict for {connection_key record} \
                [::tclwire::accounting get_connections_database] {
            if {![dict exists $record worker_thread_id]} {
                continue
            }
            set worker_id [dict get $record worker_thread_id]
            if {$worker_id eq {}} {
                continue
            }
            if {[dict get $record status] in {closed failed}} {
                continue
            }
            if {[dict exists $counts $worker_id]} {
                set worker_counts [dict get $counts $worker_id]
            } else {
                set worker_counts [dict create open_connections 0 \
                                                connection_keys {}]
            }
            dict incr worker_counts open_connections
            dict lappend worker_counts connection_keys $connection_key
            dict set counts $worker_id $worker_counts
        }
        return $counts
    }

    proc connection_worker_family {family} {
        return [expr {$family ne {} && $family ne "application"}]
    }

    proc connection_worker_rows {} {
        variable connection_worker_columns
        set rows {}
        set connection_counts [connection_worker_connection_counts]
        dict for {thread_id thread_row} [::tclwire::accounting get_threads_database] {
            set family [dict get $thread_row family]
            if {![connection_worker_family $family]} {
                continue
            }
            set active_connections 0
            set connection_keys {}
            if {[dict exists $connection_counts $thread_id]} {
                set active_connections \
                    [dict get $connection_counts $thread_id open_connections]
                set connection_keys \
                    [join [dict get $connection_counts $thread_id connection_keys] " "]
            }
            set connection_state [expr {
                $active_connections > 0 ? "active" : "idle"
            }]
            set row [dict create \
                worker_id $thread_id \
                connection_state $connection_state \
                family $family \
                active_connections $active_connections \
                cumulative_connections \
                    [dict get $thread_row cumulative_workload] \
                combined_workload [dict get $thread_row combined_workload] \
                connection_keys $connection_keys]
            lappend rows [row_from_dict $connection_worker_columns $row]
        }
        return [lsort -command \
            ::tclwire::console::compare_connection_worker_rows $rows]
    }

    proc parse_connection_args {args} {
        set filter [dict create]
        for {set i 0} {$i < [llength $args]} {incr i} {
            set option [lindex $args $i]
            switch -exact -- $option {
                -port {
                    incr i
                    if {$i >= [llength $args]} {
                        error "missing value after -port"
                    }
                    set value [lindex $args $i]
                    if {![string is integer -strict $value] ||
                            $value < 1 || $value > 65535} {
                        error "invalid port: $value"
                    }
                    dict set filter port $value
                }
                -remote {
                    incr i
                    if {$i >= [llength $args]} {
                        error "missing value after -remote"
                    }
                    set value [lindex $args $i]
                    if {$value eq {}} {
                        error "remote address must not be empty"
                    }
                    dict set filter remote $value
                }
                default {
                    error "unknown CONN option: $option"
                }
            }
        }
        return $filter
    }

    proc add_conf_row {rows_var scope name value} {
        upvar 1 $rows_var rows
        lappend rows [dict create scope $scope name $name value $value]
        return
    }

    proc conf_rows {} {
        variable active_config
        set rows {}
        if {$active_config eq {}} {
            add_conf_row rows global debug_connection \
                [dict get [configuration_metadata] debug_connection]
            return $rows
        }

        dict for {name value} $active_config {
            if {$name in {services applications}} {
                continue
            }
            add_conf_row rows global $name $value
        }
        foreach service [dict get $active_config services] {
            if {[dict exists $service id]} {
                set scope "service:[dict get $service id]"
            } else {
                set scope "service:[dict get $service protocol]:[dict get $service port]"
            }
            dict for {name value} $service {
                add_conf_row rows $scope $name $value
            }
        }
        dict for {application_id descriptor} [dict get $active_config applications] {
            set hosts [list $application_id]
            if {[dict exists $descriptor hosts]} {
                set hosts [dict get $descriptor hosts]
            }
            foreach host $hosts {
                set scope "host:$host"
                add_conf_row rows $scope application_id $application_id
                dict for {name value} $descriptor {
                    add_conf_row rows $scope $name $value
                }
            }
        }
        return $rows
    }

    proc service_rows {} {
        variable active_config
        variable service_columns
        set rows {}
        if {$active_config eq {} || ![dict exists $active_config services]} {
            return $rows
        }
        foreach service [dict get $active_config services] {
            if {[dict exists $service id]} {
                set service_id [dict get $service id]
            } else {
                set service_id "[dict get $service protocol]:[dict get $service port]"
            }
            set row [dict create \
                service_id $service_id \
                protocol [dict get $service protocol] \
                port [dict get $service port]]
            if {[dict exists $service description]} {
                dict set row description [dict get $service description]
            } else {
                dict set row description {}
            }
            lappend rows [row_from_dict $service_columns $row]
        }
        return $rows
    }

    # Keep days separate from HH:MM:SS: clock format would wrap long uptimes.
    proc format_uptime {seconds} {
        if {$seconds eq {}} {
            return unavailable
        }
        return [format "%dd %02d:%02d:%02d" \
            [expr {$seconds / 86400}] [expr {($seconds / 3600) % 24}] \
            [expr {($seconds / 60) % 60}] [expr {$seconds % 60}]]
    }

    # Build a summary from snapshots. Pool ownership identifies applications
    # exactly, including applications that share hostnames on different services.
    # Aliases share one pool and therefore appear together on a single row.
    proc status_table {config pools threads connections uptime {chore_status {}}} {
        set rows {}
        set application_threads 0
        if {[dict exists $config applications]} {
            foreach application_id [lsort [dict keys [dict get $config applications]]] {
                set descriptor [dict get $config applications $application_id]
                set hosts $application_id
                if {[dict exists $descriptor hosts] && [dict get $descriptor hosts] ne {}} {
                    set hosts [join [dict get $descriptor hosts] {, }]
                }
                set count 0
                set busy 0
                set pool_key app:[string tolower [string trim $application_id]]
                if {[dict exists $pools $pool_key stats per_status_lists]} {
                    dict for {state ids} [dict get $pools $pool_key stats per_status_lists] {
                        if {$state in {created allocated idle running}} {
                            incr count [llength $ids]
                        }
                        if {$state in {allocated running}} {
                            incr busy [llength $ids]
                        }
                    }
                }
                incr application_threads $count
                lappend rows [dict create application_id $application_id hosts $hosts \
                    threads $count busy_threads $busy]
            }
        }

        # A connection worker can own several agents. Count the actual agent
        # records separately; omit console clients, pending accepts, and retained
        # closed records even when debug_connection is enabled.
        set connection_workers 0
        dict for {thread_id record} $threads {
            if {[connection_worker_family [dict get $record family]] &&
                    [dict get $record status] in {created allocated idle running}} {
                incr connection_workers
            }
        }
        set connection_agents 0
        dict for {key record} $connections {
            if {[dict get $record protocol] ne "console" &&
                    [dict get $record status] in {open closing} &&
                    [dict get $record agent_id] ne {}} {
                incr connection_agents
            }
        }
        set services 0
        if {[dict exists $config services]} {
            set services [llength [dict get $config services]]
        }
        set summary [dict create pid [pid] uptime [format_uptime $uptime] \
            uptime_seconds $uptime services $services application_threads $application_threads \
            connection_agents $connection_agents connection_workers $connection_workers]
        return [table_message STATUS {application_id hosts threads busy_threads} $rows \
            {} [dict create summary $summary] {} \
            [dict create chores [chore_report_json [chore_report $chore_status]]]]
    }

    # Each chore carries a description and typed field rows. Legacy summary
    # keys remain available to older clients, but the new client avoids printing
    # the duplicated status dictionary embedded inside last_status.
    proc chore_report {runner_status} {
        if {$runner_status eq {} || ![dict exists $runner_status running] ||
                ![dict get $runner_status running] ||
                ![dict exists $runner_status chores]} {
            return {}
        }
        set rows {}
        foreach record [dict get $runner_status chores] {
            set last_status not-run
            if {[dict exists $record last_status]} {
                set last_status [dict get $record last_status]
            }
            set description [dict get $record name]
            if {[dict exists $record class]} { set description [dict get $record class] }
            if {[dict exists $record description]} { set description [dict get $record description] }
            set fields {}
            if {[dict exists $record report_fields]} {
                set fields [dict get $record report_fields]
            } else {
                # Older scheduler snapshots still get a field-per-row report.
                set formatter [::tclwire::StatusFormatter new]
                try {
                    set fields [$formatter fields [dict get $record status] \
                        [dict create runs integer skips integer failures integer]]
                } finally { $formatter destroy }
            }
            if {$last_status ne "not-run" && [dict exists $last_status ok] &&
                    ![dict get $last_status ok]} {
                foreach key {error errorcode} {
                    if {[dict exists $last_status $key]} {
                        lappend fields [dict create name dispatch.$key type string \
                            value [dict get $last_status $key]]
                    }
                }
            }
            lappend rows [dict create \
                name [dict get $record name] \
                description $description fields $fields \
                runs [dict get $record status runs] \
                last_status $last_status]
        }
        return $rows
    }

    # Raw field values are JSON strings, even for typed integers. This preserves
    # empty, leading-zero, and large values; the type tells clients how to render
    # them without JSON number coercion or loss of precision.
    proc chore_report_json {reports} {
        set encoded {}
        foreach report $reports {
            set fields {}
            foreach field [dict get $report fields] {
                set parts {}
                foreach key {name type value} {
                    lappend parts "[json_string $key]:[json_string [dict get $field $key]]"
                }
                lappend fields "\{[join $parts ,]\}"
            }
            set parts [list "\"fields\":\[[join $fields ,]\]"]
            lappend parts "\"runs\":[json_value [dict get $report runs]]"
            foreach key {name description last_status} {
                lappend parts "[json_string $key]:[json_string [dict get $report $key]]"
            }
            lappend encoded "\{[join $parts ,]\}"
        }
        return "\[[join $encoded ,]\]"
    }

    # Fetch one broker snapshot rather than asking each application worker.
    # Accounting and broker snapshots are sequential, so totals may change
    # slightly during a request that overlaps thread or connection turnover.
    proc status_message {} {
        variable active_config
        set response [::tclwire::tpba request [dict create operation diagnostics]]
        if {![dict get $response ok]} {
            error [dict get $response error]
        }
        set uptime {}
        if {[info commands ::tclwire::runtime::uptime_seconds] ne {}} {
            set uptime [::tclwire::runtime::uptime_seconds]
        }
        return [status_table $active_config [dict get $response result pools] \
            [::tclwire::accounting get_threads_database] \
            [::tclwire::accounting get_connections_database] $uptime \
            [::tclwire::chore status]]
    }

    proc dispatch {line} {
        variable ps_columns
        variable connection_columns

        set words [regexp -all -inline {\S+} [string trim $line]]
        if {[llength $words] == 0} {
            return [error_message {} empty_command "empty console command"]
        }
        set command [string toupper [lindex $words 0]]
        set args [lrange $words 1 end]

        switch -exact -- $command {
            STATUS {
                if {[llength $args] != 0} {
                    return [error_message $command bad_arguments "STATUS accepts no arguments"]
                }
                if {[catch {status_message} message]} {
                    return [error_message $command status_unavailable $message]
                }
                return $message
            }
            PS {
                if {[catch {parse_ps_args {*}$args} message]} {
                    return [error_message $command bad_arguments \
                        $message]
                }
                return [table_message $command $ps_columns [ps_rows $message]]
            }
            CONN {
                if {[catch {parse_connection_args {*}$args} message]} {
                    return [error_message $command bad_arguments \
                        $message]
                }
                return [connection_table $message]
            }
            CWORK {
                variable connection_worker_columns
                if {[llength $args] != 0} {
                    return [error_message $command bad_arguments \
                        "CWORK accepts no arguments"]
                }
                return [table_message $command $connection_worker_columns \
                    [connection_worker_rows]]
            }
            SERVICES {
                variable service_columns
                if {[llength $args] != 0} {
                    return [error_message $command bad_arguments \
                        "SERVICES accepts no arguments"]
                }
                return [table_message $command $service_columns [service_rows]]
            }
            SERVERCONF {
                variable conf_columns
                if {[llength $args] != 0} {
                    return [error_message $command bad_arguments \
                        "SERVERCONF accepts no arguments"]
                }
                return [table_message $command $conf_columns [conf_rows] \
                    [dict create] [dict create configuration [configuration_metadata]]]
            }
            DIAG {
                variable diagnostic_columns
                if {[llength $args] != 0} {
                    return [error_message $command bad_arguments \
                        "DIAG accepts no arguments"]
                }
                return [table_message $command $diagnostic_columns \
                    [::tclwire::diagnostics rows]]
            }
            SHUT {
                if {[llength $args] != 0} {
                    return [error_message $command bad_arguments \
                        "SHUT accepts no arguments"]
                }
                return [ok_message $command "shutdown requested"]
            }
            LOGROTATE {
                if {[llength $args] != 0} {
                    return [error_message $command bad_arguments \
                        "LOGROTATE accepts no arguments"]
                }
                if {[catch {::tclwire::logger rotate} message]} {
                    return [error_message $command logger_error $message]
                }
                return [ok_message $command "logs reopened"]
            }
            default {
                return [error_message $command unknown_command \
                    "unknown console command: $command"]
            }
        }
    }

    namespace export configure dispatch error_message ok_message table_message \
        ps_rows connection_rows connection_worker_rows service_rows conf_rows
    namespace ensemble create
}

package provide tclwire::console::protocol 0.1
