# frozen_string_literal: true

require 'tmpdir'
require 'bencode'
require 'digest'

require_relative 'service_test_helper'
require_relative '../../app/media_librarian/services'
require_relative '../../app/media_librarian/services/base_service'
require_relative '../../app/media_librarian/services/torrent_queue_service'

class Cache; end unless defined?(Cache)
%i[queue_state_get queue_state_shift queue_state_select queue_state_remove].each do |method_name|
  next if Cache.respond_to?(method_name)

  Cache.define_singleton_method(method_name) { |*_, &_blk| method_name == :queue_state_shift ? nil : {} }
end

unless defined?(TorrentSearch)
  class TorrentSearch
    class << self
      def get_tracker_config(*)
        {}
      end

      def get_torrent_file(*, **)
        ''
      end
    end
  end
end

class TorrentQueueServiceTest < Minitest::Test
  class FakeDB
    attr_reader :updated_rows

    def initialize(rows_by_torrent_id: {})
      @updated_rows = []
      @rows_by_torrent_id = rows_by_torrent_id
    end

    def get_rows(table, conditions = {})
      return [] unless table == 'torrents' && conditions.key?(:torrent_id)

      Array(@rows_by_torrent_id[conditions[:torrent_id]])
    end

    def update_rows(*args)
      @updated_rows << args
    end
  end

  class FakeClient
    def delete_torrent(*); end
    def download_file(*); end
  end

  class FakeApp
    attr_accessor :db, :temp_dir

    def initialize(db:, temp_dir: Dir.tmpdir)
      @db = db
      @temp_dir = temp_dir
    end
  end

  def setup
    @speaker = TestSupport::Fakes::Speaker.new
    @db = FakeDB.new
    @app = FakeApp.new(db: @db)
    @service = MediaLibrarian::Services::TorrentQueueService.new(
      app: @app,
      speaker: @speaker,
      client: FakeClient.new
    )
  end

  def test_process_added_torrents_survives_torrent_gone_from_client
    added = ['tid-gone']
    t_client = Object.new
    t_client.define_singleton_method(:get_torrent_status) { |*_| {} }
    closeness = Object.new
    closeness.define_singleton_method(:getDistance) { |*_| raise 'fuzzy matching must not run without a torrent name' }
    @app.define_singleton_method(:t_client) { t_client }
    @app.define_singleton_method(:str_closeness) { closeness }

    options_queue = { 'Some.Torrent.Name' => { info_hash: 'other-hash' } }
    Cache.stub(:queue_state_get, ->(queue) { queue == 'deluge_torrents_added' ? added : options_queue }) do
      Cache.stub(:queue_state_shift, ->(_) { added.shift }) do
        Cache.stub(:queue_state_select, ->(_q, *_, &blk) { options_queue.select { |k, v| blk.call(k, v) } }) do
          @service.process_added_torrents
        end
      end
    end

    errors = @speaker.messages.select { |m| m.is_a?(Array) && m.first == :error }
    assert_empty errors, "no error expected when the torrent is gone: #{errors.inspect}"
  end

  # Regression: a torrent added paused by download_file whose options cannot be
  # matched back must still be resumed, instead of staying paused at 0% forever.
  def test_process_added_torrents_resumes_when_options_not_found
    added = ['tid-orphan']
    resumed = []
    t_client = Object.new
    t_client.define_singleton_method(:get_torrent_status) { |*_| { 'name' => 'Unknown.Name', 'files' => [] } }
    t_client.define_singleton_method(:resume_torrent) { |tids| resumed << tids }
    closeness = Object.new
    closeness.define_singleton_method(:getDistance) { |*_| 0.0 }
    @app.define_singleton_method(:t_client) { t_client }
    @app.define_singleton_method(:str_closeness) { closeness }

    Cache.stub(:queue_state_get, ->(queue) { queue == 'deluge_torrents_added' ? added : {} }) do
      Cache.stub(:queue_state_shift, ->(_) { added.shift }) do
        Cache.stub(:queue_state_select, ->(_q, *_, &blk) { {} }) do
          @service.process_added_torrents
        end
      end
    end

    assert_equal [['tid-orphan']], resumed, 'a torrent without matching options must be resumed'
  end

  # Regression: an empty status (torrent not visible yet) must put the tid back
  # in the queue for a bounded number of attempts, not drop it.
  def test_process_added_torrents_requeues_empty_status_with_bounded_retries
    added = ['tid-not-yet']
    requeued = []
    t_client = Object.new
    t_client.define_singleton_method(:get_torrent_status) { |*_| {} }
    @app.define_singleton_method(:t_client) { t_client }

    Cache.stub(:queue_state_get, ->(queue) { queue == 'deluge_torrents_added' ? added : {} }) do
      Cache.stub(:queue_state_shift, ->(_) { added.shift }) do
        Cache.stub(:queue_state_add_or_update, ->(_q, tid, *_) { requeued << tid; added << tid }) do
          Cache.stub(:queue_state_select, ->(_q, *_, &_blk) { {} }) do
            @service.process_added_torrents
          end
        end
      end
    end

    assert_equal MediaLibrarian::Services::TorrentQueueService::ADDED_TORRENT_MAX_RETRIES, requeued.length,
                 'the tid must be requeued exactly ADDED_TORRENT_MAX_RETRIES times, then given up'
  end

  def test_process_download_request_updates_database_when_no_download
    request = MediaLibrarian::Services::TorrentDownloadRequest.new(
      torrent_name: 'test',
      torrent_type: 1,
      path: 'nodl',
      options: {},
      tracker: 'tracker',
      nodl: 1,
      queue_file_handling: {}
    )

    Cache.stub(:queue_state_add_or_update, nil) do
      Cache.stub(:queue_state_remove, nil) do
        assert @service.process_download_request(request)
      end
    end

    refute_empty @db.updated_rows
    table, values, conditions = @db.updated_rows.first
    assert_equal 'torrents', table
    assert_equal({ name: 'test' }, conditions)
    assert_equal 3, values[:status]
    refute_nil values[:torrent_id]
  end

  def test_process_download_request_skips_add_when_already_in_client
    # Minimal valid torrent payload: {'info' => {'name' => 'x'}}.
    path = File.join(Dir.tmpdir, "queue_precheck_#{Process.pid}.torrent")
    File.binwrite(path, 'd4:infod4:name1:xee')

    t_client = Object.new
    def t_client.get_torrent_status(*)
      { 'name' => 'x' }
    end
    app = FakeApp.new(db: @db)
    app.define_singleton_method(:t_client) { t_client }

    client = FakeClient.new
    added = []
    client.define_singleton_method(:download_file) { |*args| added << args }

    service = MediaLibrarian::Services::TorrentQueueService.new(
      app: app, speaker: @speaker, client: client
    )
    request = MediaLibrarian::Services::TorrentDownloadRequest.new(
      torrent_name: 'already-there', torrent_type: 1, path: path,
      options: {}, tracker: 't', nodl: 0, queue_file_handling: {}
    )

    result = nil
    Cache.stub(:queue_state_add_or_update, nil) do
      Cache.stub(:queue_state_remove, nil) do
        result = service.process_download_request(request)
      end
    end

    assert result
    assert_empty added, 'download_file must not be called when the torrent is already in the client'
    assert(@db.updated_rows.any? { |(table, values, _c)| table == 'torrents' && values[:status] == 3 },
           'the row must be reconciled to status 3')
  ensure
    File.delete(path) if path && File.exist?(path)
  end

  def write_minimal_torrent(name)
    path = File.join(Dir.tmpdir, "#{name}_#{Process.pid}.torrent")
    File.binwrite(path, "d4:infod4:name#{name.bytesize}:#{name}ee")
    path
  end

  def sha1_of_info(path)
    Digest::SHA1.hexdigest(BEncode.load(File.binread(path), { ignore_trailing_junk: 1 }).dig('info').bencode)
  end

  def run_request_with_rows(name, rows_by_torrent_id, path)
    db = FakeDB.new(rows_by_torrent_id: rows_by_torrent_id)
    app = FakeApp.new(db: db)
    t_client = Object.new
    def t_client.get_torrent_status(*)
      {}
    end
    app.define_singleton_method(:t_client) { t_client }
    client = FakeClient.new
    added = []
    deleted = []
    client.define_singleton_method(:download_file) { |*args| added << args }
    client.define_singleton_method(:delete_torrent) { |*args| deleted << args }
    service = MediaLibrarian::Services::TorrentQueueService.new(app: app, speaker: @speaker, client: client)
    request = MediaLibrarian::Services::TorrentDownloadRequest.new(
      torrent_name: name, torrent_type: 1, path: path,
      options: {}, tracker: 't', nodl: 0, queue_file_handling: {}
    )
    result = nil
    Cache.stub(:queue_state_add_or_update, nil) do
      Cache.stub(:queue_state_remove, nil) do
        result = service.process_download_request(request)
      end
    end
    [result, added, deleted, db]
  end

  def test_process_download_request_does_not_block_on_its_own_torrent_id
    path = write_minimal_torrent('self')
    hash = sha1_of_info(path)
    rows = { hash => [{ name: 'self', torrent_id: hash, status: -1 }] }

    result, added, deleted, db = run_request_with_rows('self', rows, path)

    assert result
    assert_equal 1, added.length, 'the row must be added to the client, not treated as a duplicate of itself'
    assert_empty deleted, 'delete_torrent must not run when the only row holding the torrent_id is this one'
    assert(db.updated_rows.any? { |(table, values, conditions)| table == 'torrents' && values[:status] == 3 && values[:torrent_id] == hash && conditions == { name: 'self' } })
  ensure
    File.delete(path) if path && File.exist?(path)
  end

  def test_process_download_request_blocks_on_another_rows_torrent_id
    path = write_minimal_torrent('self')
    hash = sha1_of_info(path)
    rows = { hash => [{ name: 'other', torrent_id: hash, status: 3 }] }

    result, added, deleted, _db = run_request_with_rows('self', rows, path)

    assert result
    assert_empty added, 'download_file must not run when another row already holds this torrent_id'
    assert_equal [['self', 0, 1]], deleted
  ensure
    File.delete(path) if path && File.exist?(path)
  end

  def test_parse_pending_downloads_uses_link_url
    torrent_attributes = {
      link: 'https://primary.example/download',
      tracker: 'tracker',
      magnet_link: '',
      files: [],
      move_completed: '',
      rename_main: '',
      queue: '',
      assume_quality: nil,
      category: nil
    }
    torrent_row = {
      name: 'Test Torrent',
      status: 2,
      tattributes: 'packed',
      identifiers: ['id'],
      identifier: 'legacy-id'
    }

    db = FakeDB.new
    def db.get_rows(table, conditions = nil)
      if table == 'torrents' && conditions == { status: 2 }
        [@row]
      else
        []
      end
    end
    db.instance_variable_set(:@row, torrent_row)

    Dir.mktmpdir do |tmp_dir|
      app = FakeApp.new(db: db, temp_dir: tmp_dir)
      service = MediaLibrarian::Services::TorrentQueueService.new(
        app: app,
        speaker: @speaker,
        client: FakeClient.new
      )

      captured_urls = []
      processed_paths = []

      Cache.stub(:object_unpack, ->(_value) { torrent_attributes }) do
        Cache.stub(:queue_state_add_or_update, nil) do
          TorrentSearch.stub(:get_tracker_config, ->(*_) { { 'no_download' => '0' } }) do
            TorrentSearch.stub(:get_torrent_file, ->(_tdid, url, *_rest, **) { captured_urls << url; 'downloaded.torrent' }) do
              service.stub(:process_download_request, ->(request) { processed_paths << request.path; true }) do
                service.parse_pending_downloads
              end
            end
          end
        end
      end

      assert_equal ['https://primary.example/download'], captured_urls
      assert_equal ['downloaded.torrent'], processed_paths
    end
  end

  def build_stuck_row_db(torrent_row)
    db = FakeDB.new
    def db.get_rows(table, conditions = nil)
      return [@row] if table == 'torrents' && conditions == { status: 2 }

      []
    end
    db.instance_variable_set(:@row, torrent_row)
    db
  end

  def run_parse_with_unfetchable_torrent(db)
    torrent_attributes = {
      link: 'https://tracker.example/expired-link',
      tracker: 'torr9',
      magnet_link: '',
      files: [],
      move_completed: '',
      rename_main: '',
      queue: '',
      assume_quality: nil,
      category: nil
    }

    Dir.mktmpdir do |tmp_dir|
      app = FakeApp.new(db: db, temp_dir: tmp_dir)
      service = MediaLibrarian::Services::TorrentQueueService.new(
        app: app,
        speaker: @speaker,
        client: FakeClient.new
      )

      Cache.stub(:object_unpack, ->(_value) { torrent_attributes }) do
        Cache.stub(:queue_state_add_or_update, nil) do
          TorrentSearch.stub(:get_tracker_config, ->(*_) { { 'no_download' => '0' } }) do
            TorrentSearch.stub(:get_torrent_file, ->(*_, **) { nil }) do
              service.stub(:process_download_request, ->(_r) { flunk('a torrent without a file must not reach the client') }) do
                service.parse_pending_downloads
              end
            end
          end
        end
      end
    end
  end

  # An expired/unfetchable download link used to leave the row at status 2
  # forever, retried on every run. The attempt counter is the guard.
  def test_parse_pending_downloads_counts_attempts_when_torrent_file_unavailable
    row = { name: 'Stuck Torrent', status: 2, tattributes: 'packed',
            identifiers: ['id'], identifier: 'legacy-id', download_attempts: 3 }
    db = build_stuck_row_db(row)

    run_parse_with_unfetchable_torrent(db)

    assert_equal 1, db.updated_rows.length
    table, values, conditions = db.updated_rows.first
    assert_equal 'torrents', table
    assert_equal({ name: 'Stuck Torrent' }, conditions)
    assert_equal 4, values[:download_attempts]
    refute values.key?(:status), 'status must not change before the attempts are exhausted'
  end

  def test_parse_pending_downloads_marks_failed_after_max_attempts
    max = MediaLibrarian::Services::TorrentQueueService::MAX_DOWNLOAD_ATTEMPTS
    row = { name: 'Stuck Torrent', status: 2, tattributes: 'packed',
            identifiers: ['id'], identifier: 'legacy-id', download_attempts: max - 1 }
    db = build_stuck_row_db(row)

    run_parse_with_unfetchable_torrent(db)

    assert_equal 1, db.updated_rows.length
    _, values, conditions = db.updated_rows.first
    assert_equal({ name: 'Stuck Torrent' }, conditions)
    assert_equal MediaLibrarian::Services::TorrentQueueService::FAILED_STATUS, values[:status]
    assert_equal max, values[:download_attempts]
  end

  # A dead Jackett link raised from get_torrent_file (404) used to abort the
  # whole pending pass: the row never counted its attempt and the next rows
  # were never processed.
  def test_parse_pending_downloads_survives_torrent_fetch_exception
    dead_row = { name: 'Dead Link', status: 2, tattributes: 'dead', identifiers: ['id'],
                 identifier: 'dead-id', download_attempts: 0 }
    live_row = { name: 'Live Link', status: 2, tattributes: 'live', identifiers: ['id'],
                 identifier: 'live-id', download_attempts: 0 }
    attributes = {
      'dead' => { link: 'https://jackett.example/dl/c411/?file=dead', tracker: 'c411', magnet_link: '', files: [] },
      'live' => { link: 'https://jackett.example/dl/c411/?file=live', tracker: 'c411', magnet_link: '', files: [] }
    }

    db = FakeDB.new
    def db.get_rows(table, conditions = nil)
      return @rows if table == 'torrents' && conditions == { status: 2 }

      []
    end
    db.instance_variable_set(:@rows, [dead_row, live_row])

    processed = []
    fetched = []
    Dir.mktmpdir do |tmp_dir|
      app = FakeApp.new(db: db, temp_dir: tmp_dir)
      service = MediaLibrarian::Services::TorrentQueueService.new(app: app, speaker: @speaker, client: FakeClient.new)
      fetcher = lambda do |_tdid, url, *_rest, **_kw|
        fetched << url
        raise StandardError, 'Net::HTTPNotFound 404 for dead link' if url.include?('dead')

        'live.torrent'
      end

      Cache.stub(:object_unpack, ->(value) { attributes.fetch(value) }) do
        Cache.stub(:queue_state_add_or_update, nil) do
          TorrentSearch.stub(:get_tracker_config, ->(*_) { { 'no_download' => '0' } }) do
            TorrentSearch.stub(:get_torrent_file, fetcher) do
              service.stub(:process_download_request, ->(request) { processed << request.torrent_name; true }) do
                service.parse_pending_downloads
              end
            end
          end
        end
      end
    end

    assert_equal ['https://jackett.example/dl/c411/?file=dead', 'https://jackett.example/dl/c411/?file=live'], fetched
    assert_equal ['Live Link'], processed
    dead_update = db.updated_rows.find { |_, _, conditions| conditions == { name: 'Dead Link' } }
    refute_nil dead_update, 'the dead row must be counted, not silently skipped'
    assert_equal 1, dead_update[1][:download_attempts]
    refute dead_update[1].key?(:status), 'the row must stay pending after one failed attempt'
  end

  def test_parse_pending_downloads_fetch_exception_marks_failed_after_max_attempts
    max = MediaLibrarian::Services::TorrentQueueService::MAX_DOWNLOAD_ATTEMPTS
    row = { name: 'Dead Link', status: 2, tattributes: 'packed', identifiers: ['id'],
            identifier: 'dead-id', download_attempts: max - 1 }
    db = build_stuck_row_db(row)

    Dir.mktmpdir do |tmp_dir|
      app = FakeApp.new(db: db, temp_dir: tmp_dir)
      service = MediaLibrarian::Services::TorrentQueueService.new(app: app, speaker: @speaker, client: FakeClient.new)
      attributes = { link: 'https://jackett.example/dl/c411/?file=dead', tracker: 'c411', magnet_link: '', files: [] }

      Cache.stub(:object_unpack, ->(_value) { attributes }) do
        Cache.stub(:queue_state_add_or_update, nil) do
          TorrentSearch.stub(:get_tracker_config, ->(*_) { { 'no_download' => '0' } }) do
            TorrentSearch.stub(:get_torrent_file, ->(*_, **) { raise StandardError, '404 Not Found' }) do
              service.parse_pending_downloads
            end
          end
        end
      end
    end

    assert_equal 1, db.updated_rows.length
    _, values, conditions = db.updated_rows.first
    assert_equal({ name: 'Dead Link' }, conditions)
    assert_equal MediaLibrarian::Services::TorrentQueueService::FAILED_STATUS, values[:status]
    assert_equal max, values[:download_attempts]
  end

  def test_parse_pending_downloads_limits_items
    torrent_attributes = {
      link: '',
      tracker: 'tracker',
      magnet_link: '',
      files: [],
      move_completed: '',
      rename_main: '',
      queue: '',
      assume_quality: nil,
      category: nil
    }
    torrent_rows = Array.new(25) do |i|
      {
        name: "Test Torrent #{i}",
        status: 2,
        tattributes: 'packed',
        identifiers: ['id'],
        identifier: "legacy-id-#{i}"
      }
    end

    db = FakeDB.new
    def db.get_rows(table, conditions = nil)
      return @rows if table == 'torrents' && conditions == { status: 2 }

      []
    end
    db.instance_variable_set(:@rows, torrent_rows)

    app = FakeApp.new(db: db)
    service = MediaLibrarian::Services::TorrentQueueService.new(
      app: app,
      speaker: @speaker,
      client: FakeClient.new
    )

    processed = []
    Cache.stub(:object_unpack, ->(_value) { torrent_attributes }) do
      Cache.stub(:queue_state_add_or_update, nil) do
        TorrentSearch.stub(:get_tracker_config, ->(*_) { { 'no_download' => '1' } }) do
          service.stub(:process_download_request, ->(request) { processed << request.torrent_name; true }) do
            service.parse_pending_downloads(limit: 20)
          end
        end
      end
    end

    assert_equal 20, processed.length
  end
end
