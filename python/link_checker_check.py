"""A friend table's link opened by a program instead of a person, in real
browsers. Nobody who is not looking at the page may be seated.

A link sent over Messenger or Instagram is opened within seconds by Meta's
link checker: a real browser that runs the page and keeps its connection for
about half a minute, with the page never on a screen. On 2026-12-13 it was
seated at a table and the game started with it (docs/link-checkers.md).

Here the checker is a Chrome whose window is minimized before the link
loads, so the page itself reports `document.visibilityState` "hidden", as
the checker's did. Nothing is patched in the page.

  1. The host makes a table and is seated without a tap.
  2. A hidden page opens the link and stays for longer than the checker
     does: it has no seat, and the host's page does not change.
  3. The host adds two bots. Three of four: the game does not start. (That
     day's started here.)
  4. The hidden page closes. The host's page does not change.
  5. A guest opens the link in a tab they are not looking at, then turns
     to it: they are seated without a tap, the table is full and both are
     in the game.
  6. At a second table, a guest who opens the link while looking at it is
     seated at once, as before.

Usage: CHROMEDRIVER=... python python/link_checker_check.py --url http://localhost:4010
"""
import argparse
import os
import sys
import time

from private_table_check import (
    browser,
    check,
    connected,
    create_table,
    in_game,
    present,
    seats,
    tap,
    until,
)

# Meta's checker held its connection for 23 to 34 seconds.
CHECKER_STAYS = 40


def visibility(driver):
    return driver.execute_script("return document.visibilityState")


def hide(driver):
    driver.minimize_window()
    until(driver, lambda d: visibility(d) == "hidden", "the window to be hidden")


def show(driver):
    driver.set_window_rect(0, 0, 390, 844)
    until(driver, lambda d: visibility(d) == "visible", "the window to be shown")


def lobby(driver):
    """What a lobby page shows of its seats: the count and who is in them."""
    return driver.execute_script(
        "return [document.querySelector('#add-bot-button .bot-seat-count')?.textContent,"
        " [...document.querySelectorAll('.player-card p:first-child')].map(p => p.textContent.trim())]"
    )


def run(url: str, stay: int):
    drivers = []

    def player():
        drivers.append(browser())
        return drivers[-1]

    try:
        host, checker, guest = player(), player(), player()

        link = create_table(host, url)
        until(host, lambda d: present(d, ".seat-mine"), "the host's seat")
        check("the host is seated on making the table", seats(host) == "1/4", seats(host))
        alone = lobby(host)

        hide(checker)
        checker.get(link)
        connected(checker)
        check("the checker's page is hidden and connected", visibility(checker) == "hidden", visibility(checker))

        deadline = time.time() + stay
        while time.time() < deadline:
            if lobby(host) != alone or present(checker, ".seat-mine"):
                break
            time.sleep(0.5)
        check(f"a hidden page is not seated in {stay} s", not present(checker, ".seat-mine"))
        check("the host's page did not change", lobby(host) == alone, f"{lobby(host)} was {alone}")
        check("the hidden page shows the lobby and waits to be seen",
              present(checker, "#seat-when-shown") and visibility(checker) == "hidden")

        tap(host, "#add-bot-button")
        until(host, lambda d: seats(d) == "2/4", "the first bot")
        tap(host, "#add-bot-button")
        until(host, lambda d: seats(d) == "3/4", "the second bot")
        time.sleep(3)
        check("three of four with the hidden page still open: no game",
              "/game/" not in host.current_url and seats(host) == "3/4", host.current_url)
        with_bots = lobby(host)

        drivers.remove(checker)
        checker.quit()
        time.sleep(2)
        check("the hidden page left and the host's page did not change", lobby(host) == with_bots, str(lobby(host)))

        hide(guest)
        guest.get(link)
        connected(guest)
        time.sleep(3)
        check("a guest's background tab is not seated yet",
              not present(guest, ".seat-mine") and seats(host) == "3/4", seats(host))
        show(guest)
        game = in_game(guest)
        check("turned to, it is seated without a tap and the game starts", in_game(host) == game, game)

        # A second table: the usual arrival.
        host2, guest2 = player(), player()
        link2 = create_table(host2, url)
        until(host2, lambda d: present(d, ".seat-mine"), "the second host's seat")
        guest2.get(link2)
        connected(guest2)
        until(guest2, lambda d: present(d, ".seat-mine"), "the guest's seat")
        until(host2, lambda d: seats(d) == "2/4", "the host to see the guest")
        check("a guest looking at the page is seated at once", not present(guest2, "#seat-when-shown"))
    finally:
        for driver in drivers:
            try:
                driver.quit()
            except Exception:
                pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default=os.getenv("APP_URL", "http://localhost:4010"))
    parser.add_argument("--stay", type=int, default=CHECKER_STAYS,
                        help="seconds the hidden page stays open before the bots are added")
    args = parser.parse_args()
    try:
        run(args.url.rstrip("/"), args.stay)
    except AssertionError as error:
        print(f"FAILED: {error}")
        sys.exit(1)
    print("link checker check passed")
