# status_formatter.tcl --
#
# Reusable typed status formatting and bounded-width field/value reports.
# Values remain separate from presentation; timestamp and delta_time units are
# explicitly milliseconds. Unspecified types are strings, never guessed from
# a string's contents (a Tcl list can also happen to be a valid dictionary).

package require TclOO

namespace eval ::tclwire {}

oo::class create ::tclwire::StatusFormatter {
    # Validate schemas before they reach an interactive reporting path.
    method validate_type {type} {
        if {$type ni {string integer timestamp delta_time}} {
            error "unknown status type '$type': expected string, integer, timestamp, or delta_time"
        }
        return $type
    }

    # Empty values represent unavailable measurements. A timestamp of zero is
    # the conventional 'not yet recorded' marker used by chores.
    method format_value {value {type string}} {
        my validate_type $type
        if {$value eq {}} { return - }
        if {$type eq "string"} { return $value }
        if {![string is entier -strict $value]} {
            return "$value (invalid $type)"
        }
        switch -- $type {
            integer { return [expr {$value + 0}] }
            timestamp {
                if {$value == 0} { return - }
                if {[catch {clock format [expr {$value / 1000}] \
                        -format {%Y-%m-%d %H:%M:%S} -gmt 1} date]} {
                    return "$value (invalid timestamp)"
                }
                return "$date.[format %03d [expr {$value % 1000}]] UTC"
            }
            delta_time {
                set sign [expr {$value < 0 ? "-" : ""}]
                set value [expr {abs($value)}]
                set seconds [expr {$value / 1000}]
                return [format "%s%dd %02d:%02d:%02d.%03d" $sign \
                    [expr {$seconds / 86400}] [expr {($seconds / 3600) % 24}] \
                    [expr {($seconds / 60) % 60}] [expr {$seconds % 60}] \
                    [expr {$value % 1000}]]
            }
        }
    }

    # Produce portable rows, leaving raw values intact for JSON/API consumers.
    method fields {values {types {}}} {
        set rows {}
        dict for {name value} $values {
            set type string
            if {[dict exists $types $name]} { set type [dict get $types $name] }
            my validate_type $type
            lappend rows [dict create name $name type $type value $value]
        }
        return $rows
    }

    # Wrap even unbroken values (paths, Tcl dictionaries, stack traces), and
    # escape terminal controls. Explicit newlines remain separate report lines.
    method wrap {text width} {
        if {![string is integer -strict $width] || $width < 1} {
            error "wrap width must be a positive integer"
        }
        set clean {}
        foreach char [split $text {}] {
            scan $char %c code
            if {$char eq "\n" || ($code >= 32 && ($code < 127 || $code > 159))} {
                append clean $char
            } elseif {$char eq "\t"} {
                append clean {    }
            } else {
                append clean [format {\u%04x} $code]
            }
        }
        set lines {}
        foreach line [split $clean \n] {
            if {$line eq {}} { lappend lines {}; continue }
            while {[string length $line] > $width} {
                lappend lines [string range $line 0 $width-1]
                set line [string range $line $width end]
            }
            lappend lines $line
        }
        return $lines
    }

    # Vertical reports keep one field per row. Both columns can span multiple
    # lines, so long names and multiline errors do not destroy table alignment.
    method render {fields {width 80}} {
        if {![string is integer -strict $width] || $width < 40} {
            error "report width must be an integer of at least 40"
        }
        set name_width 5
        foreach field $fields {
            set name_width [expr {max($name_width, [string length [dict get $field name]])}]
        }
        set name_width [expr {min($name_width, 32, ($width - 7) / 2)}]
        set value_width [expr {$width - $name_width - 7}]
        set border "+[string repeat - [expr {$name_width + 2}]]+[string repeat - [expr {$value_width + 2}]]+"
        set lines [list $border [format "| %-*s | %-*s |" $name_width Field $value_width Value] $border]
        foreach field $fields {
            set type string
            if {[dict exists $field type]} { set type [dict get $field type] }
            set names [my wrap [dict get $field name] $name_width]
            set values [my wrap [my format_value [dict get $field value] $type] $value_width]
            for {set i 0} {$i < max([llength $names], [llength $values])} {incr i} {
                lappend lines [format "| %-*s | %-*s |" \
                    $name_width [lindex $names $i] $value_width [lindex $values $i]]
            }
        }
        lappend lines $border
        return [join $lines \n]
    }
}

package provide tclwire::status_formatter 0.1
