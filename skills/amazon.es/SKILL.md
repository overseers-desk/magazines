---
name: amazon.es
description: "Amazon.es prices, ratings, review counts and delivery dates by keyword or ASIN, when curl, WebFetch or the Chrome extension cannot open amazon.es."
allowed-tools: Bash, Read
argument-hint: <a JSON search with maxPages, or an ASIN or amazon.es product URL>
---

In Codex, run `../../bin/browser-serialiser` relative to this SKILL.md, using its absolute path.

# Amazon.es products

Both actions read www.amazon.es signed out, through `browser-serialiser`. Each reads the rendered page by Amazon's own element handles (`data-cy`, `data-component-type`, element ids, `data-csa-c-*` attributes), not by its Spanish wording. Shown text (a delivery line, an availability line) is passed through as the site words it.

**Delivery dates are for one address.** Amazon prices delivery for the location the browser profile has set, which each result names in `deliver_to` as the page words it. Another address can get other dates.

## Prerequisites

None: no login and no config keys.

## Search products

```bash
browser-serialiser amazon.es/pub-search '{"keywords":"transmisor bluetooth rca","maxPages":1}'
```

The argument is a JSON object. An unknown key is refused. Keys:

- `keywords` (required): free text, as the site's search box takes it.
- `maxPages` (required): how many results pages to read. A page carries about 50 products, sponsored ones among them.
- `page`: the results page to begin at, the `cursor` of an earlier call.

`result` is `{query, site, deliver_to, total, pages, count, stopped_by, results}`. `total` is the site's own count of matches. `stopped_by` is `end` (the site's last page was read), `maxPages`, or the error that stopped a later page. When reading stopped before the end, `hasMore` is true and `cursor` is the page to pass back as `page`.

Each result is one product, in the site's order. A product shown both as an ad and as an ordinary result appears once, at its first place, with `sponsored` false. Each carries:

- `asin` and `url` (`/dp/<asin>`), `title`.
- `price` (a number, in euros) and `price_text` as shown, or null when the card shows no price.
- `rating` (out of 5) and `reviews` (the count of ratings), or null for a product with none.
- `sponsored`: true for a card Amazon marks as an ad.
- `delivery`: the card's first delivery line as shown (`Entrega GRATIS el mar, 22 de dic en tu primer pedido`), and `delivery_date`, its date as `YYYY-MM-DD`.
- `fastest` and `fastest_date`: the faster delivery the card offers, where it offers one.
- `badge`: the card's delivery badge, such as `Llegará antes de Navidad`.

A delivery date given as a window (`22 - 24 de dic`) reads as its last day, the date by which delivery is promised.

## Read one product

```bash
browser-serialiser amazon.es/pub-product B09SZ1R6LV
browser-serialiser amazon.es/pub-product https://www.amazon.es/dp/B09SZ1R6LV
```

`result` carries `asin`, `url`, `title`, `price`, `price_text`, `rating`, `reviews`, `deliver_to`, and:

- `byline`: the line under the title as shown (`Visita la tienda de SOOMFON`). The maker, where the page names it, is in `details`.
- `availability`: as shown (`En stock`, `Sólo queda(n) 3 en stock.`).
- `delivery[]`: each delivery offer, `{when, date, price, condition, cutoff}`, where `when` is the wording (`el miércoles, 23 de diciembre`), `date` is `YYYY-MM-DD`, `price` is the offer's price or kind (`GRATIS`, `más rápida`), `condition` qualifies it (`en tu primer pedido`), and `cutoff` is the order-by window (`Haz el pedido en 7 horas 1 min`).
- `ships_from`, `sold_by`.
- `bullets[]`: the "about this item" list.
- `details`: the product-information tables as `{label: value}`, in the page's labels (`Fabricante`, `Dimensiones del producto`, `ASIN`).

A product Amazon.es no longer has answers HTTP 404, reported as the `removed` fault.

## Faults

If Amazon serves its robot check (a page with a form posting to `validateCaptcha`), the run stops and reports it. Answering the check is a person's job, not this skill's. No run has met the check yet (as of 2026-12-20), so this path is written but unexercised. A page that never carries the data the action reads also ends as a fault naming what the page was, so an unopened page is never reported as an empty result.

Sorting, search filters and the other Amazon country sites are unbuilt and undecided.

## Cost

Each results page and each product is one navigation, paced by the serialiser.
