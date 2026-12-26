# frozen_string_literal: true

require 'json'

# Short films (genre « Short ») are no longer part of the calendar. Rows
# already stored with that genre are removed once; local_media is untouched.
# The test is inlined: this migration must not depend on application classes.
Sequel.migration do
  up do
    break unless table_exists?(:calendar_entries)

    short_ids = self[:calendar_entries].select(:id, :genres).each_with_object([]) do |row, memo|
      genres = begin
        parsed = JSON.parse(row[:genres].to_s)
        parsed.is_a?(Array) ? parsed : []
      rescue JSON::ParserError
        []
      end
      memo << row[:id] if genres.any? { |genre| genre.to_s.strip.downcase == 'short' }
    end

    self[:calendar_entries].where(id: short_ids).delete unless short_ids.empty?
  end

  down do
    # Irreversible: the removed rows are not kept.
  end
end
