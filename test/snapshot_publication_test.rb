# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/in_process_app"
require_relative "support/method_stub"
require "socket"

class SnapshotPublicationTest < Minitest::Test
  include JobPayloadTest::MethodStub

  def snapshot(dir, value, update)
    registry = JobPayload::CaseRegistry.new
    registry.add("plot-v1", "test") { InProcess::PlotJob.new(value) }
    JobPayload::Snapshotter.new(registry: registry, output_dir: dir, update: update).call.first.status
  end

  # A child can pause at the real link call. A deadline also protects the
  # suite if a regression blocks a snapshot on a FIFO.
  def with_writer(dir, value, update, barrier: false)
    parent, child = UNIXSocket.pair
    pid = fork do
      parent.close
      if barrier
        %i[link rename].each do |operation|
          publish = File.method(operation)
          File.define_singleton_method(operation) do |temp, path|
            child.puts(temp)
            raise "barrier closed" unless child.gets

            publish.call(temp, path)
          end
        end
      end
      begin
        child.puts(snapshot(dir, value, update))
      rescue JobPayload::ConfigurationError => e
        child.puts("rejected #{e.message}")
      end
      child.close
      exit! 0
    end
    child.close
    wait = Process.detach(pid)
    yield parent
    assert wait.join(15), "snapshot did not exit"
    assert wait.value.success?
  ensure
    parent&.close
    if wait&.alive?
      begin
        Process.kill("KILL", pid)
      rescue Errno::ESRCH
        # The child exited between the deadline and the signal.
      end
      wait.join
    end
  end

  def receive(io)
    assert IO.select([io], nil, nil, 15), "snapshot blocked"
    line = io.gets
    refute_nil line, "snapshot exited before reporting"
    line.chomp
  end

  def test_concurrent_snapshots_publish_exactly_one_complete_fixture
    [false, true].product(["✓", "other"]) do |update, second|
      Dir.mktmpdir do |dir|
        dest = File.join(dir, "plot-v1.json")
        with_writer(dir, "✓", update, barrier: true) do |a|
          with_writer(dir, second, update, barrier: true) do |b|
            # Both snapshots observed an absent destination before either publishes.
            temps = [receive(a), receive(b)]
            refute_path_exists dest
            bytes = temps.map { |temp| File.binread(temp) }
            # json 2.7 can change the input encoding. Keep the original bytes for the winner comparison.
            assert_equal ["✓", second], bytes.map { |s| JSON.parse(s.dup).dig("job", "arguments", 0) }
            a.puts("go")
            b.puts("go")
            results = [receive(a), receive(b)]
            loser = second == "✓" ? "identical" : "skipped"
            assert_equal ["created", loser], results.sort
            assert_equal bytes.fetch(results.index("created")), File.binread(dest)
          end
        end
        assert_equal ["plot-v1.json"], Dir.children(dir)
        assert_equal 1, File.stat(dest).nlink
      end
    end
  end

  def test_special_entries_are_refused_before_comparison_and_at_publication
    Dir.mktmpdir do |outside|
      secret = File.join(outside, "other")
      File.write(secret, "private bytes")
      entries = {
        "link" => ->(p) { File.symlink(secret, p) },
        "dangling" => ->(p) { File.symlink("missing", p) },
        "directory" => ->(p) { Dir.mkdir(p) },
        "fifo" => ->(p) { File.mkfifo(p) },
        "socket" => ->(p) { UNIXServer.new(p).close }
      }
      entries.each do |type, plant|
        [false, true].product([false, true]) do |update, race|
          Dir.mktmpdir("jp", "/tmp") do |dir|
            dest = File.join(dir, "plot-v1.json")
            plant.call(dest) unless race
            with_writer(dir, 1, update, barrier: race) do |io|
              if race
                assert File.file?(receive(io))
                plant.call(dest)
                io.puts("go")
              end
              reason = receive(io)
              assert_match(/\Arejected .*plot-v1/, reason)
              refute_includes reason, "private bytes"
            end
            assert_equal type == "dangling" ? "link" : type, File.lstat(dest).ftype
            assert_equal ["plot-v1.json"], Dir.children(dir)
            assert_equal "private bytes", File.read(secret)
          end
        end
      end
    end
  end

  def test_fifo_with_a_writer_is_not_consumed
    Dir.mktmpdir do |dir|
      path = File.join(dir, "plot-v1.json")
      File.mkfifo(path)
      File.open(path, File::RDONLY | File::NONBLOCK) do |reader|
        File.open(path, File::WRONLY | File::NONBLOCK) do |writer|
          writer.syswrite("sentinel")
          [false, true].each do |update|
            with_writer(dir, 1, update) { |io| assert_match(/\Arejected /, receive(io)) }
          end
          assert_equal "sentinel", reader.read_nonblock(8)
        end
      end
    end
  end

  def test_simulated_device_and_missing_flags_fail_closed
    Dir.mktmpdir do |dir|
      dest = File.join(dir, "plot-v1.json")
      File.write(dest, "original")
      device = File.lstat(dest)
      device.define_singleton_method(:file?) { false }
      device.define_singleton_method(:chardev?) { true }
      [false, true].each do |update|
        with_stubbed(File.singleton_class, :lstat, ->(*) { device }) do
          assert_raises(JobPayload::ConfigurationError) { snapshot(dir, 1, update) }
        end
        with_stubbed(JobPayload::SecureFixtureReader.singleton_class, :open_flags, ->(*) { nil }) do
          assert_raises(JobPayload::ConfigurationError) { snapshot(dir, 1, update) }
        end
      end
      assert_equal "original", File.read(dest)
    end
  end

  def test_publication_failure_never_falls_back_to_rename
    [NotImplementedError, Errno::EPERM, Errno::ENOSPC, Errno::EEXIST].each do |error|
      Dir.mktmpdir do |dir|
        with_stubbed(File.singleton_class, :link, ->(*) { raise error }) do
          assert_raises(JobPayload::ConfigurationError) { snapshot(dir, 1, true) }
        end
        assert_empty Dir.children(dir)
      end
    end
  end

  def test_identical_update_leaves_the_existing_inode_and_permissions_alone
    Dir.mktmpdir do |dir|
      path = File.join(dir, "plot-v1.json")
      snapshot(dir, 1, false)
      File.chmod(0o400, path)
      before = File.stat(path)
      assert_equal :identical, snapshot(dir, 1, true)
      after = File.stat(path)
      assert_equal [before.ino, before.mode, before.mtime], [after.ino, after.mode, after.mtime]
      assert_equal :updated, snapshot(dir, 2, true)
      assert_equal 0o400, File.stat(path).mode & 0o7777
    end
  end

  def test_update_rechecks_identity_and_metadata_after_reading
    changes = [
      ->(p) { File.write("#{p}.new", "original"); File.rename("#{p}.new", p) },
      ->(p) { File.write(p, "changed") },
      ->(p) { File.chmod(0o400, p) },
      ->(p) { File.utime(Time.at(1), Time.at(1), p) }
    ]
    changes.each do |change|
      Dir.mktmpdir do |dir|
        dest = File.join(dir, "plot-v1.json")
        File.write(dest, "original")
        changed = nil
        after_read = lambda do |reader, original, path, stat|
          result = original.bind_call(reader, path, stat)
          change.call(path)
          changed = File.lstat(path)
          result
        end
        with_stubbed(JobPayload::SecureFixtureReader.singleton_class, :read, after_read) do
          assert_raises(JobPayload::ConfigurationError) { snapshot(dir, 1, true) }
        end
        assert_equal changed.ino, File.lstat(dest).ino
        assert_equal changed.mode, File.lstat(dest).mode
        assert_equal ["plot-v1.json"], Dir.children(dir)
      end
    end
  end
end
