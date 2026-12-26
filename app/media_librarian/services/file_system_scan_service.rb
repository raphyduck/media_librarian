# frozen_string_literal: true

require 'set'

require_relative '../../library'
require_relative 'calendar_feed_service'

module MediaLibrarian
  module Services
    class FileSystemScanService < BaseService
      def scan(request)
        root = File.expand_path(request.root_path.to_s)
        unless file_system.directory?(root)
          speaker.speak_up("Root path #{root} not found")
          return []
        end

        folder_type = request.type.empty? ? 'movies' : request.type
        # One sweep at a time: concurrent sweeps used to trade entries over
        # the daemon's bus, and serialized providers behave better too.
        Utils.lock_block('file_system_scan') do
          library = build_library(folder_type, root)
          return persist_media_entries(library, folder_type, root)
        end
        []
      rescue StandardError => e
        speaker.tell_error(e, Utils.arguments_dump(binding))
        []
      end

      private

      # The scan used to reach its files through Library.process_folder, whose
      # identification results funnel through the daemon's shared thread bus
      # before consolidation. That machinery lost entries four distinct ways —
      # cross-scan contamination, a one-second cache TTL racing the
      # deduplication pass, and a consolidation that delivered 4 of 25,000
      # results — and none of it is needed here: identifying each file
      # directly runs the exact same pipeline (identify_title, with all its
      # caches) without a single hand-off.
      def build_library(type, root)
        criteria = (DEFAULT_FILTER_PROCESSFOLDER[type] || {}).merge('regex' => VALID_VIDEO_EXT)
        subject_key = Utils.canonical_media_type(type) == 'show' ? :show : :movie
        video_ext = Regexp.new(VALID_VIDEO_EXT)
        library = {}

        file_system.search_folder(root, criteria).each do |path, _parent|
          next unless path.to_s.match(video_ext)

          title, item = Metadata.identify_title(path, type, 1, FOLDER_HIERARCHY[type] || 0, root)
          next if item.nil?

          entry = library["#{type}#{title}"] ||= { subject_key => item, :title => title, :files => [] }
          entry[:files] << { :name => path }
        end
        library
      end

      def persist_media_entries(library, type, root = nil)
        return [] unless library.is_a?(Hash)

        normalized_type = Utils.canonical_media_type(type)

        existing_calendar_ids = calendar_imdb_ids
        cached_calendar = {}
        cleaned_watchlist = Set.new
        found_paths = Set.new

        root_prefix = root.to_s.empty? ? nil : File.join(File.expand_path(root.to_s), '')
        sampled = 0

        results = library.each_with_object([]) do |(id, entry), memo|
          next if id.is_a?(Symbol)
          next unless entry.is_a?(Hash)

          # Three-entry structural sample per sweep: persistence has now failed
          # silently through three distinct root causes, and each one was only
          # provable by seeing the real shape of what the daemon's bus
          # delivers here.
          if sampled < 3
            sampled += 1
            speaker&.speak_up("Scan entry sample: id=#{id.to_s[0, 50]} keys=#{entry.keys.map(&:to_s).first(12).inspect} show=#{entry[:show].class} movie=#{entry[:movie].class} files=#{Array(entry[:files]).length}", 0)
          end

          # An entry built by the other pipeline carries the wrong subject key
          # (or none): whatever the bus delivered, only entries of this scan's
          # own kind may be persisted, or a leaked one lands id-less under a
          # perfectly valid path.
          subject = normalized_type == 'show' ? entry[:show] : entry[:movie]
          next unless subject

          imdb_id = normalize_imdb_id(extract_imdb_id(subject))
          watchlist_id = imdb_id
          if watchlist_id.empty?
            watchlist_id = normalize_imdb_id(extract_watchlist_id(entry, subject))
            # A title resolved through TMDB or Trakt does not always carry an
            # 'imdb' key, and dropping the id here left the row unable to join
            # calendar_entries: the file showed up in the collection as a bare
            # filename and the calendar never flagged it as downloaded. The
            # fallback chain also yields tmdb ids and slugs, so only a canonical
            # tt-id may stand in.
            imdb_id = watchlist_id if MediaLibrarian::ImdbIdentifier.imdb_identifier?(watchlist_id)
          end
          imdb_id = nil if imdb_id.empty?

          cached_calendar[imdb_id] = ensure_calendar_entry(imdb_id, normalized_type, entry, existing_calendar_ids) if imdb_id && !cached_calendar.key?(imdb_id)

          files_found = false

          Array(entry[:files]).each do |file|
            local_path = file[:name]
            next unless local_path && File.file?(local_path)
            # Concurrent scans share the daemon's result bus, and a shows scan
            # running alongside a movies scan can leak its entries into this
            # one's library hash. Persisting them here typed them with THIS
            # scan's media_type — the very source of the thousands of
            # cross-typed ghost rows — and, worse, retired their legitimate
            # rows through the cross-type cleanup. A scan may only ever write
            # inside its own root.
            next if root_prefix && !File.expand_path(local_path).start_with?(root_prefix)

            files_found = true
            found_paths << local_path
            metadata = {
              media_type: normalized_type,
              imdb_id: imdb_id,
              local_path: local_path,
              created_at: file_created_at(local_path)
            }
            persist(metadata)
            memo << metadata
          end

          remove_from_watchlist(watchlist_id, normalized_type, cleaned_watchlist) if files_found
        end

        cleanup_missing_local_media(normalized_type, root, found_paths)
        results
      end

      # A blank 'imdb' is truthy in Ruby, so it used to satisfy the || chain and
      # shadow the remaining candidates, storing the file with no id at all.
      def extract_imdb_id(subject)
        ids = subject.respond_to?(:ids) ? subject.ids || {} : {}
        ids = ids.is_a?(Hash) ? ids : {}

        [
          ids['imdb'],
          ids[:imdb],
          subject.respond_to?(:imdb_id) ? subject.imdb_id : nil
        ].map { |value| value.to_s.strip }.find { |value| !value.empty? }.to_s
      end

      def extract_watchlist_id(entry, subject)
        metadata = entry[:metadata] || entry['metadata']
        metadata = metadata.is_a?(Hash) ? metadata : {}
        ids = metadata[:ids] || metadata['ids'] || {}
        ids = ids.is_a?(Hash) ? ids : {}

        [
          entry[:external_id],
          entry['external_id'],
          metadata[:imdb_id],
          metadata['imdb_id'],
          metadata[:external_id],
          metadata['external_id'],
          ids[:imdb],
          ids['imdb'],
          subject.respond_to?(:imdb_id) ? subject.imdb_id : nil,
          subject.respond_to?(:external_id) ? subject.external_id : nil,
          (subject.respond_to?(:ids) && subject.ids.is_a?(Hash)) ? subject.ids[:imdb] : nil,
          (subject.respond_to?(:ids) && subject.ids.is_a?(Hash)) ? subject.ids['imdb'] : nil
        ].compact.map(&:to_s).map(&:strip).find { |value| !value.empty? }.to_s
      end

      def normalize_imdb_id(value)
        value.to_s.strip.downcase
      end

      def ensure_calendar_entry(imdb_id, media_type, entry, existing_ids)
        existing_title = existing_ids[imdb_id]
        return if existing_title && !existing_title.match?(/\Att\d+\z/i)
        return unless calendar_table?

        seed = calendar_seed(imdb_id, media_type, entry)
        enriched = CalendarFeedService.enrich_entries([seed], app: app, speaker: speaker, db: app&.db)&.first || seed
        return nil if CalendarEntriesRepository.short_film?(enriched[:genres])

        upsert_calendar_entry(enriched)
        existing_ids[imdb_id] = enriched[:title].to_s
        enriched
      rescue StandardError => e
        speaker.tell_error(e, 'File system scan calendar persistence failed') if speaker
        nil
      end

      def calendar_seed(imdb_id, media_type, entry)
        subject = entry[:movie] || entry[:show]
        title = seed_title(subject, entry)
        release_date = seed_release_date(subject, entry)

        {
          source: 'local',
          external_id: imdb_id,
          imdb_id: imdb_id,
          title: title.empty? ? imdb_id : title,
          media_type: media_type,
          release_date: release_date,
          ids: { 'imdb' => imdb_id }
        }
      end

      # Movie and TvSeries both expose their resolved title as #name; neither
      # responds to #title, so seeding from #title alone always fell through and
      # every locally scanned title entered the calendar named after its imdb id,
      # waiting on an OMDb round-trip that may never succeed. Both carry the
      # release year in the name ("Enola Holmes 3 (2026)"), which the calendar
      # keeps out of its titles.
      def seed_title(subject, entry)
        candidates = [
          (subject.name if subject.respond_to?(:name)),
          (subject.title if subject.respond_to?(:title)),
          entry[:title],
          entry['title'],
          entry[:name],
          entry['name']
        ]

        candidates.filter_map { |value| strip_year_suffix(value) }.first.to_s
      end

      def strip_year_suffix(value)
        title = value.to_s.strip.sub(/\s*\(\d{4}\)\z/, '').strip
        title.empty? ? nil : title
      end

      def seed_release_date(subject, entry)
        candidates = [
          (subject.release_date if subject.respond_to?(:release_date)),
          (subject.first_aired if subject.respond_to?(:first_aired)),
          entry[:release_date],
          entry['release_date']
        ]

        candidates.find { |value| !value.nil? && value.to_s.strip != '' }
      end

      def upsert_calendar_entry(entry)
        return unless entry && app&.db

        app.db.insert_row(:calendar_entries, entry, 1)
      end

      def calendar_table?
        app&.db&.respond_to?(:table_exists?) && app.db.table_exists?(:calendar_entries)
      end

      def calendar_imdb_ids
        return {} unless calendar_table?

        rows = app.db.get_rows(:calendar_entries)
        rows.each_with_object({}) do |row, memo|
          imdb_id = (row[:imdb_id] || row['imdb_id']).to_s.strip.downcase
          next if imdb_id.empty?

          memo[imdb_id] = (row[:title] || row['title']).to_s
        end
      rescue StandardError
        {}
      end

      def persist(metadata)
        existing = existing_local_media(metadata)
        if existing && same_local_media?(existing, metadata)
          log_scan("Scan skip: #{metadata[:imdb_id]} #{metadata[:local_path]} created_at=#{existing[:created_at]}")
          return
        end

        if existing
          # An id, once acquired, may only be replaced by another id: a pass
          # where the provider lookup failed transiently (rate limiting during
          # a full sweep, most often) still identifies the file but carries no
          # id, and writing that absence over the stored id erased knowledge a
          # later pass had to re-earn.
          existing_imdb = (existing[:imdb_id] || existing['imdb_id']).to_s
          metadata = metadata.merge(imdb_id: existing_imdb) if metadata[:imdb_id].to_s.empty? && !existing_imdb.empty?
          log_scan("Scan update: #{metadata[:imdb_id]} #{metadata[:local_path]} created_at=#{existing[:created_at]} -> #{metadata[:created_at]}")
          # Updating the known row rather than replacing it keeps the sibling
          # files of the same title in place; a replace used to evict them.
          app.db.update_rows('local_media', metadata, { id: existing[:id] })
        else
          log_scan("Scan insert: #{metadata[:imdb_id]} #{metadata[:local_path]} created_at=#{metadata[:created_at]}")
          app.db.insert_row('local_media', metadata, 1)
        end
        remove_cross_type_rows(metadata)
      end

      # One file is one work: a path identified as a movie cannot also stand as
      # a show (or the reverse). Historical scans of the movie tree under
      # type=shows left thousands of such ghost rows, which the collection then
      # rendered as phantom series; each pass now retires the opposite-type row
      # for every path it identifies, so the pollution heals and cannot return.
      def remove_cross_type_rows(metadata)
        app.db.delete_rows(:local_media,
                           { local_path: metadata[:local_path] },
                           { 'media_type !=' => metadata[:media_type] })
      end

      def file_created_at(path)
        stat = File.stat(path)
        return stat.birthtime if stat.respond_to?(:birthtime) && stat.birthtime

        stat.mtime
      end

      # The file path identifies a local_media row: a title owns as many rows as
      # it has files on disk (movie parts and qualities, every episode of a
      # show). Looking the row up by imdb id instead used to fold all of them
      # onto a single record.
      def existing_local_media(metadata)
        return unless app&.db
        return if metadata[:media_type].to_s.empty?

        local_path = metadata[:local_path].to_s
        return if local_path.empty?

        app.db.get_rows(:local_media, { media_type: metadata[:media_type], local_path: local_path }).first
      end

      def same_local_media?(existing, metadata)
        existing[:local_path].to_s == metadata[:local_path].to_s &&
          existing[:imdb_id].to_s == metadata[:imdb_id].to_s &&
          normalize_timestamp(existing[:created_at]) == normalize_timestamp(metadata[:created_at])
      end

      def normalize_timestamp(value)
        return '' if value.nil?
        return value.iso8601 if value.respond_to?(:iso8601)

        value.to_s
      end

      def log_scan(message)
        speaker&.speak_up(message, 0) if Env.debug?
      end

      def remove_from_watchlist(imdb_id, type, cleaned_watchlist)
        normalized_type = normalize_watchlist_type(type)
        if imdb_id.empty? || normalized_type.empty?
          speaker&.speak_up("File system scan watchlist skip: imdb_id='#{imdb_id}', type='#{type}'", 0) if Env.debug?
          return
        end
        return if cleaned_watchlist.include?(imdb_id)
        return unless watchlist_table?

        conditions = { imdb_id: imdb_id, type: normalized_type }
        app.db.delete_rows(:watchlist, conditions)
        cleaned_watchlist << imdb_id
      rescue StandardError => e
        speaker.tell_error(e, 'File system scan watchlist cleanup failed') if speaker
      end

      def normalize_watchlist_type(type)
        normalized = type.to_s.strip.downcase
        return 'movies' if normalized.start_with?('movie')
        return 'shows' if normalized.start_with?('show') || normalized.start_with?('tv') || normalized.start_with?('series')

        normalized
      end

      def watchlist_table?
        app&.db&.respond_to?(:table_exists?) && app.db.table_exists?(:watchlist)
      end

      # A scan pass is not an inventory of the disk: a title whose provider
      # lookup failed transiently never enters found_paths, and over a
      # multi-hour library pass a few percent always do. Deleting on that
      # signal silently shed hundreds of correctly matched rows per pass, so
      # only a file actually gone from disk may take its row with it.
      def cleanup_missing_local_media(media_type, root, found_paths)
        return unless app&.db

        root = root.to_s
        rows = app.db.get_rows(:local_media, { media_type: media_type })
        rows.each do |row|
          local_path = row[:local_path] || row['local_path']
          next if local_path.to_s.empty?
          next if !root.empty? && !local_path.start_with?(root)
          next if found_paths.include?(local_path)
          next if File.exist?(local_path)

          app.db.delete_rows(:local_media, { media_type: media_type, local_path: local_path })
        end
      end
    end
  end
end
