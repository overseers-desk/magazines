---
name: infojobs.net
description: "Spanish jobs on infojobs.net by keyword, province, remote work or date, and a posting's full text, when curl gets 'No podemos identificar tu navegador'."
allowed-tools: Bash, Read
argument-hint: <a JSON search with maxPages, or an infojobs.net/<city>/<slug>/of-i<code> URL>
---

In Codex, resolve `${CLAUDE_PLUGIN_ROOT}` two directories above this file. Run `bin/browser-serialiser` there by absolute path.

# InfoJobs (Spain) jobs

Both actions read infojobs.net signed out, through `browser-serialiser`. Each page the site serves carries its data inline (`window.__INITIAL_PROPS__`), and the actions read that, not the rendered cards.

## Prerequisites

None: no login and no config keys.

## Search jobs

```bash
browser-serialiser infojobs.net/pub-search-jobs '{"keywords":"inteligencia artificial","maxPages":3}'
browser-serialiser infojobs.net/pub-search-jobs '{"keywords":"inteligencia artificial","sort":"date","since":"2026-11-30","province":"madrid","teleworking":"remote","maxPages":5}'
```

The argument is a JSON object. An unknown key is refused, and so is a call without `maxPages`. Keys:

- `keywords`: free text, as typed in the site's search box. Empty lists every offer.
- `sort`: `date` (newest first) or `relevance`. Omitted, the site's own order applies, which is relevance.
- `since` (`YYYY-MM-DD`): drops cards published before that date and stops paging after the first page whose last card is older. It sets `sort` to `date` and refuses `relevance`.
- `province`: one value or a list. A value is the site's province slug or its numeric province id. The slugs are those the site uses in `/ofertas-trabajo/<slug>`: `madrid`, `barcelona`, `valencia-valencia`, `vizcaya-bizkaia`, `alicante-alacant`, `islas-baleares-illes-balears`, `a-coruna` and so on, for every Spanish province. A region outside Spain goes by its id (`343` London, `722` Lisboa).
- `teleworking`: one value or a list of `onsite`, `remote`, `hybrid`, `unspecified`. These are the site's work-mode filters (Presencial, Solo teletrabajo, Híbrido, Sin especificar).
- `start`: the page to begin at, i.e. the `cursor` of an earlier call (default 1).
- `maxPages` (required): pages to read, about 20 offers each.

The site echoes back the filters it applied. When it does not echo a requested province or teleworking value, the run ends as a fault, not as a list that ignores the filter.

`result` is `{query, total, pages, count, stopped_by, results}`. `total` is the site's count of matches for the search. `stopped_by` is `end` (the site's last page was read), `since`, `maxPages`, or the error that stopped a later page, whose rows read before it are kept. When reading stopped before the end, `hasMore` is true and `cursor` is the page to pass back as `start`.

A page carries 20 offers in order and up to two more that the site inserts at its top, out of date order; the site marks these `PROMOTED` (see `flags`). An inserted offer can turn up again at its own date, on the same page or a later one, marked `HIDDEN_PROMOTED` there. An offer seen twice in one run is kept once, as first seen; across a resume from `cursor` it can repeat, so key rows on `job_id`.

Each result carries:

- `job_id`: the offer code. `url`: `https://www.infojobs.net/<city>/<slug>/of-i<code>`.
- `title`, `company`.
- `city`: as the card names it.
- `province`: filled only when the search was filtered on exactly one province, since the card names the city alone. Otherwise null. `pub-parse-job` gives it.
- `posted_date`: the publication date, `YYYY-MM-DD` UTC.
- `salary`: as the card prints it, with plain spaces (`30.000 € - 36.000 € Bruto/año`, `Más de 28.000 €`), or null when the card shows none.
- `contract`, `workday`, `teleworking`: the site's own labels (`Contrato indefinido`, `Jornada completa`, `Híbrido`).
- `flags[]`: the site's own markers on the offer, as it writes them: `PROMOTED`, `HIDDEN_PROMOTED`, `BUMP`, `BUMP_WEEKLY`, `HIDDEN_PROFILE`, `MULTI_PROVINCE`. Empty for most offers.
- `description`: the posting's full description, as plain text without formatting. `pub-parse-job` gives it as Markdown, with the requirements and the rest of the posting.

## Read one posting

```bash
browser-serialiser infojobs.net/pub-parse-job https://www.infojobs.net/<city>/<slug>/of-i<code>
```

`result` is one record:

- The card fields: `job_id`, `url`, `title`, `company`, `city`, `province`, `posted_date`, `salary` (as the posting prints it, `40.000€ - 50.000€ Bruto/año`, or null where it prints "Salario no disponible"), `contract`, `workday`, `teleworking`.
- `company_url`: the employer's InfoJobs company page, as the posting links it. The link is read, never visited.
- `category`, `subcategory`, `level`, `vacancies`, `applicants`, `industry`, `contract_duration`, `working_hours`, `benefits[]`, `reference` (the employer's own reference).
- `requirements`: `{studies, experience, minimum, desired, languages[], skills[], resident_in}`.
- `description`: the full text, as Markdown.

A posting that no longer takes applications, and a code the site does not know, both redirect to the site's `offer-no-accesible` page, which shows the title and "Ya no se aceptan más candidaturas para esta oferta" and nothing else. Either ends as the `removed` fault, naming the title and that notice.

## When a page does not open

Where the site answers with its browser check page ("No podemos identificar tu navegador") in place of the page asked for, each action waits for it to clear. If it does not clear on the first page, the run ends as an `unrecognised` fault naming it, never as an empty list. On a later search page, the rows already read are returned with that error in `stopped_by` and a `cursor`. A later page the site answers with an error, or without its data, is handled the same way.

After a run of requests the site can instead ask "¿Eres humano o un robot?" ("we have detected unusual activity"). That page waits for a person's click, and while it is up every request from the same address gets it. It ends the run at once with a fault saying so (still the `unrecognised` shape, as the envelope has no shape for a block); stop rather than retry. Seen 2026-12-07 after 21 posting reads about 20 s apart; still up 10 minutes later. A wall the serialiser stops at (a 403, a login page, a 429 after its backoff) ends the run with no result.

## What a call costs

Every page is one navigation through the serialiser, about 4-6 s each. Runs on this site are then held apart by the pacing in `${CLAUDE_PLUGIN_ROOT}/skills/infojobs.net/metadata.tcl`. A 5-page search takes about half a minute of browsing plus that wait; a few hundred postings read one by one take hours. A search's cards already carry the full description, so read a posting only for its requirements, Markdown or province.
