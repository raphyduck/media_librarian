require 'uri'
class TorrentSearch
  include MediaLibrarian::AppContainerSupport

  def self.check_status(identifier, timeout = 10, download = nil)
    download = app.db.get_rows('torrents', {:status => 3, :identifiers => identifier}).first if download.nil?
    return if download.nil?
    progress, state = 0, ''
    app.speaker.speak_up("Checking status of download #{download[:name]} (tid #{download[:torrent_id]})") if Env.debug?
    progress = -1 if download[:torrent_id].to_s == ''
    if progress >= 0
      status = app.t_client.get_torrent_status(download[:torrent_id], ['name', 'progress', 'state'])
      progress = status['progress'].to_i rescue -1
      state = status.empty? ? 'none' : status['state'].to_s rescue ''
    end
    app.speaker.speak_up("Progress for #{download[:name]} is #{progress}, state is #{state}, expires in #{(Time.parse(download[:updated_at]) + 30.days - Time.now).to_i / 3600 / 24} days") if Env.debug?
    # Paused/Queued/Error rows are never refreshed (a refreshed row would never
    # expire and keeps blocking new candidates of the same media): they age from
    # created_at, and are removed once past the timeout, without deleting data.
    paused_like = !['Downloading', 'none', ''].include?(state)
    if paused_like && progress < 100 && download[:created_at] && Time.parse(download[:created_at].to_s) < Time.now - timeout.to_i.days
      app.speaker.speak_up("Download #{download[:name]} (tid '#{download[:torrent_id]}') is #{state} since #{download[:created_at]}, removing it from download entries")
      app.t_client.delete_torrent(download[:name], download[:torrent_id], 0)
      return
    end
    return if progress < 100 && (Time.parse(download[:updated_at]) >= Time.now - timeout.to_i.days && state != 'none' || paused_like)
    if progress >= 100
      app.db.update_rows('torrents', {:status => 4}, {:name => download[:name]})
    elsif Time.parse(download[:updated_at]) < Time.now - timeout.to_i.days
      app.speaker.speak_up("Download #{download[:name]} (tid '#{download[:torrent_id]}') has failed, removing it from download entries")
      app.t_client.delete_torrent(download[:name], download[:torrent_id], progress >= 0 ? 1 : 0)
    elsif state == 'none'
      app.speaker.speak_up("Download #{identifier} no longer exists, removing it from download entries")
      app.t_client.delete_torrent(download[:name], '', 1)
    end
  rescue => e
    app.speaker.tell_error(e, Utils.arguments_dump(binding))
  end

  def self.check_all_download(timeout: 10)
    promote_ready_downloads
    app.db.get_rows('torrents', {:status => 3}).each do |d|
      check_status(d[:identifiers], timeout, d)
    end
  end

  # Torrents held on a timeframe (status 1) are otherwise only re-evaluated when
  # their exact release is re-found during a fresh search. A release whose source
  # tracker is no longer queried (or that aged out of the feed) would therefore
  # wait forever even once its timeframe elapsed.
  #
  # For each media, promote a single best release (smallest timeframe, then
  # largest size) to the download queue (status 2) once its timeframe has
  # expired, and drop that media's other still-pending rows so only one torrent
  # per film is ever grabbed. Media that already have an active/queued/completed
  # download are left alone; failed rows (status 6) are NOT considered active,
  # so a fresh pending release can replace them. Rows stale for more than
  # max_age_days are left for the existing pruning (Cache.torrent_get) to remove.
  # While the preferred release still waits, the other releases whose own
  # timeframe already expired are dropped as well.
  def self.promote_ready_downloads(max_age_days: 180)
    now = Time.now
    oldest = now - (max_age_days * 86_400)
    all_rows = app.db.get_rows('torrents', {}) || []
    active_ids = all_rows.select { |r| r[:status].to_i >= 2 && r[:status].to_i != Cache::TORRENT_FAILED_STATUS }
                          .map { |r| r[:identifier].to_s }.uniq
    all_rows.select { |r| r[:status].to_i.between?(0, 1) }
            .group_by { |r| r[:identifier].to_s }
            .each do |identifier, group|
      next if identifier.empty?
      # A media already queued/downloading/completed (but not failed, which can
      # be replaced by a fresh release), or already present in the local library,
      # must not keep pending torrents around: they would either linger forever
      # or trigger a redundant duplicate download later.
      if active_ids.include?(identifier) || media_in_library?(identifier)
        group.each do |r|
          app.speaker.speak_up("Removing pending torrent '#{r[:name]}': media already downloaded", 0)
          app.db.delete_rows('torrents', {:name => r[:name]})
        end
        next
      end
      ranked = group.map do |r|
        ta = Cache.object_unpack(r[:tattributes]) rescue nil
        next nil unless ta.is_a?(Hash)
        wu = (waiting_time_set(ta) rescue nil)
        next nil if wu.nil?
        { :row => r, :wu => wu,
          :total_tf => ta[:timeframe_quality].to_i + ta[:timeframe_tracker].to_i + ta[:timeframe_size].to_i,
          :size => ta[:size].to_f }
      end.compact
      next if ranked.empty?
      best = ranked.min_by { |c| [c[:total_tf], -c[:size]] }
      # While the preferred release still waits, drop the other releases whose own
      # timeframe already expired: they can never be chosen for this media.
      if best[:wu] > now
        ranked.each do |candidate|
          next if candidate[:row][:name].to_s == best[:row][:name].to_s
          next if candidate[:wu] > now
          app.speaker.speak_up("Removing expired pending torrent '#{candidate[:row][:name]}' superseded by '#{best[:row][:name]}'", 0)
          app.db.delete_rows('torrents', {:name => candidate[:row][:name]})
        end
        next
      end
      # Only act on the media's preferred release; if it is long stale we leave it to pruning.
      next if best[:wu] < oldest
      app.speaker.speak_up("Timeframe expired for '#{best[:row][:name]}', promoting it to the download queue", 0)
      app.db.update_rows('torrents', {:status => 2, :waiting_until => best[:wu].to_s}, {:name => best[:row][:name]})
      group.each do |r|
        next if r[:name].to_s == best[:row][:name].to_s
        app.speaker.speak_up("Removing pending torrent '#{r[:name]}' superseded by '#{best[:row][:name]}'", 0) if Env.debug?
        app.db.delete_rows('torrents', {:name => r[:name]})
      end
    end
  rescue => e
    app.speaker.tell_error(e, Utils.arguments_dump(binding))
  end

  def self.download_now?(waiting_until)
    if Time.parse(waiting_until.to_s) > Time.now
      1
    else
      2
    end
  end

  def self.filter_results(results, condition_name, required_value, &condition)
    results.select! do |t|
      if Env.debug? && !condition.call(t)
        app.speaker.speak_up "Torrent '#{t[:name]}'[#{condition_name}] do not match requirements (required #{required_value}), removing from list"
      end
      condition.call(t)
    end
  end

  def self.get_results(sources:, keyword:, limit: 50, category:, qualities: {}, filter_dead: 1, url: nil, sort_by: [:tracker, :seeders], filter_out: [], strict: 0, download_criteria: {}, post_actions: {}, search_category: nil)
    request = MediaLibrarian::Services::TrackerSearchRequest.new(
      sources: sources,
      keyword: keyword,
      limit: limit,
      category: category,
      qualities: qualities,
      filter_dead: filter_dead,
      url: url,
      sort_by: sort_by,
      filter_out: filter_out,
      strict: strict,
      download_criteria: download_criteria,
      post_actions: post_actions,
      search_category: search_category
    )
    tracker_query_service.get_results(request)
  end

  def self.get_site_keywords(type, category = '')
    tracker_query_service.get_site_keywords(type, category)
  end

  def self.get_torrent_file(did, url, destination_folder = app.temp_dir, tracker: nil)
    tracker_query_service.get_torrent_file(did, url, destination_folder, tracker: tracker)
  end

  def self.get_trackers(sources)
    tracker_query_service.get_trackers(sources)
  end

  def self.get_tracker_config(tracker, app: self.app)
    app.trackers[tracker].config
  rescue
    {}
  end

  def self.launch_search(tracker, search_category, keyword)
    tracker_query_service.launch_search(tracker, search_category, keyword)
  end

  def self.parse_tracker_sources(sources)
    tracker_query_service.parse_tracker_sources(sources)
  end

  def self.parse_tracker_timeframes(sources, timeframe_trackers = {}, tck = '')
    tracker_query_service.parse_tracker_timeframes(sources, timeframe_trackers, tck)
  end

  def self.processing_result(results, sources, limit, f, qualities, no_prompt, download_criteria, no_waiting = 0, grab_all = 0, search_category = nil)
    app.speaker.speak_up "TorrentSearch.processing_result(results, sources, #{limit}, #{f.select { |k, _| ![:files].include?(k) }}, '#{qualities}', #{no_prompt}, '#{download_criteria}', #{no_waiting})" if Env.debug?
    f_type, extra_files = f[:f_type] || '', []
    if results.nil?
      processed_search_keyword = BusVariable.new('processed_search_keyword', Vash)
      results, ks = {}, {}
      ks[f_type] = (ks[f_type] || []) + search_keywords_for(f[:titles] || [f[:full_name]], f[:type])
      if f[:type] == 'shows' && f[:f_type] == 'episode'
        ks['season'] = [{:s => Metadata.detect_real_title(TvSeries.ep_name_to_season(f[:full_name]), f[:type], 1, 0), :extra_files => f[:existing_season_eps]},
                        {:s => Metadata.detect_real_title(TvSeries.ep_name_to_season(f[:full_name]), f[:type], 1, 1), :extra_files => f[:existing_season_eps]}]
      end
      (['series', 'season'] + ks.keys).uniq.each do |ft|
        next unless ks[ft]
        expect_main_file = f[:type] == 'movies' || (f[:type] == 'shows' && ft == 'episode') ? 1 : 0
        ks[ft].uniq.each do |k|
          skip = false
          Utils.lock_block("#{__method__}_keywording") {
            skip = processed_search_keyword[k].to_i > 0
            processed_search_keyword[k, 600] = 1
          }
          next if skip
          f_type = ft
          app.speaker.speak_up("Looking for keyword '#{k[:s]}', type '#{f[:type]}', subtype '#{f_type}'", 0)
          extra_files = k[:extra_files] || []
          dc = download_criteria.deep_dup
          dc[:destination][f[:type].to_sym].gsub!(/[^\/]*{{ episode_season }}[^\/]*/, '') if dc && dc[:destination] if f[:type] == 'shows' && f[:f_type] == 'episode' && f_type == 'season'
          results += get_results(
              sources: sources,
              keyword: k[:s].clone,
              limit: limit,
              category: f[:type],
              qualities: qualities,
              filter_dead: 2,
              strict: no_prompt,
              download_criteria: dc,
              post_actions: f.select { |key, _| ![:full_name, :identifier, :identifiers, :type, :name, :existing_season_eps].include?(key) }.deep_dup + {:expect_main_file => expect_main_file},
              search_category: search_category
          )
        end
        break unless results.empty? #&& Cache.torrent_get(f[:identifier], f_type).empty?
      end
    end
    subset = Metadata.media_get(results, f[:identifiers], f_type).map { |_, t| t }
    subset.map! do |t|
      attrs = t.select { |k, _| ![:full_name, :identifier, :identifiers, :type, :name, :existing_season_eps, :files].include?(k) }.deep_dup
      t[:files] = [] if t[:files].nil?
      t[:files] += extra_files
      t[:files].map { |ff| ff.merge(attrs) }
    end
    subset.flatten!
    subset.map! { |t| t[:files].select! { |ll| ll[:type].to_s != 'torrent' } if t[:files]; t[:files].uniq! if t[:files]; t }
    existing_torrents = []
    Cache.torrent_get(f[:identifier], f_type).each do |d|
      subset.select! { |tt| tt[:name] != d[:name] }
      subset << d if d[:download_now].to_i >= 0
      existing_torrents << d if d[:download_now].to_i >= 3
    end
    ef, qualities['min_quality'] = Quality.qualities_set_minimum(f, qualities['min_quality'], (f[:season_incomplete] || {})[f[:episode_season].to_i])
    qualities['strict'] = qualities['strict'].to_i > 0 || ef != '' ? 1 : 0
    filtered = Quality.sort_media_files(subset, qualities, f[:language], f[:type])
    subset = filtered unless no_prompt.to_i == 0 && filtered.empty?
    if subset.empty?
      app.speaker.speak_up("No torrent found for #{f[:full_name]}!", 0) if Env.debug?
      return
    end
    i = 1
    subset.each do |torrent|
      break unless (grab_all.to_i > 0 && i < 6) || no_prompt.to_i == 0 || i == 1
      if no_prompt.to_i == 0 || Env.debug?
        app.speaker.speak_up("Showing result for '#{f[:name]}' (#{subset.length} results)", 0)
        app.speaker.speak_up(LINE_SEPARATOR)
        app.speaker.speak_up("Index: #{i}") if no_prompt.to_i == 0
        torrent.select { |k, _| [:name, :size, :seeders, :leechers, :added, :link, :tracker, :in_db].include?(k) }.each do |k, v|
          val = case k
                when :size
                  "#{(v.to_f / 1024 / 1024 / 1024).round(2)} GB"
                when :link
                  # URI.escape was removed in Ruby 3; use URI.encode_www_form_component instead.
                  URI.encode_www_form_component(v.to_s)
                else
                  v
                end
          app.speaker.speak_up "#{k.to_s.titleize}: #{val}"
        end
      end
      download_id = app.speaker.ask_if_needed('Enter the index of the torrent you want to download, or just hit Enter if you do not want to download anything: ', no_prompt, i).to_i
      i += 1
      next unless subset[download_id.to_i - 1]
      Utils.lock_block(__method__.to_s) {
        next if subset[download_id.to_i - 1][:in_db].to_i > 0 && subset[download_id.to_i - 1][:download_now].to_i > 2
        torrent_download(subset[download_id.to_i - 1], no_prompt, no_waiting, existing_torrents.select { |t| t[:in_db].to_i > 0 }.map { |t| t[:name] }, f[:type])
      }
    end
  rescue => e
    app.speaker.tell_error(e, Utils.arguments_dump(binding))
  end

  # Trackers match release names literally, and most releases strip accents
  # ('Chasse.Gardee.2023' never matches a 'Chasse Gardée' query), so each
  # accented title is also searched ASCII-folded. Result attribution stays
  # correct: Metadata.match_titles already compares through
  # StringUtils.clean_search/accents_clear.
  def self.search_keywords_for(titles, type)
    titles.each_with_object([]) do |fn, keywords|
      title = Metadata.detect_real_title(fn, type, 0, 0)
      keywords << {:s => title}
      folded = StringUtils.accents_clear(title).tr('’‘', "''")
      keywords << {:s => folded} if folded != title
    end
  end

  def self.processing_results(filter:, sources: {}, results: nil, existing_files: {}, no_prompt: 0, qualities: {}, limit: 50, download_criteria: {}, no_waiting: 0, grab_all: 0, search_category: nil)
    filter = filter.map { |_, a| a }.flatten if filter.is_a?(Hash)
    filter = [] if filter.nil?
    filter.select! do |f|
      add = f[:full_name].to_s != '' && f[:identifier].to_s != ''
      add = !Cache.torrent_deja_vu?(f[:identifier], qualities, f[:f_type], f[:language], f[:type]) if add
      add
    end
    if !results.nil? && !results.empty?
      results.each do |i, ts|
        next if i.is_a?(Symbol)
        propers = ts[:files].select do |t|
          _, p = Quality.identify_proper(t[:name])
          p.to_i > 0
        end
        app.speaker.speak_up "Releases for '#{ts[:name]} (id '#{i}) have #{propers.count} proper torrent" if Env.debug?
        if propers.count > 0 && filter.select { |f| f[:series_name] == ts[:series_name] }.empty?
          app.speaker.speak_up "Will add torrents for '#{ts[:name]}' (id '#{i}') because of proper" if Env.debug?
          ts[:files] = if existing_files[ts[:identifier]] && existing_files[ts[:identifier]][:files].is_a?(Array)
                         existing_files[ts[:identifier]][:files]
                       else
                         []
                       end
          filter << ts
        end
      end
    end
    filter.each do |f|
      break if Library.break_processing(no_prompt)
      next if Library.skip_loop_item("Do you want to look for #{f[:type]} #{f[:full_name]} #{'(released on ' + f[:release_date].strftime('%A, %B %d, %Y') + ')' if f[:release_date]}? (y/n)", no_prompt) > 0
      Librarian.route_cmd(
          ['TorrentSearch', 'processing_result', results, sources, limit, f, qualities.deep_dup, no_prompt, download_criteria, no_waiting, grab_all, search_category],
          1,
          "#{Thread.current[:object]}torrent",
          4
      )
    end
  end

  def self.search_from_torrents(torrent_sources:, filter_sources:, category:, destination: {}, no_prompt: 0, qualities: {}, download_criteria: {}, search_category: nil, no_waiting: 0, grab_all: 0)
    search_list, existing_files = {}, {}
    filter_sources.each do |t, s|
      unless %w[search local_files trakt lists watchlist download_list].include?(t.to_s)
        app.speaker.speak_up "Unknown filter source '#{t}', skipping"
        next
      end

      slist, elist = Library.process_filter_sources(source_type: t, source: s, category: category, no_prompt: no_prompt, destination: destination, qualities: qualities)
      search_list.merge!(slist)
      existing_files.merge!(elist)
    end
    app.speaker.speak_up "Empty searchlist" if search_list.empty?
    app.speaker.speak_up "No trackers source configured!" if (torrent_sources['trackers'].nil? || torrent_sources['trackers'].empty?)
    return if search_list.empty? || torrent_sources['trackers'].nil? || torrent_sources['trackers'].empty?
    results = case torrent_sources['type'].to_s
              when 'sub'
                get_results(
                    sources: torrent_sources['trackers'],
                    keyword: '',
                    limit: 0,
                    category: category,
                    qualities: qualities,
                    strict: no_prompt,
                    download_criteria: download_criteria,
                    search_category: search_category
                )
              else
                nil
              end
    processing_results(
        sources: torrent_sources['trackers'],
        filter: search_list,
        results: results,
        existing_files: existing_files,
        no_prompt: no_prompt,
        qualities: qualities,
        limit: 0,
        download_criteria: download_criteria,
        no_waiting: no_waiting,
        grab_all: grab_all,
        search_category: search_category
    )
  end

  def self.torrent_download(torrent, no_prompt = 0, no_waiting = 0, remove_others = [], category = '')
    waiting_until = waiting_time_set(torrent)
    torrent[:category] = category
    if no_waiting.to_i == 0 && download_now?(waiting_until).to_i == 1 && no_prompt.to_i > 0
      app.speaker.speak_up("Setting timeframe for '#{torrent[:name]}' on #{torrent[:tracker]} to #{waiting_until}", 0) if torrent[:in_db].to_i == 0
      torrent[:download_now] = 1
    else
      app.speaker.speak_up("Adding torrent #{torrent[:name]} on #{torrent[:tracker]} to the torrents to download")
      torrent[:download_now] = 2
    end
    attributes = {
        :identifier => torrent[:identifier],
        :tattributes => Cache.object_pack(torrent.select { |k, _| ![:identifier, :identifiers, :name, :download_now].include?(k) }),
        :waiting_until => waiting_until,
        :status => torrent[:download_now]
    }
    attributes[:identifiers] = torrent[:identifiers] unless torrent[:identifiers].nil?
    selector = {:name => torrent[:name]}
    existing = app.db.get_rows('torrents', selector).first
    # A previously failed row (expired tracker link) is being replaced by a
    # fresh release; reset its attempt counter so the new release gets the full
    # retry budget instead of failing again on the first attempt.
    if existing && existing[:status].to_i == Cache::TORRENT_FAILED_STATUS
      attributes[:download_attempts] = 0
    end
    # Never demote a torrent already handed to the download client (added /
    # downloading = 3, completed = 4) back to a pending status: re-queuing the
    # same name (e.g. a repeated import) must not reset the row and trigger a
    # redundant, doomed re-add to the client.
    if existing && [3, 4].include?(existing[:status].to_i)
      app.speaker.speak_up("Torrent '#{torrent[:name]}' is already active (status #{existing[:status]}), leaving it untouched", 0) if Env.debug?
      return
    end
    if torrent[:in_db] || existing
      app.db.update_rows('torrents', attributes, selector)
    else
      app.db.insert_row('torrents', attributes.merge(:name => torrent[:name]))
    end
    if torrent[:download_now] == 2
      # Once a release is committed to download, its still-pending siblings for
      # the same media (status < 2: freshly-seen or waiting on a timeframe) are
      # moot and must not linger in the DB — otherwise obsolete waiting rows
      # accumulate forever and may later be grabbed as redundant duplicates.
      if torrent[:identifier].to_s != ''
        app.db.get_rows('torrents', {:identifier => torrent[:identifier]}).each do |sib|
          next if sib[:name].to_s == torrent[:name].to_s || sib[:status].to_i >= 2
          app.speaker.speak_up "Removing pending torrent '#{sib[:name]}' superseded by '#{torrent[:name]}'" if Env.debug?
          app.db.delete_rows('torrents', {:name => sib[:name]})
        end
      end
      remove_others.each do |tname|
        t = app.db.get_rows('torrents', {:name => tname}).first
        next if t.nil? || t[:status].to_i > 3
        app.speaker.speak_up "Will remove torrent '#{tname}' with same identifier than torrent '#{torrent[:name]}' (tid '#{t[:torrent_id]}')" if Env.debug?
        app.t_client.delete_torrent(tname, t[:torrent_id], 0, 1)
      end
    end
  rescue => e
    app.speaker.tell_error(e, Utils.arguments_dump(binding, 2))
  end

  # Movie identifiers embed the exact calendar title and year
  # ("movie<Title> (<year>)<year>"), so a media that was obtained outside the
  # torrents table (manual import, other tool) is detected by resolving that
  # title/year through calendar_entries to an imdb id present in local_media.
  def self.media_in_library?(identifier)
    m = identifier.to_s.match(/\Amovie(.+) \((\d{4})\)\2\z/)
    return false unless m
    title, year = m[1], m[2].to_i
    rows = app.db.get_rows('calendar_entries', {}, { 'title like' => title }) || []
    rows.any? do |c|
      next false unless c[:title].to_s.casecmp?(title)
      calendar_year = c[:release_date].to_s[0, 4].to_i
      next false unless calendar_year.zero? || (calendar_year - year).abs <= 1
      imdb_id = c[:imdb_id].to_s.strip
      next false if imdb_id.empty?
      !(app.db.get_rows(:local_media, { imdb_id: imdb_id }) || []).empty?
    end
  rescue => e
    app.speaker.tell_error(e, Utils.arguments_dump(binding))
    false
  end

  def self.waiting_time_set(torrent)
    (Time.parse(torrent[:added].to_s) rescue Time.now) + torrent[:timeframe_quality].to_i + torrent[:timeframe_tracker].to_i + torrent[:timeframe_size].to_i
  end

  def self.tracker_query_service
    MediaLibrarian::Services::TrackerQueryService.new(app: app)
  end

end
