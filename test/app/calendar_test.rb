# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'ostruct'
require_relative '../../lib/watchlist_store'
require_relative '../../app/calendar'
require_relative '../../app/daemon'

class CalendarTest < Minitest::Test
  def setup
    @environment = build_stubbed_environment
    MediaLibrarian.application = @environment.application
    Calendar.clear_cache
  end

  def teardown
    MediaLibrarian.application = nil
    @environment.cleanup if @environment
  end

  def test_filters_by_genre_type_and_interest_flag
    db = stub_calendar_rows([
      {
        source: 'tmdb',
        external_id: 'movie-1',
        imdb_id: 'ttalpha',
        title: 'Alpha',
        media_type: 'movie',
        genres: ['Drama'],
        languages: ['en'],
        countries: ['US'],
        rating: 7.2,
        release_date: '2020-01-01'
      },
      {
        source: 'tmdb',
        external_id: 'show-1',
        imdb_id: 'ttbravo',
        title: 'Bravo',
        media_type: 'show',
        genres: ['Comedy'],
        languages: ['fr'],
        countries: ['FR'],
        rating: 8.0,
        release_date: '2021-06-01'
      }
    ])

    WatchlistStore.stub(:fetch, [{ imdb_id: 'ttalpha', type: 'movies' }]) do
      calendar = Calendar.new(app: @environment.application)
      result = calendar.entries(type: 'movie', genres: ['Drama'], interest: 'true')

      assert_equal 1, result[:total]
      entry = result[:entries].first
      assert_equal 'Alpha', entry[:title]
      assert entry[:in_interest_list]
      assert_equal %w[en], entry[:languages]
      assert_equal 'movie', entry[:type]
    end

    db.verify
  end

  def test_interest_lookup_matches_by_additional_ids
    db = stub_calendar_rows([
      {
        source: 'tmdb',
        external_id: '999',
        imdb_id: 'tt1234567',
        title: 'Delta',
        media_type: 'movie',
        ids: { tmdb: '999', imdb: 'tt1234567' },
        release_date: '2024-03-01'
      }
    ])

    watchlist = [
      { imdb_id: 'tt1234567', type: 'movies' }
    ]

    WatchlistStore.stub(:fetch, watchlist) do
      calendar = Calendar.new(app: @environment.application)
      result = calendar.entries(interest: 'true')

      assert_equal 1, result[:total]
      assert result[:entries].first[:in_interest_list]
    end

    db.verify
  end

  def test_interest_lookup_requires_imdb_match
    db = stub_calendar_rows([
      {
        source: 'tmdb',
        external_id: '888',
        imdb_id: 'tt8888888',
        title: 'Echo',
        media_type: 'movie',
        ids: { tmdb: '888' },
        release_date: '2024-04-01'
      }
    ])

    watchlist = [
      { type: 'movies', metadata: { ids: { tmdb: '888' } } }
    ]

    WatchlistStore.stub(:fetch, watchlist) do
      calendar = Calendar.new(app: @environment.application)
      result = calendar.entries(interest: 'true')

      assert_equal 0, result[:total]
    end

    db.verify
  end

  def test_paginates_and_sorts_by_release_date
    db = stub_calendar_rows([
      {
        source: 'tmdb',
        external_id: 'movie-1',
        imdb_id: 'ttfirst',
        title: 'First',
        media_type: 'movie',
        release_date: '2018-01-01'
      },
      {
        source: 'tmdb',
        external_id: 'movie-2',
        imdb_id: 'ttsecond',
        title: 'Second',
        media_type: 'movie',
        release_date: '2019-01-01'
      }
    ])

    WatchlistStore.stub(:fetch, []) do
      calendar = Calendar.new(app: @environment.application)
      page_two = calendar.entries(sort: 'desc', per_page: 1, page: 2)

      assert_equal 2, page_two[:total]
      assert_equal 2, page_two[:total_pages]
      assert_equal ['First'], page_two[:entries].map { |entry| entry[:title] }
    end

    db.verify
  end

  def test_deduplicates_entries_by_imdb_id
    db = stub_calendar_rows([
      {
        source: 'tmdb',
        external_id: 'tmdb-1',
        imdb_id: 'ttdedup',
        title: 'Foxtrot',
        media_type: 'movie',
        release_date: '2024-05-01'
      },
      {
        source: 'imdb',
        external_id: 'imdb-1',
        imdb_id: 'ttdedup',
        title: 'Foxtrot Copy',
        media_type: 'movie',
        release_date: '2024-05-02'
      }
    ])

    WatchlistStore.stub(:fetch, [{ imdb_id: 'ttdedup', type: 'movies', metadata: {} }]) do
      calendar = Calendar.new(app: @environment.application)
      result = calendar.entries

      assert_equal 1, result[:total]
      entry = result[:entries].first
      assert_equal 'Foxtrot', entry[:title]
      assert entry[:in_interest_list]
      assert_equal '2024-05-01', entry[:release_date]
    end

    db.verify
  end

  def test_filters_by_release_date_range
    db = stub_calendar_rows([
      { source: 'tmdb', external_id: 'movie-1', imdb_id: 'tt0101', title: 'Alpha', media_type: 'movie', release_date: '2024-01-05' },
      { source: 'tmdb', external_id: 'movie-2', imdb_id: 'tt0102', title: 'Bravo', media_type: 'movie', release_date: '2024-01-20' },
      { source: 'tmdb', external_id: 'movie-3', imdb_id: 'tt0103', title: 'Charlie', media_type: 'movie', release_date: '2024-02-01' }
    ])

    WatchlistStore.stub(:fetch, []) do
      calendar = Calendar.new(app: @environment.application)
      result = calendar.entries(start_date: '2024-01-10', end_date: '2024-01-31')

      assert_equal ['Bravo'], result[:entries].map { |entry| entry[:title] }
    end

    db.verify
  end

  def test_filters_by_imdb_vote_range
    db = stub_calendar_rows([
      { source: 'imdb', external_id: 'movie-1', imdb_id: 'tt0201', title: 'Alpha', media_type: 'movie', imdb_votes: 500 },
      { source: 'imdb', external_id: 'movie-2', imdb_id: 'tt0202', title: 'Bravo', media_type: 'movie', imdb_votes: 1200 },
      { source: 'imdb', external_id: 'movie-3', imdb_id: 'tt0203', title: 'Charlie', media_type: 'movie', imdb_votes: nil }
    ])

    WatchlistStore.stub(:fetch, []) do
      calendar = Calendar.new(app: @environment.application)
      result = calendar.entries(imdb_votes_min: '800', imdb_votes_max: '1500')

      assert_equal ['Bravo'], result[:entries].map { |entry| entry[:title] }
    end

    db.verify
  end

  def test_filters_when_any_genre_matches
    db = stub_calendar_rows([
      { source: 'tmdb', external_id: 'movie-1', imdb_id: 'tt0301', title: 'Alpha', media_type: 'movie', genres: ['Drama'] },
      { source: 'tmdb', external_id: 'movie-2', imdb_id: 'tt0302', title: 'Bravo', media_type: 'movie', genres: ['Horror'] }
    ])

    WatchlistStore.stub(:fetch, []) do
      calendar = Calendar.new(app: @environment.application)
      result = calendar.entries(genres: ['Drama, Comedy'])

      assert_equal ['Alpha'], result[:entries].map { |entry| entry[:title] }
    end

    db.verify
  end

  def test_handle_calendar_request_uses_offset_and_window
    Daemon.configure(app: @environment.application)
    response = FakeResponse.new
    filters = nil

    Time.stub(:now, Time.utc(2024, 1, 1, 12, 0, 0)) do
      Calendar.stub(:new, ->(app:) { FakeCalendar.new(app: app, on_entries: ->(args) { filters = args }) }) do
        request = OpenStruct.new(request_method: 'GET', query: { 'offset' => '1', 'window' => '7' }, path: '/calendar')
        Daemon.send(:handle_calendar_request, request, response)
      end
    end

    assert_equal 200, response.status
    assert_kind_of Date, filters[:start_date]
    assert_kind_of Date, filters[:end_date]
    assert_equal Date.new(2024, 1, 8), filters[:start_date]
    assert_equal Date.new(2024, 1, 14), filters[:end_date]
  end

  def test_release_date_is_a_civil_date_whatever_the_stored_form
    db = stub_calendar_rows([
      { source: 'trakt', external_id: 'movie-1', imdb_id: 'tt34890576', title: 'Clayface', media_type: 'movie',
        release_date: '2026-10-22T00:00:00+02:00', created_at: '2026-03-12 19:18:36 UTC', updated_at: '2026-12-25 21:42:39 UTC' },
      { source: 'trakt', external_id: 'movie-2', imdb_id: 'tt0901', title: 'Bravo', media_type: 'movie',
        release_date: Date.new(2026, 10, 22) }
    ])

    WatchlistStore.stub(:fetch, []) do
      calendar = Calendar.new(app: @environment.application)
      entries = calendar.entries(sort: 'asc')[:entries].to_h { |entry| [entry[:title], entry] }

      assert_equal '2026-10-22', entries['Clayface'][:release_date]
      assert_equal '2026-10-22', entries['Bravo'][:release_date]
      assert_equal 2026, entries['Clayface'][:year]
      assert_equal '2026-03-12T19:18:36Z', entries['Clayface'][:created_at]
      assert_equal '2026-12-25T21:42:39Z', entries['Clayface'][:updated_at]
    end

    db.verify
  end

  def test_release_date_filter_keeps_both_window_edges
    db = stub_calendar_rows([
      { source: 'trakt', external_id: 'movie-1', imdb_id: 'tt0601', title: 'Debut', media_type: 'movie', release_date: '2026-10-22T00:00:00+02:00' },
      { source: 'trakt', external_id: 'movie-2', imdb_id: 'tt0602', title: 'Fin', media_type: 'movie', release_date: '2026-10-28' },
      { source: 'trakt', external_id: 'movie-3', imdb_id: 'tt0603', title: 'Trop tot', media_type: 'movie', release_date: '2026-10-21' },
      { source: 'trakt', external_id: 'movie-4', imdb_id: 'tt0604', title: 'Trop tard', media_type: 'movie', release_date: '2026-10-29' }
    ])

    WatchlistStore.stub(:fetch, []) do
      calendar = Calendar.new(app: @environment.application)
      result = calendar.entries(start_date: Date.new(2026, 10, 22), end_date: Date.new(2026, 10, 28))

      assert_equal %w[Debut Fin], result[:entries].map { |entry| entry[:title] }.sort
    end

    db.verify
  end

  def test_handle_calendar_refresh_request_enqueues_job
    Daemon.configure(app: @environment.application)
    response = FakeResponse.new
    enqueued = nil
    job = OpenStruct.new(to_h: { 'id' => 'job-123' })

    CalendarFeed.stub(:refresh_feed, ->(*) { flunk('refresh should be enqueued, not invoked directly') }) do
      Daemon.stub(:enqueue, ->(**params) { enqueued = params; job }) do
        request = OpenStruct.new(
          request_method: 'POST',
          body: { days: 7, limit: 15, sources: %w[imdb tmdb] }.to_json,
          path: '/calendar/refresh'
        )

        Daemon.send(:handle_calendar_refresh_request, request, response)
      end
    end

    assert_equal 200, response.status
    assert_equal ['calendar', 'refresh_feed', '--days=7', '--limit=15', '--sources=imdb,tmdb'], enqueued[:args]
    assert_equal({ 'job' => job.to_h }, JSON.parse(response.body))
  end

  def test_short_films_are_not_returned_by_calendar
    db = stub_calendar_rows([
      { source: 'omdb', external_id: 'tt49058294', imdb_id: 'tt49058294', title: 'Remain Calm',
        media_type: 'movie', genres: %w[Short Horror], release_date: '2026-10-12' },
      { source: 'omdb', external_id: 'tt1234', imdb_id: 'tt1234', title: 'Alpha',
        media_type: 'movie', genres: ['Drama'], release_date: '2026-10-13' }
    ])

    WatchlistStore.stub(:fetch, []) do
      result = Calendar.new(app: @environment.application).entries({})
      assert_equal %w[Alpha], result[:entries].map { |entry| entry[:title] }
    end

    db.verify
  end

  private

  def stub_calendar_rows(rows)
    db = Minitest::Mock.new
    db.expect(:get_rows, rows, [:calendar_entries])
    attach_db(db)
    db
  end

  FakeResponse = TestSupport::Fakes::FakeResponse

  class FakeCalendar
    def initialize(app:, on_entries: nil)
      @app = app
      @on_entries = on_entries
    end

    def entries(filters)
      @on_entries.call(filters) if @on_entries
      { entries: [], page: 1, per_page: 50, total: 0, total_pages: 0 }
    end
  end
end
