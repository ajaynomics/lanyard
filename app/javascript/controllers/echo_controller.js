import { Controller } from "@hotwired/stimulus"
import { Turbo } from "@hotwired/turbo-rails"
import { fileChip } from "controllers/attachments_controller"
import { fill, say } from "controllers/composer_controller"

// Wait long enough for a committed copy's broadcast to arrive before calling the send lost.
const CONFIRM_WAIT_MS = 10_000

// Echo a send while it is in flight. Restore the draft when a send fails unconfirmed.
export default class extends Controller {
  static targets = ["message", "working"]

  connect() {
    this.messages = this.element.querySelector("#messages")
    this.recoveries = new Set()
    this.checks = new Set()
    this.observer = new MutationObserver(() => this.retire())
    this.observer.observe(this.messages, { childList: true })
    const queued = this.element.querySelector(".chat__queued")
    if (queued) this.observer.observe(queued, { childList: true })
    this.recoverPending()
  }

  recoverPending() {
    const thread = this.messages.dataset.conversationId, form = this.element.querySelector("#composer")
    const field = form?.querySelector("[name=content]"), author = form?.dataset.authorId
    const pending = field && new Pending(thread)
    if (!pending) return
    const missing = pending.read().filter(it => !this.committed(it.request_id, author))
    pending.write([])
    if (!missing.length) return
    const key = `draft:${thread}`, kept = field.value || readStorage(key) || ""
    const all = [ ...missing.map(it => it.text), kept ].filter(Boolean).join("\n\n")
    fill(field, all)
    writeStorage(key, all)
    const input = form.querySelector("#composer_request_id")
    if (input && !kept && missing.length === 1) input.value = missing[0].request_id
    say(form, "Not sent. Try again.")
  }

  disconnect() {
    this.observer.disconnect()
    for (const stop of this.recoveries) stop()
  }

  show({ target: form, detail: { formSubmission } }) {
    if (form.matches("[data-recall]")) return this.recall(form)
    if (!form.matches("[data-echo]")) return
    const field = form.querySelector("[name=content]")
    const text = field?.value.trim() ?? ""
    const body = formSubmission?.body instanceof FormData ? formSubmission.body : null
    const id = form.id === "composer" && body?.get("request_id")
    const author = form.dataset.authorId
    const thread = this.messages.dataset.conversationId
    const sent = name => body?.getAll(name).filter(file => file instanceof File && file.size) ?? []
    const pictures = sent("images[]")
    const files = sent("files[]")
    if (!text && !pictures.length && !files.length) return

    const echo = this.messageTarget.content.firstElementChild.cloneNode(true)
    echo.querySelector(".ui-bubble__text").textContent = text
    if (!text) echo.querySelector(".ui-bubble").remove()
    if (files.length) echo.prepend(chips(files))
    if (pictures.length) echo.prepend(previews(pictures))
    // Committed copies of these words already on the page are not this one's.
    // A saved prompt or a skill comes back as other words (Rails expanded it),
    // so its echo goes with the next message of the person's to arrive.
    if (expands(form, text)) {
      echo.dataset.expands = ""
      echo.dataset.seen = this.sent()
    } else {
      echo.dataset.seen = this.sent(text)
    }
    this.messages.querySelector(".chat__empty:not([data-connect])")?.remove()
    this.messages.append(echo)

    const live = this.element.querySelector(".chat__live")
    const working = live && this.hasWorkingTarget && !live.querySelector(".ui-message") ? this.workingTarget.content.firstElementChild.cloneNode(true) : null
    if (working) live.append(working)

    const typed = field?.tagName === "TEXTAREA"
    const pending = new Pending(thread)
    if (typed && text && id) pending.save(text, id)
    // The input event lets the box shrink and grow with the words it holds.
    if (typed) fill(field, "")
    const keepPage = e => {
      const r = e.detail.fetchResponse
      if (r.isHTML && (r.serverError || r.statusCode === 499)) e.preventDefault()
    }
    const beforeResponse = "turbo:before-fetch-response"
    form.addEventListener(beforeResponse, keepPage)
    form.addEventListener("turbo:submit-end", ({ detail: { success, fetchResponse: r } }) => {
      form.removeEventListener(beforeResponse, keepPage)
      if (success) return pending.confirm(id)
      working?.remove()
      const fail = () => {
        discard(echo)
        const sameRequest = !id || this.element.querySelector("#composer_request_id")?.value === id
        if (!sameRequest || this.messages.dataset.conversationId !== thread) return
        pending.confirm(id)
        if (typed && !field.value && field.isConnected) fill(field, text)
        if (form.isConnected) unanswered(form, r)
      }
      if (!r && !navigator.onLine || r instanceof Turbo.FetchResponse && r.clientError && r.statusCode < 499) return fail()
      if (!id || !author) return fail()

      let timer = null
      const stop = () => {
        if (timer !== null) clearTimeout(timer)
        timer = null
        this.recoveries.delete(stop)
        this.checks.delete(check)
      }
      const check = () => {
        const input = this.element.querySelector("#composer_request_id")
        if (input?.value !== id || input.form?.dataset.authorId !== author || this.messages.dataset.conversationId !== thread) return false
        if (!this.committed(id, author)) return false
        pending.confirm(id)
        input.value = crypto.randomUUID()
        stop()
        return true
      }
      if (check()) return
      this.checks.add(check)
      if (echo.isConnected) echo.insertAdjacentHTML("beforeend", '<span class="message__usage" role="status">Not confirmed yet</span>')
      this.recoveries.add(stop)
      timer = setTimeout(() => {
        if (check()) return
        stop()
        fail()
      }, CONFIRM_WAIT_MS)
    }, { once: true })
  }

  // Heard on the document: the list's redraw may take the form away before
  // the answer, and Turbo then says the submission ended on the document.
  recall(form) {
    const field = this.element.querySelector("form[data-echo] [name=content]")
    const cleanup = () => {
      document.removeEventListener("turbo:submit-end", ended)
      this.recoveries.delete(cleanup)
    }
    const ended = ({ detail }) => {
      if (detail.formSubmission?.formElement !== form) return
      cleanup()
      if (!detail.success || !field?.isConnected) return
      fill(field, [ form.dataset.recall, field.value ].filter(Boolean).join("\n\n"))
      field.focus()
    }
    this.recoveries.add(cleanup)
    document.addEventListener("turbo:submit-end", ended)
  }

  // One committed copy retires one echo of the same words, oldest first.
  retire() {
    for (const check of [ ...this.checks ]) check()
    const echoes = [ ...this.messages.querySelectorAll(":scope > [data-pending]") ]
    for (const echo of echoes) {
      const expanded = "expands" in echo.dataset
      if (!echo.isConnected || this.sent(expanded ? undefined : words(echo)) <= Number(echo.dataset.seen)) continue
      discard(echo)
      for (const other of echoes) {
        if (other.isConnected && ("expands" in other.dataset) === expanded && (expanded || words(other) === words(echo))) {
          other.dataset.seen = Number(other.dataset.seen) + 1
        }
      }
    }
  }

  // The person's messages on the page, committed or queued: those with these words, or all.
  sent(text) {
    const waiting = this.element.querySelectorAll(".chat__queued > [data-role=user]")
    return [ ...this.messages.querySelectorAll(committed), ...waiting ]
      .filter(message => text === undefined || words(message) === squish(text)).length
  }
  committed(id, author) {
    return [ ...this.messages.querySelectorAll(committed) ].some(({ dataset }) => dataset.requestId === id && dataset.authorId === author)
  }
}

const readStorage = key => { try { return globalThis.localStorage?.getItem(key) } catch { return null } }
const writeStorage = (key, value) => {
  try { value === null ? globalThis.localStorage?.removeItem(key) : globalThis.localStorage?.setItem(key, value) } catch {}
}

class Pending {
  constructor(thread) { this.key = `draft:pending:${thread}` }
  save(text, request_id) { this.write([ ...this.without(request_id), { text, request_id } ]) }
  confirm(id) { if (id) this.write(this.without(id)) }
  without(id) { return this.read().filter(it => it.request_id !== id) }
  write(list) { writeStorage(this.key, list.length ? JSON.stringify(list) : null) }
  read() {
    try {
      const list = JSON.parse(readStorage(this.key) || "[]")
      return list.filter(it => it?.text && it?.request_id)
    } catch (error) {
      console.error("Could not read pending draft:", error)
      return []
    }
  }
}

const committed = ":scope > [data-role=user]:not([data-pending])"

// The app's own refusals come as streams that say why (composer_error, a flash).
const unanswered = (form, r) => {
  if (r?.contentType?.startsWith("text/vnd.turbo-stream.html")) return
  if (!r) return say(form, "Not sent: no connection. Try again.")
  console.error("Message not sent: server answered", r.statusCode)
  const support = form.dataset.supportAddress
  const link = support ? Object.assign(document.createElement("a"), { href: `mailto:${support}`, textContent: "write to support" }) : "write to support"
  say(form, "Not sent. Try again. If it still fails, ", link, ".")
}

// "/review this" when the agent has a saved prompt called review, or "/skill:x".
const expands = (form, text) => {
  const name = text.match(/^\/(\S+)/)?.[1]
  return Boolean(name && form.querySelector(`[role=option]:is([data-kind=prompt], [data-kind=skill])[data-name="${CSS.escape(name)}"]`))
}
const squish = text => text.replace(/\s+/g, " ").trim()
// The words of a person's message, not its buttons or pictures.
const words = element => squish(element.querySelector(".ui-bubble__text")?.textContent ?? "")

const previews = files => {
  const list = document.createElement("div")
  list.className = "ui-images"
  for (const file of files) {
    // As the sent message will show it (ui/_images): a link to the full size.
    const link = document.createElement("a")
    link.className = "ui-images__link"
    link.href = URL.createObjectURL(file)
    link.target = "_blank"
    const image = document.createElement("img")
    image.className = "ui-images__image"
    image.src = link.href
    image.alt = "Picture you sent"
    link.append(image)
    list.append(link)
  }
  return list
}

const chips = files => {
  const list = document.createElement("div")
  list.className = "ui-files"
  list.append(...files.map(fileChip))
  return list
}

const discard = echo => {
  echo.querySelectorAll("img[src^='blob:']").forEach(image => URL.revokeObjectURL(image.src))
  echo.remove()
}
