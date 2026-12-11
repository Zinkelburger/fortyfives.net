// Logs the taps at a game table: what each landed on, where on the screen
// and whether it did anything. They go to the server in small batches over
// the LiveView socket (see Website45sV3.Analytics), where a game's
// timeline lists them between the game's own events. Nothing is sent when
// nobody tapped, and the server can switch the log off with
// data-taps="false".
//
// This replaced a film of the page (rrweb): the server already knows what
// the table showed, so the taps were the only part it could not work out.
import {describeClick} from "./click_label.mjs"

export function createTapLog() {
  // One table logs at a time. After Next game the new table's hook can
  // mount before the old one is destroyed: the old one sends what it has
  // and ends when the new one starts, so no tap is logged twice.
  let current = null

  return {
    // What the server pays for is the batch, a synced database write, not
    // its size (docs/table-redraw.md, "What it saves"), so taps wait up to
    // 30 s. A page that is hidden or left sends what it has at once.
    FLUSH_MS: 30000,
    MAX_TAPS: 200,

    mounted() {
      this.live = true
      this.start()
    },

    // Taps on a table that has lost its server are the ones worth having:
    // they are kept and sent once it is back.
    disconnected() {
      this.live = false
    },

    reconnected() {
      this.live = true
      if (this.onClick) this.flush()
      else this.start()
    },

    start() {
      if (this.onClick || this.el.dataset.taps !== "true") return
      if (current && current !== this) current.stop(true)
      current = this
      this.taps = []
      this.onClick = (event) => this.logClick(event)
      document.addEventListener("click", this.onClick, {capture: true})
      this.onHide = () => {
        if (document.visibilityState === "hidden") this.flush()
      }
      document.addEventListener("visibilitychange", this.onHide)
      this.timer = setInterval(() => this.flush(), this.FLUSH_MS)
    },

    // The server sets data-taps="false" once it stops taking batches (the
    // log hit its cap, or the day's budget is spent).
    updated() {
      if (this.onClick && this.el.dataset.taps !== "true") this.stop(false)
    },

    logClick(event) {
      const target = event.target instanceof Element ? event.target : null
      if (!target) return
      const {interactive, el, phx, text} = describeClick(target)
      const card = target.closest("[data-card-value], [data-card]")
      const phase = this.el.dataset.phase
      const auto = this.el.dataset.autoPlaying === "true"
      const paused = this.el.dataset.paused === "true"
      // Cards only respond while discarding or playing, no bot has the
      // seat and the game is not paused (see CardSelection.locked); a click
      // on one at any other time is a dead click even though the card is a
      // button.
      const cardsLocked = auto || paused || !["Discard", "Playing"].includes(phase)
      if (this.taps.length >= this.MAX_TAPS) {
        if (!this.live) return
        this.flush()
      }
      this.taps.push({
        ts: Date.now(),
        // What was clicked, as a short selector-ish label.
        el,
        phx,
        card: card ? (card.dataset.cardValue || card.dataset.card) : null,
        text,
        // A click that does nothing: the classic "I thought that did something".
        dead: !interactive || (card !== null && cardsLocked),
        phase,
        turn: this.el.dataset.currentTurn === "true",
        auto,
        paused,
        // Where on the screen, in CSS pixels from the window's top left.
        x: Math.round(event.clientX),
        y: Math.round(event.clientY),
      })
    },

    flush() {
      if (!this.live || !this.taps || this.taps.length === 0) return
      const taps = this.taps
      this.taps = []
      try {
        this.pushEvent("taps", {
          taps,
          // `now` lets the server put the tap times on its own clock.
          now: Date.now(),
          device: /Mobi|Android|iPhone|iPad/.test(navigator.userAgent) ? "mobile" : "desktop",
          w: window.innerWidth,
          h: window.innerHeight,
        })
      } catch (_error) {
        // The view is gone (navigation); its last taps are lost.
      }
    },

    // Ends the log; `flush` says whether to send what is held (leaving the
    // page) or drop it (the server stopped listening).
    stop(flush) {
      if (!this.onClick) return
      clearInterval(this.timer)
      document.removeEventListener("click", this.onClick, {capture: true})
      document.removeEventListener("visibilitychange", this.onHide)
      this.onClick = null
      if (flush) this.flush()
      if (current === this) current = null
      this.taps = []
    },

    destroyed() {
      this.stop(true)
      this.live = false
    },
  }
}
