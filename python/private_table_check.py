"""Drives a private table the way a group on phones does, in real browsers.

Each player is a separate Chrome with its own cookies. "Switching apps" is
the page's socket closing under it, which is what a phone does to a
backgrounded browser within seconds.

  1. The creator makes a table and is seated without tapping Join.
  2. The creator switches apps to send the link: the seat opens. A friend
     who opens the link is seated and sees nobody else.
  3. The creator comes back and is seated again without a tap.
  4. A third player taps "Add a bot" without joining first: they are seated
     and the bot fills the table, so the game starts with all three in it.
  5. At a second table a friend taps the open seat across from the creator
     and is shown as their partner.
  6. That table fills; reopening the link takes the creator straight into
     the game.
  7. A latecomer opens the link of the table, now playing, takes a bot's
     seat and lands in the game at once.
  8. The latecomer opens the first table's link while seated at the second:
     the bot's seat there is theirs to take, and taking it moves them.
  9. The second table's other two make and join a third table from where
     they sit, with nothing to abandon first. Nobody is left at the second
     table, so it closes.
 10. The second table's link opens it again, empty, under the same code,
     and its old game's page goes to that link.
 11. A player has a tab at one friend table that the phone has put to
     sleep, and plays at another table from a second tab. The first tab
     wakes: the player stays in their game, and that tab shows its card.
 12. Two friends play as partners and one leaves the page. On that
     friend's turn the game pauses, with a bar that says who left, and goes
     on by itself when they are back. They leave again: the other one taps
     the bar, and a bot plays the seat. Each wait is a turn's 30 seconds.

Usage: CHROMEDRIVER=... python python/private_table_check.py --url http://localhost:4010
"""
import argparse
import os
import re
import sys
import time
from pathlib import Path
from urllib.parse import urlparse

from selenium import webdriver
from selenium.webdriver.chrome.options import Options
from selenium.webdriver.chrome.service import Service
from selenium.webdriver.common.by import By
from selenium.webdriver.support.ui import WebDriverWait

# A private table's page: /play/KWPX (its four-letter code).
TABLE_PATH = re.compile(r"/play/[A-Z]{4}(?:[?#]|$)")

PHONE = (390, 844)
TIMEOUT = 15


def browser() -> webdriver.Chrome:
    options = Options()
    for arg in ("--headless=new", "--disable-gpu", "--no-sandbox", "--disable-dev-shm-usage"):
        options.add_argument(arg)
    options.add_argument(f"--window-size={PHONE[0]},{PHONE[1]}")
    path = os.getenv("CHROMEDRIVER")
    driver = webdriver.Chrome(service=Service(path), options=options) if path else webdriver.Chrome(options=options)
    driver.set_page_load_timeout(30)
    return driver


def until(driver, condition, what, timeout=TIMEOUT):
    try:
        return WebDriverWait(driver, timeout).until(condition)
    except Exception:
        raise AssertionError(f"timed out waiting for: {what} (at {driver.current_url})") from None


def connected(driver):
    until(
        driver,
        lambda d: d.execute_script(
            "const m = document.querySelector('[data-phx-main]');"
            "return !!m && m.classList.contains('phx-connected')"
        ),
        "the page to connect",
    )


def present(driver, selector):
    return len(driver.find_elements(By.CSS_SELECTOR, selector)) > 0


def cards(driver):
    return [
        card.find_element(By.CSS_SELECTOR, "p").text
        for card in driver.find_elements(By.CSS_SELECTOR, ".player-card")
    ]


def pairs(driver):
    """The names in each pair of partners' seats; an open seat reads "Open"."""
    return driver.execute_script(
        "return [...document.querySelectorAll('.seat-pair')].map(pair =>"
        " [...pair.querySelectorAll(':scope > :not(.seat-pair-label)')]"
        ".map(seat => seat.innerText.trim().split('\\n')[0]))"
    )


def seats(driver):
    return driver.find_element(By.CSS_SELECTOR, "#add-bot-button .bot-seat-count").text


def tap(driver, selector):
    until(driver, lambda d: present(d, selector), selector)
    driver.find_element(By.CSS_SELECTOR, selector).click()


def create_table(driver, url):
    driver.get(f"{url}/play?tab=private")
    connected(driver)
    tap(driver, "#create-private-button")
    until(driver, lambda d: TABLE_PATH.search(d.current_url), "the new table's page")
    connected(driver)
    # The link is the site's public address; follow it on the server under test.
    return url + urlparse(driver.find_element(By.ID, "share_link").get_attribute("data-url")).path


def switch_apps(driver):
    driver.execute_script("window.liveSocket.disconnect()")


def come_back(driver):
    driver.execute_script("window.liveSocket.connect()")
    connected(driver)


def in_game(driver):
    until(driver, lambda d: "/game/" in d.current_url, "the game to start")
    return driver.current_url.rsplit("/", 1)[-1]


def paused(driver):
    return present(driver, '#game-container[data-paused="true"]')


def check(step, ok, detail=""):
    print(f"{'ok  ' if ok else 'FAIL'} {step}{' — ' + detail if detail else ''}")
    if not ok:
        raise AssertionError(step)


def run(url: str, out: Path):
    out.mkdir(parents=True, exist_ok=True)
    drivers = []

    def player():
        drivers.append(browser())
        return drivers[-1]

    try:
        # Table 1
        creator, friend, third = player(), player(), player()

        link = create_table(creator, url)
        until(creator, lambda d: present(d, ".seat-mine"), "the creator's seat")
        check("creator is seated on creating the table", cards(creator) == ["Anonymous"], str(cards(creator)))
        creator.save_screenshot(str(out / "1-created.png"))

        switch_apps(creator)
        friend.get(link)
        connected(friend)
        until(friend, lambda d: present(d, ".seat-mine"), "the friend's seat")
        check("the creator's seat opens while they send the link",
              seats(friend) == "1/4" and cards(friend) == ["Anonymous"], f"{seats(friend)} {cards(friend)}")
        check("nobody is shown as away", not present(friend, ".player-card-away"))
        check("a friend table has Leave Game, and no Join",
              not present(friend, "#join-queue-button") and present(friend, "#leave-table-button"))
        friend.save_screenshot(str(out / "2-friend-alone.png"))

        come_back(creator)
        until(creator, lambda d: present(d, ".seat-mine"), "the creator's seat after coming back")
        until(friend, lambda d: seats(d) == "2/4", "the friend to see the creator back")
        check("the creator is seated again after coming back", seats(creator) == "2/4", seats(creator))
        creator.save_screenshot(str(out / "3-creator-back.png"))

        # Play leads back to the table a player is at, until they tap Leave
        # Game; then its code brings them back.
        code = link.rsplit("/", 1)[-1]
        friend.get(f"{url}/play")
        until(friend, lambda d: d.current_url == link, "Play to lead back to the table")
        connected(friend)
        until(friend, lambda d: present(d, ".seat-mine"), "the friend's seat after coming back by Play")
        check("Play leads back to the friend table", seats(friend) == "2/4", seats(friend))
        tap(friend, "#leave-table-button")
        until(friend, lambda d: d.current_url.endswith("/play?tab=private"), "Leave Game to leave the table's page")
        until(creator, lambda d: seats(d) == "1/4", "the seat of the friend who left to open")
        friend.get(f"{url}/play")
        connected(friend)
        check("after Leave Game, Play is the public queue",
              present(friend, "#join-queue-button") and friend.current_url.endswith("/play"), friend.current_url)
        friend.get(f"{url}/play?tab=private")
        connected(friend)
        friend.find_element(By.ID, "code-input").send_keys(code)
        tap(friend, "#join-code-button")
        until(friend, lambda d: d.current_url == link, "the table by its code")
        connected(friend)
        until(creator, lambda d: seats(d) == "2/4", "the friend back at the table")
        check("the code brings a player who left back", present(friend, ".seat-mine"))

        third.get(link)
        connected(third)
        until(third, lambda d: seats(d) == "3/4", "the third player's seat")
        tap(third, "#add-bot-button")

        games = {in_game(d) for d in (creator, friend, third)}
        check("Add a bot seated its player and the game has all three", len(games) == 1, str(games))
        third.save_screenshot(str(out / "4-game.png"))

        # Table 2
        creator2, friend2 = player(), player()
        link2 = create_table(creator2, url)
        made2 = time.monotonic()
        until(creator2, lambda d: present(d, ".seat-mine"), "the second creator's seat")

        friend2.get(link2)
        connected(friend2)
        until(friend2, lambda d: seats(d) == "2/4", "the friend's seat")
        check(
            "the friend is seated across from the creator, as partners",
            pairs(friend2) == [["Anonymous1", "Anonymous2"], ["Open", "Open"]],
            str(pairs(friend2)),
        )
        friend2.save_screenshot(str(out / "5-partners.png"))
        tap(friend2, "#add-bot-button")
        until(friend2, lambda d: "/game/" in d.current_url or seats(d) == "3/4", "the first bot")
        tap(friend2, "#add-bot-button")
        game = in_game(friend2)
        check("the table's game has its creator", in_game(creator2) == game, creator2.current_url)

        creator2.get(link2)
        check("reopening the link of a started table lands in the game", in_game(creator2) == game, creator2.current_url)
        creator2.save_screenshot(str(out / "6-creator-lands-in-game.png"))

        late = player()
        late.get(link2)
        connected(late)
        check(
            "a latecomer finds the table playing, its bots' seats open",
            pairs(late) == [["Anonymous1", "Anonymous2"], ["Open", "Open"]],
            str(pairs(late)),
        )
        tap(late, "#seat-1")
        check("the latecomer plays in the game at once", in_game(late) == game, late.current_url)
        late.save_screenshot(str(out / "7-latecomer.png"))

        # Moving between friend tables.
        game1 = in_game(creator)
        late.get(link)
        connected(late)
        check("a player seated at another friend table still sees their game",
              present(late, ".active-game-card"))
        late.save_screenshot(str(out / "8-other-table.png"))
        tap(late, ".seat-open:not([disabled])")
        check("taking a seat at a friend's table moves the player there", in_game(late) == game1, late.current_url)

        # One player makes a table at most every 15 s.
        time.sleep(max(0, 16 - (time.monotonic() - made2)))
        link3 = create_table(creator2, url)
        until(creator2, lambda d: present(d, ".seat-mine"), "the third table's creator's seat")
        check("a new table is made from a friend table, with nothing to abandon",
              not present(creator2, ".active-game-card") and seats(creator2) == "1/4", seats(creator2))
        friend2.get(link3)
        connected(friend2)
        until(friend2, lambda d: present(d, ".seat-mine"), "the friend's seat at the third table")
        check("a friend's link seats a player who was at another friend table",
              not present(friend2, ".active-game-card") and seats(friend2) == "2/4", seats(friend2))
        friend2.save_screenshot(str(out / "9-moved.png"))

        # Table 2 has nobody left and has closed: its link opens it again.
        again = player()
        again.get(link2)
        connected(again)
        until(again, lambda d: present(d, ".seat-mine"), "a seat at the reopened table")
        code2 = link2.rsplit("/", 1)[-1]
        check("a closed table's link opens it again, empty, under the same code",
              seats(again) == "1/4"
              and again.find_element(By.CSS_SELECTOR, "#share_link .share-link-code").text == code2,
              seats(again))
        again.save_screenshot(str(out / "10-reopened.png"))

        creator2.get(f"{url}/game/{game}")
        until(creator2, lambda d: d.current_url.endswith(f"/play/{code2}"), "the old game's page to go to its table")
        until(again, lambda d: seats(d) == "2/4", "the returning player's seat")
        check("the closed table's old game page goes to the table", seats(again) == "2/4", seats(again))

        # A sleeping tab at one table, a game at another in a second tab.
        old_tab = again.current_window_handle
        switch_apps(again)
        again.switch_to.new_window("tab")
        again.get(link3)
        connected(again)
        until(again, lambda d: present(d, ".seat-mine"), "a seat at the third table")
        tap(again, "#add-bot-button")
        tap(again, "#add-bot-button")
        game3 = in_game(again)
        game_tab = again.current_window_handle
        again.switch_to.window(old_tab)
        come_back(again)
        until(again, lambda d: present(d, ".active-game-card"), "the game's card on the old tab")
        check("the tab that woke shows the game's card and seats nobody", not present(again, ".seat-mine"))
        again.save_screenshot(str(out / "11-old-tab.png"))
        again.switch_to.window(game_tab)
        again.get(f"{url}/play")
        check("a tab that wakes takes nobody out of their game", in_game(again) == game3, again.current_url)

        # A friend leaves the page in the middle of a hand.
        gabi, brian = player(), player()
        brian.get(create_table(gabi, url))
        connected(brian)
        until(gabi, lambda d: seats(d) == "2/4", "both friends to be seated")
        tap(gabi, "#add-bot-button")
        tap(gabi, "#add-bot-button")
        in_game(gabi)
        table = in_game(brian)
        connected(gabi)
        connected(brian)
        brian.get("about:blank")
        until(gabi, paused, "the game to pause for the friend who left", timeout=90)
        bar = gabi.find_element(By.ID, "pause-bar").text
        check("the game pauses for a friend who left, and says so", " left" in bar and "Resume with bot" in bar, bar)
        check(
            "the bar covers no name",
            gabi.execute_script(
                "const bar = document.querySelector('#pause-bar').getBoundingClientRect();"
                "return [...document.querySelectorAll('.seat-name')].every(name => {"
                " const r = name.getBoundingClientRect();"
                " return r.height > 0 && getComputedStyle(name).visibility === 'visible' && r.top >= bar.bottom; })"
            ),
        )
        gabi.save_screenshot(str(out / "12-friend-left.png"))
        brian.get(f"{url}/play")
        check("Play takes the friend back to the game", in_game(brian) == table, brian.current_url)
        until(gabi, lambda d: not paused(d), "the game to go on once the friend is back")
        check("the game goes on by itself when the friend is back", not paused(brian))
        brian.get("about:blank")
        until(gabi, paused, "the game to pause again", timeout=90)
        tap(gabi, "#pause-bar")
        until(gabi, lambda d: not paused(d), "the bar to resume the game")
        check(
            "resumed without the friend, a bot has the seat",
            "bot" in gabi.find_element(By.CSS_SELECTOR, "#seat-chip-2 .seat-name").text,
        )
    finally:
        for driver in drivers:
            driver.quit()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://localhost:4000")
    parser.add_argument("--out", type=Path, default=Path("artifacts/private-table"))
    args = parser.parse_args()

    try:
        run(args.url.rstrip("/"), args.out)
    except AssertionError as error:
        print(f"private table check failed: {error}")
        sys.exit(1)

    print("private table check passed")
