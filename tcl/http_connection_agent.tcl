# http_connection_agent.tcl --
#
# HTTP specialization of the protocol-independent ConnectionAgent.

package require Thread
package require tclwire::accounting 1.2
package require tclwire::http::message 0.1
package require tclwire::transaction_descriptor 0.1
package require TclOO
package require tclwire::body_transfer      0.1
package require tclwire::connection_agent   0.1
package require tclwire::http::protocol     0.1
package require tclwire::http::errors       0.1
package require tclwire::http::multipart    0.1
package require tclwire::http::forwarded    0.1
package require tclwire::application_dispatcher 0.1
package require tclwire::logger::client     0.1

namespace eval ::tclwire {}

oo::class create ::tclwire::HttpConnectionAgent {
    superclass ::tclwire::ConnectionAgent

    variable protocol_session application_dispatcher closed channel connection_key
    variable next_transaction_id default_encoding log_protocol log_service_id
    variable upload_area max_request_bytes max_header_bytes
    variable dump_multipart_requests
    variable request_memory_threshold request_bytes
    variable trusted_proxy_networks
    variable request_head
    variable request_prefix
    variable continue_response_sent
    variable loggers
    variable body_transfer download_source download_application_complete

    constructor {conn_channel id host port args} {
        set body_transfer {}
        set download_source {}
        set download_application_complete 0
        array set options {
            -applicationconfig          {}
            -connectionkey              {}
            -protocol                   http
            -serviceid                  {}
            -uploadarea                 /tmp
            -maxrequestbytes            16777216
            -maxheaderbytes             65536
            -requestmemorythreshold     1048576
            -trustedproxies             {}
            -dumpmultipartrequests      0
        }
        foreach {name value} $args {
            if {![info exists options($name)]} {
                error "unknown option: $name"
            }
            set options($name) $value
        }
        if {$options(-applicationconfig) eq {}} {
            error "HTTP connection agent requires application configuration"
        }
        if {$options(-connectionkey) eq {}} {
            error "HTTP connection agent requires connection key"
        }
        set trusted_proxy_networks [::tclwire::http::forwarded compile_trusted_proxies $options(-trustedproxies)]

        next $conn_channel $id $host $port $options(-connectionkey)
        set protocol_threshold $options(-requestmemorythreshold)
        if {$options(-uploadarea) eq {}} {
            set protocol_threshold $options(-maxrequestbytes)
        }
        set protocol_session [::tclwire::HttpProtocolSession new \
                                                            -bodythreshold  $protocol_threshold         \
                                                            -spooldirectory $options(-uploadarea)       \
                                                            -maxbodybytes   $options(-maxrequestbytes)  \
                                                            -secure [expr {$options(-protocol) eq "https"}]]

        # Pivotal object: it selects the HTTP application based on the Host: header

        set application_dispatcher [::tclwire::ApplicationDispatcher new $options(-applicationconfig)]
        set default_application    [dict get $options(-applicationconfig) default_application]
        set default_encoding       [dict get [$application_dispatcher application $default_application] \
                                                                                              encoding]
        set log_protocol    $options(-protocol)
        set log_service_id  [expr { $options(-serviceid) eq {} ? $options(-protocol) : $options(-serviceid) }]
        set loggers         [dict create $log_service_id [::tclwire::logger::Client new $log_service_id]]
        set upload_area     $options(-uploadarea)
        if {![string is boolean -strict $options(-dumpmultipartrequests)]} {
            error "-dumpmultipartrequests must be a boolean"
        }
        set dump_multipart_requests [expr {!!$options(-dumpmultipartrequests)}]
        foreach {option variable_name} {
            -maxrequestbytes max_request_bytes
            -maxheaderbytes  max_header_bytes
        } {
            if {![string is integer -strict $options($option)] || $options($option) < 1} {
                error "$option must be a positive integer"
            }
            set $variable_name $options($option)
        }
        if {![string is integer -strict $options(-requestmemorythreshold)] || $options(-requestmemorythreshold) < 0} {
            error "-requestmemorythreshold must be a non-negative integer"
        }
        set request_memory_threshold $options(-requestmemorythreshold)
        set next_transaction_id      0
        set request_bytes            0
        set request_head             0
        set request_prefix           {}
        set continue_response_sent   0
        my start
    }

    destructor {
        my close
        catch {$application_dispatcher destroy}
        catch {$protocol_session destroy}
        dict for {client logger} $loggers {
            catch {$logger destroy}
        }
        next
    }

    method close {} {
        if {[info exists body_transfer] && [info object isa object $body_transfer]} {
            $body_transfer destroy
            set body_transfer {}
        }
        set download_source {}
        next
    }

    method transfer_status {} {
        if {![info object isa object $body_transfer]} { return {} }
        return [$body_transfer status]
    }

    # start_download --
    #
    # Start an asynchronous, known-length download as the entire HTTP response
    # body. Arguments:
    #
    #   transaction   Current TransactionDescriptor object whose response
    #                 metadata and transfer state are updated.
    #   download_spec Dictionary describing either of these download sources:
    #                   file:    filename <absolute-path> filesize <bytes>
    #                            ?range {first last}?
    #                   channel: channel <channel-name> length <bytes>
    #                 Both forms accept the optional field blocksize <bytes>.
    #
    # Byte counts and range offsets are non-negative integers. The range is
    # inclusive, and blocksize defaults to 65536 bytes.

    method start_download {transaction download_spec} {
        if {[info object isa object $body_transfer] ||
            [$transaction get response_state] ne "preparing" ||
            [$transaction get response_body] ne {}} {
            error "download must be the entire response body"
        }
        set download_spec [::tclwire::transfer::validate $download_spec]
        if {[llength [my response_header_values $transaction Transfer-Encoding]]} {
            error "known-length downloads cannot use Transfer-Encoding"
        }
        set status [$transaction get response_status]
        if {$status < 200 || $status in {204 205 304}} {
            error "this HTTP status does not permit a download body"
        }
        set source_fp {}
        set opened_source 0
        set adopted 0
        try {
            if {[dict exists $download_spec filename]} {
                set filename [dict get $download_spec filename]
                if {![file isfile $filename]} { error "download source is not a regular file" }
                set source_fp [open $filename rb]
                set opened_source 1

                # Inspect the opened file, rather than trusting a size supplied
                # by the application or a path stat performed before open.
                seek $source_fp 0 end
                set size [tell $source_fp]
                if {$size != [dict get $download_spec filesize]} {
                    error "download filesize does not match the opened file"
                }

                set first  0
                set length $size
                if {[dict exists $download_spec range]} {
                    if {$status ni {200 206}} {
                        error "file ranges require HTTP status 200 or 206"
                    }
                    lassign [dict get $download_spec range] first last
                    set length [expr {$last - $first + 1}]
                    set content_range "bytes $first-$last/$size"
                    set existing [my response_header_values $transaction Content-Range]
                    if {[llength $existing] && $existing ne [list $content_range]} {
                        error "Content-Range disagrees with download range"
                    }
                    my apply_header_event $transaction \
                        [dict create action set name Content-Range value $content_range]
                    $transaction set response_status 206
                    $transaction set response_reason {Partial Content}
                }
                seek $source_fp $first start
            } else {
                set source_fp [dict get $download_spec channel]
                set length [dict get $download_spec length]
            }
            set lengths [my response_header_values $transaction Content-Length]
            if {[llength $lengths] > 1} { error "duplicate Content-Length on download" }
            if {[llength $lengths]} {
                set declared [lindex $lengths 0]
                if {![regexp {^[0-9]+$} $declared] ||
                     [string trimleft $declared 0] ne [string trimleft [expr {$length + 0}] 0]} {
                    error "Content-Length disagrees with download length"
                }
            }
            my apply_header_event $transaction \
                    [dict create action set name Content-Length value [expr {$length + 0}]]
            $transaction set response_body_mode binary

            # assuming that response_status, response_reason and response_headers
            # properties are all defined in the transaction object

            foreach v {response_status response_reason} {
                set $v [$transaction get $v]
            }
            set response_headers [my effective_response_headers $transaction]
            set head [$protocol_session build_response  $response_status    \
                                                        $response_reason {} \
                                                        binary $response_headers binary 1]

            set count [expr {[my head_only $transaction] ? 0 : $length}]
            set body_transfer [::tclwire::BodyTransfer new $source_fp $channel $count \
                                    [dict get $download_spec blocksize] \
                                    [namespace code [list my download_progress [$transaction id]]]]
            set download_source $source_fp
            set adopted 1
            set download_application_complete 0

            # Commitment precedes writing: a transport failure must never
            # trigger an attempted replacement HTTP response.
            $transaction set response_state committed
            if {![my write_output $head 1]} { return }
            $body_transfer start
        } finally {
            if {!$adopted && $opened_source} { catch {close $source_fp} }
        }
    }

    # start_download registers this callback with BodyTransfer, binding the
    # transaction id.  BodyTransfer invokes it in the connection thread and
    # appends its status dictionary as progress:
    #
    #   state         copying, completed or failed for these notifications
    #   length        total body bytes requested (zero for HEAD)
    #   copied_bytes  cumulative bytes reported by asynchronous fcopy callbacks
    #   error         failure description, or empty when no failure occurred
    #
    # These are transfer observations, not application-output events.
    # BodyTransfer also has ready, draining and cancelled states, but does not
    # notify this callback in those states.  completed means the requested
    # bytes were copied and Tcl's output buffer drained; it does not establish
    # that the peer application has received or consumed them.

    method download_progress {transaction_id progress} {
        # Resolve the id against the current transaction.  Ignore a late
        # notification if that transaction has already finished or disappeared.
        set transaction [my transaction_for $transaction_id]
        if {![info object isa object $transaction]} { return }

        # response_bytes stores the previous cumulative body-byte count.
        # HTTP headers are excluded.  Only the difference belongs in the
        # connection-wide bytes_out counter, including on a partial failure.
        set bytes [dict get $progress copied_bytes]
        set delta [expr {$bytes - [$transaction get response_bytes]}]
        $transaction set response_bytes $bytes
        if {$delta > 0} {
            # Accounting is best effort: a missing connection record must not
            # prevent transfer handling.  Renew the idle timeout only when
            # additional body bytes have actually been reported.
            catch {
                set record [::tclwire::accounting get_connection_record $connection_key]
                ::tclwire::accounting update_connection $connection_key \
                    [dict create bytes_out [expr {[dict get $record bytes_out] + $delta}]]
            }
            my refresh_timeout
        }
        if {[dict get $progress state] eq "failed"} {
            # The download response is already committed.  Abort logs the
            # transfer's error and closes the connection without a replacement
            # HTTP error response.
            my abort_application_response $transaction_id \
                                          $transaction \
                                          [dict get $progress error]
        } elseif {[dict get $progress state] eq "completed"} {
            # Transfer completion and the application's complete event may
            # arrive in either order.  finish_download checks both the current
            # BodyTransfer status and download_application_complete before
            # finalizing the transaction; the application event calls it too.
            my finish_download $transaction_id
        }
    }

    method finish_download {transaction_id} {
        if {!$download_application_complete ||
                [dict get [$body_transfer status] state] ne "completed"} { return }
        set transaction [my transaction_for $transaction_id]
        if {![info object isa object $transaction]} { return }
        $transaction set response_state complete
        set descriptor [my finish_transaction $transaction_id]
        catch {
            ::tclwire::accounting update_connection $connection_key \
                [dict create current_transaction_id {} current_command {}]
        }
        my log_request $descriptor [dict get $descriptor response_status] \
            [dict get $descriptor response_bytes]
        my close
    }

    method logger_for_client {client} {
        if {![dict exists $loggers $client]} {
            dict set loggers $client [::tclwire::logger::Client new $client]
        }
        return [dict get $loggers $client]
    }

    method readable {} {
        set read_limit [expr {$max_request_bytes - $request_bytes + 1}]
        set chunk [my read_available [expr {max(1, min(65536, $read_limit))}]]
        if {$chunk eq {} || $closed} {
            return
        }
        my clear_input_buffer
        if {([string first " " $request_prefix]) < 0 &&
            ([string length $request_prefix] < 16)} {
            append request_prefix \
                [string range $chunk 0 15-[string length $request_prefix]]
            set request_head [regexp {^HEAD[ \t]} $request_prefix]
        }
        incr request_bytes [string length $chunk]
        if {$request_bytes > $max_request_bytes} {
            my send_error 413 {} $request_head
            return
        }
        if {[catch {
            set result [$protocol_session feed $chunk]
        } message options]} {
            if {[dict exists $options -errorcode] &&
                [dict get $options -errorcode] eq {TCLWIRE HTTP BODY_TOO_LARGE}} {
                my send_error 413 {} $request_head
            } else {
                my send_error 400 {} $request_head
            }
            return
        }
        if {[dict get $result method] ne {}} {
            set request_head [expr {[dict get $result method] eq "HEAD"}]
        }

        # we protect the server from malformed abnormal headers by
        # establishing a reasonable headers max length (max_header_bytes)

        if {[dict get $result header_size] > $max_header_bytes} {
            my send_error 431 {} $request_head
            return
        }

        if {[dict get $result status] eq "need_more"} {

            # Again we protect the server from resource depletion by
            # establishing a maximum message size (max_request_bytes)

            if {[dict get $result declared_request_size] > $max_request_bytes} {
                my send_error 413 {} $request_head
                return
            }
            if {[dict get $result phase] eq "headers" && ($request_bytes > $max_header_bytes)} {
                my send_error 431 {} $request_head
            }
            if {[dict get $result phase] eq "body"} {
                my send_continue_response_if_needed
            }
            return
        }

        set request_d [dict get $result descriptor]
        chan event $channel readable {}
        my handle_request_descriptor $request_d
    }

    method build_request_descriptor {request_data} {
        if {[catch {dict get $request_data method}]} {
            set descriptor [$protocol_session parse_request $request_data]
        } else {
            set descriptor $request_data
        }

        if {([dict get $descriptor body_storage] eq "in_memory") && ($upload_area ne {}) && 
            [dict exists $descriptor headers content-type]} {

            set content_type [dict get $descriptor headers content-type]
            set content_info [::tclwire::http::message parse_content_type $content_type]

            if {[string match multipart/* [dict get $content_info media_type]]} {
                set parts [::tclwire::http::multipart parse $content_type [dict get $descriptor body]]
                set parts [::tclwire::http::multipart store_files $parts $upload_area]

                dict set descriptor multipart_parts $parts
                if {[dict exists $descriptor body]} {
                    dict unset descriptor body
                }
                dict set descriptor body_media multipart
                dict set descriptor body_storage decomposed
            }
        }
        set peer [my peer]
        dict set descriptor protocol $log_protocol
        dict set descriptor connection_id [my connection_id]
        dict set descriptor remote_host [dict get $peer host]
        dict set descriptor remote_port [dict get $peer port]
        set forwarded_header {}
        if {[dict exists $descriptor headers x-forwarded-for]} {
            set forwarded_header \
                [dict get $descriptor headers x-forwarded-for]
        }
        set client [::tclwire::http::forwarded resolve_client \
            [dict get $peer host] $forwarded_header $trusted_proxy_networks]
        dict set descriptor forwarded_for [dict get $client forwarded_for]
        dict set descriptor client_host [dict get $client client_host]
        return $descriptor
    }

    method request_host {request_descriptor} {
        if {![dict exists $request_descriptor headers host]} {
            return {}
        }
        set host [string tolower [string trim [dict get $request_descriptor headers host]]]
        if {[regexp {^\[([^\]]+)\](?::[0-9]+)?$} $host -> address]} {
            return $address
        }
        regsub {:[0-9]+$} $host {} host
        return $host
    }

    method cleanup_request_body {request_d} {
        if {[dict exists $request_d body_storage] &&
                [dict get $request_d body_storage] eq "spooled_file" &&
                [dict exists $request_d body_path]} {
            catch {file delete [dict get $request_d body_path]}
        }
        return
    }

    method dispatch_request_descriptor {request_d} {
        my clear_input_buffer
        catch {
            ::tclwire::accounting set_thread_http_host \
                [::thread::id] [my request_host $request_d]
        }

        set transaction_id [incr next_transaction_id]
        dict set request_d transaction_id       $transaction_id
        dict set request_d connection_thread_id [::thread::id]
        dict set request_d connection_agent_id  [self]
        catch {
            ::tclwire::accounting increment_connection_request_count \
                $connection_key \
                [dict create \
                    current_transaction_id $transaction_id \
                    current_command [dict get $request_d method]]
        }

        my begin_transaction $transaction_id $request_d
        set transaction [my transaction_for $transaction_id]
        $transaction set response_body      {}
        $transaction set response_status    200
        $transaction set response_reason    OK
        $transaction set response_headers   {}
        $transaction set err_headers_out    {}
        $transaction set response_body_mode text
        # Implicit responses start as text, but the first output event may
        # switch this to binary before any metadata or body bytes are committed.
        $transaction set response_body_mode_explicit 0
        $transaction set response_state     preparing
        $transaction set response_bytes     0
        $transaction set output_sequence    0
        if {[catch {
            set dispatch_info [$application_dispatcher dispatch [$transaction snapshot]]
        } message]} {
            set request_d [my finish_transaction $transaction_id]
            if {[dict exists $request_d multipart_parts]} {
                ::tclwire::http::multipart cleanup_files \
                    [dict get $request_d multipart_parts]
            }
            my cleanup_request_body $request_d
            if {[string match "no application is configured for Host *" $message]} {
                my log_request $request_d 404 0
                my send_error 404 [dict create path [dict get $request_d path]] \
                                  [my head_only $request_d]
            } else {
                my log_request $request_d 503 0
                my send_error 503 {} [my head_only $request_d]
            }
            return {}
        }
        $transaction set application_id       [dict get $dispatch_info application_id]
        $transaction set application_pool_key [dict get $dispatch_info pool_key]
        $transaction set response_encoding    [dict get $dispatch_info encoding]
        return [$transaction snapshot]
    }

    method handle_request_descriptor {request_d} {
        my dump_multipart_descriptor $request_d
        if {[catch {
            set request_d [my build_request_descriptor $request_d]
        }]} {
            my cleanup_request_body $request_d
            my log_request {} 400 0
            my send_error 400 {} [expr {[dict get $request_d method] eq "HEAD"}]
            return {}
        }
        return [my dispatch_request_descriptor $request_d]
    }

    method dump_multipart_descriptor {request_d} {
        if {!$dump_multipart_requests ||
                ![dict exists $request_d headers content-type]} {
            return
        }
        if {[catch {
            set content_info [::tclwire::http::message parse_content_type \
                [dict get $request_d headers content-type]]
            set is_multipart [string match multipart/* \
                [dict get $content_info media_type]]
        }] || !$is_multipart} {
            return
        }
        catch {
            puts stderr "--- TclWire HTTP multipart request dump ([dict get $request_d body_size] body bytes) ---"
            puts stderr "[dict get $request_d method] [dict get $request_d target] HTTP/[dict get $request_d version]"
            dict for {name value} [dict get $request_d headers] {
                puts stderr "$name: $value"
            }
            puts stderr {}
            if {[dict get $request_d body_storage] eq "in_memory"} {
                puts -nonewline stderr [dict get $request_d body]
            } elseif {[dict get $request_d body_storage] eq "spooled_file"} {
                set dump_channel [open [dict get $request_d body_path] rb]
                try { fcopy $dump_channel stderr } finally { close $dump_channel }
            } else {
                puts stderr "<multipart body decomposed into parts>"
            }
            puts stderr "\n--- end TclWire HTTP multipart request dump ---"
            flush stderr
        }
        return
    }

    method header_name {header} {
        if {![regexp {^([^:]+):} $header -> name]} {
            error "invalid HTTP response header"
        }
        return [string trim $name]
    }

    method header_value {header} {
        if {![regexp {^[^:]+:\s*(.*)$} $header -> value]} {
            error "invalid HTTP response header"
        }
        return $value
    }

    # Retained names shadow every ordinary occurrence, case-insensitively.
    # Preserve repetitions within the winning table (for example Set-Cookie).
    method merge_response_headers {retained ordinary} {
        set names {}
        foreach header $retained {
            dict set names [string tolower [my header_name $header]] 1
        }
        set headers $retained
        foreach header $ordinary {
            if {![dict exists $names [string tolower [my header_name $header]]]} {
                lappend headers $header
            }
        }
        return $headers
    }

    # Keep both tables separate until a consumer needs the effective headers.
    method effective_response_headers {transaction} {
        set retained [$transaction get err_headers_out]
        if {[$transaction get response_status] >= 400} {
            set retained [::tclwire::http::errors::retained_headers $retained]
        }
        return [my merge_response_headers $retained [$transaction get response_headers]]
    }

    method response_header_values {transaction name} {
        set values {}
        foreach header [my effective_response_headers $transaction] {
            if {[string equal -nocase [my header_name $header] $name]} {
                lappend values [my header_value $header]
            }
        }
        return $values
    }

    method chunked_response {transaction} {
        set values [my response_header_values $transaction Transfer-Encoding]
        if {[llength $values] == 0} {
            return 0
        }
        if {[llength $values] != 1 ||
                ![string equal -nocase [string trim [lindex $values 0]] chunked]} {
            error "unsupported response Transfer-Encoding"
        }
        if {[llength [my response_header_values \
                $transaction Content-Length]] > 0} {
            error "response contains both Transfer-Encoding and Content-Length"
        }
        if {[$transaction get version] ne "1.1"} {
            error "chunked responses require HTTP/1.1"
        }
        return 1
    }

    method head_only {request_state} {
        if {[info object isa typeof \
                $request_state ::tclwire::TransactionDescriptor]} {
            set method [$request_state get method]
        } else {
            set method [dict get $request_state method]
        }
        return [expr {$method eq "HEAD"}]
    }

    method apply_header_event {transaction flags} {
        if {[$transaction get response_state] ne "preparing"} {
            error "HTTP response headers have already been sent"
        }

        set action [dict get $flags action]
        set name [dict get $flags name]
        set value {}
        if {[dict exists $flags value]} {
            set value [dict get $flags value]
        }
        if {![regexp {^[A-Za-z0-9!#$%&'*+.^_`|~-]+$} $name] ||
                [string first "\r" $value] >= 0 ||
                [string first "\n" $value] >= 0} {
            error "invalid HTTP response header"
        }

        set table response_headers
        if {[dict exists $flags table]} {
            switch -- [dict get $flags table] {
                headers_out {}
                err_headers_out { set table err_headers_out }
                default { error "unknown HTTP response header table" }
            }
        }
        set headers {}
        foreach header [$transaction get $table] {
            if {$action in {set remove} &&
                    [string equal -nocase [my header_name $header] $name]} {
                continue
            }
            lappend headers $header
        }
        switch -exact -- $action {
            set -
            add {
                lappend headers "$name: $value"
            }
            remove {}
            default {
                error "unknown HTTP header operation: $action"
            }
        }
        $transaction set $table $headers
        my chunked_response $transaction
        return
    }

    method commit_chunked_response {transaction} {
        if {[$transaction get response_state] eq "committed"} {
            return
        }
        if {![my chunked_response $transaction]} {
            error "response is not configured for chunked transfer"
        }
        set response_head [$protocol_session build_chunked_response_head \
            [$transaction get response_status] \
            [$transaction get response_reason] \
            [$transaction get response_encoding] \
            [my effective_response_headers $transaction] \
            [$transaction get response_body_mode]]
        if {![my write_output $response_head]} {
            error "failed to write HTTP response headers"
        }
        $transaction set response_state committed
        return
    }

    method enable_chunked_response_for_flush {transaction} {
        if {[$transaction get response_state] ne "preparing"} {
            return [my chunked_response $transaction]
        }
        if {[llength [my response_header_values \
                $transaction Transfer-Encoding]] > 0} {
            return [my chunked_response $transaction]
        }
        if {[llength [my response_header_values \
                $transaction Content-Length]] > 0} {
            return 0
        }
        if {[$transaction get version] ne "1.1"} {
            return 0
        }

        set headers [$transaction get response_headers]
        lappend headers "Transfer-Encoding: chunked"
        $transaction set response_headers $headers
        return [my chunked_response $transaction]
    }

    method write_chunked_response_body {transaction body body_mode} {
        my commit_chunked_response $transaction
        if {[my head_only $transaction]} {
            return
        }
        set body_bytes [$protocol_session encode_response_body \
                                          $body [$transaction get response_encoding] \
                                          $body_mode]
        set frame [$protocol_session chunk_frame $body_bytes]
        if {$frame ne {} && ![my write_output $frame]} {
            error "failed to write HTTP response chunk"
        }
        $transaction incr response_bytes [string length $body_bytes]
        return
    }

    # Preserve the reason for an application-output abort before it is converted
    # into a generic HTTP 500 or connection close.
    method log_application_response_abort {transaction reason options} {
        if {$reason eq {}} {
            return
        }
        set descriptor {}
        if {[info object isa object $transaction]} {
            set descriptor [$transaction snapshot]
        }

        set client $log_service_id
        set context [dict create service_id $log_service_id]
        if {$descriptor ne {} && [dict exists $descriptor application_id]} {
            set client [dict get $descriptor application_id]
            dict set context application_id $client
        }
        if {$descriptor ne {} && [dict exists $descriptor headers host]} {
            dict set context host [dict get $descriptor headers host]
        }

        set fields [list "reason=[::tclwire::logger::log_value $reason]"]
        foreach field {application_id transaction_id method path response_state response_body_mode} {
            if {$descriptor ne {} && [dict exists $descriptor $field]} {
                lappend fields "$field=[::tclwire::logger::log_value [dict get $descriptor $field]]"
            }
        }
        foreach {option label} {-errorcode errorcode -errorinfo errorinfo} {
            if {[dict exists $options $option]} {
                lappend fields "$label=[::tclwire::logger::log_value [dict get $options $option]]"
            }
        }

        if {[catch {
            set logger [my logger_for_client $client]
            $logger log_error application_output [join $fields " "] error $context
        }]} {
            catch {puts stderr "application_output level=error [join $fields " "]"}
        }
        return
    }

    method abort_application_response {transaction_id transaction {reason {}} {options {}}} {
        set transaction [my transaction_for $transaction_id]
        if {![info object isa object $transaction]} {
            return
        }
        my log_application_response_abort $transaction $reason $options
        set response_state [$transaction get response_state]
        set head_only [my head_only $transaction]
        set retained [$transaction get err_headers_out]
        my finish_transaction $transaction_id
        if {$response_state eq "preparing"} {
            my send_error 500 {} $head_only $retained
        } else {
            my close
        }
        return
    }

    # Consume one application-output event and translate it into changes to the
    # HTTP response associated with transaction_id.  Application code runs on
    # a content-generator thread, so it cannot manipulate this connection or
    # its protocol session directly.  ::tclwire::io::send_event instead sends
    # this method a Tcl dictionary through the connection thread's event loop.
    # A typical event dictionary has the following shape: 
    #
    #   type            output
    #   transaction_id  17
    #   output_sequence 2
    #   stream          stdout
    #   data            {Hello, world!}
    #   flags           {body_mode text}
    #
    # The transaction_id argument is supplied separately by the router.  The
    # same id is also present in events produced by application_io.tcl, while
    # 'stream' is currently protocol metadata identifying the application's
    # stdout stream.  This receiver is concerned principally with type, the
    # monotonically increasing output_sequence, data, and type-specific flags.
    #
    # The transaction object is the connection-thread-owned response state.  A
    # representative subset of its snapshot while a response is being built is:
    #
    #   transaction_id              17
    #   method                      GET
    #   version                     1.1
    #   response_state              preparing
    #   response_status             200
    #   response_reason             OK
    #   response_headers            {{Content-Type: text/plain}}
    #   response_body_mode          text
    #   response_body               {Hello, world!}
    #   response_bytes              0
    #   output_sequence             2
    #
    # response_body holds an uncommitted, non-chunked body.  response_bytes
    # counts encoded entity bytes already written by the chunked path; the two
    # values therefore describe different stages of output, not the same data.

    method application_output {transaction_id event} {
        try {
            # Ignore late events for finished transactions or older requests
            # on this socket, while still releasing their incoming channels.
            set transaction [my transaction_for $transaction_id]
            if {![info object isa object $transaction]} {
                return
            }
            my consume_application_output $transaction_id $transaction $event
        } finally {
            # A channel can arrive after its transaction was cancelled. It must
            # either be adopted by the transfer or released even for stale events.
            if {[dict exists $event flags channel]} {
                set incoming [dict get $event flags channel]
                if {$incoming ne {} && $incoming ne $download_source} {
                    catch {close $incoming}
                }
            }
        }
    }

    method consume_application_output {transaction_id transaction event} {

        # Cross-thread sends are asynchronous.  Require the exact sequence
        # assigned by ::tclwire::io::send_event so that lost, duplicated, or
        # reordered metadata/body events can never silently corrupt the HTTP
        # response. 

        # This check on the ordering is carried out before dispatch because
        # *ordering is a property of the complete event stream* 
        # irrespective of event type.

        set expected [expr {[$transaction get output_sequence] + 1}]
        if {[dict get $event output_sequence] != $expected} {

            set error_message [list "application output event sequence mismatch: expected $expected" \
                                    "received [dict get $event output_sequence]"]

            my abort_application_response $transaction_id $transaction [join $error_message ", "]
            return

        }
        $transaction set output_sequence $expected

        # This switch is the response-output state machine's dispatcher.  Its
        # arms serve four related but distinct purposes:
        #
        #   * response and http_header mutate HTTP metadata while it is still
        #     legal to do so;
        #   * output, no_body, and flush control entity-body representation,
        #     buffering, and the transition to chunked streaming;
        #   * download delegates binary body delivery to a transfer object;
        #   * complete records application completion (and waits for a
        #     delegated transfer); close_connection terminates immediately;
        #   * error and default funnel application/protocol failures through
        #     the common abort policy (a 500 before commitment, otherwise a
        #     connection close because an already-sent response cannot be
        #     replaced).
        #
        # Every event type uses the same outer dictionary shown above.
        # `data' carries body bytes/text for output or an error message for error;
        # `flags' carries the structured, event-specific control data.

        if {[info object isa object $body_transfer] &&
                [dict get $event type] ni {complete close_connection error flush}} {
            my abort_application_response $transaction_id $transaction \
                "application output cannot be mixed with a delegated download"
            return
        }

        switch -exact -- [dict get $event type] {
            download {
                if {[catch {
                        my start_download $transaction [dict get $event flags]
                    } message options]} {
                    my abort_application_response $transaction_id $transaction $message $options
                }
            }
            response {

                # Replace the complete response descriptor.  For example:
                #
                #   flags {status 201 reason Created
                #          headers {{Content-Type: application/json}
                #                   {Content-Length: 12}}
                #          body_mode text encoding utf-8}
                #
                # Headers in this event are a list of already formatted HTTP
                # header lines, not the request-header dictionary used in a
                # request descriptor.  A response event must precede buffered
                # body output and header commitment: replacing metadata after
                # either point would make the bytes on the wire inconsistent
                # with the transaction state.
                
                if {[$transaction get response_state] ne "preparing" ||
                    [$transaction get response_body] ne {}} {
                    my abort_application_response $transaction_id $transaction \
                        "response event arrived after response output started"
                    return
                }
                set flags [dict get $event flags]
                foreach field {status reason headers body_mode} {
                    $transaction set response_$field [dict get $flags $field]
                }

                # An explicit response descriptor fixes text versus binary
                # semantics.  A later output event may no longer infer and
                # change the mode from its own flags.

                $transaction set response_body_mode_explicit 1
                if {[dict get $flags encoding] ne {}} {
                    $transaction set response_encoding [dict get $flags encoding]
                }

                # Validate Transfer-Encoding now.  In particular, reject an
                # unsupported coding, Content-Length plus chunked, or chunked
                # transfer on HTTP/1.0 before any response bytes are emitted.

                if {[catch {my chunked_response $transaction} message options]} {
                    my abort_application_response $transaction_id $transaction \
                        $message $options
                    return
                }
            }
            http_header {

                # Apply one incremental header operation.  flags is one of:
                #
                #   {action set    name Cache-Control value no-cache}
                #   {action add    name Set-Cookie    value {theme=dark}}
                #   {action remove name Content-Length}
                #
                # apply_header_event enforces valid field syntax, set/remove
                # case-insensitive matching, header mutability, and the same
                # transfer-framing invariants checked for a response event.

                if {[catch {
                    my apply_header_event $transaction [dict get $event flags]
                } message options]} {
                    my abort_application_response $transaction_id $transaction \
                        $message $options
                    return
                }
            }
            output {

                # Add application data to the entity body.  A text example is:
                #
                #   {type output output_sequence 3 stream stdout
                #    transaction_id 17 data {Hello, world!}
                #    flags {body_mode text}}
                #
                # With body_mode binary, data is a Tcl bytearray and must not
                # undergo character-encoding conversion.  An implicit response
                # starts in text mode, so its first output is allowed to select
                # binary mode, but only before metadata, buffered content, or
                # streamed bytes make that choice observable to the client.

                set body_mode [$transaction get response_body_mode]
                if {[dict exists $event flags body_mode]} {
                    set body_mode [dict get $event flags body_mode]
                }

                if {$body_mode ne [$transaction get response_body_mode]} {
                    if {[$transaction get response_state] eq "preparing" &&
                       ![$transaction get response_body_mode_explicit] &&
                        [$transaction get response_body] eq {} &&
                        [$transaction get response_bytes] == 0} {

                        $transaction set response_body_mode $body_mode

                    } else {
                        my abort_application_response $transaction_id $transaction \
                        "application output body mode changed from [$transaction get response_body_mode] to $body_mode"
                        return
                    }
                }

                # Transfer-Encoding decides whether data can be sent now.  A
                # chunked response commits its headers and frames each output
                # event immediately.  Otherwise the body remains buffered so
                # complete can calculate Content-Length and build one ordinary
                # HTTP response.

                if {[catch {set chunked [my chunked_response $transaction]} message options]} {
                    my abort_application_response $transaction_id $transaction \
                        $message $options
                    return
                }
                if {$chunked} {
                    if {[catch {
                        my write_chunked_response_body \
                            $transaction [dict get $event data] $body_mode
                    } message options]} {
                        my abort_application_response $transaction_id $transaction \
                            $message $options
                        return
                    }
                } else {
                    $transaction append response_body [dict get $event data]
                }
            }
            no_body {

                # Record the application's decision that this response has no
                # entity body (used, for example, when application logic makes
                # a body inappropriate).  Content-Length is removed so stale
                # response metadata cannot advertise discarded content.
                #
                # This remains possible after data was merely buffered: that
                # buffer is cleared below.  It is impossible after chunk bytes
                # reached the peer, which response_bytes detects.

                if {[$transaction get response_bytes] > 0} {
                    my abort_application_response $transaction_id $transaction \
                        "no_body event arrived after response bytes were sent"
                    return
                }
                foreach table {response_headers err_headers_out} {
                    set response_headers {}
                    foreach response_header [$transaction get $table] {
                        if {![string equal -nocase \
                                [my header_name $response_header] Content-Length]} {
                            lappend response_headers $response_header
                        }
                    }
                    $transaction set $table $response_headers
                }
                $transaction set response_body {}
            }
            flush {
                if {[info object isa object $body_transfer]} { return }

                # A flush is a streaming boundary, not response completion.
                # Its flags normally look like:
                #
                #   {auto_chunked_on_flush 1}
                #
                # If requested and legal, HTTP/1.1 output without an explicit
                # Content-Length is promoted to Transfer-Encoding: chunked.
                # Existing explicit framing is always respected and validated.

                if {[catch {
                    set channel_event_flags [dict get $event flags]
                    if {[dict get $channel_event_flags auto_chunked_on_flush]} {
                        set chunked [my enable_chunked_response_for_flush \
                            $transaction]
                    } else {
                        set chunked [my chunked_response $transaction]
                    }
                    if {$chunked} {

                        # Drain data accumulated before streaming was enabled,
                        # then ensure the response head has been committed.  An
                        # empty write with flush=1 asks the connection channel
                        # to push pending bytes without creating an empty HTTP
                        # chunk.  For a non-chunked response flush is purposely
                        # a no-op: sending a partial, unframed body would make a
                        # later Content-Length response impossible to construct.

                        set body [$transaction get response_body]
                        if {$body ne {}} {
                            my write_chunked_response_body \
                                $transaction $body \
                                [$transaction get response_body_mode]
                            $transaction set response_body {}
                        }
                        my commit_chunked_response $transaction
                        if {![my write_output {} 1]} {
                            error "failed to flush HTTP response"
                        }
                    }
                } message options]} {
                    my abort_application_response $transaction_id $transaction \
                        $message $options
                    return
                }
            }
            complete {
                if {[info object isa object $body_transfer]} {
                    set download_application_complete 1
                    my finish_download $transaction_id
                    return
                }

                # Complete is the normal terminal event.  There are two output
                # strategies, selected by the already-validated HTTP framing:
                # chunked output has largely been sent already and needs only
                # commitment/termination; non-chunked output is still buffered
                # and can be assembled into a conventional response now.

                if {[catch {set chunked [my chunked_response $transaction]} message options]} {
                    my abort_application_response $transaction_id \
                                                  $transaction \
                                                  $message \
                                                  $options
                    return
                }
                if {$chunked} {
                    if {[catch {
                        my commit_chunked_response $transaction

                        # A HEAD response sends the same headers as GET would,
                        # but never sends entity chunks or a chunk terminator.
                        # Flushing still makes the committed head observable.

                        if {[my head_only $transaction]} {
                            if {![my write_output {} 1]} {
                                error "failed to complete HTTP HEAD response"
                            }
                        } elseif {![my write_output [$protocol_session chunk_terminator] 1]} {
                            error "failed to terminate HTTP chunks"
                        }
                    } message options]} {
                        my abort_application_response $transaction_id $transaction \
                            $message $options
                        return
                    }

                    # Mark and snapshot before finish_transaction destroys the
                    # live transaction object.  The snapshot remains available
                    # for accounting and the access log.

                    $transaction set response_state complete
                    set descriptor [my finish_transaction $transaction_id]
                    catch {
                        ::tclwire::accounting update_connection $connection_key \
                            [dict create current_transaction_id {} \
                                         current_command {}]
                    }
                    my log_request $descriptor [dict get $descriptor response_status] \
                                               [dict get $descriptor response_bytes]
                    my close
                    return
                }

                # In the buffered path build_response performs final encoding,
                # framing, and HEAD suppression.  response_body is a Tcl string
                # in text mode and a bytearray in binary mode, which is why log
                # byte counts use encoding conversion only for text.

                set body             [$transaction get response_body]
                set content_encoding [$transaction get response_encoding]
                set status           [$transaction get response_status]
                set reason           [$transaction get response_reason]
                set headers          [my effective_response_headers $transaction]
                set body_mode        [$transaction get response_body_mode]
                set head_only        [my head_only $transaction]
                set descriptor       [my finish_transaction $transaction_id]

                catch {
                    ::tclwire::accounting update_connection $connection_key \
                        [dict create current_transaction_id {} current_command {}]
                }
                set response [$protocol_session build_response $status $reason $body \
                                                               $content_encoding $headers \
                                                               $body_mode $head_only]

                if {$head_only} {
                    set body_bytes 0
                } elseif {$body_mode eq "binary"} {
                    set body_bytes [string length $body]
                } else {
                    set body_bytes [string length \
                        [encoding convertto $content_encoding $body]]
                }
                my log_request $descriptor $status $body_bytes
                my write_and_close $response
            }
            close_connection {

                # This is an intentional application-requested termination with
                # no HTTP response.  Discard the transaction, clear accounting,
                # log status/bytes as zero, and close the transport directly.

                set descriptor [my finish_transaction $transaction_id]
                catch {
                    ::tclwire::accounting update_connection $connection_key \
                        [dict create current_transaction_id {} \
                                     current_command {}]
                }
                my log_request $descriptor 0 0
                my close
                return
            }
            error {
                # Application failure events put the diagnostic message in
                # data, for example {type error ... data {template failed}
                # flags {}}.  The common abort helper logs the real reason and
                # chooses a 500 response or immediate close based on whether
                # HTTP headers have already been committed.
                my abort_application_response $transaction_id $transaction \
                    [dict get $event data]
            }
            default {
                # Treat an unrecognised type as a protocol violation.  Silently
                # ignoring it would advance output_sequence while leaving the
                # application's view of the response different from the wire.
                my abort_application_response $transaction_id $transaction \
                    "unknown application output event type: [dict get $event type]"
            }
        }
        return
    }

    method send_error {status {context {}} {head_only 0} {retained {}}} {
        set error_response [::tclwire::http::errors response $status $context]
        dict set error_response headers [my merge_response_headers \
            [::tclwire::http::errors::retained_headers $retained] \
            [dict get $error_response headers]]
        set response [$protocol_session build_response \
            [dict get $error_response status] \
            [dict get $error_response reason] \
            [dict get $error_response body] \
            [dict get $error_response encoding] \
            [dict get $error_response headers] \
            [dict get $error_response body_mode] \
            $head_only]
        my write_and_close_gracefully $response
    }

    method send_continue_response_if_needed {} {
        if {$continue_response_sent || ![$protocol_session expects_continue]} {
            return
        }
        set continue_response_sent 1
        my write_output [encoding convertto ascii "HTTP/1.1 100 Continue\r\n\r\n"] 1
        return
    }

    method log_request {descriptor status bytes} {
        set method ?
        set path ?
        set remote_host [dict get [my peer] host]
        if {$descriptor ne {}} {
            foreach field {method path remote_host} {
                if {[dict exists $descriptor $field]} {
                    set $field [dict get $descriptor $field]
                }
            }
        }
        set client $log_service_id
        set context [dict create service_id $log_service_id]
        if {$descriptor ne {} && [dict exists $descriptor application_id]} {
            set client [dict get $descriptor application_id]
            dict set context application_id $client
        }
        if {$descriptor ne {} && [dict exists $descriptor headers host]} {
            dict set context host [dict get $descriptor headers host]
        }
        catch {
            set logger [my logger_for_client $client]
            $logger log [join \
                [list "method=[::tclwire::logger::log_value $method]"  \
                      "path=[::tclwire::logger::log_value $path]"      \
                      "status=$status" \
                      "bytes=$bytes"   \
                      "remote=[::tclwire::logger::log_value $remote_host]"] " "] \
                info $context
        }
        return
    }

    method request_info {} {
        return [my active_transaction]
    }

    unexport start_download download_progress finish_download consume_application_output \
        abort_application_response apply_header_event \
        chunked_response cleanup_request_body commit_chunked_response \
        dispatch_request_descriptor dump_multipart_descriptor \
        enable_chunked_response_for_flush \
        handle_request_descriptor head_only header_name header_value \
        log_application_response_abort log_request request_host response_header_values \
        send_continue_response_if_needed write_chunked_response_body
}

package provide tclwire::http::connection_agent 0.1
