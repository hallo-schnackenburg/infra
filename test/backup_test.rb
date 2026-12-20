# frozen_string_literal: true

require_relative "test_helper"

class BackupTest < Minitest::Test
  # A bucket in memory with the methods of Infra::S3 that the backup uses. `restores` holds the x-amz-restore state of cold files.
  class FakeStore
    attr_reader :bucket, :files, :calls

    def initialize(bucket, files = {})
      @bucket = bucket
      @files = files # key => { body:, headers: }
      @calls = []
      @lock = Mutex.new
    end

    def list(prefix)
      @files.keys.sort.select { |key| key.start_with?(prefix) }.map do |key|
        { key: key, size: @files[key][:body].bytesize, modified: "", storage_class: @files[key][:headers]["x-amz-storage-class"] || "STANDARD" }
      end
    end

    def get(key)
      file = @files[key] or return nil
      raise Infra::S3::Error, "cold" if file[:headers]["x-amz-storage-class"] == "GLACIER" && file[:headers]["x-amz-restore"] != 'ongoing-request="false"'

      [file[:body], file[:headers].dup]
    end

    def put(key, body, headers = {})
      @lock.synchronize do
        @calls << [:put, key]
        @files[key] = { body: body, headers: headers }
      end
    end

    def delete(key)
      @lock.synchronize do
        @calls << [:delete, key]
        @files.delete(key)
      end
    end

    def head(key) = @files[key]&.fetch(:headers)

    def restore(key, days)
      @lock.synchronize { @calls << [:restore, key, days] }
      @files[key][:headers]["x-amz-restore"] = 'ongoing-request="true"'
      202
    end
  end

  class FakeCloudflare
    attr_reader :tables

    def initialize(sql: "CREATE TABLE profiles (id);\nINSERT INTO profiles VALUES (1);\n", tables: [])
      @sql = sql
      @tables = tables
    end

    def d1_id(name) = name == "schnackenburg-id-dev" ? "uuid-dev" : nil

    def export_d1(id) = id == "uuid-dev" ? @sql : raise("unknown #{id}")

    def d1_tables(_id) = @tables
  end

  # git and gh as far as backup and restore call them.
  class FakeRunner
    Result = Infra::Runner::Result
    attr_reader :calls

    def initialize(fail_on: nil, repo: :missing, heads: "")
      @fail_on = fail_on
      @repo = repo
      @heads = heads
      @calls = []
    end

    def run(*command, chdir: nil, stdin: nil, env: nil)
      @calls << command
      return Result.new(out: "", err: "fatal: #{command[1]} broke", ok: false) if command[1] == @fail_on

      case command
      in ["git", "clone", "--mirror", "--quiet", _, dir] then FileUtils.mkdir_p(dir)
      in ["git", "bundle", "create", file, "--all"] then File.write(file, "BUNDLE")
      in ["gh", "repo", "view", *] then return Result.new(out: "", err: "not found", ok: @repo == :there)
      in ["git", "ls-remote", _] then return Result.new(out: @heads, err: "", ok: true)
      else nil
      end
      Result.new(out: "", err: "", ok: true)
    end
  end

  TODAY = Date.new(2026, 12, 20)

  def setup
    @config = Infra::Config.load
    @source = FakeStore.new("schnackenburg-database-dev")
    @target = FakeStore.new("schnackenburg-backup-dev")
    @lines = []
  end

  def photo(store, key, body = "jpeg #{key}", headers = { "content-type" => "image/jpeg", "cache-control" => "public, immutable" })
    store.files[key] = { body: body, headers: headers }
  end

  def backup(today: TODAY, cloudflare: FakeCloudflare.new, runner: FakeRunner.new, **options)
    Infra::Backup.new(@config, "dev", source: @source, target: @target, cloudflare: cloudflare, runner: runner, today: today, log: ->(line) { @lines << line },
                                      jobs: 3, **options)
  end

  def gone = JSON.parse(@target.files.fetch(Infra::Backup::GONE)[:body])

  def test_new_files_are_copied_cold_with_their_headers_and_once
    photo(@source, "files/aa/bb/a/original.jpg")
    photo(@source, "files/aa/bb/b/original.jpg", "b", { "content-type" => "image/png", "etag" => "x" })
    backup.photos
    copied = @target.files.fetch("files/aa/bb/a/original.jpg")
    assert_equal "jpeg files/aa/bb/a/original.jpg", copied[:body]
    assert_equal({ "content-type" => "image/jpeg", "cache-control" => "public, immutable", "x-amz-storage-class" => "GLACIER" }, copied[:headers])
    assert_equal({ "content-type" => "image/png", "x-amz-storage-class" => "GLACIER" }, @target.files.fetch("files/aa/bb/b/original.jpg")[:headers])
    @target.calls.clear
    backup.photos
    assert_equal [[:put, Infra::Backup::GONE]], @target.calls
  end

  def test_a_removed_file_stays_for_the_days_to_keep_then_leaves
    11.times { |i| photo(@source, "files/k#{i}") }
    backup.photos
    @source.files.delete("files/k3")
    backup.photos
    assert_equal({ "files/k3" => "2026-12-20" }, gone)
    backup(today: TODAY + 6).photos
    assert @target.files.key?("files/k3")
    backup(today: TODAY + 7).photos
    refute @target.files.key?("files/k3")
    assert_equal({}, gone)
    assert_equal 10, @target.list("files/").size
  end

  def test_a_file_that_comes_back_is_no_longer_counted_as_gone
    11.times { |i| photo(@source, "files/k#{i}") }
    backup.photos
    file = @source.files.delete("files/k3")
    backup.photos
    @source.files["files/k3"] = file
    backup(today: TODAY + 1).photos
    @source.files.delete("files/k3")
    backup(today: TODAY + 7).photos
    assert @target.files.key?("files/k3"), "missed again only since day 7"
    assert_equal({ "files/k3" => "2026-12-27" }, gone)
  end

  def test_many_missing_files_remove_nothing_and_fail
    10.times { |i| photo(@source, "files/k#{i}") }
    backup.photos
    @source.files.delete("files/k1")
    @source.files.delete("files/k2")
    error = assert_raises(Infra::Backup::Error) { backup(today: TODAY + 30).photos }
    assert_match(/2 of 10 files of the backup are missing/, error.message)
    assert_equal 10, @target.list("files/").size
    assert_equal({}, gone)
    backup(today: TODAY + 30, allow_removals: true).photos
    assert_equal %w[files/k1 files/k2], gone.keys
  end

  def test_an_empty_bucket_removes_nothing
    photo(@source, "files/k0")
    backup.photos
    @source.files.clear
    assert_raises(Infra::Backup::Error) { backup.photos }
  end

  def test_the_accounts_are_kept_daily_and_monthly
    %w[2026-12-12 2026-12-13 2026-12-14 2026-12-01 2026-11-01 2025-12-01 2025-11-30].each { |day| photo(@target, "accounts/#{day}.sql", "old") }
    backup.accounts
    assert_equal "CREATE TABLE profiles (id);\nINSERT INTO profiles VALUES (1);\n", @target.files.fetch("accounts/2026-12-20.sql")[:body]
    assert_equal %w[accounts/2026-11-01.sql accounts/2026-12-01.sql accounts/2026-12-14.sql accounts/2026-12-20.sql], @target.list("accounts/").map { |f| f[:key] }
  end

  def test_a_dump_without_a_table_is_refused
    assert_raises(Infra::Backup::Error) { backup(cloudflare: FakeCloudflare.new(sql: "")).accounts }
    assert_empty @target.files
  end

  def test_the_data_repository_is_bundled
    runner = FakeRunner.new
    backup(runner: runner).data
    assert_equal "BUNDLE", @target.files.fetch("data/2026-12-20.bundle")[:body]
    assert_includes runner.calls.map { |c| c.last(2) }, ["https://github.com/hallo-schnackenburg/database-dev.git", runner.calls.first.last]
  end

  def test_a_failing_part_does_not_stop_the_others_but_fails_the_run
    photo(@source, "files/k0")
    error = assert_raises(Infra::Backup::Error) { backup(runner: FakeRunner.new(fail_on: "bundle")).run }
    assert_match(/data: git bundle failed/, error.message)
    assert @target.files.key?("files/k0")
    assert @target.files.key?("accounts/2026-12-20.sql")
  end

  def test_a_dry_run_writes_nothing
    photo(@source, "files/k0")
    backup(dry: true).run
    assert_empty @target.calls
  end

  def test_what_is_kept
    kept = ->(day) { Infra::Backup.kept?(Date.iso8601(day), TODAY, 7, 12) }
    assert kept.call("2026-12-14")
    refute kept.call("2026-12-13")
    assert kept.call("2026-01-01")
    refute kept.call("2025-12-01")
    refute kept.call("2026-11-02")
  end

  def restore(cloudflare: FakeCloudflare.new, runner: FakeRunner.new, **options)
    Infra::Restore.new(@config, Dir.mktmpdir, "dev", source: @source, target: @target, cloudflare: cloudflare, runner: runner, workdir: File.join(Dir.mktmpdir, "r"),
                                                   log: ->(line) { @lines << line }, jobs: 2, **options)
  end

  def test_photos_come_back_through_the_cold_storage
    cold = { "content-type" => "image/jpeg", "cache-control" => "c", "x-amz-storage-class" => "GLACIER" }
    photo(@target, "files/asked", "a", cold.dup)
    photo(@target, "files/waiting", "w", cold.merge("x-amz-restore" => 'ongoing-request="true"'))
    photo(@target, "files/ready", "r", cold.merge("x-amz-restore" => 'ongoing-request="false"'))
    photo(@target, "files/plain", "p", { "content-type" => "image/png" })
    photo(@target, "files/there", "t", cold.dup)
    photo(@source, "files/there", "t")
    result = restore.photos
    assert_equal({ missing: 4, copied: 2, asked: 1, waiting: 1 }, result)
    assert_equal [[:restore, "files/asked", 3]], @target.calls
    assert_equal({ body: "r", headers: { "content-type" => "image/jpeg", "cache-control" => "c" } }, @source.files["files/ready"])
    assert_equal "p", @source.files["files/plain"][:body]
    assert_equal "t", @source.files["files/there"][:body]
  end

  def test_accounts_go_only_into_an_empty_database
    photo(@target, "accounts/2026-12-19.sql", "CREATE TABLE a;")
    photo(@target, "accounts/2026-12-20.sql", "CREATE TABLE b;")
    error = assert_raises(Infra::Restore::Error) { restore(cloudflare: FakeCloudflare.new(tables: ["profiles"])).accounts }
    assert_match(/already has tables \(profiles\)/, error.message)
    runner = FakeRunner.new
    restore(runner: runner).accounts("2026-12-19")
    command = runner.calls.last
    assert_equal %w[npx wrangler d1 execute schnackenburg-id-dev --remote --env dev --file], command.first(9)
    assert command[9].end_with?("dev-2026-12-19.sql")
    assert_raises(Infra::Restore::Error) { restore.accounts("2026-01-01") }
  end

  def test_data_goes_only_into_a_missing_or_empty_repository
    photo(@target, "data/2026-12-20.bundle", "BUNDLE")
    error = assert_raises(Infra::Restore::Error) { restore(runner: FakeRunner.new(repo: :there, heads: "abc\trefs/heads/main\n")).data }
    assert_match(/is not empty/, error.message)
    runner = FakeRunner.new(repo: :missing)
    restore(runner: runner).data
    assert_includes runner.calls, %w[gh repo create hallo-schnackenburg/database-dev --public]
    assert_equal ["git", "push", "--mirror", "https://github.com/hallo-schnackenburg/database-dev.git"], runner.calls.last
    runner = FakeRunner.new(repo: :there)
    restore(runner: runner).data
    refute(runner.calls.any? { |c| c[1] == "repo" && c[2] == "create" })
  end
end
