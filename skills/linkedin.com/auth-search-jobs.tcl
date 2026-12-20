#!/usr/bin/env tclsh
# Job search by keyword and place, read signed in.
#
# Serialiser path:
#   browser-serialiser linkedin.com/auth-search-jobs '{"keywords":"AI","geoId":"90000084","posted":"week","maxPages":4}'
#
# The signed-in jobs page (/jobs/search-results/) renders 25 cards a page, each
# marked componentkey="job-card-component-ref-<job id>", and pages by `start`.
# The cards are read off the rendered page: the list arrives inside the page
# document, not from an API the page calls. The page keeps a numeric geoId and
# drops a free-text location, and states "99+ results" in place of a total.

source [file join [file dirname [info script]] li-canonical.tcl]

set ::AJOBS_BASE     "https://www.linkedin.com/jobs/search-results/"
set ::AJOBS_POSTED   {day r86400 week r604800 month r2592000}
set ::AJOBS_SORT     {relevance R date DD}
set ::AJOBS_PAGE     25

# Each card: [job id, its visible lines].
set ::AJOBS_CARDS_JS {JSON.stringify((()=>{const seen=new Set(),out=[];for(const e of document.querySelectorAll('[componentkey^="job-card-component-ref-"]')){const id=e.getAttribute('componentkey').slice(23);if(seen.has(id))continue;seen.add(id);out.push([id,e.innerText.split('\n').map(s=>s.trim()).filter(Boolean)]);}return out;})())}

proc ajobs_args {raw} {
    set raw [string trim $raw]
    if {[string index $raw 0] ne "\{"} {
        error "pass a JSON object naming the search and maxPages, the number of pages to read"
    }
    set a [dict create keywords "" geoId "" posted "" sort "" start 0 maxPages ""]
    if {[catch {::json::json2dict $raw} in]} { error "arguments are not JSON: $in" }
    dict for {k v} $in {
        if {$k eq "location"} {
            error "the signed-in jobs page drops a free-text location: pass geoId, LinkedIn's numeric place id"
        }
        if {![dict exists $a $k]} {
            error "'$k' is not a job-search key (keywords, geoId, posted, sort, start, maxPages)"
        }
        dict set a $k $v
    }
    set p [dict get $a posted]
    if {$p ne "" && ![dict exists $::AJOBS_POSTED $p]
        && [catch {clock scan $p -format %Y-%m-%d}]} {
        error "posted must be one of: [dict keys $::AJOBS_POSTED], or a date YYYY-MM-DD"
    }
    if {[dict get $a sort] ne "" && ![dict exists $::AJOBS_SORT [dict get $a sort]]} {
        error "sort must be one of: [dict keys $::AJOBS_SORT]"
    }
    if {![string is integer -strict [dict get $a start]] || [dict get $a start] < 0} {
        error "start must be a non-negative integer"
    }
    if {[dict get $a maxPages] eq ""} {
        error "maxPages is required: say how many pages to read (25 jobs a page)"
    }
    if {![string is integer -strict [dict get $a maxPages]] || [dict get $a maxPages] < 1} {
        error "maxPages must be a positive integer"
    }
    if {[dict get $a keywords] eq "" && [dict get $a geoId] eq ""} {
        error "no search given: keywords and geoId are both empty"
    }
    return $a
}

proc ajobs_url {a start} {
    set pairs {}
    foreach k {keywords geoId} {
        if {[dict get $a $k] ne ""} { lappend pairs "$k=[url_qcomp [dict get $a $k]]" }
    }
    set p [dict get $a posted]
    if {[dict exists $::AJOBS_POSTED $p]} {
        lappend pairs "f_TPR=[dict get $::AJOBS_POSTED $p]"
    } elseif {$p ne ""} {
        lappend pairs "f_TPR=r[expr {[clock seconds] - [clock scan $p -format %Y-%m-%d]}]"
    }
    if {[dict get $a sort] ne ""} { lappend pairs "sortBy=[dict get $::AJOBS_SORT [dict get $a sort]]" }
    lappend pairs "start=$start"
    return "$::AJOBS_BASE?[join $pairs &]"
}

# A card's visible lines -> {title company location salary posted}. The lines
# run title (with " (Verified job)" when verified), the title again, the
# company, the place with its work mode, then badges, pay and "Posted … ago".
proc ajobs_card {lines} {
    set title [lindex $lines 0]
    regsub { \(Verified job\)$} $title {} title
    set i 1
    if {[lindex $lines 1] eq $title} { set i 2 }
    set salary ""; set posted ""
    foreach l [lrange $lines [expr {$i + 2}] end] {
        if {$salary eq "" && [regexp {^\$[0-9]} $l]} { set salary $l }
        if {$posted eq "" && [regexp {^Posted (.+)$} $l -> posted]} {}
    }
    return [dict create title $title company [lindex $lines $i] \
        location [lindex $lines [expr {$i + 1}]] salary $salary posted $posted]
}

proc run_ajobs {a} {
    set seen [dict create]; set rows {}
    set start [dict get $a start]; set pages 0; set stopped empty
    while {1} {
        if {$pages >= [dict get $a maxPages]} { set stopped maxPages; break }
        nav [ajobs_url $a $start] --wait 4
        if {[dict get [state] terminal] ne ""} {
            if {$pages == 0} { error "login_wall: terminal state '[dict get [state] terminal]'" }
            set stopped login_wall; break
        }
        set cards [::json::json2dict [eval $::AJOBS_CARDS_JS]]
        incr pages
        set fresh 0
        foreach c $cards {
            lassign $c id lines
            if {[dict exists $seen $id]} continue
            dict set seen $id 1; incr fresh
            set j [ajobs_card $lines]
            lappend rows [json::write object \
                job_id   [j_str $id] \
                url      [j_str "https://www.linkedin.com/jobs/view/$id/"] \
                title    [j_strornull [dict get $j title]] \
                company  [j_strornull [dict get $j company]] \
                location [j_strornull [dict get $j location]] \
                salary   [j_strornull [dict get $j salary]] \
                posted   [j_strornull [dict get $j posted]]]
        }
        log "start=$start cards=[llength $cards] new=$fresh"
        if {$fresh == 0} break
        incr start $::AJOBS_PAGE
    }
    set result [json::write object \
        query [json::write object \
            keywords [j_strornull [dict get $a keywords]] \
            geoId    [j_strornull [dict get $a geoId]] \
            posted   [j_strornull [dict get $a posted]] \
            sort     [j_strornull [dict get $a sort]]] \
        pages   $pages \
        stopped [j_str $stopped] \
        count   [llength $rows] \
        results [json::write array {*}$rows]]
    set more [expr {$stopped ne "empty"}]
    return [dict create result $result cursor [expr {$more ? $start : ""}] hasMore $more]
}

proc serialiser_run {skillArgs} {
    if {[catch {run_ajobs [ajobs_args [lindex $skillArgs 0]]} r]} {
        emit [envelope_fault $r]
        return
    }
    emit [envelope_ok $r]
}
