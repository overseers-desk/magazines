#!/usr/bin/env tclsh
# One Amazon.es product page: price, availability, rating, the delivery dates
# offered, who ships and sells it, the feature bullets and the details tables.
#
# Serialiser path:
#   browser-serialiser amazon.es/pub-product B09YRWD6NJ
#   browser-serialiser amazon.es/pub-product https://www.amazon.es/dp/B09YRWD6NJ
#
# Direct path (offline test of the shaping, against the JSON the page reader
# returns, saved by a scratch run):
#   tclsh9.0 pub-product.tcl <page.json>
#
# The delivery offers come from the data-csa-c-delivery-* attributes Amazon
# puts on each delivery message inside #mir-layout-DELIVERY_BLOCK; the rest
# from the page's element ids.

source [file join [file dirname [info script]] lib amazon.tcl]

# An ASIN, or any amazon.es URL carrying one (/dp/<asin>, /gp/product/<asin>).
proc product_asin {raw} {
    set raw [string trim $raw]
    if {[regexp {^[A-Z0-9]{10}$} $raw]} { return $raw }
    if {[regexp {amazon\.es/.*?(?:/dp/|/gp/product/|/gp/aw/d/)([A-Z0-9]{10})} $raw -> asin]} {
        return $asin
    }
    error "pass an ASIN (10 letters and digits, such as B09YRWD6NJ) or an amazon.es product URL"
}

set ::PRODUCT_JS [string map [list @STATE@ [amazon_js_state {
    document.querySelector('#productTitle')}]] {(()=>{
  @STATE@
  const q=s=>document.querySelector(s);
  const qa=s=>[...document.querySelectorAll(s)];
  const price=q('#corePrice_feature_div .a-price:not(.a-text-price) .a-offscreen')
    ||q('#corePriceDisplay_desktop_feature_div .priceToPay .a-offscreen')
    ||q('#apex_desktop .priceToPay .a-offscreen');
  const del=qa('#mir-layout-DELIVERY_BLOCK [data-csa-c-delivery-time]').map(e=>({
    when:e.getAttribute('data-csa-c-delivery-time')||'',
    price:e.getAttribute('data-csa-c-delivery-price')||'',
    condition:e.getAttribute('data-csa-c-delivery-condition')||'',
    cutoff:e.getAttribute('data-csa-c-delivery-cutoff')||''}));
  const offer=id=>tx(q('#'+id+' .offer-display-feature-text-message'))||tx(q('#'+id+' .offer-display-feature-text'));
  const details=[];
  qa('#productDetails_techSpec_section_1 tr, #productDetails_detailBullets_sections1 tr, #productOverview_feature_div tr')
    .forEach(r=>{const k=tx(r.querySelector('th,td:first-child'));const v=tx(r.querySelector('td:last-child'));
      if(k&&v&&k!==v) details.push([k,v]);});
  qa('#detailBullets_feature_div li').forEach(li=>{const s=li.querySelectorAll('span.a-list-item > span');
      if(s.length>=2){const k=tx(s[0]).replace(/[\s:\u200e\u200f]+$/,'');const v=tx(s[1]);if(k&&v) details.push([k,v]);}});
  return JSON.stringify(Object.assign({},base,{page:'ready',
    title:tx(q('#productTitle')),byline:tx(q('#bylineInfo')),
    price:tx(price),availability:((q('#availability')||{}).innerText||'').replace(/\{[^{}]*\}/g,'').replace(/\s+/g,' ').trim(),
    rating:(q('#acrPopover')||{getAttribute:()=>''}).getAttribute('title')||'',
    reviews:tx(q('#acrCustomerReviewText')),
    ships_from:offer('fulfillerInfoFeature_feature_div'),sold_by:offer('merchantInfoFeature_feature_div'),
    bullets:qa('#feature-bullets li span.a-list-item').map(tx).filter(Boolean),
    delivery:del,details:details}));
})()}]

proc delivery_json {d} {
    set when [dv $d when]
    return [json::write object \
        when      [j_str $when] \
        date      [j_strornull [amazon_delivery_date $when]] \
        price     [j_strornull [dv $d price]] \
        condition [j_strornull [dv $d condition]] \
        cutoff    [j_strornull [dv $d cutoff]]]
}

# Amazon repeats a delivery message's attributes on nested and duplicate
# elements, some copies missing the condition or the cutoff. One offer per
# date and price, with the fields any copy carried.
proc delivery_merge {list} {
    set offers [dict create]
    foreach d $list {
        set k [list [dv $d when] [dv $d price]]
        if {[lindex $k 0] eq ""} continue
        if {![dict exists $offers $k]} { dict set offers $k [dict create when [dv $d when] price [dv $d price] condition "" cutoff ""] }
        foreach f {condition cutoff} {
            if {[dict get $offers $k $f] eq "" && [dv $d $f] ne ""} { dict set offers $k $f [dv $d $f] }
        }
    }
    return [dict values $offers]
}

proc product_json {asin pg} {
    set dels {}
    foreach d [delivery_merge [dv $pg delivery]] { lappend dels [delivery_json $d] }
    set det {}
    set seen [dict create]
    foreach kv [dv $pg details] {
        lassign $kv k v
        if {[dict exists $seen $k]} continue
        dict set seen $k 1
        lappend det $k [j_str $v]
    }
    return [json::write object \
        asin         [j_str $asin] \
        url          [j_str "https://$::AMAZON_HOST/dp/$asin"] \
        title        [j_str [dv $pg title]] \
        byline       [j_strornull [dv $pg byline]] \
        price        [j_numornull [amazon_price [dv $pg price]]] \
        price_text   [j_strornull [dv $pg price]] \
        availability [j_strornull [dv $pg availability]] \
        rating       [j_numornull [amazon_rating [dv $pg rating]]] \
        reviews      [j_numornull [amazon_count [dv $pg reviews]]] \
        deliver_to   [j_strornull [dv $pg deliver_to]] \
        delivery     [json::write array {*}$dels] \
        ships_from   [j_strornull [dv $pg ships_from]] \
        sold_by      [j_strornull [dv $pg sold_by]] \
        bullets      [j_strlist [dv $pg bullets]] \
        details      [json::write object {*}$det]]
}

proc run_product {asin} {
    nav "https://$::AMAZON_HOST/dp/$asin" --wait 2
    if {[dict get [state] terminal] ne ""} {
        error "Amazon walled the product page: terminal state '[dict get [state] terminal]'"
    }
    set pg [amazon_wait $::PRODUCT_JS "product $asin"]
    if {[dict get $pg page] eq "gone"} {
        error "removed: product $asin answered HTTP [dict_get_or $pg status 0]; Amazon.es no longer has it"
    }
    return [dict create result [product_json $asin $pg]]
}

proc serialiser_run {skillArgs} {
    if {[catch {run_product [product_asin [lindex $skillArgs 0]]} r]} {
        emit [envelope_fault $r]
        return
    }
    emit [envelope_ok $r]
}

# Skipped when sourced as a serialiser skill.
if {[info exists argv0] && [file tail [info script]] eq [file tail $argv0]} {
    if {[llength $argv] < 1} {
        puts stderr "Usage: pub-product.tcl <page.json>"
        exit 1
    }
    fconfigure stdout -encoding utf-8
    set f [open [lindex $argv 0] r]; fconfigure $f -encoding utf-8
    set pg [::json::json2dict [read $f]]; close $f
    puts [product_json [dv $pg asin] $pg]
}
