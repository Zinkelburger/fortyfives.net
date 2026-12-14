# Link checkers and friend-table seats

A friend table seats whoever opens its link, with nothing to tap. A link
sent in a message is also opened by programs. This is what they do, the rule
that keeps them out of a seat, and how to check that it holds.

## What happened

On 2026-12-13 a host sent a table's link over Instagram (table QTRH, game
691833DECE21, 21:15 UTC). Her friend opened it. In the same second so did
Meta's link checker, and it was seated as "Anonymous2", the friend's
partner. The friend tapped the swap button five times. The host added one
bot and the game started, counted as three people. The checker left 23
seconds in, the bidding waited 30 seconds on its seat, and both people left
after two tricks.

Until 2026-12-01 a guest tapped Join, so the checker only looked at the page
(eight visits in mid-November, none seated). On 2026-12-10 it sat for half
a minute at a table whose host was waiting alone.

## What opens a link

Two different things arrive when a link is sent through Meta's apps.

- **The preview fetcher** (`facebookexternalhit`, `meta-externalagent`)
  reads the page for its preview card. One request, no script, no
  connection. It comes from Meta's network and, with the same user agent,
  from the sender's or receiver's own phone. It has never been able to take
  a seat.
- **The link checker** is a real browser on Meta's network. It runs the
  page's script and holds its live connection for 23 to 34 seconds. Its
  user agent is an ordinary phone's: Chrome on "Android 10; K" on
  2026-12-10, Safari on "iPhone OS 18_7" on 2026-12-13. Its referrer is
  `http://m.facebook.com`. Its window was 412x915 in November and 440x956
  on 2026-12-13. Its page reported `document.visibilityState`
  `hidden` from the first moment on the one visit that recorded it: the
  2026-12-13 visit sent no `page_hidden` event in 11 seconds on the lobby
  and its `page_exit` said it had been in the background. Earlier visits
  were not tracked, so that is one observation, not a pattern.

What tells the checker from a guest, in the order they can be trusted:

1. **Nobody is looking at its page.** This is what a seat is for, and it
   holds for any program that loads a page off screen, not only Meta's.
2. **Where it comes from.** From 2026-11-10 to 2026-12-14 every page load
   with the checker's referrer (12) came from `2a03:2880::/32`, Meta's own
   network, as did 416 of the preview fetcher's requests. The only people
   who browse from there are Meta's staff on its office network.

What does not: the user agent (it changes, and it is a real phone's), the
window size (it changed), and the referrer. A person who taps the link in
the Facebook app also arrives with a facebook.com referrer.

## The rule

`QueueLive.sit_on_arrival/1`: a lobby's link seats a page on arrival only
when both are true.

- The page says it is on a screen. The browser sends `_vis: 1` with every
  join when `document.visibilityState` is `visible`
  (`assets/js/seat_when_shown.mjs`). A page that says anything else, or
  nothing, is not seated. It still shows the lobby, and it has the
  `SeatWhenShown` hook, which sends `on_screen` the moment the page comes
  to the front. The seat is taken then, without a tap.
- It is not a link checker: its address is not on Meta's network and its
  user agent is not a preview fetcher's (`Website45sV3.LinkCheckers`).
  Such a page is never seated on arrival, whatever it says of itself, and
  it is not counted as a visitor (`SiteTracking.put_client/2`).

Either one alone would have kept the 2026-12-13 checker out. A page that is
not seated on arrival can still take a seat by a tap on an open one, so a
person the rule gets wrong is one tap from their seat. A page held for
where it comes from says so under the seats ("Tap an open seat to join"),
for the person at Meta who opens a friend's link at work. A hidden page
has no such line: nobody is reading it, and it is seated when shown.

What changes for people:

- A link opened in a background tab is seated when the tab is turned to.
- A page whose connection came back while its phone was showing another app
  is seated when the player returns to it. Before, it took its seat back in
  the background.

Every arrival that is not seated is logged, once for the page:

    Private lobby QTRH: 3ed55f88 opened the link, no seat (checker)
    Private lobby QTRH: 3ed55f88 opened the link, no seat (hidden)

A tracked visitor's also leaves a `seat_held` site event with `why`. A
person who was held and then seated has a `queue_join` after it.

## What is not certain

Nothing here proves a program is a program. A checker that ran a visible
browser from an address not on the list would be seated. The page cannot
rule that out without asking for a tap, which the owner does not want
(2026-12-14). So the log line above is part of the rule: it is how a new
kind of checker would be noticed.

The address list is the routes Meta announces (AS32934), read on
2026-12-14. Meta can add a block. A stale list leaves the first check
standing alone. To read it again:

    whois -h whois.radb.net -- '-i origin AS32934' | grep -E '^route6?:'

## Checking it

Automated, all run by CI:

- `test/website_45s_v3_web/live/queue_live_test.exs`, "a link checker never
  takes a seat": a page that is hidden or says nothing is not seated; it is
  seated when shown; a page from Meta's network or a preview fetcher is not
  seated even when it says it is on a screen; a person arriving from the
  Facebook and Instagram apps is seated at once; and the 2026-12-13 table,
  replayed four ways, stays at three of four with no game.
- `test/website_45s_v3/link_checkers_test.exs`: the address blocks and
  their edges, and the user agents (the Facebook and Instagram apps' own
  browsers are people).
- `assets/test/seat_when_shown.test.mjs`: what the page says of itself.
- `python/link_checker_check.py`, in real Chromes: a page in a minimized
  window (really `hidden`, nothing patched) opens a table's link and stays
  40 seconds with no seat; the host adds two bots and no game starts; a
  guest's background tab is seated the moment it is shown.

With the rule taken out, five of the eight lobby tests and the browser
check fail. With only one of its two halves taken out, three fail.

On the live site, after a link has been sent through Messenger or
Instagram (table KWPX here):

    ssh twic-vps 'journalctl -t fortyfives-web-blue-1 -t fortyfives-web-green-1 --since "-1 hour" -o cat | grep "Private lobby KWPX"'

The checker's visit should read "opened the link, no seat (checker)" and
never "joined". A "joined" within a second or two of the
`facebookexternalhit` requests, from a player who never taps, is a checker
that got through: note its address block, user agent and what
`page_exit` said of `hidden`, and add to `LinkCheckers`.

    ssh twic-vps 'journalctl -t fortyfives-web-blue-1 -t fortyfives-web-green-1 --since "-7 days" -o cat | grep -c "no seat (checker)"'

counts the visits kept out. Each of those lines ends "page hidden" or
"page on screen": what the checker's page said of itself. They are the
only record of it (a page from Meta's network has no site events), and
the evidence for whether the on-screen rule would hold the checker on its
own:

    ssh twic-vps 'journalctl -t fortyfives-web-blue-1 -t fortyfives-web-green-1 --since "-30 days" -o cat | grep -o "no seat (checker), page .*" | sort | uniq -c'
