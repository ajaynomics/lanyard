require "net/http"
require "json"
require "socket"
require "uri"
require "async/websocket/client"
require "async/http/endpoint"
require "io/endpoint/unix_endpoint"

module DurableAssistants
  module PiDurable
    def self.setting(key)
      DurableAssistants.config(:pi_durable, key)
    end

    # HTTP over a Unix socket: production reaches the sidecar through
    # bin/agent-container's socket on the shared storage volume, so the
    # sidecar has no network listener at all (docs/agent.md).
    class UnixHTTP < Net::HTTP
      def initialize(socket_path, _port = nil)
        super("sidecar.local", 80)
        @socket_path = socket_path
      end

      # Never an ambient HTTP proxy: the socket is the destination.
      def proxy?
        false
      end

      private
        def connect
          io = Timeout.timeout(open_timeout, Net::OpenTimeout) { UNIXSocket.new(@socket_path) }
          @socket = Net::BufferedIO.new(io, read_timeout: read_timeout, write_timeout: write_timeout,
            continue_timeout: continue_timeout, debug_output: @debug_output)
          on_connect
        end
    end

    # No retries: a failed response does not prove that admission failed.
    class Client
      class Error < StandardError
        # The sidecar's fixed reason category (`model_unavailable`), when it gave one.
        # "no_answer" is this client's own: the request went, and no answer came.
        attr_reader :status, :category

        def initialize(status = 503, category = nil)
          @status = status
          @category = category
          super(category == "no_answer" ? "agent_unavailable: no answer; it may have been taken, so send again under the same request id" : "agent_unavailable")
        end

        def unanswered? = category == "no_answer"
      end

      # The sidecar isn't there: its socket is gone, nothing listens on it, or the old container, stopping, answers
      # 503 not_ready and passes nothing on (bin/agent-container), as while a deploy swaps it. Nothing was sent.
      # One known kind, so the report groups as one issue (GlitchTip 2281); still an Error, still a 503.
      class Unavailable < Error; end

      # Above the sidecar's worst-case running rebase (120s stop + 300s rebase + 120s start).
      REBASE_READ_TIMEOUT = 600
      # Above the bridge's 120 s stop (agent/computers.mjs, stopSprite).
      STOP_READ_TIMEOUT = 150

      # With `carry` ({ store:, conversationId: }), another install's thread,
      # which the sidecar reads from a copy of that install's store: given time.
      def conversation(access, request_id, carry: nil)
        return request("POST", "/v1/conversations", access, requestId: request_id) unless carry
        request("POST", "/v1/conversations", access, { requestId: request_id, carry: carry }, 1.megabyte, 120)
      end

      def snapshot(access, id)
        request("GET", path(id), access)
      end

      def active_invocation?(access, id, task_id:, call_id:, digest:)
        request("GET", path(id), access, { taskId: task_id, callId: call_id, digest: digest }, 1.kilobyte, 2)["activeInvocation"] == true
      end

      def submit(access, id, request_id:, content:, when_busy:, definition:)
        request("POST", "#{path(id)}/submissions", access,
          requestId: request_id, content: content, whenBusy: when_busy, definition: definition)
      end

      # The owned submission already froze its JSON, including its scope.
      # Transport credentials are deliberately read afresh, never persisted.
      def submit_prepared(access, id, body:, phone: false)
        # Fail closed on an older sidecar rather than dispatch under its old phone policy.
        route = phone ? "phone-chat-submissions" : "submissions"
        request("POST", "#{path(id)}/#{route}", access, body)
      end

      def phone_reply(access, id, submission_id)
        request("GET", "#{path(id)}/phone-submissions/#{escape(submission_id.to_s)}", access, {}, 16.kilobytes, 2)
      end

      def summarize_phone_report(access, id, request_id:, transcript:, model:, thinking_level:, claude_route:)
        request("POST", "#{path(id)}/phone-summaries", access,
          { requestId: request_id, transcript:, model:, thinkingLevel: thinking_level, claudeRoute: claude_route }.compact, 4.kilobytes, 22)
      end

      def post_phone_report(access, id, request_id:, content:)
        request("POST", "#{path(id)}/phone-reports", access, { requestId: request_id, content: }, 4.kilobytes, 5)
      end

      # A text the app already sent for the agent (Conversation#record_sent_text), kept as its
      # sender's entry, once per request id: it starts no run and sends nothing.
      def post_sent_text(access, id, request_id:, content:, sender:)
        request("POST", "#{path(id)}/sent-texts", access, { requestId: request_id, content:, author: { sender: } }, 4.kilobytes, 5)
      end

      # A run again on the thread as it stands, when its newest stopped because
      # its computer couldn't start (Conversation::ComputerRetry): { "continued" => bool }.
      def continue_after_computer(access, id)
        request("POST", "#{path(id)}/continuations", access)
      end

      # A doorbell for one waiting tool call; it carries no decision.
      def wake(access, id, key)
        request("POST", "#{path(id)}/wakes", access, key: key)
      end

      # Committed transcript entries after an entry id, oldest first.
      def entries(access, id, after: nil, limit: 200)
        # Entries carry screenshots; the sidecar bounds a page at about 3 MB,
        # but always sends one entry, and a person's message may hold four 5 MB
        # pictures, base64.
        request("GET", "#{path(id)}/entries", access, { after: after, limit: limit }.compact, 32.megabytes)
      end

      # A new conversation holding this one's entries up to and including `at`.
      # `into` ({ workspaceId:, cwd: }) files it under another agent of the same
      # person: a new agent that starts from this thread.
      def fork(access, id, request_id:, at:, into: nil)
        request("POST", "#{path(id)}/forks", access, { requestId: request_id, at: at, into: into }.compact)
      end

      # A summary of the conversation so far, made while it goes on (/compact).
      def compact(access, id, request_id:, instructions: nil)
        request("POST", "#{path(id)}/compactions", access, { requestId: request_id, instructions: instructions }.compact)
      end

      # The conversation's whole history as pi's session file (JSONL), passed
      # to the block in chunks as the sidecar writes it. The title names the
      # session in pi; the sidecar does not keep one.
      def export(access, id, title:, &chunks)
        request("GET", "#{path(id)}/export", access, { title: title }, nil, 30, &chunks)
      end

      # A message waiting for the agent made a steer or a follow-up (with
      # first, sent to the front of the queue), moved one place up or down, or
      # taken back; each says whether it was still waiting ("changed",
      # "moved", "withdrawn").
      def change_queued(access, id, queued_id, when_busy:, first: false)
        request("PATCH", "#{path(id)}/queued/#{escape(queued_id)}", access, { whenBusy: when_busy, first: (true if first) }.compact)
      end

      def move_queued(access, id, queued_id, to:)
        request("PUT", "#{path(id)}/queued/#{escape(queued_id)}/position", access, to: to)
      end

      def withdraw_queued(access, id, queued_id)
        request("DELETE", "#{path(id)}/queued/#{escape(queued_id)}", access)
      end

      def cancel(access, id, request_id, preserve_queue: false)
        request("POST", "#{path(id)}/cancellations", access, { requestId: request_id, preserveQueue: (true if preserve_queue) }.compact)
      end

      # One background helper, by the call that started it: whether it was
      # still running, and the calls it had made.
      def cancel_helper(access, id, call_id)
        request("POST", "#{path(id)}/helper_cancellations", access, callId: call_id)
      end

      # Whether one background helper, by the call that started it, still runs
      # ("running") or has ended ("terminal"); 404 when the sidecar has none.
      # A lookup: nothing stops.
      def helper(access, id, call_id)
        request("GET", "#{path(id)}/helpers", access, callId: call_id)
      end

      # Words for a background helper still working, read at its next step:
      # whether it took them (it had not ended).
      def message_helper(access, id, call_id, text:, request_id:)
        request("POST", "#{path(id)}/helper_messages", access, callId: call_id, text: text, requestId: request_id)
      end

      # Files Rails holds on a ledger row of its own (ReceivedMail::Files),
      # saved on the conversation's computer (`computer`, as in the
      # definition) as a tool's are: each fetched back by its place, and
      # what was said of each answered in order. A computer may wake and a
      # PDF be read, so it is given as long as the files are held.
      def save_files(access, id, computer:, task_id:, call_id:, files:)
        request("POST", "#{path(id)}/files", access, { computer: computer, taskId: task_id, callId: call_id, files: files },
          1.megabyte, Invocation::FILE_WITHIN.to_i)
      end

      def forge_file(access, id, task_id:, call_id:, digest:, transfer:, mode:, bytes:, sha256:)
        request("POST", "#{path(id)}/files", access, { taskId: task_id, callId: call_id, digest: digest,
          forge: { id: transfer, mode: mode, bytes: bytes, sha256: sha256 } }, 4.kilobytes, ForgeFiles::DEADLINE)
      end

      # A background helper for a workflow's step, under a call Rails names:
      # whether this request started it. Once per call; 429 while the caps are
      # full.
      def start_helper(access, id, call_id, task:, context: nil, model: nil, thinking: nil)
        request("POST", "#{path(id)}/helpers", access, { callId: call_id, task: task, context: context, model: model, thinking: thinking }.compact)
      end

      # The models the sidecar can run now and the thinking levels each
      # supports: pi-ai's catalogue, for the agent's settings (ModelCatalog).
      def models
        request("GET", "/v1/models", nil)
      end

      # The deploy creates this socket only after the new sidecar is ready.
      # A new socket must not inherit the earlier process's cached models.
      # None for a moment during a deploy's swap is no error (bin/agent-container); the catalogue's own read then
      # rides that gap out, and reports one that lasts.
      def models_cache_generation
        _, base, unix = transport
        return unless unix

        stat = File.stat(base.path)
        [ stat.dev, stat.ino, stat.ctime.to_i, stat.ctime.nsec ].join("-")
      rescue Errno::ENOENT
        "socket-unavailable"
      rescue SystemCallError => error
        Rails.error.report(error, handled: true)
        "socket-unavailable"
      rescue Error => error
        Rails.error.report(error, handled: true)
        nil
      end

      # A provider's owner console (Subscription, ApiKey): its subscription
      # and its API key, in one answer. Not about a person's conversation, so
      # no access scope. Each change names the version it saw; the sign-in
      # link comes back from start only.
      def subscription(provider)
        request("GET", subscription_path(provider), nil)
      end

      def start_subscription(provider, version)
        request("POST", "#{subscription_path(provider)}/start", nil, version: version)
      end

      # Exchanging the code with the provider can take up to 30 seconds.
      def finish_subscription(provider, version, id, code)
        request("POST", "#{subscription_path(provider)}/finish", nil, { version: version, id: id, code: code }, 1.megabyte, 40)
      end

      def disconnect_subscription(provider, version)
        request("POST", "#{subscription_path(provider)}/disconnect", nil, version: version)
      end

      # The owner's pasted API key (ApiKey): saving it (the sidecar checks it
      # with the provider first, up to 10 seconds) and removing it. Only its
      # last four characters ever come back.
      def save_api_key(provider, version, key)
        request("PUT", "#{subscription_path(provider)}/key", nil, { version: version, key: key }, 1.megabyte, 20)
      end

      def remove_api_key(provider, version)
        request("DELETE", "#{subscription_path(provider)}/key", nil, version: version)
      end

      # The SSH computers' public key, made on first use, for the person to add
      # to a machine's authorized_keys (docs/computers.md).
      def ssh_key(keyring:)
        request("GET", "/v1/computers/ssh/key", nil, { keyring: keyring })
      end

      # Whether a host's key is trusted, and its fingerprints: the trusted
      # ones, or what the host presents now. Reaching the host takes seconds.
      def ssh_host(host:, user:, keyring:, port: nil)
        request("GET", ssh_host_path(port), nil, { host: host, user: user, keyring: keyring, port: port }.compact, 1.megabyte, 70)
      end

      # Trusts the host's key, only if it still has the fingerprints the
      # person saw (409 when it does not).
      def trust_ssh_host(host:, user:, keyring:, port: nil, fingerprints:)
        request("POST", ssh_host_path(port), nil, { host: host, user: user, keyring: keyring, port: port, fingerprints: fingerprints }.compact, 1.megabyte, 70)
      end

      # One JSON-RPC message to a command connector, which the sidecar runs on
      # the conversation's computer (`computer`, as in the definition) from pi's
      # `entry`; the answer's `message` is the server's reply.
      def connector_message(access, id, name:, computer:, entry:, message:, read_timeout:, max_bytes:)
        request("POST", "#{path(id)}/connectors/#{escape(name)}/rpc", access,
          { computer: computer, entry: entry, message: message }, max_bytes, read_timeout)
      end

      # Whether opening the conversation's screen would bring its computer back from
      # cold storage: {"waking" => "cold"} or {"waking" => nil}. A lookup;
      # nothing wakes. `computer` is the agent's Sprite name prefix and `service` its
      # named Sprites service, if any (Computer#sidecar_target), as for each call below.
      def computer(access, id, computer:, service: nil)
        request("GET", "#{path(id)}/computer", access, { computer:, service: }.compact)
      end

      # Deletes the conversation's Sprite and its disk, for a deleted agent.
      # One already gone is fine. `platform` is "boxd" for a boxd machine
      # (Computer#platform), unsaid for a Sprite.
      def remove_computer(access, id, computer:, platform: nil, service: nil)
        request("DELETE", "#{path(id)}/computer", access, { computer:, platform:, service: }.compact)
      end

      # The conversation's agent was deleted: its work stops now and every row of it goes at the sidecar's next
      # start (agent/forget.mjs). 404 once it is gone.
      def forget(access, id)
        request("DELETE", path(id), access)
      end

      # Deleted agents' conversations still waiting for that start: { "waiting" => n, "since" => iso8601 }.
      def forgotten
        request("GET", "/v1/forgotten", nil)
      end

      # Stops the conversation's Sprite, its files kept (ComputerStopJob): `{ "stopped" => false }` for
      # one not running. 409 while its work still runs there.
      def stop_computer(access, id, computer:, service: nil)
        request("POST", "#{path(id)}/computer/stop", access, { computer:, service: }.compact, 1.megabyte, STOP_READ_TIMEOUT)
      end

      # Starts the conversation's computer before its first message (ComputerPrewarmJob), named as in its
      # definition (Computer#descriptor). Answered at once, `{ "waking" => true }`: a first start takes
      # minutes, and the sidecar finishes it, or says why not, on its own.
      def wake_computer(access, id, computer:)
        request("POST", "#{path(id)}/computer/wake", access, computer: computer)
      end

      def rebase_computer(access, id, computer:, image:, service: nil)
        request("POST", "#{path(id)}/computer/rebase", access, { computer:, image:, service: }.compact, 1.megabyte, REBASE_READ_TIMEOUT)
      end

      # The agent's screen: a websocket to the sidecar, which wakes the
      # conversation's Sprite (up to two minutes) and pipes it to the screen's
      # websockify. `computer` is the agent's Sprite name prefix, and `size`
      # what the Sprite is made with if this makes it ("4,8192,16384"; nil for
      # the install's default). `keep_image` leaves the guest files its image
      # made (Computer#descriptor): an ordinary screen says only true, a
      # retained one (no `computer`) either way, since unsaid there leaves
      # them alone. `idle_stop` makes it a Sprite that sleeps when idle
      # (Computer#self_serve?). `platform` is "boxd" for a boxd machine
      # (Computer#platform), unsaid for a Sprite and a retained screen. Yields
      # the open connection; runs in the request's fiber under Falcon.
      def screen(access, id, computer:, size: nil, keep_image: nil, idle_stop: nil, ssh_screen: nil, service: nil, platform: nil, &block)
        token, base, unix = transport
        query = { actorId: access.actor_id, workspaceId: access.workspace_id, computer: computer, size: size,
                  keepImage: (computer ? (true if keep_image) : keep_image), idleStop: (true if computer && idle_stop),
                  service: (service if computer), platform: (platform if computer) }.compact
        query.merge!(sshScreen: true, screenBinding: ssh_screen) if ssh_screen
        query = URI.encode_www_form(query)
        url = "#{unix ? "http://sidecar.local" : "#{base.scheme}://#{base.host}:#{base.port}"}#{path(id)}/screen?#{query}"
        endpoint = Async::HTTP::Endpoint.parse(url, (IO::Endpoint.unix(base.path) if unix))
        Async::WebSocket::Client.connect(endpoint, headers: [ [ "authorization", "Bearer #{token}" ] ], &block)
      rescue Async::WebSocket::ConnectionError, IOError, SystemCallError
        raise Error
      end

      private
        # An older sidecar ignores extra fields on its port-22 route. Fail closed instead.
        def ssh_host_path(port) = (port.nil? ? "/v1/computers/ssh/host" : "/v1/computers/ssh/endpoint")

        def path(id)
          "/v1/conversations/#{escape(id)}"
        end

        def subscription_path(provider)
          "/v1/subscriptions/#{escape(provider)}"
        end

        def escape(value)
          raise Error.new(422) unless value.is_a?(String) && value.match?(%r{\A[\w.:|+/=-]{1,512}\z})
          URI.encode_www_form_component(value)
        end

        # With a block, the answer's body is passed on in chunks as it arrives,
        # once its status says it is one; nothing is parsed or kept here.
        # The token, the sidecar's address and whether it is a Unix socket.
        def transport
          token = PiDurable.setting(:sidecar_token)
          raise Error unless token.is_a?(String) && token.length >= 16 && token != PiDurable.setting(:rails_token)

          base = URI(PiDurable.setting(:sidecar_url).to_s)
          unix = base.scheme == "unix"
          raise Error unless base.userinfo.nil? && base.query.nil? && base.fragment.nil?
          raise Error unless unix ? base.host.blank? && base.path.to_s.start_with?("/") && !base.path.end_with?("/") :
            %w[http https].include?(base.scheme) && base.host && [ "", "/" ].include?(base.path)
          [ token, base, unix ]
        rescue URI::InvalidURIError
          raise Error
        end

        def request(method, path, access, payload = {}, max_bytes = 1.megabyte, read_timeout = 10, &chunks)
          token, base, unix = transport

          uri = unix ? URI("http://sidecar.local") : base.dup
          uri.path = path
          data = if payload.is_a?(String)
            payload
          elsif access
            payload.merge(actorId: access.actor_id, workspaceId: access.workspace_id)
          else
            payload
          end
          # A conversation's scope is read from the query, a DELETE's included.
          uri.query = URI.encode_www_form(data) if method == "GET" || (method == "DELETE" && access)
          message = Net::HTTPGenericRequest.new(method, method != "GET", true, uri.request_uri)
          message["Authorization"] = "Bearer #{token}"
          message["Accept"] = chunks ? "*/*" : "application/json"
          if method != "GET"
            message["Content-Type"] = "application/json"
            message.body = data.is_a?(String) ? data : JSON.generate(data)
          end

          # Ignore ambient HTTP_PROXY; the destination is explicit app configuration.
          http = unix ? UnixHTTP.new(base.path) : Net::HTTP.new(uri.hostname, uri.port, nil)
          http.use_ssl = uri.scheme == "https" unless unix
          http.open_timeout = 2
          http.read_timeout = read_timeout
          http.write_timeout = 3
          # Asked once: Net::HTTP would send a GET again after a read timeout, holding the caller twice as long.
          http.max_retries = 0
          return stream(http, message, &chunks) if chunks
          response = http.request(message)
          refuse_failure(response)
          raise Error.new(502) if response.body.to_s.bytesize > max_bytes
          result = JSON.parse(response.body)
          raise Error.new(502) unless result.is_a?(Hash)
          result
        rescue Net::ReadTimeout, EOFError, Errno::ECONNRESET, Errno::EPIPE
          # Sent, and no answer came. The sidecar goes on with a request whose
          # asker has gone (agent/server.mjs never cancels one), so it may have
          # acted on it all the same: unlike a refusal, this is no proof it did not.
          raise Error.new(503, "no_answer")
        rescue Errno::ENOENT, Errno::ECONNREFUSED
          raise Unavailable
        rescue JSON::ParserError, URI::InvalidURIError, IOError, SystemCallError, Timeout::Error, SocketError, OpenSSL::SSL::SSLError, Net::OpenTimeout
          raise Error
        end

        def stream(http, message)
          http.request(message) do |response|
            refuse_failure(response)
            response.read_body { yield it }
          end
          nil
        end

        def refuse_failure(response)
          status = response.code.to_i
          return if status.between?(200, 299)
          category = category_of(response)
          raise Unavailable.new(status, category) if status == 503 && category == "not_ready"
          raise Error.new([ 400, 401, 403, 404, 409, 412, 413, 422, 429, 503 ].include?(status) ? status : 502, category)
        end

        def category_of(response)
          category = JSON.parse(response.body.to_s)["error"] if response.body.to_s.bytesize <= 4_096
          category if category.is_a?(String) && category.match?(/\A[a-z_]{1,64}\z/)
        rescue JSON::ParserError
          nil
        end
    end
  end
end
