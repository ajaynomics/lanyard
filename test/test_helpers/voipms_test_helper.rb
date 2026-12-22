require "openssl"
require "socket"

# The install's voip.ms settings for a test, and voip.ms itself as WebMock
# stubs: each request's form is kept, and nothing reaches voip.ms.
module VoipmsTestHelper
  # voip.ms refuses an SMS longer than one: 160 GSM-7 septets (each escaped character two), or 70 UCS-2 units with any
  # character past GSM-7, answering sms_toolong, and nothing goes. A stand-in that took one any length let a 235-character
  # link pass every test and fail on every phone. Checked ahead of every stub, so whatever a test answers, a part voip.ms
  # would refuse is refused.
  def self.too_long?(message)
    message = message.to_s
    alphabet = DurableAssistants::Voipms::GSM7 + DurableAssistants::Voipms::GSM7_ESCAPED
    if message.each_char.all? { alphabet.include?(it) }
      message.length + message.count(DurableAssistants::Voipms::GSM7_ESCAPED) > 160
    else
      message.encode(Encoding::UTF_16LE).bytesize / 2 > 70
    end
  end

  WebMock.globally_stub_request do |request|
    next unless request.uri.host.to_s.end_with?("voip.ms") && request.method == :post
    form = Rack::Request.new(Rack::MockRequest.env_for("/", method: "POST", input: request.body.to_s,
      "CONTENT_TYPE" => request.headers["Content-Type"].to_s)).POST
    if form["method"] == "sendSMS" && too_long?(form["message"])
      { body: { status: "sms_toolong" }.to_json, headers: { "Content-Type" => "application/json" } }
    elsif form["method"] == "sendMMS" && form["message"].to_s.length > DurableAssistants::Voipms::TEXT_LIMIT
      { body: { status: "mms_toolong" }.to_json, headers: { "Content-Type" => "application/json" } }
    end
  end

  def install_voipms_settings
    settings = Rails.application.config.x.voipms
    @previous_voipms = settings.dup
    # The waits between a long text's parts, kept rather than slept (Voipms::PART_GAP).
    pauses = @voipms_pauses = []
    @voipms_pause = DurableAssistants::Voipms.method(:pause)
    DurableAssistants::Voipms.define_singleton_method(:pause) { pauses << it }
    settings.merge!(username: "texts@example.com", password: "synthetic-api-password")
  end

  def remove_voipms_settings
    Rails.application.config.x.voipms.replace(@previous_voipms) if @previous_voipms
    if @voipms_pause
      DurableAssistants::Voipms.define_singleton_method(:pause, @voipms_pause)
      DurableAssistants::Voipms.private_class_method :pause
    end
  end

  # The forms voip.ms was sent; a block can answer each form differently.
  def stub_voipms(answer = nil)
    forms = []
    stub_request(:any, /voip\.ms/).to_return do |request|
      form = voipms_form(request)
      forms << form
      reply = if block_given? then yield(form)
      elsif answer then answer
      else { status: "success", (form["method"] == "sendMMS" ? :mms : :sms) => 23434 }
      end
      { body: reply.to_json, headers: { "Content-Type" => "application/json" } }
    end
    forms
  end

  # The texts sent in `forms` via sendSMS or sendMMS.
  def texts_in(forms)
    forms.select { it["method"].in?(%w[ sendSMS sendMMS ]) }.map { it["message"] }
  end

  # voip.ms as it was in a live case: it takes each text, then sends no answer
  # before the app stops waiting, as if it hung past the timeout. What it took
  # it lists, as getSMS or getMMS would, from `listed_after` on: its list may
  # lag. The texts it took, each with its id.
  def voipms_taking_then_hanging(listed_after: 0.seconds, first_id: 10863123)
    taken = []
    stub_request(:post, /voip\.ms/).to_return do |request|
      form = voipms_form(request)
      kind = form["method"].delete_prefix("send").delete_prefix("get").downcase
      if form["method"].start_with?("send")
        taken << { "id" => (first_id + taken.size).to_s, "kind" => kind, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"),
                   "type" => "0", "did" => form["did"], "contact" => form["dst"], "message" => form["message"], "listed_at" => Time.current + listed_after }
        raise Net::ReadTimeout
      end
      listed = taken.select { it["kind"] == kind && it["did"] == form["did"] && it["contact"] == form["contact"] && !it["listed_at"].after?(Time.current) }
      answer = listed.any? ? { status: "success", kind => listed.map { it.except("kind", "listed_at") } } : { status: "no_#{kind}" }
      { body: answer.to_json, headers: { "Content-Type" => "application/json" } }
    end
    taken
  end

  # The fields of a request, read as voip.ms reads them: multipart/form-data only.
  def voipms_form(request)
    type = request.headers["Content-Type"].to_s
    return {} unless type.start_with?("multipart/form-data")
    env = Rack::MockRequest.env_for("/", method: "POST", input: request.body.to_s, "CONTENT_TYPE" => type)
    Rack::Request.new(env).POST
  end

  # What each Net::HTTP.start is asked to wait, for this block only: start
  # is replaced on Net::HTTP as it stands now and put back after, so no
  # recorder outlives the test. `failure` is raised in place of connecting;
  # `cert_store` trusts a local server. Yields the list, returns the block's value.
  def recording_starts(failure: nil, cert_store: nil)
    http, starts = Net::HTTP, []
    own = http.singleton_class.instance_method(:start) if http.singleton_class.method_defined?(:start, false)
    original = http.method(:start)
    http.define_singleton_method(:start) do |*arguments, **options, &block|
      starts << options.slice(:open_timeout, :read_timeout)
      raise failure if failure
      original.call(*arguments, **options, **(cert_store ? { cert_store: cert_store } : {}), &block)
    end
    yield starts
  ensure
    http.singleton_class.remove_method(:start)
    http.singleton_class.define_method(:start, own) if own
  end

  def with_local_voipms(*answers)
    key = OpenSSL::PKey::EC.generate("prime256v1")
    certificate = OpenSSL::X509::Certificate.new
    certificate.version, certificate.serial, certificate.public_key = 2, 1, key
    certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
    certificate.not_before, certificate.not_after = 1.minute.ago, 1.minute.from_now
    certificate.sign(key, OpenSSL::Digest.new("SHA256"))
    tls = OpenSSL::SSL::SSLContext.new.tap { it.cert, it.key = certificate, key }
    store = OpenSSL::X509::Store.new.tap { it.add_cert(certificate) }

    recording_starts(cert_store: store) { serving_locally(tls, answers) { |requests| yield requests } }
  end

  def serving_locally(tls, answers)
    TCPServer.open("127.0.0.1", 0) do |listener|
      local = URI("https://localhost:#{listener.local_address.ip_port}/api/v1/rest.php")
      server = OpenSSL::SSL::SSLServer.new(listener, tls)
      requests = []
      worker = Thread.new do
        loop do
          peer = server.accept
          begin
            request_line = peer.gets
            headers = {}
            while (line = peer.gets) && line != "\r\n"
              name, value = line.split(":", 2)
              headers[name.downcase] = value.strip
            end
            requests << [ peer.io.remote_address.ip_port, request_line, peer.read(Integer(headers.fetch("content-length"))) ]
            answer = answers.shift
            body = answer.is_a?(String) ? answer : (answer&.to_json || '{"status":"unexpected_request"}')
            peer.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
          ensure
            peer.close
          end
        end
      end
      stub_const(DurableAssistants::Voipms, :URL, local) { Timeout.timeout(4) { yield requests } }
    ensure
      worker&.kill&.join
    end
  end
end
