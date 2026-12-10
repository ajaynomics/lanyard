# The mark on the front door (sessions/new), which is dark whatever the system
# says (sign_in.css). The approved brand mark (APP__ICON=ak) is drawn inline,
# its paths in the text's colour, so the door's own colour shows it in every
# browser: an image's dark rule follows the system's setting in Safari, never
# the page's. The drawn icon is a tile in its own colours, legible on any page,
# so it stays an image.
module SignInMarkHelper
  def sign_in_mark
    return tag.img(src: "/icons/app.svg", alt: "", class: "sign-in__mark", width: 64, height: 64) unless Icon.ak?

    svg = Nokogiri::XML(Icon.ak("app", :svg)).root
    svg.xpath("//*[local-name()='style']").each(&:remove)
    svg.xpath("//*[local-name()='path']").each { it["fill"] = "currentColor" }
    { "class" => "sign-in__mark", "width" => "64", "height" => "64", "aria-hidden" => "true" }.each { |name, value| svg[name] = value }
    svg.to_xml.html_safe # the install's own file, never a visitor's words
  end
end
