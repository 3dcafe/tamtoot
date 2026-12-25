# frozen_string_literal: true

require 'json'
require 'net/http'
require 'yaml'

module PlayVersion
  MAX = 2_100_000_000
  URL = 'https://androidpublisher.googleapis.com/androidpublisher/v3/applications/dev.tamtoot.tamtoot/edits'

  def self.code(value)
    unless /\A[1-9]\d{0,9}\z/.match?(value.to_s) && value.to_i <= MAX
      raise ArgumentError, "Expected a Google Play versionCode between 1 and #{MAX}"
    end
    value.to_i
  end

  def self.resolve(version, override = '')
    match = /\A(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)\+([1-9]\d*)\z/.match(version)
    raise ArgumentError, 'Expected version x.y.z+N in pubspec.yaml' unless match
    floor = code(match[2])
    manual = code(override) unless override.empty?
    edit = yield(:post, '').fetch('id')
    raise 'Invalid Play edit ID' unless /\A[\w-]+\z/.match?(edit)
    begin
      codes = %w[bundles apks].flat_map do |kind|
        yield(:get, "/#{edit}/#{kind}").fetch(kind, []).map { |item| code(item.fetch('versionCode')) }
      end
      yield(:get, "/#{edit}/tracks").fetch('tracks', []).each do |track|
        track.fetch('releases', []).each do |release|
          release.fetch('versionCodes', []).each { |n| codes << code(n) }
        end
      end
      minimum = code([floor, (codes.max || 0) + 1].max)
      raise ArgumentError, "version_code must be at least #{minimum}" if manual && manual < minimum
      [match[1], manual || minimum]
    ensure
      # This read-only snapshot must never be committed.
      yield(:delete, "/#{edit}")
    end
  end

  # Use the service account key directly. No IAM impersonation or token output.
  def self.access_token(json)
    require 'googleauth'
    require 'stringio'
    credentials = Google::Auth::ServiceAccountCredentials.make_creds(
      json_key_io: StringIO.new(json),
      scope: ['https://www.googleapis.com/auth/androidpublisher']
    )
    credentials.fetch_access_token!.fetch('access_token')
  end

  def self.request(method, path, token)
    uri = URI(URL + path)
    type = { post: Net::HTTP::Post, get: Net::HTTP::Get, delete: Net::HTTP::Delete }.fetch(method)
    req = type.new(uri)
    req['Authorization'] = "Bearer #{token}"
    if method == :post
      req['Content-Type'] = 'application/json'
      req.body = '{}'
    end
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 30) do |http|
      http.request(req)
    end
    raise "Play API #{method} #{path} returned HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
    JSON.parse(response.body) unless method == :delete
  end
end

if $PROGRAM_NAME == __FILE__
  version = YAML.safe_load(File.read('pubspec.yaml')).fetch('version').to_s
  begin
    token = PlayVersion.access_token(ENV.fetch('PLAY_JSON'))
  rescue StandardError => e
    # Auth errors can contain the signed assertion. Keep it out of CI logs.
    abort "::error::Google Play OAuth failed (#{e.class}). Check the service account key and connectivity."
  end
  abort 'Missing Google Play access token' if token.empty?
  name, number = PlayVersion.resolve(version, ENV.fetch('INPUT_VERSION_CODE', '').strip) do |method, path|
    PlayVersion.request(method, path, token)
  end
  File.open(ENV.fetch('GITHUB_ENV'), 'a') do |env|
    env.puts "PLAY_VERSION_NAME=#{name}", "PLAY_VERSION_CODE=#{number}"
  end
  puts "Google Play version #{name}+#{number}"
end
