#!/usr/bin/env tclsh
# Read one Indeed posting, signed out, into structured fields.
#
# Serialiser path:
#   browser-serialiser indeed.com/pub-parse-job https://es.indeed.com/viewjob?jk=<jk>
#   browser-serialiser indeed.com/pub-parse-job <jk>          (the US site, www)
#
# Direct path (offline test of the shaping, against the JSON the page reader
# returns for one posting, saved by a scratch run):
#   tclsh9.0 pub-parse-job.tcl <posting.json> [site]
#
# The fields come from the model the posting page renders from
# (window._initialData.viewJobClientSideModel), read with one eval. A job key
# Indeed no longer has answers HTTP 404 with its not-found page, reported as
# the `removed` fault. An expired posting still renders, with the expired
# header set, and is reported with closed: true.
#
# The employer's link is read, never followed: a landing on another site ends
# the run as off-site and discards it.

source [file join [file dirname [info script]] lib indeed.tcl]

set ::POST_JS [string map [list @STATE@ [indeed_js_state {
    (window._initialData && window._initialData.viewJobClientSideModel)}]] {(()=>{
  @STATE@
  const v=window._initialData.viewJobClientSideModel;
  const ji=((v.jobInfoWrapperModel||{}).jobInfoModel)||{};
  const hdr=ji.jobInfoHeaderModel||{};
  const det=((ji.jobDescriptionSectionModel||{}).jobDetailsSection)||{};
  const sds=ji.structuredDataJobSummaryModel||{};
  const sim=v.salaryInfoModel||det.salaryInfoModel||{};
  const hi=v.hiringInsightsModel||{};
  const foot=v.jobMetadataFooterModel||{};
  const btn=((v.viewJobButtonLinkContainerModel||{}).viewJobButtonLinkModel)||{};
  const ojl=foot.originalJobLink||v.originalJobLinkModel||'';
  const types=((sds.jobTypeAndShiftSectionApp||{}).jobType)||(det.jobTypes||[]).map(t=>t.label);
  return JSON.stringify(Object.assign({},base,{page:'ready',
    jk:v.jobKey||'',title:hdr.jobTitle||v.jobTitle||'',company:hdr.companyName||'',
    location:hdr.formattedLocation||v.jobLocation||'',posted:hi.age||foot.age||'',published:v.datePublished||'',
    salary:sim.salaryText||sds.salary||'',salMin:sim.salaryMin,salMax:sim.salaryMax,
    salCur:sim.salaryCurrency||'',salPer:sim.salaryType||'',
    work:(hdr.remoteWorkModel||{}).type||'',types:types||[],benefits:sds.benefits||[],
    desc:ji.sanitizedJobDescription||'',
    closed:!!(ji.showExpiredHeader||det.isJobExpired||ji.expiredJobMetadataModel),
    easy:!!v.indeedApplyButtonContainer,urgent:!!hi.urgentlyHiringModel,
    applyUrl:btn.href||'',applyLabel:btn.contentHtml||'',
    original:typeof ojl==='string'?ojl:(ojl.href||ojl.url||'')}));
})()}]

# The posting's host and job key from the caller's argument: a viewjob (or any
# Indeed) URL carrying jk= or vjk=, or a bare job key, which means the US site.
proc post_target {arg} {
    set arg [string trim $arg]
    if {[regexp {^[0-9A-Za-z]+$} $arg]} { return [list www.indeed.com $arg] }
    if {![regexp {^https?://([a-z0-9]+)\.indeed\.com/[^#]*[?&]v?jk=([0-9A-Za-z]+)} $arg -> label jk]} {
        error "pass an Indeed posting URL (https://<country>.indeed.com/viewjob?jk=<jk>) or a job key"
    }
    return [list [indeed_site $label] $jk]
}

# A URL the page gives as the employer's own posting: one off Indeed only.
proc post_employer_url {u} {
    if {![regexp {^https?://([^/?#]+)} $u -> host]} { return "" }
    if {[string match -nocase *indeed.com $host]} { return "" }
    return $u
}

# The page reader's dict -> the result object.
proc post_json {p site jk} {
    set flags {}
    if {[dv $p easy] eq "true"}   { lappend flags "easily apply" }
    if {[dv $p urgent] eq "true"} { lappend flags "urgently hiring" }
    set apply ""
    if {[dv $p easy] eq "true"} {
        set apply indeed
    } elseif {[dv $p applyUrl] ne ""} {
        set apply employer
    }
    set range null
    if {[string is double -strict [dv $p salMin]] || [string is double -strict [dv $p salMax]]} {
        set range [json::write object \
            min      [j_numornull [dv $p salMin]] \
            max      [j_numornull [dv $p salMax]] \
            currency [j_strornull [dv $p salCur]] \
            period   [j_strornull [string tolower [dv $p salPer]]]]
    }
    set pub [dv $p published]
    set posted_date ""
    if {[string is wide -strict $pub]} { set posted_date [indeed_date $pub] }
    return [json::write object \
        job_id       [j_str $jk] \
        url          [j_str "https://$site/viewjob?jk=$jk"] \
        title        [j_str [dv $p title]] \
        company      [j_strornull [dv $p company]] \
        location     [j_strornull [dv $p location]] \
        posted       [j_strornull [dv $p posted]] \
        posted_date  [j_strornull $posted_date] \
        salary       [j_strornull [indeed_entities [dv $p salary]]] \
        salary_range $range \
        workplace    [j_strornull [indeed_workplace [dv $p work]]] \
        job_type     [j_strlist [dv $p types]] \
        benefits     [j_strlist [dv $p benefits]] \
        flags        [j_strlist $flags] \
        closed       [j_bool [dv $p closed]] \
        apply        [j_strornull $apply] \
        apply_url    [j_strornull [dv $p applyUrl]] \
        employer_url [j_strornull [post_employer_url [dv $p original]]] \
        description  [j_str [indeed_markdown [dv $p desc]]]]
}

proc run_parse {arg} {
    lassign [post_target $arg] site jk
    nav "https://$site/viewjob?jk=$jk" --wait 2
    if {[dict get [state] terminal] ne ""} {
        error "Indeed walled the posting: terminal state '[dict get [state] terminal]'"
    }
    set p [indeed_wait $::POST_JS "posting $jk"]
    switch -- [dict get $p page] {
        gone   { error "removed: Indeed has no posting $jk on $site (HTTP [dict_get_or $p status 0])" }
        signin { error "login_wall: Indeed sent posting $jk to its sign-in page" }
    }
    set got [dv $p jk]
    if {$got ne "" && $got ne $jk} {
        log "asked for posting $jk, the page rendered $got"
        set jk $got
    }
    log "posting $jk: [string range [dv $p title] 0 70] closed=[dv $p closed] desc_chars=[string length [dv $p desc]]"
    return [dict create result [post_json $p $site $jk]]
}

proc serialiser_run {skillArgs} {
    if {[catch {run_parse [lindex $skillArgs 0]} r]} {
        emit [envelope_fault $r]
        return
    }
    emit [envelope_ok $r]
}

# Skipped when sourced as a serialiser skill.
if {[info exists argv0] && [file tail [info script]] eq [file tail $argv0]} {
    if {[llength $argv] < 1} {
        puts stderr "Usage: pub-parse-job.tcl <posting.json> \[site\]"
        exit 1
    }
    fconfigure stdout -encoding utf-8
    set f [open [lindex $argv 0] r]; fconfigure $f -encoding utf-8
    set p [::json::json2dict [read $f]]; close $f
    set site [expr {[llength $argv] > 1 ? [lindex $argv 1] : "www.indeed.com"}]
    puts [post_json $p $site [dv $p jk]]
}
