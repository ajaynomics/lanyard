import { Turbo } from "@hotwired/turbo-rails"

// Workaround for Turbo 8.0.23 (turbo-rails 2.0.23):
// - hotwired/turbo#1585 (merged to main as 1ea376e1, unreleased in turbo-rails)
//   stops a cancelled visit's delayed progress bar from showing, but does not
//   hide an already-shown bar.
// - Visit#cancel() on hotwired/turbo main still leaves html[aria-busy="true"]
//   and html[data-turbo-visit-direction] set when Navigator#submitForm cancels
//   a visit and the form answers with a Turbo Stream (or fails / cancels confirm).
// Delete this file once an upstream turbo-rails release clears all three on cancel.
const stopNavigation = Turbo.navigator.stop.bind(Turbo.navigator)
Turbo.navigator.stop = function() {
  const canceledVisit = this.currentVisit
  stopNavigation()
  if (canceledVisit) {
    document.documentElement.removeAttribute("aria-busy")
    Turbo.session.view.unmarkVisitDirection()
    Turbo.session.adapter.hideVisitProgressBar?.()
  }
}

// Turbo's Navigator#stop does not cancel FrameController fetches/submissions
// before cacheSnapshot(), so an in-flight frame or frame-scoped form is cached
// busy and restored stuck on Back.
document.addEventListener("turbo:before-cache", () => {
  for (const element of document.querySelectorAll("[aria-busy]:not(html)")) {
    element.removeAttribute("aria-busy")
    if (element.localName === "turbo-frame") element.removeAttribute("busy")
  }
})
