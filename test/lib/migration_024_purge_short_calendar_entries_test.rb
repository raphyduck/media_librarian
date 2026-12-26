# frozen_string_literal: true

require 'minitest/autorun'
require 'sequel'
Sequel.extension :migration

MIGRATION_024_PATH = File.expand_path('../../lib/db/migrations/024_purge_short_calendar_entries.rb', __dir__)

class Migration024PurgeShortCalendarEntriesTest < Minitest::Test
  def setup
    @db = Sequel.sqlite
    @db.create_table :calendar_entries do
      primary_key :id
      String :imdb_id
      String :title
      Text :genres
    end
    @db.create_table :local_media do
      primary_key :id
      String :imdb_id
      String :local_path
    end
    @db[:calendar_entries].multi_insert([
      { id: 1, imdb_id: 'tt49058294', title: 'Remain Calm', genres: '["Short","Horror"]' },
      { id: 2, imdb_id: 'tt9999999', title: 'Shorty', genres: '["SHORT "]' },
      { id: 3, imdb_id: 'tt1234', title: 'Alpha', genres: '["Drama"]' },
      { id: 4, imdb_id: 'tt5678', title: 'Broken', genres: 'not json' },
      { id: 5, imdb_id: 'tt0001', title: 'No genres', genres: nil }
    ])
    @db[:local_media].insert(id: 1, imdb_id: 'tt34728938', local_path: '/media/distant.mkv')
  end

  def test_removes_short_films_and_keeps_other_calendar_rows
    apply_migration

    assert_equal [3, 4, 5], @db[:calendar_entries].select_map(:id).sort
  end

  def test_leaves_local_media_untouched
    apply_migration

    assert_equal [['tt34728938', '/media/distant.mkv']], @db[:local_media].select_map(%i[imdb_id local_path])
  end

  def test_does_nothing_without_calendar_table
    @db.drop_table :calendar_entries
    apply_migration

    assert @db.table_exists?(:local_media)
  end

  private

  def apply_migration
    load MIGRATION_024_PATH
    Sequel::Migration.descendants.last.apply(@db, :up)
  end
end
