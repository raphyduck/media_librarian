require 'json'
require 'open3'
require 'tmpdir'
require 'timeout'
require 'shellwords'
require_relative 'mergerfs_io'

class VideoUtils
  MKVMERGE_ENV = { 'LC_ALL' => 'C.UTF-8', 'LANG' => 'C.UTF-8' }.freeze

  def self.convert_videos(path, dest_file, input_format, output_format)
    MediaLibrarian.app.speaker.speak_up(Utils.arguments_dump(binding)) if Env.debug?
    destination = dest_file.gsub(/(.*)\.[\w\d]{1,4}/, '\1' + ".#{output_format}")
    skipping = 0
    if output_format == 'mkv' && ['m2ts', 'ts'].include?(input_format)
      mkv_mux = MkvMux.new path, destination
      mkv_mux.prepare
      mkv_mux.merge!(1)
    elsif output_format == 'mkv' && input_format == 'iso'
      cd = MediaLibrarian.app.temp_dir + '/' + File.basename(dest_file)
      FileUtils.mkdir_p(cd) unless File.exist?(cd)
      makemkv = MakeMkv.new(path, cd)
      makemkv.iso_to_mkv!
      FileUtils.mv(Dir["#{cd}/*.mkv"].sort_by { |f| -File.size(f) }.first, dest_file) #We will use the biggest file. This assumes the ISO is only holding 1 file of interest. But how to discern otherwise?
      FileUtils.rm(Dir["#{cd}/*.mkv"]) rescue nil
      FileUtils.rmdir(cd) if File.exist?(cd) rescue nil
    else
      skipping = 1
    end
    skipping
  end

  # Sets the default audio track for an MKV file based on the target language.
  # @param path [String] Path to the MKV file
  # @param target_lang [String, nil] Target language code for the default audio track
  # @param wait_for_space [Boolean] If true, wait for disk space to become available; if false, return error immediately
  # @return [Boolean] true if successful, false otherwise
  def self.set_default_original_audio!(path:, target_lang: nil, wait_for_space: false)
    return MediaLibrarian.app.speaker.speak_up("Would set default original audio for #{path}") if Env.pretend?

    Utils.lock_block("set_default_original_audio_#{path}") do
      return false unless File.extname(path).downcase == '.mkv'
      return false unless command_available?('mkvmerge')
      return false unless File.exist?(path)

      file_size = File.size(path)
      temp_dir = MediaLibrarian.app.temp_dir
      source_dir = File.dirname(path)

      track_map = mkv_audio_track_map(path)
      return false if track_map.nil?
      if track_map.empty?
        MediaLibrarian.app.speaker.speak_up("No audio track found in #{path}, cannot set default original audio.")
        return false
      end
      original_target_lang = target_lang
      target_lang = Languages.get_code(target_lang.to_s.split('-').first)
      if target_lang.to_s == ''
        MediaLibrarian.app.speaker.speak_up("Unknown original language '#{original_target_lang}' for #{path}, cannot set default original audio.")
        return false
      end
      if Env.debug?
        track_langs = track_map.map { |track| track[:lang].to_s.strip.downcase }.reject(&:empty?)
        MediaLibrarian.app.speaker.speak_up("Audio tracks for #{path}: #{track_langs.join(', ')}", 0)
      end
      default_tracks = track_map.select { |track| %w[yes true 1].include?(track[:default].to_s.downcase) }
      default_track = default_tracks.size == 1 ? default_tracks.first : nil
      default_lang = default_track ? Languages.get_code(default_track[:lang].to_s.split('-').first) : nil
      if default_track && default_lang == target_lang
        MediaLibrarian.app.speaker.speak_up("Default audio track #{default_track[:id]} already set to #{target_lang} for #{path}.")
        return true
      end

      # If no tracks are explicitly marked as default and the first track is already in the target language,
      # no remux is needed - the player will use the first track as default anyway.
      # Check this BEFORE waiting for disk space to avoid unnecessary delays.
      if default_tracks.empty?
        first_lang = Languages.get_code(track_map.first[:lang].to_s.split('-').first)
        if first_lang == target_lang
          MediaLibrarian.app.speaker.speak_up("No default audio track set, but first track is already #{target_lang} for #{path}. No action needed.") if Env.debug?
          return true
        end
      end

      # Check available disk space before proceeding
      # process_mkv creates: 2 copies in temp_dir (input + output), 1 copy in source_dir (processing file)
      # Adding 20% safety margin
      space_check_result = check_space_for_operation(
        file_size: file_size,
        temp_dir: temp_dir,
        source_dir: source_dir,
        wait_for_space: wait_for_space
      )
      unless space_check_result[:success]
        MediaLibrarian.app.speaker.speak_up(space_check_result[:message])
        return false
      end

      valid_audio = lambda do |audio|
        return false unless audio
        lang = audio[:lang].to_s.strip.downcase
        return false if lang == '' || %w[und undefined].include?(lang)
        title = audio[:name].to_s
        return false if title.downcase.include?('commentary')
        commentary = audio[:commentary].to_s.downcase
        !%w[yes true 1].include?(commentary)
      end
      selected_track_index = nil
      track_map.each do |audio|
        next unless valid_audio.call(audio)
        lang = audio[:lang].to_s.strip.downcase

        track_lang = Languages.get_code(lang.split('-').first)
        next if track_lang.to_s == ''
        if track_lang == target_lang
          selected_track_index = audio[:audio_index]
          break
        end
      end

      unless selected_track_index
        track_langs = track_map.map { |track| l = track[:lang].to_s.strip.downcase; l == '' ? 'und' : l }
        MediaLibrarian.app.speaker.speak_up("No audio track matching original language '#{target_lang}' in #{path} (tracks: #{track_langs.join(', ')}), cannot set default original audio.")
        return false
      end

      args = []
      track_map.each do |track|
        flag = (track[:audio_index] == selected_track_index) ? 'yes' : 'no'
        args += ['--default-track', "#{track[:id]}:#{flag}"]
      end
      args << path
      return MediaLibrarian.app.speaker.speak_up("Would run the following command: '#{args.join(' ')}'") if Env.pretend?
      MediaLibrarian.app.speaker.speak_up("Setting default audio track to #{selected_track_index} for #{path} with target language #{target_lang} using mkvmerge. Running command: #{args.join(' ')}") if Env.debug?
      result = process_mkv(path, tool: 'mkvmerge', args: args, temp_dir: temp_dir)
      unless result[:success]
        message = "mkvmerge remux failed: #{result[:stderr].to_s.strip}"
        stdout_line = result[:stdout].to_s.strip
        message += " stdout: #{stdout_line}" unless stdout_line.empty?
        message += " #{result[:message]}" if result[:message]
        MediaLibrarian.app.speaker.speak_up("#{message}. Run: mkvmerge #{args.join(' ')}")
        return false
      end
      post_tracks = mkv_audio_track_map(path)
      return false if post_tracks.nil?
      if post_tracks.empty?
        MediaLibrarian.app.speaker.speak_up("Remux integrity check failed: no audio tracks found for #{path}. Backup kept for manual recovery.")
        return false
      end
      post_defaults = post_tracks.select { |track| %w[yes true 1].include?(track[:default].to_s.downcase) }
      if post_defaults.size != 1
        MediaLibrarian.app.speaker.speak_up("Post-check failed: expected 1 default audio track, found #{post_defaults.size} for #{path}.")
        return false
      end

      post_lang = Languages.get_code(post_defaults.first[:lang].to_s.split('-').first)
      if post_lang != target_lang
        MediaLibrarian.app.speaker.speak_up("Post-check failed: default audio language #{post_lang} does not match target #{target_lang} for #{path}.")
        return false
      end
      FileUtils.rm_f(result[:backup_path]) if result[:backup_path]
      MediaLibrarian.app.speaker.speak_up("Default audio track set to #{selected_track_index} for #{path} with target language #{target_lang}. Command returned #{result[:stdout]}")
      true
    end
  end

  # Check if there's enough disk space for the MKV processing operation
  # @param file_size [Integer] Size of the source file in bytes
  # @param temp_dir [String] Path to the temporary directory
  # @param source_dir [String] Path to the source file directory
  # @param wait_for_space [Boolean] If true, wait for space; if false, return error immediately
  # @return [Hash] { success: Boolean, message: String }
  def self.check_space_for_operation(file_size:, temp_dir:, source_dir:, wait_for_space: false)
    safety_margin = 1.2 # 20% safety margin
    temp_copies = 2 # input + output in temp_dir
    source_copies = 1 # processing file in source_dir

    check_interval = 30 # seconds between space checks when waiting
    max_wait_time = 3600 # maximum wait time in seconds (1 hour)

    # Find existing paths for disk space check (directories may not exist yet)
    temp_check_path = existing_path_for_space_check(temp_dir)
    source_check_path = existing_path_for_space_check(source_dir)

    # Check if temp_dir and source_dir are on the same filesystem
    same_filesystem = same_filesystem?(temp_check_path, source_check_path)

    # Debug: show paths, detected space, and required space
    if Env.debug?
      temp_space = get_available_space(temp_check_path)
      source_space = get_available_space(source_check_path)
      if same_filesystem
        total_copies = temp_copies + source_copies
        required = (file_size * total_copies * safety_margin).to_i
        MediaLibrarian.app.speaker.speak_up("Disk space check (same FS): file_size=#{format_bytes(file_size)}, required=#{format_bytes(required)} (#{total_copies} copies + 20%), temp_dir=#{temp_check_path} (#{format_bytes(temp_space)}), source_dir=#{source_check_path} (#{format_bytes(source_space)})", 0)
      else
        required_temp = (file_size * temp_copies * safety_margin).to_i
        required_source = (file_size * source_copies * safety_margin).to_i
        MediaLibrarian.app.speaker.speak_up("Disk space check (different FS): file_size=#{format_bytes(file_size)}, temp_dir=#{temp_check_path} needs #{format_bytes(required_temp)}, has #{format_bytes(temp_space)}; source_dir=#{source_check_path} needs #{format_bytes(required_source)}, has #{format_bytes(source_space)}", 0)
      end
    end

    loop do
      if same_filesystem
        # Same filesystem: combine space requirements
        total_copies = temp_copies + source_copies
        required_space = (file_size * total_copies * safety_margin).to_i
        available = get_available_space(source_check_path)

        if available >= required_space
          return { success: true, message: 'Sufficient disk space available' }
        end

        error_message = "Insufficient disk space: need #{format_bytes(required_space)}, have #{format_bytes(available)} (temp_dir and source_dir on same filesystem)"
      else
        # Different filesystems: check each separately
        required_temp_space = (file_size * temp_copies * safety_margin).to_i
        required_source_space = (file_size * source_copies * safety_margin).to_i

        temp_available = get_available_space(temp_check_path)
        source_available = get_available_space(source_check_path)

        temp_ok = temp_available >= required_temp_space
        source_ok = source_available >= required_source_space

        if temp_ok && source_ok
          return { success: true, message: 'Sufficient disk space available' }
        end

        error_parts = []
        error_parts << "temp_dir (#{temp_dir}): need #{format_bytes(required_temp_space)}, have #{format_bytes(temp_available)}" unless temp_ok
        error_parts << "source_dir (#{source_dir}): need #{format_bytes(required_source_space)}, have #{format_bytes(source_available)}" unless source_ok
        error_message = "Insufficient disk space for operation: #{error_parts.join('; ')}"
      end

      unless wait_for_space
        return { success: false, message: error_message }
      end

      MediaLibrarian.app.speaker.speak_up("#{error_message}. Waiting for space to become available...")
      sleep(check_interval)
      max_wait_time -= check_interval

      if max_wait_time <= 0
        return { success: false, message: "Timed out waiting for disk space: #{error_message}" }
      end
    end
  end

  # Find an existing path for disk space check by walking up parent directories
  # If the path is on mergerfs, resolve to the local filesystem path
  # @param path [String] Path that may or may not exist
  # @return [String] The path itself if it exists, or the nearest existing parent directory (resolved to local if mergerfs)
  def self.existing_path_for_space_check(path)
    # First, find an existing path by walking up
    current = path
    while current && current != '/' && current != '.'
      break if File.exist?(current)
      current = File.dirname(current)
    end
    existing = File.exist?(current) ? current : '/'

    # If on mergerfs, resolve to local path for accurate space check
    return existing unless MergerfsIo.source_is_mergerfs?(existing)

    # resolve_to_local uses xattr first (reliable for existing paths), then env-var fallback
    local_path = MergerfsIo.resolve_to_local(existing)
    return local_path if local_path && File.exist?(local_path)

    # If local path doesn't exist, walk up to find an existing parent
    local_current = local_path
    while local_current && local_current != '/' && local_current != '.'
      return local_current if File.exist?(local_current)
      local_current = File.dirname(local_current)
    end
    File.exist?(local_current) ? local_current : existing
  end

  # Check if two paths are on the same filesystem
  # @param path1 [String] First path
  # @param path2 [String] Second path
  # @return [Boolean] true if both paths are on the same filesystem
  def self.same_filesystem?(path1, path2)
    File.stat(path1).dev == File.stat(path2).dev
  rescue SystemCallError
    false
  end

  # Format bytes to human-readable string
  # @param bytes [Integer] Size in bytes
  # @return [String] Human-readable size string
  def self.format_bytes(bytes)
    units = ['B', 'KB', 'MB', 'GB', 'TB']
    unit_index = 0
    size = bytes.to_f
    while size >= 1024 && unit_index < units.length - 1
      size /= 1024
      unit_index += 1
    end
    "%.2f %s" % [size, units[unit_index]]
  end

  # Get available disk space for a path using df command with proper escaping
  # @param path [String] Path to check
  # @return [Integer] Available space in bytes, or 0 if check fails
  def self.get_available_space(path)
    return 0 if path.nil? || path.empty?

    escaped_path = Shellwords.escape(path)
    cmd = "df -k #{escaped_path} 2>&1"
    result = `#{cmd}`.strip

    return 0 if result.empty? || result.include?('No such file')

    # Get the last line (skip header)
    lines = result.lines.map(&:strip).reject(&:empty?)
    return 0 if lines.length < 2

    data_line = lines.last
    # df -k output: Filesystem 1K-blocks Used Available Use% Mounted
    # We want the 4th column (Available)
    parts = data_line.split(/\s+/)

    return 0 if parts.length < 4

    available_kb = parts[3].to_i
    available_kb * 1024
  rescue StandardError => e
    MediaLibrarian.app.speaker.speak_up("Error getting disk space for #{path}: #{e.message}", 0) if Env.debug?
    0
  end

  def self.mkv_audio_track_map(path)
    return [] unless command_available?('mkvmerge')
    stdout, status = Open3.capture2(MKVMERGE_ENV, 'mkvmerge', '-J', path)
    unless status.success?
      MediaLibrarian.app.speaker.speak_up("mkvmerge -J failed for #{path} (exit #{status.exitstatus}), cannot read audio tracks.")
      return nil
    end

    stdout = stdout.dup.force_encoding(Encoding::UTF_8)
    tracks = begin
      JSON.parse(stdout).fetch('tracks', [])
    rescue JSON::ParserError, EncodingError => e
      MediaLibrarian.app.speaker.speak_up("mkvmerge -J returned unreadable JSON for #{path} (#{stdout.bytesize} bytes received: #{e.message}), cannot read audio tracks.")
      return nil
    end
    audio_index = 0
    tracks.filter_map do |track|
      next unless track['type'] == 'audio'
      audio_index += 1
      properties = track.fetch('properties', {})
      edit_id = track['id'] || properties['number'] || properties['track_number']
      id_source = if track.key?('id')
                    "track['id']"
                  elsif properties.key?('number')
                    "properties['number']"
                  else
                    "properties['track_number']"
                  end
      MediaLibrarian.app.speaker.speak_up("mkv audio edit id from #{id_source}: #{edit_id}", 0) if Env.debug?
      next if edit_id.nil?
      {
        id: edit_id,
        audio_index: audio_index,
        lang: properties['language'].to_s.downcase,
        name: properties['track_name'].to_s,
        commentary: properties['flag_commentary'],
        default: properties['default_track']
      }
    end
  end

  def self.process_mkv(path_source, tool:, args:, temp_dir: '/tmp', backup: true, timeout_s: nil, dry_run: false)
    log = lambda { |msg| MediaLibrarian.app.speaker.speak_up(msg) }
    return { success: false, message: "source file not found: #{path_source}" } unless File.file?(path_source)
    if tool.to_s == 'mkvmerge' && !dry_run && !command_available?('mkvmerge')
      log.call('mkvmerge not available in PATH')
      return { success: false, message: 'mkvmerge not available in PATH' }
    end

    dir = File.dirname(path_source)
    base = File.basename(path_source)
    lock_path = File.join(dir, ".#{base}.lock")
    dest_tmp = File.join(dir, ".#{base}.processing")
    work_dir = nil
    lock = nil
    lock_created = false
    source_size = File.size(path_source)
    work_dir = File.join(temp_dir, "mkvfix-#{Process.pid}-#{Time.now.to_i}")
    log.call("mkv temp dir: #{work_dir}")
    log.call("run #{tool} argv: #{([tool] + args).join(' ')}")
    if dry_run
      log.call("dry_run: would lock #{lock_path}, copy to #{work_dir}, write #{dest_tmp}, and update #{path_source}")
      return { success: true, dry_run: true }
    end
    begin
      lock = File.open(lock_path, File::WRONLY | File::CREAT | File::EXCL)
      lock_created = true
      lock.write("#{Process.pid}\n")
      lock.flush

      FileUtils.mkdir_p(work_dir, mode: 0o700)

      ext = File.extname(path_source)
      input_local = File.join(work_dir, "input#{ext}")
      log.call("copy source -> tmp: #{path_source} -> #{input_local}")
      FileUtils.cp(path_source, input_local)
      copied = File.size?(input_local).to_i
      return { success: false, message: "copy failed: expected #{source_size} bytes, got #{copied}" } if copied < source_size

      args_local = args.map { |arg| arg == path_source ? input_local : arg }
      tmp_out = input_local
      if tool.to_s == 'mkvmerge'
        tmp_out = File.join(work_dir, "output#{ext}")
        args_local = replace_mkvmerge_output(args_local, tmp_out)
      end
      log.call("run #{tool} argv: #{([tool] + args_local).join(' ')}")
      stdout, stderr, status = run_command(tool, args_local, timeout_s)
      log.call("stdout: #{stdout.to_s.lines.first(10).join.strip}")
      log.call("stderr: #{stderr.to_s.lines.first(10).join.strip}")
      return { success: false, stdout: stdout, stderr: stderr, message: 'command failed' } unless status&.success?
      return { success: false, stdout: stdout, stderr: stderr, message: 'validation failed' } unless mkv_validate_local(tmp_out)
      return { success: false, stdout: stdout, stderr: stderr, message: 'empty output' } unless File.size?(tmp_out)

      log.call("copy tmp -> dest_tmp: #{tmp_out} -> #{dest_tmp}")
      FileUtils.cp(tmp_out, dest_tmp)
      copied_out = File.size?(dest_tmp).to_i
      return { success: false, stdout: stdout, stderr: stderr, message: "dest copy failed: #{copied_out} bytes" } if copied_out < File.size(tmp_out)
      bak_path = "#{path_source}.bak"
      FileUtils.mv(path_source, bak_path) if backup
      begin
        File.rename(dest_tmp, path_source)
      rescue StandardError => e
        log.call("rename failed: #{e.message}, fallback to copy")
        FileUtils.cp(dest_tmp, path_source)
        FileUtils.rm_f(dest_tmp)
      end
      { success: true, stdout: stdout, stderr: stderr, backup_path: backup ? bak_path : nil }
    rescue Errno::EEXIST
      return { success: false, message: "lock exists: #{lock_path}" }
    ensure
      FileUtils.rm_f(dest_tmp)
      FileUtils.rm_rf(work_dir) if work_dir && Dir.exist?(work_dir)
      lock.close if lock
      FileUtils.rm_f(lock_path) if lock_created
    end
  end

  def self.replace_mkvmerge_output(args, tmp_out)
    replaced = false
    output_args = []
    args.each_with_index do |arg, idx|
      if %w[-o --output].include?(arg) && args[idx + 1]
        output_args << arg << tmp_out
        replaced = true
      elsif idx.positive? && %w[-o --output].include?(args[idx - 1])
        next
      else
        output_args << arg
      end
    end
    replaced ? output_args : ['-o', tmp_out] + args
  end

  def self.run_command(tool, args, timeout_s)
    return Open3.capture3(tool, *args) unless timeout_s

    stdout = ''.dup
    stderr = ''.dup
    status = nil
    Open3.popen3(tool, *args) do |stdin, out, err, wait|
      stdin.close
      out_thread = Thread.new { stdout << out.read.to_s }
      err_thread = Thread.new { stderr << err.read.to_s }
      begin
        Timeout.timeout(timeout_s) { status = wait.value }
      rescue Timeout::Error
        pid = wait.pid
        Process.kill('TERM', pid) rescue nil
        Process.kill('KILL', pid) rescue nil
        out_thread.join
        err_thread.join
        return [stdout, "timeout after #{timeout_s}s", nil]
      ensure
        out_thread.join
        err_thread.join
      end
    end
    [stdout, stderr, status]
  end

  def self.mkv_validate_local(path)
    if command_available?('mkvmerge')
      _stdout, status = Open3.capture2(MKVMERGE_ENV, 'mkvmerge', '-J', path)
      return status.success?
    end
    return false unless command_available?('mkvinfo')

    _stdout, _stderr, status = Open3.capture3('mkvinfo', path)
    status.success?
  end

  def self.command_available?(cmd)
    return false if cmd.to_s.strip.empty?
    ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).any? do |dir|
      next false if dir.empty?
      path = File.join(dir, cmd)
      File.file?(path) && File.executable?(path)
    end
  end
end
