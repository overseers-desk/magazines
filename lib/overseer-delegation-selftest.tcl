#!/bin/sh
# the next line restarts under the newest tclsh available, the same trampoline
# bin/browser-serialiser uses, so a check runs on the interpreter the harness
# runs on rather than on whatever `tclsh` happens to point at \
exec "$(command -v tclsh9.0 || command -v tclsh)" "$0" "$@"
# overseer-delegation-selftest.tcl - offline check of what a delegated run makes
# of the overseer's reply: the result's text, and the exit code and line each
# kind of fault ends in.
#
# No overseer: a socket in this process answers /health, and answers /run with
# the frames a case set. `die` raises instead of exiting, so a case can read it.
#
#   ./lib/overseer-delegation-selftest.tcl
#
# Exits non-zero on the first mismatch; prints PASS per case otherwise.

set here [file dirname [file normalize [info script]]]
set serialiser [file join [file dirname $here] bin browser-serialiser]
source $serialiser

proc fail {msg} { puts "FAIL: $msg"; exit 1 }
foreach ch {stdout stderr} { chan configure $ch -encoding utf-8 }

# --- the stand-in overseer.
set frames ""
proc accept {ch args} {
    chan configure $ch -translation binary -blocking 0
    set ::req($ch) ""
    chan event $ch readable [list serve $ch]
}
proc serve {ch} {
    append ::req($ch) [read $ch]
    if {[eof $ch]} { close $ch; return }
    set end [string first "\r\n\r\n" $::req($ch)]
    if {$end < 0} return
    set length 0
    regexp -nocase {content-length: *(\d+)} $::req($ch) -> length
    if {[string length $::req($ch)] < $end + 4 + $length} return
    set body [expr {[string match "POST /run *" $::req($ch)] ? $::frames : "ok"}]
    puts -nonewline $ch "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n$body"
    close $ch
}
set server [socket -server accept -myaddr 127.0.0.1 0]
set ::env(BI_OVERSEER_PORT) [lindex [chan configure $server -sockname] 2]

proc die {code msg} { return -code error -errorcode [list DIED $code] $msg }
proc tray::notify {title msg} {}
proc expected_account {site} { return "" }

# Delegate a run the overseer answers with $json, a list of frames as text.
proc delegate {json} {
    set ::frames ""
    foreach f $json { append ::frames [encoding convertto utf-8 $f] "\n" }
    return [serialiser_delegate reddit.com/reddit-saved {}]
}

# --- the result is the text the skill emitted, whatever the overseer's JSON
# --- writer chose to escape: a C1 control, which tcllib's always is; a letter
# --- past Latin-1; an emoji sent as two halves.
foreach {what sent want} [list \
    "plain text"             "caf\u00e9 don\u2019t \U1F600"        "caf\u00e9 don\u2019t \U1F600" \
    "a C1 control"           "caf\u00e9 [string cat \\ u0085] end"  "caf\u00e9 \u0085 end" \
    "an escaped CJK letter"  "[string cat \\ u4e16] caf\u00e9"      "\u4e16 caf\u00e9" \
    "an escaped emoji"       "[string cat \\ ud83d \\ ude00] ok"    "\U1F600 ok"] {
    if {[catch {delegate [list {{"type":"heartbeat"}} "{\"result\":\"$sent\",\"fault\":null}"]} r]} {
        fail "$what: the delegated run raised: $r"
    }
    if {[dict get $r result] ne $want} { fail "$what: got '[dict get $r result]', want '$want'" }
}
puts "PASS a delegated result arrives as the text the skill emitted"

# --- a byte that is not UTF-8 costs one character, not the run.
set ::frames "{\"result\":\"ab\x85cd\",\"fault\":null}\n"
if {[catch {serialiser_delegate reddit.com/reddit-saved {}} r]} { fail "a stray byte ended the run: $r" }
if {[dict get $r result] ne "ab\uFFFDcd"} { fail "a stray byte: got '[dict get $r result]'" }
puts "PASS a byte that is not UTF-8 costs one character, not the run"

# --- each kind of fault ends in its own exit code, and its detail survives.
foreach {shape detail code line} {
    terminal   logged-out         77 {session missing: reddit.com}
    terminal   checkpoint         77 {checkpoint: reddit.com is challenging this browser}
    terminal   rate-limited       66 {terminal rate-limited}
    signed-out "since 05:20; pub- actions still run"  77 {session missing: reddit.com (since 05:20; pub- actions still run)}
    launch     "no page target"   78 {browser launch failed: no page target}
    no-skill   "no such file"     64 {overseer no-skill fault: no such file}
    skill      "caf\u00e9 shut"   65 {overseer skill fault: café shut}
    probe      "no answer"        65 {overseer probe fault: no answer}
} {
    set detail [subst -nocommands -novariables $detail]
    set json "{\"result\":null,\"fault\":{\"shape\":\"$shape\",\"detail\":\"$detail\"}}"
    if {![catch {delegate [list $json]} msg opts]} { fail "a $shape fault did not end the run" }
    if {[dict get $opts -errorcode] ne [list DIED $code] || $msg ne $line} {
        fail "a $shape fault: exit [lindex [dict get $opts -errorcode] 1] '$msg', want $code '$line'"
    }
}
puts "PASS each kind of overseer fault keeps its exit code and its detail"

# --- a ref that names no skill is bad usage with no overseer up either.
close $server
set ::env(BI_OVERSEER_PORT) 1
if {![catch {exec $serialiser nosuch.example/x 2>@1} out opts]} { fail "an unknown ref ran: $out" }
if {[lindex [dict get $opts -errorcode] 2] != 64 || [string match "*while executing*" $out]} {
    fail "an unknown ref with no overseer: [dict get $opts -errorcode] $out"
}
puts "PASS a ref that names no skill exits 64 with no overseer up"

puts "all overseer-delegation cases passed"
