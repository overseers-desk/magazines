---
name: reddit
description: "search Reddit, read a post with its comment tree, return whole discussions for a search, or list the logged-in account's saved items"
argument-hint: <search terms, a reddit post URL, or a request for saved items>
---

In Codex, resolve `${CLAUDE_PLUGIN_ROOT}` two directories above this file. Run `bin/browser-serialiser` there by absolute path.

## Why this skill exists

WebFetch hard-refuses reddit.com ("Claude Code is unable to fetch from www.reddit.com"), so the only path to Reddit content is the serialiser's browser. Reddit's rendered pages can be machine-translated into the account's language, which corrupts verbatim quote capture; its `.json` endpoints carry original-language text and parse cleanly, so every post and comment this skill prints comes from `.json`.

Not every `.json` endpoint is served. As of 2026-12-03 Reddit answers its listing endpoints (`search.json`, a subreddit's `hot.json`/`new.json`/`top.json`, `api/info`, `by_id`, `api/morechildren`) with a 403 page reading "You've been blocked by network security", even to the signed-in browser, while it serves a thread's `.json`, a comment's own `.json` and the account's `saved.json`. So the skill reads which posts a search or subreddit holds from Reddit's own page, as a browser shows it, and reads each post's text and comments from that post's `.json`.

## Execution model

Spawn a **subagent** (Sonnet in Claude Code) to run the workflow. A busy thread can be a few hundred KB. The search, discussion and saved paths (§1, §3, §4) run under the policed serialiser as `serialised-browsing` skills, invoked by reference (`browser-serialiser reddit.com/<script> …`); the serialiser owns the browser. §2 is a two-step path: it fetches one thread's `.json` with `browser-serialiser --dump` (the serialiser's one-shot render mode) and parses the file with `${CLAUDE_PLUGIN_ROOT}/skills/reddit.com/reddit.tcl`. Keep raw dumps out of the main session.

A Reddit search hit is always a **post** (submission, kind `t3`); there is no comment-level search. A post's `comments/<id>.json` endpoint returns the post body and the comment tree together, so "go to the post" and "go to the comments" are a single fetch. §3 searches and reads each hit in one browser session and is what you usually want for gathering discussions.

## Prerequisites

`[browser] user_agent` set in `$HOME/.config/magazines/config.ini` (the serialiser exits 78 without it). The user's Chromium profile signed in to Reddit: Reddit served a thread's `.json` to the signed-in profile and refused it (403) to a `curl` request carrying no cookies, and `old.reddit.com` sends every signed-out visitor to its login page. If a run stops as `refused` and quotes Reddit's block page, back off rather than retry; Reddit throttles bursts.

## 1. Search

```bash
browser-serialiser reddit.com/reddit-discussions \
  --query "SEARCH TERMS" [--subreddit SUB] \
  [--sort relevance|new|top|comments] [--time all|year|month|week|day] \
  --limit 10 --comments 0 --more 0
```

Prints, per hit: title, `r/subreddit`, `u/author`, score, comment count, date, the `www.reddit.com` permalink and the full selftext, with no comments. Each hit costs one `.json` read, paced, so ask for the hits you will look at. Take the permalink of a promising post into §2 or §3.

## 2. Read a post and its comments

Append `.json` to the post's `www.reddit.com` permalink:

```bash
browser-serialiser --dump -t 25 \
  "https://www.reddit.com/r/SUBREDDIT/comments/POST_ID/.json?limit=100&sort=top" \
  > /tmp/reddit-thread.html 2> /tmp/reddit-thread.err
```

Save stdout and stderr separately: `2>/dev/null > out` produces a zero-byte file on some shells. Parse:

```bash
tclsh ${CLAUDE_PLUGIN_ROOT}/skills/reddit.com/reddit.tcl thread /tmp/reddit-thread.html --limit 50
```

Prints the post header (title, subreddit, author, score, comment count, date, permalink), the full selftext, then the comment tree indented by depth, each comment carrying `u/author`, score, date, and body. `--limit` caps the number of comments emitted. Reddit collapses deep threads behind "load more" stubs, and this two-step path parses a single static `.json` page, so it shows only what that page carries (the top of the tree, the highest-signal part for quote gathering). To expand the stubs and pull the deeper replies, read the thread through §3 with `--url` and `--more`.

## 3. Return whole discussions for a search (one browser pass)

Searches, then fetches each result's discussion (post body plus comment tree) over a single CDP session, so it does not pay a browser cold-start per result. This is the usual entry point for quote-gathering.

```bash
browser-serialiser reddit.com/reddit-discussions \
  --query "SEARCH TERMS" [--subreddit SUB] \
  [--sort relevance|new|top|comments] [--time all|year|month|week|day] \
  [--limit 5] [--comments 15] [--more 3] [--page 100]
```

Subreddit listing instead of a search (omit `--query`, give `--subreddit`; `--sort` then takes `hot|new|top|rising`):

```bash
browser-serialiser reddit.com/reddit-discussions \
  --subreddit SUB --sort hot --limit 5 --comments 15
```

A single known thread (skip the search, read one post's discussion by URL, still through the serialiser so its stubs can be expanded):

```bash
browser-serialiser reddit.com/reddit-discussions \
  --url https://www.reddit.com/r/SUB/comments/POST_ID/ --comments 300 --more 12
```

`--limit` is the number of discussions returned: the script reads the post links off Reddit's search or subreddit page, scrolling it until it holds that many or stops growing, in the page's order. `--comments` caps comments printed per discussion. Each discussion prints the post header, full selftext, and the comment tree, the same format as §2. When a comment tree carries "load more comments" stubs, the script reads what they hide from the hidden comments' own `.json`: one read of the parent comment recovers a stub under a comment, and a stub under the post costs one read per hidden comment. `--more` caps those extra reads per discussion (default 3; `0` leaves the first page unexpanded), bounding the walk on very deep threads. `--page` is the comment count asked of each `.json` read (default 100), separate from `--comments`, the emit cap: raise `--comments` and add `--more` to pull a busy thread's deeper replies. The serialiser owns the browser session and paces every read; the script also asks a one-second dwell between reads.

## 4. List the logged-in account's saved items

The saved listing is private: Reddit returns it only to the account that owns it, so this needs the user's session cookie. It reads `saved.json` on the signed-in `www.reddit.com` origin through the serialiser, the same path §3 uses, and **the user must close their GUI Chromium first** (the user-data-dir lock, see CLAUDE.md), otherwise the session reads no cookies and Reddit answers `404`.

```bash
browser-serialiser reddit.com/reddit-saved --user NAME [--limit 25]
```

`--user` is the account whose saved list to read and must be the logged-in account; another user's saved list is unreachable. `--limit` is the number of items returned, newest first. The script walks Reddit's `after` cursor across pages internally (100 per fetch, a one-second dwell between pages), so the caller asks for a count and never handles a cursor. A saved list interleaves posts (`t3`) and comments (`t1`); both print, comments tagged `[comment]` and carrying the title of the post they sit under. A `404` here means not logged in, the wrong account, or the GUI browser is still holding the profile lock.

## Notes

- The parser strips the render's `<pre>`, unescapes the HTML-render layer and Reddit's own entity escaping, and parses the result as JSON. It also accepts a raw `.json` body if fetched some other way. The serialiser scripts fetch JSON directly through the `api` verb (a same-origin replay from the page), so there is no `<pre>` layer there; the shared `clean` still handles Reddit's entity escaping. A dump that holds a page instead of JSON is reported with that page's text.
- A saved listing mixes posts and comments, so it has its own `saved` mode (`reddit.tcl saved <dump>`).
- Author may read `[deleted]`; score may be hidden (shown as the number Reddit returns, often a low placeholder) on recent posts. These are Reddit states, not parse errors.

## What this skill does NOT do

- It does not post, vote, comment, or message. Read-only.
- It does not defeat rate limits. Pace requests; a few per minute, not a burst.
