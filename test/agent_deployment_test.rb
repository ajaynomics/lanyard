require "test_helper"
require "yaml"
require "erb"
require "socket"
require "open3"
require "tmpdir"
require "fileutils"
require_relative "test_helpers/agent_test_helper"

# How the Pi Durable sidecar is deployed (docs/agent.md): Node in the image,
# its own Kamal role beside web and job, reachable only through a Unix socket
# on the shared volume, and its callbacks admitted by the web role's alias.
# Read from the files a deploy loads, and run where a process is involved.
class AgentDeploymentTest < ActiveSupport::TestCase
  include AgentTestHelper

  SOCKET = "/rails/storage/agent/sidecar.sock".freeze

  def merged(destination)
    load = ->(path) { YAML.safe_load(ERB.new(Rails.root.join(path).read).result, aliases: true) }
    load.call("config/deploy.yml").deep_merge(load.call("config/deploy.#{destination}.yml"))
  end

  def destinations = Dir[Rails.root.join("config/deploy.*.yml").to_s].map { |path| File.basename(path)[/\Adeploy\.(.+)\.yml\z/, 1] }

  test "every destination runs the sidecar as its own private role beside web" do
    destinations.each do |destination|
      config = merged(destination)
      roles = config.fetch("servers")
      web, job, agent = roles.values_at("web", "job", "agent")

      assert agent, "#{destination} has no agent role"
      assert_equal "bin/agent-container", agent["cmd"], destination
      assert_equal false, agent["proxy"], "#{destination}: kamal-proxy must never route to the sidecar"
      assert_equal web.fetch("hosts"), agent.fetch("hosts"), "#{destination}: the sidecar must share web's volume and host"
      assert_empty agent.fetch("options", {}).keys & %w[publish p network-alias network], "#{destination}: the sidecar publishes nothing"
      assert_equal SOCKET, agent.dig("env", "clear", "AGENT_SOCKET"), destination
      # The shared volume's socket answers for whichever container serves it, the old one included: Docker's check
      # is this container's own wrapper, booted, which Kamal can wait for without the store.
      assert_equal "/rails/bin/agent-booted", agent.dig("options", "health-cmd"), "#{destination}: the agent's health check is its own wrapper"
      assert_equal "http://#{web.dig('options', 'network-alias')}", agent.dig("env", "clear", "AGENT_RAILS_URL"), destination
      assert_equal "unix://#{SOCKET}", web.dig("env", "clear", "PI_DURABLE__SIDECAR_URL"), destination
      assert_includes config.fetch("volumes").join, ":/rails/storage", "#{destination}: the store must live on the volume"

      tokens = %w[PI_DURABLE__SIDECAR_TOKEN PI_DURABLE__RAILS_TOKEN]
      [ web, job, agent ].each { |role| assert_empty tokens - role.dig("env", "secret"), destination }
      assert_not_includes agent.dig("env", "secret"), "RAILS_MASTER_KEY", "#{destination}: the sidecar never needs the app's credentials"
      %w[ OPENAI_API_KEY GATEWAY_KEY ].each { assert_not_includes Array(web.dig("env", "secret")), it, "#{destination}: the provider key is the sidecar's alone" }
    end
  end

  test "the image carries Node and the locked sidecar packages" do
    dockerfile = Rails.root.join("Dockerfile").read

    assert_match(/^FROM docker\.io\/library\/node:\d+\.\d+\.\d+-bookworm-slim@sha256:\h{64} AS node$/, dockerfile, "Node is pinned to a release and its digest")
    assert_match(%r{^COPY --from=node /usr/local/bin/node /usr/local/bin/node$}, dockerfile)
    assert_match(/npm-cli\.js ci --ignore-scripts --omit=dev/, dockerfile, "packages come from agent/package-lock.json, scripts off")
    assert_match(/^CMD \["\.\/bin\/falcon"\]/, dockerfile, "web still runs Falcon; the sidecar is the agent role's command")
    assert_includes Rails.root.join(".dockerignore").read, "/agent/node_modules"
  end

  test "the client reaches the sidecar over a Unix socket" do
    Dir.mktmpdir("agent-socket") do |dir|
      path = File.join(dir, "sidecar.sock")
      server = UNIXServer.new(path)
      seen = Thread.new do
        client = server.accept
        head = +""
        head << client.gets until head.end_with?("\r\n\r\n")
        body = { id: 12, status: "done", entries: [], pendingInputs: [], usage: nil }.to_json
        client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        client.close
        head
      end
      install_sidecar_settings
      Rails.application.config.x.pi_durable = { sidecar_url: "unix://#{path}", sidecar_token: SIDECAR_TOKEN, rails_token: RAILS_TOKEN }

      result = DurableAssistants::PiDurable::Client.new.snapshot(synthetic_access, "12")

      assert_equal "done", result["status"]
      request = seen.value
      assert_match(%r{\AGET /v1/conversations/12\?actorId=alice&workspaceId=one HTTP/1\.1\r\n}, request)
      assert_includes request, "Authorization: Bearer #{SIDECAR_TOKEN}\r\n"
    ensure
      server&.close
      remove_sidecar_settings
    end
  end

  # A sidecar that takes the request and never answers is asked once: after the read timeout (10 s) the client
  # says so, never a hidden second try (Net::HTTP's max_retries defaults to 1 for a GET), which held a Rails
  # thread for 20 s on every stuck sync (GlitchTip 2523-2525).
  test "a sidecar that never answers is asked once, and the client gives up at the read timeout" do
    Dir.mktmpdir("agent-socket") do |dir|
      path = File.join(dir, "sidecar.sock")
      server = UNIXServer.new(path)
      asked, held = Queue.new, []
      listener = Thread.new do
        loop do
          client = server.accept
          held << client
          head = +""
          head << client.gets.to_s until head.end_with?("\r\n\r\n") || client.eof?
          asked << head
        end
      rescue IOError, Errno::EBADF
        nil
      end
      install_sidecar_settings
      Rails.application.config.x.pi_durable = { sidecar_url: "unix://#{path}", sidecar_token: SIDECAR_TOKEN, rails_token: RAILS_TOKEN }

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = assert_raises(DurableAssistants::PiDurable::Client::Error) { DurableAssistants::PiDurable::Client.new.entries(synthetic_access, "12") }
      waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert_equal [ 503, "no_answer" ], [ error.status, error.category ]
      assert_equal 1, asked.size, "the sidecar was asked #{asked.size} times"
      assert_in_delta 10, waited, 2
    ensure
      server&.close
      held&.each(&:close)
      listener&.kill
      remove_sidecar_settings
    end
  end

  test "a socket URL must name an absolute socket path and nothing else" do
    install_sidecar_settings
    [ "unix://host/x.sock", "unix:relative.sock", "unix:///dir/", "unix:///x.sock?query=1", "ftp://127.0.0.1" ].each do |url|
      Rails.application.config.x.pi_durable = { sidecar_url: url, sidecar_token: SIDECAR_TOKEN, rails_token: RAILS_TOKEN }
      error = assert_raises(DurableAssistants::PiDurable::Client::Error, url) { DurableAssistants::PiDurable::Client.new.snapshot(synthetic_access, "12") }
      assert_equal 503, error.status, url
    end
  ensure
    remove_sidecar_settings
  end

  test "only the sidecar callbacks skip host authorization" do
    ok = ->(_env) { [ 200, {}, [ "ok" ] ] }
    guard = ActionDispatch::HostAuthorization.new(ok, [ "app.example" ], **Rails.application.config.host_authorization)
    call = ->(method, path) { guard.call(Rack::MockRequest.env_for("http://app-web#{path}", method: method)).first }

    sidecar_routes = Rails.application.routes.routes.select { |route| route.defaults[:controller]&.start_with?("sidecar/") }
    agent_prefix_routes = Rails.application.routes.routes.select { |route| route.path.spec.to_s.start_with?("/agent/") }
    assert_equal sidecar_routes.map { it.path.spec.to_s }.sort, agent_prefix_routes.map { it.path.spec.to_s }.sort
    assert_operator sidecar_routes.size, :>=, 11 # 12 until /agent/held_posts went (#1625)
    paths = sidecar_routes.map { |route| route.path.spec.to_s.delete_suffix("(.:format)") }
    assert_includes paths, "/agent/sprite_images"
    assert_includes paths, "/agent/errors"

    sidecar_routes.each do |route|
      path = route.path.spec.to_s.delete_suffix("(.:format)")
      assert_equal "POST", route.verb, path
      controller_class = "#{route.defaults[:controller].camelize}Controller".constantize
      assert_operator controller_class, :<, Sidecar::PrivateController, path
      assert_equal 200, call.("POST", path), path
      assert_equal 403, call.("GET", path), path
    end

    assert_equal 403, call.("POST", "/agents/1/conversations")
    assert_equal 403, call.("GET", "/conversations/1")
  end

  # bin/agent starts Node with a clean environment, so a setting the sidecar
  # reads that bin/agent does not pass is one nobody can set. The Sprites and
  # boxd bridges are the sidecar's children and inherit that same environment;
  # sprite-boot.mjs is read by the sidecar and its Sprites bridge alike. A test
  # tells each a shorter timing or a stand-in's port by an argument instead.
  test "every setting the sidecar and its computers' bridges read reaches them through bin/agent" do
    passed = Rails.root.join("bin/agent").read.scan(/^\s+(?:\$\{[A-Z_]+\+)?([A-Z][A-Z0-9_]*)=/).flatten

    %w[agent/server.mjs agent/sprites-bridge.mjs agent/sprite-boot.mjs agent/boxd-bridge.mjs].each do |file|
      read = Rails.root.join(file).read.scan(/process\.env\.([A-Z][A-Z0-9_]*)/).flatten.uniq
      # bin/agent-container owns the socket and forwards it to the sidecar's port.
      assert_empty read - passed - %w[AGENT_SOCKET], "read by #{file}, never passed by bin/agent"
    end
    assert_includes passed, "AGENT_SHELL_NETWORK", "the scan has stopped seeing what bin/agent passes"
    assert_includes Rails.root.join("agent/boxd-bridge.mjs").read.scan(/process\.env\.([A-Z][A-Z0-9_]*)/).flatten, "BOXD_API_KEY",
      "the scan has stopped seeing what the boxd bridge reads"
  end

  # Each program a Sprite's guest runs gets only the environment
  # agent/guest/entrypoint.sh gives its user (as_agent, as_browser, as_desk,
  # as_relay); the scripts the browser's spawner runs get its fixed one and
  # the AGENT_* values their caller hands over (spawner.mjs). A setting one
  # reads that none of those names is one nobody can set: a test's knob.
  test "every setting a Sprite's guest programs read is one agent/guest/entrypoint.sh gives them" do
    entrypoint = Rails.root.join("agent/guest/entrypoint.sh").read
    given = entrypoint.scan(/^as_\w+\(\) \{\n(.*?)^\}/m).flatten.join.scan(/(?<![A-Za-z0-9_$])([A-Z][A-Z0-9_]*)=/).flatten.uniq
    spawner = Rails.root.join("agent/guest/spawner.mjs").read[/const childEnv = Object\.freeze\(\{(.*?)\}\);/m, 1].to_s.scan(/\b([A-Z][A-Z0-9_]*):/).flatten
    shipped = Rails.root.join("Dockerfile.agent").read.scan(%r{^COPY (agent/\S+\.m?js(?: agent/\S+\.m?js)*) /opt/agent/$}).flatten.join(" ").split

    assert_includes given, "SPRITE_SPAWN_SCRIPTS", "the scan has stopped seeing what the entrypoint gives"
    assert_includes spawner, "PI_TELEMETRY", "the scan has stopped seeing the spawner's fixed environment"
    assert_includes shipped, "agent/guest/spawner.mjs", "the scan has stopped seeing the guest's programs"
    assert_includes shipped, "agent/sprite-relay.mjs", "the scan has stopped seeing the guest's programs"
    # Each program's arguments are the tests' alone (--allow-root, --no-sandbox, a stand-in's port or path):
    # the entrypoint starts every one with none.
    started = entrypoint.scan(/^\s*spawn \S+ as_\w+ node "\$GUEST\/([\w.-]+)"(.*)$/)
    assert_equal %w[cdp.mjs server.js spawner.mjs spawner.mjs sprite-relay.mjs], started.map(&:first).sort, "the scan has stopped seeing what the entrypoint starts"
    started.each { |program, rest| assert_empty rest, "agent/guest/entrypoint.sh passes #{program} arguments" }
    shipped.each do |file|
      read = Rails.root.join(file).read.scan(/process\.env\.([A-Z][A-Z0-9_]*)/).flatten.uniq
      assert_empty read - given - spawner - read.grep(/\AAGENT_/), "read by #{file}, never given by agent/guest/entrypoint.sh"
    end
  end

  # One setting names the computer image: Rails records it on each computer
  # and bin/agent hands it to the sidecar as SPRITES_IMAGE, so the two can't
  # drift. SPRITES_IMAGE alone is ignored (no fallback).
  test "bin/agent makes Sprites from PI_DURABLE__COMPUTER_IMAGE" do
    line = Rails.root.join("bin/agent").read[/^\s+(SPRITES_IMAGE=.*) \\$/, 1]
    assert line, "bin/agent no longer passes SPRITES_IMAGE"
    image = ->(env) { Open3.capture2(env, "bash", "-c", "env -i #{line} printenv SPRITES_IMAGE", unsetenv_others: true).first.chomp }

    assert_equal "registry/app-agent:new", image.({ "PI_DURABLE__COMPUTER_IMAGE" => "registry/app-agent:new", "SPRITES_IMAGE" => "registry/app-agent:old" })
    assert_equal "", image.({ "SPRITES_IMAGE" => "registry/app-agent:old" })
    assert_equal "", image.({})
  end

  # bin/agent-container copied beside a stand-in bin/agent that answers /up as
  # the sidecar does: 503 store_already_owned until the old owner lets go.
  test "the container waits for the store's owner, then serves only its socket" do
    with_container do |run|
      pid, socket, released, output = run.call
      2.times { assert_equal "waiting_for_store_owner", next_event(output) }
      assert_nil Process.wait(pid, Process::WNOHANG), "it gave up while the old owner still held the store"
      assert File.file?(socket), "it replaced the old owner's socket before it owned the store"

      FileUtils.touch(released)
      event = next_event(output)
      event = next_event(output) while event == "waiting_for_store_owner"
      assert_equal "serving", event
      assert File.socket?(socket)
      response = DurableAssistants::PiDurable::UnixHTTP.new(socket).get("/v1/anything")
      assert_equal "200", response.code
      assert_equal "/v1/anything", JSON.parse(response.body).fetch("path")

      Process.kill("TERM", pid)
      _, status = Process.wait2(pid)
      assert_equal 0, status.exitstatus
      assert_not File.exist?(socket), "the socket outlived its sidecar"
    end
  end

  # A deploy's SIGTERM stops the sidecar first and removes the socket only once it has
  # let go of the store, so a caller meanwhile gets an answer (503 not_ready, as GET /up says while the store is
  # owned elsewhere) and never a missing socket (ENOENT). Nothing is queued and nothing is passed on to a stopping sidecar.
  test "a stopping container keeps its socket, answering not_ready, until its sidecar has let go" do
    with_container("FAKE_SLOW_STOP" => "1") do |run|
      pid, socket, released, output = run.call
      FileUtils.touch(released)
      event = next_event(output)
      event = next_event(output) while event == "waiting_for_store_owner"
      assert_equal "serving", event

      Process.kill("TERM", pid)
      Timeout.timeout(10) { sleep 0.05 until File.exist?("#{released}.stopping") }
      assert_nil Process.wait(pid, Process::WNOHANG), "it exited before its sidecar let go"
      assert File.socket?(socket), "the socket went before the sidecar let go of the store"
      response = DurableAssistants::PiDurable::UnixHTTP.new(socket).post("/v1/conversations/12/submissions", "{}")
      assert_equal [ "503", "not_ready" ], [ response.code, JSON.parse(response.body).fetch("error") ]
      assert_not File.exist?("#{released}.forwarded"), "a request reached the stopping sidecar"

      FileUtils.touch("#{released}.let-go")
      _, status = Timeout.timeout(30) { Process.wait2(pid) }
      assert_equal 0, status.exitstatus
      assert_not File.exist?(socket), "the socket outlived its sidecar"
    end
  end

  # Docker's check runs inside the container it checks, so a file outside the shared volume is that container's own.
  # It says the wrapper booted, waiting for the store or serving: not that the sidecar is ready. Kamal starts the new
  # container and waits for its check before it stops the old one, which holds the store until then, so a check that
  # waited for readiness could never pass.
  test "the health check passes on this container's own booted wrapper, never on another container's socket" do
    with_container do |run, dir|
      booted = File.join(dir, "booted")
      check = -> { system({ "AGENT_BOOTED_FILE" => booted }, Rails.root.join("bin/agent-booted").to_s, out: File::NULL, err: File::NULL) }
      socket = File.join(dir, "sidecar.sock")
      File.delete(socket)
      old = UNIXServer.new(socket)
      assert_not check.call, "the old container's live socket passed the new container's check"

      pid, _socket, released, output = run.call
      assert_equal "waiting_for_store_owner", next_event(output)
      assert check.call, "a wrapper waiting for the store has booted"

      old.close
      FileUtils.touch(released)
      event = next_event(output)
      event = next_event(output) while event == "waiting_for_store_owner"
      assert_equal "serving", event
      assert check.call, "a serving wrapper has booted"

      Process.kill("TERM", pid)
      _, status = Timeout.timeout(30) { Process.wait2(pid) }
      assert_equal 0, status.exitstatus
      assert_not check.call, "a wrapper that has exited passed"
    end
  end

  test "any other reason the sidecar is not ready stops the container" do
    with_container("FAKE_REASON" => "configuration_or_storage_failure") do |run|
      pid, socket, = run.call
      _, status = Timeout.timeout(20) { Process.wait2(pid) }
      assert_equal 1, status.exitstatus
      assert File.file?(socket), "a sidecar that never became ready touched the socket"
    end
  end

  test "invalid JSON from /up fails immediately with SyntaxError without waiting for deadline" do
    with_container("FAKE_RAW_BODY" => "not json", "AGENT_OWNER_WAIT" => "30") do |run|
      pid, socket, _released, output = run.call
      payload = Timeout.timeout(10) { next_event_payload(output) }
      _, status = Timeout.timeout(10) { Process.wait2(pid) }
      assert_equal 1, status.exitstatus
      assert_equal "not_ready", payload["category"]
      assert_equal "SyntaxError", payload["reason"]
      assert File.file?(socket), "a sidecar that returned invalid JSON touched the socket"
    end
  end

  test "connection refused until deadline reports the last error class" do
    with_container("FAKE_NO_LISTEN" => "1", "AGENT_OWNER_WAIT" => "1") do |run|
      pid, _socket, _released, output = run.call
      payload = Timeout.timeout(10) { next_event_payload(output) }
      _, status = Timeout.timeout(10) { Process.wait2(pid) }
      assert_equal 1, status.exitstatus
      assert_equal "not_ready", payload["category"]
      assert_equal "TypeError", payload["reason"]
    end
  end

  test "readiness retries transient fetch errors until the sidecar is ready" do
    with_container("FAKE_DROP_FIRST" => "1") do |run|
      pid, socket, released, output = run.call
      FileUtils.touch(released)
      assert_equal "serving", next_event(output)
      assert File.socket?(socket)

      Process.kill("TERM", pid)
      _, status = Timeout.timeout(10) { Process.wait2(pid) }
      assert_equal 0, status.exitstatus
    end
  end

  private
    # As long as the container itself waits for the store's owner
    # (AGENT_OWNER_WAIT): on a busy host the stand-in sidecar can take
    # seconds to start and answer.
    def next_event(io, seconds = 30) = next_event_payload(io, seconds).fetch("category")

    def next_event_payload(io, seconds = 30)
      flunk "timed out after #{seconds} seconds" unless IO.select([ io ], nil, nil, seconds)
      line = io.gets
      flunk "container exited before logging its next event" unless line
      JSON.parse(line)
    end

    def with_container(env = {})
      Dir.mktmpdir("agent-container") do |dir|
        FileUtils.mkdir_p(File.join(dir, "bin"))
        FileUtils.cp(Rails.root.join("bin/agent-container"), File.join(dir, "bin/agent-container"))
        File.write(File.join(dir, "bin/agent"), <<~JS)
          #!/usr/bin/env node
          const fs = require('node:fs');
          if (process.env.FAKE_NO_LISTEN) {
            setInterval(() => {}, 1000);
          } else {
            let dropped = false;
            require('node:http').createServer((request, response) => {
              const reply = (status, body) => { response.writeHead(status, { 'content-type': 'application/json' }); response.end(JSON.stringify(body)); };
              if (request.url !== '/up') { if (fs.existsSync(process.env.FAKE_RELEASED + '.stopping')) fs.writeFileSync(process.env.FAKE_RELEASED + '.forwarded', ''); return reply(200, { path: request.url }); }
              if (process.env.FAKE_DROP_FIRST && !dropped) { dropped = true; return request.socket.destroy(); }
              if (process.env.FAKE_RAW_BODY) { response.writeHead(200, { 'content-type': 'text/plain' }); return response.end(process.env.FAKE_RAW_BODY); }
              if (process.env.FAKE_REASON) return reply(503, { ready: false, reason: process.env.FAKE_REASON });
              fs.existsSync(process.env.FAKE_RELEASED) ? reply(200, { ready: true }) : reply(503, { ready: false, reason: 'store_already_owned' });
            }).listen(Number(process.env.AGENT_PORT), '127.0.0.1');
          }
          // FAKE_SLOW_STOP: as agent/server.mjs, a stop takes time, holding the store until told to let go.
          process.on('SIGTERM', () => {
            if (!process.env.FAKE_SLOW_STOP) process.exit(0);
            fs.writeFileSync(process.env.FAKE_RELEASED + '.stopping', '');
            setInterval(() => { if (fs.existsSync(process.env.FAKE_RELEASED + '.let-go')) process.exit(0); }, 50);
          });
        JS
        FileUtils.chmod(0o755, File.join(dir, "bin/agent"))
        socket = File.join(dir, "sidecar.sock")
        File.write(socket, "an earlier owner's socket")
        released = File.join(dir, "released")
        port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
        pid = nil
        out_read, out_write = IO.pipe
        run = lambda do
          pid = Process.spawn({ "AGENT_PORT" => port.to_s, "AGENT_SOCKET" => socket, "AGENT_OWNER_WAIT" => "30",
                                "AGENT_BOOTED_FILE" => File.join(dir, "booted"), "FAKE_RELEASED" => released }.merge(env), File.join(dir, "bin/agent-container"),
                              out: out_write, err: File::NULL, pgroup: true)
          out_write.close
          [ pid, socket, released, out_read ]
        end
        yield run, dir
      ensure
        out_write&.close unless out_write&.closed?
        out_read&.close unless out_read&.closed?
        if pid
          begin
            Process.kill("-KILL", pid)
            Process.wait(pid)
          rescue Errno::ESRCH, Errno::ECHILD
            nil
          end
        end
      end
    end
end
