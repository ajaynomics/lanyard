require "test_helper"
require "open3"
require "socket"

# An operator's bin/rails runner or console is not the app: its typos, its `exit 1` and the errors of a script it
# loads went to GlitchTip as if they were the app's (no app frame). The scripts that call runner (lanyard's bin/check-rollback and bin/sprite-refresh, the host's
# lanyard-deploy) read its exit and output, and none looks in GlitchTip. Only a real production boot shows what
# reaches GlitchTip, so each case boots one, its DSN at a made-up GlitchTip here.
class GlitchtipOperatorSessionsTest < ActiveSupport::TestCase
  setup do
    @server = TCPServer.new("127.0.0.1", 0)
    @posts = Queue.new
    @listener = Thread.new do
      loop do
        client = @server.accept
        line = client.gets.to_s
        headers = {}
        while (header = client.gets) && header != "\r\n"
          name, value = header.split(":", 2)
          headers[name.downcase] = value.strip
        end
        client.read(headers["content-length"].to_i)
        @posts << line.split[1]
        client.write "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        client.close
      end
    rescue IOError
      nil
    end
  end

  teardown do
    @server.close
    @listener.join(5)
  end

  test "the app's own process still reports to GlitchTip" do
    output, status = boot("ruby", "-e", <<~RUBY)
      require "./config/environment"
      Rails.error.report(RuntimeError.new("the app's"))
      Sentry.close
    RUBY

    assert status.success?, output
    assert_operator posts.grep(%r{/api/1/envelope/}).size, :>=, 1, "the made-up GlitchTip got the app's report:\n#{output}"
  end

  test "an operator's runner reports nothing to GlitchTip, its error still on its own stderr and exit" do
    output, status = boot("bin/rails", "runner", <<~RUBY)
      Rails.error.report(RuntimeError.new("an operator's report"))
      nil.not_a_method
    RUBY

    assert_not status.success?
    assert_match "not_a_method", output
    assert_empty posts, "nothing reached GlitchTip"
  end

  test "an operator's console reports nothing to GlitchTip" do
    output, status = boot("bin/rails", "console", stdin: <<~RUBY)
      Rails.error.report(RuntimeError.new("an operator's report"))
      puts "console: " + Sentry.initialized?.inspect
    RUBY

    assert status.success?, output
    assert_match "console: false", output
    assert_empty posts, "nothing reached GlitchTip"
  end

  private
    def boot(*command, stdin: "")
      env = { "RAILS_ENV" => "production", "SECRET_KEY_BASE_DUMMY" => "1", "APP__URL" => "https://boot.example.test",
              "GLITCHTIP__DSN" => "http://publickey@127.0.0.1:#{@server.addr[1]}/1" }
      Open3.capture2e(env, *command, stdin_data: stdin, chdir: Rails.root.to_s)
    end

    def posts
      [].tap { |all| all << @posts.pop until @posts.empty? }
    end
end
