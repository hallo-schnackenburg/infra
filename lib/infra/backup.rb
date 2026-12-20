# frozen_string_literal: true

require "date"
require "fileutils"
require "json"
require "set"
require "tmpdir"

module Infra
  # The nightly backup of an environment at Scaleway (`backup` in infra.yaml), one bucket per environment:
  #
  #   files/…              every file of the photo bucket, same key, storage class GLACIER (cheap, slow to read back)
  #   accounts/<day>.sql   the D1 database of `id` (accounts, e-mail addresses) as SQL
  #   data/<day>.bundle    the data repository with all its branches (git bundle)
  #   state/gone.json      the files that have left the photo bucket, with the day they were first missed
  #
  # A file that leaves the photo bucket stays `keep_days` in the backup. The daily copies stay `keep_days`, the one of the first of a month
  # `keep_months`. When many files of the backup are missing from the photo bucket at once (a wrong bucket, a bucket emptied by mistake), nothing is
  # removed and the run fails, unless `allow_removals` says the removals are wanted.
  class Backup
    class Error < StandardError; end

    COLD = "GLACIER"
    GONE = "state/gone.json"
    # The share of the backup's files that may be missing from the photo bucket before the run refuses to count them as removed.
    MAX_GONE_SHARE = 0.1
    # The headers of a photo file that go with it into the backup and back.
    KEPT_HEADERS = %w[content-type cache-control].freeze

    attr_reader :report

    def initialize(config, env, source:, target:, cloudflare:, runner:, today: Date.today, log: ->(_line) {}, allow_removals: false, dry: false, jobs: 8)
      @config = config
      @env = env
      @source = source
      @target = target
      @cloudflare = cloudflare
      @runner = runner
      @today = today
      @log = log
      @allow_removals = allow_removals
      @dry = dry
      @jobs = jobs
      @report = {}
    end

    # The three parts one after the other; one that fails does not stop the others, the run fails at the end.
    def run
      errors = %i[photos accounts data].filter_map do |part|
        send(part)
        nil
      rescue StandardError => e
        @log.call("#{part}: FAILED #{e.message}")
        "#{part}: #{e.message}"
      end
      raise Error, errors.join("; ") unless errors.empty?

      self
    end

    def photos
      present = @source.list("files/")
      backed = @target.list("files/").to_h { |file| [file[:key], file] }
      keys = present.to_set { |file| file[:key] }
      missing = present.reject { |file| backed.key?(file[:key]) }
      @log.call("photos: #{present.size} files in the bucket, #{backed.size} in the backup, #{missing.size} to copy" \
                " (#{(missing.sum { |file| file[:size] } / 1e6).round(1)} MB)")
      Backup.each_parallel(missing, @jobs) { |file| copy(file[:key]) } unless @dry

      absent = backed.keys.reject { |key| keys.include?(key) }
      if !absent.empty? && !@allow_removals && (keys.empty? || absent.size > backed.size * MAX_GONE_SHARE)
        raise Error, "#{absent.size} of #{backed.size} files of the backup are missing from the bucket #{@source.bucket}: nothing leaves the backup. " \
                     "Look at the bucket; if the removals are wanted, run with --allow-removals"
      end

      gone = read_gone.select { |key, _| absent.include?(key) }
      absent.each { |key| gone[key] ||= @today.iso8601 }
      expired = gone.select { |_, day| Date.iso8601(day) <= @today - keep_days }.keys
      @log.call("photos: #{gone.size} files no longer in the bucket, #{expired.size} of them leave the backup now")
      unless @dry
        Backup.each_parallel(expired, @jobs) { |key| @target.delete(key) }
        expired.each { |key| gone.delete(key) }
        @target.put(GONE, JSON.pretty_generate(gone.sort.to_h), "content-type" => "application/json")
      end
      @report[:photos] = { copied: missing.size, gone: gone.size, removed: expired.size }
    end

    def accounts
      name = @config.name("id", :d1, @env)
      id = @cloudflare.d1_id(name) or raise Error, "the D1 database #{name} does not exist"
      sql = @cloudflare.export_d1(id)
      raise Error, "the export of #{name} has no table" unless sql.include?("CREATE TABLE")

      daily("accounts", "sql", sql, "application/sql")
    end

    def data
      slug = @config.data_repo_slug(@env)
      Dir.mktmpdir("backup") do |dir|
        mirror = File.join(dir, "mirror.git")
        bundle = File.join(dir, "data.bundle")
        git("clone", "--mirror", "--quiet", "https://github.com/#{slug}.git", mirror)
        git("bundle", "create", bundle, "--all", chdir: mirror)
        git("bundle", "verify", bundle, chdir: mirror)
        daily("data", "bundle", File.binread(bundle), "application/octet-stream")
      end
    end

    # The photo bucket (source) and the backup bucket (target) of an environment, or nil when keys are missing. The S3 keys of the photo bucket come
    # from the environment (the workflow), else from editor/server/.secrets/<env>; the Scaleway keys from the environment (infra/.env).
    def self.stores(config, root, env, environ = ENV)
      keys = environ.to_h.slice("S3_ACCESS_KEY_ID", "S3_SECRET_ACCESS_KEY").reject { |_, value| value.to_s.empty? }
      file = File.join(config.worker_dir("editor", root), ".secrets", env)
      keys = File.read(file).scan(/^(S3_ACCESS_KEY_ID|S3_SECRET_ACCESS_KEY)=(\S+)/).to_h if keys.size < 2 && File.exist?(file)
      scw = environ.to_h.slice("SCW_ACCESS_KEY", "SCW_SECRET_KEY").reject { |_, value| value.to_s.empty? }
      return nil unless keys.size == 2 && scw.size == 2

      settings = config.backup
      {
        source: S3.new(endpoint: config.bucket_endpoint, bucket: config.bucket(env), access_key_id: keys["S3_ACCESS_KEY_ID"],
                       secret_access_key: keys["S3_SECRET_ACCESS_KEY"]),
        target: S3.new(endpoint: settings.fetch("endpoint"), region: settings.fetch("region"), bucket: config.backup_bucket(env),
                       access_key_id: scw["SCW_ACCESS_KEY"], secret_access_key: scw["SCW_SECRET_KEY"])
      }
    end

    # Runs the block for every item, at most `jobs` at the same time; the first error is raised once all have stopped.
    def self.each_parallel(items, jobs)
      queue = Queue.new
      items.each { |item| queue << item }
      failure = nil
      lock = Mutex.new
      Array.new([jobs, items.size].min) do
        Thread.new do
          until lock.synchronize { failure } || (item = queue.pop(true) rescue nil).nil?
            begin
              yield item
            rescue StandardError => e
              lock.synchronize { failure ||= e }
            end
          end
        end
      end.each(&:join)
      raise failure if failure
    end

    # The copies made on one day that are still to be kept: the last `keep_days` days and the first of the month for `keep_months` months.
    def self.kept?(day, today, keep_days, keep_months)
      day > today - keep_days || (day.day == 1 && day > today << keep_months)
    end

    private

    def keep_days = @config.backup.fetch("keep_days")

    def keep_months = @config.backup.fetch("keep_months")

    def copy(key)
      found = @source.get(key)
      return unless found # removed in the meantime

      body, headers = found
      @target.put(key, body, headers.slice(*KEPT_HEADERS).merge("x-amz-storage-class" => COLD))
    end

    def read_gone
      body, = @target.get(GONE)
      body ? JSON.parse(body) : {}
    end

    # Today's copy of a part, then the copies that are no longer kept leave.
    def daily(part, extension, body, type)
      key = "#{part}/#{@today.iso8601}.#{extension}"
      old = @target.list("#{part}/").map { |file| file[:key] }.reject { |k| k == key }
      leaving = old.select do |k|
        day = Date.iso8601(File.basename(k, ".#{extension}")) rescue nil
        day && !Backup.kept?(day, @today, keep_days, keep_months)
      end
      @log.call("#{part}: #{key} (#{(body.bytesize / 1e3).round(1)} kB), #{old.size - leaving.size} older copies kept, #{leaving.size} leave")
      return @report[part.to_sym] = { key: key, removed: leaving.size } if @dry

      @target.put(key, body, "content-type" => type)
      leaving.each { |k| @target.delete(k) }
      @report[part.to_sym] = { key: key, removed: leaving.size }
    end

    def git(*args, chdir: nil)
      result = @runner.run("git", *args, chdir: chdir)
      raise Error, "git #{args.first} failed: #{result.err.strip.lines.last.to_s.strip}" unless result.ok

      result
    end
  end

  # Brings back from the backup what an environment has lost. Every part is safe to repeat and never overwrites what is there:
  # photos  copies the files missing from the photo bucket; a file in GLACIER is first asked for and copied by a later run (minutes to 24 hours)
  # accounts  imports a dump into the D1 database of `id`, only when it has no table yet (a new, empty database)
  # data    pushes the data repository from a bundle, only when it is missing on GitHub (it is made) or empty
  class Restore
    class Error < StandardError; end

    # Days a file asked back from GLACIER stays readable.
    READABLE_DAYS = 3

    def initialize(config, root, env, source:, target:, cloudflare:, runner:, workdir:, log: ->(_line) {}, dry: false, jobs: 8)
      @config = config
      @root = root
      @env = env
      @source = source
      @target = target
      @cloudflare = cloudflare
      @runner = runner
      @workdir = workdir
      @log = log
      @dry = dry
      @jobs = jobs
    end

    # Returns { missing:, copied:, asked:, waiting: }; all copied when missing == copied.
    def photos
      present = @source.list("files/").to_set { |file| file[:key] }
      missing = @target.list("files/").reject { |file| present.include?(file[:key]) }
      counts = Hash.new(0)
      lock = Mutex.new
      unless @dry
        Backup.each_parallel(missing, @jobs) do |file|
          state = bring_back(file[:key])
          lock.synchronize { counts[state] += 1 }
        end
      end
      result = { missing: missing.size, copied: counts[:copied], asked: counts[:asked], waiting: counts[:waiting] }
      @log.call("photos: #{result[:missing]} files missing from #{@source.bucket}, #{result[:copied]} copied, #{result[:asked]} asked back from GLACIER, " \
                "#{result[:waiting]} still on their way")
      result
    end

    def accounts(day = nil)
      key = pick("accounts", "sql", day)
      name = @config.name("id", :d1, @env)
      id = @cloudflare.d1_id(name) or raise Error, "the D1 database #{name} does not exist: bin/infra apply --env #{@env} makes it"
      tables = @cloudflare.d1_tables(id)
      raise Error, "#{name} already has tables (#{tables.join(', ')}): a dump is imported only into an empty database" unless tables.empty?

      body, = @target.get(key)
      path = File.join(@workdir, "#{@env}-#{File.basename(key)}")
      @log.call("accounts: #{key} into #{name}")
      return path if @dry

      FileUtils.mkdir_p(@workdir)
      File.write(path, body)
      result = @runner.run("npx", "wrangler", "d1", "execute", name, "--remote", "--env", @env, "--file", path, "--yes", chdir: File.join(@root, "id"))
      raise Error, "wrangler d1 execute failed: #{result.err.strip.lines.last.to_s.strip}" unless result.ok

      File.delete(path)
      path
    end

    def data(day = nil)
      key = pick("data", "bundle", day)
      slug = @config.data_repo_slug(@env)
      url = "https://github.com/#{slug}.git"
      exists = @runner.run("gh", "repo", "view", slug, "--json", "name").ok
      if exists
        heads = @runner.run("git", "ls-remote", url)
        raise Error, "git ls-remote #{url} failed: #{heads.err.strip}" unless heads.ok
        raise Error, "#{slug} is not empty: the bundle is pushed only into a missing or empty repository" unless heads.out.strip.empty?
      end
      @log.call("data: #{key} into #{slug}#{exists ? '' : ' (made as a public repository)'}")
      return key if @dry

      body, = @target.get(key)
      Dir.mktmpdir("restore") do |dir|
        bundle = File.join(dir, "data.bundle")
        File.binwrite(bundle, body)
        mirror = File.join(dir, "mirror.git")
        run!("git", "clone", "--mirror", "--quiet", bundle, mirror)
        run!("gh", "repo", "create", slug, "--public") unless exists
        run!("git", "push", "--mirror", url, chdir: mirror)
      end
      key
    end

    private

    # :copied, :asked or :waiting.
    def bring_back(key)
      headers = @target.head(key) or return :copied # left the backup in the meantime
      if headers["x-amz-storage-class"] == Backup::COLD
        restore = headers["x-amz-restore"].to_s
        return :waiting if restore.include?('ongoing-request="true"')

        unless restore.include?('ongoing-request="false"')
          @target.restore(key, READABLE_DAYS)
          return :asked
        end
      end
      body, kept = @target.get(key)
      @source.put(key, body, kept.slice(*Backup::KEPT_HEADERS))
      :copied
    end

    # The copy of `day`, else the newest.
    def pick(part, extension, day)
      keys = @target.list("#{part}/").map { |file| file[:key] }.select { |key| key.end_with?(".#{extension}") }.sort
      key = day ? "#{part}/#{day}.#{extension}" : keys.last
      raise Error, "the backup has no #{part} copy#{day ? " of #{day}" : ''} (there are: #{keys.map { |k| File.basename(k, ".#{extension}") }.join(', ')})" unless keys.include?(key)

      key
    end

    def run!(*command, chdir: nil)
      result = @runner.run(*command, chdir: chdir)
      raise Error, "#{command.first(2).join(' ')} failed: #{result.err.strip.lines.last.to_s.strip}" unless result.ok
    end
  end
end
