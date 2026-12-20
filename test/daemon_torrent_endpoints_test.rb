# frozen_string_literal: true

require 'json'
require 'ostruct'
require 'tmpdir'

require_relative 'test_helper'
require_relative '../app/daemon'
require_relative '../lib/storage/db'

class DaemonTorrentEndpointsTest < Minitest::Test
  FakeResponse = TestSupport::Fakes::FakeResponse

  def setup
    @environment = build_stubbed_environment
    @db = Storage::Db.new(File.join(@environment.root_path, 'librarian.db'))
    attach_db(@db)
    MediaLibrarian.application = @environment.application
    Daemon.configure(app: @environment.application)
  end

  def teardown
    MediaLibrarian.application = nil
    @environment.cleanup if @environment
  end

  def insert_row(name, status:, torrent_id: 'abc', download_attempts: 3, identifier: name)
    @db.insert_row('torrents', {
      name: name, status: status, torrent_id: torrent_id,
      download_attempts: download_attempts, identifier: identifier
    })
  end

  def requeue(body, method: 'POST')
    response = FakeResponse.new
    request = OpenStruct.new(request_method: method, body: body.is_a?(String) ? body : body.to_json, query: {}, path: '/torrents/requeue')
    Daemon.send(:handle_requeue_torrent_request, request, response)
    response
  end

  def row_for(name)
    @db.get_rows('torrents', { name: name }).first
  end

  def test_requeue_puts_failed_row_back_in_queue
    insert_row('Chasse.Gardee', status: -1)

    response = requeue({ name: 'Chasse.Gardee' })

    assert_equal 200, response.status
    assert_equal({ 'status' => 'requeued', 'name' => 'Chasse.Gardee' }, JSON.parse(response.body))
    row = row_for('Chasse.Gardee')
    assert_equal 2, row[:status].to_i
    assert_equal 0, row[:download_attempts].to_i
    assert_nil row[:torrent_id]
  end

  def test_requeue_accepts_abandoned_row
    insert_row('Abandoned', status: 6)

    response = requeue({ name: 'Abandoned' })

    assert_equal 200, response.status
    assert_equal 2, row_for('Abandoned')[:status].to_i
  end

  def test_requeue_only_touches_the_named_row_sharing_an_identifier
    # torrent_id est unique en base (idx_torrents_torrent_id) : A porte un autre id.
    insert_row('Release.A', status: -1, torrent_id: 'def', identifier: 'same-id')
    insert_row('Release.B', status: -1, torrent_id: 'abc', identifier: 'same-id')

    response = requeue({ name: 'Release.A' })

    assert_equal 200, response.status
    assert_equal 2, row_for('Release.A')[:status].to_i
    other = row_for('Release.B')
    assert_equal(-1, other[:status].to_i)
    assert_equal 'abc', other[:torrent_id]
    assert_equal 3, other[:download_attempts].to_i
  end

  def test_requeue_requires_name
    response = requeue({})

    assert_equal 400, response.status
  end

  def test_requeue_returns_404_for_row_not_failed
    insert_row('Downloading', status: 3)

    response = requeue({ name: 'Downloading' })

    assert_equal 404, response.status
    assert_equal 3, row_for('Downloading')[:status].to_i
  end

  def test_requeue_returns_404_for_unknown_name
    response = requeue({ name: 'Nope' })

    assert_equal 404, response.status
  end

  def test_requeue_rejects_non_post
    response = requeue(nil, method: 'GET')

    assert_equal 405, response.status
  end
end
