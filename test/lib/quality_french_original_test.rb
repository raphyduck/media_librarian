# frozen_string_literal: true

require_relative '../test_helper'

require_relative '../../lib/quality'
# lib/quality reads Q_SORT, LANGUAGES, SEP_CHARS and Metadata, which init/global.rb
# defines once the app is booted; load it so this file runs on its own.
require_relative '../../init/global'

class QualityFrenchOriginalTest < Minitest::Test
  POLICY = {
    'min_quality' => '720p webrip vostfr',
    'max_quality' => '2160p',
    'target_quality' => '1080p web multi',
    'timeframe' => '180 days',
    'ban_dolby_vision' => 1
  }.freeze

  VFF = 'Chasse.Gardee.2023.VFF.2160p.WEB.AC3.5.1.H265-Slay3R.mkv'

  def test_vff_release_of_french_film_is_not_delayed_by_target_quality
    %w[VFF VOF TRUEFRENCH FRENCH VF VFQ].each do |tag|
      name = VFF.sub('VFF', tag)
      timeframe, accept = Quality.filter_quality(name, POLICY, 'fr')
      assert accept, "expected #{name} accepted"
      assert_equal '', timeframe, "expected no timeframe for #{name}"
    end
  end

  # Master already refuses a VFF of a non-French film: 'vff' sits behind 'vostfr' in
  # LANGUAGES, and min_quality contains 'vostfr', so the release is not accepted.
  def test_vff_release_of_non_french_film_is_unchanged
    assert_equal ['', false], Quality.filter_quality(VFF, POLICY, 'en')
  end

  def test_multi_release_of_english_film_is_not_delayed
    timeframe, accept = Quality.filter_quality(VFF.sub('VFF', 'MULTI'), POLICY, 'en')
    assert accept
    assert_equal '', timeframe
  end

  def test_parse_qualities_keeps_vo_for_naming
    assert_includes Quality.parse_qualities(VFF, LANGUAGES, 'fr'), 'vo'
  end

  def test_vostfr_release_of_french_film_is_unchanged
    timeframe, accept = Quality.filter_quality(VFF.sub('VFF', 'VOSTFR'), POLICY, 'fr')
    assert accept
    assert_equal '180 days', timeframe
  end

  # A VFF in 2160p against a MULTI in 1080p, same source and codec: on master the
  # VFF's 180-day timeframe pushed it behind the MULTI; the branch ranks it first.
  def test_sort_media_files_ranks_vff_2160p_of_french_film_before_multi_1080p
    vff_2160p = VFF
    multi_1080p = 'Chasse.Gardee.2023.MULTI.1080p.WEB.AC3.5.1.H265-Slay3R.mkv'
    files = [
      { name: multi_1080p, type: 'file' },
      { name: vff_2160p, type: 'file' }
    ]
    sorted = Quality.sort_media_files(files, POLICY, 'fr')
    assert_equal 2, sorted.size
    assert_equal vff_2160p, sorted.first[:name], 'VFF 2160p must rank before MULTI 1080p'
  end
end
