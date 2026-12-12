# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/video_utils'
require_relative '../init/languages_translation' unless defined?(LANG_ADJUST)
# IRRELEVANT_EXTENSIONS vient de init/global.rb, qui n'est pas chargé quand ce fichier tourne seul ;
# file_remove_parents (via process_mkv) en a besoin. Gardée pour que la définition de la suite complète l'emporte.
IRRELEVANT_EXTENSIONS = %w[srt nfo txt url] unless defined?(IRRELEVANT_EXTENSIONS)

class VideoUtilsTest < Minitest::Test
  def setup
    @speaker = TestSupport::Fakes::Speaker.new
    @environment = build_stubbed_environment(speaker: @speaker)
    @old_application = MediaLibrarian.application
    MediaLibrarian.application = @environment.application
  end

  def teardown
    MediaLibrarian.application = @old_application
    @environment.cleanup
  end

  def test_process_mkv_dry_run_logs_without_modifying_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'sample.mkv')
      File.write(path, 'original')

      result = VideoUtils.process_mkv(path, tool: 'mkvmerge', args: ['-o', path, path], dry_run: true)

      assert result[:success]
      messages = @speaker.messages.grep(String).join("\n")
      assert_includes messages, 'mkv temp dir:'
      assert_includes messages, 'dry_run: would lock'
      assert_equal 'original', File.read(path)
      refute File.exist?(File.join(dir, '.sample.mkv.lock'))
    end
  end

  def test_process_mkv_reports_missing_mkvmerge
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'missing.mkv')
      File.write(path, 'payload')

      with_env('PATH', '') do
        result = VideoUtils.process_mkv(path, tool: 'mkvmerge', args: ['-o', path, path])

        refute result[:success]
        assert_includes @speaker.messages, 'mkvmerge not available in PATH'
      end
    end
  end

  def test_process_mkv_pipeline_with_stubbed_mkvmerge
    # To generate a real MKV fixture for manual runs:
    # ffmpeg -f lavfi -i testsrc=size=128x72:rate=1 -t 1 -c:v libx264 test/fixtures/sample.mkv
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'fixture.mkv')
      File.write(path, 'original')
      mkvmerge_dir = File.join(dir, 'bin')
      FileUtils.mkdir_p(mkvmerge_dir)
      mkvmerge = File.join(mkvmerge_dir, 'mkvmerge')
      File.write(mkvmerge, "#!/bin/sh\nexit 0\n")
      FileUtils.chmod(0o755, mkvmerge)

      with_env('PATH', "#{mkvmerge_dir}:#{ENV['PATH']}") do
        status = Struct.new(:success?).new(true)
        run_stub = lambda do |_tool, args, _timeout|
          out_index = args.index('-o') || args.index('--output')
          out_path = out_index ? args[out_index + 1] : args.first
          File.write(out_path, 'processed')
          ['ok', '', status]
        end

        result = VideoUtils.stub(:run_command, run_stub) do
          VideoUtils.stub(:mkv_validate_local, true) do
            VideoUtils.process_mkv(path, tool: 'mkvmerge', args: ['-o', path, path])
          end
        end

        assert result[:success]
        assert_equal 'processed', File.read(path)
        assert File.exist?("#{path}.bak")
      end
    end
  end

  def test_set_default_original_audio_remuxes_to_original_language
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'Wonderland.2024.mkv')
      File.write(path, 'mkv-payload')
      ensure_temp_dir(dir)

      pre_tracks = [
        { id: 1, audio_index: 1, lang: 'fre', name: '', commentary: nil, default: true },
        { id: 2, audio_index: 2, lang: 'kor', name: '', commentary: nil, default: false }
      ]
      post_tracks = [
        { id: 1, audio_index: 1, lang: 'fre', name: '', commentary: nil, default: false },
        { id: 2, audio_index: 2, lang: 'kor', name: '', commentary: nil, default: true }
      ]
      track_maps = [pre_tracks, post_tracks]
      captured_args = nil

      result = VideoUtils.stub(:command_available?, true) do
        VideoUtils.stub(:mkv_audio_track_map, ->(*_) { track_maps.shift }) do
          VideoUtils.stub(:check_space_for_operation, ->(**_) { { success: true, message: '' } }) do
            VideoUtils.stub(:process_mkv, lambda { |_path, tool:, args:, **_|
              captured_args = [tool, args]
              { success: true, stdout: '', stderr: '', backup_path: nil }
            }) do
              VideoUtils.set_default_original_audio!(path: path, target_lang: 'ko')
            end
          end
        end
      end

      assert result
      assert_equal 'mkvmerge', captured_args[0]
      assert_equal ['--default-track', '1:no', '--default-track', '2:yes', path], captured_args[1]
    end
  end

  def test_set_default_original_audio_noop_when_default_already_original
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'Wonderland.2024.mkv')
      File.write(path, 'mkv-payload')
      ensure_temp_dir(dir)

      tracks = [
        { id: 1, audio_index: 1, lang: 'kor', name: '', commentary: nil, default: true },
        { id: 2, audio_index: 2, lang: 'fre', name: '', commentary: nil, default: false }
      ]

      remuxed = false
      result = VideoUtils.stub(:command_available?, true) do
        VideoUtils.stub(:mkv_audio_track_map, ->(*_) { tracks }) do
          VideoUtils.stub(:process_mkv, lambda { |*_, **_| remuxed = true; { success: true } }) do
            VideoUtils.set_default_original_audio!(path: path, target_lang: 'ko')
          end
        end
      end

      assert result
      refute remuxed
    end
  end

  def test_set_default_original_audio_handles_iso639_2_track_tag
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'Kraken.2026.mkv')
      File.write(path, 'mkv-payload')
      ensure_temp_dir(dir)

      pre_tracks = [
        { id: 1, audio_index: 1, lang: 'nor', name: 'VO', commentary: nil, default: false },
        { id: 2, audio_index: 2, lang: 'fre', name: 'VF', commentary: nil, default: true }
      ]
      post_tracks = [
        { id: 1, audio_index: 1, lang: 'nor', name: 'VO', commentary: nil, default: true },
        { id: 2, audio_index: 2, lang: 'fre', name: 'VF', commentary: nil, default: false }
      ]
      track_maps = [pre_tracks, post_tracks]
      captured_args = nil

      result = VideoUtils.stub(:command_available?, true) do
        VideoUtils.stub(:mkv_audio_track_map, ->(*_) { track_maps.shift }) do
          VideoUtils.stub(:check_space_for_operation, ->(**_) { { success: true, message: '' } }) do
            VideoUtils.stub(:process_mkv, lambda { |_path, tool:, args:, **_|
              captured_args = [tool, args]
              { success: true, stdout: '', stderr: '', backup_path: nil }
            }) do
              VideoUtils.set_default_original_audio!(path: path, target_lang: 'no')
            end
          end
        end
      end

      assert result
      assert_equal 'mkvmerge', captured_args[0]
      assert_equal ['--default-track', '1:yes', '--default-track', '2:no', path], captured_args[1]
    end
  end

  def test_set_default_original_audio_noop_when_default_is_iso639_2_original
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'Wonderland.2024.mkv')
      File.write(path, 'mkv-payload')
      ensure_temp_dir(dir)

      tracks = [
        { id: 1, audio_index: 1, lang: 'swe', name: '', commentary: nil, default: true },
        { id: 2, audio_index: 2, lang: 'fre', name: '', commentary: nil, default: false }
      ]

      remuxed = false
      result = VideoUtils.stub(:command_available?, true) do
        VideoUtils.stub(:mkv_audio_track_map, ->(*_) { tracks }) do
          VideoUtils.stub(:process_mkv, lambda { |*_, **_| remuxed = true; { success: true } }) do
            VideoUtils.set_default_original_audio!(path: path, target_lang: 'sv')
          end
        end
      end

      assert result
      refute remuxed
    end
  end

  def test_set_default_original_audio_reports_missing_original_language_track
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'Wonderland.2024.mkv')
      File.write(path, 'mkv-payload')
      ensure_temp_dir(dir)

      tracks = [
        { id: 1, audio_index: 1, lang: 'fre', name: '', commentary: nil, default: true },
        { id: 2, audio_index: 2, lang: 'und', name: '', commentary: nil, default: false }
      ]

      result = VideoUtils.stub(:command_available?, true) do
        VideoUtils.stub(:mkv_audio_track_map, ->(*_) { tracks }) do
          VideoUtils.stub(:check_space_for_operation, ->(**_) { { success: true, message: '' } }) do
            VideoUtils.set_default_original_audio!(path: path, target_lang: 'ko')
          end
        end
      end

      refute result
      messages = @speaker.messages.grep(String).join("\n")
      assert_includes messages, "No audio track matching original language 'ko'"
      assert_includes messages, 'fre, und'
    end
  end

  def test_set_default_original_audio_reports_unknown_target_language
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'Wonderland.2024.mkv')
      File.write(path, 'mkv-payload')
      ensure_temp_dir(dir)

      tracks = [
        { id: 1, audio_index: 1, lang: 'fre', name: '', commentary: nil, default: true }
      ]

      result = VideoUtils.stub(:command_available?, true) do
        VideoUtils.stub(:mkv_audio_track_map, ->(*_) { tracks }) do
          VideoUtils.set_default_original_audio!(path: path, target_lang: nil)
        end
      end

      refute result
      messages = @speaker.messages.grep(String).join("\n")
      assert_includes messages, 'Unknown original language'
    end
  end

  def test_mkv_audio_track_map_passes_utf8_locale_to_mkvmerge
    captured = nil
    stdout = mkvmerge_json('Fruits Défendus (2026)', [['fre', true], ['eng', false]])
    path = '/tmp/forbidden.mkv'

    tracks = VideoUtils.stub(:command_available?, true) do
      Open3.stub(:capture2, ->(*args) { captured = args; [stdout, fake_status(true)] }) do
        VideoUtils.mkv_audio_track_map(path)
      end
    end

    assert_equal [{ 'LC_ALL' => 'C.UTF-8', 'LANG' => 'C.UTF-8' }, 'mkvmerge', '-J', path], captured
    assert_equal 2, tracks.size
    assert_equal %w[fre eng], tracks.map { |track| track[:lang] }
  end

  def test_mkv_audio_track_map_reads_utf8_from_us_ascii_tagged_output
    stdout = mkvmerge_json('Fruits Défendus (2026)', [['fre', false], ['eng', true]]).dup.force_encoding(Encoding::US_ASCII)
    refute stdout.valid_encoding?

    tracks = VideoUtils.stub(:command_available?, true) do
      Open3.stub(:capture2, ->(*_) { [stdout, fake_status(true)] }) do
        VideoUtils.mkv_audio_track_map('/tmp/forbidden.mkv')
      end
    end

    assert_equal 2, tracks.size
    assert_equal %w[fre eng], tracks.map { |track| track[:lang] }
    assert_equal [false, true], tracks.map { |track| track[:default] }
    refute_match(/unreadable JSON/, @speaker.messages.join("\n"))
  end

  def test_mkv_audio_track_map_reports_encoding_error_as_unreadable_json
    stdout = mkvmerge_json('Fruits Défendus (2026)', [['fre', false], ['eng', true]])

    tracks = VideoUtils.stub(:command_available?, true) do
      Open3.stub(:capture2, ->(*_) { [stdout, fake_status(true)] }) do
        JSON.stub(:parse, ->(*_) { raise Encoding::InvalidByteSequenceError, '"\xC3" on US-ASCII' }) do
          VideoUtils.mkv_audio_track_map('/tmp/forbidden.mkv')
        end
      end
    end

    assert_nil tracks
    messages = @speaker.messages.join("\n")
    assert_includes messages, 'unreadable JSON'
    assert_includes messages, "#{stdout.bytesize} bytes"
    refute_match(/no audio track/i, messages)
  end

  def test_mkv_audio_track_map_real_file_under_posix_locale
    real_mkv = ENV['MEDIA_LIBRARIAN_REAL_MKV'].to_s
    skip 'MEDIA_LIBRARIAN_REAL_MKV absent' if real_mkv.empty? || !File.exist?(real_mkv)
    skip 'mkvmerge introuvable' unless VideoUtils.command_available?('mkvmerge')

    previous_external = Encoding.default_external
    previous_verbose = $VERBOSE
    begin
      $VERBOSE = nil
      Encoding.default_external = Encoding::US_ASCII
      tracks = VideoUtils.mkv_audio_track_map(real_mkv)
    ensure
      Encoding.default_external = previous_external
      $VERBOSE = previous_verbose
    end

    assert_equal %w[fre eng], tracks.map { |track| track[:lang] }
    assert_equal [false, true], tracks.map { |track| track[:default] }
  end

  def test_mkv_audio_track_map_reports_unreadable_json
    stdout = '{"container":{"properties":{"title":"Fruits D'

    tracks = VideoUtils.stub(:command_available?, true) do
      Open3.stub(:capture2, ->(*_) { [stdout, fake_status(true)] }) do
        VideoUtils.mkv_audio_track_map('/tmp/forbidden.mkv')
      end
    end

    assert_nil tracks
    messages = @speaker.messages.join("\n")
    assert_includes messages, 'unreadable JSON'
    assert_includes messages, "#{stdout.bytesize} bytes"
    refute_match(/no audio track/i, messages)
  end

  def test_set_default_original_audio_reports_unreadable_json_distinctly
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'Forbidden.Fruits.2026.mkv')
      File.write(path, 'mkv-payload')
      ensure_temp_dir(dir)
      stdout = '{"container":{"properties":{"title":"Fruits D'

      result = VideoUtils.stub(:command_available?, true) do
        VideoUtils.stub(:check_space_for_operation, ->(**_) { { success: true, message: '' } }) do
          Open3.stub(:capture2, ->(*_) { [stdout, fake_status(true)] }) do
            VideoUtils.set_default_original_audio!(path: path, target_lang: 'en')
          end
        end
      end

      refute result
      messages = @speaker.messages.join("\n")
      assert_includes messages, 'unreadable JSON'
      refute_match(/No audio track found/, messages)
    end
  end

  def test_mkv_validate_local_passes_utf8_locale
    captured = nil

    valid = VideoUtils.stub(:command_available?, true) do
      Open3.stub(:capture2, ->(*args) { captured = args; ['', fake_status(true)] }) do
        VideoUtils.mkv_validate_local('/tmp/out.mkv')
      end
    end

    assert valid
    assert_equal VideoUtils::MKVMERGE_ENV, captured.first
  end

  private

  def fake_status(success, exitstatus = success ? 0 : 1)
    status = Object.new
    status.define_singleton_method(:success?) { success }
    status.define_singleton_method(:exitstatus) { exitstatus }
    status
  end

  def mkvmerge_json(title, audio)
    tracks = audio.each_with_index.map do |(lang, default), idx|
      { id: idx + 1, type: 'audio', properties: { language: lang, default_track: default, track_name: '' } }
    end
    JSON.generate(container: { properties: { title: title } }, tracks: tracks)
  end

  def ensure_temp_dir(dir)
    app = @environment.application
    app.singleton_class.attr_accessor :temp_dir unless app.respond_to?(:temp_dir)
    app.temp_dir = dir
  end

  def with_env(key, value)
    old_value = ENV.fetch(key, nil)
    ENV[key] = value
    yield
  ensure
    ENV[key] = old_value
  end
end
