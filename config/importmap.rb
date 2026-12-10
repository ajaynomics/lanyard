# Pin npm packages by running ./bin/importmap

pin "application"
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
# The marketing site's pages' controllers, each page loading its own (site/home.js).
pin_all_from "app/javascript/site", under: "site", preload: false
# The phone app's bridge (docs/native-app.md): Hotwire Native's, Bridge Components' Stimulus controllers (MIT;
# their native halves are in the app) and the app's own (app/javascript/native). Only the app loads them (native.js).
pin "native", preload: false
pin_all_from "app/javascript/native", under: "native", preload: false
pin "@hotwired/hotwire-native-bridge", to: "@hotwired--hotwire-native-bridge.js", preload: false # @1.2.2
# The upstream Swift tag v0.14.0 declares this JavaScript version.
pin "@joemasilotti/bridge-components", to: "@joemasilotti--bridge-components.js", preload: false # @0.13.2
