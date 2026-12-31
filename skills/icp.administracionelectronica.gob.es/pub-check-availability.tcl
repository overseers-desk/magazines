#!/usr/bin/env tclsh
# serialiser: secret-args
# Ask Cita Previa Extranjería whether a procedure has an appointment on offer
# in a province, at any office, for one applicant. Read-only: it stops at the
# first page after "Solicitar Cita" and never picks a slot.
#
# Usage:
#     browser-serialiser icp.administracionelectronica.gob.es/pub-check-availability \
#         <province> <procedure> <nie> <full name> <nationality>
#
# The applicant fields are personal data, so the line above keeps them out of
# the diagnostics log. The flow and the pages it classifies are in SKILL.md.

namespace eval icp {
    variable Base "https://icp.administracionelectronica.gob.es"
}

# A Tcl string as a JS string literal (JSON's string syntax is JS's).
proc icp::js {s} { return [json::write string $s] }

# Evaluate JS in the page, naming the step and the page in any fault, so a
# renamed control reports which step lost it.
proc icp::step {label jsExpr} {
    if {[catch {eval $jsExpr} res]} {
        set at ""
        catch {set at [eval {location.pathname}]}
        error "$label at $at: $res"
    }
    return $res
}

proc icp::here {} { return [icp::step location {location.pathname}] }

# Where the page is and what it says, for a fault raised on an unexpected page.
proc icp::seen {} {
    return "[icp::here] (\"[icp::step title {document.title}]\": [string range [icp::step text {(function(){if(!document.body)return "no body";var t=document.body.innerText.replace(/\s+/g," ").trim();var i=t.indexOf("CITA PREVIA");return i>0?t.slice(i):t})()}] 0 400])"
}

# Wait up to $secs seconds for a JS condition on the next page. Every page
# loads behind the F5 script, which clears in a time that varies, so a fixed
# pause is sometimes short. Returns 1 when the condition held.
proc icp::await {cond secs} {
    for {set i 0} {$i < $secs} {incr i} {
        if {![catch {eval $cond} v] && $v eq "1"} { return 1 }
        dwell 1
    }
    return 0
}

# Click a control the step needs; a page without it ends the run with the
# page's own words, rather than a later step guessing what went wrong.
proc icp::press {sel label} {
    if {[click $sel] ne "1"} { error "$label: no $sel on [icp::seen]" }
}

# The site reports a field it rejects with alert(); a dialog left open stalls
# the page, so alerts are kept in a list the skill reads instead.
proc icp::trap_alerts {} {
    icp::step alerts {(function(){window.__icpAlerts=[];window.alert=function(m){window.__icpAlerts.push(String(m))};return 1})()}
}
proc icp::alerts {} {
    return [icp::step alerts {JSON.stringify(window.__icpAlerts||[])}]
}

# Choose the option of <select id=$id> whose value equals $want, or whose text
# matches it ignoring case and accents. Returns the chosen value, "" for none,
# or "ambiguous|<texts>" when a text fragment matches more than one option.
proc icp::choose {id want {exactText 0}} {
    set js [string map [list @ID@ [icp::js $id] @W@ [icp::js $want] @EX@ $exactText] {(function(){
        var s=document.getElementById(@ID@); if(!s) return "missing";
        var norm=function(t){return t.normalize("NFD").replace(/[̀-ͯ]/g,"").toLowerCase().trim()};
        var w=norm(@W@), opts=[].slice.call(s.options).filter(function(o){return o.value!=="" && o.value!=="-1" && o.value!=="0"});
        var hit=opts.filter(function(o){return o.value===@W@});
        if(!hit.length) hit=opts.filter(function(o){return norm(o.text)===w});
        if(!hit.length && !@EX@) hit=opts.filter(function(o){return norm(o.text).indexOf(w)>=0});
        if(hit.length>1) return "ambiguous|"+hit.map(function(o){return o.text.trim()}).join("; ");
        if(!hit.length) return "";
        s.value=hit[0].value; s.dispatchEvent(new Event("change",{bubbles:true}));
        return hit[0].value;
    })()}]
    return [icp::step "select $id" $js]
}

proc serialiser_run {skillArgs} {
    lassign $skillArgs province procedure nie name nationality office
    if {$office eq ""} { set office any }
    if {[llength $skillArgs] ni {5 6} || "" in [list $province $procedure $nie $name $nationality]} {
        emit [envelope_fault "usage: icp.administracionelectronica.gob.es/pub-check-availability <province> <procedure> <nie> <full name> <nationality> ?any|each|<office>?"]
        return
    }
    if {[catch {
        # The steps that confirm and save an appointment, refused for the whole run.
        veto "*acGrabarCita*"
        veto "*acVerificarCita*"
        if {$office ne "each"} {
            set res [icp::result [icp::run $province $procedure $nie $name $nationality $office]]
        } else {
            set res [icp::each $province $procedure $nie $name $nationality]
        }
    } err]} {
        emit [envelope_fault $err]
        return
    }
    emit [envelope_ok [dict create result $res]]
}

# One check per office the province lists, "Cualquier oficina" aside. The
# result's status is the best any office gave: offered, then other, then none.
proc icp::each {province procedure nie name nationality} {
    set offices [icp::offices $province]
    set rows {}
    set rank {none 0 other 1 offered 2}
    set best none
    foreach {code label} $offices {
        if {[catch {icp::run $province $procedure $nie $name $nationality $code} r]} {
            if {![regexp {^(not_offered|clave_required):} $r -> why]} { error "$label: $r" }
            lappend rows [json::write object status [json::write string $why] office [json::write string $label]]
            continue
        }
        if {[dict get $rank [dict get $r status]] > [dict get $rank $best]} { set best [dict get $r status] }
        lappend rows [icp::result $r]
    }
    return [json::write object \
        status [json::write string $best] \
        offices [json::write array {*}$rows]]
}

# The province's offices as code/label pairs, read from its procedure page.
proc icp::offices {province} {
    icp::province_page $province
    set list [icp::step offices {(function(){
        var s=document.getElementById("sede"); if(!s) return "";
        return [].slice.call(s.options).filter(function(o){return o.value!=="99"&&o.value!==""})
            .map(function(o){return o.value+"\t"+o.text.replace(/\s+/g," ").trim()}).join("\n");
    })()}]
    if {$list eq ""} { error "the province page lists no offices (select#sede)" }
    set pairs {}
    foreach line [split $list \n] { lappend pairs {*}[split $line \t] }
    return $pairs
}

proc icp::result {r} {
    return [json::write object \
        status [json::write string [dict get $r status]] \
        province [json::write string [dict get $r province]] \
        procedure [json::write object code [json::write string [dict get $r procCode]] name [json::write string [dict get $r procName]]] \
        office [json::write string [dict get $r office]] \
        page [json::write string [dict get $r page]] \
        answer [dict get $r answer] \
        html [expr {[dict get $r status] eq "none" ? "null" : [json::write string [dict get $r html]]}]]
}

# The entry page, then the chosen province's procedure page. Returns the
# province's name as the site lists it.
proc icp::province_page {province} {
    variable Base
    # The entry page sits behind an F5 check that clears itself within a few
    # seconds of loading (4 s was enough, 2026-12-10).
    #
    # A check succeeds with high probability, not always. The server sends its
    # certificate without the intermediate, so each fresh browser downloads
    # that intermediate itself, and now and then Chrome refuses the download
    # (AIA fetch error -301). The page then fails as untrusted
    # (ERR_CERT_AUTHORITY_INVALID) and nav raises "got no page": 4 runs in 20
    # on 2026-12-11/12, cause not found. Such a run says nothing about whether
    # an appointment is on offer; the next run usually succeeds.
    nav "$Base/icpplus/index.html" --wait 4
    icp::await {document.getElementById("form")?1:0} 12
    if {[dict get [state] terminal] ne ""} { error "wall: [dict get [state] terminal]" }
    set prov [icp::choose form $province 1]
    if {$prov eq "missing"} { error "the province selector is missing (select#form) on [icp::seen]" }
    if {$prov eq ""} { error "no province matches '$province'" }
    if {[string match ambiguous|* $prov]} { error "'$province' matches several provinces: [string range $prov 10 end]" }
    set provName [icp::step province-name {(function(){var s=document.getElementById("form");return s.options[s.selectedIndex].text.trim()})()}]
    dwell 1
    icp::press "#btnAceptar" Aceptar
    dwell 4
    return $provName
}

# One check: province, procedure, office ("any" for the site's "Cualquier
# oficina", else an office code or name fragment), applicant, Solicitar Cita.
proc icp::run {province procedure nie name nationality office} {
    set provName [icp::province_page $province]
    if {$office eq "any"} { set office 99 }
    set before [icp::step office-now {(function(){var s=document.getElementById("sede");return s?s.value:""})()}]
    if {$before ne $office} {
        # Choosing an office reloads the page with that office's procedures
        # (the site's cargaTramites), which arrive some seconds later.
        set off [icp::choose sede $office]
        if {$off eq "missing"} { error "the office selector is gone (select#sede)" }
        if {$off eq ""} { error "no office in $provName matches '$office'" }
        if {[string match ambiguous|* $off]} { error "'$office' matches several offices in $provName: [string range $off 10 end]" }
        dwell 4
    }
    set offName [icp::step office-name {(function(){var s=document.getElementById("sede");return s.options[s.selectedIndex].text.trim()})()}]
    set procJs [string map [list @W@ [icp::js $procedure]] {(function(){
        var norm=function(t){return t.normalize("NFD").replace(/[̀-ͯ]/g,"").toLowerCase().trim()};
        var w=norm(@W@), hits=[];
        [].slice.call(document.querySelectorAll("select[id^='tramiteGrupo']")).forEach(function(s){
            [].slice.call(s.options).forEach(function(o){
                if(o.value==="-1") return;
                if(o.value===@W@ || norm(o.text).indexOf(w)>=0) hits.push([s,o]);
            });
        });
        var exact=hits.filter(function(h){return h[1].value===@W@});
        if(exact.length) hits=exact;
        if(!hits.length) return "";
        if(hits.length>1) return "ambiguous|"+hits.map(function(h){return h[1].value+" "+h[1].text.trim()}).join("; ");
        hits[0][0].value=hits[0][1].value; hits[0][0].dispatchEvent(new Event("change",{bubbles:true}));
        return hits[0][1].value+"|"+hits[0][1].text.trim();
    })()}]
    set proc [icp::step procedure $procJs]
    if {$proc eq ""} { error "not_offered: no procedure at $offName matches '$procedure'" }
    if {[string match ambiguous|* $proc]} { error "'$procedure' matches several procedures in $provName: [string range $proc 10 end]" }
    lassign [split $proc |] procCode procName
    dwell 1
    icp::trap_alerts
    icp::press "#btnAceptar" Aceptar
    icp::await {document.getElementById("btnEntrar")?1:0} 12
    if {![string match *acInfo* [icp::here]]} { error "after choosing the procedure the site showed [icp::seen], not its information page" }
    icp::press "#btnEntrar" Entrar
    icp::await {document.getElementById("txtIdCitado")||/Proxy2/.test(location.pathname)?1:0} 12
    if {[string match */Proxy2/* [icp::here]]} {
        # Some offices take the applicant's identity from Cl@ve, the
        # state's electronic-identity sign-in, instead of this form.
        error "clave_required: $offName asks for a Cl@ve sign-in instead of the applicant form"
    }
    if {![string match *acEntrada* [icp::here]]} { error "Entrar led to [icp::seen], not the applicant form" }

    # The form's fields differ by procedure: some add a year of birth or
    # other documents. Fill the three this skill takes, and stop on any other
    # required field rather than submit a form the site will refuse.
    set extra [icp::step form-fields {(function(){
        var known={txtIdCitado:1,txtDesCitado:1,txtPaisNac:1};
        return [].slice.call(document.querySelectorAll("#citadoForm input[type=text],#citadoForm select"))
            .filter(function(e){return !known[e.id] && e.offsetParent!==null})
            .map(function(e){return e.id}).join(",");
    })()}]
    if {$extra ne ""} { error "the form for this procedure asks for fields this skill does not fill: $extra" }
    icp::step nie-field {(function(){var r=document.getElementById("rdbTipoDocNie");if(r)r.click();document.getElementById("txtIdCitado").focus();return 1})()}
    type $nie
    icp::step name-field {document.getElementById("txtDesCitado").focus()}
    type $name
    set hasCountry [icp::step country-field {document.getElementById("txtPaisNac")?1:0}]
    if {$hasCountry} {
        set c [icp::choose txtPaisNac $nationality 1]
        if {$c eq ""} { error "no nationality matches '$nationality'" }
        if {[string match ambiguous|* $c]} { error "'$nationality' matches several nationalities" }
    }
    dwell 1
    icp::trap_alerts
    icp::press "#btnEnviar" "the applicant form's Aceptar"
    icp::await {/acValidarEntrada/.test(location.pathname)&&(document.getElementById("btnEnviar")||/no hay citas disponibles/.test(document.body.innerText))?1:0} 12
    if {![string match *acValidarEntrada* [icp::here]]} {
        error "the site did not accept the applicant: [icp::alerts] [string range [icp::step text {document.body.innerText}] 0 300]"
    }

    # "Solicitar Cita". The page after it is the answer, except that this page
    # sometimes says there are no appointments itself, in place of the button.
    set answered [icp::step answered {!document.getElementById("btnEnviar")&&/no hay citas disponibles/.test(document.body.innerText)?1:0}]
    if {!$answered} {
        icp::trap_alerts
        icp::press "#btnEnviar" "Solicitar Cita"
        icp::await {!/acValidarEntrada/.test(location.pathname)&&document.querySelector("#btnSubmit,select,input\[type=radio\]")?1:0} 15
    }
    set page [icp::here]
    set answer [icp::step answer {(function(){
        var main=document.querySelector("#mainWindow, .mf-main--content, main")||document.body;
        var t=main.innerText.replace(/\n{3,}/g,"\n\n").trim();
        var lists=[].slice.call(document.querySelectorAll("select")).map(function(s){
            return {id:s.id||s.name, options:[].slice.call(s.options).filter(function(o){return o.value!==""}).map(function(o){return o.text.trim()})};
        });
        var radios=[].slice.call(document.querySelectorAll("input[type=radio]")).map(function(r){
            var l=r.id?document.querySelector("label[for='"+r.id+"']"):null;
            return (l?l.innerText:(r.parentElement?r.parentElement.innerText:r.value)).trim();
        });
        return JSON.stringify({text:t.slice(0,3000),lists:lists,radios:radios});
    })()}]
    set none [string match "*no hay citas disponibles*" $answer]
    if {!$answered && [string match *acValidarEntrada* $page]} {
        error "Solicitar Cita left the page where it was: [icp::alerts]"
    }
    # Only the "none" page has been seen (2026-12-10). A page carrying a
    # list or radio buttons is taken as the offer; any other page is "other",
    # reported with its text and markup for a person to read.
    if {$none} {
        set status none
    } elseif {[regexp {"options":\["|"radios":\["} $answer]} {
        set status offered
    } else {
        set status other
    }
    return [dict create status $status province $provName procCode $procCode procName $procName \
        office $offName page $page answer $answer html [expr {$none ? "" : [dump]}]]
}
