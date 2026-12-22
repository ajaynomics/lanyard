# Pin npm packages by running ./bin/importmap

pin "application"
pin "cable_handshake"
pin "@hotwired/turbo-rails", to: "turbo.min.js"
pin "@hotwired/stimulus", to: "stimulus.min.js"
pin "@hotwired/stimulus-loading", to: "stimulus-loading.js"
pin_all_from "app/javascript/controllers", under: "controllers"
# Only the screen page imports it (screen_controller.js), so no other page preloads it.
pin "@novnc/novnc", to: "@novnc--novnc.js", preload: false # @1.7.0
# The canvas's controllers load with the canvas (canvas.js), not with every page.
pin "canvas", preload: false
pin_all_from "app/javascript/canvas", under: "canvas", preload: false
# Settings' own controllers load with the page that uses them (settings.js), not with every page.
pin "settings", preload: false
pin_all_from "app/javascript/settings", under: "settings", preload: false
# The screen page's controller, the same way (screen.js).
pin "screen", preload: false
pin_all_from "app/javascript/screen", under: "screen", preload: false
# The Share sheet's pictures, loaded only on a composer that holds some (share.js).
pin "share", preload: false
# Making a picture ready to send (pictures.js), loaded when one is added.
pin "pictures", preload: false
# Leaving long text unsaved asks first (unsaved.js), loaded only with Settings, workspace instructions and the canvas.
pin "unsaved", preload: false
# Keeps typing in a working helper's Message box across morphs, loaded with Settings or the form itself.
pin "keeps_typing", preload: false
# The agents list's search and filter bar (filters.js), loaded only on conversations/index.
pin "filters", preload: false
# The phone app's sign-in sheet auto-submit (auto_submit.js), loaded only on native_sign_ins/new.
pin "auto_submit", preload: false
# Workaround for hotwired/turbo#1585 (unreleased) and Visit#cancel leaving html[aria-busy] set;
# loaded outside the first-load preload so it adds nothing to the preload budget.
pin "turbo_cancel_busy", preload: false

# The phone app's bridge (docs/native-app.md): Hotwire Native's, Bridge Components' Stimulus controllers (MIT;
# their native halves are in the app) and the app's own (app/javascript/native). Only the app loads them (native.js).
pin "native", preload: false
pin_all_from "app/javascript/native", under: "native", preload: false
pin "@hotwired/hotwire-native-bridge", to: "@hotwired--hotwire-native-bridge.js", preload: false # @1.2.2
# The upstream Swift tag v0.14.0 declares this JavaScript version.
pin "@joemasilotti/bridge-components", to: "@joemasilotti--bridge-components.js", preload: false # @0.13.2
