# serialiser-harness.tcl - the policing harness behind browser-serialiser.
#
# A browser skill no longer opens its own CDP socket. Instead the harness loads
# the skill into a per-run SAFE interpreter (Tcl Safe Base) and exposes a fixed
# POLICED COMMAND SURFACE: a skill calls verbs like `nav`, `eval`, `api`, `emit`;
# each verb runs back in the MASTER interpreter, where the harness drives the
# real browser through the cdp module and enforces web-behaviour policy. The
# skill never reaches a socket, a file, exec, or raw CDP.
#
# Two enforcement planes (the plan's Shape C):
#   Plane 1 (capability): ::safe::interpCreate removes file/exec/socket/raw-CDP.
#       The skill's own directory and lib are added to the safe interp's
#       access path so a skill may `source` its shared siblings (e.g. the other
#       Instagram scripts source fetch-recent-posts.tcl as a library) and the
#       harness verb definitions, but nothing else on the filesystem is reachable.
#   Plane 2 (web behaviour): the harness paces and jitters the wire-touching
#       verbs, enforces view-before-fetch for declared private endpoints, bounds
#       response/paging size, stops the run on a 429 past its backoff, a
#       login/checkpoint redirect, a 401 or a 403, as terminal states the skill
#       reads through `state` but cannot retry past,
#       and, when the hosting runner grants a lease site, confines every
#       landing and api site to it (terminal `off-site` on a breach).
#
# This file is the SAME library both execution hosts use. `browser-serialiser`
# (standalone) sources it and calls serialiser::run; a later overseer host will
# embed it and call serialiser::run on its leased browser. Everything host-
# specific (who owns the browser) is behind serialiser::Session, so the policy
# and the command surface live in one place.
#
# Command surface and entry convention: COMMAND-SURFACE.md.

package require json
package require json::write
source [file join [file dirname [file normalize [info script]]] veto.tcl]

namespace eval serialiser {
    # Toolbox root (the directory holding bin/ and skills/), set by the caller
    # via serialiser::setRoot before run. The skill-ref resolver and the access
    # path are both anchored here.
    variable Root ""

    # This file's own directory, captured at load. envelope.tcl sits beside it
    # and is read from here rather than from Root, so a caller that never set
    # Root still gets the envelope procs. A host staging this directory copies
    # it whole: a copy of this file alone loads and then fails inside a run.
    variable HarnessDir [file dirname [file normalize [info script]]]

    # The CDP client object for the current run (a cdp::Client). The verbs drive
    # it; the safe interp never sees it.
    variable Cdp ""

    # Per-run policy + bookkeeping state, a dict. Reset by serialiser::run.
    variable Run {}

    # Monotonic counter for Sleep's per-call wait variable (see serialiser::Sleep).
    variable SleepSeq 0

    # Standalone diagnostics log directory, set by the host via setLogDir. Every
    # wire-touching verb, its pace, a 429 backoff, and a terminal wall are appended
    # as one line here, so a ban post-mortem reads the cadence and the wall from the
    # harness's own record instead of reconstructing it from the browser History DB.
    # Empty (the default, and the overseer host, which keeps its own /log sink) makes
    # every Log call a no-op, so this shared library stays host-agnostic.
    variable LogDir ""
}

# ---------------------------------------------------------------------------
# Setup.
# ---------------------------------------------------------------------------

# Anchor the toolbox root. $root is the directory that contains bin/, lib/, and
# skills/. This is the anchoring contract, stated once: skill refs resolve under
# <Root>/skills/, and the safe interp's access whitelist is the skill's own dir,
# that skill's own lib/ where it has one, plus <Root>/lib. skills/lib is a
# committed symlink to ../lib, so a host that knows only the lib dir it was
# handed (shaped <root>/skills/lib) derives this same Root as two dirnames up,
# and both spellings of the lib dir are one directory.
proc serialiser::setRoot {root} {
    variable Root
    set Root [file normalize $root]
}

# Point the standalone diagnostics log at $dir, creating it if absent. Best-effort:
# an unwritable or uncreatable dir disables logging (LogDir stays empty) rather than
# failing the run. Empty $dir disables logging outright. Called only by the standalone
# host; the overseer leaves it unset and logs through its own sink.
proc serialiser::setLogDir {dir} {
    variable LogDir
    if {$dir eq "" || [catch {file mkdir $dir}]} { set LogDir ""; return }
    set LogDir $dir
}

# Append one line to the diagnostics log: tab-separated timestamp, pid, tag, data.
# $tag is a short event class (run/nav/api/pace/backoff/terminal/end); $data is the
# already-formatted detail. Opened in append mode and written in one call, so parallel
# runs interleave by whole line, not mid-line. Wrapped in catch and gated on LogDir,
# so a logging fault never fails the task. Local time with offset, so the reader need
# not convert a UTC stamp to know when a burst ran.
#
# $data is escaped before the write: tab/newline/CR become their \t \n \r forms and
# NUL is dropped. A skill arg carrying one of those bytes (argv is joined raw) would
# otherwise split the record across lines, or plant a NUL that makes the file read as
# binary to grep -I.
proc serialiser::Log {tag data} {
    variable LogDir
    if {$LogDir eq ""} return
    catch {
        set ts [clock format [clock seconds] -format {%Y-%m-%dT%H:%M:%S%z}]
        set safe [string map [list "\\" "\\\\" "\n" "\\n" "\r" "\\r" "\t" "\\t" "\x00" ""] $data]
        set ch [open [file join $LogDir skill.log] a]
        fconfigure $ch -encoding utf-8
        puts -nonewline $ch "$ts\t[pid]\t$tag\t$safe\n"
        close $ch
    }
}

# Write one diagnostic to the host's stderr. What a run says on the side never
# decides how it ends: the stream may be a terminal that has since closed, and a
# line it will not take is dropped. $flag is empty or -nonewline.
proc serialiser::Diag {line {flag ""}} {
    catch {puts {*}$flag stderr $line}
}

# The scheme+host+path of a URL, query string dropped, so a logged landing URL never
# carries a session or challenge token. Returns the input unchanged when it has no query.
proc serialiser::LogUrl {url} {
    regexp {^[^?]*} $url m
    return $m
}

# The skill args as a log line records them: argv, or only argc for a skill
# whose source carries `# serialiser: secret-args` (it takes a password or PIN)
# or cannot be read.
proc serialiser::LogArgs {skillPath skillArgs} {
    if {[catch {
        set f [open $skillPath r]
        set src [read $f]
        close $f
    }] || [regexp -line {^\s*# serialiser: secret-args\s*$} $src]} {
        return "argc=[llength $skillArgs]"
    }
    return "argv=[join $skillArgs { }]"
}

# Resolve a skill reference to an absolute .tcl path inside the trusted skill
# tree, refusing anything that escapes it.
#
# REF->PATH RULE: "<dir>/<name>" resolves to "<Root>/skills/<dir>/<name>.tcl".
# The ref is a path RELATIVE to the skills/ directory, without the .tcl suffix.
# Example: "instagram.com/auth-fetch-recent-posts" ->
#          "<Root>/skills/instagram.com/auth-fetch-recent-posts.tcl".
# The resolved path must stay under <Root>/skills/ (no "..", no absolute ref),
# so a ref cannot reach outside the curated tree.
proc serialiser::resolveSkill {ref} {
    variable Root
    if {$Root eq ""} { error "serialiser: root not set (call serialiser::setRoot)" }
    if {[string match "/*" $ref] || [string match "~*" $ref]} {
        error "serialiser: skill-ref must be relative to skills/, got '$ref'"
    }
    set skillsDir [file join $Root skills]
    set path [file normalize [file join $skillsDir $ref.tcl]]
    # Containment: the normalized path must live under skills/ (defeats "..").
    if {$path ne $skillsDir && ![string match "[file normalize $skillsDir]/*" $path]} {
        error "serialiser: skill-ref '$ref' escapes the skills tree"
    }
    if {![file exists $path]} {
        error "serialiser: no skill at '$ref' (looked for $path)"
    }
    return $path
}

# ---------------------------------------------------------------------------
# Plane 2 policy tables and defaults.
# ---------------------------------------------------------------------------

# Per-site view-before-fetch table. `api` (the declared private-data exception)
# may only fire when the page already navigated to a URL matching one of the
# site's covering glob patterns. The key is a host suffix matched against the
# api endpoint's site (derived from the most recent nav). This is the central
# replacement for the old per-host gate and the narrow seen-mutation veto.
#
# Shape: dict host-suffix -> list of {endpointGlob coveringNavGlob ...} pairs.
# The value is a Tcl list read in pairs, so a comment inside the braces is data
# and silently unpairs the rest of the site's entry.

# An `api` call to a path matching endpointGlob is allowed only if the last nav
# landed on a URL matching the paired coveringNavGlob.
variable serialiser::ViewBeforeFetch {
    instagram.com {
        */api/v1/feed/user/*   *instagram.com/*
        */api/v1/users/web_profile_info/* *instagram.com/*
        */api/v1/friendships/*/followers/* *instagram.com/*
        */api/v1/friendships/*/following/* *instagram.com/*
        */api/v1/media/*/comments/* *instagram.com/*
        */api/v1/direct_v2/inbox/* *instagram.com/*
        */api/v1/direct_v2/threads/* *instagram.com/*
        */api/v1/news/inbox/* *instagram.com/*
        */api/v1/archive/reel/* *instagram.com/*
    }
    reddit.com {
        *.json   *reddit.com/*
    }
    airbnb.com {
        */api/v2/reservations* *airbnb*/hosting/reservations*
    }
    facebook.com {
        */api/graphql/* *facebook.com/*
    }
    otter.ai {
        */forward/api/v1/speeches*          *otter.ai/*
        */forward/api/v1/set_speech_title*  *otter.ai/*
        */forward/api/v1/move_to_trash_bin* *otter.ai/*
        */forward/api/v1/user*              *otter.ai/*
    }
}

# Where a site keeps the files it hands out by signed link, for the `download`
# verb: skill folder -> globs on the URL's hostname. A link's host is seldom the
# site's own, so it is declared here like a private endpoint, and a skill fetches
# from its own site's entry alone. The verb runs outside the browser, so an open
# one would let a skill reach any host.
variable serialiser::DownloadHosts {
    otter.ai {*.amazonaws.com}
}

# Pacing bounds (milliseconds) for the wire-touching verbs, owned by the harness
# so a skill cannot pace itself faster. Each policed verb sleeps a base plus a
# uniform random jitter before acting. Tunable per run via policy overrides.
variable serialiser::PaceDefaults {
    nav   {base 1500 jitter 1500}
    api   {base 1200 jitter 1800}
    click {base  400 jitter  600}
    type  {base  150 jitter  250}
}

# Paging / size bounds: an api response larger than MaxBodyBytes is refused
# (a runaway endpoint), and a capture/api loop may not page beyond MaxPages.
variable serialiser::MaxBodyBytes 8000000
variable serialiser::MaxPages 50

# 429 backoff: exponential from BackoffBaseMs, doubling, capped at BackoffCapMs,
# up to BackoffMaxTries before the run goes terminal `rate-limited`.
variable serialiser::BackoffBaseMs 4000
variable serialiser::BackoffCapMs 60000
variable serialiser::BackoffMaxTries 4

# ---------------------------------------------------------------------------
# Site metadata: what a site's own folder declares about the site.
# ---------------------------------------------------------------------------

# skills/<site>/metadata.tcl states what a host needs to know about a site. The
# file is read as data and never run; its format and its one key, `pacing`, are
# set out in COMMAND-SURFACE.md, "Site metadata".

# The pacing $host's site declares: a dict {site <folder> secs N jitter M}, or
# empty when the site declares none. $host is a skill ref's first component or
# a URL's hostname. A hostname reaches its folder by dropping leading labels,
# so www.linkedin.com finds linkedin.com. The file is read at each call, so an
# edit holds from the next run. Raises on a file that does not parse, so a
# typing slip cannot pass for a site that declares nothing.
proc serialiser::sitePacing {host} {
    set meta [serialiser::SiteMetadata $host]
    if {![dict exists $meta pacing]} { return {} }
    return [dict merge [dict create site [dict get $meta site]] [dict get $meta pacing]]
}

# The metadata of the site $host belongs to, with the folder it came from
# under `site`; empty when no folder on the way up carries the file.
proc serialiser::SiteMetadata {host} {
    variable Root
    if {$Root eq ""} { error "serialiser: root not set (call serialiser::setRoot)" }
    if {[regexp {[/\\]} $host]} { return {} }
    set labels [split [string trim [string tolower $host] .] .]
    while {[llength $labels] >= 2} {
        set site [join $labels .]
        set path [file join $Root skills $site metadata.tcl]
        if {[file exists $path]} {
            return [dict merge [serialiser::ReadMetadata $path] [dict create site $site]]
        }
        set labels [lrange $labels 1 end]
    }
    return {}
}

# Parse one metadata file into a dict of its keys, refusing whatever it does
# not recognise.
proc serialiser::ReadMetadata {path} {
    set ch [open $path r]
    fconfigure $ch -encoding utf-8
    set text [read $ch]
    close $ch
    set data ""
    foreach line [split $text \n] {
        if {[string match "#*" [string trimleft $line]]} continue
        append data $line \n
    }
    if {![string is list $data] || [llength $data] % 2} {
        error "serialiser: $path is not a list of key and value pairs"
    }
    set meta {}
    foreach {key value} $data {
        if {[dict exists $meta $key]} { error "serialiser: $path gives $key twice" }
        switch -- $key {
            pacing {
                if {![string is list $value] || [llength $value] != 4
                        || [lsort [dict keys $value]] ne {jitter secs}} {
                    error "serialiser: $path: pacing takes {secs N jitter M}, got {$value}"
                }
                foreach k {secs jitter} {
                    set n [dict get $value $k]
                    if {![string is integer -strict $n] || $n < 0} {
                        error "serialiser: $path: pacing $k is not a whole number of seconds: $n"
                    }
                }
                dict set meta pacing [dict create secs [dict get $value secs] jitter [dict get $value jitter]]
            }
            default { error "serialiser: $path: unknown key $key" }
        }
    }
    return $meta
}

# ---------------------------------------------------------------------------
# Run: build the safe interp, source the skill, call its entry proc.
# ---------------------------------------------------------------------------

# Run a resolved skill under the policed surface against an already-connected
# cdp::Client. $skillPath is absolute (from resolveSkill); $cdp is the client;
# $skillArgs is the list passed to the skill's entry proc. Returns the string
# the skill emitted, or raises with the terminal reason on a wall.
#
# $site, the optional 4th argument, is the canonical site of the browser lease
# the hosting runner granted (the overseer passes it; it probes this proc's
# arity first, so the bare 3-arg call from standalone runs and older runners
# keeps working unchanged). Empty means unconfined: behaviour exactly as before
# the argument existed. Non-empty confines the run: every nav/capture landing
# and the api verb's effective site must fold to this site or the run goes
# terminal `off-site` (see CheckConfined). The granted value passes the same
# SiteOf fold as every landing, so a caller spelling like www.linkedin.com
# confines to linkedin.com.
proc serialiser::run {skillPath cdp skillArgs {site ""}} {
    variable Cdp
    variable Run
    variable Root
    # An earlier run's vetoes hold the browser for a moment after it, or longer where
    # the run was cut off. They are not this run's.
    veto::lift wait
    set Cdp $cdp
    set Run [dict create \
        site [serialiser::SiteOf $site] \
        skillSite [file tail [file dirname $skillPath]] \
        lastNavUrl "" \
        pages 0 \
        terminal "" \
        terminalDetail "" \
        emitted "" \
        emittedSet 0 \
        log {}]

    set interp [::safe::interpCreate]
    try {
        # Plane 1: the child needs only the Tcl core, json, its own skill dir,
        # that skill's own lib/, and the shared lib (for `source` of helpers). Inheriting the master's
        # whole auto_path drags in /usr/share/tcltk (ttkthemes) and the Tk lib dir,
        # whose pkgIndex files call pwd / file normalize / file isdirectory — all
        # forbidden in a safe interp — so the `package require json` below scans
        # them and (through the child's puts stderr) logs "error reading package index
        # file" on every run. Whitelist the access path instead, and mirror it as
        # -autoPath: a custom access path alone only auto-loads dirs already in the
        # master's auto_path, which silently drops json. The core lib stays at
        # index 0 (safe base takes it as the child's tcl_library). json's dir is
        # derived at runtime so it resolves wherever tcllib is installed.
        set acc {}
        foreach d [lindex [::safe::interpConfigure $interp -accessPath] 1] {
            if {[string match [info library]* $d]} { lappend acc $d }
        }
        set skillDir [file dirname $skillPath]
        lappend acc $skillDir
        # A skill's own lib/ holds the helpers its actions share. Added only when
        # it exists: the Safe Base rejects an access path naming a missing dir,
        # and most skills keep every file flat.
        if {[file isdirectory [file join $skillDir lib]]} {
            lappend acc [file join $skillDir lib]
        }
        lappend acc [file join $Root lib]
        foreach pkg {json json::write base64} {
            foreach tok [package ifneeded $pkg [package require $pkg]] {
                if {[file exists $tok]} {
                    set jd [file dirname $tok]
                    if {$jd ni $acc} { lappend acc $jd }
                    break
                }
            }
        }
        # -autoPath is Tcl 8.7+; on 8.6 the access-path dirs are auto-loadable
        # from -accessPath alone, so fall back to that form.
        if {[catch {::safe::interpConfigure $interp -accessPath $acc -autoPath $acc}]} {
            ::safe::interpConfigure $interp -accessPath $acc
        }

        # The Safe Base removes stdin/stdout/stderr from the child. A bare `puts
        # stderr` in a skill (carried over from the unsandboxed CDP path) goes
        # through the harness's own puts rather than a shared channel, so the
        # line lands wherever the host sends stderr: an overseer sends it to its
        # log, its fd 2 being the terminal it started from, which may be long
        # closed. stdout stays the harness's alone (emit is the skill's one
        # result channel).
        interp alias $interp puts {} serialiser::ChildPuts

        serialiser::InjectVerbs $interp
        serialiser::InjectEnvelope $interp
        serialiser::InjectIdentity $interp $skillPath

        # tcllib json and base64 are pure-Tcl and safe; let the skill's parsers use them.
        catch {$interp eval {package require json}}
        catch {$interp eval {package require json::write}}
        catch {$interp eval {package require base64}}

        # Source the skill inside the sandbox. ::safe maps the absolute path
        # through the access path automatically.
        $interp invokehidden source $skillPath

        if {![llength [$interp eval {info procs serialiser_run}]] \
                && ![$interp eval {namespace exists ::skill}] } {
            # The skill must define the entry proc (see COMMAND-SURFACE.md).
        }
        if {![llength [$interp eval {info commands serialiser_run}]]} {
            error "serialiser: skill [file tail $skillPath] defines no serialiser_run entry proc"
        }

        # Hand the args to the skill's entry proc. The skill drives the verbs and
        # calls `emit`; its return value is ignored in favour of what it emitted.
        $interp eval [list serialiser_run $skillArgs]
    } finally {
        ::safe::interpDelete $interp
        set lasted [veto::lift]
    }
    if {[dict exists $Run vetoes] && !$lasted} {
        error "serialiser: the browser let go of the run's vetoes before the run ended"
    }

    if {[dict get $Run terminal] ne ""} {
        # A wall was hit; surface it as the run outcome.
        set detail [dict get $Run terminalDetail]
        return -code error -errorcode [list SERIALISER_TERMINAL [dict get $Run terminal]] \
            "serialiser: terminal [dict get $Run terminal][expr {$detail ne "" ? " ($detail)" : ""}]"
    }
    return [dict get $Run emitted]
}

# ---------------------------------------------------------------------------
# Alias injection: bind every surface verb to a master-side handler. The safe
# interp can call the verb by name; the body runs here with full capability.
# ---------------------------------------------------------------------------

# The canonical envelope every skill emits (COMMAND-SURFACE.md). These build a
# string and touch nothing outside the child, so they are defined in it rather
# than aliased back here. A skill calls envelope_ok with a dict carrying at
# least `result`, and envelope_fault with a detail line.
proc serialiser::InjectEnvelope {interp} {
    variable HarnessDir
    set f [open [file join $HarnessDir envelope.tcl] r]
    set body [read $f]
    close $f
    $interp eval $body
}

# The site's own reader for the account a page was rendered for
# (SESSION-CONTRACT.md §4). A site that can name its signed-in account puts
# `proc site_identity` in skills/<site>/lib/identity.tcl; the envelope calls it
# once per run. A site with no such file names nobody, which is the declared
# capability the contract describes, and its envelopes carry a null identity.
proc serialiser::InjectIdentity {interp skillPath} {
    set f [file join [file dirname $skillPath] lib identity.tcl]
    if {![file exists $f]} return
    set ch [open $f r]
    set body [read $ch]
    close $ch
    $interp eval $body
}

proc serialiser::InjectVerbs {interp} {
    foreach verb {nav dump eval api capture harvest download veto type click key state emit dwell log} {
        $interp alias $verb serialiser::Call serialiser::Verb_$verb
    }
}

# Every verb is reached through here, and a run whose vetoes the browser no longer
# holds takes no further step: a skill behind a guard that is gone must not go on,
# nor report that all went well.
proc serialiser::Call {verb args} {
    variable Run
    if {[dict exists $Run vetoes] && ![veto::held]} {
        error "serialiser: the browser no longer holds the run's vetoes"
    }
    tailcall $verb {*}$args
}

# ---------------------------------------------------------------------------
# The surface verbs (signatures documented in COMMAND-SURFACE.md). Each is a
# master-interp proc reached only through its alias.
# ---------------------------------------------------------------------------

# nav <url> ?--wait seconds?  -- navigate the page and settle. Paced+jittered.
# Records the landing URL for the view-before-fetch check, confines the landing
# to the granted site when the run carries one, and classifies a
# login/checkpoint redirect into a terminal state. Returns the landing URL.
proc serialiser::Verb_nav {url args} {
    variable Cdp
    variable Run
    set wait 4
    set expectLogin 0
    for {set i 0} {$i < [llength $args]} {incr i} {
        switch -- [lindex $args $i] {
            --wait         { incr i; set wait [lindex $args $i] }
            --expect-login { set expectLogin 1 }
        }
    }
    set paced [serialiser::Pace nav]
    $Cdp cdp Page.enable
    dict unset Run refused
    set began [clock milliseconds]
    set went [serialiser::Send Page.navigate [dict create url $url]]
    serialiser::Sleep [expr {int($wait * 1000)}]
    set landing [serialiser::PageUrl]
    dict set Run lastNavUrl $landing
    serialiser::Log nav "pace=${paced}ms url=[serialiser::LogUrl $url] landing=[serialiser::LogUrl $landing]"
    catch {::tray::page [serialiser::LogUrl $landing]}   ;# standalone host only; no ::tray under the overseer
    # Confinement precedes wall classification, and --expect-login does not
    # lift it: the wall vocabulary describes the granted site's own walls, so a
    # landing outside the granted site is off-site whatever the page shows,
    # sign-in page included (a login skill is granted its own site's sign-in
    # page, never another site's). The landing, not the requested URL, is what
    # is checked, so a redirect off the site is caught the same as a direct nav.
    serialiser::CheckAnswered $landing nav [serialiser::Aborted $went $began]
    serialiser::CheckConfined $landing nav
    # --expect-login: a login skill deliberately lands on the sign-in page, whose
    # title/URL would otherwise read as a logged-out wall. Skip classification for
    # this one navigation only; every other nav (e.g. the post-login move to the
    # account page) is still classified, so a failed login that bounces back to
    # sign-in is correctly walled.
    if {!$expectLogin} {
        serialiser::ClassifyWall $landing [serialiser::PageTitle]
    }
    return $landing
}

# dump  -- the current page's rendered outerHTML (the DOM-dump path, in-page).
# No extra pacing beyond the nav that preceded it. Returns the HTML string.
proc serialiser::Verb_dump {} {
    variable Cdp
    return [$Cdp evaluate {document.documentElement.outerHTML}]
}

# eval <jsExpr>  -- Runtime.evaluate in the page (returnByValue, awaitPromise).
# General by design: it runs in the page, not the host; any fetch the JS itself
# triggers is policed on the wire. Returns the JS value (a string/number/bool),
# or raises "JS exception: ..." on a page-side error.
proc serialiser::Verb_eval {jsExpr} {
    variable Cdp
    # Use cdpBuffered so Network.responseReceived events are parked in
    # the EventBuffer while we wait for the JS result.  The reel-comments
    # skill (and any skill that pairs eval with harvest) depends on this.
    # Chrome can refuse with "Execution context was destroyed" after a
    # script-triggered navigation has already done its work; that is not a failure.
    if {[catch {serialiser::SendBuffered Runtime.evaluate [dict create \
            expression $jsExpr awaitPromise true returnByValue true]} resp]} {
        if {[string match "*Execution context was destroyed*" $resp]} { return "" }
        error $resp
    }
    if {![dict exists $resp result]} { return "" }
    set result [dict get $resp result]
    if {[dict exists $result exceptionDetails]} {
        set exc [dict get $result exceptionDetails]
        if {[dict exists $exc text]} {
            error "JS exception: [dict get $exc text]"
        }
        error "JS exception"
    }
    if {[dict exists $result result value]} {
        return [dict get $result result value]
    }
    return ""
}

# api <path> ?--params str? ?--site host?  -- a DECLARED private fetch replayed
# from the page context (credentials included). The exception to capture-based
# private-data access: allowed only when the last nav covered a page matching
# the site's view-before-fetch entry. Paced, size-bounded, and 429/login-aware
# (a 429 backs off then goes terminal; a login redirect goes terminal at once).
# Returns the raw JSON body string. The endpoint is same-origin (a path), so the
# page's own cookies and CSRF token authenticate it.
proc serialiser::Verb_api {path args} {
    variable Cdp
    variable Run
    set params ""
    set site ""
    set headers {}
    foreach {k v} $args {
        switch -- $k {
            --params  { set params $v }
            --site    { set site $v }
            --headers { set headers $v }
        }
    }
    if {$site eq ""} { set site [serialiser::HostOf [dict get $Run lastNavUrl]] }
    # Under confinement the effective site, whether skill-supplied via --site
    # or derived from lastNavUrl, must fold to the granted site; a drifted
    # value is the same off-site terminal as a drifted landing. An empty
    # effective site (no nav yet, no --site) is not drift; it falls through to
    # the view-before-fetch refusal below, unchanged.
    if {$site ne ""} { serialiser::CheckConfined $site api }
    serialiser::CheckViewBeforeFetch $site $path
    return [serialiser::FetchPaced $path $params $headers]
}

# capture <navUrl> ?--seconds N? ?--match glob?  -- the primary private-data
# path: navigate (paced), let the page issue its OWN API calls, and harvest the
# matching response bodies from the CDP network cache. View-before-fetch is
# intrinsic here (the data only exists because the page was viewed). Returns a
# list of {url status body} triples for responses whose URL matches --match
# (default *), bounded by MaxBodyBytes each.
proc serialiser::Verb_capture {navUrl args} {
    variable Cdp
    variable Run
    set seconds 10
    set match "*"
    foreach {k v} $args {
        switch -- $k {
            --seconds { set seconds $v }
            --match   { set match $v }
        }
    }
    set paced [serialiser::Pace nav]
    serialiser::SendBuffered Network.enable
    set began [clock milliseconds]
    set went [serialiser::SendBuffered Page.navigate [dict create url $navUrl]]
    set landing ""
    $Cdp drainEvents $seconds
    set landing [serialiser::PageUrl]
    dict set Run lastNavUrl $landing
    serialiser::Log capture "pace=${paced}ms url=[serialiser::LogUrl $navUrl] landing=[serialiser::LogUrl $landing] match=$match"
    catch {::tray::page [serialiser::LogUrl $landing]}   ;# standalone host only; no ::tray under the overseer
    # The browser's error page stands in for a site that answered with an error
    # status and no page; an answer with nothing to show (a 204, a file) leaves the
    # page that was there. Either way the browser went nowhere, and the responses
    # gathered carry the status the site gave, so they go back to the skill to
    # read. The body read back for the navigated URL is then not the site's page,
    # so it goes back empty.
    if {[string match chrome-error://* $landing] || [serialiser::Aborted $went $began] ne ""} {
        serialiser::Log capture "no-page at=[serialiser::LogUrl $navUrl]"
        set out {}
        foreach t [serialiser::Harvest $match] {
            if {[lindex $t 0] eq $navUrl} { lset t 2 "" }
            lappend out $t
        }
        return $out
    }
    # Same confinement as nav, and before the harvest: bodies buffered on an
    # off-site landing never reach the skill.
    serialiser::CheckConfined $landing capture
    serialiser::ClassifyWall $landing [serialiser::PageTitle]
    return [serialiser::Harvest $match]
}

# harvest ?--match glob?  -- collect matching response bodies already buffered
# by a prior capture, without navigating again. Same return shape as capture.
proc serialiser::Verb_harvest {args} {
    set match "*"
    foreach {k v} $args { if {$k eq "--match"} { set match $v } }
    return [serialiser::Harvest $match]
}

# veto <pattern>  -- declare a URL glob the browser must never request (a mutation
# guard, e.g. mark-as-seen). It holds to the end of the run, for whatever the page
# opens or starts and for the skill's own nav and api alike; lib/veto.tcl says what
# is outside it. Declared before the run's first nav, since a page already open is
# not held; the one the run was handed is left. Raises when it comes too late or the
# browser does not confirm it, so a skill that gets past the call has its guard.
# Returns the live veto list.
proc serialiser::Verb_veto {pattern} {
    variable Cdp
    variable Run
    set vetoes [expr {[dict exists $Run vetoes] ? [dict get $Run vetoes] : {}}]
    if {$pattern in $vetoes} { return $vetoes }
    if {[dict get $Run lastNavUrl] ne ""} {
        error "veto: '$pattern' comes after the run's first nav, and a page already open is not held"
    }
    lappend vetoes $pattern
    veto::hold $Cdp $vetoes serialiser::Refused
    dict set Run vetoes $vetoes
    return $vetoes
}

# Note a request a veto refused: the page tried what the skill declared it never
# would, which whoever reads the run wants to know. A document refused is kept for
# CheckAnswered, a page that did not come being one the run itself turned away.
proc serialiser::Refused {method url type} {
    variable Run
    if {$type eq "Document"} { dict set Run refused $url }
    serialiser::Log veto "refused method=$method url=[serialiser::LogUrl $url]"
    serialiser::Diag "  \[veto\] refused $method [serialiser::LogUrl $url]"
}

# download <url> <name>  -- fetch a file the site hands out by signed link, here
# in the host rather than in the page, and return the path it was put at:
# <name> under $XDG_DATA_HOME/magazines/<site>/ (default ~/.local/share), mode
# 0600, in place of an earlier one. Whoever holds such a link holds the file, so
# the link goes to curl on its stdin, where ps does not show it, and no log line,
# error or result carries its query. Raises unless the whole file arrived.
proc serialiser::Verb_download {url name} {
    variable Run
    variable DownloadHosts
    set site [dict get $Run skillSite]
    if {![regexp {^[A-Za-z0-9_-][A-Za-z0-9._-]*$} $name]} {
        error "download: '$name' is not a bare file name"
    }
    # Printable ASCII but for the quote and the backslash, so the link is one plain
    # word of curl's config.
    if {![regexp {^https://([A-Za-z0-9.-]+)(:\d+)?/[]!#-[^-~]*$} $url -> host]} {
        error "download: not a plain https link: [serialiser::LogUrl $url]"
    }
    set declared 0
    if {[dict exists $DownloadHosts $site]} {
        foreach glob [dict get $DownloadHosts $site] {
            if {[string match -nocase $glob $host]} { set declared 1 }
        }
    }
    if {!$declared} { error "download: $host is not declared for $site (serialiser::DownloadHosts)" }

    set base [expr {[info exists ::env(XDG_DATA_HOME)] && $::env(XDG_DATA_HOME) ne ""
        ? $::env(XDG_DATA_HOME) : [file join $::env(HOME) .local share]}]
    set dir [file join $base magazines $site]
    file mkdir $dir
    # A download cut short by a kill leaves its part here; the PID in the name says
    # whose it was.
    foreach f [glob -nocomplain -directory $dir -type f *.part] {
        if {[regexp {\.(\d+)\.part$} $f -> pid] && [catch {exec kill -0 $pid}]} { file delete $f }
    }
    set path [file join $dir $name]
    set part $path.[pid].part
    set out [open $part {WRONLY CREAT TRUNC} 0600]
    chan configure $out -translation binary
    try {
        lassign [serialiser::Curl $url $out] exit status said
        close $out
        serialiser::Log download "status=$status exit=$exit url=[serialiser::LogUrl $url] file=$path"
        if {$status ni {200 000 ""}} { error "download: HTTP $status from [serialiser::LogUrl $url]" }
        # A 200 says the transfer began. Only curl's exit says it ended.
        if {$exit != 0 || $status ne "200"} {
            error "download: [serialiser::LogUrl $url] did not come whole ([string map [list $url [serialiser::LogUrl $url]] $said])"
        }
        file rename -force $part $path
    } finally {
        catch {close $out}
        file delete $part
    }
    return $path
}

# Fetch $url with curl into the open channel $out; returns curl's exit status, the
# HTTP status, and the first line curl said. The bytes come back over curl's stdout
# rather than going to the file from curl, so a host that dies mid-transfer takes
# curl with it: its next write has no reader. The wait is host-aware like Sleep's.
# -q leaves out a ~/.curlrc, which could send curl on to a host nobody declared.
proc serialiser::Curl {url out} {
    variable SleepSeq
    lassign [chan pipe] said saidW
    set ch ""
    try {
        set ch [open [list | curl -q --config - 2>@ $saidW] r+]
        close $saidW
        set saidW ""
        chan configure $ch -translation binary
        # A transfer that stands still for a minute is given up; a long one is not.
        puts $ch "url = \"$url\"\nproto = \"=https\"\nsilent\nshow-error\ngloboff"
        puts $ch "connect-timeout = 30\nspeed-limit = 1\nspeed-time = 60"
        puts $ch "write-out = \"%{stderr}\\n%{http_code}\""
        chan close $ch write
        if {!$::cdp::PumpMode} {
            chan copy $ch $out
        } else {
            set wv [namespace current]::curlwait[incr SleepSeq]
            chan copy $ch $out -command [list ::apply {{wv bytes {why ""}} { set $wv $why }} $wv]
            vwait $wv
            set why [set $wv]
            unset -nocomplain $wv
            if {$why ne ""} { error $why }
        }
        set exit 0
        if {[catch {close $ch} err opts]} {
            set code [dict get $opts -errorcode]
            set exit [expr {[lindex $code 0] eq "CHILDSTATUS" ? [lindex $code 2] : 1}]
        }
        set ch ""
        set lines [split [string trim [read $said]] \n]
        return [list $exit [lindex $lines end] [lindex $lines 0]]
    } finally {
        foreach c [list $ch $saidW $said] { if {$c ne ""} { catch {close $c} } }
    }
}

# type <text>  -- insert text into the focused element via Input.insertText.
# Paced+jittered (human-ish). Returns "".
proc serialiser::Verb_type {text} {
    serialiser::Pace type
    serialiser::Send Input.insertText [dict create text $text]
    return ""
}

# Send one CDP command and raise if the browser refuses it. The CDP client
# returns a refusal as an `error` member of the reply rather than raising, so a
# verb that ignored the reply would report an action that never reached the page.
proc serialiser::Send {method {params {}}} {
    variable Cdp
    return [serialiser::Checked $method [$Cdp cdp $method $params]]
}

# Send, but through cdpBuffered, so events arriving meanwhile are parked for
# harvest rather than discarded.
proc serialiser::SendBuffered {method {params {}}} {
    variable Cdp
    return [serialiser::Checked $method [$Cdp cdpBuffered $method $params]]
}

# Raise "<method>: <message> (<data>)" when a CDP reply carries an `error`.
proc serialiser::Checked {method r} {
    if {[dict exists $r error]} {
        set e [dict get $r error]
        set why [expr {[dict exists $e message] ? [dict get $e message] : "refused"}]
        if {[dict exists $e data]} { append why " ([dict get $e data])" }
        error "$method: $why"
    }
    return $r
}

# click <selector>  -- click the first element matching a CSS selector.
# Paced+jittered. A laid-out element gets a TRUSTED click (a real CDP mouse event
# at its centre); an in-page e.click() is isTrusted=false and bot-protected
# widgets (e.g. Gigya) ignore it. A hidden/zero-box element falls back to the
# synthetic e.click(). Returns 1 if clicked, else 0.
#
# The ["[SEL]"][0] placeholder is a braced literal so Tcl does not command-
# substitute the inner [SEL] before the string map injects the JSON-quoted
# selector; a double-quoted string would run a nonexistent command "SEL".
proc serialiser::Verb_click {selector} {
    variable Cdp
    serialiser::Pace click
    # Resolve, scroll into view, report viewport-centre "x y" (""=not found,
    # "ZERO"=no layout box).
    # The centre is rounded to whole pixels: the CDP client sends a fractional
    # value as a JSON string, which Input.dispatchMouseEvent refuses.
    set locate {(function(){var e=document.querySelector(["[SEL]"][0]);if(!e)return "";e.scrollIntoView({block:"center",inline:"center"});var r=e.getBoundingClientRect();if(r.width<=0||r.height<=0)return "ZERO";return Math.round(r.left+r.width/2)+" "+Math.round(r.top+r.height/2);})()}
    set locate [string map [list {["[SEL]"][0]} [json::write string $selector]] $locate]
    set box [$Cdp evaluate $locate]
    if {$box eq ""} { return 0 }
    if {$box ne "ZERO"} {
        lassign [split $box] cx cy
        serialiser::Send Input.dispatchMouseEvent [dict create type mouseMoved x $cx y $cy]
        serialiser::Send Input.dispatchMouseEvent [dict create type mousePressed x $cx y $cy button left clickCount 1]
        serialiser::Send Input.dispatchMouseEvent [dict create type mouseReleased x $cx y $cy button left clickCount 1]
        return 1
    }
    set syn {(function(){var e=document.querySelector(["[SEL]"][0]);if(e){e.click();return true;}return false;})()}
    set syn [string map [list {["[SEL]"][0]} [json::write string $selector]] $syn]
    set r [$Cdp evaluate $syn]
    return [expr {$r eq "true" || $r eq 1 ? 1 : 0}]
}

# key <keyname>  -- dispatch a TRUSTED key press to the focused element (a real CDP
# Input.dispatchKeyEvent keyDown+keyUp pair). As with `click`'s trusted mouse event,
# a synthetic in-page KeyboardEvent is isTrusted=false, and rich-text composers
# (Draft.js, Quill) ignore it; the send-on-Enter messaging editor is one such case,
# so the harness dispatches the real event. Paced with the `type` class. A known key
# maps to its virtual-key code; an unknown name errors rather than sending nothing.
# Returns "".
proc serialiser::Verb_key {keyname} {
    variable Cdp
    serialiser::Pace type
    switch -- $keyname {
        Enter     { set vk 13; set code Enter;     set text "\r" }
        Backspace { set vk 8;  set code Backspace; set text "" }
        default   { error "key: unknown key '$keyname' (known: Enter, Backspace)" }
    }
    serialiser::Send Input.dispatchKeyEvent [dict create \
        type keyDown windowsVirtualKeyCode $vk nativeVirtualKeyCode $vk key $keyname code $code text $text]
    serialiser::Send Input.dispatchKeyEvent [dict create \
        type keyUp windowsVirtualKeyCode $vk nativeVirtualKeyCode $vk key $keyname code $code]
    return ""
}

# state  -- the harness's view of the run for the skill: a dict with
#   terminal  (""|rate-limited|logged-out|checkpoint|refused|off-site)  why the run stopped
#   lastNav   the last navigated landing URL
#   pages     the count of api/capture pages fetched so far
# The skill reads `terminal` to stop gracefully; it never chooses to retry a
# wall (the harness already did the only retry that is allowed, for 429).
proc serialiser::Verb_state {} {
    variable Run
    return [dict create \
        terminal [dict get $Run terminal] \
        lastNav  [dict get $Run lastNavUrl] \
        pages    [dict get $Run pages]]
}

# emit <result>  -- the skill's single output. The harness captures it and
# returns it as the run result. Calling emit twice overwrites (last wins).
proc serialiser::Verb_emit {result} {
    variable Run
    dict set Run emitted [serialiser::FoldSurrogates $result]
    dict set Run emittedSet 1
    return ""
}

# Join UTF-16 surrogate pairs into the character they stand for, and drop a half
# that has no partner.
#
# tcllib's json decodes an escaped astral character, "\ud83d\udc0e" for a
# horse, into the two halves rather than into the character. Tcl 9 refuses to
# write a half to a utf-8 channel, so a caption carrying one emoji killed the
# run at the write with the result already built. Folding here covers every
# skill and every host, because it sits where a skill's text becomes the run's
# result rather than in one site's parser.
proc serialiser::FoldSurrogates {s} {
    if {![regexp {[\uD800-\uDFFF]} $s]} { return $s }
    set out {}
    set chars [split $s ""]
    set n [llength $chars]
    for {set i 0} {$i < $n} {incr i} {
        set ch [lindex $chars $i]
        scan $ch %c v
        if {$v >= 0xD800 && $v <= 0xDBFF && $i + 1 < $n} {
            scan [lindex $chars [expr {$i + 1}]] %c w
            if {$w >= 0xDC00 && $w <= 0xDFFF} {
                append out [format %c [expr {0x10000 + (($v - 0xD800) << 10) + ($w - 0xDC00)}]]
                incr i
                continue
            }
        }
        if {$v >= 0xD800 && $v <= 0xDFFF} { continue }
        append out $ch
    }
    return $out
}

# dwell <seconds>  -- a deliberate human-ish pause the skill may request (e.g.
# reading-time between page views, or while a scroll or keystroke makes the page
# fetch). The harness owns timing, so a skill asks for a dwell rather than calling
# `after` itself. The pause reads the browser's events as they arrive and parks
# them for `harvest`: left unread on the socket, they would be discarded by the
# next unbuffered call (type, click). Returns "".
proc serialiser::Verb_dwell {seconds} {
    variable Cdp
    $Cdp drainEvents $seconds
    return ""
}

# log <message>  -- a diagnostic line to the harness (goes to stderr, prefixed),
# the only output channel besides emit. Returns "".
proc serialiser::Verb_log {message} {
    variable Run
    set message [serialiser::FoldSurrogates $message]
    dict lappend Run log $message
    serialiser::Diag "  \[skill\] $message"
    return ""
}

# The child's puts: stderr only, written by the harness's puts so a host's
# redirect of stderr covers skill code too. Any other channel is refused as the
# Safe Base would refuse it, the child holding no other.
proc serialiser::ChildPuts {args} {
    set nonewline [expr {[lindex $args 0] eq "-nonewline"}]
    if {$nonewline} { set args [lrange $args 1 end] }
    if {[llength $args] == 1} { set args [list stdout [lindex $args 0]] }
    if {[llength $args] != 2} {
        error {wrong # args: should be "puts ?-nonewline? ?channelId? string"}
    }
    lassign $args ch str
    if {$ch ne "stderr"} { error "can not find channel named \"$ch\"" }
    serialiser::Diag [serialiser::FoldSurrogates $str] [expr {$nonewline ? "-nonewline" : ""}]
}

# ---------------------------------------------------------------------------
# Plane 2 internals: pacing, view-before-fetch, paced fetch, wall classification.
# ---------------------------------------------------------------------------

# Sleep base+uniform-jitter ms for a verb class before it touches the wire. Returns
# the ms slept (0 for an unpaced verb) so the caller can fold it into its log line.
proc serialiser::Pace {verb} {
    variable PaceDefaults
    if {![dict exists $PaceDefaults $verb]} { return 0 }
    set spec [dict get $PaceDefaults $verb]
    set base [dict get $spec base]
    set jit [dict get $spec jitter]
    set ms [expr {$base + int(rand() * $jit)}]
    serialiser::Sleep $ms
    return $ms
}

# Sleep $ms milliseconds, host-aware. Standalone (cdp::PumpMode 0) a plain blocking
# `after $ms`, byte-for-byte as before. Overseer-hosted (PumpMode 1) park the pause
# in a nested `vwait` armed by an `after` timer, so the overseer's single event loop
# keeps running while the skill dwells - the same event-loop-pumping wait the hosted
# CDP reads use, and for the same reason (a coroutine `yield` cannot cross the Safe
# Base interp the skill runs in).
proc serialiser::Sleep {ms} {
    if {!$::cdp::PumpMode} {
        after $ms
        return
    }
    # Per-call wait variable. Under the overseer, one event loop runs several job
    # coroutines, and this vwait re-enters it, so a second skill's Sleep can be in
    # flight at the same moment. A single shared variable would let the first timer
    # to fire release every parked sleeper; a unique name per call keeps each dwell
    # waiting only on its own timer.
    variable SleepSeq
    set wv [namespace current]::sleepwait[incr SleepSeq]
    set tok [after $ms [list set $wv 1]]
    vwait $wv
    after cancel $tok
    unset -nocomplain $wv
}

# The site host suffix the view-before-fetch table is keyed on. Returns the
# registrable-ish host of a URL (the bare hostname); the table keys are matched
# as suffixes so "www.instagram.com" matches the "instagram.com" entry.
proc serialiser::HostOf {url} {
    if {[regexp {^[a-z]+://([^/]+)} $url -> hostport]} {
        return [lindex [split $hostport :] 0]
    }
    return ""
}

# Fold a URL or bare host to its registrable site: lowercase, userinfo and port
# stripped, then the last two labels, or the last three when the trailing pair
# is a cc-SLD (com.au and kin) where two labels name only the registry. The
# cc-SLD list is deliberately a short fixed set, not a Public Suffix List
# import: the sites these skills touch are few, and the rule must stay small
# enough to restate identically on the other side of the repo boundary.
# CONTRACT NOTE: this fold rule is one half of the cross-repo confinement
# contract. The runner that grants the lease (the overseer, via its own
# site_of) implements the same rule on its side, so the granted site and every
# landing compare canonically; each repo implements the rule itself, nothing
# is imported across the boundary.
proc serialiser::SiteOf {input} {
    set s [string tolower [string trim $input]]
    # A full URL yields its authority part; a bare host is taken as-is.
    if {[regexp {^[a-z][a-z0-9+.-]*://([^/?#]+)} $s -> auth]} { set s $auth }
    set s [lindex [split $s @] end]
    # IP literals have no registrable fold; they pass through whole. Bracketed
    # IPv6 is caught before the port strip, whose ":" split would mangle it.
    if {[regexp {^\[([^\]]+)\]} $s -> v6]} { return $v6 }
    set s [lindex [split $s :] 0]
    set s [string trimright $s .]
    if {[regexp {^[0-9.]+$} $s]} { return $s }
    set labels [split $s .]
    if {[llength $labels] <= 2} { return $s }
    set two [join [lrange $labels end-1 end] .]
    if {$two in {com.au net.au org.au co.uk org.uk co.nz com.sg com.hk co.jp com.br com.mx co.in}} {
        return [join [lrange $labels end-2 end] .]
    }
    return $two
}

# The browser's own error page (chrome-error://) is where a navigation lands
# when the site answered with an error status and no page, or did not answer.
# One the browser aborted ($aborted names why) shows nothing at all: the answer
# was empty or a file, and the page that was there before still is, about:blank
# at the start of a run. The browser has gone nowhere, so this is neither off-site
# nor a wall: the verb raises an ordinary error the skill may catch, and the run
# carries on with what it has already read.
proc serialiser::CheckAnswered {url what {aborted ""}} {
    variable Run
    if {![string match chrome-error://* $url] && $aborted eq ""} { return }
    serialiser::Log $what "no-page at=[serialiser::LogUrl $url][expr {$aborted ne "" ? " why=$aborted" : ""}]"
    if {[dict exists $Run refused]} {
        error "serialiser: $what got no page (the run vetoed [serialiser::LogUrl [dict get $Run refused]])"
    }
    if {![string match chrome-error://* $url]} {
        error "serialiser: $what got no page ($aborted: the site's answer held none, and the browser is still at [serialiser::LogUrl $url])"
    }
    error "serialiser: $what got no page (the site answered with an error, or not at all)"
}

# Why the browser gave up on a Page.navigate begun at $began, from its reply, when
# that left the page that was there; "" otherwise. A page that sends itself
# elsewhere while the site is still to answer aborts the harness's navigation the
# same way, as a sign-in form's own redirect does. The browser has then landed
# somewhere, and the landing is read as any other. The two are told apart by the
# document's age, since a page that stays can still rewrite its URL, and one that
# reloads keeps it.
proc serialiser::Aborted {reply began} {
    variable Cdp
    if {![dict exists $reply result errorText]} { return "" }
    if {![catch {$Cdp evaluate {performance.now()}} age] && [string is double -strict $age]
            && $age < [clock milliseconds] - $began} { return "" }
    return [dict get $reply result errorText]
}

# Confinement: when the run carries a granted site, $url (a nav/capture landing
# URL, or the api verb's effective site) must fold to it. A mismatch is the
# terminal `off-site`, produced in the same shape as the other walls (terminal
# set, logged, surfaced through `state` and the run outcome) but raised at
# once, the rate-limited way rather than the ClassifyWall way: a login wall is
# the site refusing us and the skill winds down reading `state`, while an
# off-site landing means the browser is somewhere the lease never granted, and
# letting the skill keep driving it there is the very thing this check exists
# to stop. $what names the verb for the log line and the error. Unconfined
# runs (no granted site) return untouched.
proc serialiser::CheckConfined {url what} {
    variable Run
    set granted [dict get $Run site]
    if {$granted eq ""} { return }
    set landed [serialiser::SiteOf $url]
    if {$landed eq $granted} { return }
    dict set Run terminal off-site
    serialiser::Log terminal "state=off-site verb=$what site=$landed granted=$granted at=[serialiser::LogUrl $url]"
    error "serialiser: off-site ($what reached '$landed'; the lease grants '$granted')"
}

# Enforce view-before-fetch: an `api` to $path is allowed only if the site has a
# table entry whose endpointGlob matches $path AND the last nav landed on a URL
# matching the paired coveringNavGlob. No table entry for the site/path => the
# endpoint is undeclared and refused (the audit case from the plan).
proc serialiser::CheckViewBeforeFetch {site path} {
    variable ViewBeforeFetch
    variable Run
    set entry {}
    dict for {suffix pairs} $ViewBeforeFetch {
        if {$site eq $suffix || [string match "*.$suffix" $site] || [string match "*$suffix" $site]} {
            set entry $pairs
            break
        }
    }
    if {![llength $entry]} {
        error "serialiser: api endpoint '$path' on site '$site' is not declared in the view-before-fetch table; route private data through capture, or add the endpoint"
    }
    set lastNav [dict get $Run lastNavUrl]
    foreach {endpointGlob coveringNavGlob} $entry {
        if {[string match $endpointGlob $path]} {
            if {$lastNav ne "" && [string match $coveringNavGlob $lastNav]} {
                return 1
            }
            error "serialiser: api '$path' requires a covering nav matching '$coveringNavGlob'; last nav was '[expr {$lastNav eq "" ? "<none>" : $lastNav}]'"
        }
    }
    error "serialiser: api endpoint '$path' is not declared for site '$site'"
}

# Replay a same-origin fetch from the page context, with pacing, size bound, a
# capped 429 backoff, and a stop on 401 or 403. $path is a same-origin path (the
# page's cookies/CSRF authenticate it); $params is the query string after '?';
# $headers is a flat {name value ...} list folded into the request. Returns the
# raw response body string. Raises (terminal) on a wall.
proc serialiser::FetchPaced {path params headers} {
    variable Cdp
    variable Run
    variable MaxBodyBytes
    variable MaxPages
    variable BackoffBaseMs
    variable BackoffCapMs
    variable BackoffMaxTries

    if {[dict get $Run pages] >= $MaxPages} {
        error "serialiser: paging bound reached ($MaxPages pages); refusing further api fetches"
    }

    set try 0
    set delay $BackoffBaseMs
    while 1 {
        set paced [serialiser::Pace api]
        set body [serialiser::DoFetch $path $params $headers status]
        serialiser::Log api "pace=${paced}ms status=$status path=[serialiser::LogUrl $path]"
        # Per-fetch diagnostic: path, the header NAMES sent (DoFetch's two defaults
        # plus any caller header; names only, so the CSRF token never lands in a
        # log), and the HTTP status. A non-2xx that is not 429/401/403 (e.g. 400
        # "useragent mismatch" from a missing X-IG-App-ID) otherwise stays invisible
        # until a downstream parse fails far from the cause; this names it at the
        # fetch. On a non-2xx the body head is logged too, capped, since that is
        # where IG states the reason.
        set hnames [list X-Requested-With X-CSRFToken]
        foreach {hk hv} $headers { lappend hnames $hk }
        if {$status >= 200 && $status < 300} {
            serialiser::Diag "  \[api\] $status $path hdrs=\[[join $hnames { }]\]"
        } else {
            serialiser::Diag "  \[api\] $status $path hdrs=\[[join $hnames { }]\] body=[serialiser::PageText $body 200]"
        }
        if {$status == 429} {
            incr try
            if {$try > $BackoffMaxTries} {
                dict set Run terminal rate-limited
                serialiser::Log terminal "state=rate-limited path=[serialiser::LogUrl $path] tries=$BackoffMaxTries"
                error "serialiser: rate-limited (429) after $BackoffMaxTries backoffs"
            }
            serialiser::Log backoff "try=$try delay=${delay}ms path=[serialiser::LogUrl $path]"
            serialiser::Sleep $delay
            set delay [expr {min($delay * 2, $BackoffCapMs)}]
            continue
        }
        if {$status == 401} {
            # 401 Unauthorized: the site says the request carried no sign-in it
            # accepts.
            dict set Run terminal logged-out
            serialiser::Log terminal "state=logged-out path=[serialiser::LogUrl $path] http=401"
            error "serialiser: logged-out (HTTP 401 on $path)"
        }
        if {$status == 403} {
            # A 403 does not say why: a session the site no longer accepts, a
            # block on this browser, and an endpoint this account may not read
            # all answer it. The run stops, since a refused fetch repeated is how
            # an account gets banned, and the page's own words travel with the
            # stop for whoever knows the site.
            set said [serialiser::PageText $body 240]
            dict set Run terminal refused
            dict set Run terminalDetail "HTTP $status on $path[expr {$said ne "" ? ": $said" : ""}]"
            serialiser::Log terminal "state=refused path=[serialiser::LogUrl $path] http=$status"
            error "serialiser: refused, [dict get $Run terminalDetail]"
        }
        if {[string length $body] > $MaxBodyBytes} {
            error "serialiser: api response from '$path' exceeds size bound ($MaxBodyBytes bytes)"
        }
        dict incr Run pages
        return $body
    }
}

# The words a person would read on a response page, cut at $max characters. A
# JSON or plain-text body passes through but for the whitespace and the cut. The
# non-greedy first quantifier keeps each script or style match to its own
# element (Tcl takes a regex's greediness from its first quantifier).
proc serialiser::PageText {body max} {
    regsub -all -nocase {<script[^>]*?>.*?</script>} $body " " t
    regsub -all -nocase {<style[^>]*?>.*?</style>} $t " " t
    regsub -all {<[^>]*>} $t " " t
    set t [string map {&amp; & &lt; < &gt; > &quot; \" &#39; ' &#x27; ' &nbsp; " "} $t]
    regsub -all {\s+} $t " " t
    return [string range [string trim $t] 0 [expr {$max - 1}]]
}

# Do one in-page fetch of a same-origin path, returning the body and writing the
# HTTP status into the named var. The page-context JS sends the CSRF token the
# site itself uses, plus X-Requested-With and any caller headers; a non-2xx
# returns the status with an empty body. Same-origin only.
#
# Sites name their CSRF token differently and read it from a different header.
# The Django-style pair (a `csrftoken` cookie sent as `X-CSRFToken`) covers
# Instagram and Facebook. LinkedIn's token is its `JSESSIONID` cookie and it
# reads the `csrf-token` header. Both are sent when their cookie is present, so
# a call carries whichever the site is looking for and nothing spurious.
proc serialiser::DoFetch {path params headersList statusVar} {
    variable Cdp
    upvar 1 $statusVar status
    set url $path
    if {$params ne ""} { append url "?" $params }
    # Build the headers object for the fetch. Each CSRF token is read in-page
    # from its cookie, so it is always the live value.
    set hdrPairs {"'X-Requested-With':'XMLHttpRequest'"}
    foreach {hk hv} $headersList {
        lappend hdrPairs "[json::write string $hk]:[json::write string $hv]"
    }
    set js {
    (async () => {
        const csrf = (document.cookie.match(/csrftoken=([^;]+)/)||[])[1] || '';
        const jsid = (document.cookie.match(/JSESSIONID="?([^";]+)"?/)||[])[1] || '';
        const hdrs = { @HDRS@ };
        if (csrf) hdrs['X-CSRFToken'] = csrf;
        if (jsid) hdrs['csrf-token'] = jsid;
        const resp = await fetch(@URL@, {
            credentials: 'include',
            headers: hdrs
        });
        const text = await resp.text();
        return JSON.stringify({status: resp.status, body: text});
    })()
    }
    set js [string map [list \
        @URL@ [json::write string $url] \
        @HDRS@ [join $hdrPairs ,]] $js]
    set raw [$Cdp evaluate $js]
    set d [json::json2dict $raw]
    set status [dict get $d status]
    return [dict get $d body]
}

# Harvest buffered Network responses whose URL matches $match: read each body
# from the CDP cache, bounded by MaxBodyBytes. Returns a list of {url status
# body} triples. Clears the event buffer after reading so a later capture starts
# clean.
proc serialiser::Harvest {match} {
    variable Cdp
    variable MaxBodyBytes
    # Take the parked events and clear at once; the body fetches below park any
    # event that arrives meanwhile, so it waits for the next harvest.
    set evts [$Cdp events]
    $Cdp clearEvents
    set out {}
    foreach evt $evts {
        if {![dict exists $evt method]} continue
        if {[dict get $evt method] ne "Network.responseReceived"} continue
        set resp [dict get $evt params response]
        set url [dict get $resp url]
        if {![string match $match $url]} continue
        set reqId [dict get $evt params requestId]
        set bodyResp [$Cdp cdpBuffered Network.getResponseBody [dict create requestId $reqId]]
        set body ""
        if {[dict exists $bodyResp result body]} {
            set body [dict get $bodyResp result body]
        }
        if {[string length $body] > $MaxBodyBytes} {
            set body [string range $body 0 [expr {$MaxBodyBytes - 1}]]
        }
        lappend out [list $url [dict get $resp status] $body]
    }
    return $out
}

# Classify a wall from the landing URL and page title into a terminal state.
# A login/checkpoint redirect terminates the run at once (the skill reads it via
# `state` and stops; it never retries a wall).
proc serialiser::ClassifyWall {url title} {
    variable Run
    set u [string tolower $url]
    set t [string tolower $title]
    set term ""
    if {[string match "*/accounts/login*" $u] || [string match "*/login*" $u] || [string match "*/signup*" $u]} {
        set term logged-out
    } elseif {[string match "*/challenge/*" $u] || [string match "*/checkpoint*" $u]} {
        set term checkpoint
    } elseif {[string first "log in" $t] >= 0 || [string first "login" $t] >= 0 \
            || [string first "sign in" $t] >= 0} {
        set term logged-out
    }
    if {$term ne ""} {
        dict set Run terminal $term
        serialiser::Log terminal "state=$term landing=[serialiser::LogUrl $url]"
    }
}

# The current page's location.href, via a raw (un-policed) page eval. Used by the
# harness itself for wall classification, so it bypasses the verb pacing.
proc serialiser::PageUrl {} {
    variable Cdp
    if {[catch {$Cdp evaluate {window.location.href}} u]} { return "" }
    return $u
}

proc serialiser::PageTitle {} {
    variable Cdp
    if {[catch {$Cdp evaluate {document.title}} t]} { return "" }
    return $t
}
