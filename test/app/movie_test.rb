# frozen_string_literal: true

require 'bigdecimal'
require 'date'
require 'json'
require 'test_helper'
require 'time'
require 'timeout'
require_relative '../../app/movie'
require_relative '../../app/languages'
# Languages#get_code reads LANG_ADJUST, defined in init/languages_translation.rb.
require_relative '../../init/languages_translation' unless defined?(LANG_ADJUST)
require_relative '../../lib/metadata'
require_relative '../../lib/trakt_agent'
# The test support stubs Cache with an identity object_pack; the lookup path needs
# the real one (Movie -> Hash). Load it the way cache_object_pack_test.rb does.
unless defined?(RealCache)
  cache_stub = Object.const_get(:Cache) if Object.const_defined?(:Cache)
  Object.send(:remove_const, :Cache) if Object.const_defined?(:Cache)
  load File.expand_path('../../lib/cache.rb', __dir__)
  RealCache = Cache
  Object.send(:remove_const, :Cache)
  Object.const_set(:Cache, cache_stub) if cache_stub
end
# Metadata.match_titles and media_chose read these from init; define them as the
# other metadata tests do, or the lookup block raises NameError and swallows it.
{
  SPACE_SUBSTITUTE: '\\. _\\-',
  VALID_VIDEO_EXT: '(.*)\\.(mkv)$',
  BASIC_EP_MATCH: '((s|S)\\d{1,3}[exEX]\\d{1,4})'
}.each do |const, value|
  Object.const_set(const, value) unless Object.const_defined?(const)
end

class MovieTest < Minitest::Test
  unless Numeric.method_defined?(:years)
    class ::Numeric
      def years
        self * 365 * 24 * 60 * 60
      end
    end
  end

  def setup
    @environment = build_stubbed_environment
    MediaLibrarian.application = @environment.application
  end

  def teardown
    MediaLibrarian.application = nil
    @environment.cleanup if @environment
  end

  def with_short_timeout(limit = 0.1)
    original_timeout = Timeout.method(:timeout)
    Timeout.stub(:timeout, ->(seconds, klass = nil, &block) { original_timeout.call([seconds, limit].min, klass, &block) }) do
      yield
    end
  end

  def without_cache
    singleton = Cache.singleton_class
    singleton.define_method(:cache_get) { |_type = nil, _keyword = nil, *_rest| nil } unless Cache.respond_to?(:cache_get)
    singleton.define_method(:cache_add) { |_type = nil, _keyword = nil, _result = nil, *_rest| nil } unless Cache.respond_to?(:cache_add)

    Cache.stub(:cache_get, nil) do
      Cache.stub(:cache_add, nil) do
        yield
      end
    end
  end

  def test_year_uses_release_date_without_trakt_lookup
    TraktAgent.define_singleton_method(:movie__releases) do |*_args|
      flunk 'TraktAgent.movie__releases should not be called when a release date is available'
    end

    movie = Movie.new(
      {
        'title' => String.new('Example (2024)'),
        'release_date' => '2024-05-01',
        'ids' => { 'imdb' => 'tt1234567' }
      },
      app: @environment.application
    )

    assert_equal 2024, movie.year
  ensure
    if defined?(TraktAgent) && TraktAgent.singleton_class.method_defined?(:movie__releases)
      TraktAgent.singleton_class.send(:remove_method, :movie__releases)
    end
  end

  def test_movie_get_returns_promptly_when_tmdb_lookup_times_out
    ensure_tmdb_stubs

    result = nil
    elapsed = measure_elapsed do
      with_short_timeout do
        without_cache do
          Tmdb::Movie.stub(:detail, ->(*) { sleep 1 }) do
            result = Movie.movie_get({ 'tmdb' => '1' }, app: @environment.application)
          end
        end
      end
    end

    assert_operator elapsed, :<, 0.5, "Tmdb lookup took too long (#{elapsed}s)"
    assert_equal ['', nil], result
    assert_includes error_contexts, 'Movie.movie_get tmdb lookup timed out'
  end

  def test_movie_get_returns_promptly_when_trakt_lookup_times_out
    ensure_tmdb_stubs

    result = nil
    elapsed = measure_elapsed do
      with_short_timeout do
        without_cache do
          Tmdb::Movie.stub(:detail, ->(*) { nil }) do
            TraktAgent.stub(:movie__summary, ->(*) { sleep 1 }) do
              result = Movie.movie_get({ 'trakt' => '1' }, app: @environment.application)
            end
          end
        end
      end
    end

    assert_operator elapsed, :<, 0.5, "Trakt lookup took too long (#{elapsed}s)"
    assert_equal ['', nil], result
    assert_includes error_contexts, 'Movie.movie_get trakt lookup timed out'
  end

  def test_movie_uses_force_title_when_title_is_missing
    movie = Movie.new(
      {
        'force_title' => 'Provided',
        'release_date' => '2021-02-02',
        'ids' => { 'imdb' => 'tt99999' }
      },
      app: @environment.application
    )

    assert_equal 'Provided (2021)', movie.name
    refute @environment.application.speaker.messages.any? { |msg| msg.include?('missing title') }
  end

  def test_movie_falls_back_to_ids_when_no_title_is_available
    movie = Movie.new(
      {
        'release_date' => '2020-01-01',
        'ids' => { 'imdb' => 'tt0000001' }
      },
      app: @environment.application
    )

    assert_equal 'tt0000001 (2020)', movie.name
    assert_includes @environment.application.speaker.messages,
                    'Movie.extract_value missing title, using fallback: tt0000001'
  end

  def test_movie_allows_missing_title_without_ids
    movie = Movie.new(
      {
        'release_date' => '2019-12-12'
      },
      app: @environment.application
    )

    assert_nil movie.name
    assert_includes @environment.application.speaker.messages,
                    'Movie.extract_value missing title, no fallback available: {"release_date"=>"2019-12-12"}'
  end

  def test_movie_get_resolves_original_title_via_tmdb_when_only_imdb_id_is_known
    ensure_tmdb_stubs

    tmdb_payload = {
      'id' => 99,
      'imdb_id' => 'tt1234567',
      'title' => 'The Ideal Soul',
      'original_title' => "L'Âme idéale",
      'original_language' => 'fr',
      'release_date' => '2024-03-01'
    }
    trakt_guard = ->(*) { flunk 'Trakt must not be queried when TMDB resolves the IMDb id' }

    without_cache do
      Tmdb::Movie.stub(:detail, ->(id, *) { id == 'tt1234567' ? tmdb_payload : nil }) do
        TraktAgent.stub(:movie__summary, trakt_guard) do
          title, movie = Movie.movie_get({ 'imdb' => 'tt1234567' }, app: @environment.application)

          assert_equal "L'Âme idéale (2024)", title, 'the search title must be the original title'
          assert_includes movie.alt_titles, "L'Âme idéale (2024)"
          assert_includes movie.alt_titles, 'The Ideal Soul (2024)'
        end
      end
    end
  end

  # TMDB answers with imdb_id: "" far more often than with null, and a blank
  # string satisfies every `ids['imdb'] || fallback` chain downstream: the film
  # then reaches local_media with no id, unmatched in the collection and absent
  # from the calendar's downloaded index.
  def test_movie_get_backfills_a_blank_tmdb_imdb_id_from_external_ids
    ensure_tmdb_stubs

    detail_payload = {
      'id' => 954_220,
      'imdb_id' => '',
      'title' => 'Moving On',
      'release_date' => '2022-11-02'
    }
    external_payload = detail_payload.merge('external_ids' => { 'imdb_id' => 'tt13444070' })

    without_cache do
      Tmdb::Movie.stub(:detail, lambda { |_id, **opts|
        opts[:append_to_response] == 'external_ids' ? external_payload : detail_payload
      }) do
        TraktAgent.stub(:movie__summary, ->(*) { nil }) do
          _title, movie = Movie.movie_get({ 'tmdb' => 954_220 }, app: @environment.application)

          assert_equal 'tt13444070', movie.ids['imdb']
        end
      end
    end
  end

  def test_movie_get_leaves_the_imdb_id_absent_when_tmdb_knows_of_none
    ensure_tmdb_stubs

    payload = {
      'id' => 954_220,
      'imdb_id' => '',
      'title' => 'Le Mieux Du Mieux',
      'release_date' => '2007-01-01'
    }

    without_cache do
      Tmdb::Movie.stub(:detail, ->(*) { payload }) do
        TraktAgent.stub(:movie__summary, ->(*) { nil }) do
          _title, movie = Movie.movie_get({ 'tmdb' => 954_220 }, app: @environment.application)

          # Absent, never blank: a blank would keep shadowing the fallbacks.
          assert_nil movie.ids['imdb']
        end
      end
    end
  end

  def test_french_title_search_finds_the_english_titled_film_through_translations
    ensure_tmdb_stubs

    the_dink = {
      'id' => 1_299_001,
      'imdb_id' => 'tt33499146',
      'title' => 'The Dink',
      'original_title' => 'The Dink',
      'original_language' => 'en',
      'release_date' => '2026-03-01',
      'translations' => {
        'translations' => [
          { 'iso_639_1' => 'fr', 'data' => { 'title' => 'Les Fous du Pickleball' } },
          { 'iso_639_1' => 'de', 'data' => { 'title' => 'Die Pickleball-Verrückten' } }
        ]
      }
    }

    app = @environment.application
    settings = app.config.merge('preferred_languages' => 'fr en')
    app.stub(:config, settings) do
      without_cache do
        Tmdb::Movie.stub(:detail, ->(*, **) { the_dink }) do
          TraktAgent.stub(:movie__summary, ->(*) { nil }) do
            movie = Movie.movie_get({ 'tmdb' => 1_299_001 }, app: app).last
            assert_includes movie.alt_titles, 'Les Fous du Pickleball (2026)'
            refute_includes movie.alt_titles, 'Die Pickleball-Verrückten (2026)',
                            'a language outside preferred_languages must not be used'
            assert_equal 'tt33499146', movie.ids['imdb']
          end
        end
      end
    end
  end

  # The real path of the bug: media_librarian searches by name (tmdb_search, then
  # media_chose). A French folder name must reach the English-titled film by the
  # tmdb id that movie_get resolves, not only through movie_get called on its own.
  def test_movie_search_by_french_title_resolves_the_english_titled_film
    ensure_tmdb_search_stub
    ensure_tmdb_stubs
    the_dink = {
      'id' => 1_299_001,
      'imdb_id' => 'tt33499146',
      'title' => 'The Dink',
      'original_title' => 'The Dink',
      'original_language' => 'en',
      'release_date' => '2026-03-01',
      'translations' => {
        'translations' => [
          { 'iso_639_1' => 'fr', 'data' => { 'title' => 'Les Fous du Pickleball' } }
        ]
      }
    }
    search_hit = { 'id' => 1_299_001, 'title' => 'The Dink', 'release_date' => '2026-03-01' }

    app = @environment.application
    settings = app.config.merge('preferred_languages' => 'fr en')
    app.stub(:config, settings) do
      without_cache do
        Cache.stub(:object_pack, ->(value, *args) { RealCache.object_pack(value, *args) }) do
        Movie.stub(:tmdb_search, ->(*) { [search_hit] }) do
          # TraktAgent has no search_movies here (lib/trakt_agent.rb does not define
          # it), so media_lookup skips that provider: only TMDB answers.
          Tmdb::Movie.stub(:detail, ->(*, **) { the_dink }) do
            movie = Movie.movie_search('Les.Fous.du.Pickleball.2026', 1, '', {}, app: app).last
            # object_pack turns ids into strings, as the real lookup path does.
            assert_equal '1299001', movie.ids['tmdb'].to_s
          end
        end
        end
      end
    end
  end

  def test_translations_survive_object_pack_as_a_hash
    packed = RealCache.object_pack({ 'translations' => { 'translations' => [{ 'iso_639_1' => 'fr', 'data' => { 'title' => 'Les Fous du Pickleball' } }] } }, 1)

    assert_equal 'Les Fous du Pickleball', packed.dig('translations', 'translations', 0, 'data', 'title')
  end

  def test_movie_keeps_a_blank_imdb_id_out_of_its_ids
    movie = Movie.new({ 'title' => 'Blank', 'release_date' => '2020-01-01',
                        'ids' => { 'imdb' => '', 'tmdb' => '4242' } },
                      app: @environment.application)

    assert_nil movie.ids['imdb']
    assert_equal '4242', movie.ids['tmdb']
  end

  def test_movie_get_falls_back_to_trakt_when_tmdb_does_not_know_the_imdb_id
    ensure_tmdb_stubs

    trakt_payload = {
      'title' => 'English Only',
      'year' => 2023,
      'released' => '2023-06-01',
      'ids' => { 'imdb' => 'tt7654321', 'trakt' => 42 }
    }

    without_cache do
      Tmdb::Movie.stub(:detail, ->(*) { { 'status_code' => 34, 'status_message' => 'not found' } }) do
        TraktAgent.stub(:movie__summary, ->(*) { trakt_payload }) do
          title, movie = Movie.movie_get({ 'imdb' => 'tt7654321' }, app: @environment.application)

          assert_equal 'English Only (2023)', title
          refute_nil movie
        end
      end
    end
  end

  def test_movie_get_discards_empty_trakt_response
    ensure_tmdb_stubs

    # Simulate Trakt returning an object with no meaningful data
    empty_trakt_response = { 'title' => nil, 'ids' => {} }

    without_cache do
      Tmdb::Movie.stub(:detail, ->(*) { nil }) do
        TraktAgent.stub(:movie__summary, ->(*) { empty_trakt_response }) do
          title, movie = Movie.movie_get({ 'imdb' => 'tt1234567' }, app: @environment.application)
          assert_nil movie, "Expected nil movie when Trakt returns empty data"
          assert_equal '', title
        end
      end
    end
  end

  class FakeTmdbSearch
    class << self
      attr_accessor :last, :results
    end

    attr_reader :params

    def initialize(_resource = nil)
      @params = {}
      self.class.last = self
    end

    def query(value)
      @params[:query] = value
      self
    end

    def year(value)
      @params[:year] = value
      self
    end

    def fetch
      self.class.results
    end
  end

  def ensure_tmdb_search_stub
    ensure_tmdb_stubs
    Tmdb.const_set(:Search, FakeTmdbSearch) unless defined?(Tmdb::Search)
    Tmdb::Movie.define_singleton_method(:find) { |_title| [] } unless Tmdb::Movie.respond_to?(:find)
  end

  def test_tmdb_search_filters_by_release_year
    ensure_tmdb_search_stub
    FakeTmdbSearch.results = [{ 'id' => 7, 'title' => 'Influencer' }]
    plain_guard = ->(*) { flunk 'the year-filtered search succeeded, the plain search must not run' }

    Tmdb::Movie.stub(:new, ->(result) { result }) do
      Tmdb::Movie.stub(:find, plain_guard) do
        results = Movie.tmdb_search('Influencer', 2022)

        assert_equal [{ 'id' => 7, 'title' => 'Influencer' }], results
        assert_equal({ query: 'Influencer', year: 2022 }, FakeTmdbSearch.last.params)
      end
    end
  end

  def test_tmdb_search_falls_back_to_the_plain_search_when_the_year_misses
    ensure_tmdb_search_stub
    FakeTmdbSearch.results = []

    Tmdb::Movie.stub(:find, ->(title) { [{ 'id' => 9, 'title' => title }] }) do
      results = Movie.tmdb_search('Influencer', 2022)

      assert_equal [{ 'id' => 9, 'title' => 'Influencer' }], results
    end
  end

  def test_tmdb_search_without_a_year_uses_the_plain_search
    ensure_tmdb_search_stub
    FakeTmdbSearch.last = nil

    Tmdb::Movie.stub(:find, ->(title) { [{ 'id' => 3, 'title' => title }] }) do
      results = Movie.tmdb_search('Influencer')

      assert_equal [{ 'id' => 3, 'title' => 'Influencer' }], results
      assert_nil FakeTmdbSearch.last, 'no year means no filtered search call'
    end
  end


  private

  def ensure_tmdb_stubs
    unless defined?(Tmdb)
      Object.const_set(:Tmdb, Module.new)
    end
    unless defined?(Tmdb::Movie)
      Tmdb.const_set(:Movie, Class.new)
    end
    unless Tmdb::Movie.respond_to?(:detail)
      Tmdb::Movie.define_singleton_method(:detail) { nil }
    end

    unless defined?(TraktAgent)
      Object.const_set(:TraktAgent, Class.new)
    end
    unless TraktAgent.respond_to?(:movie__summary)
      TraktAgent.define_singleton_method(:movie__summary) { nil }
    end
  end

  def error_contexts
    @environment.application.speaker.messages.select { |msg| msg.is_a?(Array) && msg.first == :error }
                 .map { |(_, _, context)| context }
  end

  def measure_elapsed
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  end
end
