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
// How long the reader stays on a section before it counts as read to:
// scrolling past does not.
const DWELL_MS = 1500
// On <html> once the whole page has been laid out (see layOut).
const LAID_OUT = 'learn-laid-out'

// The index of the section being read: the last whose top has reached the
// reading line, or the first while none has.
export function currentIndex(tops, line) {
  let current = 0
  tops.forEach((top, index) => { if (top <= line) current = index })
  return current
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
      if (event.target.closest?.('a[href^="#"]')) this.layOut()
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
    this.update()
  },

  destroyed() {
    document.documentElement.classList?.remove(LAID_OUT)
    window.removeEventListener('scroll', this.onScroll)
    window.removeEventListener('resize', this.onScroll)
    document.removeEventListener('click', this.onClick)
    document.removeEventListener('keydown', this.onKey)
    if (this.frame) cancelAnimationFrame(this.frame)
    clearTimeout(this.dwell)
  },

  // Parts away from the window are not laid out until the reader nears
  // them (content-visibility in app.css), so until then their heights are
  // guesses, and a smooth jump aimed with guesses lands off target. Before
  // the first jump the whole page is laid out once; from then on every
  // height is real. The mark goes on <html>, which LiveView never patches.
  layOut() {
    const root = document.documentElement
    if (!root.classList || root.classList.contains(LAID_OUT)) return
    root.classList.add(LAID_OUT)
    void this.el.offsetHeight
  },

  track(name, data) {
    try { this.pushEvent?.('site_track', {name, data}) } catch (_error) {}
  },

  // The reader has stayed on the section at `index`.
  reached(index) {
    if (index <= this.furthest) return
    this.furthest = index
    this.track('rules_read', {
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
    const tops = this.sections.map(section => section.getBoundingClientRect().top)
    const page = document.documentElement
    // The last sections may be too short to reach the line: the end of the
    // page is the last section.
    const atEnd = window.innerHeight + window.scrollY >= page.scrollHeight - 2
    const section = this.sections[atEnd ? this.sections.length - 1 : currentIndex(tops, line)]
    if (!section || section.id === this.current) return

    this.current = section.id
    this.label.textContent = section.dataset.rulesSection
    const index = this.sections.indexOf(section)
    clearTimeout(this.dwell)
    if (index > this.furthest) this.dwell = setTimeout(() => this.reached(index), DWELL_MS)
    // A section inside a part comes after it in the page, so it is the one
    // found; its part is marked too.
    const part = section.parentElement?.closest?.('[data-rules-section]')
    for (const link of this.links) {
      if (link.dataset.section === section.id) link.setAttribute('aria-current', 'location')
      else link.removeAttribute('aria-current')
      if (part && link.dataset.section === part.id) link.setAttribute('data-within', '')
      else link.removeAttribute('data-within')
    }
  },
}
