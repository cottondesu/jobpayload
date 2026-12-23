# frozen_string_literal: true

require "fileutils"

module JobPayload
  # Turns snapshot cases into fixture files.
  #
  # The source of truth is ActiveJob::Base#serialize. Volatile Active Job
  # metadata is replaced with fixed values so repeated snapshots are
  # byte-for-byte identical; every other key (including keys added by a job's
  # own #serialize override) is kept as-is.
  class Snapshotter
    CANONICAL_JOB_ID = "00000000-0000-0000-0000-000000000000"
    CANONICAL_TIME = "2000-01-01T00:00:00.000000000Z"

    # Volatile keys and the stable values they are replaced with. Keys are only
    # replaced when present, so the shape of #serialize is never changed.
    NORMALIZED = {
      "job_id" => CANONICAL_JOB_ID,
      "provider_job_id" => nil,
      "enqueued_at" => CANONICAL_TIME,
      "executions" => 0,
      "exception_executions" => {}
    }.freeze

    Entry = Struct.new(:name, :path, :status) # status: :created, :identical, :updated, :skipped

    def initialize(registry:, output_dir:, update: false)
      @registry = registry
      @output_dir = output_dir
      @update = update
    end

    # Generates every fixture in memory first, so a failing case leaves the
    # fixture directory untouched, then writes them in name order.
    def call
      documents = @registry.cases.map { |kase| [kase.name, Canonical.generate(build_document(kase))] }
      documents.each do |name, content|
        next unless content.bytesize > SecureFixtureReader::MAX_BYTES

        raise ConfigurationError,
          "fixture #{name.inspect} is #{content.bytesize} bytes, more than the #{SecureFixtureReader::MAX_BYTES}-byte limit for snapshot fixtures"
      end
      begin
        FileUtils.mkdir_p(@output_dir)
      rescue SystemCallError => e
        raise ConfigurationError, "cannot create output directory #{@output_dir}: #{e.message}"
      end
      documents.map { |name, content| write(name, content) }
    end

    def build_document(kase)
      {
        "jobpayload_schema" => FIXTURE_SCHEMA,
        "name" => kase.name,
        "source" => self.class.source_versions,
        "job" => serialize_case(kase)
      }
    end

    def self.normalize(job_data)
      data = job_data.to_h { |key, value| [key.to_s, value] }
      NORMALIZED.each { |key, value| data[key] = Canonical.deep_copy(value) if data.key?(key) }
      data["scheduled_at"] = CANONICAL_TIME if data.key?("scheduled_at") && !data["scheduled_at"].nil?
      # Round-trip through JSON so the fixture holds exactly what a queue would store.
      JSON.parse(JSON.generate(data))
    end

    def self.source_versions
      {
        "ruby_version" => RUBY_VERSION,
        "active_job_version" => active_job_version,
        "rails_version" => rails_version,
        "jobpayload_version" => VERSION
      }
    end

    def self.active_job_version
      spec = Gem.loaded_specs["activejob"]
      return spec.version.to_s if spec
      return ::ActiveJob.version.to_s if defined?(::ActiveJob) && ::ActiveJob.respond_to?(:version)

      nil
    end

    def self.rails_version
      return nil unless defined?(::Rails) && ::Rails.respond_to?(:version)

      ::Rails.version.to_s
    end

    private

    # Runs the case block and serializes the job it returns. Any error is
    # reported against the case, never as an internal error.
    def serialize_case(kase)
      job = kase.block.call
      unless job.is_a?(::ActiveJob::Base)
        raise ConfigurationError,
          "fixture #{kase.name.inspect} (#{kase.location}) must return an ActiveJob::Base instance, got #{job.class}"
      end

      self.class.normalize(job.serialize)
    rescue ConfigurationError
      raise
    rescue StandardError, ScriptError => e
      raise ConfigurationError, "fixture #{kase.name.inspect} (#{kase.location}) raised #{e.class}: #{e.message}"
    end

    # An existing fixture is only ever compared through lstat and a verified
    # descriptor, never a plain path read: a symbolic link, a special file or
    # anything that fails verification is refused, not read or replaced.
    def write(name, content)
      path = File.join(@output_dir, "#{name}.json")
      Entry.new(name, path, publish(path, content))
    rescue SystemCallError, IOError, NotImplementedError, Canonical::WriteError => e
      raise ConfigurationError, "cannot write fixture #{path}: #{e.message}"
    end

    def publish(path, content)
      stat = lstat(path)
      return create(path, content) unless stat

      read = verified(path, stat)
      return :identical if read.content == content.b # compared as bytes: the reader returns binary
      return :skipped unless @update

      Canonical.atomic_write(path, content, expected: read.stat)
      :updated
    end

    # A fixture that did not exist is published without ever replacing an
    # entry: link(2) fails with EEXIST when another writer won the race, and
    # that winner is then compared once like any existing fixture, so it is
    # reported identical or skipped -- and never replaced, even with --update.
    def create(path, content)
      return :created if Canonical.atomic_write(path, content)

      stat = lstat(path)
      raise Canonical::WriteError, "another writer created it, then removed it again" unless stat

      read = verified(path, stat)
      read.content == content.b ? :identical : :skipped
    end

    def lstat(path)
      File.lstat(path)
    rescue Errno::ENOENT
      nil
    end

    # +stat+ is File.lstat(path). Reads the entry only through a verified
    # regular-file descriptor; the result carries its content and the
    # descriptor's metadata.
    def verified(path, stat)
      raise Canonical::WriteError, "symbolic link (not followed)" if stat.symlink?
      raise Canonical::WriteError, "not a regular file" unless stat.file?

      read = SecureFixtureReader.read(path, stat)
      raise Canonical::WriteError, read.reason if read.reason

      read
    end
  end
end
