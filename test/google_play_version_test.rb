require 'minitest/autorun'
require_relative '../tool/google_play_version'

class GooglePlayVersionTest < Minitest::Test
  def resolve(version: '0.1.16+16', manual: '', data: {}, fail_at: nil)
    @calls = []
    PlayVersion.resolve(version, manual) do |method, path|
      @calls << [method, path]
      next({ 'id' => '42' }) if method == :post
      raise IOError if path == fail_at
      data.fetch(path, {})
    end
  end

  def test_shared_number_across_tracks
    data = {
      '/42/bundles' => { 'bundles' => [{ 'versionCode' => 16 }] },
      '/42/apks' => { 'apks' => [{ 'versionCode' => 15 }] }
    }
    assert_equal ['0.1.16', 17], resolve(data: data)
    data['/42/tracks'] = { 'tracks' => %w[production internal].zip(%w[16 17]).map do |track, n|
      { 'track' => track, 'releases' => [{ 'versionCodes' => [n] }] }
    end }
    assert_equal ['0.1.16', 18], resolve(data: data)
    data['/42/apks']['apks'] << { 'versionCode' => 20 }
    assert_equal ['0.1.16', 21], resolve(data: data)
    assert_equal [:delete, '/42'], @calls.last
  end

  def test_floor_and_manual_override
    assert_equal ['0.1.16', 16], resolve
    assert_equal ['0.1.16', 27], resolve(manual: '27')
    assert_raises(ArgumentError) { resolve(manual: '16', data: {'/42/bundles'=>{'bundles'=>[{'versionCode'=>16}]}}) }
    assert_equal [:delete, '/42'], @calls.last
  end

  def test_invalid_or_exhausted_codes
    %w[0 -1 1.5 2100000001].each do |bad|
      assert_raises(ArgumentError) { resolve(manual: bad) }
      assert_empty @calls
    end
    assert_raises(ArgumentError) { resolve(version: '0.1.16') }
    assert_raises(ArgumentError) { resolve(data: {'/42/apks'=>{'apks'=>[{'versionCode'=>PlayVersion::MAX}]}}) }
  end

  def test_api_failure_cleans_up_and_does_not_fall_back
    assert_raises(IOError) { resolve(fail_at: '/42/tracks') }
    assert_equal [:delete, '/42'], @calls.last
  end

  def test_workflows_share_lock_and_pass_resolved_number
    files = Dir[File.expand_path('../.github/workflows/publish-google-play*.yml', __dir__)]
    assert_equal 2, files.size
    files.each do |file|
      workflow = YAML.safe_load(File.read(file))
      assert_equal 'google-play-production', workflow.fetch('concurrency').fetch('group')
      steps = workflow.fetch('jobs').fetch('publish').fetch('steps')
      resolve_index = steps.index { |s| s['run'] == 'ruby tool/google_play_version.rb' }
      refute steps.any? { |s| s['uses'].to_s.start_with?('google-github-actions/auth@') }
      assert_equal '${{ secrets.GOOGLE_PLAY_SERVICE_ACCOUNT_JSON }}', steps.fetch(resolve_index).fetch('env').fetch('PLAY_JSON')
      assert steps.take(resolve_index).any? { |s| s['run'].to_s.start_with?('gem install googleauth ') }
      build_index = steps.index { |s| s['run'].to_s.include?('--build-number "$PLAY_VERSION_CODE"') }
      assert_operator resolve_index, :<, build_index
      upload = steps.find { |s| s['uses'].to_s.include?('upload-google-play') }
      assert_equal(file.include?('internal') ? 'internal' : 'production', upload.fetch('with').fetch('tracks'))
    end
  end
end
