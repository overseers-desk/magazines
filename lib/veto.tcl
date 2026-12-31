# veto.tcl - hold a browser to a list of URLs it must never request.
#
# The list is held at the browser's own DevTools target, over a connection
# beside the run's. The page's target sees too little: beside a control with no
# guard, a vetoed request still went out from a frame of another site, a shared
# worker, a service worker and a tab the page opened (Chromium 159, 2026-12-31).
# The requests of all of them pass the browser's target.
#
# One does not. Where the profile already has the site's service worker, the
# navigation that starts it goes out unseen. So each page and frame is attached to
# as it appears, before it may start, and loads without its service worker, as on a
# forced reload.
#
# A page that is open when the list is armed keeps the way out it was opened with.
# The run's own is given the list itself, and left. A tab open beside it is not the
# run's, and stays as it is.
#
# Outside the list are a WebSocket message, which is no request; a page the site's
# speculation rules have Chromium load ahead of time, which is fetched past every
# target; and, in a browser that stays up, what is sent once the hold has ended (see
# Tail) by a service worker still at work or a page that was frozen until then.
#
# The browser pauses a request that matches and keeps it until it is answered.
# The answer has to go out while the run waits on something else, since a paused
# navigation holds up every later command to its page, so it is given from the
# event loop: holding a list turns on the cdp module's pumping mode.
#
# A paused request nobody answered is sent, not dropped, when the connection closes,
# and so is all that a page still going sends after. So a hold ends in two steps:
# the run's pages are left, and the browser is let go once they have had their last.

package require json
package require json::write

namespace eval veto {
    # The Warden that holds the browser. The harness has one run under way at a time,
    # so there is one.
    variable Current
    if {![info exists Current]} { set Current "" }
    # The browser's DevTools address, http://<host>:<port>, for a host whose
    # client reaches the browser through a relay. Empty, it is the address the
    # client is connected to.
    variable Endpoint
    if {![info exists Endpoint]} { set Endpoint "" }
    # How long the browser may take over one step of arming or lifting, in ms. A
    # page can be stuck in a loop, and says nothing then.
    variable Patience
    if {![info exists Patience]} { set Patience 10000 }
    # How long the browser is held once the run's pages are left, in ms. Frames and
    # workers were quiet within 40 ms, but a page whose script is busy as it is left
    # goes, and sends its last, only when that is done.
    variable Tail
    if {![info exists Tail]} { set Tail 3000 }
}

# Refuse every request of $cdp's browser whose URL matches one of $globs, in
# place of any list held before. Calls {*}$onRefusal <method> <url> <type> for
# each one refused, <type> being CDP's resource type. Raises unless the browser
# confirms the list, so a return means it is held.
proc veto::hold {cdp globs {onRefusal ""}} {
    variable Current
    foreach glob $globs {
        if {[regexp {[][\\]} $glob]} {
            error "veto: '$glob': the browser matches * and ? only"
        }
    }
    if {![llength [info commands ::cdp::Client]] || ![info object isa typeof $cdp ::cdp::Client]} {
        error "veto: '$cdp' is no CDP client whose browser this can hold"
    }
    veto::DefineWarden
    cdp::pumpMode 1
    if {[catch {
        if {![veto::held]} {
            veto::lift wait
            set Current [veto::Warden new [veto::BrowserUrl $cdp]]
            $Current attach [veto::PageOf $cdp]
        }
        $Current hold $globs $onRefusal
    } msg]} {
        if {[veto::held]} { $Current destroy }
        error "veto: the browser did not take the list: $msg"
    }
}

# True while the browser is held to a run's list, up to the run's end.
proc veto::held {} {
    variable Current
    return [expr {[info object isa object $Current] && ![$Current leaving]}]
}

# End the hold. The run's page and the tabs it opened are left before this returns.
# The browser is let go Tail ms later, from the event loop, and until then refuses
# what matches, whoever asks for it. Given `wait`, return only once it is let go.
# Returns 1 when the hold had lasted to here, 0 when it was gone or there was none.
proc veto::lift {{wait ""}} {
    variable Current
    variable Tail
    set lasted [expr {[veto::held] && ![catch {$Current leave $Tail}]}]
    while {$wait ne "" && [info object isa object $Current]} {
        after 20 {set ::veto::tick 1}
        vwait ::veto::tick
    }
    return $lasted
}

# The target id of the page $cdp drives.
proc veto::PageOf {cdp} {
    set r [$cdp cdpBuffered Target.getTargetInfo]
    if {![dict exists $r result targetInfo targetId]} { error "the run's page does not say which it is" }
    return [dict get $r result targetInfo targetId]
}

# The websocket address of the browser's own target.
proc veto::BrowserUrl {cdp} {
    variable Endpoint
    set at $Endpoint
    if {$at eq ""} {
        lassign [chan configure [set [info object namespace $cdp]::Sock] -peername] host - port
        set at http://$host:$port
    }
    package require http
    if {[catch {http::geturl $at/json/version -timeout 5000} tok]} {
        error "nothing answers at $at: $tok"
    }
    set answer [http::data $tok]
    http::cleanup $tok
    if {[catch {dict get [json::json2dict $answer] webSocketDebuggerUrl} url]} {
        error "$at names no browser target, so there is nothing to hold it by"
    }
    return $url
}

# A client of the browser's target that answers for itself. Defined on first use,
# since the cdp module may come after this file, and only once: a host may read
# this file again while a browser is held.
proc veto::DefineWarden {} {
    if {[info object isa class ::veto::Warden]} return
    oo::class create ::veto::Warden {
        superclass ::cdp::Client
        # Sock and NextId are the client's own. Page is the run's target and Own the
        # session attached to it; Opened maps each tab it opened to its session.
        variable Sock NextId OnRefusal Page Own Opened Leaving

        constructor {url} {
            set Leaving 0
            set OnRefusal ""
            set Page ""
            set Own ""
            set Opened {}
            next $url
        }

        # Attach to the browser's pages, $page being the run's, and to those that open
        # from here on.
        method attach {page} {
            set Page $page
            my Ask Target.setAutoAttach [my Attaching {,"filter":[{"type":"page"}]}]
            if {$Own eq ""} { error "it does not show the run's page" }
        }

        # Arm the list, and return once the browser holds it and the run's page is
        # one opened under it. The page that was there may be stuck, so nothing is
        # asked of it; it is held on its own account, for what it sends as it goes.
        method hold {globs onRefusal} {
            set OnRefusal $onRefusal
            chan event $Sock readable {}
            set patterns {}
            foreach glob $globs {
                lappend patterns "{\"urlPattern\":[json::write string $glob],\"requestStage\":\"Request\"}"
            }
            set list "{\"patterns\":\[[join $patterns ,]\]}"
            my Ask Fetch.enable $list
            my Post Fetch.enable $list $Own
            my Ask Page.navigate {{"url":"about:blank"}} $Own
            my Ask Network.setBypassServiceWorker {{"bypass":true}} $Own
            my Watch
        }

        # Leave the run's page and the tabs it opened, and end $tail ms later. A page
        # that cannot be left is left behind; raises when the browser is not there.
        method leave {tail} {
            set Leaving 1
            try {
                chan event $Sock readable {}
                dict for {tab at} $Opened { my Post Page.navigate {{"url":"about:blank"}} $at }
                try { my Ask Page.navigate {{"url":"about:blank"}} $Own } trap {VETO late} {} {}
                my Watch
            } finally {
                after $tail [list catch [list [self] destroy]]
            }
        }
        method leaving {} { return $Leaving }

        # Attach to what a target starts, as it starts, and hold it there until it is
        # let go. The browser is asked for pages alone. A page is asked for all it
        # starts, workers too: what a filter left out would be held just the same,
        # and nobody told to let it go.
        method Attaching {{filter ""}} {
            return "{\"autoAttach\":true,\"waitForDebuggerOnStart\":true,\"flatten\":true$filter}"
        }

        # Send one command, its params as JSON, to the browser or to a page's
        # session; returns its id.
        method Post {method params {session ""}} {
            incr NextId
            set to [expr {$session ne "" ? "\"sessionId\":[json::write string $session]," : ""}]
            puts -nonewline $Sock [my FrameMasked "{\"id\":$NextId,$to\"method\":\"$method\",\"params\":$params}"]
            flush $Sock
            return $NextId
        }

        # Post, and wait for a yes; whatever else comes in is seen to. The errorcode
        # tells a page that says nothing (VETO late) from a no, or a browser that is
        # not there.
        method Ask {method params {session ""}} {
            set id [my Post $method $params $session]
            set until [expr {[clock milliseconds] + $::veto::Patience}]
            while {[set left [expr {$until - [clock milliseconds]}]] > 0} {
                if {[set frame [my ReadFrameTimed $left]] eq ""} break
                set d [json::json2dict $frame]
                if {![dict exists $d id] || [dict get $d id] != $id} { my Take $d; continue }
                if {[dict exists $d error]} { error "$method: [dict get $d error message]" }
                return
            }
            if {[clock milliseconds] < $until} { error "$method: the browser has gone" }
            return -code error -errorcode {VETO late} "$method: no answer in [expr {$::veto::Patience / 1000.0}] s"
        }

        method Watch {} { chan event $Sock readable [list [namespace which my] Answer] }

        # A frame is waiting. One that cannot be read means the browser is gone. The
        # pages report all they do here, and only what Take acts on is worth parsing.
        method Answer {} {
            chan event $Sock readable {}
            if {[catch {
                set frame [my ReadFrame]
                if {$frame eq ""} { error closed }
                if {[regexp {"method":"(Fetch\.requestPaused|Target\.attachedToTarget|Page\.javascriptDialogOpening)} $frame]} {
                    my Take [json::json2dict $frame]
                }
                my Watch
            }]} { my destroy }
        }

        method Take {d} {
            if {![dict exists $d method]} return
            set p [dict get $d params]
            switch -- [dict get $d method] {
                Fetch.requestPaused {
                    my Post Fetch.failRequest "{\"requestId\":[json::write string [dict get $p requestId]],\"errorReason\":\"BlockedByClient\"}" \
                        [expr {[dict exists $d sessionId] ? [dict get $d sessionId] : ""}]
                    if {$OnRefusal ne ""} {
                        {*}$OnRefusal [dict get $p request method] [dict get $p request url] [dict get $p resourceType]
                    }
                }
                Target.attachedToTarget {
                    set at [dict get $p sessionId]
                    set info [dict get $p targetInfo]
                    set target [dict get $info targetId]
                    if {$target eq $Page} {
                        set Own $at
                    } elseif {![dict get $p waitingForDebugger]} {
                        return   ;# there before the list was, and not the run's
                    } elseif {[dict exists $info openerId]
                            && [dict get $info openerId] in [list $Page {*}[dict keys $Opened]]} {
                        # A tab somebody opens by hand names no opener.
                        dict set Opened $target $at
                    }
                    # In this order: it starts with the last. The bypass acts only with
                    # the Network domain on, and a page's own frames and workers are
                    # attached to through the page. A worker takes what applies to it.
                    my Post Page.enable "{}" $at
                    my Post Network.enable "{}" $at
                    my Post Network.setBypassServiceWorker {{"bypass":true}} $at
                    my Post Target.setAutoAttach [my Attaching] $at
                    my Post Runtime.runIfWaitingForDebugger "{}" $at
                }
                Page.javascriptDialogOpening {
                    # The page asks whether it may be left, and is not until it is told.
                    if {[dict get $p type] eq "beforeunload"} {
                        my Post Page.handleJavaScriptDialog {{"accept":true}} [dict get $d sessionId]
                    }
                }
            }
        }
    }
}
