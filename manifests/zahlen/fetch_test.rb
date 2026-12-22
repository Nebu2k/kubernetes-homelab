# Guards for fetch.rb. The Apple Ads API user behind the key may also create,
# change and pause campaigns and move budgets, so the job must never send
# anything but a read to api.ads.apple.com, and never log a credential. The
# same goes for reviews: the job reads them, replying stays a human's job.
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
ENV['LOOKUP_PAUSE'] = '0'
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
    in ['POST', '/v1/campaigns/query']
      # Basic answers 403 here, like the real one does.
      return [403, { error: { code: 'FORBIDDEN', message: 'no access' } }] if account == '2'

      [200, { result: [{ id: 7, name: 'Kampagne neu', promotedObjectId: '42', status: 'PAUSED', displayStatus: 'PAUSED', deleted: false },
                       { id: 8, name: 'Still', promotedObjectId: '43', status: 'ENABLED', displayStatus: 'ON_HOLD', deleted: false }],
              pagination: { offset: 0, pageSize: 2, totalCount: 2 } }]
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

  # An account list without Basic, whose reports Apple still serves: what
  # happened on 16.12.2026.
  def basic_unlisted(reports: true)
    lambda do |m, host, path, req|
      return [200, { result: { acls: [{ adAccount: { id: 1, name: 'Advanced' } }] } }] if path == '/v1/acls'
      return [403, { error: { code: 'FORBIDDEN' } }] if path == '/v1/ad-accounts/2'
      if reports && path == '/v1/reports/apps/campaigns/query' && req['X-AP-Context'].to_s.end_with?('=2')
        day = JSON.parse(req.body).dig('timeRange', 'start')
        meta = { id: 9, name: 'Basic 42', promotedObjectId: '42', displayStatus: 'RUNNING', deleted: false, countryOrRegion: 'US' }
        return [200, { result: { rows: [{ metadata: meta, granularMetrics: [{ date: day, localSpend: { amount: '1', currency: 'EUR' }, impressions: 1, taps: 1 }] }] },
                       pagination: { offset: 0, pageSize: 1, totalCount: 1 } }]
      end

      apple(m, host, path, req)
    end
  end

  def basic_of(list) = list.find { |a| a[:id] == '2' }

  def test_account_missing_from_apples_list_is_still_read
    run_quietly { fetch_apple_ads }
    $errors.clear
    FakeNet.handler = basic_unlisted
    out = run_quietly { fetch_apple_ads }
    rows, campaigns, list, = aggregate_apple_ads(load_fx)
    assert_equal ['Basic', 'Basic', 'ok', (TODAY - 1).iso8601], basic_of(list).values_at(:name, :kind, :report, :to)
    assert(rows.any? { |r| r[2] == '9' }, 'the spend of the unlisted account must reach the page')
    assert_equal '2', campaigns['9'][:account]
    assert_includes out, 'fehlt in Apples Kontenliste'
    assert_empty $errors
  end

  # By the time this was fixed, accounts.json had already forgotten the
  # account; only its archive directory was left.
  def test_account_is_recovered_from_its_archive_directory_alone
    month = (TODAY << 1).strftime('%Y-%m')
    dir = File.join(RAW, 'apple-ads', '2')
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "#{month}.json"), JSON.generate({ from: "#{month}-01", to: "#{month}-10", rows: [] }))
    FakeNet.handler = basic_unlisted
    2.times { run_quietly { fetch_apple_ads } }
    _rows, _campaigns, list, = aggregate_apple_ads(load_fx)
    assert_equal ['Apple Ads Basic', 'Basic', 'ok', "#{month}-01", (TODAY - 1).iso8601],
                 basic_of(list).values_at(:name, :kind, :report, :from, :to)
    assert_empty $errors
  end

  def test_unlisted_account_without_reports_is_marked_but_does_not_fail_the_job
    run_quietly { fetch_apple_ads }
    $errors.clear
    FakeNet.handler = basic_unlisted(reports: false)
    run_quietly { fetch_apple_ads }
    _rows, _campaigns, list, = aggregate_apple_ads(load_fx)
    assert_equal 'refused', basic_of(list)[:report]
    assert_empty $errors
  end

  def test_account_keeps_its_kind_when_the_detail_call_fails
    run_quietly { fetch_apple_ads }
    FakeNet.handler = ->(m, h, p, r) { p == '/v1/ad-accounts/1' ? [403, { error: { code: 'FORBIDDEN' } }] : apple(m, h, p, r) }
    run_quietly { fetch_apple_ads }
    _rows, _campaigns, list, = aggregate_apple_ads(load_fx)
    assert_equal %w[Advanced ok], list.find { |a| a[:id] == '1' }.values_at(:kind, :report)
  end

  def test_month_cut_short_by_an_outage_is_read_again
    path = File.join(@dir, 'month.json')
    last = Date.new(2026, 11, 30)
    refute ads_month_archived?(path, last)
    File.write(path, JSON.generate({ from: '2026-11-01', to: '2026-11-15', rows: [] }))
    refute ads_month_archived?(path, last)
    File.write(path, JSON.generate({ from: '2026-11-01', to: '2026-11-30', rows: [] }))
    assert ads_month_archived?(path, last)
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
    # Today's campaign query renames and pauses 7, which the reports still show as running.
    assert_equal ['Kampagne neu', 'PAUSED', 'PAUSED'], campaigns['7'].values_at(:name, :state, :status)
  end

  # The page warns about an Advanced campaign that is switched on; it can only
  # do so if a quiet one, without any report row, reaches data.json too.
  def test_campaign_states_come_from_todays_query
    out = run_quietly { fetch_apple_ads }
    _rows, campaigns, list, = aggregate_apple_ads(load_fx)
    assert_equal({ name: 'Still', app: '43', account: '1', status: 'ON_HOLD', deleted: false, state: 'ENABLED' }, campaigns['8'])
    assert_equal({ '1' => 'ok', '2' => 'refused' }, list.to_h { |a| [a[:id], a[:campaigns]] })
    refute($errors.any? { |e| e.include?('Kampagnen') }, 'Basic refusing the campaign query is expected, not an error')
    assert_includes out, 'Kampagnen refused'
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

  # --- refunds ---

  SALES_HEAD = ['Provider', 'Provider Country', 'SKU', 'Developer', 'Title', 'Version', 'Product Type Identifier', 'Units',
                'Developer Proceeds', 'Begin Date', 'End Date', 'Customer Currency', 'Country Code', 'Currency of Proceeds',
                'Apple Identifier', 'Customer Price', 'Promo Code', 'Parent Identifier', 'Subscription', 'Period', 'Category',
                'CMB', 'Device', 'Supported Platforms', 'Proceeds Reason', 'Preserved Pricing', 'Client', 'Order Type'].freeze

  def sales_line(type, units, proceeds, price, device: 'iPhone')
    v = SALES_HEAD.to_h { |c| [c, ''] }.merge('SKU' => 'sku', 'Product Type Identifier' => type, 'Units' => units.to_s,
                                               'Developer Proceeds' => proceeds.to_s, 'Begin Date' => '08/06/2026',
                                               'Country Code' => 'DE', 'Currency of Proceeds' => 'EUR',
                                               'Apple Identifier' => '42', 'Customer Price' => price.to_s, 'Device' => device)
    SALES_HEAD.map { |c| v[c] }.join("\t")
  end

  # Three purchases and one refund on the same day: downloads stay gross, the
  # refund is counted apart, proceeds are net as Apple pays them.
  def test_refund_is_counted_apart_not_netted
    text = [SALES_HEAD.join("\t"), sales_line('1F', 3, 2.14, 2.99), sales_line('1F', -1, 2.14, -2.99)].join("\n")
    rows, unconverted = sales_rows(text, { rates: {}, days: [] }, {}, Date.new(2026, 8, 6))
    v = rows[['2026-08-06', '42', 'DE']]
    assert_equal 3, v[0], 'iOS downloads must stay gross'
    assert_equal 1, v[8], 'refunds'
    assert_in_delta 2.14, v[9], 0.001, 'refunded proceeds, as a positive amount'
    assert_in_delta 4.28, v[7], 0.001, 'proceeds net of the refund'
    assert_empty unconverted
  end

  # --- reviews and ratings: reads only ---

  def review_world(method, host, path, _req)
    return [405, {}] unless method == 'GET'

    if host == 'itunes.apple.com'
      cc = path[/country=([a-z]+)/, 1]
      return [200, { resultCount: 1, results: [{ trackId: 42, averageUserRating: 4.5, userRatingCount: cc == 'de' ? 4 : 0 }] }]
    end
    case path
    when %r{\A/v1/apps/42/customerReviews}
      [200, { data: [{ id: 'r1', attributes: { rating: 2, territory: 'DEU', createdDate: '2026-11-08T09:09:21-08:00',
                                               title: 'Hm', body: 'Warum?', reviewerNickname: 'x' },
                       relationships: { response: { data: { type: 'customerReviewResponses', id: 'p1' } } } },
                     { id: 'r2', attributes: { rating: 5, territory: 'XXX', createdDate: '2026-11-09T10:00:00Z' },
                       relationships: { response: { data: nil } } }],
              included: [{ type: 'customerReviewResponses', id: 'p1',
                           attributes: { state: 'PUBLISHED', lastModifiedDate: '2026-11-14T03:20:00-08:00' } }],
              links: {} }]
    else
      [404, {}]
    end
  end

  def test_reviews_and_ratings_are_only_read
    FileUtils.rm_rf([File.join(RAW, 'reviews'), File.join(RAW, 'ratings')])
    FakeNet.handler = method(:review_world)
    ENV['ASC_KEY_ID'] = 'asc-key-under-test'
    ENV['ASC_ISSUER_ID'] = 'issuer-under-test'
    ENV['ASC_KEY_PATH'] = ENV.fetch('APPLE_ADS_KEY_PATH')
    run_quietly do
      fetch_reviews([{ id: '42', name: 'App' }])
      fetch_ratings([{ id: '42', name: 'App' }], %w[DE US])
    end
    assert_empty $errors
    refute_empty FakeNet.log
    FakeNet.log.each { |m, host, path| assert_equal 'GET', m, "#{m} #{host}#{path}" }
    assert(FakeNet.log.none? { |_, host, *, auth| host == 'itunes.apple.com' && auth }, 'the public lookup gets no token')

    r1, r2 = aggregate_reviews.sort_by { |r| r[:id] }
    assert_equal ['DE', 2, '2026-11-08T17:09:21Z'], [r1[:cc], r1[:rating], r1[:created]]
    assert_equal({ state: 'PUBLISHED', modified: '2026-11-14T11:20:00Z' }, r1[:response])
    assert_equal ['XXX', nil], [r2[:cc], r2[:response]], 'an unknown territory passes through'
    # Countries without a single rating stay out of the snapshot.
    assert_equal({ 'DE' => { '42' => [4.5, 4] }, 'US' => {} },
                 JSON.parse(File.read(File.join(RAW, 'ratings', "#{TODAY.iso8601}.json"))))
  end

  def test_territory_table_maps_every_territory_once
    assert_equal 175, TERRITORY_ALPHA2.size
    assert_equal TERRITORY_ALPHA2.size, TERRITORY_ALPHA2.values.uniq.size
    TERRITORY_ALPHA2.each { |a3, a2| assert_match(/\A[A-Z]{3}:[A-Z]{2}\z/, "#{a3}:#{a2}") }
    assert_equal %w[DE US GB CH AT], %w[DEU USA GBR CHE AUT].map { |c| TERRITORY_ALPHA2[c] }
  end

  # A country missing from one snapshot (its request failed) must not show up
  # as everything lost and then everything new.
  def test_rating_changes_skip_a_missing_country
    dir = File.join(RAW, 'ratings')
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, '2026-11-01.json'), JSON.generate({ 'DE' => { '42' => [4.0, 10] }, 'US' => { '42' => [5.0, 1] } }))
    File.write(File.join(dir, '2026-11-02.json'), JSON.generate({ 'US' => { '42' => [5.0, 1] } }))
    File.write(File.join(dir, '2026-11-03.json'), JSON.generate({ 'DE' => { '42' => [4.1, 12] }, 'US' => { '42' => [4.0, 2] } }))
    r = aggregate_ratings
    assert_equal [['2026-11-03', 'DE', '42', 2], ['2026-11-03', 'US', '42', 1]], r[:changes].sort
    assert_equal [['DE', '42', 4.1, 12], ['US', '42', 4.0, 2]], r[:latest]
    assert_equal %w[2026-11-01 2026-11-03], [r[:from], r[:to]]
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
