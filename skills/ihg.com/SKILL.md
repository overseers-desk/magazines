---
name: ihg.com
description: "Anonymous hotel availability, pricing and search; plus logged-in IHG One Rewards member data (your own stays, bookings, points and reward activity) via login.tcl."
allowed-tools: Bash, Read
---

In Codex, run `../../bin/browser-serialiser` relative to this SKILL.md, using its absolute path.

# IHG Hotel Search

The anonymous capabilities below need no login (pure curl against the public
availability API). For the member's own account (stays, bookings, points), see
[Member account (logged in)](#member-account-logged-in).

## Capabilities

1. **Hotel discovery by destination** — given a place name, finds all nearby IHG hotels with distance. Pure curl, no browser. Tested and working.
2. **Hotel availability with pricing** — given hotel mnemonic codes, dates, and guest count, returns rate plans with prices. Pure curl. Tested and working.
3. **Price calendar** — given a hotel mnemonic and a date range, returns the lowest nightly rate for each night. Tested and working.
4. **Destination resolution** — resolves a place name to coordinates. May return 403 on some IPs. Tested, works on some machines.
5. **Hotel details (names, addresses, brand info)** — given one or more hotel mnemonics, returns hotel name, full GDS name, brand, address, and more. Pure curl. The `profiles/details` host (`apis.ihg.com/hotels/v1/...`) is Akamai-WAF'd and returns `Access Denied` from some IPs for every method and fieldset (observed blocked 2026-06 while the availability host kept working). When blocked, fall back to `browser-serialiser --dump` on the public `ihg.com/.../<mnemonic>/hoteldetail` page for the name/area.
6. **Room-type / suite availability and refundable-rate check** — given one mnemonic and a date, lists each room type with its live availability tonight and flags which rate plans are refundable. Single property only. Pure curl. Tested and working.

## Member account (logged in)

`login.tcl` signs in to IHG One Rewards and reads the member's own data, driven through `browser-serialiser` (the serialised-browsing skill). IHG ends the session when the browser closes, so each run logs in fresh; there is no token to cache, and crude (pure-Python login) is not viable here.

Credentials live in `~/.config/magazines/config.ini` under `[ihg.com]` (`username`, `password`; the username may be a member number, an email, or a username). The safe interpreter cannot read that file, so the credentials arrive as arguments. Substitute them in the shell with the reader from [`COMMAND-SURFACE.md`](../../COMMAND-SURFACE.md), which moves the password from the file to the argument list without it passing through the conversation:

```bash
ini() { python3 -c 'import configparser,os,pathlib,sys;p=pathlib.Path(os.environ.get("XDG_CONFIG_HOME") or pathlib.Path.home()/".config")/"magazines/config.ini";c=configparser.ConfigParser(interpolation=None);c.read(p);print(c.get(sys.argv[1],sys.argv[2],fallback=""))' "$1" "$2"; }
CRED=("$(ini ihg.com username)" "$(ini ihg.com password)")

browser-serialiser ihg.com/login "${CRED[@]}"            # account summary (name, tier, member #, points)
browser-serialiser ihg.com/login "${CRED[@]}" --stays    # + stays and points-activity JSON
browser-serialiser ihg.com/login --check                 # probe the sign-in form, do not submit
```

The reader disables ConfigParser interpolation, without which a literal `%` in the password raises `InterpolationSyntaxError` and silently yields an empty one. A key `ini` finds unset arrives as an empty argument, and the skill then stops before opening the site and names the `[ihg.com]` key it lacks; pass that to the user as the missing prerequisite.

The account summary emits the IHG One Rewards member number on its own `Member #:` line (parsed from the account-mgmt home page's "Member #" label), then the raw page-text dump that carries name, tier and points balance.

`--stays` returns two raw JSON blocks: `members/v2/profiles/me/stays` (every booking, ordered oldest-first: `confirmationNumber`, check-in/out dates, `hotelMnemonic`, `roomTypeCode`, `rateCode`, `stayId`) and `members/v1/profiles/me/activities` (the points ledger).

### How it works, and what it cannot get

- Sign-in is a SAP CDC (Gigya) widget inside an Angular app. Fill the *visible* widget inputs through the React native-value setter (CDP `Input.insertText` doubles the value in Gigya's password field, which fails login); submit with the policed `click` verb (a trusted CDP mouse click — a synthetic in-page `click()` does not fire Gigya's login). Click the Gigya form's own `input.gigya-input-submit`, not the header "Sign in" link (an `<a>` earlier in the DOM that only toggles a panel).
- The member APIs on `apis.ihg.com` require a bearer (`x-ihg-sso-token`) the app holds in memory plus its `x-cdc-api-key`; neither is reconstructable from storage. The skill captures them from the app's own first authenticated XHR, triggered by clicking a past stay's "View Hotel Bill", then replays the member endpoints with those headers.
- **Points & Cash vs points-only**: the activities ledger distinguishes them. A Points & Cash reward shows a `displayCategory: "Points and Cash Activity"` entry ("Points and Cash Points Purchased – N Night(s)", the points bought with the cash) alongside the `REWARD_NIGHTS_REDEMPTION` points redemption; a points-only reward shows only the redemption.
- **The cash amount is not in any member API.** The stays, folio and reservation endpoints return points and metadata only (folio comes back empty; reservation-detail paths 404). The cash figure lives solely in the booking-confirmation email (from `tx.ihg.com`), charged in USD — fields "Nightly cash amount" / "Total credit card charge". Use the courier skill for that.
- Pace logins. After several rapid sign-ins, Gigya begins returning a transient "We're sorry, something went wrong. Please contact Customer Care" (distinct from the credential-mismatch message); it clears after a few minutes.

## Brand codes

| Code | Brand |
|---|---|
| HICP | Crowne Plaza |
| HIEX | Holiday Inn Express |
| HOLI | Holiday Inn |
| HIRT | Holiday Inn Resort |
| ICON | InterContinental |
| INDG | Hotel Indigo |
| VXVX | voco |
| KIMN | Kimpton |
| RGNT | Regent |
| SIXS | Six Senses |
| EVEN | EVEN Hotels |
| STBR | Staybridge Suites |
| CNDW | Candlewood Suites |

## API details

All endpoints use these headers:
- `x-ihg-api-key: se9ym5iAzaW8pxfBjkmgbuGjJcr3Pj6Y` (static client-side key from IHG's JS bundle)
- `ihg-language: en-GB`
- `ihg-sessionid:` (any UUID)
- `ihg-transactionid:` (any UUID)
- `Origin: https://www.ihg.com`
- `Referer: https://www.ihg.com/`
- `Sec-Fetch-Mode: cors`
- `Sec-Fetch-Site: same-site`
- `User-Agent: $UA`, sent as `-A "$UA"`:

```bash
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/153.0.0.0 Safari/537.36'  # tested against apis.ihg.com on 2026-10-04
```

The Akamai edge denies a Chrome version that is too old (137 was refused and 139 accepted on that date) and any `HeadlessChrome` UA, with an `Access Denied` page in place of JSON.

The hotel details endpoints require `Sec-Fetch-Mode` and `Sec-Fetch-Site`. Including them on all calls is safe — they do not break the availability endpoint.

### Hotel discovery by geo-search

Use the same availability endpoint but with `geoLocation` instead of `hotelMnemonics`. These two modes are mutually exclusive — do not include both.

Endpoint: `POST https://apis.ihg.com/availability/v3/hotels/offers?fieldset=summary,summary.rateRanges`

Request body:
```json
{
  "geoLocation": [{"latitude": -28.017742, "longitude": 153.425732}],
  "radius": 50,
  "maxRadius": 200,
  "incrementRadiusBy": 50,
  "distanceUnit": "KM",
  "distanceType": "STRAIGHT_LINE",
  "startDate": "YYYY-MM-DD",
  "endDate": "YYYY-MM-DD",
  "products": [{
    "productCode": "SR",
    "startDate": "YYYY-MM-DD",
    "endDate": "YYYY-MM-DD",
    "quantity": 1,
    "guestCounts": [{"otaCode": "AQC10", "count": ADULTS}]
  }]
}
```

Critical: `geoLocation` must be an **array** of coordinate objects. A single object not in an array returns 400.

Get coordinates from the destinations API first. Response includes `hotels[].hotelMnemonic`, `hotels[].brandCode`, `hotels[].distance`, and pricing.

### Availability API (by mnemonic codes)

Endpoint: `POST https://apis.ihg.com/availability/v3/hotels/offers?fieldset=summary,summary.rateRanges`

Request body:
```json
{
  "hotelMnemonics": ["OOLSP", "SFPPB"],
  "startDate": "YYYY-MM-DD",
  "endDate": "YYYY-MM-DD",
  "products": [{
    "productCode": "SR",
    "startDate": "YYYY-MM-DD",
    "endDate": "YYYY-MM-DD",
    "quantity": 1,
    "guestCounts": [{"otaCode": "AQC10", "count": ADULTS}]
  }]
}
```

Response structure (key fields):
- `hotels[].hotelMnemonic` — hotel code
- `hotels[].brandCode` — see brand table above
- `hotels[].lowestCashOnlyCost.baseAmount` — lowest **average nightly** rate across the stay, not the stay total (a 6-night Hobart stay, 2026-10: 346.91 against a 2081.45 total); for one night the two coincide
- `hotels[].propertyCurrency` — e.g. "AUD"
- `hotels[].ratePlanDefinitions[].code` — rate plan code
- `hotels[].ratePlanDefinitions[].rateRange.low.baseAmount` / `.high.baseAmount` — average nightly range per rate plan, across room types
- `hotels[].ratePlanDefinitions[].providerDescription` — rate plan description

The stay total is `offers[].productUses[].rates.totalRate.amountAfterTax`, on the single-property `rateDetails` call below.

### Room-type / suite availability and refundable rate (single property)

Add `rateDetails` to the fieldset on the availability-by-mnemonic call: `fieldset=summary,rateDetails`. Single property only — including it on a `geoLocation` or multi-mnemonic request returns `INVALID_FIELDSET` ("ratedetails ... may not be requested on a multi property or radius search request"). So discover hotels with a geo/summary search first, then loop one mnemonic per `rateDetails` call.

It adds:
- `hotels[].productDefinitions[]` — every room type, with `inventoryTypeCode`, `inventoryTypeName` (e.g. "1 King Junior Suite"), `isPremium`, `isAvailable`. Detect a suite by `inventoryTypeName`/`description` matching `suite` (case-insensitive).
- `hotels[].rateDetails.offers[]` — each is a rate-plan × room-type combination. `offers[].productUses[].inventoryTypeCode` joins back to the room type; `offers[].productUses[].numberOfAvailableProducts` is the count bookable for the dates (this, not the catalogue, answers "is a suite available tonight"); `offers[].productUses[].rates.totalRate.amountAfterTax` is the price.
- Refundable vs prepaid: join `offers[].ratePlanCode` to `hotels[].ratePlanDefinitions[].code` and read `advanceBooking.isAdvancePurchase` — `false` is a flexible/refundable rate, `true` is non-refundable advance purchase. This flag is visible anonymously and is not membership-gated. The exact cancellation cutoff (e.g. by 23:59 day of arrival) is not in this response; it lives in the WAF-blocked `profiles/details?fieldset=policies`.

The availability host also returns brand codes beyond the table above for newer/lifestyle brands (e.g. `STAY` Staybridge Suites, `KIKI` Kimpton, `SIXS` Six Senses, `SPND` Noted Collection); resolve an unknown code to a name via the hotel page.

### Hotel details (batch)

Endpoint: `POST https://apis.ihg.com/hotels/v1/profiles/details?fieldset=profile,brandInfo`

Request body — a JSON array of mnemonic strings:
```json
["OOLSP", "SFPPB"]
```

Response structure (array of objects):
- `[].hotelCode` — hotel mnemonic (e.g. `"OOLSP"`)
- `[].profile.name` — short hotel name (e.g. `"Surfers Paradise"`)
- `[].profile.gdsName` — full name with brand (e.g. `"CROWNE PLAZA SURFERS PARADISE by IHG"`)
- `[].brandInfo.brandName` — brand name (e.g. `"Crowne Plaza"`)
- `[].brandInfo.brandCode` — brand code (e.g. `"HICP"`)

Additional fieldset values available: `address`, `contact`, `reviews`, `facilities`, `location`, `transportation`, `media`, `roomTypes`, `policies`, `parking`, `renovationAlerts`, `tax`, `badges`. Add to the `fieldset` query parameter as needed (comma-separated).

### Price calendar

Use the availability API called once per night across a date range. For each night, set `startDate` to that night and `endDate` to the next day. Read `hotels[0].lowestCashOnlyCost.baseAmount` from each response.

The dedicated calendar endpoint (`/v3/calendar`) exists but is WAF-protected. The per-night approach takes ~1 second per call, so a 30-day calendar completes in ~30 seconds.

### Destinations API (curl, may be IP-restricted)

Endpoint: `GET https://apis.ihg.com/locations/v1/destinations?ihg-language=en-GB&destination=ENCODED_DESTINATION&chainCode=6c`

Returns `[{"latitude":..., "longitude":..., "clarifiedLocation":...}]`.

If this returns 403, coordinates can be obtained from any geocoding service or looked up manually.

## Fallback

If the curl-based API becomes WAF-protected, fall back to `browser-serialiser --dump`.

## Typical workflow

1. User asks about IHG hotels in a destination with dates.
2. Resolve destination to coordinates via the destinations API.
3. Call the availability API with `geoLocation` to discover all nearby hotels.
4. Call the hotel details batch endpoint with the returned mnemonics to get hotel names.
5. Join results by mnemonic code. Present with hotel names, brand, prices, and distance.
6. For price calendar queries, call the availability API once per night per hotel.
