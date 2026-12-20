#!/usr/bin/env tclsh
# Product search on Amazon.es by keyword: per product its price, rating,
# review count and the delivery dates the results page shows.
#
# Serialiser path:
#   browser-serialiser amazon.es/pub-search '{"keywords":"transmisor bluetooth rca","maxPages":1}'
#
# Direct path (offline test of the shaping, against the JSON the page reader
# returns for one results page, saved by a scratch run):
#   tclsh9.0 pub-search.tcl <page.json>
#
# The rows come from the results page's cards (div[data-component-type=
# s-search-result]), read with one eval. The page's own next-page link is the
# end-of-list signal, so the search never asks for a page past the end.

source [file join [file dirname [info script]] lib amazon.tcl]

set ::SEARCH_KEYS {keywords page maxPages}

proc search_args {raw} {
    set raw [string trim $raw]
    if {[string index $raw 0] ne "\{"} {
        error "pass a JSON object naming keywords and maxPages, the number of results pages to read"
    }
    set a [dict create keywords "" page 1 maxPages ""]
    if {[catch {::json::json2dict $raw} in]} { error "arguments are not JSON: $in" }
    dict for {k v} $in {
        if {$k ni $::SEARCH_KEYS} {
            error "'$k' is not a search key ([join $::SEARCH_KEYS {, }])"
        }
        dict set a $k $v
    }
    if {[string trim [dict get $a keywords]] eq ""} { error "keywords is empty" }
    if {![string is integer -strict [dict get $a page]] || [dict get $a page] < 1} {
        error "page must be a positive integer (the cursor of an earlier call)"
    }
    if {[dict get $a maxPages] eq ""} {
        error "maxPages is required: say how many results pages to read"
    }
    if {![string is integer -strict [dict get $a maxPages]] || [dict get $a maxPages] < 1} {
        error "maxPages must be a positive integer"
    }
    return $a
}

proc search_url {a page} {
    set url "https://$::AMAZON_HOST/s?k=[amazon_qenc [dict get $a keywords]]"
    if {$page > 1} { append url "&page=$page" }
    return $url
}

# The page reader: per card its fields, the site's result count, and the
# next-page link. A results page with no cards still carries its result bar,
# so that also counts as a page that opened.
set ::SEARCH_JS [string map [list @STATE@ [amazon_js_state {
    document.querySelector('[data-component-type="s-search-result"]')
    || document.querySelector('[data-component-type="s-result-info-bar"]')}]] {(()=>{
  @STATE@
  const q=(r,s)=>r.querySelector(s);
  const cards=[...document.querySelectorAll('div[data-component-type="s-search-result"][data-asin]')]
    .filter(c=>c.getAttribute('data-asin'));
  const rows=cards.map(c=>{
    const h=q(c,'[data-cy="title-recipe"] h2');
    const rv=q(c,'[data-cy="reviews-block"]');
    const cnt=rv?q(rv,'a[aria-label]:not(.a-popover-trigger)'):null;
    const dl=q(c,'[data-cy="delivery-recipe"]');
    return {asin:c.getAttribute('data-asin'),
      title:h?(h.textContent||'').replace(/\s+/g,' ').trim():'',
      price:tx(q(c,'[data-cy="price-recipe"] .a-price:not(.a-text-price) .a-offscreen')),
      rating:tx(rv?q(rv,'.a-icon-alt'):null),
      reviews:cnt?cnt.getAttribute('aria-label'):'',
      sponsored:!!q(c,'.puis-sponsored-label-text'),
      delivery:tx(dl?q(dl,'.udm-primary-delivery-message'):null),
      delivery_day:tx(dl?q(dl,'.udm-primary-delivery-message .a-text-bold'):null),
      fastest:tx(dl?q(dl,'.udm-secondary-delivery-message'):null),
      fastest_day:tx(dl?q(dl,'.udm-secondary-delivery-message .a-text-bold'):null),
      badge:tx(dl?q(dl,'.udm-event-delivery-message'):null)};
  });
  const m=document.documentElement.innerHTML.match(/"totalResultCount":(\d+)/);
  const nx=document.querySelector('a.s-pagination-next');
  return JSON.stringify(Object.assign({},base,{page:'ready',total:m?+m[1]:null,
    next:nx?nx.getAttribute('href'):'',rows:rows}));
})()}]

# One card from the page reader -> a result row dict.
proc search_row {r} {
    set asin [dv $r asin]
    set day [dv $r delivery_day]
    set fast [dv $r fastest_day]
    return [dict create \
        asin          $asin \
        url           "https://$::AMAZON_HOST/dp/$asin" \
        title         [dv $r title] \
        price         [amazon_price [dv $r price]] \
        price_text    [dv $r price] \
        rating        [amazon_rating [dv $r rating]] \
        reviews       [amazon_count [dv $r reviews]] \
        sponsored     [expr {[dv $r sponsored] eq "true"}] \
        delivery      [dv $r delivery] \
        delivery_date [expr {$day eq "" ? "" : [amazon_delivery_date $day]}] \
        fastest       [dv $r fastest] \
        fastest_date  [expr {$fast eq "" ? "" : [amazon_delivery_date $fast]}] \
        badge         [dv $r badge]]
}

proc row_json {j} {
    return [json::write object \
        asin          [j_str [dict get $j asin]] \
        url           [j_str [dict get $j url]] \
        title         [j_str [dict get $j title]] \
        price         [j_numornull [dict get $j price]] \
        price_text    [j_strornull [dict get $j price_text]] \
        rating        [j_numornull [dict get $j rating]] \
        reviews       [j_numornull [dict get $j reviews]] \
        sponsored     [j_bool [dict get $j sponsored]] \
        delivery      [j_strornull [dict get $j delivery]] \
        delivery_date [j_strornull [dict get $j delivery_date]] \
        fastest       [j_strornull [dict get $j fastest]] \
        fastest_date  [j_strornull [dict get $j fastest_date]] \
        badge         [j_strornull [dict get $j badge]]]
}

# The cards of one page, one row per product. A product shown both as an ad
# and as an ordinary result keeps its first place and reads as not sponsored.
proc search_merge {rows order cards} {
    foreach j $cards {
        set id [dict get $j asin]
        if {[dict exists $rows $id]} {
            if {![dict get $j sponsored]} { dict set rows $id sponsored 0 }
            continue
        }
        dict set rows $id $j
        lappend order $id
    }
    return [list $rows $order]
}

# Page from `page` until the list ends, a page brings no new product, or
# maxPages is spent. `stopped_by` names which: end, maxPages, or the error
# text that stopped a later page.
proc run_search {a} {
    set rows [dict create]
    set order {}
    set page [dict get $a page]
    set pages 0
    set more 0
    set stopped end
    set total ""
    set deliverTo ""
    while {1} {
        if {$pages >= [dict get $a maxPages]} { set more 1; set stopped maxPages; break }
        set url [search_url $a $page]
        # An error in place of a later page ends the read with the products in hand.
        if {[catch {nav $url --wait 2} err]} {
            if {$pages == 0} { error $err }
            log "page=$page $err"
            set more 1; set stopped $err; break
        }
        if {[dict get [state] terminal] ne ""} {
            set why "terminal state '[dict get [state] terminal]'"
            if {$pages == 0} { error "Amazon walled the search: $why" }
            set more 1; set stopped $why; break
        }
        if {[catch {amazon_wait $::SEARCH_JS "results page $page"} pg]} {
            if {$pages == 0} { error $pg }
            log $pg
            set more 1; set stopped $pg; break
        }
        if {[dict get $pg page] eq "gone"} {
            error "results page $page answered HTTP [dict_get_or $pg status 0] ('[dict_get_or $pg title {}]')"
        }
        incr pages
        if {$total eq ""} { set total [dv $pg total] }
        if {$deliverTo eq ""} { set deliverTo [dv $pg deliver_to] }
        set cards {}
        foreach r [dict get $pg rows] { lappend cards [search_row $r] }
        set before [llength $order]
        lassign [search_merge $rows $order $cards] rows order
        set fresh [expr {[llength $order] - $before}]
        set next [dv $pg next]
        log "page=$page cards=[llength $cards] new=$fresh next=[expr {$next ne ""}]"
        if {$next eq "" || $fresh == 0} break
        if {![regexp {[?&]page=(\d+)} $next -> npage] || $npage <= $page} {
            error "the next-page link carries no later page: $next"
        }
        set page $npage
    }

    set out {}
    foreach id $order { lappend out [row_json [dict get $rows $id]] }
    set result [json::write object \
        query      [json::write object keywords [j_str [dict get $a keywords]]] \
        site       [j_str $::AMAZON_HOST] \
        deliver_to [j_strornull $deliverTo] \
        total      [j_numornull $total] \
        pages      $pages \
        count      [llength $out] \
        stopped_by [j_str $stopped] \
        results    [json::write array {*}$out]]
    return [dict create result $result cursor [expr {$more ? $page : ""}] hasMore $more]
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
        puts stderr "Usage: pub-search.tcl <page.json>"
        exit 1
    }
    fconfigure stdout -encoding utf-8
    set f [open [lindex $argv 0] r]; fconfigure $f -encoding utf-8
    set pg [::json::json2dict [read $f]]; close $f
    set cards {}
    foreach r [dict get $pg rows] { lappend cards [search_row $r] }
    lassign [search_merge [dict create] {} $cards] rows order
    puts "total=[dv $pg total] next=[dv $pg next] cards=[llength $cards] products=[llength $order] deliver_to=[dv $pg deliver_to]"
    foreach id $order { puts [row_json [dict get $rows $id]] }
}
