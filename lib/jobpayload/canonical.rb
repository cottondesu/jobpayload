# frozen_string_literal: true

require "json"

module JobPayload
  # Helpers for JSON-compatible data: deterministic serialization and deep copies.
  module Canonical
    module_function

    # Returns a copy of +value+ with every Hash's keys sorted (recursively), so
    # output never depends on Hash insertion order.
    def sort_keys(value)
      case value
      when Hash
        value.keys.sort_by(&:to_s).each_with_object({}) { |key, sorted| sorted[key] = sort_keys(value[key]) }
      when Array
        value.map { |element| sort_keys(element) }
      else
        value
      end
    end

    # Pretty printed, key-sorted, UTF-8 JSON with LF newlines and a final newline.
    def generate(value)
      pretty(sort_keys(value))
    end

    # Pretty prints JSON-compatible data with two-space indentation, keeping
    # Hash key order as given. The layout is produced here rather than by
    # JSON.pretty_generate so the bytes do not depend on the json gem version
    # (for example, older versions render an empty object as "{\n}").
    def pretty(value)
      "#{dump(value, 0)}\n".encode(Encoding::UTF_8)
    end

    def dump(value, depth)
      indent = "  " * (depth + 1)
      closing = "  " * depth
      case value
      when Hash
        return "{}" if value.empty?

        members = value.map { |key, element| "#{indent}#{::JSON.generate(key.to_s)}: #{dump(element, depth + 1)}" }
        "{\n#{members.join(",\n")}\n#{closing}}"
      when Array
        return "[]" if value.empty?

        "[\n#{value.map { |element| "#{indent}#{dump(element, depth + 1)}" }.join(",\n")}\n#{closing}]"
      when String, Integer, Float, true, false, nil
        ::JSON.generate(value)
      else
        raise ArgumentError, "not a JSON-compatible value: #{value.class}"
      end
    end

    # Recursive copy of a parsed JSON structure (Hash/Array/String/scalars).
    # Each check phase gets its own copy so a deserializer that mutates its
    # input cannot influence another phase.
    def deep_copy(value)
      case value
      when Hash
        value.each_with_object({}) { |(key, element), copy| copy[deep_copy(key)] = deep_copy(element) }
      when Array
        value.map { |element| deep_copy(element) }
      when String
        value.dup
      else
        value
      end
    end

    class WriteError < StandardError; end

    # Keep the temporary file private until the bytes are complete and the
    # owner and group have been checked. Only a verified update may replace a
    # destination. A concurrent creator wins and we return false.
    def atomic_write(path, content, expected: nil)
      file = open_temp(path)
      temp = file.path
      begin
        owned = file.stat
        prepare(file, content, owned, expected)
      ensure
        file.close
      end
      raise WriteError, "temporary file changed" unless same_file?(temp, owned)

      if expected
        verify_unchanged(path, expected)
        File.rename(temp, path)
        temp = nil
        true
      else
        published = create_link(temp, path)
      end
    ensure
      cleanup(temp, owned, published) if temp && owned
    end

    def prepare(file, content, owned, expected)
      if expected && (owned.uid != expected.uid || owned.gid != expected.gid)
        raise WriteError, "replacing it would change its owner or group"
      end

      file.write(content)
      file.flush
      mode = expected ? expected.mode & 0o777 : 0o600
      file.chmod(mode)
      file.fsync
      stat = file.stat
      raise WriteError, "incomplete temporary file" unless stat.size == content.bytesize
      unless (stat.mode & 0o7777) == mode && stat.uid == owned.uid && stat.gid == owned.gid
        raise WriteError, "cannot preserve fixture permissions"
      end
    end

    def create_link(temp, path)
      raise WriteError, "hard links are unavailable" unless File.respond_to?(:link)

      File.link(temp, path)
      true
    rescue Errno::EEXIST
      false
    end

    # This identity check still assumes a stable, trusted parent directory.
    def same_file?(path, expected)
      stat = File.lstat(path)
      stat.file? && stat.dev == expected.dev && stat.ino == expected.ino
    rescue Errno::ENOENT
      false
    end

    def cleanup(temp, owned, published)
      File.unlink(temp) if same_file?(temp, owned)
    rescue SystemCallError => e
      # nil means preparation or publication already raised an error.
      return if published.nil?
      raise unless published

      raise WriteError, "fixture published but temporary file cleanup failed: #{e.message}"
    end

    # This narrows the window before rename, which is not a compare-and-swap.
    def verify_unchanged(path, expected)
      current = File.lstat(path)
      fields = %i[dev ino uid gid mode size mtime ctime]
      return if fields.all? { |field| current.public_send(field) == expected.public_send(field) }

      raise WriteError, "it changed while it was being replaced"
    end

    def open_temp(path)
      100.times do
        temp = File.join(File.dirname(path), ".#{File.basename(path)}.#{Process.pid}.#{rand(1 << 32)}.tmp")
        begin
          return File.open(temp, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600)
        rescue Errno::EEXIST
          next
        end
      end
      raise WriteError, "no free temporary file name next to it"
    end
    private_class_method :prepare, :create_link, :same_file?, :cleanup, :verify_unchanged, :open_temp
  end
end
