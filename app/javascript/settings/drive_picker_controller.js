import { Controller } from "@hotwired/stimulus"

// Google's Picker on a Drive connector's page (connectors/_picker). Its
// script loads on the first press; the access token comes fresh from the
// app for each opening and is kept nowhere. A file picked there is given to
// the connector by Google, and listed here once the form is sent.
let picker

function loadPicker() {
  picker ||= new Promise((resolve, reject) => {
    const script = document.createElement("script")
    script.src = "https://apis.google.com/js/api.js"
    script.onload = () => window.gapi.load("picker", { callback: resolve, onerror: reject })
    script.onerror = reject
    document.head.append(script)
  }).catch((error) => { picker = null; throw error })
  return picker
}

export default class extends Controller {
  static targets = [ "form", "problem" ]
  static values = { apiKey: String, appId: String, tokenUrl: String }

  async open({ currentTarget: button }) {
    button.disabled = true
    this.problemTarget.hidden = true
    try {
      const [ token ] = await Promise.all([ this.#token(), loadPicker() ])
      const { picker } = window.google
      new picker.PickerBuilder()
        .addView(new picker.DocsView(picker.ViewId.DOCS).setIncludeFolders(true))
        .enableFeature(picker.Feature.MULTISELECT_ENABLED)
        .setOAuthToken(token)
        .setDeveloperKey(this.apiKeyValue)
        .setAppId(this.appIdValue)
        .setCallback((data) => this.#picked(data))
        .build()
        .setVisible(true)
    } catch (error) {
      this.problemTarget.textContent = error?.message || "Google’s file picker didn’t open. Try again."
      this.problemTarget.hidden = false
    } finally {
      button.disabled = false
    }
  }

  async #token() {
    const response = await fetch(this.tokenUrlValue, {
      method: "POST",
      headers: { Accept: "application/json", "X-CSRF-Token": document.querySelector("meta[name=csrf-token]")?.content }
    })
    const body = await response.json().catch(() => ({}))
    if (!response.ok || !body.token) throw new Error(body.error || "Google’s file picker didn’t open. Try again.")
    return body.token
  }

  #picked(data) {
    const { picker } = window.google
    if (data[picker.Response.ACTION] !== picker.Action.PICKED) return

    for (const file of data[picker.Response.DOCUMENTS]) {
      this.#field("files[][id]", file[picker.Document.ID])
      this.#field("files[][name]", file[picker.Document.NAME])
    }
    this.formTarget.requestSubmit()
  }

  #field(name, value) {
    const input = Object.assign(document.createElement("input"), { type: "hidden", name, value })
    this.formTarget.append(input)
  }
}
