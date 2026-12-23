# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/method_stub"

class CanonicalTest < Minitest::Test
  include JobPayloadTest::MethodStub

  def test_generate_sorts_keys_recursively_and_ends_with_newline
    a = { "b" => 1, "a" => { "z" => [{ "y" => 1, "x" => 2 }], "c" => nil } }
    b = { "a" => { "c" => nil, "z" => [{ "x" => 2, "y" => 1 }] }, "b" => 1 }
    json = JobPayload::Canonical.generate(a)

    assert_equal json, JobPayload::Canonical.generate(b)
    assert json.end_with?("}\n")
    refute_includes json, "\r"
    assert_equal Encoding::UTF_8, json.encoding
    assert_equal %w[a b], JSON.parse(json).keys
    assert_equal %w[c z], JSON.parse(json)["a"].keys
  end

  def test_generate_keeps_array_order
    assert_equal "[\n  3,\n  1,\n  2\n]\n", JobPayload::Canonical.generate([3, 1, 2])
  end

  def test_layout_is_fixed_independent_of_the_json_gem
    value = { "s" => "✓ \"q\" \n", "e" => {}, "a" => [], "n" => nil, "f" => 1.5, "i" => -2, "t" => true,
              "nested" => { "list" => [{}, []] } }
    expected = <<~JSON
      {
        "a": [],
        "e": {},
        "f": 1.5,
        "i": -2,
        "n": null,
        "nested": {
          "list": [
            {},
            []
          ]
        },
        "s": "✓ \\"q\\" \\n",
        "t": true
      }
    JSON
    assert_equal expected, JobPayload::Canonical.generate(value)
    assert_equal value, JSON.parse(expected)
  end

  def test_rejects_non_json_values
    assert_raises(ArgumentError) { JobPayload::Canonical.generate({ "t" => Time.now }) }
  end

  def test_pretty_keeps_given_key_order
    assert_equal "{\n  \"b\": 1,\n  \"a\": 2\n}\n", JobPayload::Canonical.pretty({ "b" => 1, "a" => 2 })
  end

  def test_deep_copy_is_independent
    original = { "a" => [{ "b" => "str" }], "n" => 1 }
    copy = JobPayload::Canonical.deep_copy(original)
    copy["a"][0]["b"] << "!"
    copy["a"] << 2

    assert_equal({ "a" => [{ "b" => "str" }], "n" => 1 }, original)
  end

  # Replacing takes the File::Stat of the file that was read and compared;
  # without it the write is a creation that never replaces anything.
  def test_atomic_write_replaces_file_without_leaving_temp_files
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.json")
      JobPayload::Canonical.atomic_write(path, "one\n")
      JobPayload::Canonical.atomic_write(path, "two\n", expected: File.lstat(path))

      assert_equal "two\n", File.binread(path)
      assert_equal ["x.json"], Dir.children(dir)
    end
  end

  def test_new_file_is_private_whatever_the_umask
    [0o022, 0o000].each do |umask|
      Dir.mktmpdir do |dir|
        path = File.join(dir, "x.json")

        with_umask(umask) { JobPayload::Canonical.atomic_write(path, "one\n") }

        assert_equal 0o600, mode_of(path), "umask #{format("%04o", umask)}"
        assert_equal ["one\n", ["x.json"]], [File.binread(path), Dir.children(dir)]
      end
    end
  end

  def test_replacement_keeps_the_ordinary_permissions_of_the_replaced_file
    [0o600, 0o640, 0o644, 0o400, 0o7644].product([0o022, 0o000]) do |mode, umask|
      Dir.mktmpdir do |dir|
        path = File.join(dir, "x.json")
        JobPayload::Canonical.atomic_write(path, "one\n")
        File.chmod(mode, path)

        with_umask(umask) { JobPayload::Canonical.atomic_write(path, "two\n", expected: File.lstat(path)) }

        label = "mode #{format("%04o", mode)}, umask #{format("%04o", umask)}"
        assert_equal mode & 0o777, mode_of(path), "#{label}: ordinary bits kept, setuid, setgid and sticky dropped"
        assert_equal ["two\n", ["x.json"]], [File.binread(path), Dir.children(dir)], label
      end
    end
  end

  def test_failures_before_publication_keep_the_original_and_leave_nothing_behind
    {
      "permission setting fails" => [File, :chmod, ->(*) { raise Errno::EPERM }, Errno::EPERM],
      "permission setting is ignored" => [File, :chmod, ->(*) {}, JobPayload::Canonical::WriteError],
      "write fails" => [IO, :write, ->(*) { raise Errno::ENOSPC }, Errno::ENOSPC],
      "write is incomplete" => [IO, :write, ->(io, original, content) { original.bind_call(io, content[0, 1]) },
                                 JobPayload::Canonical::WriteError],
      "sync fails" => [IO, :fsync, ->(*) { raise Errno::EIO }, Errno::EIO],
      "rename fails" => [File.singleton_class, :rename, ->(*) { raise Errno::EACCES }, Errno::EACCES]
    }.each do |label, (owner, name, replacement, error)|
      Dir.mktmpdir do |dir|
        path = File.join(dir, "x.json")
        JobPayload::Canonical.atomic_write(path, "one\n")
        File.chmod(0o640, path)

        with_stubbed(owner, name, replacement) do
          assert_raises(error, label) { JobPayload::Canonical.atomic_write(path, "two\n", expected: File.lstat(path)) }
        end

        assert_equal ["one\n", 0o640, ["x.json"]], [File.binread(path), mode_of(path), Dir.children(dir)], label
      end
    end
  end

  def test_replacement_refuses_to_change_the_owner_or_group
    %i[uid gid].each do |field|
      Dir.mktmpdir do |dir|
        path = File.join(dir, "x.json")
        JobPayload::Canonical.atomic_write(path, "one\n")
        expected = File.lstat(path)
        different = expected.public_send(field) + 1
        expected.define_singleton_method(field) { different }

        error = assert_raises(JobPayload::Canonical::WriteError) do
          JobPayload::Canonical.atomic_write(path, "two\n", expected: expected)
        end

        assert_match(/change its owner or group/, error.message)
        assert_equal ["one\n", ["x.json"]], [File.binread(path), Dir.children(dir)]
      end
    end
  end

  def test_replacement_refuses_an_entry_that_changed_since_it_was_verified
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.json")
      JobPayload::Canonical.atomic_write(path, "one\n")
      expected = File.lstat(path)
      File.chmod(0o640, path)

      error = assert_raises(JobPayload::Canonical::WriteError) do
        JobPayload::Canonical.atomic_write(path, "two\n", expected: expected)
      end

      assert_match(/\Ait changed while it was being replaced/, error.message)
      assert_equal ["one\n", 0o640, ["x.json"]], [File.binread(path), mode_of(path), Dir.children(dir)]
    end
  end

  def test_a_replaced_temp_name_is_neither_published_nor_removed
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.json")
      substitute = lambda do |file, original|
        original.bind_call(file)
        File.rename(file.path, File.join(dir, "moved"))
        File.write(file.path, "other")
      end
      with_random_parts([1]) do
        with_stubbed(IO, :fsync, substitute) do
          assert_raises(JobPayload::Canonical::WriteError) { JobPayload::Canonical.atomic_write(path, "new") }
        end
      end
      refute_path_exists path
      assert_equal "other", File.read(temp_path(dir, 1))
    end
  end

  def test_taken_temporary_names_are_skipped_without_touching_them
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.json")
      secret = File.join(dir, "secret.txt")
      taken = temp_path(dir, 1)
      link = temp_path(dir, 2)
      File.write(secret, "secret")
      File.write(taken, "peer")
      File.symlink(secret, link)
      taken_ino = File.lstat(taken).ino

      with_random_parts([1, 2]) { JobPayload::Canonical.atomic_write(path, "one\n") }

      assert_path_exists taken
      assert_equal ["one\n", "peer", taken_ino], [File.binread(path), File.binread(taken), File.lstat(taken).ino], "a taken name is neither reused nor removed"
      assert_equal [secret, "secret"], [File.readlink(link), File.binread(secret)], "a link at a taken name is not followed"
      assert_equal ["secret.txt", "x.json", File.basename(taken), File.basename(link)].sort, Dir.children(dir).sort
    end
  end

  def test_permanently_taken_temporary_names_fail_without_publishing
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.json")
      taken = temp_path(dir, 7)
      File.write(taken, "not ours")

      error = assert_raises(JobPayload::Canonical::WriteError) do
        with_random_parts([7] * 200) { JobPayload::Canonical.atomic_write(path, "one\n") }
      end

      assert_match(/\Ano free temporary file name /, error.message)
      assert_equal [false, "not ours", [File.basename(taken)]], [File.exist?(path), File.binread(taken), Dir.children(dir)]
    end
  end

  def test_new_file_is_never_published_over_an_existing_entry
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.json")
      File.write(path, "winner")
      winner = File.lstat(path)

      refute JobPayload::Canonical.atomic_write(path, "one\n")

      assert_equal ["winner", winner.ino, ["x.json"]], [File.binread(path), File.lstat(path).ino, Dir.children(dir)]
    end
  end

  def test_unsupported_hard_links_fail_instead_of_falling_back_to_rename
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.json")

      with_stubbed(File.singleton_class, :link, ->(*) { raise Errno::EPERM }) do
        assert_raises(Errno::EPERM) { JobPayload::Canonical.atomic_write(path, "one\n") }
      end

      assert_equal [false, []], [File.exist?(path), Dir.children(dir)]
    end
  end

  def test_cleanup_failure_after_publication_is_reported_and_the_file_stays
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.json")

      with_stubbed(File.singleton_class, :unlink, ->(*) { raise Errno::EACCES }) do
        error = assert_raises(JobPayload::Canonical::WriteError) { JobPayload::Canonical.atomic_write(path, "one\n") }
        assert_includes error.message, "fixture published"
      end

      assert_equal "one\n", File.binread(path)
    end
  end

  def mode_of(path) = File.stat(path).mode & 0o7777

  # The name .atomic_write uses for +path+ with +part+ as its random part.
  def temp_path(dir, part) = File.join(dir, ".x.json.#{Process.pid}.#{part}.tmp")

  def with_umask(mask)
    original = File.umask(mask)
    yield
  ensure
    File.umask(original)
  end

  # Makes the random part of temporary file names the given numbers in turn,
  # then random again.
  def with_random_parts(parts)
    original = JobPayload::Canonical.method(:rand)
    JobPayload::Canonical.define_singleton_method(:rand) { |*args| parts.empty? ? original.call(*args) : parts.shift }
    yield
  ensure
    JobPayload::Canonical.singleton_class.send(:remove_method, :rand)
  end
end
