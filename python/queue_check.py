"""Checks that nothing on the public queue moves when anyone joins or leaves.

Two players, each a separate Chrome with its own cookies, at phone and
desktop sizes. The first player's page is measured at each step:

  1. before joining,
  2. after tapping Join,
  3. after a second player joins and adds a bot,
  4. after tapping Leave.

At every step the Join/Leave button and "Add a bot" must sit exactly where
they sat before joining, and the four seat boxes must not move or change
size. The page must also say plainly whether its player is in the queue:
a seat reads "You" only while they are.

Usage: CHROMEDRIVER=... python python/queue_check.py --url http://localhost:4010
"""
import argparse
import os
import sys
import time
from pathlib import Path

from selenium import webdriver
from selenium.webdriver.chrome.options import Options
from selenium.webdriver.chrome.service import Service
from selenium.webdriver.common.by import By
from selenium.webdriver.support.ui import WebDriverWait

VIEWPORTS = [(320, 568), (390, 844), (1400, 900)]
TIMEOUT = 15
TOLERANCE = 0.5
DOUBLE_TAP_S = 1.1

# Where each control and seat box is, in page coordinates.
MEASURE = """
const box = el => {
  if (!el) return null;
  const r = el.getBoundingClientRect();
  return [r.left + scrollX, r.top + scrollY, r.width, r.height].map(v => Math.round(v * 10) / 10);
};
return {
  toggle: box(document.querySelector('.queue-actions .queue-toggle')),
  bot: box(document.getElementById('add-bot-button')),
  status: box(document.getElementById('queue-status')),
  seats: [0, 1, 2, 3].map(n => box(document.getElementById('queue-seat-' + n))),
  scrollWidth: document.documentElement.scrollWidth,
};
"""


def browser(width: int, height: int) -> webdriver.Chrome:
    options = Options()
    for arg in ("--headless=new", "--disable-gpu", "--no-sandbox", "--disable-dev-shm-usage"):
        options.add_argument(arg)
    options.add_argument("--window-size=1400,900")
    path = os.getenv("CHROMEDRIVER")
    driver = webdriver.Chrome(service=Service(path), options=options) if path else webdriver.Chrome(options=options)
    driver.set_page_load_timeout(30)
    # Headless Chrome will not make a window narrower than ~500px; emulate
    # the viewport so the phone sizes are real phone sizes.
    driver.execute_cdp_cmd(
        "Emulation.setDeviceMetricsOverride",
        {"width": width, "height": height, "deviceScaleFactor": 1, "mobile": width < 600},
    )
    return driver


def until(driver, condition, what):
    try:
        return WebDriverWait(driver, TIMEOUT).until(condition)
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


def tap(driver, selector):
    until(driver, lambda d: present(d, selector), selector)
    driver.find_element(By.CSS_SELECTOR, selector).click()


def seats(driver):
    """Seat texts in seat (join) order; an open seat reads "Open"."""
    return driver.execute_script(
        "return [0, 1, 2, 3].map(n => document.getElementById('queue-seat-' + n).innerText.trim())"
    )


def status(driver):
    return driver.find_element(By.ID, "queue-status").text.strip()


def check(step, ok, detail=""):
    print(f"{'ok  ' if ok else 'FAIL'} {step}{' — ' + detail if detail else ''}")
    if not ok:
        raise AssertionError(step)


def same(a, b):
    if a is None or b is None:
        return a is b
    return all(abs(x - y) <= TOLERANCE for x, y in zip(a, b))


def open_queue(driver, url):
    driver.get(f"{url}/play")
    connected(driver)
    # Freeze motion so a hover lift or the bot hint's entrance is not measured.
    driver.execute_script(
        "const s = document.createElement('style');"
        "s.textContent = '*, *::before, *::after { animation: none !important; transition: none !important; }';"
        "document.head.appendChild(s);"
    )


def run_viewport(url: str, out: Path, width: int, height: int):
    size = f"{width}x{height}"
    me, other = browser(width, height), browser(width, height)
    try:
        open_queue(me, url)
        open_queue(other, url)
        until(me, lambda d: seats(d) == ["Open"] * 4, "an empty queue (is another player waiting?)")

        def step(name, shot):
            # The pointer off the buttons: a hover lift is not a move.
            me.execute_cdp_cmd("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": 1, "y": 1})
            m = me.execute_script(MEASURE)
            me.save_screenshot(str(out / f"{size}-{shot}.png"))
            check(f"{size} {name}: no sideways scroll", m["scrollWidth"] <= width, str(m["scrollWidth"]))
            return m

        before = step("not joined", "1-not-joined")
        check(f"{size} not joined: the page says so", status(me) == "You are not in the queue", status(me))
        check(f"{size} not joined: four seats", all(before["seats"]), str(before["seats"]))
        toggle, bot = before["toggle"], before["bot"]
        check(
            f"{size} Join and Add a bot do not overlap",
            toggle[1] + toggle[3] <= bot[1] or bot[1] + bot[3] <= toggle[1]
            or toggle[0] + toggle[2] <= bot[0] or bot[0] + bot[2] <= toggle[0],
            f"{toggle} {bot}",
        )

        def unmoved(name, m):
            check(f"{size} {name}: Join/Leave in place", same(m["toggle"], before["toggle"]), f"{before['toggle']} -> {m['toggle']}")
            check(f"{size} {name}: Add a bot in place", same(m["bot"], before["bot"]), f"{before['bot']} -> {m['bot']}")
            check(f"{size} {name}: status line in place", same(m["status"], before["status"]), f"{before['status']} -> {m['status']}")
            for n, (a, b) in enumerate(zip(before["seats"], m["seats"])):
                check(f"{size} {name}: seat {n} in place", same(a, b), f"{a} -> {b}")

        tap(me, "#join-queue-button")
        until(me, lambda d: present(d, "#leave-queue-button") and seats(d)[0] == "You", "my seat")
        unmoved("joined", step("joined", "2-joined"))
        check(f"{size} joined: the page says so", status(me) == "You are in the queue", status(me))

        tap(other, "#join-queue-button")
        until(other, lambda d: present(d, "#leave-queue-button"), "the second player's seat")
        tap(other, "#add-bot-button")
        until(me, lambda d: seats(d)[1] not in ("Open", "You") and seats(d)[2].startswith("Bot"), "the second player and their bot")
        unmoved("second player and a bot", step("second player and a bot", "3-player-and-bot"))
        check(f"{size} the other player's seat is not mine", seats(me)[0] == "You" and seats(me)[1] != "You", str(seats(me)))

        # A tap on Join/Leave within a second of the last is taken for a
        # double tap and ignored.
        time.sleep(DOUBLE_TAP_S)
        tap(me, "#leave-queue-button")
        until(me, lambda d: present(d, "#join-queue-button") and "You" not in seats(d), "leaving")
        unmoved("left", step("left", "4-left"))
        check(f"{size} left: the page says so", status(me) == "You are not in the queue", status(me))
        check(f"{size} left: no seat reads You", "You" not in seats(me), str(seats(me)))

        time.sleep(DOUBLE_TAP_S)
        tap(other, "#leave-queue-button")
        until(me, lambda d: seats(d) == ["Open"] * 4, "the queue to empty")
    finally:
        me.quit()
        other.quit()


def run(url: str, out: Path):
    out.mkdir(parents=True, exist_ok=True)
    for width, height in VIEWPORTS:
        run_viewport(url, out, width, height)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://localhost:4000")
    parser.add_argument("--out", type=Path, default=Path("artifacts/queue"))
    args = parser.parse_args()

    try:
        run(args.url.rstrip("/"), args.out)
    except AssertionError as error:
        print(f"queue check failed: {error}")
        sys.exit(1)

    print("queue check passed")
