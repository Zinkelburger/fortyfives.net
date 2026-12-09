// The rules page (/rules) knows which section is being read. The page is in
// parts that hold sections; every contents list marks the link of the one
// being read (aria-current) and of the part it is in (data-within). On
// narrow screens a Contents bar stays at the top of the window: it names
// the section being read, and a tap opens the list. The Print button prints
// the page. Without this script the wide screen's rail is a plain list of
// links.
//
// It also tells the site analytics how far down the reader got (the
// server's ClientEvents): each section further than any before that they
// stop on, the contents links they tap, and the Print button.

// How far below the top of the window a heading counts as reached.
const READING_LINE = 24
// The page's opening (title, lead and table) is being read while the first
// part's top is further down the window than this share of its height.
const OPENING = 0.4
// How long the reader stays on a section before it counts as read to:
// scrolling past does not.
const DWELL_MS = 1500
// The parts app.css leaves unlaid-out until the reader nears them
// (content-visibility: auto) are laid out after the page opens, one at a
// time while the browser is idle (see reveal).
const SHOWN_STYLE = 'learn-shown'

// The index of the section being read: the last whose top has reached the
// reading line, or the first while none has.
export function currentIndex(tops, line) {
  let current = 0
  tops.forEach((top, index) => { if (top <= line) current = index })
  return current
}

// A disclosure hides its contents, except for its own summary.
function closedDisclosure(target) {
  const details = target?.parentElement?.closest('details:not([open])')
  if (details && target.closest('summary')?.parentElement === details) {
    return details.parentElement?.closest('details:not([open])')
  }
  return details
}

function revealDisclosures(target) {
  const details = closedDisclosure(target)
  if (!details) return false
  details.open = true
  revealDisclosures(target)
  return true
}

// Where an exercise may show in the window: under the Contents bar and
// clear of the bottom (its scroll margins in app.css).
function room(play) {
  const margins = getComputedStyle(play)
  return {
    top: parseFloat(margins.scrollMarginTop) || 0,
    bottom: window.innerHeight - (parseFloat(margins.scrollMarginBottom) || 0),
  }
}

export const RulesNav = {
  mounted() {
    const el = this.el
    this.sections = [...el.querySelectorAll('[data-rules-section]')]
    this.links = [...el.querySelectorAll('a[data-section]')]
    this.bar = el.querySelector('.learn-bar')
    this.toggle = el.querySelector('.learn-bar-toggle')
    this.label = el.querySelector('.learn-bar-current')
    this.list = el.querySelector('.learn-bar-list')
    this.open = false
    this.current = null
    // The first section is where the page opens; the page view covers it.
    this.furthest = 0
    this.openedAt = Date.now()

    this.onScroll = () => {
      if (this.frame) return
      this.frame = requestAnimationFrame(() => { this.frame = null; this.update() })
    }
    this.onClick = event => {
      // What was tapped in an exercise keeps its place when the page moves
      // to show what the tap added (see updated).
      const tapped = event.target.closest?.('.play button, .play a')
      if (tapped) this.tapped = tapped
      if (event.defaultPrevented) return
      const anchor = event.target.closest?.('a[href^="#"]')
      const modified = event.metaKey || event.ctrlKey || event.shiftKey || event.altKey
      let target = null
      if (anchor && !modified) {
        // Wait for LiveView to open the next exercise before moving the page.
        if (anchor.matches?.('.play-next[phx-click]')) event.preventDefault()
        else {
          target = this.target(anchor.hash)
          revealDisclosures(target)
          this.openExercise(target)
          this.layOut()
        }
      }
      if (event.target.closest?.('[data-print]')) {
        this.track('rules_print', {})
        return window.print()
      }
      const link = event.target.closest?.('a[data-section]')
      if (link) {
        const from = link.closest('.learn-bar') ? 'bar' : 'rail'
        this.track('rules_jump', {section: link.dataset.section, from})
      }
      if (this.toggle.contains(event.target)) return this.setOpen(!this.open)
      // A section picked from the bar's list, or a tap anywhere else, closes it.
      if (this.open) this.setOpen(false)
      if (target && link) {
        if (target.tabIndex < 0) target.tabIndex = -1
        target.focus({preventScroll: true})
      }
    }
    this.onKey = event => {
      if (event.key !== 'Escape' || !this.open) return
      this.setOpen(false)
      this.toggle.focus()
    }

    window.addEventListener('scroll', this.onScroll, {passive: true})
    window.addEventListener('resize', this.onScroll)
    document.addEventListener('click', this.onClick)
    document.addEventListener('keydown', this.onKey)
    document.addEventListener('toggle', this.onScroll, true)
    // Back, Forward or a typed #section move to a heading too. The browser
    // jumps before these events, over guessed heights; once they are real
    // the heading is kept where it was on screen. (Chrome and Firefox do
    // that themselves, scroll anchoring; Safari does not.)
    this.onHash = () => {
      const target = this.target()
      const before = target?.getBoundingClientRect().top
      const opened = revealDisclosures(target)
      this.openExercise(target)
      const laidOut = this.layOut()
      if (opened) return target.scrollIntoView({behavior: 'instant'})
      if (!laidOut || !target) return
      const moved = target.getBoundingClientRect().top - before
      if (Math.abs(moved) <= 1) return
      // 'instant' beats the page's smooth scrolling; older Safari rejects it.
      try { window.scrollBy({top: moved, behavior: 'instant'}) } catch (_error) { window.scrollBy(0, moved) }
    }
    window.addEventListener('hashchange', this.onHash)
    window.addEventListener('popstate', this.onHash)
    this.handleEvent('rules:play-along-next', ({id}) => this.goTo(id))
    this.handleEvent('rules:play-along-shown', ({id}) => this.show(id))
    this.onBeforePrint = () => {
      if (this.printDisclosures) return
      this.printDisclosures = this.el.querySelectorAll('details.learn-disclosure:not([open])')
      this.printDisclosures.forEach(details => { details.open = true })
    }
    this.onAfterPrint = () => {
      this.printDisclosures?.forEach(details => { details.open = false })
      this.printDisclosures = null
    }
    window.addEventListener('beforeprint', this.onBeforePrint)
    window.addEventListener('afterprint', this.onAfterPrint)
    this.update()
    // Opened at a section (a shared link, a search result): every height
    // above it should be real, not a guess. The reader may have scrolled on
    // since the browser's jump, so the heading keeps its place on screen
    // rather than being brought back to the top.
    if (window.location?.hash) this.onHash()
    else this.reveal()
  },

  // One rule for every tap in an open exercise (a play-along), whatever it
  // was: if the server's answer made the exercise taller and it now ends
  // under the window, the page moves just far enough to show its end. What
  // was tapped stays under the bar; if the tap took that away, the table
  // does. An exercise that did not grow, or that was only just opened (see
  // show), moves nothing here.
  beforeUpdate() {
    const play = this.el.querySelector('.play-open')
    this.playWas = play ? {id: play.id, height: play.getBoundingClientRect().height} : null
  },

  updated() {
    const was = this.playWas
    this.playWas = null
    const play = was && document.getElementById(was.id)
    if (!play?.classList.contains('play-open')) return
    const box = play.getBoundingClientRect()
    if (box.height <= was.height + 1) return
    const {top, bottom} = room(play)
    const kept = this.tapped?.isConnected && play.contains(this.tapped)
      ? this.tapped
      : play.querySelector('.play-table') || play
    const by = Math.min(box.bottom - bottom, kept.getBoundingClientRect().top - top)
    if (by > 1) window.scrollBy({top: by})
  },

  destroyed() {
    this.gone = true
    document.getElementById?.(SHOWN_STYLE)?.remove()
    window.removeEventListener('hashchange', this.onHash)
    window.removeEventListener('popstate', this.onHash)
    window.removeEventListener('scroll', this.onScroll)
    window.removeEventListener('resize', this.onScroll)
    window.removeEventListener('beforeprint', this.onBeforePrint)
    window.removeEventListener('afterprint', this.onAfterPrint)
    document.removeEventListener('click', this.onClick)
    document.removeEventListener('keydown', this.onKey)
    document.removeEventListener('toggle', this.onScroll, true)
    if (this.frame) cancelAnimationFrame(this.frame)
    clearTimeout(this.dwell)
  },

  // Parts away from the window are not laid out when the page opens
  // (content-visibility in app.css): that was most of the work of opening
  // /rules on a phone. Until a part is laid out its height is a guess, which
  // throws off a jump to a heading, the scrollbar and how far down the
  // reader is. So once the page is open the parts are laid out one per
  // idle moment (each is under 50 ms on a slow phone, all at once is not),
  // and a jump lays out whatever is left first. What is laid out is noted in
  // a <style> in <head>, which LiveView's patches never touch.
  shown() {
    let style = document.getElementById(SHOWN_STYLE)
    if (!style) {
      style = document.createElement('style')
      style.id = SHOWN_STYLE
      document.head.appendChild(style)
    }
    return style
  },

  reveal() {
    const idle = window.requestIdleCallback || (fn => setTimeout(fn, 50))
    const next = () => {
      if (this.gone || this.laidOut) return
      const part = this.sections.find(section =>
        section.id && getComputedStyle(section).contentVisibility === 'auto')
      if (!part) return
      this.shown().textContent += `#rules #${part.id}{content-visibility:visible}`
      void this.el.offsetHeight
      idle(next)
    }
    idle(next)
  },

  // Whether it laid out a part that was not yet.
  layOut() {
    if (this.laidOut || !document.head) return false
    this.laidOut = true
    const left = this.sections.some(section => getComputedStyle(section).contentVisibility === 'auto')
    this.shown().textContent = '#rules section{content-visibility:visible}'
    void this.el.offsetHeight
    return left
  },

  // The element the address's #fragment names, if any.
  target(hash = window.location?.hash) {
    let id = ''
    try { id = decodeURIComponent(hash?.slice(1) || '') } catch (_error) { return null }
    return (id && document.getElementById(id)) || null
  },

  // The way on from a finished exercise: to the heading of the section the
  // next one sits under, once the server has opened it.
  goTo(id) {
    const hash = `#${id}`
    const target = this.target(hash)
    if (!target) return
    revealDisclosures(target)
    this.layOut()
    if (window.location.hash === hash) target.scrollIntoView()
    else window.location.hash = hash
  },

  // An exercise the reader opened by its own row: the page moves just far
  // enough to show all of it between the bar and the window's bottom (its
  // scroll margins in app.css), or, when it is taller than that, brings its
  // title to the top. One already in view moves nothing. (scrollIntoView's
  // 'nearest' would put the title of one nearly that tall under the bar.)
  show(id) {
    const play = document.getElementById(id)
    if (!play?.getBoundingClientRect) return
    const box = play.getBoundingClientRect()
    const {top, bottom} = room(play)
    if (box.top >= top && box.bottom <= bottom) return
    const tall = box.bottom - box.top > bottom - top
    window.scrollBy({top: tall || box.top < top ? box.top - top : box.bottom - bottom})
  },

  // An exercise (a play-along) is opened by the server: a link to one, or
  // the page opened at one (a shared link, a reload), asks for it, and the
  // page is brought back to it once it has opened, in case the one it closed
  // was above it.
  openExercise(target) {
    const scene = target?.closest?.('.play')
    const name = scene?.querySelector?.('.play-toggle')?.getAttribute('phx-value-scene')
    if (!name || scene.classList?.contains('play-open')) return
    try {
      this.pushEvent?.('play_along_open', {scene: name}, () => target.scrollIntoView?.())
    } catch (_error) {}
  },

  track(name, data) {
    try { this.pushEvent?.('site_track', {name, data}) } catch (_error) {}
  },

  // The reader has stayed on the section at `index`.
  reached(index) {
    if (index <= this.furthest) return
    this.furthest = index
    this.track('rules_read', {
      // The report compares section positions within one page layout
      // (RulesGuide.layout/0).
      layout: Number(this.el.dataset?.layout) || 1,
      section: this.sections[index].id,
      index: index + 1,
      of: this.sections.length,
      seconds: Math.round((Date.now() - this.openedAt) / 1000),
    })
  },

  setOpen(open) {
    this.open = open
    this.toggle.setAttribute('aria-expanded', String(open))
    // The list is no taller than the window under the bar; it scrolls.
    if (open) {
      const room = window.innerHeight - this.bar.getBoundingClientRect().bottom - 12
      this.list.style.maxHeight = `${Math.max(room, 180)}px`
    }
    this.list.hidden = !open
  },

  update() {
    const line = READING_LINE + this.bar.offsetHeight
    const tops = this.sections.map(section =>
      closedDisclosure(section) ? Infinity : section.getBoundingClientRect().top)
    const page = document.documentElement
    // The last sections may be too short to reach the line: the end of the
    // page is the last section.
    const atEnd = window.innerHeight + window.scrollY >= page.scrollHeight - 2
    const index = currentIndex(tops, atEnd ? Number.MAX_VALUE : line)
    const section = this.sections[index]
    // While the page's opening is being read (the first part has not come
    // up the window yet), no link is marked. The bar still names the first
    // part.
    const opening = index === 0 && tops[0] > window.innerHeight * OPENING
    const key = opening ? '' : section?.id
    if (!section || key === this.current) return

    this.current = key
    this.label.textContent = section.dataset.rulesSection
    clearTimeout(this.dwell)
    if (index > this.furthest) this.dwell = setTimeout(() => this.reached(index), DWELL_MS)
    // A section inside a part comes after it in the page, so it is the one
    // found; its part is marked too.
    const part = section.parentElement?.closest?.('[data-rules-section]')
    for (const link of this.links) {
      if (!opening && link.dataset.section === section.id) link.setAttribute('aria-current', 'location')
      else link.removeAttribute('aria-current')
      if (!opening && part && link.dataset.section === part.id) link.setAttribute('data-within', '')
      else link.removeAttribute('data-within')
    }
  },
}
