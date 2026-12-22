require "test_helper"

class Tool::Forge::PatchAndReadResultTest < ActiveSupport::TestCase
  SHA = "a" * 40
  OTHER_SHA = "b" * 40

  test "Patch.excerpt accepts clean unified diffs and refuses hash mismatch, binary patches, unsafe paths, or secrets" do
    valid = <<~DIFF
      diff --git a/app/models/note.rb b/app/models/note.rb
      --- a/app/models/note.rb
      +++ b/app/models/note.rb
      @@ -1 +1 @@
      -old
      +new
      diff --git a/old.txt b/new.txt
      rename from old.txt
      rename to new.txt
      --- /dev/null
      +++ b/added.txt
    DIFF
    reply = { "bytes" => valid.bytesize, "sha256" => Digest::SHA256.hexdigest(valid) }

    result = Tool::Forge::Patch.excerpt(valid, reply)
    assert_equal valid, result.fetch("untrusted_patch")
    assert_equal Tool::Forge::Patch::NOTE, result.fetch("patch_notice")
    assert_equal false, result.fetch("truncated")

    assert_nil Tool::Forge::Patch.excerpt(valid, reply.merge("bytes" => valid.bytesize + 1))
    assert_nil Tool::Forge::Patch.excerpt(valid, reply.merge("sha256" => "0" * 64))

    [
      "diff --git a/../etc/passwd b/app/x.rb\n",
      "diff --git a/.git/config b/app/x.rb\n",
      "diff --git a/app/x.rb b/app/x.rb extra\n",
      "--- /etc/passwd\n",
      "rename to ~/secret\n",
      "rename from a\\b\n",
      "Binary files a/x and b/x differ\n",
      "GIT binary patch\n",
      "+Authorization: Bearer topsecret\n"
    ].each do |bad|
      bad_reply = { "bytes" => bad.bytesize, "sha256" => Digest::SHA256.hexdigest(bad) }
      assert_nil Tool::Forge::Patch.excerpt(bad, bad_reply), "should refuse #{bad.inspect}"
    end
  end

  test "ReadResult.clean? blocks secret shapes and invalid UTF-8, and confirmed enforces echoed selectors" do
    assert Tool::Forge::ReadResult.clean?({ "status" => "ok", "items" => [ "plain text", 42, nil ] })
    # Only the bridge's own minimum scan refuses a reply (forge_wrapper/CONTRACT.md), not
    # a key shape of the agent's masking, which is gone.
    assert Tool::Forge::ReadResult.clean?({ "body" => "AWS AKIA#{"Z" * 16} and API_KEY=fakefakefake01" })
    [
      "\xff".dup.force_encoding(Encoding::UTF_8),
      [ "-----BEGIN ", "PRIVATE KEY-----" ].join,
      [ "ghp_", "example123456" ].join,
      "Proxy-Authorization: Basic abc",
      "https://#{ "user" }:#{ "pass" }@example.test/repo",
      "token: #{"a" * 40}"
    ].each do |secret|
      assert_not Tool::Forge::ReadResult.clean?({ "nested" => [ secret ] }), "should reject #{secret.inspect}"
    end

    pr_op = { "verb" => "pr", "repo" => "sample/project", "number" => 12 }
    pr_reply = { "status" => "ok", "verb" => "pr", "repo" => "sample/project", "number" => 12,
      "state" => "open", "base" => "main", "head_ref" => "topic/a", "head_sha" => SHA, "mergeable" => true, "title" => "Untrusted" }
    confirmed = Tool::Forge::ReadResult.confirmed(pr_op, pr_reply, nil)
    assert_equal 12, confirmed.fetch("number")
    assert_not confirmed.key?("title"), "pr strips untrusted title"
    assert_nil Tool::Forge::ReadResult.confirmed(pr_op, pr_reply.merge("number" => 13), nil)

    runs_op = { "verb" => "ci-runs", "repo" => "sample/project", "head_sha" => SHA }
    runs_reply = { "status" => "ok", "verb" => "ci-runs", "repo" => "sample/project", "head_sha" => SHA, "runs" => [] }
    assert_equal runs_reply, Tool::Forge::ReadResult.confirmed(runs_op, runs_reply, nil)
    assert_nil Tool::Forge::ReadResult.confirmed(runs_op, runs_reply.merge("head_sha" => OTHER_SHA), nil)
  end

  test "Wire.ref?, shape?, and fits? reject malformed refs, extra keys, and boundary violations" do
    assert Tool::Forge::Wire.ref?("main")
    assert Tool::Forge::Wire.ref?("feature/topic-1")
    [ "main/", "a..b", "a@{0}", "a//b", "refs/heads/main.lock", "" ].each do |bad_ref|
      assert_not Tool::Forge::Wire.ref?(bad_ref), "#{bad_ref.inspect} should be refused"
    end

    assert Tool::Forge::Wire.fits?("absent", :expected_head)
    assert Tool::Forge::Wire.fits?(SHA, :expected_head)
    assert_not Tool::Forge::Wire.fits?("0" * 40, :expected_head)
    assert Tool::Forge::Wire.fits?("x" * 200, :title)
    assert_not Tool::Forge::Wire.fits?("x" * 201, :title)
    assert Tool::Forge::Wire.shape?({ "a" => 1 }, { a: 1..5 })
    assert_not Tool::Forge::Wire.shape?({ "a" => 1, "extra" => 2 }, { a: 1..5 })
    assert_not Tool::Forge::Wire.shape?({ "a" => 6 }, { a: 1..5 })
  end
end
