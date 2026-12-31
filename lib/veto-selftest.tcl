#!/bin/sh
# the next line restarts under the newest tclsh available, the same trampoline
# bin/browser-serialiser uses, so a check runs on the interpreter the harness
# runs on rather than on whatever `tclsh` happens to point at \
exec "$(command -v tclsh9.0 || command -v tclsh)" "$0" "$@"
# veto-selftest.tcl - offline check that a veto is held by the browser, refuses
# what it names to the end of the run and no longer, and cannot be believed in when
# it is not held.
#
# No browser: a child process stands in for one, over real websockets and the
# real cdp client. It has a page target and a browser target, and does what
# Chromium 159 was seen to do. It turns down Fetch.enable when `patterns` is not
# an array. It holds a request it paused until it is answered, and sends every
# request still paused when the connection that paused it closes. A page that is open
# when the browser is given a list keeps the way out it has, unless it is given the
# list itself, and is then answered for on its own session. A navigation that starts
# an installed service worker goes out unpaused unless its page bypasses the worker. A
# tab or a worker that a page starts under auto-attach waits to be let go. A page that asks
# before it is left is not left until it is told, and what a page sends as it is left
# comes after it has gone. Where Chromium would wait for an answer for good, this
# gives up after 3 s, so a guard that stops answering fails here instead of hanging.
#
#   ./lib/veto-selftest.tcl
#
# Exits non-zero on the first mismatch; prints PASS per case otherwise.

set here [file dirname [file normalize [info script]]]
::tcl::tm::path add $here
package require cdp
source [file join $here serialiser-harness.tcl]
serialiser::setRoot [file dirname $here]
set serialiser::PaceDefaults {nav {base 0 jitter 0} api {base 0 jitter 0} click {base 0 jitter 0} type {base 0 jitter 0}}
set veto::Tail 300

proc fail {msg} { puts "FAIL: $msg"; exit 1 }

set tmpRoot [expr {[info exists ::env(TMPDIR)] && $::env(TMPDIR) ne "" ? $::env(TMPDIR) : "/tmp"}]
set dir [file join $tmpRoot veto-selftest-[pid]]
file mkdir $dir
proc write {name body} {
    set f [file join $::dir $name.tcl]
    set ch [open $f w]
    puts $ch $body
    close $ch
    return $f
}

set browser [write browser {
    package require json
    package require json::write
    # refuses: Fetch.enable fails; hidden: no browser target; crowded: another tab is
    # open, and nobody's business; stuck: the run's page answers nothing.
    set mode [lindex $argv 0]
    array set target {page "" browser ""}
    set globs {}                   ;# the list the browser holds
    set paused [dict create]       ;# request id -> the script to run once it is let through
    set sent {}                    ;# the URLs that went out, the pages opened aside
    set left {}                    ;# the tabs that were sent to about:blank
    set jobs 0
    set sessions [dict create]     ;# session -> {type network bypass start}, start being what it waits to do
    set mine ""                    ;# the run's page's session, once attached to
    # The run's page: a count of its documents, and of the present one its URL, how it
    # is held (`browser` when it was opened under the list, `page` when it was given it,
    # "" when neither), what it sends as it is left, whether it asks first, and whether
    # it is stuck: then only what the browser sees to itself is done until it is left.
    array set doc {n 0 url about:blank held "" bye "" asks 0 stuck 0}

    proc put {ch json} {
        set b [encoding convertto utf-8 $json]
        set n [string length $b]
        puts -nonewline $ch [expr {$n < 126 ? [binary format cc 0x81 $n] : [binary format ccS 0x81 126 $n]}]$b
        flush $ch
    }
    proc reply {ch id result {session ""}} {
        put $ch "{\"id\":$id,[expr {$session ne "" ? "\"sessionId\":\"$session\"," : ""}]\"result\":$result}"
    }
    proc vetoed {url} { foreach g $::globs { if {[string match $g $url]} { return 1 } }; return 0 }
    proc land {url} {
        global doc
        if {$doc(bye) ne ""} { after 100 [list request $doc(bye) $doc(held)] }
        array set doc [list n [incr doc(n)] url $url held [expr {[llength $::globs] ? "browser" : ""}] bye "" asks 0 stuck 0]
    }
    # Pause $url and tell the browser target, on the page's session where the page is
    # held by itself; $through runs if it is let go.
    proc pause {url type through {held browser}} {
        set job job-[incr ::jobs].$held
        dict set ::paused $job "[list lappend ::sent $url]; $through"
        put $::target(browser) "{\"method\":\"Fetch.requestPaused\",[expr {$held eq "page" ? "\"sessionId\":\"$::mine\"," : ""}]\"params\":{\"requestId\":\"$job\",\"resourceType\":\"$type\",\"request\":{\"url\":[json::write string $url],\"method\":\"GET\"}}}"
        return $job
    }
    proc release {job} {
        if {![dict exists $::paused $job]} return
        set through [dict get $::paused $job]
        dict unset ::paused $job
        eval $through
    }
    proc request {url {held browser}} {
        if {$held ne "" && [vetoed $url]} { pause $url Fetch {} $held } else { lappend ::sent $url }
    }
    # A request every 10 ms, for as long as document $n stands: its own, or that of a
    # frame of another site in it, which has the way out it was opened with.
    proc every {url n {frame ""}} {
        if {$n != $::doc(n)} return
        request $url [expr {$frame ne "" ? [lindex $frame 1] : $::doc(held)}]
        after 10 [list every $url $n $frame]
    }
    # The browser target is told of a target, which does $start once let go.
    proc attach {type start {opener ""} {id ""}} {
        if {$::target(browser) eq ""} return
        set s session-[incr ::jobs]
        dict set ::sessions $s [dict create type $type network 0 bypass false start $start]
        if {$id eq ""} { set id of-$s }
        put $::target(browser) "{\"method\":\"Target.attachedToTarget\",\"params\":{\"sessionId\":\"$s\",\"waitingForDebugger\":[expr {$start ne "" ? "true" : "false"}],\"targetInfo\":{\"targetId\":\"$id\",[expr {$opener ne "" ? "\"openerId\":\"$opener\"," : ""}]\"type\":\"$type\"}}}"
        return $s
    }
    proc bypassed {s} { return [expr {$s ne "" && [dict exists $::sessions $s] && [dict get $::sessions $s bypass] eq "true"}] }
    # A tab's first page starts the site's service worker, unless it is bypassed.
    proc tab {url s} { if {[bypassed $s]} { request $url } else { lappend ::sent $url } }
    proc unanswered {ch id} {
        if {![info exists ::asking] || [lindex $::asking 2] != $id} return
        unset ::asking
        put $ch "{\"id\":$id,\"error\":{\"code\":-1,\"message\":\"the page asked, and nobody answered\"}}"
    }
    # Send the run's page to $url, for command $id of $ch.
    proc navigate {ch id url {session ""}} {
        global doc
        if {$doc(asks)} {
            set ::asking [list navigate $ch $id $url $session]
            after 3000 [list unanswered $ch $id]
            if {$::mine ne ""} { put $::target(browser) "{\"method\":\"Page.javascriptDialogOpening\",\"sessionId\":\"$::mine\",\"params\":{\"type\":\"beforeunload\"}}" }
            return
        }
        if {[vetoed $url] && [bypassed $::mine]} {
            set job [pause $url Document "[list land $url]; [list reply $ch $id "{}"]"]
            set ::navigating [list $id $job]
            after 3000 [list release $job]
            return
        }
        if {[vetoed $url]} { lappend ::sent $url }
        land $url
        reply $ch $id "{}" $session
    }
    proc insession {ch id d} {
        set s [dict get $d sessionId]
        if {[dict get $::sessions $s type] eq "crowd"} { lappend ::sent "a command to the other tab"; return }
        if {$s eq $::mine && ($::mode eq "stuck"
                || ($::doc(stuck) && [dict get $d method] ni {Page.navigate Fetch.enable}))} return
        switch -- [dict get $d method] {
            Network.enable { dict set ::sessions $s network 1 }
            Network.setBypassServiceWorker {
                if {[dict get $::sessions $s network]} { dict set ::sessions $s bypass [dict get $d params bypass] }
            }
            Runtime.runIfWaitingForDebugger {
                set start [dict get $::sessions $s start]
                dict set ::sessions $s start ""
                if {$start ne ""} { {*}$start $s }
            }
            Page.handleJavaScriptDialog {
                if {[info exists ::asking] && [dict get $d params accept] eq "true"} {
                    set ::doc(asks) 0
                    after idle $::asking
                    unset ::asking
                }
            }
            Page.navigate {
                if {$s eq $::mine} { navigate $ch $id [dict get $d params url] $s; return }
                lappend ::left $s
            }
            Fetch.enable { if {$s eq $::mine && $::doc(held) eq ""} { set ::doc(held) page } }
            Fetch.failRequest { refuse page $d }
        }
        reply $ch $id "{}" $s
    }
    # The guard's answer to a request paused for the $by: it does not go out.
    proc refuse {by d} {
        set job [dict get $d params requestId]
        if {[dict get $d params errorReason] ne "BlockedByClient" || ![dict exists $::paused $job]
                || [file extension $job] ne ".$by"} return
        dict unset ::paused $job
        if {[info exists ::navigating] && [lindex $::navigating 1] eq $job} {
            land chrome-error://chromewebdata/
            reply $::target(page) [lindex $::navigating 0] {{"errorText":"net::ERR_FAILED"}}
            unset ::navigating
        }
    }
    proc command {ch text} {
        global globs sent doc
        set d [json::json2dict $text]
        set id [dict get $d id]
        if {[dict exists $d sessionId]} { insession $ch $id $d; return }
        switch -- [dict get $d method] {
            Target.getTargetInfo { reply $ch $id {{"targetInfo":{"targetId":"the-page","type":"page"}}}; return }
            Target.setAutoAttach {
                if {$::mode eq "crowded"} { attach crowd "" }
                set ::mine [attach page "" "" the-page]
            }
            Fetch.enable {
                if {$::mode eq "refuses" || ![regexp {"patterns":\[\{"urlPattern":} $text]} {
                    put $ch "{\"id\":$id,\"error\":{\"code\":-32602,\"message\":\"Invalid parameters\"}}"
                    return
                }
                set globs [lmap p [dict get $d params patterns] {dict get $p urlPattern}]
            }
            Fetch.failRequest { refuse browser $d }
            Page.navigate { navigate $ch $id [dict get $d params url]; return }
            Runtime.evaluate {
                # The page's own doings are asked for by name; anything else is a
                # question about the browser.
                lassign [dict get $d params expression] what url
                set v ""
                switch -- $what {
                    window.location.href { set v $doc(url) }
                    sent    { set v $sent }
                    left    { set v $::left }
                    bypass  { set v [bypassed $::mine] }
                    fetch   { request $url $doc(held) }
                    every   { every $url $doc(n) }
                    frame   { every $url $doc(n) [list opened $doc(held)] }
                    bye     { set doc(bye) $url }
                    asks    { set doc(asks) 1 }
                    sticks  { set doc(stuck) 1 }
                    dies    { set ::mode stuck }
                    worker  { attach worker [list apply {{url s} { request $url }} $url] }
                    tab     { set v [attach page [list tab $url] the-page] }
                    byhand  { set v [attach page [list tab $url]] }
                    drop    { gone $::target(browser) }
                    parts   { puts -nonewline $::target(browser) [binary format cc 0x88 0]; flush $::target(browser); after 500 [list gone $::target(browser)] }
                }
                reply $ch $id "{\"result\":{\"value\":[json::write string $v]}}"
                return
            }
        }
        reply $ch $id "{}"
    }
    # A connection has closed. What the browser target had paused goes out.
    proc gone {ch} {
        catch {close $ch}
        if {$ch ne $::target(browser)} return
        set ::target(browser) ""
        set ::globs {}
        set ::sessions [dict create]
        set ::mine ""
        foreach job [dict keys $::paused] { release $job }
    }
    proc accept {ch args} {
        set ::buf($ch) ""
        chan configure $ch -translation binary -blocking 0
        chan event $ch readable [list readable $ch]
    }
    proc readable {ch} {
        upvar #0 buf($ch) buf
        append buf [read $ch]
        if {[eof $ch]} { gone $ch; return }
        if {[regexp {^GET (\S+) } $buf -> path]} {
            if {[set end [string first "\r\n\r\n" $buf]] < 0} return
            set buf [string range $buf $end+4 end]
            if {$path eq "/json/version"} {
                set body [expr {$::mode eq "hidden" ? "{}" : "{\"webSocketDebuggerUrl\":\"ws://127.0.0.1:$::port/browser\"}"}]
                puts -nonewline $ch "HTTP/1.1 200 OK\r\nContent-Length: [string length $body]\r\nConnection: close\r\n\r\n$body"
                close $ch
                return
            }
            set ::target([string trimleft $path /]) $ch
            puts -nonewline $ch "HTTP/1.1 101 Switching Protocols\r\n\r\n"
            flush $ch
        }
        while {[string length $buf] >= 6} {
            binary scan $buf cucu op len
            set at 2
            incr len -128
            if {$len == 126} { if {[string length $buf] < 8} return; binary scan $buf x2Su len; set at 4 }
            if {[string length $buf] < $at + 4 + $len} return
            binary scan $buf x${at}cu4cu$len mask bytes
            set buf [string range $buf [expr {$at + 4 + $len}] end]
            if {($op & 15) == 8} { gone $ch; return }
            set i -1
            command $ch [encoding convertfrom utf-8 [binary format cu* \
                [lmap b $bytes {expr {$b ^ [lindex $mask [expr {[incr i] % 4}]]}}]]]
            if {[catch {chan configure $ch}]} return
        }
    }
    set port [lindex [chan configure [socket -server accept -myaddr 127.0.0.1 0] -sockname] 2]
    puts $port
    flush stdout
    chan event stdin readable {if {[gets stdin] eq "" && [eof stdin]} exit}
    vwait forever
}]
# Start a browser, and connect a run's client to its page.
proc start {{mode ""}} {
    if {[info exists ::running]} { close $::running }
    set ::running [open [list | [info nameofexecutable] $::browser $mode 2>@stderr] r+]
    set ::port [gets $::running]
    return [connect]
}
proc connect {} { return [cdp::connect ws://127.0.0.1:$::port/page] }
proc run {skill c args} { return [serialiser::run $skill $c $args] }
set said {}
proc serialiser::Diag {line args} { lappend ::said [string trim $line] }

# --- the vendored client alone cannot arm the guard, and says nothing of it: the
# --- reply carries the refusal, which the caller has to look for.
set c [start]
set b [cdp::connect ws://127.0.0.1:$port/browser]
if {![dict exists [$b cdp Fetch.enable [dict create patterns {{urlPattern */seen*}}]] error]} {
    fail "the stand-in browser took patterns that are no array, as Chromium does not"
}
$b close
$c close

# --- a vetoed nav is refused and the run goes on; one it does not name passes. So
# --- is what the page and all it starts send while the run is on something else,
# --- and what it sends as it is left at the run's end.
set vetoes [write vetoes {
    proc serialiser_run {skillArgs} {
        veto */seen/*
        set live [veto *mark_seen*]
        nav "https://example.org/composer" --wait 0
        eval asks                                        ;# before it is left
        set bad [catch {nav "https://example.org/x/mark_seen/1" --wait 0} msg]
        set next [nav "https://example.org/inbox" --wait 0]
        foreach url {seen/mid rows} { eval "fetch https://example.org/$url" }
        foreach url {worker-rows seen/worker} { eval "worker https://example.org/$url" }
        set tabs [list [eval {tab https://example.org/seen/tab}] [eval {byhand https://example.org/by-hand}]]
        dwell 0.2
        veto */seen/*                                    ;# held already, so no complaint
        set late [catch {veto */more/*} why]
        eval {bye https://example.org/seen/bye}
        eval asks
        emit [list $live $bad $msg $next $late $why $tabs]
    }
}]
set look [write look {
    proc serialiser_run {skillArgs} {
        nav "https://example.org/x/mark_seen/2" --wait 0
        eval {fetch https://example.org/seen/next}
        emit [list [eval sent] [eval bypass] [eval left]]
    }
}]
set c [connect]
lassign [run $vetoes $c] live bad msg next late why tabs
if {$live ne {*/seen/* *mark_seen*}} { fail "the live veto list: $live" }
if {!$bad || $msg ne "serialiser: nav got no page (the run vetoed https://example.org/x/mark_seen/1)"} {
    fail "a vetoed nav: raised=$bad '$msg'"
}
if {$next ne "https://example.org/inbox"} { fail "the nav after a refusal landed at '$next'" }
if {!$late || ![string match "*comes after the run's first nav*" $why]} { fail "a veto after a nav: $late $why" }
if {[$c evaluate window.location.href] ne "about:blank"} { fail "the run's page was left at [$c evaluate window.location.href]" }
$c close
# The next run has a client of its own, and vetoes nothing.
set c [connect]
lassign [run $look $c] sent bypass left
set refused $said
set want {}
foreach u {rows worker-rows by-hand seen/next} { lappend want https://example.org/$u }
if {$sent ne $want} { fail "sent under a veto, or let go when it ended, or held up without cause: $sent" }
if {$bypass} { fail "the next run still goes without the site's service worker" }
if {$left ne [lindex $tabs 0]} { fail "of the tabs $tabs, the page's and one opened by hand, were left: $left" }
set want {}
foreach u {x/mark_seen/1 seen/mid seen/worker seen/tab seen/bye} { lappend want "\[veto\] refused GET https://example.org/$u" }
if {$refused ne $want} { fail "the refusals were reported as: $refused" }
puts "PASS a vetoed request is refused, reported, and holds nothing up"
run $vetoes $c
set after [clock milliseconds]
while {[info object isa object $veto::Current] && [clock milliseconds] - $after < 3000} { after 20 {set tick 1}; vwait tick }
if {[info object isa object $veto::Current]} { fail "the browser is still held 3 s after the run, no other having come" }
puts "PASS a veto ends with its run, whatever comes next, and lets nothing go"

# --- a page an earlier run left open is not one the browser's list reaches, so it is
# --- left, even one that is stuck, and held by itself as it goes. The vetoing run's own
# --- is left in its turn, still sending.
set leaves [write leaves {
    proc serialiser_run {skillArgs} {
        nav "https://example.org/inbox" --wait 0
        eval {every https://example.org/seen/old}
        eval {frame https://example.org/seen/old-frame}
        eval {bye https://example.org/seen/old-bye}
        eval sticks
        dwell 0.05
        emit [llength [eval sent]]
    }
}]
set after [write after {
    proc serialiser_run {skillArgs} {
        veto */seen/*
        set before [llength [eval sent]]
        nav "https://example.org/inbox" --wait 0
        eval {every https://example.org/seen/new}
        dwell 0.05
        emit $before
    }
}]
set count [write count {proc serialiser_run {skillArgs} { emit [list [eval window.location.href] [eval sent]] }}]
if {[run $leaves $c] < 1} { fail "the page left open sent nothing, so this case shows nothing" }
set before [run $after $c]
lassign [run $count $c] at sent
if {[llength $sent] != $before} { fail "sent past a veto, by a page left open: [lrange $sent $before end]" }
if {$at ne "about:blank"} { fail "a vetoing run left its page open, at $at" }
$c close
puts "PASS a page open before the veto, or after its run, sends nothing more"

# --- a guard that is lost while the run goes on stops the run, whatever it does next,
# --- and spoils its result when it does nothing more.
set lost [write lost {
    proc serialiser_run {skillArgs} {
        veto */seen/*
        nav "https://example.org/inbox" --wait 0
        eval drop
        dwell 0.1
        eval {fetch https://example.org/next}
        emit "went on"
    }
}]
set lastly [write lastly {
    proc serialiser_run {skillArgs} {
        veto */seen/*
        nav "https://example.org/inbox" --wait 0
        emit "a result"
        eval [lindex $skillArgs 0]
    }
}]
set late "serialiser: the browser let go of the run's vetoes before the run ended"
foreach {skill how want} [list $lost "" "serialiser: the browser no longer holds the run's vetoes" \
                               $lastly drop $late $lastly parts $late] {
    set c [start]
    if {![catch {run $skill $c $how} got]} { fail "a run whose guard was lost: $got" }
    if {$got ne $want} { fail "a run whose guard was lost ended with: $got" }
    $c close
}
puts "PASS a run whose guard is gone ends as a fault"

# --- a guard that is not armed raises: the browser turns it down, it cannot be
# --- reached, the pattern is one it would misread, the run's page cannot be left, or
# --- the client is no client. A tab open beside the run's page hears nothing of it.
set try [write try {proc serialiser_run {skillArgs} { emit [list [catch {veto [lindex $skillArgs 0]} msg] $msg] }}]
set veto::Patience 600
foreach {mode glob want} {
    refuses {*/seen/*}      "veto: the browser did not take the list: Fetch.enable: Invalid parameters"
    hidden  {*/seen/*}      "veto: the browser did not take the list: * names no browser target*"
    stuck   {*/seen/*}      "veto: the browser did not take the list: * no answer in 0.6 s"
    ""      {*/item[0-9]*}  "*the browser matches \\* and ? only"
} {
    set c [start $mode]
    lassign [run $try $c $glob] raised msg
    if {!$raised || ![string match $want $msg]} { fail "a veto on $glob, browser '$mode': $raised $msg" }
    catch {veto::hold $c [list $glob]}
    if {[veto::held]} { fail "browser '$mode' passes for held" }
    $c close
}
set c [start crowded]
if {[set r [run $try $c */seen/*]] ne {0 */seen/*}} { fail "a veto beside another tab: $r" }
if {[set r [$c evaluate sent]] ne ""} { fail "a veto beside another tab sent $r" }
$c close
proc noclient {args} { return {} }
if {![string match "1 *no CDP client*" [run $try noclient */seen/*]]} { fail "a veto on no client did not raise" }
puts "PASS a veto that is not held raises"

# --- a page that cannot even be left keeps the run no longer than the browser is given
# --- to answer, and the hold ends all the same.
set dies [write dies {proc serialiser_run {skillArgs} { veto */seen/*; eval dies; emit done }}]
set c [start]
set at [clock milliseconds]
if {[run $dies $c] ne "done"} { fail "a run whose page cannot be left" }
veto::lift wait
set took [expr {[clock milliseconds] - $at}]
if {$took > 3000} { fail "a page that cannot be left held the run, or the browser, for $took ms" }
puts "PASS a page that cannot be left holds nothing up"

close $running
file delete -force $dir
puts "all veto cases passed"
