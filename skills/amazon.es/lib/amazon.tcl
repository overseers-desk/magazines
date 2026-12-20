# amazon.tcl - what pub-search and pub-product share: the wait for a page to
# carry its own data, and the helpers that turn Amazon.es's shown text (prices,
# ratings, Spanish delivery dates) into the result fields.
#
# Each page is read with one `eval` whose JS picks fields out of the rendered
# DOM by Amazon's own stable handles (data-cy, data-component-type, element
# ids, data-csa-c-* attributes) and returns them as a compact JSON string; the
# Tcl here shapes it. Shown text (a delivery line, an availability line) is
# passed through as the site words it, in Spanish.

package require json
package require json::write

# The envelope procs come from the harness, which defines them in every
# skill's sandbox. A run under plain tclsh has no harness, so source the one
# text they live in.
if {![llength [info commands envelope_ok]]} {
    source [file join [file dirname [info script]] .. .. .. lib envelope.tcl]
}
if {![llength [info commands log]]} {
    proc log {msg} { catch {puts stderr "  \[skill\] $msg"} }
}
::json::write indented 0
::json::write aligned 0

set ::AMAZON_HOST www.amazon.es

# How long a run waits for the page's data after `nav` returns, polling once
# a second.
set ::AMAZON_WAIT_SECS 30

# ---- waiting for the page -------------------------------------------------

# The JS prelude every page reader starts with: the document's HTTP status,
# the delivery address the page was priced for, as the page words it (the
# product page's delivery line, else the header's), and the not-ready states.
# @READY@ is the reader's own test that its data is in the page.
#   captcha  Amazon's robot check (a form posting to validateCaptcha). The run
#            stops there; the check is a person's to answer, not this skill's.
#   gone     the server answered 404/410 (a product Amazon no longer has)
#   loading  document not complete yet
#   other    a complete page with none of the data: not one this skill knows
proc amazon_js_state {readyTest} {
    return [string map [list @READY@ $readyTest] {
      const ne=(performance.getEntriesByType('navigation')||[])[0]||{};
      const status=ne.responseStatus||0;
      const tx=e=>e?(e.textContent||'').replace(/\s+/g,' ').trim():'';
      const own=e=>e?[...e.childNodes].filter(n=>n.nodeType===3).map(n=>n.textContent).join(' ').replace(/\s+/g,' ').trim():'';
      const base={status:status,title:document.title,href:location.href,
        deliver_to:tx(document.querySelector('#contextualIngressPtLabel_deliveryShortLine'))
          ||own(document.querySelector('#glow-ingress-line1'))};
      if(!(@READY@)){
        let page='other';
        if(document.querySelector('form[action*="validateCaptcha"]')) page='captcha';
        else if(status===404||status===410) page='gone';
        else if(document.readyState!=='complete') page='loading';
        return JSON.stringify(Object.assign({page:page},base));
      }
    }]
}

# Poll the page with $js until it reports ready or gone, for at most
# AMAZON_WAIT_SECS. A robot check or a page that never carries the data ends
# the run as a fault: an unopened page is never reported as an empty result.
proc amazon_wait {js what} {
    set last ""
    for {set i 0} {$i <= $::AMAZON_WAIT_SECS} {incr i} {
        set raw [eval $js]
        if {[catch {::json::json2dict $raw} d]} {
            error "$what: the page answered something that is not JSON: [string range $raw 0 120]"
        }
        set page [dict get $d page]
        if {$page in {ready gone}} {
            if {$i > 0} { log "$what: $page after ${i}s (was $last)" }
            return $d
        }
        if {$page eq "captcha"} {
            error "$what: Amazon answered with its robot check (a captcha page at [dict_get_or $d href {}]); the run stops there"
        }
        set last $page
        dwell 1
    }
    error "$what: the page carried no Amazon data after $::AMAZON_WAIT_SECS s (state $last, HTTP [dict_get_or $d status 0], title '[dict_get_or $d title {}]', at [dict_get_or $d href {}])"
}

# ---- input ----------------------------------------------------------------

# Percent-encode a query value (UTF-8, unreserved characters pass).
proc amazon_qenc {s} {
    set out ""
    foreach byte [split [encoding convertto utf-8 $s] ""] {
        if {[regexp {[A-Za-z0-9._~-]} $byte]} {
            append out $byte
        } else {
            scan $byte %c code
            append out [format %%%02X [expr {$code & 0xff}]]
        }
    }
    return $out
}

# ---- shaping --------------------------------------------------------------

# A shown price ("43,16 €", "1.234,56 €") -> a number, or "" when none. Amazon.es
# writes the decimal comma and the thousands dot.
proc amazon_price {text} {
    if {![regexp {[0-9][0-9.,]*} $text n]} { return "" }
    set n [string map {. ""} $n]
    set n [string map {, .} $n]
    if {![string is double -strict $n]} { return "" }
    return $n
}

# The first number in a rating text ("4,4 de 5 estrellas") -> 4.4, or "".
proc amazon_rating {text} {
    if {![regexp {([0-9]+)(?:[,.]([0-9]+))?} $text -> whole frac]} { return "" }
    return [expr {$frac eq "" ? $whole : "$whole.$frac"}]
}

# A count with thousands dots ("1.290", "(4.817)") -> 4817, or "". A count
# Amazon abbreviates ("4,8 mil") is approximated: mil = thousand.
proc amazon_count {text} {
    if {[regexp {([0-9]+)(?:,([0-9]))?\s*mil\y} $text -> whole frac]} {
        return [expr {$whole * 1000 + ($frac eq "" ? 0 : $frac * 100)}]
    }
    if {![regexp {[0-9][0-9.]*} $text n]} { return "" }
    return [string map {. ""} $n]
}

# Spanish month words as Amazon.es writes them, in full and abbreviated.
set ::AMAZON_MONTHS {
    enero 1 ene 1 febrero 2 feb 2 marzo 3 mar 3 abril 4 abr 4 mayo 5 may 5
    junio 6 jun 6 julio 7 jul 7 agosto 8 ago 8 septiembre 9 setiembre 9 sept 9
    sep 9 octubre 10 oct 10 noviembre 11 nov 11 diciembre 12 dic 12
}

# A delivery wording ("el martes, 22 de diciembre", "mar, 22 de dic",
# "22 - 24 de dic", "mañana", "hoy") -> YYYY-MM-DD, or "" when the wording
# names no date this reads. A window gives its last day, the date by which the
# delivery is promised. The year is the next one in which that day falls on or
# after today, since a delivery date is never in the past.
proc amazon_delivery_date {text {now ""}} {
    if {$now eq ""} { set now [clock seconds] }
    set t [string tolower $text]
    if {[regexp {\yhoy\y} $t]} { return [clock format $now -format %Y-%m-%d] }
    if {[regexp {\ymañana\y} $t]} {
        return [clock format [clock add $now 1 day] -format %Y-%m-%d]
    }
    set best ""
    set y [clock format $now -format %Y]
    set today [clock format $now -format %Y-%m-%d]
    foreach {- d m} [regexp -all -inline {(\d{1,2})(?:\s+de)?\s+([a-záéíóú]+)\.?} $t] {
        if {![dict exists $::AMAZON_MONTHS $m]} continue
        set mm [dict get $::AMAZON_MONTHS $m]
        set iso [format %04d-%02d-%02d $y $mm [scan $d %d]]
        if {[string compare $iso $today] < 0} {
            set iso [format %04d-%02d-%02d [expr {$y + 1}] $mm [scan $d %d]]
        }
        if {[catch {clock scan $iso -format %Y-%m-%d}]} continue
        if {$best eq "" || [string compare $iso $best] > 0} { set best $iso }
    }
    return $best
}

proc j_str {s}       { return [json::write string $s] }
proc j_strornull {s} { return [expr {$s eq "" || $s eq "null" ? "null" : [json::write string $s]}] }
proc j_bool {b}      { return [expr {$b eq "true" || $b eq "1" ? "true" : "false"}] }
proc j_numornull {n} { return [expr {[string is double -strict $n] ? $n : "null"}] }
proc j_strlist {l} {
    set out {}
    foreach s $l { if {$s ne "" && $s ne "null"} { lappend out [json::write string $s] } }
    return [json::write array {*}$out]
}

# A value from a decoded dict, with JSON null read as absent.
proc dv {d key} {
    if {![dict exists $d $key]} { return "" }
    set v [dict get $d $key]
    return [expr {$v eq "null" ? "" : $v}]
}
