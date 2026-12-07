// Browser entry point: connects the LiveView socket and registers the
// client-side hooks the game and lobby pages rely on (card selection,
// Turnstile, the private-lobby share link, and flash auto-dismissal).

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import topbar from "../vendor/topbar"
import {CardSelection} from "./card_selection.mjs"
import {createClientErrors} from "./client_errors.mjs"
import {CardMotion, cardMotionPatches} from "./card_motion.mjs"
import {Deal, dealPatches} from "./deal.mjs"
import {TurnClock} from "./turn_clock.mjs"
import {PauseClock} from "./pause_clock.mjs"
import {ScoringCountdown} from "./scoring_countdown.mjs"
import {ResumeAnywhere} from "./resume_anywhere.mjs"
import {TurnAttention} from "./turn_attention.mjs"
import {PhaseMotion, phasePatches} from "./phase_motion.mjs"
import {CoachMemory} from "./coach_memory.mjs"
import {Celebrate} from "./confetti.mjs"
import {Turnstile} from "./turnstile_hook.mjs"
import {RulesNav} from "./rules_nav.mjs"
import {HandReplay} from "./hand_replay.mjs"
import {KeepDeal} from "./keep_deal.mjs"
import {PlayReasons} from "./play_reasons.mjs"
import {createAnalysisNet} from "./analysis_net.mjs"
import {MoveTree, KeepInView} from "./move_tree.mjs"
import {createSessionRecorder} from "./session_recorder.mjs"
import {createArrival} from "./arrival.mjs"
import {createPageSignals} from "./page_signals.mjs"

let csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")

let Hooks = {};

Hooks.Turnstile = Turnstile;

// Copies text to the clipboard. `navigator.clipboard` only exists in secure
// contexts (https / localhost), so plain-http deployments fall back to the
// legacy selection-based copy instead of throwing.
function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) {
    return navigator.clipboard.writeText(text)
  }

  return new Promise((resolve, reject) => {
    const textarea = document.createElement("textarea")
    textarea.value = text
    textarea.setAttribute("readonly", "")
    textarea.style.position = "fixed"
    textarea.style.opacity = "0"
    document.body.appendChild(textarea)
    textarea.select()
    let copied = false
    try {
      copied = document.execCommand("copy")
    } finally {
      document.body.removeChild(textarea)
    }
    copied ? resolve() : reject(new Error("copy unsupported"))
  })
}

Hooks.CopyShareLink = {
  mounted() {
    this.copy = () => {
      const shareLink = document.getElementById("share_link")
      if (!shareLink) return

      copyText(shareLink.dataset.url || shareLink.textContent.trim())
        .then(() => {
          this.el.classList.add("copied")
          this.timeout = setTimeout(() => this.el.classList.remove("copied"), 1500)
        })
        .catch(() => {
          // Leave the URL selectable so the user can copy it by hand.
          const range = document.createRange()
          range.selectNodeContents(shareLink)
          const selection = window.getSelection()
          selection.removeAllRanges()
          selection.addRange(range)
        })
    }

    this.el.addEventListener("click", this.copy)
  },
  destroyed() {
    this.el.removeEventListener("click", this.copy)
    if (this.timeout) clearTimeout(this.timeout)
  },
}

Hooks.CardSelection = CardSelection
Hooks.ResumeAnywhere = ResumeAnywhere
Hooks.CardMotion = CardMotion
Hooks.Deal = Deal
Hooks.TurnClock = TurnClock
Hooks.TurnAttention = TurnAttention
Hooks.PhaseMotion = PhaseMotion
Hooks.CoachMemory = CoachMemory
Hooks.Celebrate = Celebrate

// Clicks a flash message away when its bar has drained. The bar is a CSS
// animation (smooth, and paused while the pointer is over the notice), so
// the notice closes on its animationend. Only real, visible flashes get
// this hook (see CoreComponents.flash/1); the hidden connection notices
// must not dismiss themselves.
Hooks.AutoDismissFlash = {
  mounted() {
    const bar = this.el.querySelector('.progress-bar');
    if (!bar) return;
    bar.addEventListener('animationend', () => this.el.click(), { once: true });
  }
};

Hooks.ScoringCountdown = ScoringCountdown
Hooks.PauseClock = PauseClock
Hooks.RulesNav = RulesNav
// Listens from the start; the hook is in the app layout, on every page.
Hooks.ClientErrors = createClientErrors().hook
Hooks.HandReplay = HandReplay
Hooks.KeepDeal = KeepDeal
Hooks.PlayReasons = PlayReasons

Hooks.GameDialog = {
  mounted() {
    this.opener = document.activeElement
    // Native modal inertness survives LiveView patches to the game behind it.
    this.el.showModal()
    this.cancel = event => {
      event.preventDefault()
      this.pushEvent('close_game_dialog', {})
    }
    this.el.addEventListener('cancel', this.cancel)
    this.previousOverflow = document.body.style.overflow
    document.body.style.overflow = 'hidden'
    this.trap = event => {
      if (event.key !== 'Tab') return
      const controls = [...this.el.querySelectorAll('button:not(:disabled), a[href], [tabindex="0"]')]
      const first = controls[0], last = controls[controls.length - 1]
      if (event.shiftKey && document.activeElement === first) {
        event.preventDefault(); last.focus()
      } else if (!event.shiftKey && document.activeElement === last) {
        event.preventDefault(); first.focus()
      }
    }
    this.el.addEventListener('keydown', this.trap)
    this.el.querySelector('#close-score-overlay').focus()
  },
  updated() {
    if (!this.el.open) this.el.showModal()
  },
  destroyed() {
    this.el.close()
    this.el.removeEventListener('cancel', this.cancel)
    document.body.style.overflow = this.previousOverflow
    this.el.removeEventListener('keydown', this.trap)
    if (this.opener?.isConnected) this.opener.focus()
  },
}

// The private table's whole address; the page shows it without the scheme.
const shareUrl = () => {
  const link = document.getElementById('share_link')
  return link ? link.dataset.url || link.textContent.trim() : location.href
}

Hooks.ShareGame = {
  mounted() {
    this.el.hidden = !navigator.share
    this.share = async () => {
      try {
        await navigator.share({title: 'Play Forty Fives', url: shareUrl()})
      } catch (_) { /* Dismissal leaves the Copy action available. */ }
    }
    this.el.addEventListener('click', this.share)
  },
  updated() { this.el.hidden = !navigator.share },
  destroyed() { this.el.removeEventListener('click', this.share) },
}

// rrweb comes in its own script (js/recorder.js), loaded the first time a
// table records; the table names its digested URL in data-recorder.
let rrwebLoad = null
function loadRrweb(el) {
  if (window.rrwebRecord) return window.rrwebRecord
  if (!rrwebLoad) {
    rrwebLoad = new Promise((resolve, reject) => {
      const script = document.createElement("script")
      script.src = el.dataset.recorder
      script.async = true
      script.onload = () => resolve(window.rrwebRecord)
      script.onerror = () => { rrwebLoad = null; script.remove(); reject(new Error("recorder")) }
      document.head.appendChild(script)
    })
  }
  return rrwebLoad
}
Hooks.SessionRecorder = createSessionRecorder(loadRrweb)

// Analysis board: the value networks run here, not on the server.
Hooks.AnalysisNet = createAnalysisNet()

// Analysis board: ←/→ step through the line, Home/End jump to its ends,
// ↑/↓ switch to another line at the nearest fork, Escape closes the move menu.
Hooks.AnalysisKeys = {
  mounted() {
    this.onKey = event => {
      if (event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey) return
      if (!['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home', 'End', 'Escape'].includes(event.key)) return
      const target = event.target
      if (target.closest('input, select, textarea, dialog')) return
      // ↑/↓ scroll the page unless there is another line to switch to.
      const lines = event.key === 'ArrowUp' || event.key === 'ArrowDown'
      if (lines && this.el.dataset.switchLines !== 'true') return
      if (event.key !== 'Escape') event.preventDefault()
      this.pushEvent('key', {key: event.key})
    }
    window.addEventListener('keydown', this.onKey)
  },
  destroyed() { window.removeEventListener('keydown', this.onKey) },
}

Hooks.MoveTree = MoveTree
Hooks.KeepInView = KeepInView

// Copies the button's `data-url`, or else the page's own address (which
// holds the whole analysis game).
Hooks.CopyPageLink = {
  mounted() {
    this.label = this.el.textContent
    this.copy = () => {
      const url = this.el.dataset.url || window.location.href
      copyText(url)
        .then(() => {
          this.el.textContent = 'Copied'
          this.timer = setTimeout(() => { this.el.textContent = this.label }, 1500)
          if (this.el.dataset.track) this.pushEvent(this.el.dataset.track, {})
        })
        .catch(() => window.prompt('Copy this link', url))
    }
    this.el.addEventListener('click', this.copy)
  },
  destroyed() { this.el.removeEventListener('click', this.copy); clearTimeout(this.timer) },
}

// The name a player without an account goes by stays on their device:
// the lobby saves it (QueueLive's name form) and reads it on connect.
const NAME_KEY = "ff_name"

function storedName() {
  try { return localStorage.getItem(NAME_KEY) || "" } catch (_error) { return "" }
}

Hooks.StoreName = {
  mounted() {
    this.handleEvent("store-name", ({name}) => {
      try {
        if (name) localStorage.setItem(NAME_KEY, name)
        else localStorage.removeItem(NAME_KEY)
      } catch (_error) {}
    })
  }
}

// Viewport, referrer and how the page was reached (arrival.mjs) feed the
// site analytics (Website45sV3Web.SiteTracking).
// A function, so a page joined later in the visit sends the name saved since.
const arrival = createArrival()
// What only the browser sees of a page: hidden, left, never connected
// (page_signals.mjs). The hook is in the app layout, on every page.
Hooks.PageSignals = createPageSignals().hook
let liveSocket = new LiveSocket("/live", Socket, {
  params: () => ({
    _csrf_token: csrfToken,
    _vw: window.innerWidth,
    _vh: window.innerHeight,
    _ref: document.referrer,
    _name: storedName(),
    ...arrival.params()
  }),
  hooks: Hooks,
  // Card motion reads the table around every patch (card_motion.mjs); the
  // deal looks for cards the hand's own patch brings (deal.mjs); parts of
  // the table that come and go with the phase fade (phase_motion.mjs).
  dom: {
    onPatchStart: container => {
      cardMotionPatches.onPatchStart(container)
      phasePatches.onPatchStart(container)
    },
    onPatchEnd: container => {
      cardMotionPatches.onPatchEnd(container)
      dealPatches.onPatchEnd(container)
      phasePatches.onPatchEnd(container)
    },
  }
})

arrival.watch(liveSocket.socket)

// A deploy moved the site to the other copy of the app (Website45sV3.Slot):
// load the page again, or the handoff URL the server sent.
window.addEventListener("phx:ff-reload", e => window.location.replace(e.detail.to || window.location.href))

// Progress bar for live navigation and form submits only. Not for "initial"
// (the socket joining a page the server already rendered: nothing on screen
// waits for it, and on a phone the join often outlasts the 300 ms delay) nor
// "error" (a lost connection, which the reconnecting flash already shows and
// which kept the bar up until the socket came back).
const BAR_KINDS = new Set(["patch", "redirect", "element"])
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", e => {
  if (BAR_KINDS.has(e.detail?.kind)) topbar.show(300)
})
window.addEventListener("phx:page-loading-stop", _e => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket
