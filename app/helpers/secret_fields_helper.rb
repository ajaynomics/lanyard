module SecretFieldsHelper
  def secret_field(form, name, type: :password, **options)
    data = (options[:data] || {}).merge("1p-ignore": true, lpignore: true, bwignore: true, form_type: "other")
    field = type == :text ? :text_field : :password_field
    form.public_send(field, name, **options.merge(autocomplete: "off", data: data))
  end
end
