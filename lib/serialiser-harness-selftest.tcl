#!/bin/sh
# the next line restarts under the newest tclsh available, the same trampoline
# bin/browser-serialiser uses, so a check runs on the interpreter the harness
# runs on rather than on whatever `tclsh` happens to point at \
exec "$(command -v tclsh9.0 || command -v tclsh)" "$0" "$@"
# serialiser-harness-selftest.tcl - offline check of the harness's site
# confinement (the optional 4th serialiser::run argument) and the SiteOf fold.
#
# No browser: a fake cdp::Client stands in, with a redirect map so a nav can
# land somewhere other than where it was pointed, the silent-rebase drift the
# confinement exists to catch. Pacing is zeroed for the runs because the fold
# and the confinement decisions are under test here, not the cadence. The tiny
# probe skills are written to a scratch directory at runtime and removed on
# success (left in place on a failure, for inspection).
#
#   tclsh serialiser-harness-selftest.tcl
#
# Exits non-zero on the first mismatch; prints PASS per case otherwise.

package require json

set here [file dirname [file normalize [info script]]]
::tcl::tm::path add $here
package require cdp                                ;# the harness's Sleep reads ::cdp::PumpMode
source [file join $here serialiser-harness.tcl]

proc fail {msg} { puts "FAIL: $msg"; exit 1 }

# Root anchors the safe interp's skills/lib access path; the probe skills
# themselves live outside it (run takes an absolute path, and the safe interp
# is granted the skill's own directory wherever it is).
serialiser::setRoot [file normalize [file join $here .. ..]]
set serialiser::PaceDefaults {
    nav   {base 0 jitter 0}
    api   {base 0 jitter 0}
    click {base 0 jitter 0}
    type  {base 0 jitter 0}
}

# --- SiteOf: the registrable-site fold, the shared half of the cross-repo
# --- confinement contract (the runner folds with the same rule on its side).
foreach {input want} {
    https://WWW.LinkedIn.com:443/feed          linkedin.com
    https://instagram.com/a?next=b             instagram.com
    http://user:pw@deep.shop.example.com.au:8443/x  example.com.au
    https://news.bbc.co.uk/politics            bbc.co.uk
    www.example.org                            example.org
    example.com.                               example.com
    127.0.0.1:9222                             127.0.0.1
    linkedin.com                               linkedin.com
} {
    set got [serialiser::SiteOf $input]
    if {$got ne $want} { fail "SiteOf $input -> $got (want $want)" }
}
puts "PASS SiteOf folds host spellings to the registrable site"

# --- The stand-in client: one proc dispatching on the method word, since that
# --- is all the harness does with $Cdp (no instances needed, the cases run one
# --- at a time). $redirects maps a requested URL to its landing; anything
# --- unmapped lands where it was pointed. The title is benign so ClassifyWall
# --- stays quiet.
namespace eval fakecdp {
    variable Url ""
    variable Landed 0        ;# when the page now there was opened, in ms
    variable Redirects {}
    variable Arriving {}
    variable Parked {}
    variable FetchReply {}
}
proc fakecdp::reset {redirects {arriving {}}} {
    variable Url
    variable Redirects
    variable Arriving
    variable Parked
    set Url ""
    set Redirects $redirects
    set Arriving $arriving
    set Parked {}
}
# $Arriving holds events the browser sends while the skill waits: drainEvents
# parks them, as the real client does, and events/clearEvents read the park.
proc fakecdp {method args} {
    upvar #0 fakecdp::Url Url fakecdp::Landed Landed fakecdp::Redirects Redirects \
        fakecdp::Arriving Arriving fakecdp::Parked Parked
    switch -- $method {
        cdp - cdpBuffered {
            lassign $args cdpMethod params
            if {$cdpMethod eq "Page.navigate"} {
                set u [dict get $params url]
                if {$u eq "no-scheme.example"} {
                    return [dict create error [dict create code -32602 \
                        message "Cannot navigate to invalid URL"]]
                }
                # Two ways a navigation is aborted: the answer held no page and the
                # browser stays put, or the page there sent itself elsewhere first. The
                # page that stays may put another URL on itself, and the one sent for
                # may have the same.
                after 5
                if {[regexp {/no-content(?:-at=(.*))?$} $u -> rewritten]} {
                    if {$rewritten ne ""} { set Url $rewritten }
                    return [dict create result [dict create errorText net::ERR_ABORTED]]
                }
                set Landed [clock milliseconds]
                after 5
                if {[regexp {/overtaken-by=(.*)$} $u -> elsewhere]} {
                    set Url $elsewhere
                    return [dict create result [dict create errorText net::ERR_ABORTED]]
                }
                set Url [expr {[dict exists $Redirects $u] ? [dict get $Redirects $u] : $u}]
            }
            return {}
        }
        evaluate {
            set js [lindex $args 0]
            if {$js eq {window.location.href}} { return $Url }
            if {$js eq {document.title}} { return "A quiet page" }
            if {$js eq {performance.now()}} { return [expr {[clock milliseconds] - $Landed + 0.5}] }
            if {[string first "fetch(" $js] >= 0} { return $::fakecdp::FetchReply }
            return ""
        }
        drainEvents { lappend Parked {*}$Arriving; set Arriving {}; return {} }
        events      { return $Parked }
        clearEvents { set Parked {}; return {} }
        close       { return {} }
    }
    error "fakecdp: unexpected method '$method'"
}

# --- Probe skills. Each catches the verb's raise so the run reaches its end
# --- and surfaces the terminal through the SERIALISER_TERMINAL errorcode, the
# --- graceful path a contract-following skill takes; what it emitted survives
# --- in serialiser::Run for the assertions even when run raises.
set tmpRoot [expr {[info exists ::env(TMPDIR)] && $::env(TMPDIR) ne "" ? $::env(TMPDIR) : "/tmp"}]
set skillDir [file join $tmpRoot serialiser-harness-selftest-[pid]]
file mkdir $skillDir
foreach {name body} {
    emit-astral {
        # Emit the caption a live instagram run died on: the site sends the
        # emoji as an escaped surrogate pair, and tcllib's json hands back the
        # two halves rather than the character.
        proc serialiser_run {skillArgs} {
            package require json
            set body "{\"caption\":\"Come and experience this at @historicrivermill \\ud83d\\udc0e \"}"
            set d [::json::json2dict $body]
            emit [dict get $d caption]
        }
    }
    emit-lone-half {
        # A high half with no partner: nothing stands for it, so it goes.
        proc serialiser_run {skillArgs} {
            emit "before[format %c 0xD83D]after"
        }
    }
    nav-each {
        # Nav every arg URL in turn; emit the last landing.
        proc serialiser_run {skillArgs} {
            set last ""
            foreach u $skillArgs { set last [nav $u --wait 0] }
            emit "ok $last"
        }
    }
    nav-catch {
        # Nav the one arg, expecting the verb to raise; emit what state shows.
        proc serialiser_run {skillArgs} {
            if {[catch {nav [lindex $skillArgs 0] --wait 0}]} {
                emit "caught [dict get [state] terminal]"
                return
            }
            emit "no-error"
        }
    }
    cap-catch {
        # As nav-catch, through the capture verb.
        proc serialiser_run {skillArgs} {
            if {[catch {capture [lindex $skillArgs 0] --seconds 0}]} {
                emit "caught [dict get [state] terminal]"
                return
            }
            emit "no-error"
        }
    }
    puts-stderr {
        # Diagnostics the legacy way, then a result.
        proc serialiser_run {skillArgs} {
            puts stderr "diag line"
            puts -nonewline stderr "open"
            emit ok
        }
    }
    all-diagnostics {
        # Every line a run writes on the side, then a result.
        proc serialiser_run {skillArgs} {
            puts stderr "progress"
            puts -nonewline stderr "open"
            log "a log line"
            nav "https://old.reddit.com/" --wait 0
            emit [api "/r/x/search.json"]
        }
    }
    dwell-harvest {
        # A response that arrives during a dwell reaches the next harvest.
        proc serialiser_run {skillArgs} {
            dwell 0
            set urls {}
            foreach r [harvest --match {*graphql*}] { lappend urls [lindex $r 0] }
            emit $urls
        }
    }
    secret-login {
        # serialiser: secret-args
        proc serialiser_run {skillArgs} { emit ok }
    }
    api-drift {
        # A covering nav on the granted site, then an api naming another site.
        proc serialiser_run {skillArgs} {
            lassign $skillArgs cover site
            nav $cover --wait 0
            if {[catch {api "/api/v1/feed/user/1/" --site $site}]} {
                emit "caught [dict get [state] terminal]"
                return
            }
            emit "no-error"
        }
    }
    api-wall {
        # A covered api fetch the site refuses; the skill keeps what it caught.
        proc serialiser_run {skillArgs} {
            nav "https://old.reddit.com/" --wait 0
            if {[catch {api "/r/x/search.json"} msg]} {
                emit "[dict get [state] terminal] | $msg"
                return
            }
            emit "no-error"
        }
    }
} {
    set ch [open [file join $skillDir $name.tcl] w]
    puts $ch $body
    close $ch
}

# Run $skill (a probe name) with $navArgs; $site "" runs the 3-arg call, the
# arity older runners use, anything else the confined 4-arg call. Returns a
# dict: ok (1 emitted result returned, 0 raised), out (result or error
# message), code (the -errorcode), emitted (what the skill emitted, read from
# the harness state even when run raised past the return).
proc runprobe {skill redirects navArgs {site ""} {arriving {}}} {
    fakecdp::reset $redirects $arriving
    set path [file join $::skillDir $skill.tcl]
    if {$site eq ""} {
        set ok [expr {![catch {serialiser::run $path fakecdp $navArgs} out opts]}]
    } else {
        set ok [expr {![catch {serialiser::run $path fakecdp $navArgs $site} out opts]}]
    }
    return [dict create ok $ok out $out \
        code [expr {$ok ? "" : [dict get $opts -errorcode]}] \
        emitted [dict get $serialiser::Run emitted]]
}

# --- 3-arg call unchanged: unconfined, so roaming across sites still passes.
set r [runprobe nav-each {} {https://www.instagram.com/a/ https://other.example/away}]
if {![dict get $r ok] || [dict get $r out] ne "ok https://other.example/away"} {
    fail "3-arg call: want unconfined roam, got $r"
}
puts "PASS 3-arg call unchanged (empty site confines nothing)"

# --- A refused Page.navigate raises; the old page is not reported as the landing.
set r [runprobe nav-each {} {no-scheme.example}]
if {[dict get $r ok] || [string first "Page.navigate: Cannot navigate to invalid URL" [dict get $r out]] < 0} {
    fail "refused navigate did not raise: $r"
}
puts "PASS a refused Page.navigate raises"

# --- nor does a nav the browser aborted report the page it never left: the site
# --- answered with nothing to show (a 204, a file), and the old page still stands.
set r [runprobe nav-each {} {https://example.org/a https://example.org/no-content}]
if {[dict get $r ok] || ![string match "*nav got no page (net::ERR_ABORTED: *still at https://example.org/a)*" [dict get $r out]]} {
    fail "an aborted navigate: $r"
}
set r [runprobe nav-each {} {https://example.org/a https://example.org/no-content-at=https://example.org/b}]
if {[dict get $r ok] || ![string match "*still at https://example.org/b)*" [dict get $r out]]} {
    fail "an aborted navigate, the page changing its own URL meanwhile: $r"
}
set r [runprobe cap-catch {} {https://example.org/no-content}]
if {![dict get $r ok] || [dict get $r emitted] ne "no-error"} { fail "an aborted capture: $r" }
puts "PASS a navigation the browser aborted does not pass for an arrival"

# --- a page that sends itself elsewhere while the harness's nav is still waiting on
# --- the site aborts that nav too (a sign-in form's own redirect does). The browser
# --- has landed, and the landing is read as any other, a login wall included.
set r [runprobe nav-each {} {https://example.org/a https://example.org/overtaken-by=https://example.org/account}]
if {![dict get $r ok] || [dict get $r out] ne "ok https://example.org/account"} { fail "a nav the page overtook: $r" }
set r [runprobe nav-each {} {https://example.org/a https://example.org/overtaken-by=https://example.org/a}]
if {![dict get $r ok] || [dict get $r out] ne "ok https://example.org/a"} { fail "a nav the page overtook by loading itself again: $r" }
foreach probe {nav-each cap-catch} {
    set r [runprobe $probe {} {https://example.org/overtaken-by=https://example.org/accounts/login/}]
    if {[dict get $r code] ne {SERIALISER_TERMINAL logged-out}} { fail "$probe overtaken by a login page: $r" }
}
puts "PASS a navigation the page itself overtook lands where the page went"

# --- 4-arg, landings on the granted site: exact host and www. sibling both
# --- fold to the grant, and a caller-spelled www. grant folds too.
set r [runprobe nav-each {} {https://instagram.com/a/} instagram.com]
if {![dict get $r ok]} { fail "matching site: $r" }
puts "PASS 4-arg with matching site passes"

set r [runprobe nav-each {} {https://www.instagram.com/b/} instagram.com]
if {![dict get $r ok]} { fail "sibling hostname: $r" }
set r [runprobe nav-each {} {https://instagram.com/c/} www.instagram.com]
if {![dict get $r ok]} { fail "caller-spelled www. grant: $r" }
puts "PASS sibling hostnames of the granted site pass"

# --- Off-site landings terminate off-site: a direct nav to another registrable
# --- site, and a redirect that rebases the landing off the granted site.
set r [runprobe nav-catch {} {https://evil.example/steal} instagram.com]
if {[dict get $r code] ne {SERIALISER_TERMINAL off-site} \
        || [dict get $r emitted] ne "caught off-site"} {
    fail "nav off-site: $r"
}
puts "PASS nav landing on another registrable site terminates off-site"

set r [runprobe nav-catch \
    {https://www.instagram.com/x/ https://evil.example/landing} \
    {https://www.instagram.com/x/} instagram.com]
if {[dict get $r code] ne {SERIALISER_TERMINAL off-site} \
        || [dict get $r emitted] ne "caught off-site"} {
    fail "nav redirected off-site: $r"
}
puts "PASS redirect off the granted site terminates off-site"

set r [runprobe cap-catch {} {https://evil.example/c/} instagram.com]
if {[dict get $r code] ne {SERIALISER_TERMINAL off-site} \
        || [dict get $r emitted] ne "caught off-site"} {
    fail "capture off-site: $r"
}
puts "PASS capture landing off the granted site terminates off-site"

# --- api drift: the covering nav is on the granted site, the api's --site
# --- names another one, so the fetch is refused before it fires.
set r [runprobe api-drift {} {https://www.instagram.com/self/ evil.example} instagram.com]
if {[dict get $r code] ne {SERIALISER_TERMINAL off-site} \
        || [dict get $r emitted] ne "caught off-site"} {
    fail "api drifted site: $r"
}
puts "PASS api with a drifted site terminates off-site"

# --- the emitted result is writable: a surrogate pair is folded into the
# --- character it stands for, and an unpaired half is dropped. Both are
# --- checked by writing to a real utf-8 channel, which is where the live run
# --- died with the result already built.
set r [runprobe emit-astral {} {}]
set emitted [dict get $r emitted]
if {[string first [format %c 0x1F40E] $emitted] < 0} {
    fail "emit did not fold the surrogate pair: $emitted"
}
foreach ch [split $emitted ""] {
    scan $ch %c v
    if {$v >= 0xD800 && $v <= 0xDFFF} { fail "emit left a surrogate half in the result" }
}
set probeOut [file join $skillDir written.txt]
set ch [open $probeOut w]
fconfigure $ch -encoding utf-8
if {[catch {puts $ch $emitted} werr]} { close $ch; fail "the emitted result will not write: $werr" }
close $ch
file delete -force $probeOut
puts "PASS an escaped emoji survives emit and writes to a utf-8 channel"

set r [runprobe emit-lone-half {} {}]
if {[dict get $r emitted] ne "beforeafter"} {
    fail "an unpaired surrogate half should be dropped, got [dict get $r emitted]"
}
puts "PASS an unpaired surrogate half is dropped"

# --- a skill's bare puts stderr goes through the host's puts: an overseer
# --- renames puts to send stderr to its log, its fd 2 being a terminal that may
# --- be gone (a write there killed a live instagram run with EIO).
set ::hostStderr {}
rename puts ::_selftest_real_puts
proc puts {args} {
    if {[lindex $args end-1] eq "stderr"} { lappend ::hostStderr $args; return }
    ::_selftest_real_puts {*}$args
}
set r [runprobe puts-stderr {} {}]
rename puts {}
rename ::_selftest_real_puts puts
if {![dict get $r ok] || [dict get $r emitted] ne "ok"} { fail "puts-stderr run: $r" }
if {$::hostStderr ne {{stderr {diag line}} {-nonewline stderr open}}} {
    fail "a skill's stderr bypassed the host's puts: $::hostStderr"
}
puts "PASS a skill's puts stderr reaches the host's puts"

# --- a host stderr that takes no write (a terminal that has since closed answers
# --- every one with EIO) costs the diagnostics, not the run: the skill's own
# --- puts, its log lines, and the harness's line on each api fetch.
set fakecdp::FetchReply [json::write object status 200 body [json::write string {{"ok":1}}]]
rename puts ::_selftest_real_puts
proc puts {args} {
    if {[lindex $args end-1] eq "stderr"} { error {error writing "stderr": input/output error} }
    ::_selftest_real_puts {*}$args
}
set r [runprobe all-diagnostics {} {}]
rename puts {}
rename ::_selftest_real_puts puts
set fakecdp::FetchReply {}
if {![dict get $r ok] || [dict get $r emitted] ne {{"ok":1}}} {
    fail "a stderr that refuses writes ended the run: $r"
}
puts "PASS a stderr that refuses every write does not end a run"

# --- dwell parks what arrives meanwhile for harvest: the real client reads the
# --- browser's events only while something drains the socket, and an event left
# --- unread was discarded by the next unbuffered call (an instagram search typed
# --- into its box, then dwelled, harvested nothing).
set arriving [list [dict create method Network.responseReceived params [dict create \
    requestId r1 response [dict create url https://www.instagram.com/api/graphql status 200]]]]
set r [runprobe dwell-harvest {} {} "" $arriving]
if {![dict get $r ok] || [dict get $r emitted] ne "https://www.instagram.com/api/graphql"} {
    fail "a response arriving during dwell did not reach harvest: $r"
}
puts "PASS a response arriving during a dwell reaches the next harvest"

# --- LogArgs: a skill marked secret-args logs its argument count, not its
# --- arguments; an unmarked one keeps its argv for a post-mortem.
set logDir [file join $skillDir log]
serialiser::setLogDir $logDir
serialiser::Log run [serialiser::LogArgs [file join $skillDir secret-login.tcl] \
    {fake.member@example.org FAKE-PASSWORD-123 --stays}]
serialiser::Log run [serialiser::LogArgs [file join $skillDir nav-each.tcl] \
    {https://example.org/q}]
serialiser::setLogDir ""
set ch [open [file join $logDir skill.log] r]
set logged [read $ch]
close $ch
if {[string first FAKE-PASSWORD-123 $logged] >= 0 || [string first argc=3 $logged] < 0} {
    fail "a secret-args skill's arguments reached the log: $logged"
}
if {[string first argv=https://example.org/q $logged] < 0} {
    fail "an unmarked skill's argv is missing from the log: $logged"
}
puts "PASS a secret-args skill logs its argument count, not its arguments"

# --- a 403 stops the run as `refused`, not as a sign-out, since a block page
# --- answers 403 too and no sign-in clears it; the page's words reach both the
# --- skill's catch and the run's outcome.
set fakecdp::FetchReply [json::write object status 403 body [json::write string \
    {<body class=theme-beta><div><style>.theme-light{--rem:1rem}</style><p>You've been blocked by network security.</p><p>If you think you've been blocked by mistake, file a ticket below.</p></div></body>}]]
set r [runprobe api-wall {} {}]
set said "HTTP 403 on /r/x/search.json: You've been blocked by network security. If you think you've been blocked by mistake, file a ticket below."
if {[dict get $r ok] || [dict get $r code] ne {SERIALISER_TERMINAL refused}} {
    fail "a 403 should end the run terminal refused: $r"
}
if {[dict get $r emitted] ne "refused | serialiser: refused, $said"} {
    fail "the skill did not catch the page's words: [dict get $r emitted]"
}
if {[dict get $r out] ne "serialiser: terminal refused ($said)"} {
    fail "the run outcome lost the page's words: [dict get $r out]"
}
puts "PASS a 403 stops the run as refused, carrying the page's words"

# --- a 401 is the site saying the request carried no sign-in: `logged-out`.
set fakecdp::FetchReply [json::write object status 401 body [json::write string {}]]
set r [runprobe api-wall {} {}]
if {[dict get $r ok] || [dict get $r code] ne {SERIALISER_TERMINAL logged-out}} {
    fail "a 401 should end the run terminal logged-out: $r"
}
puts "PASS a 401 stops the run as logged-out"
set fakecdp::FetchReply {}

# --- download: a file behind a signed link is fetched here, and the link, which
# --- opens the file to whoever has it, stays out of curl's command line, the log
# --- and every message. A script stands in for curl: it keeps its arguments and
# --- its stdin, gives the body on stdout, and on stderr the status it was told to.
set site [file join $skillDir probe.example]
set stubs [file join $skillDir stubs]
file mkdir $site $stubs
set ch [open [file join $site fetch.tcl] w]
puts $ch {proc serialiser_run {skillArgs} { emit [list [catch {download {*}$skillArgs} r] $r] }}
close $ch
proc curl_answers {status body {exit 0}} {
    set f [file join $::stubs curl]
    set ch [open $f w]
    puts $ch "#!/bin/sh\necho \"\$@\" > '$::stubs/argv'\ncat > '$::stubs/stdin'\nprintf '%s' '$body'"
    puts $ch "\[ $exit = 0 \] || echo 'curl: ($exit) transfer closed early' >&2"
    puts $ch "printf '\\n$status' >&2; exit $exit"
    close $ch
    file attributes $f -permissions 0755
}
proc slurp {f} { set ch [open $f r]; set d [read $ch]; close $ch; return $d }
proc download {args} {
    foreach f {argv stdin} { file delete [file join $::stubs $f] }
    return [serialiser::run [file join $::site fetch.tcl] fakecdp $args]
}
set priorPath $::env(PATH)
set ::env(PATH) $stubs:$priorPath
set ::env(XDG_DATA_HOME) [file join $skillDir data]
set priorHosts $serialiser::DownloadHosts
set serialiser::DownloadHosts {probe.example {*.files.example}}
set logDir [file join $skillDir download-log]
serialiser::setLogDir $logDir

set link https://eu.files.example/a%20b.mp3?Signature=SECRET&Expires=172800
curl_answers 200 first
lassign [download $link rec-1.mp3] failed path
set want [file join $skillDir data magazines probe.example rec-1.mp3]
if {$failed || $path ne $want || [slurp $path] ne "first"} { fail "download: $failed $path" }
if {[file attributes $path -permissions] % 0o100 != 0} { fail "the download is open to others: [file attributes $path -permissions]" }
if {[string first $link [slurp [file join $stubs stdin]]] < 0} { fail "the link never reached curl" }
if {[string match "-q *" [slurp [file join $stubs argv]]] != 1} { fail "curl would read a ~/.curlrc: [slurp [file join $stubs argv]]" }
# A part a killed download left goes with the next one; a live one's stays.
foreach p [list 999999 [pid]] { close [open $path.$p.part w] }
curl_answers 200 second
lassign [download $link rec-1.mp3] failed path
if {$failed || [slurp $path] ne "second"} { fail "a second download did not replace the first" }
if {[file exists $path.999999.part]} { fail "a killed download's part was left in place" }
curl_answers 403 "<SignatureProvided>SECRET</SignatureProvided>"
lassign [download $link rec-1.mp3] failed why403
if {!$failed || $why403 ne "download: HTTP 403 from https://eu.files.example/a%20b.mp3"} { fail "a refused link: $why403" }
if {[slurp $path] ne "second" || [llength [glob [file dirname $path]/*]] != 1} { fail "a refused link touched the earlier file" }
# A transfer that breaks off after the 200 is no download, whatever the status says.
curl_answers 200 half 18
lassign [download $link rec-1.mp3] failed why18
if {!$failed || $why18 ne "download: https://eu.files.example/a%20b.mp3 did not come whole (curl: (18) transfer closed early)"} {
    fail "a transfer that broke off: $failed $why18"
}
if {[slurp $path] ne "second"} { fail "a transfer that broke off replaced the earlier file" }
# Nor is one the disk had no room for. With the event loop running, as it is under an
# overseer, the copy tells of that to a callback.
proc full_disk {what ch args} {
    if {$what eq "write"} { error "no space left on device" }
    if {$args eq "write"} { after 1 [list catch [list chan postevent $ch write]] }   ;# watch
    return {initialize finalize watch write}
}
curl_answers 200 whole
foreach pumping {0 1} {
    cdp::pumpMode $pumping
    set out [chan create write full_disk]
    chan configure $out -buffering none -translation binary
    set failed [catch {serialiser::Curl $link $out} why]
    catch {close $out}
    if {!$failed || ![string match "error writing *" $why]} { fail "a full disk, event loop $pumping: $failed $why" }
}
cdp::pumpMode 0
foreach f [list [file join $stubs argv] [file join $logDir skill.log]] {
    if {[string first SECRET [slurp $f]] >= 0} { fail "the link's signature is in [file tail $f]" }
}
foreach {url name why} {
    https://elsewhere.example/a.mp3        x.mp3   "is not declared for probe.example"
    https://evil.example?.files.example/a  x.mp3   "not a plain https link"
    https://eu.files.example@evil.example/ x.mp3   "not a plain https link"
    http://eu.files.example/a.mp3          x.mp3   "not a plain https link"
    file:///etc/passwd                     x.mp3   "not a plain https link"
    https://eu.files.example/\u00e9.mp3   x.mp3   "not a plain https link"
    https://eu.files.example/a.mp3         ../x    "is not a bare file name"
    https://eu.files.example/a.mp3         a/b     "is not a bare file name"
    https://eu.files.example/a.mp3         .x      "is not a bare file name"
} {
    lassign [download $url $name] failed got
    if {!$failed || [string first $why $got] < 0} { fail "download $url $name: $failed $got" }
    if {[file exists [file join $stubs argv]]} { fail "download $url $name went to curl" }
}
# A recording's id is drawn from base64url, so it can start with either of these.
curl_answers 200 third
foreach name {_id.mp3 -id.mp3} {
    lassign [download $link $name] failed got
    if {$failed || [slurp $got] ne "third"} { fail "a name starting with [string index $name 0]: $got" }
}
serialiser::setLogDir ""
set serialiser::DownloadHosts $priorHosts
set ::env(PATH) $priorPath
unset ::env(XDG_DATA_HOME)
puts "PASS a download keeps its link to itself, and a skill to its site's hosts"

# --- sitePacing: a site's folder declares its pacing in metadata.tcl, read as
# --- data. The cases stand in a scratch tree; the last one reads every
# --- metadata.tcl the real tree ships.
proc write_metadata {root site body} {
    file mkdir [file join $root skills $site]
    set ch [open [file join $root skills $site metadata.tcl] w]
    puts $ch $body
    close $ch
}
set priorRoot $serialiser::Root
set metaRoot [file join $skillDir metaroot]
write_metadata $metaRoot paced.example "# dated evidence\n  # an indented comment\npacing {secs 35 jitter 30}"
file mkdir [file join $metaRoot skills plain.example]
serialiser::setRoot $metaRoot
foreach {host want} {
    paced.example        {site paced.example secs 35 jitter 30}
    www.Paced.Example    {site paced.example secs 35 jitter 30}
    plain.example        {}
    absent.example       {}
    notpaced.example     {}
    ../paced.example     {}
} {
    set got [serialiser::sitePacing $host]
    if {$got ne $want} { fail "sitePacing $host -> {$got} (want {$want})" }
}
puts "PASS sitePacing reads a site's declared pacing, by folder or by hostname"

foreach {body why} {
    "pacing {secs 35}"                       "a pacing short of jitter"
    "pacing {secs fast jitter 30}"           "a pacing that is no number"
    "pacing {secs -1 jitter 30}"             "a negative pacing"
    "pacing {secs 35 jitter 30} extra"       "an odd list"
    "pace {secs 35 jitter 30}"               "an unknown key"
    "pacing {secs 1 jitter 1} pacing {secs 2 jitter 2}"  "a key given twice"
} {
    write_metadata $metaRoot broken.example $body
    if {![catch {serialiser::sitePacing broken.example} got]} {
        fail "sitePacing accepted $why: {$got}"
    }
}
puts "PASS sitePacing refuses a metadata file it cannot read in full"

set realRoot [file dirname $here]
if {![file isdirectory [file join $realRoot skills]]} { set realRoot [file dirname $realRoot] }
serialiser::setRoot $realRoot
foreach f [glob -nocomplain -directory [file join $realRoot skills] -type f */metadata.tcl] {
    set site [file tail [file dirname $f]]
    if {[catch {serialiser::sitePacing $site} got]} { fail "$site/metadata.tcl: $got" }
}
serialiser::setRoot $priorRoot
puts "PASS every metadata.tcl in the tree parses"

# --- the serialiser's own hold on a paced site, run in a child so sourcing the
# --- serialiser leaves this interpreter's harness as the cases above set it.
# --- The stamps go to the scratch directory and the sleeps are recorded, not slept.
set probe [file join $skillDir hold-probe.tcl]
set ch [open $probe w]
puts $ch [string map [list @BIN@ [file join $realRoot bin browser-serialiser] @DIR@ $skillDir] {
    source {@BIN@}
    proc lastrun_path {} { return [file join {@DIR@} lastrun] }
    proc sitehold_path {} { return [file join {@DIR@} sitehold] }
    proc tray::waiting {args} {}
    proc tray::sleep {ms} { lappend ::slept $ms }
    set ::env(BROWSER_SERIALISER_MIN_GAP_SECS) 0
    set paced {site paced.example secs 40 jitter 20}
    set other {site other.example secs 40 jitter 20}
    set out {}
    lappend out [site_hold_remaining $paced]
    lock_release [dict create kind file path [file join {@DIR@} lock] pacing $paced]
    set rem [site_hold_remaining $paced]
    lappend out [expr {$rem >= 39 && $rem <= 60}]
    lappend out [site_hold_remaining $other]
    set ::slept {}
    enforce_spacing $paced
    lappend out [expr {[llength $::slept] == 1 && [lindex $::slept 0] >= 39000}]
    set ::slept {}
    enforce_spacing {}
    enforce_spacing $other
    lappend out [llength $::slept]
    lock_release [dict create kind file path [file join {@DIR@} lock]]
    lappend out [expr {[site_hold_remaining $paced] > 0}]
    puts $out
}]
close $ch
if {[catch {exec [info nameofexecutable] $probe 2>@1} got]} { fail "hold probe died: $got" }
if {$got ne "0 1 0 1 0 1"} { fail "the serialiser's site hold: got {$got}, want {0 1 0 1 0 1}" }
puts "PASS a run on a paced site holds that site, and no other, for its pacing"

# --- a skill's proc in a namespace reads the variables its file set. Tcl 9
# --- resolves a relative name (`$ihg::URL`) inside `ihg::login` against that
# --- namespace alone, as ::ihg::ihg::URL, with no fallback to the global one, so
# --- the read fails before the skill's first nav. The live login is run to its
# --- first page; every other skill is read for the same pattern.
rename serialiser::Sleep ::_selftest_real_sleep
proc serialiser::Sleep {ms} {}
fakecdp::reset {}
set ok [expr {![catch {serialiser::run \
    [file join $realRoot skills ihg.com login.tcl] fakecdp {member FAKE-PASSWORD}} out]}]
rename serialiser::Sleep {}
rename ::_selftest_real_sleep serialiser::Sleep
if {!$ok || $fakecdp::Url ne "https://www.ihg.com/rewardsclub/gb/en/sign-in"} {
    fail "ihg.com/login did not reach its sign-in page: $out"
}
puts "PASS ihg.com/login reads its file-level variables and reaches the sign-in page"

set relative {}
foreach f [concat [glob -directory [file join $realRoot skills] -type f */*.tcl] \
                  [glob -nocomplain -directory [file join $realRoot skills] -type f */lib/*.tcl]] {
    if {[string match */skills/lib/* $f]} continue   ;# the symlink to ../lib, no site
    set ch [open $f r]
    fconfigure $ch -encoding utf-8
    set lines [split [read $ch] \n]
    close $ch
    set inProc 0
    set n 0
    foreach line $lines {
        incr n
        if {[regexp {^proc\s+(\S+)} $line -> name]} { set inProc [string match *?::?* $name] }
        if {$inProc && ![string match "#*" [string trimleft $line]]
                && [regexp {\$\{?[A-Za-z_]\w*::\w} $line]} {
            lappend relative "[string range $f [string length $realRoot]+1 end]:$n"
        }
        if {$line eq "\}" || ([string match "proc *" $line] && [info complete $line])} { set inProc 0 }
    }
}
if {[llength $relative]} {
    fail "a proc in a namespace reads a variable by a relative name (write \$::ns::name): [join $relative {, }]"
}
puts "PASS no skill's namespaced proc reads a variable by a relative name"

file delete -force $skillDir
puts "all serialiser-harness confinement cases passed"
