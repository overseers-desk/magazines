#!/usr/bin/env tclsh
# Job search by keyword and place on an Indeed country site, read signed out.
#
# Serialiser path:
#   browser-serialiser indeed.com/pub-search-jobs '{"keywords":"head of ai","country":"es","location":"Madrid","posted":"week","maxPages":1}'
#
# Direct path (offline test of the shaping, against the JSON the page reader
# returns for one search page, saved by a scratch run):
#   tclsh9.0 pub-search-jobs.tcl <page.json> [country] [since]
#
# The rows come from the job-card model the search page renders from
# (window.mosaic.providerData["mosaic-provider-jobcards"]), read with one eval.
# The page's own next-page link is the end-of-list signal, so the search never
# asks for a page past the end of the list.

source [file join [file dirname [info script]] lib indeed.tcl]

# Caller-facing values -> Indeed's own query values, as the page's filter
# model names them: dateposted -> fromage; the remote filter's options -> the
# taxonomy ids it applies as sc=0kf:attr(<id>) (the same ids on es, uk and www).
set ::SEARCH_POSTED    {day 1 3days 3 week 7 2weeks 14}
set ::SEARCH_WORKPLACE {remote DSQF7 hybrid PAXZC}
set ::SEARCH_KEYS      {keywords country location posted since workplace start maxPages}

proc search_args {raw} {
    set raw [string trim $raw]
    if {[string index $raw 0] ne "\{"} {
        error "pass a JSON object naming the search and maxPages, the number of pages to read"
    }
    set a [dict create keywords "" country www location "" posted "" since "" \
        workplace "" start 0 maxPages ""]
    if {[catch {::json::json2dict $raw} in]} { error "arguments are not JSON: $in" }
    dict for {k v} $in {
        if {$k ni $::SEARCH_KEYS} {
            error "'$k' is not a job-search key ([join $::SEARCH_KEYS {, }])"
        }
        dict set a $k $v
    }
    indeed_site [dict get $a country]
    set p [dict get $a posted]
    if {$p ne "" && ![dict exists $::SEARCH_POSTED $p]} {
        error "posted must be one of: [dict keys $::SEARCH_POSTED]"
    }
    set w [dict get $a workplace]
    if {$w ne "" && ([llength $w] != 1 || ![dict exists $::SEARCH_WORKPLACE [lindex $w 0]])} {
        error "workplace takes one of: [dict keys $::SEARCH_WORKPLACE]"
    }
    dict set a workplace [lindex $w 0]
    set s [dict get $a since]
    if {$s ne "" && ([catch {clock scan $s -format %Y-%m-%d}] || ![regexp {^\d{4}-\d{2}-\d{2}$} $s])} {
        error "since must be a date, YYYY-MM-DD"
    }
    if {![string is integer -strict [dict get $a start]] || [dict get $a start] < 0} {
        error "start must be a non-negative integer (the cursor of an earlier call)"
    }
    if {[dict get $a maxPages] eq ""} {
        error "maxPages is required: say how many pages to read (Indeed serves 15 jobs a page)"
    }
    if {![string is integer -strict [dict get $a maxPages]] || [dict get $a maxPages] < 1} {
        error "maxPages must be a positive integer"
    }
    if {[dict get $a keywords] eq "" && [dict get $a location] eq ""} {
        error "no search given: keywords and location are both empty"
    }
    return $a
}

# `since` asks for the newest first, which Indeed gives with sort=date.
proc search_url {a start} {
    set pairs {}
    if {[dict get $a keywords] ne ""} { lappend pairs "q=[indeed_qenc [dict get $a keywords]]" }
    if {[dict get $a location] ne ""} { lappend pairs "l=[indeed_qenc [dict get $a location]]" }
    if {[dict get $a posted] ne ""} {
        lappend pairs "fromage=[dict get $::SEARCH_POSTED [dict get $a posted]]"
    }
    if {[dict get $a workplace] ne ""} {
        lappend pairs "sc=[indeed_qenc "0kf:attr([dict get $::SEARCH_WORKPLACE [dict get $a workplace]]);"]"
    }
    if {[dict get $a since] ne ""} { lappend pairs "sort=date" }
    if {$start > 0} { lappend pairs "start=$start" }
    return "https://[indeed_site [dict get $a country]]/jobs?[join $pairs &]"
}

# The page reader: the job-card model's fields per card, the site's total, and
# the next-page link. A results page with no cards still carries
# _initialData.totalJobCount, so that also counts as a page that opened.
set ::SEARCH_JS [string map [list @STATE@ [indeed_js_state {
    (((window.mosaic||{}).providerData||{})['mosaic-provider-jobcards'])
    || (window._initialData && ('totalJobCount' in window._initialData))}]] {(()=>{
  @STATE@
  const d=window._initialData||{};
  const jc=((window.mosaic||{}).providerData||{})['mosaic-provider-jobcards']||{};
  const mm=(jc.metaData||{}).mosaicProviderJobCardsModel||{};
  const nx=document.querySelector('a[data-testid=pagination-page-next]');
  const rows=(mm.results||[]).map(r=>({jk:r.jobkey,title:r.displayTitle||r.title||'',company:r.company||'',
    location:r.formattedLocation||'',posted:r.formattedRelativeTime||'',pub:r.pubDate||0,
    salary:(r.salarySnippet||{}).text||'',work:(r.remoteWorkModel||{}).type||'',tier:(r.tier||{}).type||'',
    sponsored:!!r.sponsored,newJob:!!r.newJob,urgent:!!r.urgentlyHiring,easy:!!r.indeedApplyable,
    responsive:!!r.employerResponsive,expired:!!r.expired}));
  return JSON.stringify(Object.assign({},base,{page:'ready',total:('totalJobCount' in d)?d.totalJobCount:null,
    next:nx?nx.getAttribute('href'):'',rows:rows}));
})()}]

# One card from the page reader -> a result row dict.
proc search_row {r site} {
    set flags {}
    foreach {key word} {sponsored sponsored newJob new urgent "urgently hiring" \
            easy "easily apply" responsive "responsive employer" expired expired} {
        if {[dv $r $key] eq "true"} { lappend flags $word }
    }
    set tier [dv $r tier]
    return [dict create \
        job_id      [dv $r jk] \
        url         "https://$site/viewjob?jk=[dv $r jk]" \
        title       [dv $r title] \
        company     [dv $r company] \
        location    [dv $r location] \
        posted      [dv $r posted] \
        posted_date [indeed_date [dv $r pub]] \
        salary      [dv $r salary] \
        workplace   [indeed_workplace [dv $r work]] \
        in_query    [expr {$tier eq "" || $tier eq "DEFAULT"}] \
        sponsored   [expr {[dv $r sponsored] eq "true"}] \
        flags       $flags]
}

proc row_json {j} {
    return [json::write object \
        job_id      [j_str [dict get $j job_id]] \
        url         [j_str [dict get $j url]] \
        title       [j_str [dict get $j title]] \
        company     [j_strornull [dict get $j company]] \
        location    [j_strornull [dict get $j location]] \
        posted      [j_strornull [dict get $j posted]] \
        posted_date [j_strornull [dict get $j posted_date]] \
        salary      [j_strornull [dict get $j salary]] \
        workplace   [j_strornull [dict get $j workplace]] \
        in_query    [j_bool [dict get $j in_query]] \
        flags       [j_strlist [dict get $j flags]]]
}

# The rows of one page, split against `since`: {keep old}, where old counts
# the in-query, unsponsored cards dated before it. Those are the cards a
# date-sorted list orders by; sponsored cards and the cards Indeed adds
# outside the query sit wherever the site places them.
proc search_since {rows since} {
    if {$since eq ""} { return [list $rows 0] }
    set keep {}
    set old 0
    foreach j $rows {
        set pd [dict get $j posted_date]
        if {$pd ne "" && [string compare $pd $since] < 0} {
            if {[dict get $j in_query] && ![dict get $j sponsored]} { incr old }
            continue
        }
        lappend keep $j
    }
    return [list $keep $old]
}

# Page from `start` until the list ends, a page brings no new job, `since` is
# passed, maxPages is spent, or Indeed sends the page to its sign-in page.
# `stopped_by` names which: end, since, maxPages, sign-in, or the error text
# that stopped a later page.
#
# A signed-out browser gets the first results page only: a request for a later
# one, by URL or by the page's own next link, lands on Indeed's sign-in page
# (secure.indeed.com/auth?...&branding=page-two-signin). Page 1 gives no sign
# of it beforehand, so a later page is requested as the caller asked, with
# --expect-login: the harness would class the English sign-in title as a wall
# and discard the pages already read, where this run recognises the landing
# and returns them.
proc run_search {a} {
    set site [indeed_site [dict get $a country]]
    set seen [dict create]
    set rows {}
    set start [dict get $a start]
    set pages 0
    set more 0
    set stopped end
    set dropped 0
    set total ""
    while {1} {
        if {$pages >= [dict get $a maxPages]} { set more 1; set stopped maxPages; break }
        set url [search_url $a $start]
        set opt [expr {$start > 0 ? "--expect-login" : ""}]
        # An error in place of a page ends the read with the jobs in hand.
        if {[catch {nav $url --wait 2 {*}$opt} err]} {
            if {$pages == 0} { error $err }
            log "start=$start $err"
            set more 1; set stopped $err; break
        }
        if {[dict get [state] terminal] ne ""} {
            if {$pages == 0} { error "Indeed walled the search: terminal state '[dict get [state] terminal]'" }
            set more 1; set stopped "terminal state '[dict get [state] terminal]'"; break
        }
        if {[catch {indeed_wait $::SEARCH_JS "search page start=$start"} pg]} {
            if {$pages == 0} { error $pg }
            log $pg
            set more 1; set stopped $pg; break
        }
        switch -- [dict get $pg page] {
            signin {
                if {$pages == 0} {
                    error "login_wall: Indeed sends a signed-out browser to its sign-in page for this results page (start=$start); signed out, only the first page of a search is served"
                }
                log "start=$start: sign-in page"
                set more 1; set stopped sign-in; break
            }
            gone {
                error "search page start=$start answered HTTP [dict_get_or $pg status 0] ('[dict_get_or $pg title {}]')"
            }
        }
        incr pages
        if {$total eq ""} { set total [dv $pg total] }
        set cards {}
        set fresh 0
        foreach r [dict get $pg rows] {
            set j [search_row $r $site]
            set id [dict get $j job_id]
            if {$id eq "" || [dict exists $seen $id]} continue
            dict set seen $id 1
            lappend cards $j
            incr fresh
        }
        lassign [search_since $cards [dict get $a since]] keep old
        foreach j $keep { lappend rows [row_json $j] }
        incr dropped [expr {[llength $cards] - [llength $keep]}]
        set next [dv $pg next]
        log "start=$start cards=[llength [dict get $pg rows]] new=$fresh kept=[llength $keep] older=$old next=[expr {$next ne ""}]"
        if {$old > 0} { set stopped since; break }
        if {$next eq "" || $fresh == 0} break
        if {![regexp {[?&]start=(\d+)} $next -> nstart] || $nstart <= $start} {
            error "the next-page link carries no later start: $next"
        }
        set start $nstart
    }

    set result [json::write object \
        query [json::write object \
            keywords  [j_strornull [dict get $a keywords]] \
            country   [j_str [lindex [split $site .] 0]] \
            location  [j_strornull [dict get $a location]] \
            posted    [j_strornull [dict get $a posted]] \
            since     [j_strornull [dict get $a since]] \
            workplace [j_strornull [dict get $a workplace]]] \
        site    [j_str $site] \
        total   [j_numornull $total] \
        pages   $pages \
        count   [llength $rows] \
        dropped_before_since $dropped \
        stopped_by [j_str $stopped] \
        results [json::write array {*}$rows]]
    return [dict create result $result cursor [expr {$more ? $start : ""}] hasMore $more]
}

proc serialiser_run {skillArgs} {
    if {[catch {run_search [search_args [lindex $skillArgs 0]]} r]} {
        emit [envelope_fault $r]
        return
    }
    emit [envelope_ok $r]
}

# Skipped when sourced as a serialiser skill.
if {[info exists argv0] && [file tail [info script]] eq [file tail $argv0]} {
    if {[llength $argv] < 1} {
        puts stderr "Usage: pub-search-jobs.tcl <page.json> \[country\] \[since\]"
        exit 1
    }
    fconfigure stdout -encoding utf-8
    set f [open [lindex $argv 0] r]; fconfigure $f -encoding utf-8
    set pg [::json::json2dict [read $f]]; close $f
    set site [indeed_site [lindex $argv 1]]
    set cards {}
    foreach r [dict get $pg rows] { lappend cards [search_row $r $site] }
    lassign [search_since $cards [lindex $argv 2]] keep old
    puts "total=[dv $pg total] next=[dv $pg next] cards=[llength $cards] kept=[llength $keep] older=$old"
    foreach j $keep { puts [row_json $j] }
}
