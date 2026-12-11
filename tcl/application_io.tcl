# application_io.tcl --
#
# Transaction-scoped output bridge used by Content Generator Agents.

package require tclwire::http::errors       0.1
package require Thread
package require tclwire::constants          0.1
package require tclwire::body_transfer      0.1
package require tclwire::logger::client     0.1

namespace eval ::tclwire {}

namespace eval ::tclwire::io {
    # Each registration contains {MIME-type append-application-charset}.
    # Seed the registry at package load; it persists across transactions.

    # this is a dictionary of the most common mime types. For
    # speed we map file types to their corresponding mime type
    # using this data and resort to tcllib's mime package only
    # for more exotic file types.
    # The dictionary values are 2 element lists conveying the
    #
    #  - mime type
    #  - boolean (0 for binaries, 1 for text files). This flas is
    #    used to control charset specification in HTTP headers
    #    

    variable mime_types {
        .css  {text/css 1}
        .gif  {image/gif 0}
        .htm  {text/html 1}
        .html {text/html 1}
        .ico  {image/x-icon 0}
        .jpg  {image/jpeg 0}
        .jpeg {image/jpeg 0}
        .js   {text/javascript 1}
        .json {application/json 1}
        .md   {text/markdown 1}
        .pdf  {application/pdf 0}
        .png  {image/png 0}
        .svg  {image/svg+xml 1}
        .tcl  {text/plain 1}
        .txt  {text/plain 1}
        .webp {image/webp 0}
        .xml  {application/xml 1}
    }
    variable active                 0
    variable response_state         inactive
    variable connection_thread_id   {}
    variable connection_agent_id    {}
    variable transaction_id         {}
    variable output_sequence        0
    variable output_buffer          {}
    variable output_body_mode       {}
    variable response_metadata      {}
    variable err_headers_out        {}
    variable application_request    {}
    variable application_object     {}
    variable response_prepared      0
    variable delegated_source       0

    proc begin {thread_id agent_id tx_id} {
        variable err_headers_out
        variable delegated_source
        variable active
        variable response_state
        variable connection_thread_id
        variable connection_agent_id
        variable transaction_id
        variable output_sequence
        variable output_buffer
        variable output_body_mode
        variable response_metadata
        variable application_request
        variable application_object
        variable response_prepared

        if {$active} {
            error "an application output transaction is already active"
        }
        set err_headers_out {}
        set connection_thread_id $thread_id
        set connection_agent_id  $agent_id
        set transaction_id       $tx_id
        set output_sequence      0
        set output_buffer        $::tclwire::constants::empty_bytearray
        set output_body_mode     {}
        set response_metadata    [dict create status     200     \
                                              reason     OK      \
                                              headers    {}      \
                                              body_mode  text    \
                                              encoding   {}]
        set application_request {}
        set application_object  {}
        set response_prepared   0
        set delegated_source    0
        set response_state      open
        set active              1
        return
    }

    proc end {} {
        variable err_headers_out
        variable active
        variable response_state
        variable connection_thread_id
        variable connection_agent_id
        variable transaction_id
        variable output_sequence
        variable output_buffer
        variable output_body_mode
        variable response_metadata
        variable application_request
        variable application_object
        variable response_prepared

        set err_headers_out {}
        set active 0
        set response_state inactive
        set connection_thread_id {}
        set connection_agent_id {}
        set transaction_id {}
        set output_sequence 0
        set output_buffer $::tclwire::constants::empty_bytearray
        set output_body_mode {}
        set response_metadata {}
        set application_request {}
        set application_object {}
        set response_prepared 0
        return
    }

    proc context {} {
        variable active
        variable response_state
        variable connection_thread_id
        variable connection_agent_id
        variable transaction_id

        return [dict create active              $active \
                            response_state      $response_state \
                            connection_thread_id $connection_thread_id \
                            connection_agent_id $connection_agent_id \
                            transaction_id      $transaction_id]
    }

    proc send_event {type {data {}} {flags {}}} {
        variable active
        variable response_state
        variable connection_thread_id
        variable connection_agent_id
        variable transaction_id
        variable output_sequence

        if {!$active} {
            error "no application output transaction is active"
        }
        if {$response_state ne "open"} {
            return {}
        }
        if {$type eq "http_header"} {
            if {[response_is_prepared]} {
                error "HTTP response metadata is immutable after preparation"
            }
            record_header_event $flags
        }
        if {![::thread::exists $connection_thread_id]} {
            error "connection-agent thread is no longer available"
        }

        set event [dict create  type            $type \
                                transaction_id  $transaction_id \
                                output_sequence [incr output_sequence] \
                                stream          stdout \
                                data            $data \
                                flags           $flags]

        ::thread::send -async $connection_thread_id \
                [list ::tclwire::route_application_output   $connection_agent_id \
                                                            $transaction_id \
                                                            $event]
        return $event
    }

    # Bind the Application contract and request for this transaction. The
    # bridge calls the contract methods at the output commitment boundary.
    proc configure_application {application request} {
        variable active
        variable application_object
        variable application_request
        if {!$active} {
            error "no application output transaction is active"
        }
        if {[response_is_prepared]} {
            error "application context is immutable after response preparation"
        }
        set application_object $application
        set application_request $request
        return
    }

    proc require_application {} {
        variable application_object
        variable application_request
        if {$application_object eq {} || $application_request eq {}} {
            error "no application context is configured"
        }
        return
    }

    proc response_descriptor {} {
        variable active
        variable response_metadata
        if {!$active} {
            error "no application output transaction is active"
        }
        return $response_metadata
    }

    proc response_is_prepared {} {
        variable response_prepared
        return $response_prepared
    }

    proc header_pairs {headers} {
        set pairs {}
        foreach header $headers {
            if {![regexp {^([^:]+):\s*(.*)$} $header -> name value]} {
                error "invalid HTTP response header"
            }
            lappend pairs [list [string trim $name] $value]
        }
        return $pairs
    }

    proc response_headers {headers} {
        set formatted {}
        foreach header $headers {
            if {[llength $header] != 2} {
                error "response descriptor headers must be name/value pairs"
            }
            lassign $header name value
            if {![regexp {^[A-Za-z0-9!#$%&'*+.^_`|~-]+$} $name] ||
                    [string first "\r" $value] >= 0 ||
                    [string first "\n" $value] >= 0} {
                error "invalid HTTP response header"
            }
            lappend formatted "$name: $value"
        }
        return $formatted
    }

    # Separate from response_metadata so replacing a response cannot erase it.
    proc retained_headers {} {
        variable err_headers_out
        return $err_headers_out
    }

    # header_change is the validated payload of an http_header output event.
    # Its optional table selects err_headers_out instead of ordinary headers.
    # The HTTP helper has already rejected invalid names and CR/LF values.
    # Record the operation locally; retained fields remain separate from the
    # ordinary descriptor passed to prepare_response.
    proc record_header_event {header_change} {
        variable response_metadata
        variable err_headers_out
        set action [dict get $header_change action]
        set name [dict get $header_change name]
        set retained [expr {[dict exists $header_change table] &&
            [dict get $header_change table] eq "err_headers_out"}]
        set headers [expr {$retained ? $err_headers_out : [dict get $response_metadata headers]}]
        set updated {}
        foreach header $headers {
            if {$action in {set remove} &&
                    [string equal -nocase [lindex $header 0] $name]} {
                continue
            }
            lappend updated $header
        }
        if {$action in {set add}} {
            lappend updated [list $name [dict get $header_change value]]
        }
        if {$retained} {
            set err_headers_out $updated
        } else {
            dict set response_metadata headers $updated
        }
        return
    }

    proc streaming_response {} {
        variable response_metadata
        foreach header [concat [dict get $response_metadata headers] [retained_headers]] {
            if {[string equal -nocase [lindex $header 0] Transfer-Encoding] &&
                    [string equal -nocase [string trim [lindex $header 1]] chunked]} {
                return 1
            }
        }
        return 0
    }

    # Tcl's eq/ne operators compare value representations, while dictionary
    # key order is not semantically significant. Response headers themselves
    # remain ordered because they are one field value (a list) and are compared
    # as such.
    proc same_dictionary {left right} {
        if {[dict size $left] != [dict size $right]} {
            return 0
        }
        dict for {key value} $left {
            if {![dict exists $right $key] ||
                    [dict get $right $key] ne $value} {
                return 0
            }
        }
        return 1
    }

    proc prepare_response {} {
        variable application_request
        variable application_object
        variable response_prepared
        variable response_metadata

        if {$response_prepared} {
            return
        }
        require_application
        set replacement [$application_object prepare_response $application_request $response_metadata]

        if {[catch {dict size $replacement}] ||
            ![dict exists $replacement status]} {
            error "prepare_response must return a response descriptor"
        }
        set replacement [dict merge $response_metadata $replacement]
        if {![same_dictionary $replacement $response_metadata]} {
            set headers [response_headers [dict get $replacement headers]]
            set response_metadata $replacement
            send_event response {} [dict create status [dict get $replacement status] \
                                                reason [dict get $replacement reason] \
                                                headers $headers \
                                                body_mode [dict get $replacement body_mode] \
                                                encoding [dict get $replacement encoding]]
        }
        set response_prepared 1
        return
    }

    proc response {status reason headers {body_mode text} {encoding {}}} {
        variable active
        variable response_metadata
        variable response_prepared

        if {!$active} {
            error "no application output transaction is active"
        }
        if {![accepting_output]} {
            return
        }
        if {$response_prepared} {
            error "HTTP response metadata is immutable after preparation"
        }
        set response_metadata [dict create  status      $status \
                                            reason      $reason \
                                            headers     [header_pairs $headers] \
                                            body_mode   $body_mode \
                                            encoding    $encoding]

        send_event response {} [dict create status      $status     \
                                            reason      $reason     \
                                            headers     $headers    \
                                            body_mode   $body_mode  \
                                            encoding    $encoding]
        return
    }

    proc out {data {body_mode text}} {
        variable delegated_source
        variable active
        variable output_buffer
        variable output_body_mode
        variable response_metadata

        if {!$active} {
            error "no application output transaction is active"
        }
        if {![accepting_output]} {
            return
        }
        if {$delegated_source} {
            error "output cannot be mixed with a delegated download"
        }
        if {$output_body_mode eq {}} {
            set output_body_mode $body_mode
        } elseif {$output_body_mode ne $body_mode} {
            variable transaction_id
            # Log at detection, even if the application catches the error.
            # Preserve the original error and buffer if logging is unavailable.
            set details [join [list \
                "reason=application output buffer cannot mix body modes" \
                "transaction_id=[::tclwire::logger::log_value $transaction_id]" \
                "buffered_body_mode=[::tclwire::logger::log_value $output_body_mode]" \
                "attempted_body_mode=[::tclwire::logger::log_value $body_mode]"] " "]
            if {[catch {
                ::tclwire::logger::log_error application_output $details error
            }]} {
                catch {puts stderr "application_output level=error $details"}
            }
            error "application output buffer cannot mix body modes"
        }
        append output_buffer $data
        if {[dict get $response_metadata body_mode] eq "text"} {
            dict set response_metadata body_mode $body_mode
        }
        return
    }

    proc buffer {} {
        variable active
        variable output_buffer

        if {!$active} {
            error "no application output transaction is active"
        }
        if {![accepting_output]} {
            return
        }
        return $output_buffer
    }

    proc discard_buffer {} {
        variable active
        variable output_buffer
        variable output_body_mode

        if {!$active} {
            error "no application output transaction is active"
        }
        if {![accepting_output]} {
            return
        }
        set output_buffer $::tclwire::constants::empty_bytearray
        set output_body_mode {}
        return
    }

    proc flush_buffer {} {
        variable output_buffer
        variable output_body_mode

        if {$output_buffer eq {}} {
            return
        }
        if {![accepting_output]} {
            set output_buffer $::tclwire::constants::empty_bytearray
            set output_body_mode {}
            return
        }
        send_event output $output_buffer \
            [dict create body_mode $output_body_mode]
        set output_buffer $::tclwire::constants::empty_bytearray
        set output_body_mode {}
        return
    }

    proc puts {args} {
        set nonewline 0
        if {[llength $args] > 0 && [lindex $args 0] eq "-nonewline"} {
            set nonewline 1
            set args [lrange $args 1 end]
        }
        if {[llength $args] == 1} {
            set data [lindex $args 0]
        } elseif {[llength $args] == 2 && [lindex $args 0] eq "stdout"} {
            set data [lindex $args 1]
        } else {
            error {wrong # args: should be "::tclwire::io::puts ?-nonewline? ?stdout? string"}
        }
        if {!$nonewline} {
            append data "\n"
        }
        out $data text
        return
    }

    # Register a single extension, including its leading dot. Later
    # registrations replace earlier ones; lookup is case-insensitive.
    proc register_mime_type {extension mime_type} {
        variable mime_types
        if {![regexp {^\.[^./\\[:space:][:cntrl:]]+$} $extension]} {
            if {[catch {
                set log_ext [::tclwire::logger::log_value $extension]
                ::tclwire::logger::log_error register_mime_type \
                    "invalid extension=$log_ext: file extension must be a single suffix beginning with a dot" error
            }]} {
                error "file extension must be a single suffix beginning with a dot"
            }
            return
        }
        if {![regexp {^[A-Za-z0-9!#$%&'*+.^_`|~-]+/[A-Za-z0-9!#$%&'*+.^_`|~-]+$} $mime_type]} {
            if {[catch {
                set log_mime_type [::tclwire::logger::log_value $mime_type]
                ::tclwire::logger::log_error register_mime_type \
                    "invalid mime_type=$log_mime_type: MIME type must be a type/subtype without parameters" error
            }]} {
                error "MIME type must be a type/subtype without parameters"
            }
            return
        }
        dict set mime_types [string tolower $extension] [list $mime_type 0]
        return
    }

    # Default MIME detection used by the Application contract.
    proc file_content_type {path {encoding utf-8}} {
        variable mime_types
        set extension [string tolower [file extension $path]]
        if {[dict exists $mime_types $extension]} {
            lassign [dict get $mime_types $extension] mime_type append_charset
            if {$append_charset} {
                append mime_type "; charset=$encoding"
            }
            return $mime_type
        }

        # Load the large recognizer only when extension lookup misses. Version
        # 2 returns {descriptions mime-components extensions}; version 1 did
        # not provide MIME components.
        package require fileutil::magic::filetype 2
        if {![catch {::fileutil::magic::filetype $path} detected]} {
            set components [lindex $detected 1]
            if {[llength $components] == 2} {
                set mime_type [join $components /]
                if {[regexp {^[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+$} $mime_type]} {
                    return $mime_type
                }
            }
        }
        # Unrecognized content and failed probes retain the binary default.
        return "application/octet-stream"
    }

    proc download_file {filename {mime_type {}}} {
        variable delegated_source
        variable output_buffer
        variable application_object
        variable transaction_id
        if {![accepting_output]} {
            error "no open application output transaction"
        }
        if {$delegated_source || $output_buffer ne {} || [response_is_prepared]} {
            error "download must precede body output and response preparation"
        }

        set status 200
        set detail {}
        if {[catch {
            set filename [file normalize $filename]
            file stat $filename info
            if {$info(type) ne "file"} {
                set status 404
                set detail "source is not a regular file"
            } elseif {![file readable $filename]} {
                set status 403
                set detail "source is not readable"
            } else {
                # Probe access before committing headers; the connection agent
                # will reopen and verify the source when it starts the transfer.
                set source [open $filename rb]
                close $source
                set filesize $info(size)
            }
        } failure_message options]} {
            set detail $failure_message
            set status 500
            if {[dict exists $options -errorcode]} {
                switch -- [lindex [dict get $options -errorcode] 1] {
                    ENOENT - ENOTDIR { set status 404 }
                    EACCES - EPERM { set status 403 }
                }
            }
        }
        set fields [list "transaction_id=[::tclwire::logger::log_value $transaction_id]" \
            "filename=[::tclwire::logger::log_value $filename]" "status=$status"]
        if {$status != 200} {
            lappend fields "reason=[::tclwire::logger::log_value $detail]"
            catch {::tclwire::logger::log_error download_file [join $fields " "] error}
            # Do not disclose the server's filesystem path in the error body.
            set failure [::tclwire::http::errors response $status \
                [dict create path [file tail $filename]]]
            dict with failure {
                response $status $reason $headers $body_mode $encoding
                out $body $body_mode
            }
            return
        }
        if {$mime_type eq {}} {
            require_application
            set mime_type [$application_object content_type $filename]
        }
        set basename [file tail $filename]
        regsub -all {[\x00-\x1f\x7f]} $basename _ basename
        set basename [string map [list "\\" "\\\\" "\"" "\\\""] $basename]
        set headers [response_headers [list \
            [list Content-Type $mime_type] \
            [list Content-Disposition "attachment; filename=\"$basename\""]]]
        response 200 OK $headers binary
        download [dict create filename $filename filesize $filesize]
        lappend fields "filesize=$filesize" \
            "content_type=[::tclwire::logger::log_value $mime_type]" "event=delegated"
        catch {::tclwire::logger::log_error download_file [join $fields " "] debug}
        return
    }

    # A download supplies the entire response body. For channel sources a
    # successful thread transfer consumes ownership, even if the response is
    # subsequently rejected or its connection has already disappeared.
    proc download {descriptor} {
        variable delegated_source
        variable output_buffer
        variable response_metadata
        variable connection_thread_id
        if {![accepting_output]} {
            error "no open application output transaction"
        }
        if {$delegated_source || $output_buffer ne {} || [response_is_prepared]} {
            error "download must precede body output and response preparation"
        }
        set descriptor [::tclwire::transfer::validate $descriptor]
        dict set response_metadata body_mode binary
        prepare_response
        set transferred 0
        if {[dict exists $descriptor channel]} {
            set source [dict get $descriptor channel]
            # Validate locally before handing the resource to another thread.
            chan configure $source -translation binary -encoding binary
            chan event $source readable {}
            catch {chan event $source writable {}}
            if {$connection_thread_id ne [::thread::id]} {
                ::thread::transfer $connection_thread_id $source
            }
            set transferred 1
        }
        set delegated_source 1
        try {
            send_event download {} $descriptor
        } on error {message options} {
            if {$transferred} {
                catch {::thread::send $connection_thread_id [list close $source]}
            }
            return -options $options $message
        }
        return
    }

    proc flush {{channel_event_flags {}}} {
        variable active
        variable delegated_source
        if {!$active} {
            error "no application output transaction is active"
        }
        if {![accepting_output]} {
            return
        }
        if {$delegated_source} { return }
        set channel_event_flags [dict merge [dict create auto_chunked_on_flush 0] $channel_event_flags]
        if {[dict get $channel_event_flags auto_chunked_on_flush] || [streaming_response]} {
            prepare_response
        }
        flush_buffer
        send_event flush {} $channel_event_flags
        return
    }

    proc complete {} {
        variable active
        variable response_state

        if {!$active} {
            error "no application output transaction is active"
        }
        if {$response_state ne "open"} {
            return
        }
        prepare_response
        flush_buffer
        send_event complete
        set response_state completed
        return
    }

    proc close_connection {} {
        variable active
        variable response_state
        variable output_buffer
        variable output_body_mode

        if {!$active} {
            error "no application output transaction is active"
        }
        if {$response_state ne "open"} {
            return
        }
        set output_buffer $::tclwire::constants::empty_bytearray
        set output_body_mode {}
        send_event close_connection
        set response_state completed
        return
    }

    proc fail {message} {
        variable active
        if {!$active} {
            error "no application output transaction is active"
        }
        if {![accepting_output]} {
            return
        }
        send_event error $message
        return
    }

    proc accepting_output {} {
        variable active
        variable response_state
        return [expr {$active && $response_state eq "open"}]
    }

    namespace export begin end context response out buffer \
                     discard_buffer puts flush complete download download_file \
                     close_connection fail configure_application \
                     response_descriptor response_is_prepared register_mime_type
    namespace ensemble create
}

package provide tclwire::application::io 0.1
