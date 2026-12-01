# Guards for fetch.rb. The Apple Ads API user behind the key may also create,
# change and pause campaigns and move budgets, so the job must never send
# anything but a read to api.ads.apple.com, and never log a credential.
#
# Runs the real fetch.rb functions against a stubbed Net::HTTP, so no network
# and no credentials are needed. .github/scripts/validate.sh runs it in the
# CronJob's own image:
#   .github/scripts/validate.sh scripts
require 'minitest/autorun'
require 'openssl'
require 'stringio'
require 'tmpdir'

ENV['ASC_VENDOR_NUMBER'] ||= '0'
ENV['DATA_DIR'] = Dir.mktmpdir('zahlen-test')
require_relative 'fetch'

# Every request the code under test sends lands here instead of the network.
module FakeNet
  Res = Struct.new(:code, :body, :headers) do
    def [](name) = headers[name]
  end

  class << self
    attr_accessor :handler, :log
  end

  module Start
    def start(host, *_args, **_opts)
      raise 'network access in a test' unless FakeNet.handler

      yield(Object.new.tap do |http|
        http.define_singleton_method(:request) do |req|
          FakeNet.log << [req.method, host, req.path, req['Authorization'], req['X-AP-Context'], req.body]
          code, body = FakeNet.handler.call(req.method, host, req.path, req)
          Res.new(code.to_s, body.is_a?(String) ? body : JSON.generate(body), {})
        end
      end)
    end
  end
end
Net::HTTP.singleton_class.prepend(FakeNet::Start)

class FetchTest < Minitest::Test
  SECRETS = { 'APPLE_ADS_CLIENT_ID' => 'SEARCHADS.client-under-test', 'APPLE_ADS_TEAM_ID' => 'SEARCHADS.team-under-test',
              'APPLE_ADS_KEY_ID' => 'key-id-under-test' }.freeze
  TOKEN = 'token-under-test'

  def setup
    @dir = Dir.mktmpdir('zahlen-ads')
    key = File.join(@dir, 'key.pem')
    File.write(key, OpenSSL::PKey::EC.generate('prime256v1').to_pem)
    SECRETS.each { |k, v| ENV[k] = v }
    ENV['APPLE_ADS_KEY_PATH'] = key
    FileUtils.rm_rf(File.join(RAW, 'apple-ads'))
    $errors.clear
    @ads_token = nil
    FakeNet.log = []
    FakeNet.handler = method(:apple)
  end

  def teardown
    FakeNet.handler = nil
  end

  # A plausible Apple: one Advanced account with spend in a foreign currency on
  # one day, one Basic account that refuses reports.
  def apple(method, host, path, req)
    return [200, { access_token: TOKEN, expires_in: 3600 }] if host == 'appleid.apple.com'

    account = req['X-AP-Context'].to_s[/\d+/]
    case [method, path]
    in ['GET', '/v1/acls']
      [200, { result: { acls: [{ adAccount: { id: 1, name: 'Advanced' } }, { adAccount: { id: 2, name: 'Basic' } }] } }]
    in ['GET', %r{\A/v1/ad-accounts/(\d+)\z}]
      feature = account == '1' ? 'APPSTORE_APP_MANUAL' : 'APPSTORE_APP_AUTOMATED'
      [200, { result: { productFeatures: [feature], currency: 'EUR', creationTime: "#{(TODAY << 1).iso8601}T10:00:00.000" } }]
    in ['POST', '/v1/reports/apps/campaigns/query']
      return [403, { error: { code: 'FORBIDDEN', message: 'no access' } }] if account == '2'

      day = JSON.parse(req.body).dig('timeRange', 'start')
      meta = { id: 7, name: 'Kampagne', promotedObjectId: '42', displayStatus: 'RUNNING', deleted: false }
      quiet = ->(cc, n) { { metadata: meta.merge(countryOrRegion: cc), granularMetrics: [{ date: day, impressions: n, taps: 0 }] } }
      [200, { result: { rows: [{ metadata: meta.merge(countryOrRegion: 'US'),
                                 granularMetrics: [{ date: day, localSpend: { amount: '2.5', currency: 'EUR' },
                                                     impressions: 100, taps: 5, totalInstalls: 2, totalNewDownloads: 1 },
                                                   { date: (Date.iso8601(day) + 1).iso8601 }] },
                               quiet.('DE', 3), quiet.('FR', 4)] },
              pagination: { offset: 0, pageSize: 3, totalCount: 3 } }]
    else
      [404, { error: { code: 'NOT_FOUND' } }]
    end
  end

  def run_quietly
    out = StringIO.new
    $stdout = out
    yield
    out.string
  ensure
    $stdout = STDOUT
  end

  # --- the guard itself ---

  def test_guard_refuses_every_write
    [[:put, '/v1/campaigns/1'], [:patch, '/v1/campaigns/1'], [:delete, '/v1/campaigns/1'],
     [:post, '/v1/campaigns'], [:post, '/v1/adgroups'], [:post, '/v1/keywords/bulk-create'],
     [:post, '/v1/budget-orders'], [:post, '/v1/recommendations/apply'],
     [:post, '/v1/campaigns/query/../1'], [:post, '/v1/campaigns/1/query?x=1'], [:post, '/v1/campaigns/query/'],
     [:post, '/v1/campaigns/query%2F..'], [:head, '/v1/acls'], [:options, '/v1/acls']].each do |method, path|
      assert_raises(AdsWriteRefused, "#{method} #{path}") { ads_request(method, path, account: 1, body: {}) }
    end
    assert_empty FakeNet.log, 'a refused call must not reach the network, not even for a token'
  end

  def test_guard_lets_reads_through
    assert ads_read_only?(:get, '/v1/acls')
    assert ads_read_only?(:get, '/v1/ad-accounts/21504390')
    assert ads_read_only?(:post, '/v1/campaigns/query')
    assert ads_read_only?(:post, '/v1/reports/apps/campaigns/query')
  end

  # --- what the job really sends ---

  def test_fetch_sends_nothing_but_reads_to_apple_ads
    run_quietly { fetch_apple_ads }
    ads = FakeNet.log.select { |m, host| host == 'api.ads.apple.com' }
    reports = ads.count { |m, _, path| m == 'POST' && path == '/v1/reports/apps/campaigns/query' }
    assert_operator reports, :>=, 2, 'the test must exercise the report calls, or it proves nothing'
    ads.each do |m, _, path|
      assert(m == 'GET' || (m == 'POST' && path.end_with?('/query')), "#{m} #{path} sent to api.ads.apple.com")
    end
    FakeNet.log.reject { |_, host| host == 'api.ads.apple.com' }.each do |m, host, path|
      assert_equal %w[POST appleid.apple.com /auth/oauth2/token], [m, host, path]
    end
    assert(ads.all? { |*, auth, _ctx, _b| auth == "Bearer #{TOKEN}" })
  end

  def test_refused_account_is_marked_not_zeroed
    run_quietly { fetch_apple_ads }
    accounts = JSON.parse(File.read(File.join(RAW, 'apple-ads', 'accounts.json')))
    assert_equal({ '1' => 'ok', '2' => 'refused' }, accounts.to_h { |a| [a['id'], a['report']] })
    assert(($errors.any? { |e| e.include?('403') }), 'a refused account must fail the job')
    _rows, _campaigns, list, = aggregate_apple_ads(load_fx)
    basic = list.find { |a| a[:id] == '2' }
    assert_equal ['Basic', 'refused', nil], [basic[:kind], basic[:report], basic[:from]]
  end

  def test_rows_are_summed_per_day_app_campaign_country
    run_quietly { fetch_apple_ads }
    rows, campaigns, = aggregate_apple_ads(load_fx)
    days = rows.map(&:first).uniq
    refute_empty days
    days.each { |d| assert_match(/\A\d{4}-\d{2}-\d{2}\z/, d) }
    first = rows.select { |r| r[0] == days.first }
    # Countries with impressions only fold into one row without a country;
    # the bare-date days carry no activity and produce no rows at all.
    assert_equal [[days.first, '42', '7', '', 0.0, 7, 0, 0, 0], [days.first, '42', '7', 'US', 2.5, 100, 5, 2, 1]], first
    assert_equal days.size * 2, rows.size
    assert_equal 'Kampagne', campaigns['7'][:name]
  end

  # --- no credential in a log ---

  def test_no_credential_in_logs_or_errors
    out = run_quietly { fetch_apple_ads }
    FakeNet.handler = lambda do |_m, host, _p, _r|
      host == 'appleid.apple.com' ? [401, { error: 'invalid_client' }] : [500, {}]
    end
    @ads_token = nil
    out += run_quietly do
      fetch_apple_ads
    rescue StandardError => e
      puts e.message
    end
    text = out + $errors.join("\n")
    [*SECRETS.values, TOKEN].each { |s| refute_includes text, s }
    assert_includes text, 'invalid_client'
  end

  # --- the source, for paths no test exercises ---

  def test_only_the_guarded_functions_build_writing_requests
    lines = File.readlines(File.join(__dir__, 'fetch.rb'))
    body = lambda do |name|
      start = lines.index { |l| l.start_with?("def #{name}") } or flunk("def #{name} not found")
      start..(start + lines[start..].index { |l| l.chomp == 'end' })
    end
    allowed = [body.('ads_request'), body.('ads_token')]
    lines.each_with_index do |l, i|
      refute_match(/Net::HTTP::(Put|Patch|Delete|Options|Head)\b|HTTPGenericRequest|send_request|post_form|Net::HTTP\.(post|put|patch|delete)\b|request_(post|put)\b/,
                   l, "fetch.rb:#{i + 1} builds a writing request")
      next unless l.include?('Net::HTTP::Post')

      assert(allowed.any? { |r| r.cover?(i) }, "fetch.rb:#{i + 1} builds a POST outside ads_request/ads_token")
    end
    code = lines.each_index.reject { |i| lines[i].lstrip.start_with?('#') }
    assert_equal 1, code.count { |i| lines[i].include?('api.ads.apple.com') }, 'the Apple Ads host belongs in ADS_API only'
    # The host constant and the token are what a second, unguarded client would
    # need; both may only be used inside ads_request.
    { /\bADS_API\b/ => 'ADS_API =', /(?<![@\w])ads_token\b/ => 'def ads_token' }.each do |pattern, definition|
      uses = code.select { |i| lines[i].match?(pattern) && !lines[i].start_with?(definition) }
      refute_empty uses, pattern.inspect
      uses.each { |i| assert body.('ads_request').cover?(i), "fetch.rb:#{i + 1} uses #{pattern.inspect} outside ads_request" }
    end
  end
end
