// Records the game page with rrweb (DOM, clicks, sampled mouse movement)
// and ships the events to the server in batches over the LiveView socket,
// where they are stored gzipped (see Website45sV3.Analytics). Only the game
// page is recorded, inputs are masked, and the server can switch recording
// off with data-record="false". Each click is also described (what was
// clicked, did it do anything) and sent alongside the batch, which is what
// the analysis reads: rrweb's own click events only carry node ids.
import {describeClick} from "./click_label.mjs"

//
// `loadRecord(el)` gives rrweb's `record`, or a promise of it: app.js loads
// rrweb as its own script the first time a table records, so no other page
// downloads it.
export const UNRECORDED = ".card-motion-layer, .phase-ghosts"

export function createSessionRecorder(loadRecord) {
  // rrweb records one page at a time. After Next game the new table's hook
  // can mount before the old one is destroyed: the old recording ends when
  // the new one starts, so its late destroy cannot stop the new one.
  let current = null
  let record = null

  return {
    FLUSH_MS: 10000,
    MAX_BUFFER: 400,

    mounted() {
      this.live = true
      this.start()
    },

    // LiveView retains the hook across a reconnect, but the new server view
    // has no replay identity. Start a new stream with metadata and a full DOM.
    disconnected() {
      this.live = false
      this.stop(false)
    },

    reconnected() {
      this.live = true
      this.start()
    },

    start() {
      if (this.stopRecording || this.loading || this.el.dataset.record !== "true") return
      if (!record) {
        const loaded = loadRecord(this.el)
        if (typeof loaded !== "function") {
          // Start once rrweb is here, unless the view went away meanwhile.
          // A failed load leaves this table unrecorded.
          this.loading = true
          Promise.resolve(loaded).then(fn => {
            this.loading = false
            if (typeof fn !== "function") return
            record = fn
            if (this.live) this.start()
          }, () => { this.loading = false })
          return
        }
        record = loaded
      }
      if (current && current !== this) current.stop(true)
      current = this
      this.seq = 0
      this.buffer = []
      this.clicks = []
      this.stopRecording = record({
        emit: (event) => {
          this.buffer.push(event)
          if (this.buffer.length >= this.MAX_BUFFER) this.flush()
        },
        maskAllInputs: true,
        slimDOMOptions: "all",
        // The copies made for a card's glide and a phase's fade
        // (card_motion.mjs, phase_motion.mjs) are a third of everything a
        // table adds to its page, and a recording does not carry their
        // motion: on playback they only sat still. Left out, the table
        // under them plays back as it was.
        blockSelector: UNRECORDED,
        sampling: {mousemove: 50, mouseInteraction: true, scroll: 150, input: "last"},
      })
      this.onClick = (event) => this.logClick(event)
      document.addEventListener("click", this.onClick, true)
      this.onVisibility = () => {
        if (document.visibilityState === "hidden") this.flush()
      }
      document.addEventListener("visibilitychange", this.onVisibility)
      this.timer = setInterval(() => this.flush(), this.FLUSH_MS)
      this.flush()
    },

    // The server sets data-record="false" once it stops accepting batches
    // (the recording hit its cap, or storing it failed). Stop then, rather
    // than recording on and shipping batches it will only discard.
    updated() {
      if (this.stopRecording && this.el.dataset.record !== "true") this.stop(false)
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
      const click = {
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
      }
      // With the batch for the timeline, and in the recording for the
      // player (rrweb throws if it is not recording).
      this.clicks.push({ts: Date.now(), ...click})
      try {
        record.addCustomEvent("click", click)
      } catch (_error) {
        // The timeline still has the click.
      }
    },

    flush() {
      if (!this.buffer || this.buffer.length === 0) return
      const events = this.buffer
      const clicks = this.clicks
      this.buffer = []
      this.clicks = []
      // `now` lets the server put the click times on its own clock.
      const payload = {seq: this.seq++, data: JSON.stringify(events), clicks, now: Date.now()}
      if (payload.seq === 0) {
        payload.device = /Mobi|Android|iPhone|iPad/.test(navigator.userAgent) ? "mobile" : "desktop"
        payload.w = window.innerWidth
        payload.h = window.innerHeight
      }
      try {
        this.pushEvent("replay_chunk", payload)
      } catch (_error) {
        // The view is gone (navigation, disconnect); the tail of the
        // recording is lost, which is fine.
      }
    },

    // Ends the recording; `flush` says whether to ship what is buffered
    // (leaving the page) or drop it (the server stopped listening).
    stop(flush) {
      if (!this.stopRecording) return
      clearInterval(this.timer)
      document.removeEventListener("click", this.onClick, true)
      document.removeEventListener("visibilitychange", this.onVisibility)
      if (flush) this.flush()
      this.stopRecording()
      this.stopRecording = null
      if (current === this) current = null
      this.buffer = []
      this.clicks = []
    },

    destroyed() {
      this.live = false
      if (this.stopRecording) this.stop(true)
    },
  }
}
