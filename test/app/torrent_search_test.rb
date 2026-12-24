# frozen_string_literal: true

require 'test_helper'
require 'time'
require_relative '../../lib/string_utils'
require_relative '../../lib/metadata'
require_relative '../../app/torrent_search'

class TorrentSearchTest < Minitest::Test
  def setup
    @environment = build_stubbed_environment
    MediaLibrarian.application = @environment.application
    # TorrentSearch memoizes its app at the class level, so pin it to this test's
    # environment (otherwise the first test's app leaks into later ones).
    TorrentSearch.configure(app: @environment.application)
  end

  def teardown
    # Read before cleanup: production code swallows errors with `rescue => e;
    # tell_error`, so a test could pass while asserting nothing. Surface them.
    swallowed = @environment&.application&.speaker&.messages.to_a.select { |m| m.is_a?(Array) && m.first == :error }
    remove_app_reference(TorrentSearch)
    MediaLibrarian.application = nil
    @environment.cleanup if @environment
    assert_empty swallowed, 'erreur avalée : ' + swallowed.map { |_, e, _ctx| e.is_a?(Exception) ? "#{e.class}: #{e.message}" : e.to_s }.join(' | ')
  end

  def with_identity_real_title
    Metadata.stub(:detect_real_title, ->(name, *_) { name }) do
      yield
    end
  end

  def test_search_keywords_include_ascii_folded_variant_for_accented_titles
    with_identity_real_title do
      keywords = TorrentSearch.search_keywords_for(['Chasse Gardée'], 'movies')

      assert_equal [{ :s => 'Chasse Gardée' }, { :s => 'Chasse Gardee' }], keywords
    end
  end

  def test_search_keywords_fold_typographic_apostrophes
    with_identity_real_title do
      keywords = TorrentSearch.search_keywords_for(['L’Âme Idéale'], 'movies')

      assert_includes keywords, { :s => "L'Ame Ideale" }
    end
  end

  def test_search_keywords_have_no_duplicate_for_ascii_titles
    with_identity_real_title do
      keywords = TorrentSearch.search_keywords_for(['Hunting Ground'], 'movies')

      assert_equal [{ :s => 'Hunting Ground' }], keywords
    end
  end

  # Minimal in-memory stand-in for Storage::Db covering the calls
  # torrent_download and promote_ready_downloads make. Accepts either an array
  # (torrents rows) or a hash of table name => rows.
  class FakeTorrentsDb
    def initialize(rows)
      @tables = rows.is_a?(Hash) ? rows.transform_keys(&:to_s) : { 'torrents' => rows }
      @tables.default_proc = proc { |hash, key| hash[key] = [] }
    end
    def rows(table = 'torrents'); @tables[table.to_s]; end
    def get_rows(table, selector = {}, extra = {})
      @tables[table.to_s].select do |r|
        selector.all? { |k, v| r[k].to_s == v.to_s } &&
          extra.all? do |k, v|
            key, op = k.to_s.split(' ', 2)
            op == 'like' ? r[key.to_sym].to_s.downcase.include?(v.to_s.downcase.delete('%')) : true
          end
      end
    end
    def insert_row(table, row); @tables[table.to_s] << row; end
    def update_rows(table, attrs, selector)
      get_rows(table, selector).each { |r| r.merge!(attrs) }
    end
    def delete_rows(table, selector)
      doomed = get_rows(table, selector)
      @tables[table.to_s].reject! { |r| doomed.include?(r) }
      doomed.size
    end
    def touch_rows(*); end
  end

  def test_download_resets_attempts_when_replacing_failed_row
    db = FakeTorrentsDb.new([
      { :name => 'Movie.2025.2160p.WEB', :identifier => 'movieMovie2025',
        :status => 6, :download_attempts => 10,
        :tattributes => { :name => 'Movie.2025.2160p.WEB', :added => Time.now.utc.iso8601,
                          :timeframe_quality => 0, :timeframe_size => 0, :timeframe_tracker => 0 } }
    ])
    @environment.application.db = db

    chosen = {
      :name => 'Movie.2025.2160p.WEB', :identifier => 'movieMovie2025',
      :tracker => 'c411', :added => Time.now.utc.iso8601,
      :timeframe_quality => 0, :timeframe_size => 0, :timeframe_tracker => 0
    }

    TorrentSearch.torrent_download(chosen, 1, 1, [], 'movies')

    row = db.rows.find { |r| r[:name] == 'Movie.2025.2160p.WEB' }
    assert row, 'failed row should be reanimated'
    assert_equal 2, row[:status], 'reanimated row should be queued for download'
    assert_equal 0, row[:download_attempts], 'download_attempts must be reset for the new release'
  end

  def test_download_removes_pending_siblings_but_keeps_active_ones
    db = FakeTorrentsDb.new([
      { :name => 'Movie.2025.720p.WEBRip', :identifier => 'movieMovie2025', :status => 1 },
      { :name => 'Movie.2025.1080p.WEBRip', :identifier => 'movieMovie2025', :status => 1 },
      { :name => 'Movie.2025.2160p.WEB',    :identifier => 'movieMovie2025', :status => 3, :torrent_id => 'tid1' }
    ])
    @environment.application.db = db

    chosen = {
      :name => 'Movie.2025.1080p.BluRay', :identifier => 'movieMovie2025',
      :tracker => 'c411', :added => '2020-01-01T00:00:00Z',
      :timeframe_quality => 0, :timeframe_size => 0, :timeframe_tracker => 0
    }

    TorrentSearch.torrent_download(chosen, 1, 1, [], 'movies')

    names = db.rows.map { |r| r[:name] }
    refute_includes names, 'Movie.2025.720p.WEBRip', 'pending sibling should be removed'
    refute_includes names, 'Movie.2025.1080p.WEBRip', 'pending sibling should be removed'
    assert_includes names, 'Movie.2025.2160p.WEB', 'active (status>=2) sibling must be kept'
    chosen_row = db.rows.find { |r| r[:name] == 'Movie.2025.1080p.BluRay' }
    assert chosen_row, 'chosen torrent should be persisted'
    assert_equal 2, chosen_row[:status], 'chosen torrent should be queued for download'
  end

  def test_promote_ready_downloads_promotes_only_recently_expired_timeframes
    iso = ->(t) { t.strftime('%Y-%m-%dT%H:%M:%SZ') }
    now = Time.now
    db = FakeTorrentsDb.new([
      # timeframe elapsed yesterday -> should be promoted
      { :name => 'Ready.Expired', :identifier => 'movieA2025', :status => 1,
        :tattributes => { :added => iso.(now - 2 * 86_400), :timeframe_quality => 0,
                          :timeframe_tracker => 0, :timeframe_size => 86_400 } },
      # timeframe still in the future -> left waiting
      { :name => 'Still.Waiting', :identifier => 'movieB2025', :status => 1,
        :tattributes => { :added => iso.(now), :timeframe_quality => 30 * 86_400,
                          :timeframe_tracker => 0, :timeframe_size => 0 } },
      # expired long ago (> max age) -> left for pruning, not promoted
      { :name => 'Ancient.Stale', :identifier => 'movieC2025', :status => 1,
        :tattributes => { :added => iso.(now - 400 * 86_400), :timeframe_quality => 0,
                          :timeframe_tracker => 0, :timeframe_size => 0 } }
    ])
    @environment.application.db = db

    Cache.stub(:object_unpack, ->(v) { v }) do
      TorrentSearch.promote_ready_downloads
    end

    status = ->(name) { db.rows.find { |r| r[:name] == name }[:status] }
    assert_equal 2, status.('Ready.Expired'), 'expired timeframe should be promoted to the download queue'
    assert_equal 1, status.('Still.Waiting'), 'future timeframe must stay pending'
    assert_equal 1, status.('Ancient.Stale'), 'stale row must be left for pruning, not promoted'
  end

  def test_promote_ready_downloads_does_not_treat_failed_rows_as_active
    iso = ->(t) { t.strftime('%Y-%m-%dT%H:%M:%SZ') }
    now = Time.now
    db = FakeTorrentsDb.new([
      { :name => 'Old.Failed.1080p', :identifier => 'movieX2025', :status => 6, :download_attempts => 10,
        :tattributes => { :added => iso.(now - 30 * 86_400), :timeframe_quality => 0,
                          :timeframe_tracker => 0, :timeframe_size => 0 } },
      { :name => 'New.Pending.2160p', :identifier => 'movieX2025', :status => 1,
        :tattributes => { :added => iso.(now - 2 * 86_400), :timeframe_quality => 0,
                          :timeframe_tracker => 0, :timeframe_size => 86_400 } }
    ])
    @environment.application.db = db

    Cache.stub(:object_unpack, ->(v) { v }) do
      TorrentSearch.promote_ready_downloads
    end

    names = db.rows.map { |r| r[:name] }
    assert_includes names, 'Old.Failed.1080p', 'failed row must be kept'
    assert_includes names, 'New.Pending.2160p', 'pending row must be promoted, not deleted because of the failed sibling'
    assert_equal 2, db.rows.find { |r| r[:name] == 'New.Pending.2160p' }[:status]
  end

  def test_promote_ready_downloads_still_removes_pending_when_sibling_is_active
    iso = ->(t) { t.strftime('%Y-%m-%dT%H:%M:%SZ') }
    now = Time.now
    db = FakeTorrentsDb.new([
      { :name => 'Active.1080p', :identifier => 'movieY2025', :status => 3,
        :tattributes => { :added => iso.(now), :timeframe_quality => 0,
                          :timeframe_tracker => 0, :timeframe_size => 0 } },
      { :name => 'Pending.2160p', :identifier => 'movieY2025', :status => 1,
        :tattributes => { :added => iso.(now - 2 * 86_400), :timeframe_quality => 0,
                          :timeframe_tracker => 0, :timeframe_size => 86_400 } }
    ])
    @environment.application.db = db

    Cache.stub(:object_unpack, ->(v) { v }) do
      TorrentSearch.promote_ready_downloads
    end

    names = db.rows.map { |r| r[:name] }
    assert_includes names, 'Active.1080p'
    refute_includes names, 'Pending.2160p', 'pending row must be removed when a real active sibling exists'
  end

  def test_promote_ready_downloads_grabs_a_single_release_per_media
    iso = ->(t) { t.strftime('%Y-%m-%dT%H:%M:%SZ') }
    now = Time.now
    tf0 = ->(size) { { :added => iso.(now - 3 * 86_400), :timeframe_quality => 0,
                       :timeframe_tracker => 0, :timeframe_size => 0, :size => size } }
    db = FakeTorrentsDb.new([
      # same media, two expired releases -> only the best (largest) is promoted
      { :name => 'Film.2160p', :identifier => 'movieX2025', :status => 1, :tattributes => tf0.(20 * 1024**3) },
      { :name => 'Film.1080p', :identifier => 'movieX2025', :status => 1, :tattributes => tf0.(5 * 1024**3) },
      # different media already downloading -> must not get a second torrent queued
      { :name => 'Other.1080p', :identifier => 'movieY2025', :status => 1, :tattributes => tf0.(4 * 1024**3) },
      { :name => 'Other.Active', :identifier => 'movieY2025', :status => 3 }
    ])
    @environment.application.db = db

    Cache.stub(:object_unpack, ->(v) { v }) do
      TorrentSearch.promote_ready_downloads
    end

    names = db.rows.map { |r| r[:name] }
    assert_includes names, 'Film.2160p'
    refute_includes names, 'Film.1080p', 'the other pending version of the same film must be removed'
    assert_equal 2, db.rows.find { |r| r[:name] == 'Film.2160p' }[:status], 'only the best release is queued'
    refute_includes names, 'Other.1080p',
                    'a pending torrent for a film already downloading must be removed'
    assert_includes names, 'Other.Active', 'the active download itself is untouched'
  end

  def test_promote_ready_downloads_drops_expired_siblings_while_best_still_waiting
    iso = ->(t) { t.strftime('%Y-%m-%dT%H:%M:%SZ') }
    now = Time.now
    tf90 = { :timeframe_quality => 0, :timeframe_tracker => 0, :timeframe_size => 90 * 86_400 }
    db = FakeTorrentsDb.new([
      # bigger release, timeframe still running -> best, must keep waiting
      { :name => 'It.Ends.2160p', :identifier => 'movieIt Ends (2026)2026', :status => 1,
        :tattributes => tf90.merge(:added => iso.(now - 86_400), :size => 13 * 1024**3) },
      # smaller release, timeframe elapsed -> can never be chosen, must be dropped
      { :name => 'It.Ends.1080p.REPACK', :identifier => 'movieIt Ends (2026)2026', :status => 1,
        :tattributes => tf90.merge(:added => iso.(now - 120 * 86_400), :size => 2 * 1024**3) }
    ])
    @environment.application.db = db

    Cache.stub(:object_unpack, ->(v) { v }) do
      TorrentSearch.promote_ready_downloads
    end

    names = db.rows.map { |r| r[:name] }
    assert_includes names, 'It.Ends.2160p', 'best release still within its timeframe must stay'
    refute_includes names, 'It.Ends.1080p.REPACK', 'expired sibling must be dropped while best still waits'
    assert_equal 1, db.rows.find { |r| r[:name] == 'It.Ends.2160p' }[:status], 'best must not be promoted before its timeframe'
    refute db.rows.any? { |r| r[:status] == 2 }, 'no row may be promoted to the download queue'
  end

  def test_promote_ready_downloads_purges_pending_for_media_already_in_library
    iso = ->(t) { t.strftime('%Y-%m-%dT%H:%M:%SZ') }
    now = Time.now
    ta = { :added => iso.(now), :timeframe_quality => 90 * 86_400,
           :timeframe_tracker => 0, :timeframe_size => 0 }
    db = FakeTorrentsDb.new(
      'torrents' => [
        { :name => 'InLibrary.2025.1080p', :identifier => 'movieConnemara (2025)2025', :status => 1, :tattributes => ta.dup },
        { :name => 'NotInLibrary.2025.1080p', :identifier => 'movieUnknown Film (2025)2025', :status => 1, :tattributes => ta.dup }
      ],
      'calendar_entries' => [
        { :title => 'Connemara', :release_date => '2025-02-01', :imdb_id => 'tt0042' }
      ],
      'local_media' => [
        { :imdb_id => 'tt0042', :media_type => 'movie', :local_path => '/library/Connemara (2025)/x.mkv' }
      ]
    )
    @environment.application.db = db

    Cache.stub(:object_unpack, ->(v) { v }) do
      TorrentSearch.promote_ready_downloads
    end

    names = db.rows.map { |r| r[:name] }
    refute_includes names, 'InLibrary.2025.1080p', 'pending torrent for a film already in the library must be removed'
    assert_includes names, 'NotInLibrary.2025.1080p', 'a film absent from the library keeps waiting normally'
    assert_equal 1, db.rows.find { |r| r[:name] == 'NotInLibrary.2025.1080p' }[:status]
  end

  # check_status regression tests: a status 3 row stuck in the client's Paused
  # state must age from created_at (never refreshed), and be expired after the
  # timeout without deleting data.
  class RecordingTorrentClient
    attr_reader :deleted, :touched
    def initialize(state:, progress: 0)
      @state = state
      @progress = progress
      @deleted = []
    end
    def get_torrent_status(_tid, _fields)
      { 'state' => @state, 'progress' => @progress }
    end
    def delete_torrent(name, tid, remove_opts = 0)
      @deleted << [name, tid, remove_opts]
    end
  end

  class RecordingDb < FakeTorrentsDb
    attr_reader :touched
    def initialize(rows)
      super
      @touched = []
    end
    def touch_rows(table, selector = {}, *)
      @touched << selector
    end
  end

  def paused_row(created_at:, updated_at:)
    { :name => 'Paused.Movie.2160p', :identifiers => 'movieA2025', :status => 3,
      :torrent_id => 'b971d9abc', :created_at => created_at.utc.iso8601, :updated_at => updated_at.utc.iso8601 }
  end

  def test_check_status_expires_old_paused_torrent_from_created_at
    now = Time.now
    row = paused_row(created_at: now - 40 * 86_400, updated_at: now - 1 * 86_400)
    client = RecordingTorrentClient.new(state: 'Paused')
    db = RecordingDb.new([row])
    @environment.application.db = db
    @environment.application.define_singleton_method(:t_client) { client }

    TorrentSearch.check_status('movieA2025', 30, row)

    assert_equal [['Paused.Movie.2160p', 'b971d9abc', 0]], client.deleted,
                 'a paused torrent older than the timeout must be removed with remove_opts 0 (no data deletion)'
    assert_empty db.touched, 'a paused row must never have updated_at refreshed'
  end

  def test_check_status_keeps_recent_paused_torrent_without_refreshing_it
    now = Time.now
    row = paused_row(created_at: now - 2 * 86_400, updated_at: now - 1 * 86_400)
    client = RecordingTorrentClient.new(state: 'Paused')
    db = RecordingDb.new([row])
    @environment.application.db = db
    @environment.application.define_singleton_method(:t_client) { client }

    TorrentSearch.check_status('movieA2025', 30, row)

    assert_empty client.deleted, 'a recent paused torrent must not be removed'
    assert_empty db.touched, 'a paused row must not have updated_at refreshed'
  end

  def test_check_status_leaves_progressing_downloading_torrent_untouched
    now = Time.now
    row = paused_row(created_at: now - 40 * 86_400, updated_at: now - 1 * 86_400)
    client = RecordingTorrentClient.new(state: 'Downloading', progress: 42)
    db = RecordingDb.new([row])
    @environment.application.db = db
    @environment.application.define_singleton_method(:t_client) { client }

    TorrentSearch.check_status('movieA2025', 30, row)

    assert_empty client.deleted, 'a progressing Downloading torrent must not be expired by created_at'
    assert_empty db.touched, 'Downloading rows keep the existing behaviour (no touch)'
  end
end
