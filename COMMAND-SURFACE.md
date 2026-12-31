# Serialised browsing: the policed command surface

A browser skill runs inside a per-run **safe interpreter** that exposes only the
verbs below. The skill never opens a socket, file, subprocess, or raw CDP
channel: each verb runs back in the harness (the master interpreter), which
drives the real browser through the `cdp` module (vendored at `lib/cdp-1.1.tm`) and enforces
anti-ban web behaviour. The harness is `bin/browser-serialiser` (standalone) and,
later, the overseer (delegated); both share `lib/serialiser-harness.tcl`,
so this contract is identical in both hosts.

A skill for a site that needs a real browser is written against this contract. A
skill for a site that a plain HTTP request serves fetches it directly and does not
use the serialiser.

## Skill reference and resolution

A skill is named by a **reference** relative to the `skills/` directory, without
the `.tcl` suffix:

    instagram.com/auth-fetch-recent-posts   ->   skills/instagram.com/auth-fetch-recent-posts.tcl

The reference must stay inside `skills/` (a `..` or absolute reference is
refused). Invoke standalone with:

    browser-serialiser <skill-ref> [skill args...]
    browser-serialiser instagram.com/auth-fetch-recent-posts posts <handle> --limit 3

## Entry convention

The harness sources the skill file into the safe interp and then calls one proc:

    proc serialiser_run {skillArgs} { ... }

`skillArgs` is the list of arguments after the skill reference. The proc drives
the verbs and calls `emit` exactly once with the result string; the harness
prints what was emitted. A skill file may also keep a legacy `main` for direct
`tclsh` use; the harness ignores everything but `serialiser_run`.

A skill may `source` its sibling files in the same skill directory, the files in
its own `lib/`, and anything in the shared `lib` at the root, and nothing else:
the safe interp's access path is exactly those directories, each named in its
own right. A `..` hop between them is refused, so a file in a skill's `lib/`
sources its neighbours there rather than reaching back into the skill
directory. This preserves single-source-of-truth for shared components: helpers that several of a skill's
actions draw on live in that skill's `lib/`, as the Instagram feed-and-parse
helpers do.

## Credentials: config.ini reaches a skill as arguments

`$HOME/.config/magazines/config.ini` sits outside the safe interp's access
path, so a skill takes every credential as a `skillArgs` element and the
caller supplies it. This shell function is the reader:

    ini() { python3 -c 'import configparser,os,pathlib,sys;p=pathlib.Path(os.environ.get("XDG_CONFIG_HOME") or pathlib.Path.home()/".config")/"magazines/config.ini";c=configparser.ConfigParser(interpolation=None);c.read(p);print(c.get(sys.argv[1],sys.argv[2],fallback=""))' "$1" "$2"; }

Substitute its output straight into the command:

    browser-serialiser qantas.com/login "$(ini qantas.com member_id)" "$(ini qantas.com last_name)" "$(ini qantas.com pin)"

The substitution runs in the shell, so a secret travels from the file to the
process argument list without an agent reading it. An agent that opens
`config.ini` instead, or prints a value and retypes it, copies the credential
into the conversation and out to the model provider, where the file's own
permissions no longer protect it. Absent key or absent section yields the
empty string, which a skill reports as a missing prerequisite. A skill taking
a password or PIN this way carries the line `# serialiser: secret-args`, so the
diagnostics log, which any local user can read, records only how many
arguments it got.

Two properties of the reader carry weight. `interpolation=None` keeps a literal
`%` in a password from raising `InterpolationSyntaxError` and silently yielding
an empty value. Python's `configparser` accepts the key syntax this file uses;
`git config -f` does not, since git rejects `_` in a key name and fails the
whole file on the first one it meets.

## The two enforcement planes

- **Plane 1, capability.** `::safe::interpCreate` (Tcl Safe Base) hides
  `open`, `exec`, `socket`, `file` mutation, and raw CDP. A skill that tries them
  gets `invalid command name` / `permission denied`. The only host reach is the
  verbs.
- **Plane 2, web behaviour.** The harness owns pacing and jitter on the
  wire-touching verbs, enforces view-before-fetch for declared private
  endpoints, bounds response and paging size, and stops the run at a wall
  (see Wall handling), as a terminal state the skill reads via `state` but
  cannot retry past.

## Why the sandbox holds with no overseer present

Both planes are enforced by `bin/browser-serialiser` standalone, on a developer's own machine, where nothing external requires them. They are kept on anyway because the same harness runs in a second host: the **overseer**, a desktop application in a separate project (its `docs/overseer.md`) that owns the one shared logged-in Chromium profile and runs these skills in-process against it. There a skill is untrusted code the overseer must police: it sources the same `serialiser-harness.tcl` into a per-run safe interp and relays CDP through the same policed verbs. A skill that only worked by reaching outside the planes (its own socket, file, raw CDP) would run standalone but break under the overseer. Enforcing the sandbox in the standalone path is what keeps every skill runnable in both hosts.

The overseer is a **compatibility target, not a runtime requirement**. The standalone path is self-contained: OT skills run with `browser-serialiser` alone and need no overseer installed. When an overseer is present `browser-serialiser` delegates to it (so the run serialises with the overseer's own work, §SKILL.md); when it is absent the standalone path launches its own Chromium. A host whose CDP client reaches the browser through a relay sets `veto::Endpoint` to the browser's own DevTools address, or `veto` raises for want of a browser to hold. Stay within the verb surface and a skill satisfies both without knowing which host it is in.

## The verbs

Signatures (one line each). Verbs that touch the wire are paced+jittered by the
harness; a skill does not (and cannot) pace itself with `after`. Request a pause
with `dwell` instead.

| Verb | Signature | Returns | Notes |
|------|-----------|---------|-------|
| `nav` | `nav <url> ?--wait seconds? ?--expect-login?` | landing URL | Navigate and settle. Paced. Records the landing for view-before-fetch; classifies a login/checkpoint redirect into a terminal state. `--expect-login` suppresses that classification for this one navigation, for a login skill that deliberately lands on the sign-in page (its title/URL would otherwise read as a logged-out wall); later navigations are still classified, so a failed login bouncing back to sign-in still walls. |
| `dump` | `dump` | outerHTML string | The current page's rendered DOM. |
| `eval` | `eval <jsExpr>` | JS value | `Runtime.evaluate` in the page (returnByValue, awaitPromise). General by design: it runs in the page, not the host; any fetch the JS triggers is policed on the wire. Raises `JS exception: ...` on a page-side error. |
| `api` | `api <path> ?--params str? ?--site host? ?--headers {k v ...}?` | raw body string | A **declared** private fetch replayed from the page context (cookies + CSRF included). Allowed only when the last `nav` covered a page matching the site's view-before-fetch entry. Paced, size-bounded; a 429 backs off (capped) then goes terminal `rate-limited`; a 401 goes terminal `logged-out`; a 403 goes terminal `refused`, and the error it raises carries the status, the path and the start of the page's text. |
| `capture` | `capture <navUrl> ?--seconds N? ?--match glob?` | list of `{url status body}` | The **primary** private-data path: navigate (paced), let the page issue its own API calls, harvest matching response bodies from the CDP network cache. View-before-fetch is intrinsic. |
| `harvest` | `harvest ?--match glob?` | list of `{url status body}` | Collect matching bodies already buffered by a prior `capture`, without navigating again. |
| `download` | `download <url> <name>` | local path | Save a file the site hands out by a signed link. The harness fetches it, outside the page, into `$XDG_DATA_HOME/magazines/<site>/<name>` (default `~/.local/share`), mode 0600, in place of an earlier one. Whoever holds such a link holds the file, so a skill passes the link here and emits the path. https only, from a host the harness declares for the site (`serialiser::DownloadHosts`). Raises unless the whole file arrived. |
| `veto` | `veto <urlGlob>` | live veto list | Declare a URL the browser must never request (a mutation guard, e.g. mark-as-seen), to the end of the run. Declared before the run's first `nav`; the page the run was handed is left. It holds for all the page opens or starts, its frames, workers and new tabs included, for form posts, redirects and navigations, and for the skill's own `nav` and `api`. Pages load without the site's service worker meanwhile, as on a forced reload. Outside it are a WebSocket message and a page the site has Chromium load ahead of time (speculation rules). Raises when it comes after a `nav` or the browser does not confirm it, so past the call the guard is armed; a browser that lets go of it later ends the run as a fault. The run's page and the tabs it opened are left blank at the end, and the browser is held a few seconds more, which the next run waits out. The glob takes `*` and `?` only, and matches the whole URL. |
| `type` | `type <text>` | "" | Insert text into the focused element (`Input.insertText`). Paced. |
| `click` | `click <cssSelector>` | 1 or 0 | Click the first matching element in-page. Paced. |
| `key` | `key <keyname>` | "" | Dispatch a trusted key press to the focused element (`Input.dispatchKeyEvent`). Needed where a rich-text editor ignores a synthetic event, e.g. a send-on-Enter message composer with no Send button. Known keys: `Enter`, `Backspace`. Paced. |
| `state` | `state` | dict | The harness's view of the run: `terminal` (""/`rate-limited`/`logged-out`/`checkpoint`/`refused`/`off-site`), `lastNav`, `pages`. `off-site` arises where a hosting overseer confined the run to its granted site and a landing fell outside it. A skill reads `terminal` to stop gracefully. |
| `emit` | `emit <result>` | "" | The skill's single output. The harness returns it as the run result. |
| `dwell` | `dwell <seconds>` | "" | A deliberate human-ish pause the skill may request (reading time between views, or while a scroll or keystroke makes the page fetch). The harness owns timing, and parks the responses that arrive during the pause for `harvest`. |
| `log` | `log <message>` | "" | A diagnostic line to the hosting process's stderr, the only channel besides `emit`; standalone that is the caller's terminal, delegated it is the overseer's. |

`capture`/`harvest` are one verb pair and `dwell`/`log` are documented together,
so the surface reads as: `nav`, `dump`, `eval`, `api`, `capture`(+`harvest`),
`download`, `veto`, `type`, `click`, `key`, `state`, `emit`, `dwell`(+`log`).

`nav`, `capture`, `eval`, `type`, `click` and `key` raise when the browser refuses the command they send, so a navigation or input that never happened ends the run as a fault rather than reading as done. `nav` raises too when the site answers with nothing to show, a 204 or a file, which leaves the browser on the page it was on. `eval` makes one exception: Chrome's "Execution context was destroyed", which can follow a script that navigated and so did its work, returns "".

`capture` is the only verb that turns the CDP Network domain on, and `harvest`
reads the buffer that `capture` filled. A skill that reaches a page with `nav`,
drives it with `click`/`type`/`eval`, and then calls `harvest` collects nothing,
however long it dwells: nothing was listening while the page fetched. To observe
traffic a page issues in response to in-page action, enter the page through
`capture` (`--match "__none__"` when the arming, not the bodies, is the point),
act, `dwell` while the page fetches, then `harvest` the matches.

## Wall handling

A wall ends the run, because repeating a request a site has refused is how an
account gets banned. Only a 429 is retried, with backoff, before the run ends.
`logged-out` and `checkpoint` name a cause, so the harness uses them only where
the site gave that cause, by a redirect or a 401; a 403 gives none and ends as
`refused`:

- **429** on an `api` fetch → exponential backoff (from 4s, doubling, capped at
  60s, up to 4 tries) → terminal `rate-limited`.
- A redirect to a **login** page on `nav`/`capture`, or a **401** on `api` →
  terminal `logged-out`.
- A redirect to a **checkpoint** page on `nav`/`capture` → terminal
  `checkpoint`.
- **403** on `api` → terminal `refused`. The status alone does not say why: a
  session the site no longer accepts, a block on this browser, and an endpoint
  this account may not read all answer this way. The stop carries the page's own
  words, in the error `api` raises to the skill and in the message the run ends
  with, so a reader who knows the site can tell which cause it was.

On a terminal state the run ends, anything the skill emitted is dropped, and the
skill's `state` shows the reason.
`browser-serialiser` exits 77 on `logged-out` or `checkpoint`, so a caller can
stop on a missing session alone (`SESSION-CONTRACT.md`), and 66 on every other
wall. The harness's 429 backoff is the only retry: a skill that catches a
wall's error ends its run rather than sending the request again.

## Diagnostics log (standalone)

The standalone host appends one tab-separated line per event to
`/var/local/log/browser-serialiser/skill.log` (override `BROWSER_SERIALISER_LOG_DIR`;
best-effort, so an unwritable directory disables it rather than failing the run):
`timestamp<TAB>pid<TAB>tag<TAB>data`, with tags `run` / `nav` / `capture` / `api`
/ `download` / `veto` / `backoff` / `terminal` / `sweep` / `end`. Each wire-touching line carries its jittered pace
(`pace=Nms`); `nav`/`capture` carry the requested and landing URLs (query stripped);
`api` carries status and path; `terminal` carries the wall state and where it landed.
This is host-side, not a skill capability: the harness writes it from the trusted
interp, so the sandbox is untouched. It is the standalone counterpart of the
overseer's own `/log` sink, letting a ban post-mortem read the cadence and the wall
from the harness's record rather than reconstructing it from the browser History DB.
## Tray icon (standalone)

While a standalone run's process lives, it shows a system-tray icon (Tk 9's
`tk systray`; menu-bar item on macOS): an amber ring while queued for the
profile lock or pacing the inter-run gap, a teal disc while the browser is
driven, with the skill and its current query-stripped page in the tooltip.
Presence answers "is an agent on the shared profile right now"; absence means
idle, and each queued run shows its own icon, so the tray shows the queue. A
run that dies on a login wall fires a desktop notification naming the site to
log in to, since its icon vanishes with the process; the notification fires on
the overseer-delegated path too (a login wall needs the user's hand whichever
host hit it), while the icon itself stays standalone-only, the overseer being
the status surface when it runs the job. Host machinery like the diagnostics
log (`lib/serialiser-tray.tcl`), not a skill capability: nothing is added to
the verb surface. It needs Tcl/Tk 9 and a display; the harness's sh trampoline
header picks `tclsh9.0` where installed, and on a Tcl 8.6-only or headless
machine no icon or notification appears and nothing else changes.

## Site metadata

A site's folder states what a host has to know about the website in
`skills/<site>/metadata.tcl`. The file is data: comment lines aside, it is a list
of key and value pairs, which the harness reads and never runs. It has one key:

    pacing {secs 35 jitter 30}

`pacing` is the wait a host keeps after a run on the site before it launches
there again: `secs` seconds plus a random draw of up to `jitter` more, so the
cadence is irregular. A site without the file, or without the key, is spaced by
the host's own default. An entry is added on an observed problem, and the
file's comments carry the dated evidence.

A host reads it through the harness, as `serialiser::sitePacing <host>` after
`serialiser::setRoot`. `<host>` is a skill ref's first component or a URL's
hostname, which reaches its folder by dropping leading labels. The answer is
`{site <folder> secs N jitter M}`, or empty where the site declares none; a
file that does not parse raises. The file is read at each call. It is the only
home of a site's pacing: a host holds its default and no site's entry.

## Cross-run spacing (standalone)

The `/tmp/chromium.lock` gives mutual exclusion (one browser on the profile at a
time; a second run queues up to 600 s for its turn, and `browser-serialiser
--holder` names the run it waits behind) but no pacing, so back-to-back
runs would otherwise fire with no gap between them. The standalone host enforces a
minimum gap between successive runs: `lock_release` stamps the release time in
`/tmp/chromium.lastrun`, and the next `lock_acquire`, once it holds the lock, sleeps
just the remainder needed to reach `BROWSER_SERIALISER_MIN_GAP_SECS` (default 30, `0`
disables) before returning. The wait is held under the lock, so it paces the combined
rate of several concurrent sessions: they all serialise through the one lock, so a gap
held there throttles the lot. It is paid only when the previous run was recent, so an
interactive fetch after a long idle waits nothing.

A site whose folder declares a pacing (Site metadata, above) is held for longer.
`lock_release` stamps that site in `/tmp/chromium.sitehold` for its `secs` plus a
random draw up to its `jitter`, and the next run on the site waits out whichever
ends later, the gap or the hold. A `--dump` or `--pdf` of a URL on the site keeps
the same hold. Other sites are not held by it.

The gap is the standalone counterpart
of the overseer's cross-job rate budget, for the path outside the overseer's view;
under the overseer `browser-serialiser` delegates and takes neither this lock nor this gap.
It is a spacing floor, not a volume cap: it stretches a rapid campaign into a paced
crawl but does not bound the total a determined caller pulls.

## View-before-fetch

`api` is the **declared exception** to capture-based private-data access: a
private endpoint may be replayed only after a covering page was viewed. The
harness consults a per-site table (in `serialiser-harness.tcl`,
`serialiser::ViewBeforeFetch`) keyed by host suffix: each entry pairs an endpoint
glob with the navigation glob that must have preceded it. An undeclared endpoint,
or one without its covering `nav`, is refused. A browser skill that needs a new private
endpoint adds it to that table; the default path for private data is
`capture`+scroll, where view-before-fetch is intrinsic.

## Studying a site

The contract above says what a finished skill is. Finding out what to write is its own phase, and it runs cheapest first:

1. **Browserless.** curl the endpoint and read the status; capture the real headers with net-log; read the client JS bundle for parameter formats rather than guessing. The diagnosis methodology CLAUDE.md points to carries the procedure and its discipline.
2. **`browser-serialiser --dump <url>`** for the rendered DOM of a page that needs a browser but no login or interaction.
3. **A scratch skill** for a logged-in page or in-page action: a throwaway `.tcl` under `skills/<domain>/`, run by reference like any skill, deleted when the real one lands. Its instruments are `eval` (arbitrary JS in the page), `capture`/`harvest` (the site's own API traffic; the arming note below the verb table applies), `dump`, and `log`. This is the sandbox's counterpart of a DevTools console and network tab.

The edit-run loop holds under either host. A run handed to an overseer executes the skill file this serialiser resolved, so the file being edited is the file that runs. What changes when delegated is diagnostics: the reply is the result envelope alone, `log` lines stay with the hosting process, and a run with no frame for ~90 s is failed as hung. An author who wants `log` lines on the terminal runs while no overseer is up.

## Writing a skill: shape

```tcl
proc serialiser_run {skillArgs} {
    # parse skillArgs ...
    nav "https://example.com/" --wait 3
    if {[dict get [state] terminal] ne ""} return   ;# a wall: the harness reports it
    nav "https://example.com/profile/$handle/" --wait 4   ;# covering view
    set body [api "/api/v1/feed/" --params "count=12" --headers {X-App-Id 123}]
    # ... parse $body with pure-Tcl helpers sourced from the skill's own dir ...
    emit [envelope_ok [dict create result $rendered]]
}
```

The `return` at a wall is what matters: it keeps the skill from going on past it.
Nothing emitted there reaches the caller, who gets the wall's exit code and the
harness's line on stderr, so a SKILL.md names those as what a signed-out run looks
like, never a message of the skill's own.

## Headers the verb does not add for you

The `--headers` in that example is not decoration. `api` sends only
`X-Requested-With` and `X-CSRFToken`; a site that authenticates its `/api/v1`
calls by an app id (Instagram's `X-IG-App-ID`, for one) rejects a request that
omits it, and the rejection names something else, a 400 reading `useragent
mismatch` rather than "missing header", so the omission surfaces far from its
cause. Carry every header the site's own page sends on that endpoint. Unlike the
view-before-fetch table, which is central, this is per call, so it is the line a
port silently drops.

## What a skill emits

A skill emits the canonical envelope and nothing else:

    {"result": ..., "identity": ..., "cursor": ..., "hasMore": ..., "fault": ...}

`result` carries whatever the action found, in whatever shape suits it. A
document a person reads, a YAML record a caller writes to a file, a list of
rows: each is a value inside `result`, not a substitute for the envelope. The
reason is that a caller has to tell a result from a fault without reading prose,
which is the distinction the session contract exists to protect. `identity`
names the account the page was rendered for, per `SESSION-CONTRACT.md` §4.

`envelope_ok` and `envelope_fault` build it. A skill loads nothing to build its
reply: the harness reads `lib/envelope.tcl` into each skill's interpreter before
sourcing the skill, in the same place it injects the verbs, so every host that
sources the harness gets it. A skill with a direct-tclsh path sources that same
file itself, behind a guard that skips it when a host has already defined them.

The harness is `serialiser-harness.tcl` and the files beside it, `envelope.tcl`
among them. A host that stages a lib directory by copying named files gets a
harness that loads and then fails inside a run, so stage the directory rather
than a list of names.

A type-B primitive (one the overseer runs and persists) carries a further
contract the harness does not enforce: the envelope it emits is the one the BI
server's `persistB` validates. That envelope's shape is owned by the consuming
repo, not here; a primitive that emits a free-form result is rejected at
persist, not at run.
