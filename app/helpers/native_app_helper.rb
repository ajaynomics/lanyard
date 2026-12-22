# Pages as the phone app shows them (docs/native-app.md): the app draws its own
# bar, titled from the page's <title>, so a page there says its own name
# alone and leaves the web's header, back links and sidebar out.
module NativeAppHelper
  # The page's name, then the app's, in a browser's tab; the page's own name
  # alone in the app's bar ("You", not "You · Settings · Lanyard").
  def page_title
    # content_for's title is escaped already: joined or split as a plain
    # string, it would be escaped again ("Assistant&#39;s screen").
    if hotwire_native_app?
      content_for(:title).to_s.split(" · ").first.presence&.html_safe || app_name
    else
      safe_join([ content_for(:title), app_name ].compact_blank.uniq, " · ")
    end
  end

  # The app's version and build, "0.1 (12)", from its user agent (AppDelegate: "Lanyard/0.1(12)").
  def native_app_version = request.user_agent.to_s[%r{\bLanyard/([^\s;]+)}, 1]&.sub("(", " (")
end
