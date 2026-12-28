---
name: himalayas.app
description: "Remote jobs on himalayas.app by keyword, seniority, country or date, and a posting's full text when its page answers 403 or a Cloudflare check."
allowed-tools: Bash, Read
argument-hint: <a JSON search with maxPages, or a himalayas.app/companies/<company>/jobs/<slug> URL>
---

In Codex, run `../../bin/browser-serialiser` relative to this SKILL.md, using its absolute path.

# Himalayas remote jobs

Both actions read the site's documented JSON API (https://himalayas.app/docs/remote-jobs-api), signed out, through `browser-serialiser`. The posting pages themselves are not read.

## Prerequisites

None: no login and no config keys.

## Search jobs

```bash
browser-serialiser himalayas.app/pub-search-jobs '{"keywords":"head of ai","since":"2026-11-30","maxPages":5}'
```

The argument is a JSON object. An unknown key is refused. Keys:

- `keywords`: free text.
- `seniority`, `employment_type`, `company`: one value or a list. Seniority takes `Entry-level`, `Mid-level`, `Senior`, `Manager`, `Director`, `Executive`. Employment type takes `Full Time`, `Part Time`, `Contractor`, `Temporary`, `Intern`, `Volunteer`, `Other`. Company takes company slugs.
- `country`: one country, as an ISO code or a name.
- `timezone`: a UTC offset such as `-5` or `UTC+05:30`.
- `worldwide`, `exclude_worldwide`: `true` or `false`.
- `ai_training`: `hide` leaves out AI-training gig roles.
- `sort`: `relevant` (the site's default), `recent`, `salaryAsc`, `salaryDesc`, `nameAToZ`, `nameZToA`, `jobs`.
- `since` (`YYYY-MM-DD`): see below.
- `start`: the page to begin at, i.e. the `cursor` of an earlier call (default 1).
- `maxPages` (required): pages to read, 20 jobs each.

The site refuses a value it does not take with a 400 that names the parameter (`Invalid seniority`), and the run ends as a fault carrying those words.

`result` is `{query, pages, total, count, dropped_before_since, stopped_by, results}`. `total` is the site's count of matches. `stopped_by` is `end` (the site's last page was read), `since`, `maxPages`, or the error that stopped a later page. When reading stopped before the end, `hasMore` is true and `cursor` is the page to pass back as `start`. A job seen twice in one run is kept once: the site's pages can shift while they are read.

Each result carries:

- `job_id` and `url`: the posting's Himalayas address, which is the site's guid.
- `title`, `company`, `company_slug`.
- `location_restrictions[]`: countries the applicant must be in; empty means anywhere.
- `timezone_restrictions[]`: accepted UTC offsets.
- `seniority[]`, `employment_type`, `categories[]`.
- `salary`: `{min, max, currency, period}`, or null when the posting states none.
- `updated_date`: when the posting was last updated (the site's `pubDate`), `YYYY-MM-DD` UTC.
- `expiry_date`: the latest it stays listed. It can close earlier.
- `excerpt`.
- `description`: the full text, as Markdown.
- `application_link`: the posting's Himalayas page.

`updated_date` moves whenever a posting is updated, so the same `job_id` can turn up later under a newer date. No field in the record holds the date a posting was first listed.

`since` sets `sort` to `recent` (it cannot be combined with another sort). It drops rows whose `updated_date` is before it, and stops after the page whose last row is before it. The `recent` order is not `updated_date` order. It was seen to follow `expiry_date` (2026-12-08), and page 1 opened with one or two rows out of order. So a posting listed before `since` but updated after it can lie past the stop, and is then not returned.

## Read one posting

```bash
browser-serialiser himalayas.app/pub-parse-job https://himalayas.app/companies/<company>/jobs/<slug>
browser-serialiser himalayas.app/pub-parse-job <company>/<slug>
```

An open posting returns the same fields as a search result, plus `closed: false`. A closed posting returns only `{job_id, url, company_slug, closed: true, expiry_date}`: the site gives nothing more for one. A posting the site never listed is the `removed` fault.

## Cost

Each page and each posting is one navigation, paced by the serialiser. A page of 20 results with descriptions is about 125 KB of output, so redirect a multi-page search to a file and read it with `jq`.
