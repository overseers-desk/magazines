#!/bin/sh
# the next line restarts under the newest tclsh available, the same trampoline
# bin/browser-serialiser uses, so a check runs on the interpreter the harness
# runs on rather than on whatever `tclsh` happens to point at \
exec "$(command -v tclsh9.0 || command -v tclsh)" "$0" "$@"
# browser-lifecycle-selftest.tcl - offline check that a run never leaves its
# browser on the profile, however the run ends, that a launch clears one an
# earlier run left, that no launch costs the profile its sign-ins, and that a
# run can see which other run it waits behind.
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

# --- a launch that could not read the profile's cookies is refused, since
# --- Chromium deletes what it cannot read. A script stands in for gdbus and
# --- answers as the real one did for each state of a real keyring.
set overseer 0
set ::env(XDG_CURRENT_DESKTOP) GNOME
set bin [file join $dir bin]
file mkdir $bin
set ::env(PATH) $bin:$::env(PATH)
proc keyring {status answer} {
    set f [file join $::bin gdbus]
    set ch [open $f w]
    puts $ch "#!/bin/sh\necho \"$answer\"\nexit $status"
    close $ch
    file attributes $f -permissions 0755
}
# A profile whose jar holds one cookie under each of $tags; none, no jar.
proc profile {name tags} {
    set udd [file join $::dir $name]
    file mkdir [file join $udd "Profile 2"]
    if {[llength $tags]} {
        exec python3 -I -c {
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("create table cookies (name text, encrypted_value blob, path text)")
for tag in sys.argv[2:]:
    # A keyring's value is the tag and blocks of 16; `chance` is some other scheme's,
    # with the tag's three letters somewhere in it.
    value = {"plain": b"", "chance": b"v10" + bytes(16) + b"v11" + bytes(29)}.get(tag, tag.encode() + bytes(range(128, 176)))
    db.execute("insert into cookies values (?, ?, '/')", (tag, value))
db.commit()
} [file join $udd "Profile 2" Cookies] {*}$tags
    }
    return $udd
}
# 1 when a launch on $udd goes ahead, else the message it was refused with.
proc launches {udd} {
    if {[catch {browser_launch $::stub $udd UA en [port 8]} msg opts]} {
        if {$::Browser ne ""} { fail "a refused launch started a browser" }
        if {[dict get $opts -errorcode] ne {SERIALISER_ENV 1}} { fail "a refused launch: [dict get $opts -errorcode] $msg" }
        return $msg
    }
    browser_teardown
    return 1
}
set held  [profile held  {v10 v11 plain}]
set newer [profile newer {v12}]
set plain [profile plain {v10 plain chance}]
set empty [profile empty {}]

keyring 0 "(<false>,)"
if {[launches $held] ne "1"} { fail "an unlocked keyring: [launches $held]" }
keyring 0 "(<true>,)"
foreach udd [list $held $newer] {
    if {![string match "the desktop keyring is locked. *would delete every sign-in*" [launches $udd]]} {
        fail "a locked keyring under [file tail $udd]: [launches $udd]"
    }
}
foreach udd [list $plain $empty] {
    if {[launches $udd] ne "1"} { fail "a profile with nothing to lose ([file tail $udd]): [launches $udd]" }
}
# Chromium loads the profiles Local State names, so only their jars count. The
# jar here is in Profile 2.
foreach {state want} {
    {{"profile":{"last_used":"Default","last_active_profiles":["Default"]}}}    1
    {{"profile":{"last_used":"Profile 2"}}}                                     0
    {{"profile":{"last_used":"Default","last_active_profiles":["Profile 2"]}}}  0
    {{"profile":{}}}                                                            1
    {not json}                                                                  0
} {
    set ch [open [file join $held "Local State"] w]
    puts $ch $state
    close $ch
    if {([launches $held] eq "1") != $want} { fail "a locked keyring under Local State $state: [launches $held]" }
}
keyring 1 "Error connecting: no session bus"
if {![string match "*cannot be reached from here (Error connecting: no session bus)*" [launches $held]]} {
    fail "no session bus: [launches $held]"
}
# With no python3 the jar's bytes answer, and a machine that never had a keyring
# is not turned away.
rename browser_which real_which
proc browser_which {names} { return [expr {$names eq "python3" ? "" : [real_which $names]}] }
if {[launches $plain] ne "1"} { fail "no python3, nothing to lose: [launches $plain]" }
if {[launches $held] eq "1"} { fail "no python3, a keyring cookie: launched" }
rename browser_which {}
rename real_which browser_which
set ::env(XDG_CURRENT_DESKTOP) KDE
if {[launches $held] ne "1"} { fail "KDE, whose wallet is not asked: [launches $held]" }
puts "PASS a launch that would delete the profile's sign-ins is refused, and no other"

# --- the lock's holder can be read: which run, since when, and nothing of its
# --- arguments. A script under the serialiser's name stands in for a run.
set lock [file join $dir lock]
proc lock_path {} { return $::lock }
proc lastrun_path {} { return $::lock.lastrun }
proc sitehold_path {} { return $::lock.sitehold }
set ::env(BROWSER_SERIALISER_MIN_GAP_SECS) 0
set run [file join $bin browser-serialiser]
set ch [open $run w]
puts $ch "#!/bin/sh\nsleep 2"
close $ch
file attributes $run -permissions 0755
proc held_by {args} {
    set pid [exec {*}$args >/dev/null 2>@1 &]
    set ch [open $::lock w]
    puts -nonewline $ch $pid
    close $ch
    after 100
    return $pid
}
if {[lock_holder] ne "free"} { fail "with no lockfile: [lock_holder]" }
foreach {args doing} {
    {linkedin.com/auth-parse-search fake.member HUNTER2}        linkedin.com/auth-parse-search
    {--dump -t 60 https://example.org/page?token=HUNTER2}       {--dump https://example.org/page}
} {
    set pid [held_by $run {*}$args]
    set line [lock_holder]
    if {![regexp {^held by pid (\d+) since \d{4}-\d\d-\d\d \d\d:\d\d:\d\d [-+]\d{4}: (.*?)(, run by \S+ \(pid \d+\))?$} $line -> who what]
            || $who != $pid || $what ne $doing} { fail "the holder reads: $line" }
    if {[string first HUNTER2 $line] >= 0} { fail "the holder's arguments are in: $line" }
}
# A run that has to wait says so once, and goes when the holder does.
set said {}
rename serialiser::Diag real_diag
proc serialiser::Diag {line args} { lappend ::said $line }
set token [lock_acquire 10]
rename serialiser::Diag {}
rename real_diag serialiser::Diag
if {[llength $said] != 1 || ![string match "browser-serialiser: waiting for the browser, held by pid $pid since *" [lindex $said 0]]} {
    fail "a waiting run said: $said"
}
lock_release $token
if {[lock_holder] ne "free"} { fail "after the release: [lock_holder]" }
puts "PASS a run can see which run holds the browser, and none of its arguments"

# --- waiters that find a dead holder all at once: one wins at a time. Each holds
# --- the lock 60 ms and notes when; two spans that overlap are two winners.
set waiter [file join $dir waiter.tcl]
set ch [open $waiter w]
puts $ch [string map [list @BIN@ $serialiser @LOCK@ $lock] {
    source {@BIN@}
    proc lock_path {} { return {@LOCK@} }
    proc lastrun_path {} { return {@LOCK@.lastrun} }
    proc sitehold_path {} { return {@LOCK@.sitehold} }
    proc serialiser::Diag {args} {}
    while {[clock milliseconds] < [lindex $argv 0]} {}
    set token [lock_acquire 20]
    set from [clock microseconds]
    after 60
    puts "$from [clock microseconds]"
    lock_release $token
}]
close $ch
foreach round {1 2 3} {
    set ch [open $lock w]
    puts -nonewline $ch 999999
    close $ch
    set at [expr {[clock milliseconds] + 400}]
    set runs [lmap i {1 2 3 4} {open [list | [info nameofexecutable] $waiter $at 2>@1] r}]
    set spans [lsort -integer -index 0 [lmap r $runs {string trim [read $r]}]]
    foreach r $runs { close $r }
    foreach a [lrange $spans 0 end-1] b [lrange $spans 1 end] {
        if {[lindex $b 0] < [lindex $a 1]} { fail "two runs held the lock at once: $spans" }
    }
}
if {[llength [glob -nocomplain $lock $lock.clearing $lock.\[0-9\]*]]} { fail "the lock left files behind: [glob $lock*]" }
puts "PASS of the waiters that meet a dead holder, one wins at a time"

reap
file delete -force $dir
puts "all browser-lifecycle cases passed"
