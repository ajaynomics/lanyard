// Configure your import map in config/importmap.rb. Read more: https://github.com/rails/importmap-rails
import { Turbo } from "@hotwired/turbo-rails"
import "controllers"
import "cable_handshake"

// The PWA's service worker (app/views/pwa/service-worker.js): installable, and
// an offline page instead of the browser's error.
if ("serviceWorker" in navigator) navigator.serviceWorker.register("/service-worker", { scope: "/" }).catch(error => console.error("Service worker registration failed:", error?.name || error))

// data-turbo-confirm asks in a native <dialog> (layouts/_confirm), not the
// browser's confirm(): it looks like the app, and Escape or Cancel says no.
// Its button reads as the one that was pressed: "Remove", "Disconnect". Its
// Cancel reads as data-confirm-dismiss says, where "Cancel" would read like
// the button pressed: "Keep the card" beside "Cancel the card".
Turbo.config.forms.confirm = (message, _element, submitter) => {
  const dialog = document.getElementById("confirm")
  if (!dialog?.showModal) return Promise.resolve(window.confirm(message))
  dialog.querySelector("#confirm_title").textContent = message
  dialog.querySelector("#confirm_accept").textContent = submitter?.textContent?.trim() || "Continue"
  dialog.querySelector("#confirm_dismiss").textContent = submitter?.dataset?.confirmDismiss || "Cancel"
  dialog.returnValue = ""
  if (dialog.open) dialog.close()
  dialog.showModal()
  return new Promise(resolve => {
    const answered = new AbortController
    const answer = value => { answered.abort(); resolve(value === "confirm") }
    dialog.addEventListener("submit", event => answer(event.submitter?.value), { signal: answered.signal })
    dialog.addEventListener("close", () => answer(dialog.returnValue), { signal: answered.signal })
  })
}

// A link up a level (the bar's way back, data-up) slides the page back, as
// history's back does, not on as a link does.
document.addEventListener("turbo:click", event => {
  document.documentElement.toggleAttribute("data-going-up", Boolean(event.target.closest("[data-up]")))
})

// A swipe back on an iPhone or iPad plays the browser's own slide (hasUAVisualTransition) before Turbo shows
// the page from its cache; the app's slide back would then play again, the page just left reappearing and
// sliding off once more. That visit swaps without one (layout.css, data-swiped); any other visit slides.
window.addEventListener("popstate", event => {
  document.documentElement.toggleAttribute("data-swiped", Boolean(event.hasUAVisualTransition))
})
document.addEventListener("turbo:visit", event => {
  if (event.detail.action !== "restore") document.documentElement.removeAttribute("data-swiped")
})

// <turbo-stream action="refetch" target src>: a part too large to broadcast (Refetched) is fetched by a page that
// shows it. One fetch per part at a time; signals during one ask for exactly one more after it, so the last shown
// has everything saved before the last signal. A failed fetch waits for the next signal or page.
const refetching = new Map

Turbo.StreamActions.refetch = function() {
  const target = this.getAttribute("target"), src = this.getAttribute("src")
  if (!src || !document.getElementById(target)) return
  if (refetching.has(target)) return refetching.set(target, src)
  refetching.set(target, null)
  refetch(target, src)
}

async function refetch(target, src) {
  try {
    const response = await fetch(src, { headers: { Accept: "text/vnd.turbo-stream.html" }, credentials: "same-origin" })
    // Not a stream (a sign-in page): Turbo would add it to the page as it is.
    if (!response.ok) console.error("Refetch failed:", response.status)
    else if (response.headers.get("Content-Type")?.startsWith("text/vnd.turbo-stream.html")) Turbo.renderStreamMessage(await response.text())
  } catch (error) {
    console.error("Refetch failed", error)
  }
  const again = refetching.get(target)
  refetching.set(target, null)
  again ? refetch(target, again) : refetching.delete(target)
}

// Morphs keep drafts, request IDs, and open disclosures.
document.addEventListener("turbo:before-morph-attribute", event => {
  const { target, detail: { attributeName } } = event
  if (attributeName === "value" && (target.id === "composer_request_id" || target instanceof HTMLTextAreaElement && target === document.activeElement)) event.preventDefault()
  if (attributeName === "open" && target.matches(".message__queued-other")) event.preventDefault()
})

// iOS Safari and iOS standalone PWAs ignore interactive-widget=resizes-content, so the soft keyboard covers the
// composer unless --keyboard-inset lifts it (layout.css, native.css).
const viewport = window.visualViewport
if (viewport) {
  const follow = () => {
    const covered = Math.max(0, Math.round(window.innerHeight - viewport.height - viewport.offsetTop))
    document.documentElement.style.setProperty("--keyboard-inset", `${covered}px`)
    document.documentElement.toggleAttribute("data-keyboard-open", covered > 0)
  }
  viewport.addEventListener("resize", follow)
  viewport.addEventListener("scroll", follow)
}
