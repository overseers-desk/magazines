---
name: facebook
description: "find posts in a group or across Facebook by keyword; search people, read profiles, extract hashtags and tagged people, dump reel comments, audit group-post activity."
argument-hint: <name, URL, or search terms>
---

In Codex, run `../../bin/browser-serialiser` relative to this SKILL.md, using its absolute path.

## Execution model

This workflow produces large DOM outputs (1-15MB per page). Spawn a **subagent** (Sonnet in Claude Code) to run it so the main conversation context is not consumed. Each script runs under the **serialised-browsing** harness: `browser-serialiser` loads the skill into a policed safe interpreter and drives the browser through the command surface (no raw CDP, anti-ban pacing enforced). Invoke by reference, `browser-serialiser facebook.com/<script> <args>`; the subagent need not paste scripts inline. See the serialised-browsing skill for the command surface.

Each script navigates to the relevant page, dumps the rendered DOM (or, for reel comments, harvests the page's own GraphQL responses), and emits its report in one step. A profile reference is a bare handle, a numeric id, or a full URL.

## Prerequisites

A logged-in Facebook session in the user-data-dir the serialiser targets.

Optional config, `[facebook.com] user_id`: the numeric account expected signed in. `browser-serialiser` names it in the `session missing` line it prints on exit 77, so a person reading a failed run knows which login to restore.

### No-session detection

When no one is logged in, Facebook embeds `"USER_ID":"0"` and `"ACCOUNT_ID":"0"` in the page config and serves a login wall (`id="login_form"`, `input name="email"`, `input name="pass"`, action `login/device-based/regular/login/`). The `"USER_ID":"0"` marker is the reliable one: it fires even on a public profile whose `<title>` still reads like a real page (e.g. `Mark Zuckerberg | Facebook`) behind the wall, where a title-only check would be fooled. When logged in, `USER_ID`/`ACCOUNT_ID` carry the real numeric account id.

The harness classifies a login/checkpoint redirect into a terminal `logged-out`/`checkpoint` state; the scripts also check the no-session markers in the dumped DOM, and a hit is a fault of shape `login_wall`, never a result. When a read comes back with `fault.shape` of `login_wall`, surface `fault.detail` to the user verbatim — do not retry blindly or report empty results.

Facebook may otherwise serve different DOM structures depending on the target profile's privacy settings and the session locale.

## Pacing and walls

The harness owns pacing+jitter on every wire-touching verb and the 429/login backoff, so a script cannot burst. A page settles for a few seconds before its rendered DOM is read. On a login/checkpoint redirect the run goes terminal at once; a script never retries a wall.

## 1-2. Search for people

```bash
browser-serialiser facebook.com/auth-parse-search SEARCH TERMS
browser-serialiser facebook.com/auth-parse-search --pages SEARCH TERMS
```

Pass terms as plain arguments (the script URL-encodes them and navigates to `/search/people/?q=...`, or `/search/pages/` with `--pages`). Outputs profile URLs (both vanity `/username` and numeric `/profile.php?id=`) with nearby visible text, read from the page's result region only. The people vertical lists no Page, so a business or trade name belongs in `--pages`. A query Facebook finds nothing for reports `No results` with the site's own notice; a page with neither rows nor the notice is an `unrecognised` fault.

### Search variants for hard-to-find people

Try in order if no results:

1. `Name City` — `Vikram Mazumder Mumbai`
2. `Name Company` — `Vikram Mazumder Google`
3. `Name Country` — `Vikram Mazumder India`
4. Alternative romanisations — for Indian names try Mazumdar/Mazumder/Majumder/Majumdar; for Chinese names try Lin/Lim/Lam etc.

## 3-4. Fetch and parse a profile

```bash
browser-serialiser facebook.com/auth-parse-profile HANDLE_OR_URL
```

Navigates to the profile (a bare handle resolves to `https://www.facebook.com/HANDLE`; a numeric id to `/profile.php?id=ID`; a Page slug carrying its id, `Name-ID` or `p/Name-ID`, to `/ID`: the hyphenated forms redirect out to meta.com and the harness ends a run that leaves the site, and `/people/Name/ID/about` renders an unavailable notice; a reference with no page behind it ("This page isn't available") is reported as a `removed` fault rather than as the signed-in shell) and extracts name, meta descriptions, JSON-LD Person data (if present), bio/intro lines, role/work mentions, location mentions, and visible text blocks.

For the declared contact and ownership detail, point the same script at the About tab: `https://www.facebook.com/HANDLE/about` (numeric: `/profile.php?id=ID&sk=about`). The tab's values are not rendered text; they sit in the page's data payload per sub-tab, so an About read reports an `About:` block: the Call button's number, the Bio, then the Contact info and Details sub-tabs (phone with its type, email, Messenger, address, rating), each fetched as its own navigation, and the remaining sub-tabs (Intro, Category, Links, Names on some pages) by URL, readable by passing that URL as the reference. A sub-tab that declares nothing reads `none declared`; an About page whose payload lacks the `profile_field_sections` key is an `unrecognised` fault, so a schema change shows as a fault and not as an empty contact block.

## 5. Parse recent posts

```bash
browser-serialiser facebook.com/auth-parse-posts HANDLE_OR_URL
```

Navigates to the profile and extracts per post: text content, hashtags, tagged/mentioned people and pages (with profile URLs), and shared-from source. Produces a summary of all hashtags and tagged entities across posts.

The script auto-detects the profile owner's ID to exclude self-references. To override:

```bash
browser-serialiser facebook.com/auth-parse-posts HANDLE_OR_URL --owner-id 100006232604720
```

How it works: each Facebook post carries a unique `__cft__[0]` token in all its links. The script uses `data-ad-preview="message"` markers to locate post boundaries, then associates hashtag and profile links via these tokens. Comments are excluded by limiting tag search to the header + content region.

## 6. Fetch a single reel / page post with rendered counts and commenters

A `https://www.facebook.com/reel/{ID}` URL renders an empty shell with no content. Use the page-post permalink form:

```bash
browser-serialiser facebook.com/auth-parse-reel https://www.facebook.com/PAGE_ID/posts/POST_ID
```

`POST_ID` for a recent reel can be found in the main profile dump (§3). Look for `"post_id":"NNNNNNNNN"` adjacent to the reel's `/reel/{ID}` URL — there is one such pair per recent reel embedded in the profile JSON.

Outputs page name, caption (from `<title>`), counts from both embedded JSON (`reaction_count`, `share_count`, sometimes `total_comment_count`) and the rendered engagement bar (reactions / comments / shares visible to the viewer), and the commenters whose names render in the DOM along with the comment body text adjacent to each name.

Limit: Facebook lazy-loads comments. A single render yields the first ~5-10 comments out of the full thread. The total count in the engagement bar is the true number; do not invent further commenters beyond what the parser extracts. For the full comment thread use §9.

## 7. Parse reels-tab view counts

```bash
browser-serialiser facebook.com/auth-parse-reels-tab HANDLE_OR_URL
```

Navigates to the profile's reels tab (`/HANDLE/reels`, or `/profile.php?id=ID&sk=reels_tab` for a numeric id) and extracts per visible reel card: reel URL and view count (e.g. `191K`). The render yields the first few cards before lazy-load — typical yield is 3 reels.

How it works: each reel card has an eye-icon SVG with a fixed path string (`M7.5 10a2.5...`); the view count is the first `<span>` after it. The reel ID is the closest `/reel/NNNNN` link occurring before that SVG.

## 8. Keyword search

```bash
browser-serialiser facebook.com/auth-keyword-search HANDLE_OR_URL keyword1 keyword2 ...
```

Navigates to the profile, then for each keyword shows the count and surrounding context — useful for checking whether a profile mentions specific companies, roles, locations, or topics without reading the entire DOM. The first argument is the profile reference; the rest are keywords.

## 9. Dump reel comments to Markdown

The reel viewer (`https://www.facebook.com/reel/{id}`) is an authenticated SPA that defers comment loading until the Comment button is clicked, and uses "Most relevant" sort by default. The reel-comments script drives the viewer: it navigates via `capture` (so the page's own GraphQL comment responses are buffered — the primary private-data path), clicks Comment, switches sort to an unfiltered view, scrolls and expands "N replies" / "See more" until the harvested set stops growing, harvests the GraphQL bodies for canonical comment text, and emits the parsed Markdown directly.

```bash
browser-serialiser facebook.com/auth-reel-comments-cdp https://www.facebook.com/reel/REEL_ID --max-rounds 200
```

`facebook.com/auth-parse-reel-comments URL` is the same end-to-end (it reuses the same driver and renderer); either reference produces the Markdown.

Output format is raw: `Author · age` followed by body lines for each top-level comment, with replies indented under their parent (prefixed with `↳`). No headers, no profile URLs, no comment IDs — designed for reading.

The number of comments returned matches what Facebook serves over its GraphQL endpoint. The viewer's header count (e.g. "630 comments") is often higher than what's actually returned because Facebook counts include spam-filtered/deleted/cross-universe-aggregated items that the API does not serve to a logged-in viewer.

## 10. Audit the group-post activity log

```bash
browser-serialiser facebook.com/auth-parse-activity <profile-id|activity-url> [--max-rounds N]
```

Navigates the profile's group-posts activity log (`/<id>/allactivity/?category_key=GROUPPOSTS`), scrolls to lazy-load entries until the on-page count stops growing (or `--max-rounds`, default 25), and lists each group post under its date-section header: time, group, privacy, and the post permalink. A bare numeric id builds the activity URL; a full activity-log URL is used as given.

The report keys on the `/groups/GID/permalink/PID` behind each row — the post's unique identity — so it separates a genuine repeat from a re-render (entries are deduped by GID+PID). Its **same-group check** flags any group that received more than one post, i.e. one GID across two different PIDs, listing each post's date and permalink; two rows are the same post only when they share a permalink. The same content sent to many different groups is cross-posting, not duplication, and shows as distinct GIDs.

Group names come from the activity-title JSON, present for plain "posted in <group>" entries; a link-share entry carries no group name beside its id, so it is shown by group id and its permalink identifies the group. Times are the log's own localized times; the full date is a per-section header each row inherits.

## 11. Find posts by keyword

```bash
browser-serialiser facebook.com/auth-search-posts --group <id|name|url> <terms...>
browser-serialiser facebook.com/auth-search-posts <terms...>
browser-serialiser facebook.com/auth-search-posts --group <id|name|url> --feed <terms...>
```

Three scopes. With `--group` and terms, searches inside that group. With terms alone, searches Facebook-wide. With `--group --feed`, browses the group's recent posts and filters them locally, which is the scope to reach for when a group's own search returns little. A group is named by numeric id, vanity name, or full URL. `--max-rounds N` bounds the scroll, default 25.

Each post is reported with its date, author, permalink, and full text, newest first. Terms are matched against the post text, all of them, case-insensitively.

Posts come from the page's own GraphQL responses, harvested via `capture`, not from the rendered DOM. The DOM is not a viable source here: a settled in-group search page rendered 10 post bodies while embedding post ids for only 5, so half of what was on screen could not be cited. The same page's GraphQL traffic carried 86 posts with id, author, timestamp and full text.

The harvest is wider than the query. Scrolling a results page makes Facebook fetch neighbouring posts too, so the report states both counts, matching and harvested. On a group feed the node shape varies, and a post whose record omits them is reported as `date unknown` / `unknown author` rather than dropped.

Facebook-wide search returns Page and profile posts as well as group posts, so those are cited under their owner rather than under a group.

## 13. Parse a photos tab into image URLs

```bash
browser-serialiser facebook.com/auth-parse-photos HANDLE_OR_URL
```

Navigates the profile's photos tab (`/HANDLE/photos`, or `/profile.php?id=ID&sk=photos` for a numeric id), dumps the rendered DOM, and reports the gallery's photo permalinks (`/photo/?fbid=<id>`) and the distinct CDN image URLs behind the tiles, each marked `content` or `profile`. Signed URLs keep their query string, without which they do not fetch, and they expire.

The parse ends at the URL. What an image SHOWS is the caller's to read: download the file and view it. A business card, a float or vehicle decal, a name tag, signage or an awards plaque in a small business's gallery routinely carries a legal name, an ABN or an address that appears nowhere in the page's text, which is the reason to come here at all. The harness's safe interpreter reaches no disk, so the skill cannot do that half.

A headless render yields the first screenful, typically a few dozen images, before lazy-load stops. Deduplication is on the URL path, since one image recurs at several render sizes.

The reference is passed through as given rather than normalised. A Page can answer on one handle and not another: `/alice.starheart/photos` returned the gallery while the same Page's vanity username returned the signed-in shell, whose title is the bare site name. That case is reported as not having landed on a photos tab, rather than as a gallery with no photos.

## 12. Report who the logged-in session is

Reads the `c_user` cookie, Facebook's own name for the signed-in account. No API call and no DOM dump, so it costs one navigation on a site whose pages run 1-15MB:

```bash
browser-serialiser facebook.com/whoami
```

Emits the canonical envelope. `result` is `{identity, name}`. `identity` is the numeric account id, the same number the page config carries as `USER_ID`; `name` is null by design, so the account is named from the caller's own records rather than from a page scrape that could name a bystander. A logged-out page, or one the harness classified `logged-out`/`checkpoint`, is a `fault` with the `login_wall` shape, never a result.

## DOM parsing notes

Facebook (as of 2026) uses randomised CSS class names (e.g. `x1lliihq x6ikm8r`), no semantic IDs, deeply nested div hierarchies, lazy loading, and pages of 1-15MB. The scripts extract `<title>`, `<meta>` tags, JSON-LD, and visible text via `>content<` pattern matching. Do not select by CSS class name — they change between sessions.
