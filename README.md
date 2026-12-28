# magazines

[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE) [![Claude Code plugin](https://img.shields.io/badge/Claude_Code-plugin-d97757)](https://claude.com/claude-code)

Codex and Claude Code skills for unattended web work: read and act on your logged-in sites, return structured tables and source-cited dossiers, from a terminal, a server, or a schedule.

magazines is a plugin whose skills drive your own Chromium, with your own logged-in sessions, or talk to a site's API with your credentials. No password leaves your machine, because none is typed anywhere new. Your agent invokes a skill automatically when a request matches its description, so you rarely type the name.

## The moments it exists for

- A name in your inbox rings no bell. One request comes back with who they are: LinkedIn profile, mutual history, every claim cited to its source.
- qantas.com shows award seats one day at a time; the qantas skill sweeps a date range and returns point costs, taxes, and seat counts as one table.
- A page returns 403 to every fetch tool your AI has, and opens fine for you, because you are logged in and the tool is not.
- Research that used to be twenty open tabs (rail timetables, hotel prices, a supplier dashboard) comes back as a single brief.

## How the browser skills work

You sign in to a site once in your own Chromium browser, the ordinary way, then quit Chromium. The harness drives that same profile in headless mode, so a skill arrives at the site already logged in as you and never needs a site password. Chromium must be closed while a skill runs, because the harness holds the browser profile's lock for the duration. This is the operating model for every site skill: log in, close the browser, let the skill work.

## What's inside

- **Logged-in site access:** LinkedIn, Instagram, Facebook, Reddit, Airbnb, Otter, DeviantArt, GetYourGuide, and others.
- **Travel and award search:** Qantas Classic Rewards, RENFE, Interline cruises, IHG, Marriott, Premier Inn, Flightnetwork.
- **Slash commands (typed, `/magazines:<name>`):** `build-dossier` and `find-person` run the site skills and compile a source-cited brief; `knowledge-capture` turns recorded meetings into corrected, searchable transcripts in your own repo; `serpapi` runs Google Flights, Search, Maps, and Hotels lookups.

In Claude Code, skills are namespaced `magazines:<skill>` (e.g. `magazines:linkedin`) and Your agent invokes them automatically; the commands you type yourself, as `/magazines:<command>`.

## Install

In Codex, install from the marketplace and start a fresh session.

```sh
codex plugin marketplace add overseers-desk/overseers-desk
codex plugin add magazines@overseers-desk
```

Use the Codex `$` picker for site skills and workflows such as `find-person`. Review the plugin hooks with `/hooks` to enable the shell check for SerpApi. Hosted web requests are outside this check.

In Claude Code

```sh
claude plugin marketplace add overseers-desk/overseers-desk
claude plugin install magazines@overseers-desk
```

`claude plugin list` then shows it enabled. For development, load it from disk without installing; this reads the working tree live, so edits take effect without reinstalling:

```sh
claude --plugin-dir /path/to/magazines
```

## Prerequisites

- **Chromium.** The browser skills drive a real Chromium (or a Chrome-compatible browser) against your own profile. Install it from your OS package manager or from chromium.org. Sign in to the sites you want a skill to reach, then close Chromium before invoking one.
- **Credentials.** Site skills read `~/.config/magazines/config.ini` (or `$XDG_CONFIG_HOME/magazines/config.ini` when that is set). Copy the top-level `config.ini.example` there and fill in the keys each skill's SKILL.md lists under `Prerequisites`.
- **Tcl 9+.** The `browser-serialiser` harness and the browser skills' scripts run on `tclsh` 9 or newer; 8.x is not supported. macOS: `brew install tcl-tk`. Linux: install your distribution's Tcl 9 package.
- **Browser harness.** Browser-driving skills run under `browser-serialiser`, shipped in `bin/` and called by its installed path in Codex. It launches the user's logged-in Chromium against the real user-data-dir and locks it while running, so close your everyday Chromium before invoking a browser skill. macOS needs `flock` and `gtimeout`: `brew install util-linux coreutils` (Linux ships both).
- **Logged-in sessions.** Browser skills expect an existing signed-in Chromium session for the target site. If a fetch returns a sign-in page, the session has expired; log in and retry.

The serialised-browsing command documents the harness, its [policed command surface](COMMAND-SURFACE.md) (the contract a new browser skill is written against), and the `--dump`/`--pdf` render modes.

## License

[MIT](LICENSE).
