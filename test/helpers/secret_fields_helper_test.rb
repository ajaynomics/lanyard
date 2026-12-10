require "test_helper"

class SecretFieldsHelperTest < ActionView::TestCase
  test "password hints retain the builder's name and the caller's options and data" do
    html = fields_for(:connector) do |form|
      secret_field(form, :token, id: "custom_token", required: true, value: nil, placeholder: "Paste a key",
        autocomplete: "new-password", data: { action: "input->fields#update" }, aria: { label: "API key" })
    end

    field = Nokogiri::HTML5.fragment(html).at_css("input")
    assert_equal %w[ password connector[token] custom_token ], attributes(field, %w[ type name id ])
    assert field["required"]
    assert_equal [ "Paste a key", "API key", "input->fields#update" ], attributes(field, %w[ placeholder aria-label data-action ])
    assert_nil field["value"]
    assert_hints field
  end

  test "a supplied username stays a text field and receives the same hints" do
    html = fields_for(:sign_in) { |form| secret_field(form, :username, type: :text, value: "avery") }

    field = Nokogiri::HTML5.fragment(html).at_css("input")
    assert_equal %w[ text sign_in[username] avery ], attributes(field, %w[ type name value ])
    assert_hints field
  end

  private
    def attributes(field, names) = names.map { |name| field[name] }

    def assert_hints(field)
      assert_equal %w[ off true true true other ], attributes(field, %w[ autocomplete data-1p-ignore data-lpignore data-bwignore data-form-type ])
    end
end
