"""Plays one hand alone against three bots from the public queue, in a real
browser, and checks the table's top bar, the kept cards and pausing.

  1. The top bar shows the game's totals while bidding, keeping and on the
     hand's results, and this hand's points (with "High" and the card once a
     trump is down) while the hand is played.
  2. Your seat says how many cards you kept while the others keep. Through
     the deal after the keep every name keeps its count (none on the table),
     and nobody leads until it is over; in the tricks no count is shown.
  3. Pause holds the table: the bots stop, "Paused" counts down the time
     left, the cards are out of reach. Leaving the page and coming back by
     Rejoin Game finds it still paused; Resume lets the bots go on.
  4. A pause on the hand's results holds their countdown at the full time,
     and Resume starts it over.
  5. Pause, Scores and ? keep their places and the bar its height in every
     phase, at 320x568, 390x844 and 1400x900.

Usage: CHROMEDRIVER=... PYTHONPATH=python python python/solo_check.py --url http://localhost:4033
"""
import argparse
import os
import re
import sys
import time
from pathlib import Path

from selenium import webdriver
from selenium.common.exceptions import ElementClickInterceptedException, StaleElementReferenceException
from selenium.webdriver.chrome.options import Options
from selenium.webdriver.chrome.service import Service
from selenium.webdriver.common.by import By
from selenium.webdriver.support.ui import WebDriverWait

SIZES = [(320, 568), (390, 844), (1400, 900)]
PHONE = (390, 844)
TIMEOUT = 20


def browser() -> webdriver.Chrome:
    options = Options()
    for arg in ("--headless=new", "--disable-gpu", "--no-sandbox", "--disable-dev-shm-usage"):
        options.add_argument(arg)
    path = os.getenv("CHROMEDRIVER")
    driver = webdriver.Chrome(service=Service(path), options=options) if path else webdriver.Chrome(options=options)
    driver.set_page_load_timeout(30)
    return driver


def check(step, ok, detail=""):
    print(f"{'ok  ' if ok else 'FAIL'} {step}{' — ' + str(detail) if detail else ''}", flush=True)
    if not ok:
        raise AssertionError(f"{step}: {detail}")


class Solo:
    def __init__(self, url, out):
        self.url = url
        self.out = out
        self.d = browser()
        self.layouts = {}  # (w, h) -> {phase: header layout}
        self.done = set()
        self.last_hand = None  # the last hand score checked

    # ---- Browser plumbing ------------------------------------------------

    def until(self, condition, what, timeout=TIMEOUT):
        try:
            return WebDriverWait(self.d, timeout, poll_frequency=.1,
                                 ignored_exceptions=(StaleElementReferenceException,)).until(lambda _: condition())
        except Exception:
            raise AssertionError(f"timed out waiting for: {what} (at {self.d.current_url})") from None

    def connected(self):
        self.until(lambda: self.d.execute_script(
            "const m = document.querySelector('[data-phx-main]');"
            "return !!m && m.classList.contains('phx-connected')"), "the page to connect")

    def viewport(self, w, h):
        self.d.execute_cdp_cmd('Emulation.setDeviceMetricsOverride',
                               {'width': w, 'height': h, 'deviceScaleFactor': 1, 'mobile': w < 1000})
        self.d.execute_cdp_cmd('Emulation.setTouchEmulationEnabled', {'enabled': w < 1000})

    def present(self, selector):
        return bool(self.d.find_elements(By.CSS_SELECTOR, selector))

    def tap(self, selector):
        self.until(lambda: self.present(selector) and self.d.find_element(By.CSS_SELECTOR, selector).is_enabled(), selector)
        self.d.find_element(By.CSS_SELECTOR, selector).click()

    def tap_card(self, card):
        # A card still sliding to its place in a hand just sorted can sit
        # under its neighbour; the tap is made again until it lands.
        def tap():
            try:
                card.click()
            except ElementClickInterceptedException:
                return False
            return True
        self.until(tap, "a card to take the tap")

    def table(self):
        return self.d.execute_script("return document.querySelector('#game-container')?.dataset || {}")

    def text(self, selector):
        found = self.d.find_elements(By.CSS_SELECTOR, selector)
        return found[0].text if found else None

    def score(self):
        return self.d.execute_script('''
          const s = document.querySelector('#game-score');
          const n = [...s.querySelectorAll('.score-side strong')].map(e => parseInt(e.textContent, 10));
          return {label: s.getAttribute('aria-label'), hand: s.classList.contains('score-hand'),
                  you: n[0], them: n[1], high: s.querySelector('#high-card strong')?.textContent.trim() || null};
        ''')

    def paused(self):
        return self.table().get('paused') == 'true'

    # ---- Checks -----------------------------------------------------------

    def header_layout(self, name):
        """Measures the top bar at every size; its buttons must sit in the
        same places in every phase."""
        for w, h in SIZES:
            self.viewport(w, h)
            time.sleep(.25)
            layout = self.d.execute_script('''
              const box = id => { const e = document.getElementById(id); if (!e) return null;
                const r = e.getBoundingClientRect(); return [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)]; };
              const s = document.querySelector('#game-score');
              const bar = document.querySelector('.game-header');
              return {pause: box('pause-button'), scores: box('open-scores'), rules: box('open-rules'),
                      height: Math.round(bar.getBoundingClientRect().height),
                      overflow: s.scrollWidth - s.clientWidth,
                      right: Math.max(...[...bar.children].map(e => e.getBoundingClientRect().right))};
            ''')
            check(f"{name} at {w}x{h}: the score fits beside the buttons", layout['overflow'] <= 0, layout)
            check(f"{name} at {w}x{h}: nothing leaves the screen", layout['right'] <= w + 1, layout)
            self.layouts.setdefault((w, h), {})[name] = layout
            self.d.save_screenshot(str(self.out / f"{name}-{w}x{h}.png"))
        self.viewport(*PHONE)

    def totals_shown(self, name):
        score = self.score()
        check(f"{name}: the top bar has the game's totals", score['label'].startswith('Game: ')
              and not score['hand'] and score['high'] is None, score)
        return score

    def hand_shown(self):
        score = self.score()
        if score == self.last_hand:
            return score
        self.last_hand = score
        check("playing: the top bar has this hand's points", score['label'].startswith('This hand: ') and score['hand'], score)
        total = score['you'] + score['them']
        check("playing: they are fives, at most 30", total % 5 == 0 and total <= 30, score)
        if score['high']:
            trump = self.table().get('trump')
            symbol = {'hearts': '♥', 'diamonds': '♦', 'clubs': '♣', 'spades': '♠'}[trump]
            check("playing: High shows a trump", score['high'].endswith(symbol) or score['high'] == 'A♥', score)
            check("playing: the high trump's 5 is counted", total >= 5 and 'High card' in score['label'], score)
        return score

    def deal_shown(self):
        counts = [self.text(f"#seat-chip-{p} .seat-line") or '' for p in (1, 2, 3)] + [self.text('.hand-seat') or '']
        check("the deal: every name still has its count", all(re.search(r'Kept\s*[1-5]', c) for c in counts), counts)
        check("the deal: no count on the table", not self.present('#table .deal-kept'))
        check("the deal: one pack, at the dealer's place", len(self.d.find_elements(By.ID, 'deal-pack')) == 1)
        check("the deal: nobody can play yet", not self.present('button[data-card]:not(:disabled)'))
        self.d.save_screenshot(str(self.out / "deal-390x844.png"))

    def no_counts(self):
        seats = [self.text(f"#seat-chip-{p} .seat-line") or '' for p in (1, 2, 3)] + [self.text('.hand-seat') or '']
        check("in the tricks no seat shows a count kept", not any('Kept' in s for s in seats), seats)

    # ---- Moves ------------------------------------------------------------

    def my_turn(self):
        return self.table().get('currentTurn') == 'true' and not self.paused()

    def bid(self):
        state = self.table()
        if state.get('bagged') == 'true':
            self.tap('[phx-value-bid-suit="hearts"]')
        else:
            self.tap('#pass-bid-button')
        self.tap('#confirm-bid-button')
        self.until(lambda: not self.my_turn() or self.table().get('phase') != 'Bidding', "the bid to go in")

    def keep(self):
        cards = self.d.find_elements(By.CSS_SELECTOR, 'button[data-card]')
        for card in cards[:5]:
            self.tap_card(card)
        self.tap('#confirm-discard-button')
        self.until(lambda: self.table().get('confirmDiscardClicked') == 'true' or self.table().get('phase') != 'Discard', "the keep to go in")

    def play_card(self):
        version = self.d.find_element(By.ID, 'player-hand').get_attribute('data-selection-version')
        self.until(lambda: self.present('button[data-card]:not(:disabled)'), "a card that can be played")
        self.tap_card(self.d.find_element(By.CSS_SELECTOR, 'button[data-card]:not(:disabled)'))
        self.tap('#play-card-button')
        self.until(lambda: self.d.find_element(By.ID, 'player-hand').get_attribute('data-selection-version') != version,
                   "the card to be played")

    # ---- Pausing ----------------------------------------------------------

    def trick(self):
        return self.d.execute_script(
            "return [...document.querySelectorAll('#table img')].map(i => i.getAttribute('phx-value-card')).join(',')"
            " + '|' + document.querySelector('.turn-text').textContent.trim()")

    def places(self):
        """Where the trick, the hand and the score sheet are laid out, with
        no account of one still easing in."""
        return self.d.execute_script('''
          return ['table', 'player-hand', 'scoring-panel'].map(id => {
            const e = document.getElementById(id); if (!e) return null;
            let y = 0; for (let at = e; at; at = at.offsetParent) y += at.offsetTop;
            return [y, e.offsetWidth, e.offsetHeight]; });
        ''')

    def pause(self):
        before = self.places()
        self.tap('#pause-button')
        self.until(self.paused, "the table to pause")
        check("paused: the bar is over the table", 'Paused' in (self.text('#pause-bar') or ''), self.text('#pause-bar'))
        check("paused: nothing on the table moved", self.places() == before, (before, self.places()))

    def resume(self):
        """By the bar over the table, all of which is the button."""
        self.tap('#pause-bar')
        self.until(lambda: not self.paused(), "the table to go on")

    def pause_in_play(self):
        """Paused just after your card, with the bots to play."""
        self.play_card()
        self.pause()
        before = self.trick()
        first = self.text('#pause-clock')
        check("paused: the time left is shown", bool(re.fullmatch(r'(30:00|29:[0-5]\d)', first or '')), first)
        self.header_layout('playing-paused')
        time.sleep(3.5)  # three bot moves' worth
        check("paused: the bots wait", self.trick() == before, (before, self.trick()))
        check("paused: the time left counts down", self.text('#pause-clock') != first, self.text('#pause-clock'))
        check("paused: no card can be tapped", not self.present('button[data-card]:not(:disabled)'))
        check("paused: it is nobody's turn here", self.d.find_element(By.ID, 'turn-line').get_attribute('data-your-turn') == 'false')

        game = self.d.current_url
        self.d.get(self.url + '/play')
        self.connected()
        check("the lobby offers the paused game back", self.present('#rejoin-game-button'))
        self.tap('#rejoin-game-button')
        self.until(lambda: self.d.current_url == game, "the game again")
        self.connected()
        check("back at the table it is still paused", self.paused() and self.present('#pause-bar'))
        check("and still where it was", self.trick() == before, (before, self.trick()))
        self.d.save_screenshot(str(self.out / "rejoined-paused-390x844.png"))

        self.resume()
        self.until(lambda: self.trick() != before, "the bots to play on", timeout=10)
        check("Resume: the bots play on", True)
        self.done.add('pause-play')

    def pause_on_scores(self):
        self.pause()
        time.sleep(2.2)
        held = self.text('#scoring-countdown')
        check("paused scores: the countdown is held at the full time", held == '6', held)
        check("paused scores: still the hand's results", self.table().get('phase') == 'Scoring')
        self.header_layout('scoring-paused')
        self.resume()
        time.sleep(1.3)
        left = self.text('#scoring-countdown')
        check("Resume: the countdown starts over", left in ('5', '4'), left)
        self.done.add('pause-scores')

    # ---- The game ---------------------------------------------------------

    def sit_down(self):
        self.viewport(*PHONE)
        self.d.get(self.url + '/play')
        self.connected()
        time.sleep(.4)
        self.tap('#join-queue-button')
        for _ in range(3):
            self.until(lambda: '/game/' in self.d.current_url or self.present('#add-bot-button'), "Add a bot")
            if '/game/' in self.d.current_url:
                break
            time.sleep(.5)
            self.tap('#add-bot-button')
            time.sleep(.5)
        self.until(lambda: '/game/' in self.d.current_url, "the game to start")
        self.connected()
        check("one player and three bots at a table, with Pause", self.present('#pause-button'))

    def play(self):
        deadline = time.monotonic() + 300
        while time.monotonic() < deadline:
            state = self.table()
            phase = state.get('phase')
            if phase == 'Bidding':
                if 'scores-seen' in self.done:
                    break
                if self.my_turn():
                    if 'bidding' not in self.done:
                        self.totals_shown('bidding')
                        self.header_layout('bidding')
                        self.done.add('bidding')
                    self.bid()
            elif phase == 'Discard':
                if state.get('confirmDiscardClicked') != 'true':
                    if 'discard' not in self.done:
                        self.totals_shown('discard')
                        self.header_layout('discard')
                        self.done.add('discard')
                    self.keep()
                else:
                    mine = self.text('.hand-seat') or ''
                    check("your seat says how many you kept", bool(re.search(r'Kept [1-5]', mine)), mine)
            elif phase == 'Playing':
                if self.present('#deal-clock'):
                    if 'deal' not in self.done:
                        self.deal_shown()
                        self.done.add('deal')
                    time.sleep(.1)
                    continue
                if 'kept' not in self.done:
                    self.no_counts()
                    self.done.add('kept')
                if self.present('#high-card') and 'high' not in self.done:
                    self.hand_shown()
                    self.done.add('high')
                if self.my_turn():
                    self.hand_shown()
                    if 'playing' not in self.done:
                        self.header_layout('playing')
                        self.done.add('playing')
                    if self.present('#high-card') and 'playing-high' not in self.done:
                        self.header_layout('playing-high')
                        self.done.add('playing-high')
                    if 'pause-play' not in self.done:
                        self.pause_in_play()
                    else:
                        self.play_card()
            elif phase == 'Scoring':
                if 'scores-seen' not in self.done:
                    score = self.totals_shown('scoring')
                    # The sheet writes a set team's total with a real minus sign.
                    totals = [int(e.text.replace('−', '-')) for e in self.d.find_elements(By.CSS_SELECTOR, '#scoring-panel .score-sheet tbody tr:first-child .score-total')]
                    check("scoring: the top bar's totals are the scores'", totals == [score['you'], score['them']], (totals, score))
                    # The scores stay up for six seconds: pause first, measure after.
                    self.d.save_screenshot(str(self.out / "scoring-390x844.png"))
                    self.pause_on_scores()
                    self.done.add('scores-seen')
            elif phase == 'Final Scoring':
                break
            time.sleep(.1)
        for name in ('bidding', 'discard', 'playing', 'pause-play', 'scores-seen', 'deal', 'kept'):
            check(f"reached: {name}", name in self.done)
        check("a trump was played and shown as High", 'high' in self.done)

    def same_places(self):
        for size, phases in self.layouts.items():
            places = {name: (tuple(l['pause']), tuple(l['scores']), tuple(l['rules']), l['height'])
                      for name, l in phases.items()}
            check(f"at {size[0]}x{size[1]} the buttons and the bar's height never change",
                  len(set(places.values())) == 1, places)

    def run(self):
        try:
            self.sit_down()
            self.play()
            self.same_places()
        except Exception:
            self.d.save_screenshot(str(self.out / "failure.png"))
            (self.out / "failure.html").write_text(self.d.page_source)
            raise
        finally:
            self.d.quit()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://localhost:4000")
    parser.add_argument("--out", type=Path, default=Path("artifacts/solo"))
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    try:
        Solo(args.url.rstrip("/"), args.out).run()
    except AssertionError as error:
        print(f"solo check failed: {error}")
        sys.exit(1)
    print("solo check passed")
