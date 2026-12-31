#!/bin/sh
# the next line restarts under the newest tclsh available, the same trampoline
# bin/browser-serialiser uses, so a check runs on the interpreter the harness
# runs on rather than on whatever `tclsh` happens to point at \
exec "$(command -v tclsh9.0 || command -v tclsh)" "$0" "$@"
# browser-lifecycle-selftest.tcl - offline check that a run never leaves its
# browser on the profile, however the run ends, and that a launch clears one an
# earlier run left.
#
# No browser: a shell script that only waits stands in for Chromium. ps shows it
# under the command line it was started with, which is all the serialiser goes by.
#
#   ./lib/browser-lifecycle-selftest.tcl
#
# Exits non-zero on the first mismatch; prints PASS per case otherwise.

set here [file dirname [file normalize [info script]]]
set serialiser [file join [file dirname $here] bin browser-serialiser]
source $serialiser

# Debug ports of this process's own. A browser is found by its port, so two copies
# of this check at once would otherwise end each other's.
set base [expr {10000 + [pid] % 4000 * 10}]
proc port {n} { return [expr {$::base + $n}] }
set strays {}
proc reap {} { foreach pid $::strays { catch {exec kill -KILL $pid} } }
proc fail {msg} { puts "FAIL: $msg"; reap; exit 1 }
# A process that has ended but is not yet reaped by whatever adopted it is gone.
proc alive {pid} {
    return [expr {![catch {exec ps -o stat= -p $pid} stat] && ![string match Z* [string trim $stat]]}]
}
# True once $pid is gone, or 0 after 5 s.
proc goes {pid} {
    for {set i 0} {$i < 50} {incr i} {
        if {![alive $pid]} { return 1 }
        after 100
    }
    return 0
}

set tmpRoot [expr {[info exists ::env(TMPDIR)] && $::env(TMPDIR) ne "" ? $::env(TMPDIR) : "/tmp"}]
set dir [file join $tmpRoot browser-lifecycle-selftest-[pid]]
# A space in the path, as macOS has in "Application Support".
set udd [file join $dir "the profile"]
file mkdir $udd
set stub [file join $dir stub-browser]
set ch [open $stub w]
puts $ch "#!/bin/sh\nwhile :; do sleep 1; done"
close $ch
file attributes $stub -permissions 0755

# The endpoint answers at once and no overseer is up, unless a case says so.
proc browser_page_ws {port} { return ws://stub/$port }
set overseer 0
proc overseer_up {} { return $::overseer }
# Start a stand-in with exactly these flags: an orphan, its launcher gone, or one
# that a tool of another kind, a shell script here, still drives.
proc stray {args} {
    set pid [exec /bin/sh -c {"$0" "$@" >/dev/null 2>&1 & echo $!} $::stub {*}$args]
    lappend ::strays $pid
    return $pid
}
proc driven {args} {
    set tool [open [list | /bin/sh -c {"$0" "$@" >/dev/null 2>&1 & echo $!; wait} $::stub {*}$args] r]
    set pid [gets $tool]
    lappend ::strays $pid
    return $pid
}
# Name $pid the profile's holder, as Chromium does.
proc holds {udd pid} {
    file delete [file join $udd SingletonLock]
    exec ln -s a-host-$pid [file join $udd SingletonLock]
}

# --- a run that ends on its own takes its browser and its guard with it.
browser_launch $stub $udd UA en [port 1]
set pid [dict get $::Browser pid]
set guard [pid [dict get $::Browser guard]]
if {![alive $pid] || ![alive $guard]} { fail "launch left no browser or no guard running" }
browser_teardown
if {[alive $pid]} { fail "teardown left the browser running" }
if {[alive $guard]} { fail "teardown left the guard running" }
if {$::Browser ne ""} { fail "teardown left a browser recorded: $::Browser" }
browser_teardown   ;# nothing to tear down is not an error
puts "PASS teardown takes the browser and its guard"

# --- a launch that fails while waiting for the endpoint is still torn down.
rename browser_page_ws real_page_ws
proc browser_page_ws {port} { error "poll died" }
if {![catch {browser_launch $stub $udd UA en [port 2]}]} { fail "a failed poll did not raise" }
set pid [dict get $::Browser pid]
browser_teardown
if {[alive $pid]} { fail "a launch that failed in the endpoint poll left its browser" }
rename browser_page_ws {}
rename real_page_ws browser_page_ws
puts "PASS a launch that fails in the endpoint poll leaves no browser"

# --- a run that is killed, SIGKILL included, leaves no browser: the guard goes
# --- on the closed pipe, not on a signal the dying run would have to handle.
set child [file join $dir child.tcl]
set ch [open $child w]
puts $ch [list source $serialiser]
puts $ch {proc browser_page_ws {port} { return ws://stub }; proc overseer_up {} { return 0 }}
puts $ch [list browser_launch $stub $udd UA en [port 3]]
puts $ch {puts [dict get $::Browser pid]; flush stdout; after 60000}
close $ch
foreach sig {TERM KILL} {
    set run [open [list | [info nameofexecutable] $child 2>@1] r]
    set pid [gets $run]
    if {![string is integer -strict $pid] || ![alive $pid]} { fail "the child run launched nothing: $pid" }
    exec kill -$sig [pid $run]
    set gone [goes $pid]
    catch {close $run}
    if {!$gone} { fail "a run killed with SIG$sig left its browser (pid $pid)" }
}
puts "PASS a run killed with SIGTERM or SIGKILL leaves no browser"

# --- a launch clears an ownerless agent's browser off the profile. It goes by the
# --- holder Chromium names, so a process that merely has the flags in its command
# --- line is not mistaken for one.
set bystander [stray --prompt "why does --user-data-dir=$udd --headless hang?"]
set left      [stray --user-data-dir=$udd --headless=new --remote-debugging-port=[port 4] about:blank]
holds $udd $left
after 200
if {[browser_orphan $udd] ne $left} { fail "agent on the profile: [browser_orphan $udd], want $left" }
set realStderr [open [file join $dir stderr] w]
rename puts real_puts
proc puts {args} {
    if {[lindex $args 0] eq "stderr"} { real_puts $::realStderr [lindex $args 1]; return }
    real_puts {*}$args
}
browser_launch $stub $udd UA en [port 6]
rename puts {}
rename real_puts puts
close $realStderr
if {[alive $left]} { fail "the launch left an earlier run's browser on the profile" }
if {![alive $bystander]} { fail "the launch killed a process that is not the profile's holder" }
browser_teardown
puts "PASS a launch clears an earlier run's browser, and only the profile's holder"

# --- a window the person opened holds the profile with neither agent flag; a
# --- browser whose launcher lives is still driven; and with an overseer up the
# --- holder is the overseer's. None is touched.
set person [stray --user-data-dir=$udd]
holds $udd $person
after 200
browser_sweep $udd
if {![alive $person]} { fail "the sweep killed a window the person opened" }
set live [driven --user-data-dir=$udd --headless=new --remote-debugging-port=[port 9] about:blank]
holds $udd $live
after 200
browser_sweep $udd
if {![alive $live]} { fail "the sweep killed a browser whose launcher still drives it" }
set theirs [stray --user-data-dir=$udd --headless=new --remote-debugging-port=[port 7] about:blank]
holds $udd $theirs
after 200
set overseer 1
browser_sweep $udd
if {![alive $theirs]} { fail "the sweep killed a browser an overseer may own" }
puts "PASS the sweep leaves a person's window, a driven browser and an overseer's alone"

reap
file delete -force $dir
puts "all browser-lifecycle cases passed"
