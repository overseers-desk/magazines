---
name: indeed.com
description: "Indeed jobs (es., uk., www. and other country sites) by keyword, place and date, and posting text, where curl gets 403 or a check page."
allowed-tools: Bash, Read
argument-hint: <a JSON search, or an https://<country>.indeed.com/viewjob?jk=<jk> URL>
---

In Codex, run `../../bin/browser-serialiser` relative to this SKILL.md, using its absolute path.

# Indeed jobs

Both actions run signed out through `browser-serialiser`, which drives Chromium. Each reads the JSON the page renders from: a search page's job-card model, a posting page's `viewJobClientSideModel`. Every country site renders the same model, with the labels in the site's language (tested on es, uk and www).

## Prerequisites

None: no login and no config keys.

## Search jobs

```bash
browser-serialiser indeed.com/pub-search-jobs '{"keywords":"head of ai","country":"es","location":"Madrid","posted":"week","since":"2026-11-30","maxPages":1}'
```

Signed out, Indeed serves only the first page of a search: a request for a later page lands on Indeed's sign-in page (observed 2026-12-07, es and www). A narrow search (a `location`, a `posted` window, `since`) gets the most from that one page of 15 jobs.

The argument is a JSON object. An unknown key is refused. Keys:

- `keywords`: free text.
- `country`: the country site, `www` (the US site, the default) or the two-letter label before indeed.com: `es`, `uk`, `au`, `de` ...
- `location`: a city, region or postcode, as the site's search box takes it.
- `posted`: Indeed's posted-within windows, `day`, `3days`, `week` or `2weeks`.
- `since` (`YYYY-MM-DD`): sorts by date, drops cards posted before it, and stops after a page carrying one.
- `workplace`: `remote` or `hybrid`, the options of the site's remote filter.
- `start`: the result offset to begin at, the `cursor` of an earlier call.
- `maxPages` (required): how many pages to read.

`result` is `{query, site, total, pages, count, dropped_before_since, stopped_by, results}`. `total` is the site's count of matches. `stopped_by` is `end` (the site's last page was read), `since`, `maxPages`, `sign-in` (Indeed sent the next page to its sign-in page), or the error that stopped a later page. When reading stopped before the end, `hasMore` is true and `cursor` is the offset to pass back as `start`. A run whose first page is past the first lands on the sign-in page and returns the `login_wall` fault.

Each result carries:

- `job_id` (Indeed's `jk`) and `url` (`/viewjob?jk=` on the country site).
- `title`, `company`, `location`.
- `posted`: as the site words it (`hace 3 días`, `30+ days ago`).
- `posted_date`: `YYYY-MM-DD`, from the card's publication timestamp, which is midnight US Central time (seen on es and www).
- `salary`: as shown (`De 45.000 € a 58.000 € al año`), or null.
- `workplace`: `remote`, `hybrid`, or null when the card names none.
- `in_query`: false for a card Indeed adds outside the query (a short list is padded with other jobs, sponsored ones among them, and the site's `total` leaves them out).
- `flags`: card badges, `sponsored`, `new`, `urgently hiring`, `easily apply`, `responsive employer`, `expired`.

With `since`, the date sort is close to `posted_date` order, not exact: a card one day older can sit before newer ones. Sponsored cards and cards outside the query do not stop the read.

## Read one posting

```bash
browser-serialiser indeed.com/pub-parse-job https://es.indeed.com/viewjob?jk=<jk>
browser-serialiser indeed.com/pub-parse-job <jk>        # the US site
```

`result` carries the card fields (`job_id`, `url`, `title`, `company`, `location`, `posted`, `salary`, `workplace`, `flags`) and:

- `salary_range`: `{min, max, currency, period}` where the site parsed the pay, else null.
- `job_type[]`: the contract or job type labels (`Contrato indefinido`, `Full-time`).
- `benefits[]`.
- `closed`: true when the page shows the posting as expired. An expired posting still renders its text.
- `apply`: `indeed` (Indeed's own apply), `employer` (the apply button goes to the employer's site), or null when the page shows no apply button, as on a closed posting.
- `apply_url`: for `employer`, the button's link, an Indeed `applystart` redirect to the employer's site. The action does not follow it.
- `employer_url`: the employer's own posting when the page links to it directly. No posting read so far did, so it is null.
- `description`: the full text as Markdown.

`posted_date` is null here: the posting page carries only the relative age. A job key Indeed no longer has answers HTTP 404, reported as the `removed` fault.

## Faults

If Indeed serves its Cloudflare check page ("Just a moment...") and it has not cleared within the skill's wait, or a page carries no job data, the run ends as a fault naming what the page was: an unopened page is never reported as an empty result.

## Cost

Each page and each posting is one navigation, paced by the serialiser.
