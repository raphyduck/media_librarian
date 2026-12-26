# frozen_string_literal: true

require 'test_helper'
require_relative '../../app/calendar_entries_repository'

class CalendarEntriesRepositoryTest < Minitest::Test
  class FakeDb
    def initialize(calendar_rows:, local_rows:, tables: [:calendar_entries, :local_media])
      @calendar_rows = calendar_rows
      @local_rows = local_rows
      @tables = tables
    end

    def get_rows(table, *_args)
      case table.to_sym
      when :calendar_entries
        @calendar_rows
      when :local_media
        @local_rows
      else
        []
      end
    end

    def table_exists?(table)
      @tables.include?(table.to_sym)
    end
  end

  def setup
    @app = Struct.new(:db).new(nil)
  end

  def test_marks_entries_in_interest_list_when_watchlist_matches
    calendar_rows = [
      { media_type: 'movie', title: 'Alpha', imdb_id: 'tt1234' }
    ]

    WatchlistStore.stub(:fetch, [{ imdb_id: 'tt1234' }]) do
      @app.db = FakeDb.new(calendar_rows: calendar_rows, local_rows: [])

      entries = CalendarEntriesRepository.new(app: @app).load_entries

      assert entries.first[:in_interest_list]
    end
  end

  def test_marks_entries_downloaded_when_inventory_matches_imdb
    calendar_rows = [
      { media_type: 'movie', title: 'Alpha', ids: { 'imdb' => 'tt1234' } }
    ]
    local_rows = [
      { media_type: 'movies', imdb_id: 'tt1234', local_path: '/tmp/a' }
    ]
    @app.db = FakeDb.new(calendar_rows: calendar_rows, local_rows: local_rows)

    entries = CalendarEntriesRepository.new(app: @app).load_entries

    assert_equal 1, entries.length
    assert entries.first[:downloaded]
  end

  # Trakt-sourced entries commonly persist an empty 'imdb' inside their ids
  # hash. An empty string is truthy in Ruby, so it used to win over the row's
  # own imdb_id column and the title stayed flagged as missing from the library.
  def test_marks_entries_downloaded_when_ids_hash_carries_a_blank_imdb
    calendar_rows = [
      { media_type: 'movie', title: 'Alpha', imdb_id: 'tt1234', ids: { 'imdb' => '', 'tmdb' => '42' } }
    ]
    local_rows = [
      { media_type: 'movie', imdb_id: 'tt1234', local_path: '/tmp/a' }
    ]
    @app.db = FakeDb.new(calendar_rows: calendar_rows, local_rows: local_rows)

    entries = CalendarEntriesRepository.new(app: @app).load_entries

    assert entries.first[:downloaded]
  end

  def test_skips_download_flag_when_local_media_table_missing
    calendar_rows = [
      { media_type: 'show', title: 'Bravo', ids: { 'tmdb' => '42' } }
    ]
    @app.db = FakeDb.new(calendar_rows: calendar_rows, local_rows: [], tables: [:calendar_entries])

    entries = CalendarEntriesRepository.new(app: @app).load_entries

    refute entries.first[:downloaded]
  end

  def test_title_filter_accepts_binary_encoded_accented_needle
    calendar_rows = [
      { media_type: 'movie', title: 'Âme idéale', imdb_id: 'tt1234' },
      { media_type: 'movie', title: 'Alpha', imdb_id: 'tt5678' }
    ]
    @app.db = FakeDb.new(calendar_rows: calendar_rows, local_rows: [])
    repository = CalendarEntriesRepository.new(app: @app)

    # WEBrick delivers query params as ASCII-8BIT bytes; the filter must not
    # raise Encoding::CompatibilityError and must still match the UTF-8 title.
    binary_needle = 'idéale'.dup.force_encoding(Encoding::ASCII_8BIT)
    result = repository.entries({ title: binary_needle })

    assert_equal ['Âme idéale'], result[:entries].map { |entry| entry[:title] }
  end

  def test_search_accepts_binary_encoded_accented_title
    calendar_rows = [
      { media_type: 'movie', title: 'Âme idéale', imdb_id: 'tt1234' }
    ]
    @app.db = FakeDb.new(calendar_rows: calendar_rows, local_rows: [])
    repository = CalendarEntriesRepository.new(app: @app)

    binary_title = 'Âme idéale'.dup.force_encoding(Encoding::ASCII_8BIT)
    results = repository.search(title: binary_title)

    assert_equal ['Âme idéale'], results.map { |entry| entry[:title] }
  end

  def test_title_matching_is_accent_and_apostrophe_insensitive
    calendar_rows = [
      { media_type: 'movie', title: "L'Âme idéale", imdb_id: 'tt35526093' },
      { media_type: 'movie', title: 'Alpha', imdb_id: 'tt5678' }
    ]
    @app.db = FakeDb.new(calendar_rows: calendar_rows, local_rows: [])
    repository = CalendarEntriesRepository.new(app: @app)

    # Accents dropped + typographic apostrophe, as typed on a phone keyboard.
    results = repository.search(title: 'L’ame ideale')
    assert_equal ["L'Âme idéale"], results.map { |entry| entry[:title] }

    filtered = repository.entries({ title: 'ame ideale' })
    assert_equal ["L'Âme idéale"], filtered[:entries].map { |entry| entry[:title] }
  end

  def test_short_films_are_not_loaded_from_calendar_rows
    calendar_rows = [
      { media_type: 'movie', title: 'Remain Calm', imdb_id: 'tt49058294', genres: %w[Short Horror] },
      { media_type: 'movie', title: 'Alpha', imdb_id: 'tt1234', genres: %w[Horror] }
    ]
    @app.db = FakeDb.new(calendar_rows: calendar_rows, local_rows: [])

    repository = CalendarEntriesRepository.new(app: @app)
    assert_equal %w[Alpha], repository.load_entries.map { |entry| entry[:title] }
    assert_empty repository.entries({ genres: ['Short'] })[:entries]
  end

  def test_short_films_stored_as_json_text_are_not_loaded
    calendar_rows = [
      { media_type: 'movie', title: 'Remain Calm', imdb_id: 'tt49058294', genres: '["Short","Horror"]' },
      { media_type: 'movie', title: 'Alpha', imdb_id: 'tt1234', genres: '["Horror"]' }
    ]
    @app.db = FakeDb.new(calendar_rows: calendar_rows, local_rows: [])

    assert_equal %w[Alpha], CalendarEntriesRepository.new(app: @app).load_entries.map { |entry| entry[:title] }
  end

  def test_short_film_rule_matches_exact_genre_only
    assert CalendarEntriesRepository.short_film?(['  short ', 'Horror'])
    assert CalendarEntriesRepository.short_film?('["SHORT"]')
    refute CalendarEntriesRepository.short_film?(['Shorts', 'Drama'])
    refute CalendarEntriesRepository.short_film?(nil)
    refute CalendarEntriesRepository.short_film?([])
  end
end
