"""Play a real four-player game and check phone layouts and touch interactions.

    python python/mobile_check.py --url http://localhost:4000 --out artifacts/mobile

Uses private lobbies and isolated browser sessions; never adds public-queue bots.
Run against a local/test instance. Screenshots keep the requested viewport height.
"""
import argparse
import json
import time
from pathlib import Path

from selenium.webdriver.common.action_chains import ActionChains
from selenium.webdriver.common.by import By
from selenium.webdriver.common.keys import Keys
from selenium.webdriver.support.ui import WebDriverWait
from selenium.common.exceptions import ElementClickInterceptedException, StaleElementReferenceException

from tbot import get_driver, live_socket_connected

SIZES = [(320, 480), (320, 568), (360, 640), (390, 844), (430, 932),
         (600, 800), (601, 800), (568, 320), (844, 390), (1400, 900)]


class MobileCheck:
    def __init__(self, url, out):
        self.url = url.rstrip('/')
        self.out = out
        self.out.mkdir(parents=True, exist_ok=True)
        self.drivers = []
        self.checked = set()
        self.measurements = []

    def wait(self, fn):
        return WebDriverWait(self.drivers[0], 20, poll_frequency=.1,
                             ignored_exceptions=(StaleElementReferenceException,)).until(lambda _: fn())

    def viewport(self, d, w=390, h=844):
        d.execute_cdp_cmd('Emulation.setDeviceMetricsOverride',
                             {'width': w, 'height': h, 'deviceScaleFactor': 1, 'mobile': w < 1000})
        d.execute_cdp_cmd('Emulation.setTouchEmulationEnabled', {'enabled': w < 1000})
        d.execute_script('window.scrollTo(0, 0)')

    def click(self, d, selector):
        self.wait(lambda: d.find_element(By.CSS_SELECTOR, selector).is_enabled())
        d.find_element(By.CSS_SELECTOR, selector).click()

    def state(self, d):
        return d.execute_script("return document.querySelector('#game-container')?.dataset || {}")

    def selected(self, d):
        return json.loads(d.find_element(By.ID, 'player-hand').get_attribute('data-selected-cards') or '[]')

    def capture(self, d, name):
        d.save_screenshot(str(self.out / f'{name}.png'))

    def settled(self, d):
        # Cards in flight sit away from their places. The turn edge's
        # quarter-second glide never stops, so it is not waited for.
        WebDriverWait(d, 5, poll_frequency=.05).until(lambda _: d.execute_script('''
          return document.getAnimations().every(a => a.playState !== 'running' ||
            a.effect?.target?.id === 'turn-edge' || a.effect?.getComputedTiming().endTime === Infinity);
        '''))

    def tap_card(self, d, card):
        # The hand slides when it is sorted again (trump named, the kitty
        # picked up), and on a phone its cards overlap. The driver works out
        # where to tap once, so a card tapped while it slides is tapped where
        # it was, which its neighbour may cover by the time it is at rest.
        # The hand's own cards come to rest first (other things on the page,
        # like a countdown, may keep moving), and a tap that still met
        # another card is made again.
        def tap():
            if not d.execute_script('''
              return [...document.querySelectorAll('#player-hand button[data-card]')]
                .every(b => b.getAnimations().every(a => a.playState !== 'running'));
            '''):
                return False
            try:
                card.click()
            except ElementClickInterceptedException:
                return False
            return True
        self.wait(tap)

    def layout(self, d, label, w, h, vertical=True):
        self.viewport(d, w, h)
        time.sleep(.08)
        self.settled(d)
        result = d.execute_script('''
          const controls = [...document.querySelectorAll(
            '#game-container button, #game-container a, #player-hand img, #table img')];
          return controls.filter(e => e.getClientRects().length).map(e => {
            const r=e.getBoundingClientRect();
            const hit=document.elementFromPoint(r.x+r.width/2,r.y+r.height/2);
            return {name:e.id||e.getAttribute('aria-label')||e.textContent.trim(),
              x:r.x,y:r.y,right:r.right,bottom:r.bottom,w:r.width,h:r.height,
              hit:hit===e || e.contains(hit), disabled:e.disabled,
              control:e.matches('button,a')};
          });
        ''')
        for e in result:
            assert e['x'] >= -1 and e['right'] <= w + 1, (label, w, h, 'horizontal', e)
            if vertical:
                assert e['y'] >= -1 and e['bottom'] <= h + 1, (label, w, h, 'vertical', e)
                if not e.get('disabled'):
                    assert e['hit'], (label, w, h, 'covered', e)
            if e['control'] and not e.get('disabled'):
                assert e['w'] >= 43 and e['h'] >= 43, (label, 'touch target', e)
        trick = self.trick(d, label, w, h)
        self.measurements.append({'phase': label, 'width': w, 'height': h, 'elements': result, 'trick': trick})
        if (w, h) in [(390, 844), (844, 390), (1400, 900)]:
            self.capture(d, f'{label}-{w}')

    def trick(self, d, label, w, h):
        """The trick is a diamond: partner's place (2) above yours (0), left (1)
        and right (3) centred halfway between them, beside and clear of them.
        Trump, the seat names and the turn line touch none of the places."""
        g = d.execute_script('''
          const b = e => { if (!e || !e.getClientRects().length) return null;
            const r = e.getBoundingClientRect(); return {x: r.x, y: r.y, right: r.right, bottom: r.bottom}; };
          const slots = {};
          for (let i = 0; i < 4; i++) slots[i] = b(document.querySelector(`#seat-${i} :is(img, .empty-card)`));
          return {slots, trump: b(document.getElementById('trump-chip')), turn: b(document.getElementById('turn-line')),
            seats: [...document.querySelectorAll('.seat-chip')].map(b).filter(Boolean)};
        ''')
        s = {int(k): v for k, v in g['slots'].items()}
        if not all(s.values()):
            return g
        cx = {k: (v['x'] + v['right']) / 2 for k, v in s.items()}
        cy = {k: (v['y'] + v['bottom']) / 2 for k, v in s.items()}
        mid = (cy[0] + cy[2]) / 2
        assert s[2]['bottom'] <= s[0]['y'] and abs(cx[2] - cx[0]) <= 1, (label, w, h, 'partner over you', s)
        for side in (1, 3):
            assert abs(cy[side] - mid) <= 2, (label, w, h, 'side card off the middle', side, cy)
        assert s[1]['right'] < s[2]['x'] and s[3]['x'] > s[2]['right'], (label, w, h, 'side cards beside', s)

        def overlap(a, b):
            return a['x'] < b['right'] and b['x'] < a['right'] and a['y'] < b['bottom'] and b['y'] < a['bottom']
        for k, slot in s.items():
            for other, name in [(g['trump'], 'trump'), (g['turn'], 'turn line')] + [(c, 'seat name') for c in g['seats']]:
                assert not (other and overlap(slot, other)), (label, w, h, name, 'on card place', k, other, slot)
        return g

    def held_tap(self, d):
        """A tap whose press and release straddle a patch still counts.

        The first hand shows the step marks at once. ♥ is pressed and held,
        15 is picked meanwhile (the mark moves to the trump keys), then ♥ is
        let go. A patch that takes a key out of the page between press and
        release, even only to put it back, loses the tap without a trace:
        Chrome sends no click. It used to, at random, when a tap met a mark
        coming in front of the keys. Held with the mouse: a touch held this
        long can turn into a long press, which never clicks.
        """
        self.wait(lambda: d.execute_script(
            "return document.getElementById('bidding-panel').getAnimations().every(a => a.playState !== 'running')"))
        d.execute_cdp_cmd('Emulation.setTouchEmulationEnabled', {'enabled': False})
        try:
            ActionChains(d).move_to_element(d.find_element(By.ID, 'bid-suit-hearts')).click_and_hold().perform()
            d.execute_script("document.getElementById('bid-number-15').click()")
            self.wait(lambda: d.find_elements(By.ID, 'step-trump'))
            ActionChains(d).release().perform()
        finally:
            d.execute_cdp_cmd('Emulation.setTouchEmulationEnabled', {'enabled': True})
        self.wait(lambda: d.find_element(By.ID, 'bid-suit-hearts').get_attribute('aria-pressed') == 'true')
        assert d.find_element(By.ID, 'bid-number-15').get_attribute('aria-pressed') == 'true'
        self.checked.add('held-tap')
        print('PASS a tap held through a patch counts', flush=True)

    def matrix(self, d, phase):
        for w, h in SIZES:
            self.layout(d, phase, w, h)
        self.viewport(d)
        self.checked.add(phase)
        print('PASS viewport matrix:', phase, flush=True)

    def dialog_matrix(self, d, label, fits=False, targets=False):
        for w, h in SIZES:
            self.viewport(d, w, h)
            panel = d.find_element(By.CLASS_NAME, 'game-dialog-panel').rect
            if fits and h >= 568:
                # Short enough to read whole on a phone, without scrolling.
                body = d.execute_script("const b = document.querySelector('.dialog-body'); return [b.scrollHeight, b.clientHeight]")
                assert body[0] <= body[1] + 1, (label, w, h, 'dialog scrolls', body)
            if targets:
                # Every button in the dialog is a whole touch target across the width.
                for e in d.execute_script('''
                  return [...document.querySelectorAll('#game-dialog button')].map(e => {
                    const r = e.getBoundingClientRect();
                    return {name: e.id || e.textContent.trim(), x: r.x, right: r.right, w: r.width, h: r.height};
                  });
                '''):
                    assert e['x'] >= -1 and e['right'] <= w + 1, (label, w, h, 'horizontal', e)
                    assert e['w'] >= 43 and e['h'] >= 43, (label, w, h, 'touch target', e)
            assert panel['x'] >= 0 and panel['x'] + panel['width'] <= w + 1, (label, w, h, panel)
            assert panel['y'] >= 0 and panel['y'] + panel['height'] <= h + 1, (label, w, h, panel)
            assert d.execute_script('''
              const close = document.querySelector('#close-score-overlay');
              const r = close.getBoundingClientRect();
              return close.contains(document.elementFromPoint(r.x + r.width/2, r.y + r.height/2));
            '''), (label, w, h, 'Close is covered')
        self.viewport(d)
        print('PASS dialog matrix:', label, flush=True)

    def enter(self):
        for i in range(4):
            d = get_driver()
            self.drivers.append(d)
            self.viewport(d)
            d.get(self.url + '/play?tab=private' if i == 0 else lobby)
            self.wait(lambda: live_socket_connected(d))
            if i == 0:
                self.click(d, '#create-private-button')
                self.wait(lambda: '/play/private/' in d.current_url)
                lobby = self.lobby = d.current_url
            # Navigation can resolve before the new view has mounted.
            time.sleep(.4)
            # Creating the table seats its creator; everyone else joins.
            if i > 0:
                self.click(d, '#join-queue-button')
            self.wait(lambda: '/game/' in d.current_url or bool(d.find_elements(By.ID, 'leave-queue-button')))
        for d in self.drivers:
            self.wait(lambda: '/game/' in d.current_url and self.state(d).get('phase'))

    def discard_checks(self, d):
        self.matrix(d, 'discard-eight')
        buttons = d.find_elements(By.CSS_SELECTOR, 'button[data-card]')
        for button in buttons:
            self.tap_card(d, button)
            assert button.get_attribute('aria-pressed') == 'true'
            self.tap_card(d, button)
        for button in buttons[:5]:
            self.tap_card(d, button)
        keep = self.selected(d)
        self.tap_card(d, buttons[7])
        assert self.selected(d) == keep
        assert 'Deselect' in d.find_element(By.ID, 'selection-summary').text
        for button in buttons[:5]:
            self.tap_card(d, button)
        buttons[7].send_keys(Keys.SPACE)
        assert len(self.selected(d)) == 1
        buttons[7].send_keys(Keys.SPACE)
        for button in buttons[:3]:
            self.tap_card(d, button)
        assert d.find_element(By.ID, 'confirm-discard-button').text == 'Keep 3 · Discard 5'
        self.layout(d, 'discard-selected', 320, 480)
        self.viewport(d)
        self.capture(d, 'discard-selected-390')
        keep = self.selected(d)
        self.viewport(d, 844, 390)
        assert self.selected(d) == keep
        self.viewport(d)
        self.click(d, '#open-scores')
        self.wait(lambda: bool(d.find_elements(By.ID, 'game-dialog')))
        assert d.execute_script("return document.activeElement.id") == 'close-score-overlay'
        self.dialog_matrix(d, 'scores')
        # A different player's server update must not unlock the modal backdrop.
        other = next(p for p in self.drivers if p != d and self.state(p).get('confirmDiscardClicked') != 'true')
        self.click(other, 'button[data-card]')
        self.click(other, '#confirm-discard-button')
        self.wait(lambda: self.state(other).get('confirmDiscardClicked') == 'true')
        assert d.execute_script("document.querySelector('#open-scores').focus(); return !!document.activeElement.closest('#game-dialog')")
        assert self.selected(d) == keep
        close = d.find_element(By.ID, 'close-score-overlay')
        r = close.rect
        assert r['x'] + r['width'] <= 390 and r['y'] + r['height'] <= 844
        # Reverse tab from Close wraps into the score history, not the table.
        close.send_keys(Keys.SHIFT, Keys.TAB)
        assert d.execute_script("return !!document.activeElement.closest('#game-dialog')")
        self.capture(d, 'scores-390')
        d.switch_to.active_element.send_keys(Keys.ESCAPE)
        self.wait(lambda: not d.find_elements(By.ID, 'game-dialog'))
        assert d.execute_script("return document.activeElement.id") == 'open-scores'
        assert self.selected(d) == keep
        self.click(d, '#open-rules')
        self.wait(lambda: bool(d.find_elements(By.CLASS_NAME, 'quick-rules')))
        self.dialog_matrix(d, 'rules', fits=True)
        self.click(d, '#close-score-overlay')
        self.wait(lambda: not d.find_elements(By.ID, 'game-dialog'))
        for button in d.find_elements(By.CSS_SELECTOR, 'button[data-card][aria-pressed="true"]'):
            self.tap_card(d, button)
        print('PASS selection, keep limit, keyboard, rotation, dialogs', flush=True)

    def play(self):
        deadline = time.monotonic() + 600
        while time.monotonic() < deadline:
            phase = self.state(self.drivers[0]).get('phase')
            if phase == 'Final Scoring':
                for d in self.drivers:
                    self.wait(lambda: self.state(d).get('phase') == 'Final Scoring')
                self.matrix(self.drivers[0], 'final-scoring')
                self.click(self.drivers[0], '[phx-click="exit_game"]')
                self.wait(lambda: '/play' in self.drivers[0].current_url)
                print('PASS complete game and return to lobby', flush=True)
                self.next_game(self.drivers[1:])
                return
            if phase == 'Scoring':
                if 'scoring' not in self.checked:
                    self.layout(self.drivers[0], 'scoring', 390, 844)
                    self.checked.add('scoring')
                time.sleep(.1)
                continue
            if phase == 'Discard':
                if 'discard-eight' not in self.checked:
                    winner = self.wait(lambda: next((d for d in self.drivers if len(d.find_elements(By.CSS_SELECTOR, 'button[data-card]')) == 8), None))
                    self.discard_checks(winner)
                for d in self.drivers:
                    state = self.state(d)
                    if state.get('phase') != 'Discard' or state.get('confirmDiscardClicked') == 'true':
                        continue
                    cards = d.find_elements(By.CSS_SELECTOR, 'button[data-card]')
                    if len(cards) == 8 and 'discard-eight' not in self.checked:
                        self.discard_checks(d)
                    elif len(cards) == 5 and 'discard-five' not in self.checked:
                        self.matrix(d, 'discard-five')
                    cards = d.find_elements(By.CSS_SELECTOR, 'button[data-card]')
                    for card in cards[:5]:
                        self.tap_card(d, card)
                    self.wait(lambda: len(self.selected(d)) == 5)
                    self.click(d, '#confirm-discard-button')
                    self.wait(lambda: self.state(d).get('confirmDiscardClicked') == 'true' or self.state(d).get('phase') != 'Discard')
                continue
            current = next((d for d in self.drivers if self.state(d).get('currentTurn') == 'true'), None)
            if current is None:
                time.sleep(.05)
                continue
            state = self.state(current)
            if state.get('phase') == 'Bidding':
                if 'bidding' not in self.checked:
                    self.matrix(current, 'bidding')
                if state.get('currentBid') != '0' and 'bidding-standing' not in self.checked:
                    self.matrix(current, 'bidding-standing')
                if state.get('currentBid') == '0' or state.get('bagged') == 'true':
                    if 'held-tap' not in self.checked and current.find_elements(By.ID, 'step-bid'):
                        self.held_tap(current)
                    else:
                        self.click(current, '[phx-value-bid-number="15"]')
                        self.click(current, '[phx-value-bid-suit="hearts"]')
                    if 'bidding-selected' not in self.checked:
                        self.wait(lambda: current.find_element(By.ID, 'confirm-bid-button').is_enabled())
                        self.matrix(current, 'bidding-selected')
                    self.click(current, '#confirm-bid-button')
                else:
                    self.click(current, '#pass-bid-button')
                    self.wait(lambda: 'Confirm Pass' in current.find_element(By.ID, 'confirm-bid-button').text)
                    self.click(current, '#confirm-bid-button')
                self.wait(lambda: self.state(current).get('currentTurn') != 'true' or self.state(current).get('phase') != 'Bidding')
            elif state.get('phase') == 'Playing':
                if 'playing' not in self.checked:
                    self.matrix(current, 'playing')
                if 'playing-trick' not in self.checked and len(current.find_elements(By.CSS_SELECTOR, '#table img')) == 3:
                    # The fourth player has not moved yet, so this trick stays
                    # put while we check actual played cards at every size.
                    self.matrix(current, 'playing-trick')
                if 'reconnect' not in self.checked:
                    self.click(current, 'button[data-card]:not(:disabled)')
                    assert len(self.selected(current)) == 1
                    current.execute_script('window.liveSocket.disconnect()')
                    self.wait(lambda: not live_socket_connected(current))
                    self.wait(lambda: current.find_element(By.ID, 'play-card-button').get_attribute('disabled') is not None)
                    current.execute_script('window.liveSocket.connect()')
                    self.wait(lambda: live_socket_connected(current))
                    self.wait(lambda: self.selected(current) == [])
                    for close in current.find_elements(By.CSS_SELECTOR, '#flash-info button'):
                        close.click()
                    self.checked.add('reconnect')
                    print('PASS socket disconnect and reconnect clears stale selection', flush=True)
                    continue

                cards = current.find_elements(By.CSS_SELECTOR, 'button[data-card]:not(:disabled)')
                if not cards:
                    time.sleep(.05)
                    continue
                version = current.find_element(By.ID, 'player-hand').get_attribute('data-selection-version')
                # Turn broadcasts reach the four browsers at different times.
                # A patch may legitimately clear selection between a tap and
                # confirmation. Re-enter the main loop on a new hand version;
                # retry selection only, and submit the move at most once.
                def select_and_confirm():
                    hand = current.find_element(By.ID, 'player-hand')
                    if hand.get_attribute('data-selection-version') != version:
                        return 'changed'
                    if not self.selected(current):
                        available = current.find_elements(By.CSS_SELECTOR, 'button[data-card]:not(:disabled)')
                        if available:
                            self.tap_card(current, available[0])
                        return False
                    action = current.find_element(By.ID, 'play-card-button')
                    if not action.is_enabled():
                        return False
                    if 'playing-selected' not in self.checked:
                        self.capture(current, 'playing-selected-390')
                        self.checked.add('playing-selected')
                    action.click()
                    return 'submitted'

                if self.wait(select_and_confirm) == 'changed':
                    continue
                self.wait(lambda: self.state(current).get('phase') != 'Playing' or current.find_element(By.ID, 'player-hand').get_attribute('data-selection-version') != version)
        raise AssertionError('Game did not finish in ten minutes')

    def partners(self, d):
        """Picks another pairing in Partners, and returns the new partner's name."""
        self.click(d, '#partners-button')
        self.wait(lambda: bool(d.find_elements(By.ID, 'partner-options')))
        assert d.execute_script("return document.activeElement.id") == 'close-score-overlay'
        options = d.find_elements(By.CSS_SELECTOR, '.partner-option')
        chosen = [o.get_attribute('aria-pressed') for o in options]
        assert sorted(chosen) == ['false', 'false', 'true'], chosen
        self.dialog_matrix(d, 'partners', fits=True, targets=True)
        self.capture(d, 'partners-390')
        option = d.find_element(By.CSS_SELECTOR, '.partner-option[aria-pressed="false"]')
        option_id, partner = option.get_attribute('id'), option.get_attribute('data-partner')
        self.click(d, f'#{option_id}')
        self.wait(lambda: d.find_element(By.ID, option_id).get_attribute('aria-pressed') == 'true')
        assert len(d.find_elements(By.CSS_SELECTOR, '.partner-option[aria-pressed="true"]')) == 1
        self.dialog_matrix(d, 'partners-traded', fits=True, targets=True)
        self.capture(d, 'partners-traded-390')
        self.click(d, '#close-score-overlay')
        self.wait(lambda: not d.find_elements(By.ID, 'game-dialog'))
        # The pairs on the table show the new partner beside the player, and
        # the change takes back any Next game tapped before it.
        mine = d.find_element(By.CSS_SELECTOR, '.next-pairs .seat-pair:first-child').text
        assert partner in mine, mine
        assert d.find_element(By.ID, 'next-game-button').get_attribute('aria-pressed') == 'false'
        self.matrix(d, 'final-scoring-partner')
        print('PASS partners traded for the next game', flush=True)
        return partner

    def latecomer(self, stayed):
        """Someone opens the table's link and takes the open seat at once."""
        late = get_driver()
        self.drivers.append(late)
        self.viewport(late)
        late.get(self.lobby)
        self.wait(lambda: live_socket_connected(late))
        self.click(late, 'button.seat-open')
        self.wait(lambda: late.current_url == stayed.current_url)
        self.wait(lambda: bool(late.find_elements(By.ID, 'next-game-button')))
        self.matrix(late, 'final-scoring-latecomer')
        print('PASS latecomer seated at the final scores', flush=True)
        return late

    def next_game(self, stayed):
        """The players still at the finished table go on to its next game together."""
        finished = stayed[0].current_url
        late = self.latecomer(stayed[0])
        partner = self.partners(stayed[0])
        stayed = stayed + [late]
        # Everyone at the table taps Next game; the last tap starts it.
        for d in stayed[:-1]:
            self.click(d, '#next-game-button')
            self.wait(lambda: d.find_element(By.ID, 'next-game-button').get_attribute('aria-pressed') == 'true')
        self.matrix(stayed[0], 'final-scoring-ready')
        self.click(stayed[-1], '#next-game-button')
        self.wait(lambda: len({d.current_url for d in stayed}) == 1
                  and '/game/' in stayed[0].current_url and stayed[0].current_url != finished)
        self.wait(lambda: all(self.state(d).get('phase') == 'Bidding' for d in stayed))
        # The table marks the partner's seat, across from the player.
        seat = stayed[0].find_element(By.ID, 'seat-chip-2')
        assert 'partner' in seat.text, seat.text
        assert seat.find_element(By.CLASS_NAME, 'seat-name-text').get_attribute('title') == partner, seat.text
        self.capture(stayed[0], 'next-game')
        print('PASS next game at the same table, with the partner chosen', flush=True)

    def run(self):
        try:
            self.enter()
            self.play()
        except Exception:
            for i, d in enumerate(self.drivers):
                self.capture(d, f'failure-{i}')
                (self.out / f'failure-{i}.html').write_text(d.page_source)
            raise
        finally:
            (self.out / 'measurements.json').write_text(json.dumps(self.measurements, indent=2))
            for d in self.drivers:
                d.quit()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--url', default='http://localhost:4000')
    parser.add_argument('--out', type=Path, default=Path('artifacts/mobile'))
    args = parser.parse_args()
    MobileCheck(args.url, args.out).run()
