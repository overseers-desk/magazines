# LinkedIn tolerates volume but not rhythm. An hour of evenly spaced runs at a
# 32 s median (2026-08-03, 91 runs, people searches and profile reads of about
# three pages each) drew a data-scraping notice on the account. An hour at a
# 47 s median with 31 s minimum gaps (2026-07-22, 70 profile reads of two pages
# each, the pair a few seconds apart) passed. 35 s plus up to 30 s reproduces
# the hour that passed. The pages inside one run are not spaced by this (matter#37).
pacing {secs 35 jitter 30}
