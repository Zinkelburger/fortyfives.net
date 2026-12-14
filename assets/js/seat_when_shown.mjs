// A friend table seats whoever opens its link, with no Join to tap. A link
// sent in a message is also opened by programs that check or preview it
// (Meta's runs this script and keeps its connection for half a minute), and
// one of them was seated at a table. What tells a person's page from theirs
// is that somebody is looking at it: the seat is taken only by a page on a
// screen (`Website45sV3Web.QueueLive.sit_on_arrival/1`).
//
// The page says so twice: `onScreen()` goes with every join (`_vis`, in
// app.js), and a page the lobby is holding a seat from has this hook, which
// tells the server the moment it comes to the front: a background tab
// turned to, a page the browser loaded ahead, a phone unlocked.
//
// Only "visible" counts. A browser that does not say is not seated on
// arrival; its visitor taps a seat.
export function onScreen(doc = document) {
  return doc?.visibilityState === 'visible'
}

export function createSeatWhenShown(doc = document) {
  return {
    mounted() {
      this.tell = () => {
        if (!onScreen(doc)) return
        // The callback form: a push that fails is dropped, without a
        // rejected promise for the error tracking to report.
        try {
          this.pushEvent('on_screen', {}, () => {})
        } catch (_error) {}
      }
      doc.addEventListener('visibilitychange', this.tell)
      this.tell()
    },
    // The server has a new page of this one's and asks again.
    reconnected() {
      this.tell()
    },
    destroyed() {
      doc.removeEventListener('visibilitychange', this.tell)
    },
  }
}
