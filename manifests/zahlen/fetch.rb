# Pulls the App Store Connect reports, the written customer reviews, the star
# ratings per storefront and the Apple Ads spend of all Seb-IT apps into
# DATA_DIR/raw and renders DATA_DIR/site/data.json, which the static dashboard
# reads.
#
# Standard library only, so it runs on the plain ruby image without a gem
# install (same reasoning as rpi5-fan: no build chain, no registry).
#
# Why the raw reports are archived instead of just the totals: Apple keeps
# daily reports for 365 days, monthly ones for 12 months and analytics report
# instances for roughly 35 days. Only the archive lets the history grow past
# that. Yearly sales reports stay available indefinitely and fill in what
# happened before the oldest archived day.
#
# Every fetch is idempotent: a file that exists is not fetched again, except
# for the last few days, which are re-read in case Apple completed them late.
# The job exits 1 on unexpected API errors so KubeJobFailed reports it, but
# writes data.json first with whatever it has.
require 'date'
require 'digest'
require 'fileutils'
require 'json'
require 'net/http'
require 'openssl'
require 'stringio'
require 'time'
require 'zlib'

DATA = ENV.fetch('DATA_DIR', '/data')
RAW = File.join(DATA, 'raw')
SITE = File.join(DATA, 'site')
VENDOR = ENV.fetch('ASC_VENDOR_NUMBER')
FIRST_YEAR = Integer(ENV.fetch('FIRST_YEAR', '2025'))
FIXED_COSTS_EUR_PER_YEAR = Float(ENV.fetch('FIXED_COSTS_EUR_PER_YEAR', '99'))
# Re-read this many recent days every run, even when the file exists.
REFRESH_DAYS = 3
ANALYTICS_REPORTS = ENV.fetch('ANALYTICS_REPORTS', [
  'App Downloads Standard',
  'App Downloads Detailed',
  'App Store Discovery and Engagement Standard',
  'App Store Discovery and Engagement Detailed',
  'App Store Installation and Deletion Standard',
  'App Sessions Standard',
  'App Crashes'
].join('|')).split('|').map(&:strip)

TODAY = Time.now.utc.to_date
$errors = []
$stats = Hash.new(0)

# stdout is a pipe in the pod, which Ruby block-buffers: without this,
# kubectl logs shows nothing until the run ends, and nothing at all when the
# job is killed at its deadline.
$stdout.sync = true

# Everything read here is UTF-8 (JSON, Apple's reports). A shell without LANG
# would read it as US-ASCII, and JSON.parse fails on the first umlaut.
Encoding.default_external = Encoding::UTF_8

def log(msg) = puts("[#{Time.now.utc.strftime('%H:%M:%S')}] #{msg}")

def error(msg)
  $errors << msg
  log("FEHLER: #{msg}")
end

# --- App Store Connect access -------------------------------------------------

# pack instead of the base64 library, which is only a bundled gem since 3.4.
def b64url(bytes) = [bytes].pack('m0').tr('+/', '-_').delete('=')

# ES256 needs the raw r||s signature; OpenSSL hands out DER, so it is unpacked
# here instead of pulling in a JWT gem.
def es256_jwt(header, claims, key_path)
  key = OpenSSL::PKey.read(File.read(key_path))
  head = b64url(header.merge(alg: 'ES256').to_json)
  body = b64url(claims.to_json)
  der = key.sign(OpenSSL::Digest.new('SHA256'), "#{head}.#{body}")
  sig = OpenSSL::ASN1.decode(der).value.map { |i| i.value.to_s(2).rjust(32, "\0")[-32, 32] }.join
  "#{head}.#{body}.#{b64url(sig)}"
end

def asc_token
  return @token if @token && Time.now < @token_until

  now = Time.now.to_i
  @token_until = Time.now + 900
  @token = es256_jwt({ kid: ENV.fetch('ASC_KEY_ID'), typ: 'JWT' },
                     { iss: ENV.fetch('ASC_ISSUER_ID'), iat: now, exp: now + 1200, aud: 'appstoreconnect-v1' },
                     ENV.fetch('ASC_KEY_PATH'))
end

# Returns [status, body]. Retries throttling and server errors; everything else
# is the caller's business, because a 404 means very different things per
# endpoint.
def http_get(url, accept: 'application/json', auth: true)
  uri = URI(url.start_with?('http') ? url : "https://api.appstoreconnect.apple.com#{url}")
  4.times do |attempt|
    req = Net::HTTP::Get.new(uri)
    req['Authorization'] = "Bearer #{asc_token}" if auth
    req['Accept'] = accept
    begin
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 20, read_timeout: 120) { |h| h.request(req) }
    rescue StandardError => e
      raise if attempt == 3

      log("  Netzwerkfehler (#{e.class}), neuer Versuch")
      sleep(5 * (attempt + 1))
      next
    end
    $stats[:requests] += 1
    code = res.code.to_i
    return [code, res.body.to_s] unless code == 429 || code >= 500

    log("  HTTP #{code}, neuer Versuch") if attempt < 3
    sleep(10 * (attempt + 1))
    return [code, res.body.to_s] if attempt == 3
  end
end

def api_detail(body)
  JSON.parse(body)['errors'].map { |e| e['detail'] }.join('; ')
rescue StandardError
  body.to_s[0, 200]
end

def api_json(path)
  code, body = http_get(path)
  raise "#{path}: HTTP #{code} #{api_detail(body)}" unless code == 200

  JSON.parse(body)
end

# Follows links.next until the collection is complete.
def api_all(path)
  items = []
  while path
    page = api_json(path)
    items.concat(page['data'] || [])
    path = page.dig('links', 'next')
  end
  items
end

def write_atomic(path, content)
  FileUtils.mkdir_p(File.dirname(path))
  tmp = "#{path}.tmp"
  File.binwrite(tmp, content)
  File.rename(tmp, path)
end

def gunzip(bytes) = Zlib::GzipReader.new(StringIO.new(bytes)).read

# --- Sales reports ----------------------------------------------------------

def sales_query(frequency, date, version)
  URI.encode_www_form('filter[frequency]' => frequency, 'filter[reportDate]' => date,
                      'filter[reportSubType]' => 'SUMMARY', 'filter[reportType]' => 'SALES',
                      'filter[vendorNumber]' => VENDOR, 'filter[version]' => version)
end

# 200 = report, 404 "no sales" = a real day with nothing in it (kept as a
# .none marker so it reads as zero, not as missing), 404 "not available yet" =
# ask again next run, 410 = Apple dropped it already.
def fetch_sales(kind, date_str, version, file_base, refresh: false)
  gz = "#{file_base}.tsv.gz"
  none = "#{file_base}.none"
  return :cached if !refresh && (File.exist?(gz) || File.exist?(none))

  code, body = http_get("/v1/salesReports?#{sales_query(kind, date_str, version)}", accept: 'application/a-gzip')
  detail = code == 200 ? '' : api_detail(body)
  if code == 200
    write_atomic(gz, body)
    FileUtils.rm_f(none)
    :fetched
  elsif code == 404 && detail.include?('no sales')
    write_atomic(none, '')
    FileUtils.rm_f(gz)
    :none
  elsif code == 404 && detail.include?('not available yet')
    :pending
  elsif code == 410
    :gone
  else
    error("Verkaufsbericht #{kind} #{date_str}: HTTP #{code} #{detail}")
    :error
  end
end

def fetch_all_sales
  log('Verkaufsberichte (täglich) ...')
  counts = Hash.new(0)
  (TODAY - 365..TODAY - 1).each do |day|
    r = fetch_sales('DAILY', day.iso8601, '1_1', File.join(RAW, 'sales', 'daily', day.iso8601),
                    refresh: day >= TODAY - REFRESH_DAYS)
    counts[r] += 1
  end
  log("  #{counts.map { |k, v| "#{k}=#{v}" }.join(' ')}")

  log('Verkaufsberichte (jährlich) ...')
  (FIRST_YEAR...TODAY.year).each do |year|
    r = fetch_sales('YEARLY', year.to_s, '1_0', File.join(RAW, 'sales', 'yearly', year.to_s))
    log("  #{year}: #{r}")
  end
end

# --- Finance reports ----------------------------------------------------------

# Finance reports are keyed by Apple's fiscal calendar: "2026-11" is fiscal
# year 2026, period 11, which is August 2026. The fiscal year starts at the end
# of September. The exact dates come from the report itself; this estimate only
# decides whether a period can exist yet.
def fiscal_period_start_estimate(fy, period) = Date.new(fy - 1, 9, 27) + ((period - 1) * 30.4).round

def fetch_all_finance
  log('Finanzberichte ...')
  counts = Hash.new(0)
  current_fy = TODAY >= Date.new(TODAY.year, 9, 27) ? TODAY.year + 1 : TODAY.year
  (FIRST_YEAR..current_fy).each do |fy|
    (1..12).each do |period|
      start = fiscal_period_start_estimate(fy, period)
      next if start > TODAY

      key = format('%04d-%02d', fy, period)
      base = File.join(RAW, 'finance', "#{key}_FINANCE_DETAIL_Z1")
      if File.exist?("#{base}.tsv.gz") || File.exist?("#{base}.none")
        counts[:cached] += 1
        next
      end
      q = URI.encode_www_form('filter[regionCode]' => 'Z1', 'filter[reportDate]' => key,
                              'filter[reportType]' => 'FINANCE_DETAIL', 'filter[vendorNumber]' => VENDOR)
      code, body = http_get("/v1/financeReports?#{q}", accept: 'application/a-gzip')
      if code == 200
        write_atomic("#{base}.tsv.gz", body)
        counts[:fetched] += 1
      elsif code == 404
        # Old periods without a report had no proceeds; recent ones are just
        # not closed yet and get asked again.
        if start + 120 < TODAY
          write_atomic("#{base}.none", '')
          counts[:none] += 1
        else
          counts[:pending] += 1
        end
      else
        error("Finanzbericht #{key}: HTTP #{code} #{api_detail(body)}")
      end
    end
  end
  log("  #{counts.map { |k, v| "#{k}=#{v}" }.join(' ')}")
end

# --- Exchange rates -----------------------------------------------------------

# Apple pays out at its own rates and the API does not expose them, so EUR
# amounts are converted with the ECB reference rates (free, no key). The full
# history is fetched once, the 90-day file on every run.
ECB = 'https://www.ecb.europa.eu/stats/eurofxref'

def fetch_fx
  log('EZB-Kurse ...')
  full = File.join(RAW, 'fx', 'eurofxref-hist.xml')
  { full => "#{ECB}/eurofxref-hist.xml", File.join(RAW, 'fx', 'eurofxref-hist-90d.xml') => "#{ECB}/eurofxref-hist-90d.xml" }.each do |path, url|
    next if path == full && File.exist?(path)

    code, body = http_get(url, accept: 'application/xml', auth: false)
    if code == 200 && body.include?('<Cube time=')
      write_atomic(path, body)
    else
      error("EZB-Kurse #{File.basename(path)}: HTTP #{code}")
    end
  end
end

def load_fx
  rates = {}
  Dir[File.join(RAW, 'fx', '*.xml')].sort.each do |path|
    File.read(path).scan(%r{<Cube time="(\d{4}-\d{2}-\d{2})">(.*?)</Cube>}m) do |day, inner|
      rates[day] = inner.scan(/currency="([A-Z]{3})" rate="([\d.]+)"/).to_h { |c, r| [c, r.to_f] }.merge('EUR' => 1.0)
    end
  end
  days = rates.keys.sort
  { rates: rates, days: days }
end

# Currencies the ECB does not publish but that are pegged to the US dollar
# (units per USD). Apple pays proceeds in several of them.
USD_PEGS = { 'SAR' => 3.75, 'AED' => 3.6725, 'QAR' => 3.64, 'BHD' => 0.376, 'OMR' => 0.3845, 'JOD' => 0.709 }.freeze

# Rate for a calendar day, falling back to the last ECB business day before it.
# Returns nil for a currency without a rate; the caller keeps those amounts
# apart instead of pretending they are zero.
def eur(fx, amount, currency, day)
  return amount if currency == 'EUR'
  return nil if fx[:days].empty?

  iso = day.iso8601
  idx = fx[:days].bsearch_index { |d| d > iso }
  idx = idx.nil? ? fx[:days].size - 1 : idx - 1
  return nil if idx.negative?

  rates = fx[:rates][fx[:days][idx]]
  rate = rates[currency] || (USD_PEGS[currency] && rates['USD'] && USD_PEGS[currency] * rates['USD'])
  rate ? amount / rate : nil
end

# --- Analytics reports --------------------------------------------------------

def slug(name) = name.downcase.gsub(/[^a-z0-9]+/, '-').gsub(/^-|-$/, '')

def fetch_analytics(apps)
  log('Analytics-Berichte ...')
  apps.each do |app|
    api_all("/v1/apps/#{app[:id]}/analyticsReportRequests").each do |request|
      api_all("/v1/analyticsReportRequests/#{request['id']}/reports?limit=200").each do |report|
        name = report.dig('attributes', 'name').to_s.strip
        next unless ANALYTICS_REPORTS.include?(name)

        dir = File.join(RAW, 'analytics', app[:id], slug(name))
        api_all("/v1/analyticsReports/#{report['id']}/instances?filter[granularity]=DAILY&limit=200").each do |inst|
          stem = "#{inst.dig('attributes', 'processingDate')}_#{inst['id']}"
          next if Dir[File.join(dir, "#{stem}_*")].any?

          api_all("/v1/analyticsReportInstances/#{inst['id']}/segments").each_with_index do |seg, i|
            # The segment URL is pre-signed; an Authorization header breaks it.
            code, body = http_get(seg.dig('attributes', 'url'), accept: '*/*', auth: false)
            if code != 200
              error("Analytics #{app[:name]} / #{name}: Segment HTTP #{code}")
              next
            end
            sum = seg.dig('attributes', 'checksum')
            if sum && Digest::MD5.hexdigest(body) != sum
              error("Analytics #{app[:name]} / #{name}: Prüfsumme stimmt nicht")
              next
            end
            write_atomic(File.join(dir, "#{stem}_#{i}.csv.gz"), body)
            $stats[:analytics_segments] += 1
          end
        end
      end
    end
  rescue StandardError => e
    error("Analytics #{app[:name]}: #{e.message}")
  end
  log("  neue Segmente: #{$stats[:analytics_segments]}")
end

# --- Apple Ads ----------------------------------------------------------------

# Spend per campaign, country and day from the Apple Ads Platform API. The
# API user behind the key may also create, change and pause campaigns and
# move budgets, so every call to api.ads.apple.com goes through ads_request,
# which lets only reads through: GET, and POST to a .../query path (the API
# queries and reports that way). fetch_test.rb fails on any other call.
# Revoking the key: see apple-ads-key-unsealed.yaml.example.
ADS_API = 'https://api.ads.apple.com'
ADS_TOKEN_URL = 'https://appleid.apple.com/auth/oauth2/token'
ADS_GET_PATH = %r{\A/v1(?:/[a-z0-9-]+)+\z}
ADS_QUERY_PATH = %r{\A/v1(?:/[a-z-]+)+/query\z}
# A finished month is read once; months that ended less than this many days
# ago are read again, in case Apple settles a day late.
ADS_REFRESH_DAYS = 7

class AdsWriteRefused < StandardError; end

def ads_read_only?(method, path)
  case method
  when :get then ADS_GET_PATH.match?(path)
  when :post then ADS_QUERY_PATH.match?(path)
  else false
  end
end

# The client secret could be valid for up to 180 days; it is signed fresh on
# every run instead, so nothing in the cluster expires unnoticed.
def ads_token
  return @ads_token if @ads_token && Time.now < @ads_token_until

  client = ENV.fetch('APPLE_ADS_CLIENT_ID')
  now = Time.now.to_i
  secret = es256_jwt({ kid: ENV.fetch('APPLE_ADS_KEY_ID') },
                     { sub: client, iss: ENV.fetch('APPLE_ADS_TEAM_ID'), aud: 'https://appleid.apple.com',
                       iat: now, exp: now + 600 },
                     ENV.fetch('APPLE_ADS_KEY_PATH'))
  uri = URI(ADS_TOKEN_URL)
  req = Net::HTTP::Post.new(uri)
  req.set_form_data('grant_type' => 'client_credentials', 'client_id' => client,
                    'client_secret' => secret, 'scope' => 'searchadsorg')
  res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 20, read_timeout: 60) { |h| h.request(req) }
  $stats[:requests] += 1
  body = (JSON.parse(res.body) rescue {})
  # Only Apple's error code goes into the message: the request carried the
  # client ID and the secret, and neither may end up in a log.
  raise "Apple-Ads-Anmeldung: HTTP #{res.code} #{body['error']}".strip unless res.code == '200' && body['access_token']

  @ads_token_until = Time.now + body.fetch('expires_in', 3600).to_i - 300
  @ads_token = body['access_token']
end

# The only way to api.ads.apple.com. Returns [status, parsed body or nil].
# Paces itself by Retry-After on 429, as Apple's rate limit guide asks.
def ads_request(method, path, account: nil, body: nil)
  raise AdsWriteRefused, "#{method.to_s.upcase} #{path}" unless ads_read_only?(method, path)

  uri = URI("#{ADS_API}#{path}")
  wait = 2
  5.times do |attempt|
    req = method == :get ? Net::HTTP::Get.new(uri) : Net::HTTP::Post.new(uri)
    req['Authorization'] = "Bearer #{ads_token}"
    req['X-AP-Context'] = "adAccountId=#{account}" if account
    req['Accept'] = 'application/json'
    if body
      req['Content-Type'] = 'application/json'
      req.body = JSON.generate(body)
    end
    begin
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 20, read_timeout: 120) { |h| h.request(req) }
    rescue StandardError => e
      raise if attempt == 4

      log("  Netzwerkfehler (#{e.class}), neuer Versuch")
      sleep(wait)
      wait = [wait * 2, 16].min
      next
    end
    $stats[:requests] += 1
    code = res.code.to_i
    if (code == 429 || code >= 500) && attempt < 4
      pause = Integer(res['Retry-After'] || res['RateLimit-Reset'] || wait, exception: false)&.clamp(1, 60) || wait
      log("  Apple Ads HTTP #{code}, neuer Versuch in #{pause} s")
      sleep(pause)
      wait = [wait * 2, 16].min
      next
    end
    return [code, (JSON.parse(res.body) rescue nil)]
  end
end

def ads_detail(body)
  err = body.is_a?(Hash) ? body['error'] : nil
  return '' unless err.is_a?(Hash)

  [err['code'], err['message'], *Array(err['details']).map { |d| d['message'] }].compact.uniq.join('; ')
end

# Reports run on UTC days, like the dashboard. Each ad account otherwise has
# a timezone of its own, and the two accounts here differ.
def fetch_ads_month(account, from, to, path)
  rows = []
  offset = 0
  loop do
    code, d = ads_request(:post, '/v1/reports/apps/campaigns/query', account: account,
                          body: { timeRange: { start: from.iso8601, end: to.iso8601, timeZone: 'UTC', granularity: 'DAILY' },
                                  groupBy: ['countryOrRegion'], pagination: { offset: offset, pageSize: 1000 } })
    return :refused if code == 403
    unless code == 200
      error("Apple Ads #{account} #{from.strftime('%Y-%m')}: HTTP #{code} #{ads_detail(d)}")
      return :error
    end

    page = d.dig('result', 'rows') || []
    rows.concat(page)
    offset += page.size
    break if page.empty? || offset >= d.dig('pagination', 'totalCount').to_i
  end
  write_atomic(path, JSON.generate({ from: from.iso8601, to: to.iso8601, fetched_at: Time.now.utc.iso8601, rows: rows }))
  :fetched
end

# The ad accounts of earlier runs by id: what accounts.json kept, plus every
# archive directory it does not name. Apple's account list alone is not enough.
# On 16.12.2026 the Basic account dropped out of it (GET /v1/ad-accounts then
# answers 403) while its reports went on being served, and the page lost the
# account without a word. Kind and name are unknown for a bare directory; the
# campaign query settles the kind, see fetch_apple_ads.
def remembered_ads_accounts
  dir = File.join(RAW, 'apple-ads')
  file = File.join(dir, 'accounts.json')
  known = File.exist?(file) ? JSON.parse(File.read(file), symbolize_names: true).to_h { |a| [a[:id], a] } : {}
  Dir[File.join(dir, '*', '*.json')].sort.group_by { |f| File.basename(File.dirname(f)) }.each do |id, files|
    known[id] ||= { id: id, name: nil, features: [], created: "#{File.basename(files.first, '.json')}-01" }
  end
  known
end

# A month counts as archived only if the file reaches its last day. A file cut
# short by an outage would otherwise pass as finished a week later, and the
# missing days would never be read.
def ads_month_archived?(path, last)
  File.exist?(path) && JSON.parse(File.read(path))['to'].to_s >= last.iso8601
rescue JSON::ParserError
  false
end

# Every ad account the API user sees or once saw, App Store ones read month by
# month from the account's creation. A refused report (403) leaves the account
# marked in accounts.json, so the page shows it as unreadable rather than as
# zero.
def fetch_apple_ads
  log('Apple Ads ...')
  code, acl = ads_request(:get, '/v1/acls')
  raise "Apple Ads /v1/acls: HTTP #{code} #{ads_detail(acl)}" unless code == 200

  remembered = remembered_ads_accounts
  accounts = Array(acl.dig('result', 'acls')).map do |a|
    id = a.dig('adAccount', 'id').to_s
    past = remembered.delete(id)
    code, d = ads_request(:get, "/v1/ad-accounts/#{id}", account: id)
    unless code == 200
      error("Apple Ads Werbekonto #{id}: HTTP #{code} #{ads_detail(d)}")
      next past.merge(listed: true, report: nil) if past
    end
    r = code == 200 ? d['result'] || {} : {}
    { id: id, name: a.dig('adAccount', 'name'), features: Array(r['productFeatures']), currency: r['currency'],
      timezone: r['timezone'], created: r['creationTime'], status: r['systemStatus'], listed: true, report: nil }
  end
  accounts.concat(remembered.values.map { |a| a.merge(listed: false, report: nil) })

  states = {}
  accounts.each do |acc|
    log("  Werbekonto #{acc[:name] || acc[:id]} fehlt in Apples Kontenliste, Abruf trotzdem") unless acc[:listed]
    # Only App Store accounts ever get an archive directory, so a remembered
    # account without features is one as well.
    next unless acc[:features].any? { |f| f.start_with?('APPSTORE_APP') } || (!acc[:listed] && acc[:features].empty?)

    created =(Date.iso8601(acc[:created].to_s[0, 10]) rescue Date.new(FIRST_YEAR, 1, 1))
    month = Date.new(created.year, created.month, 1)
    yesterday = TODAY - 1
    counts = Hash.new(0)
    while month <= yesterday
      last = [month.next_month - 1, yesterday].min
      path = File.join(RAW, 'apple-ads', acc[:id], "#{month.strftime('%Y-%m')}.json")
      result = if last < TODAY - ADS_REFRESH_DAYS && ads_month_archived?(path, last)
                 :cached
               else
                 fetch_ads_month(acc[:id], month, last, path)
               end
      counts[result] += 1
      break if result == :refused

      month = month.next_month
    end
    acc[:report] = counts[:refused].positive? ? 'refused' : 'ok'
    # An account Apple neither lists nor serves is gone for good; the page says
    # so, but it must not fail the job every day from then on.
    error("Apple Ads #{acc[:name]}: Berichte verweigert (HTTP 403)") if counts[:refused].positive? && acc[:listed]
    acc[:campaigns] = fetch_ads_campaign_states(acc[:id], states)
    # Basic refuses the campaign query, Advanced answers it: enough to tell the
    # two apart when nothing else is left of an account.
    if acc[:features].empty? && %w[refused ok].include?(acc[:campaigns])
      acc[:features] = [acc[:campaigns] == 'refused' ? 'APPSTORE_APP_AUTOMATED' : 'APPSTORE_APP_MANUAL']
    end
    acc[:name] ||= acc[:campaigns] == 'refused' ? 'Apple Ads Basic' : "Apple Ads #{acc[:id]}"
    log("  #{acc[:name]}: #{counts.map { |k, v| "#{k}=#{v}" }.join(' ')}, Kampagnen #{acc[:campaigns]}")
  end
  write_atomic(File.join(RAW, 'apple-ads', 'campaigns.json'), JSON.pretty_generate(states))
  write_atomic(File.join(RAW, 'apple-ads', 'accounts.json'), JSON.pretty_generate(accounts))
end

# The state of every campaign as Apple holds it now, today's answer only. The
# reports carry a campaign's state only from the last month it was active in,
# so a campaign that is switched on but quiet would read as stale there. This
# is what tells the page whether an Advanced campaign, which bills every tap
# whether or not anybody buys, is still switched on. Basic answers 403 here
# (measured 30.11.2026), which is expected and not an error.
def fetch_ads_campaign_states(account, states)
  list = []
  offset = 0
  loop do
    code, d = ads_request(:post, '/v1/campaigns/query', account: account,
                          body: { pagination: { offset: offset, pageSize: 1000 } })
    return 'refused' if code == 403
    unless code == 200
      error("Apple Ads #{account} Kampagnen: HTTP #{code} #{ads_detail(d)}")
      return 'error'
    end

    page = Array(d['result'])
    list.concat(page.map do |c|
      { id: c['id'].to_s, name: c['name'], app: c['promotedObjectId'].to_s, status: c['status'],
        display: c['displayStatus'], deleted: c['deleted'] }
    end)
    offset += page.size
    break if page.empty? || offset >= d.dig('pagination', 'totalCount').to_i
  end
  states[account] = list
  'ok'
end

# Reads the archived months into rows of
#   [day, app, campaign, country, spend_eur, impressions, taps, installs, new_downloads]
# plus the latest known name and state per campaign. Country is '' for the
# folded rows that carry impressions only.
def aggregate_apple_ads(fx)
  path = File.join(RAW, 'apple-ads', 'accounts.json')
  return [[], {}, [], {}] unless File.exist?(path)

  accounts = JSON.parse(File.read(path))
  rows = Hash.new { |h, k| h[k] = Array.new(5, 0.0) }
  campaigns = {}
  unconverted = Hash.new(0.0)
  span = {}
  Dir[File.join(RAW, 'apple-ads', '*', '*.json')].sort.each do |file|
    account = File.basename(File.dirname(file))
    doc = JSON.parse(File.read(file))
    span[account] = [[span.dig(account, 0), doc['from']].compact.min, [span.dig(account, 1), doc['to']].compact.max]
    doc['rows'].each do |row|
      m = row['metadata']
      app = m['promotedObjectId'].to_s
      campaigns[m['id'].to_s] = { name: m['name'], app: app, account: account,
                                  status: m['displayStatus'] || m['status'], deleted: m['deleted'] }
      # Without granularity the API answers with totals only; DAILY is always
      # asked for, so this is just the safe reading of a one-day answer.
      metrics = row['granularMetrics'] || [(row['totalMetrics'] || {}).merge('date' => doc['from'])]
      metrics.each do |g|
        # Days without any activity come back as a bare date.
        next unless g['localSpend'] || g['impressions']

        day = g['date'].to_s[0, 10]
        v = rows[[day, app, m['id'].to_s, m['countryOrRegion'].to_s]]
        spend = g.dig('localSpend', 'amount').to_f
        currency = g.dig('localSpend', 'currency') || 'EUR'
        amount = spend.zero? ? 0.0 : eur(fx, spend, currency, Date.iso8601(day))
        if amount then v[0] += amount else unconverted[currency] += spend end
        v[1] += g['impressions'].to_i
        v[2] += g['taps'].to_i
        v[3] += g['totalInstalls'].to_i
        v[4] += g['totalNewDownloads'].to_i
      end
    end
  rescue StandardError => e
    error("Apple Ads #{File.basename(file)}: #{e.message}")
  end
  # Today's state wins over the one from the reports, and a campaign that is
  # switched on without any activity yet appears too. `state` is Apple's switch
  # (ENABLED or PAUSED); it is missing where the account refuses the query.
  live = File.join(RAW, 'apple-ads', 'campaigns.json')
  if File.exist?(live)
    JSON.parse(File.read(live)).each do |account, list|
      list.each do |c|
        m = campaigns[c['id']] ||= { name: c['name'], app: c['app'], account: account, status: nil, deleted: false }
        m.merge!(name: c['name'], state: c['status'], deleted: c['deleted'] || false)
        m[:status] = c['display'] if c['display']
      end
    end
  end
  # Nine rows in ten are a country with a few impressions and nothing else.
  # Those fold into one row per day and campaign without a country, which
  # keeps data.json small; the archive keeps them per country.
  folded = Hash.new { |h, k| h[k] = Array.new(5, 0.0) }
  rows.each do |(day, app, campaign, cc), v|
    quiet = v[0].zero? && v[2].zero? && v[3].zero?
    key = [day, app, campaign, quiet ? '' : cc]
    folded[key] = folded[key].zip(v).map(&:sum)
  end
  kinds = { 'APPSTORE_APP_MANUAL' => 'Advanced', 'APPSTORE_APP_AUTOMATED' => 'Basic' }
  accounts = accounts.select { |a| a['features'].any? { |f| f.start_with?('APPSTORE_APP') } }.map do |a|
    { id: a['id'], name: a['name'], kind: a['features'].filter_map { |f| kinds[f] }.first, report: a['report'],
      campaigns: a['campaigns'], currency: a['currency'], from: span.dig(a['id'], 0), to: span.dig(a['id'], 1) }
  end
  out = folded.sort.map { |(day, app, campaign, cc), v| [day, app, campaign, cc, v[0].round(4), *v[1, 4].map(&:to_i)] }
  [out, campaigns, accounts, unconverted.transform_values { |x| x.round(2) }]
end

# --- Customer reviews ---------------------------------------------------------

# Written reviews with the developer response, if there is one. The job only
# reads them; replying happens in App Store Connect, which the page links to.
# The whole list is fetched on every run, because reviews get edited and
# deleted and responses change state, and a few hundred reviews are a handful
# of requests.
def fetch_reviews(apps)
  log('Rezensionen ...')
  apps.each do |app|
    path = "/v1/apps/#{app[:id]}/customerReviews?limit=200&sort=-createdDate&include=response"
    data = []
    included = []
    while path
      page = api_json(path)
      data.concat(page['data'] || [])
      included.concat(page['included'] || [])
      path = page.dig('links', 'next')
    end
    write_atomic(File.join(RAW, 'reviews', "#{app[:id]}.json"),
                 JSON.generate({ fetched_at: Time.now.utc.iso8601, data: data, included: included }))
    $stats[:reviews] += data.size
  rescue StandardError => e
    error("Rezensionen #{app[:name]}: #{e.message}")
  end
  log("  #{$stats[:reviews]} Rezensionen")
end

# Reviews carry ISO 3166 alpha-3 territories, the sales reports alpha-2; the
# page and Intl.DisplayNames work with alpha-2. These are App Store Connect's
# 175 territories (GET /v1/territories); an unknown code passes through as is.
TERRITORY_ALPHA2 = %w[
  AFG:AF AGO:AO AIA:AI ALB:AL ARE:AE ARG:AR ARM:AM ATG:AG AUS:AU AUT:AT AZE:AZ BEL:BE BEN:BJ BFA:BF
  BGR:BG BHR:BH BHS:BS BIH:BA BLR:BY BLZ:BZ BMU:BM BOL:BO BRA:BR BRB:BB BRN:BN BTN:BT BWA:BW CAN:CA
  CHE:CH CHL:CL CHN:CN CIV:CI CMR:CM COD:CD COG:CG COL:CO CPV:CV CRI:CR CYM:KY CYP:CY CZE:CZ DEU:DE
  DMA:DM DNK:DK DOM:DO DZA:DZ ECU:EC EGY:EG ESP:ES EST:EE FIN:FI FJI:FJ FRA:FR FSM:FM GAB:GA GBR:GB
  GEO:GE GHA:GH GMB:GM GNB:GW GRC:GR GRD:GD GTM:GT GUY:GY HKG:HK HND:HN HRV:HR HUN:HU IDN:ID IND:IN
  IRL:IE IRQ:IQ ISL:IS ISR:IL ITA:IT JAM:JM JOR:JO JPN:JP KAZ:KZ KEN:KE KGZ:KG KHM:KH KNA:KN KOR:KR
  KWT:KW LAO:LA LBN:LB LBR:LR LBY:LY LCA:LC LKA:LK LTU:LT LUX:LU LVA:LV MAC:MO MAR:MA MDA:MD MDG:MG
  MDV:MV MEX:MX MKD:MK MLI:ML MLT:MT MMR:MM MNE:ME MNG:MN MOZ:MZ MRT:MR MSR:MS MUS:MU MWI:MW MYS:MY
  NAM:NA NER:NE NGA:NG NIC:NI NLD:NL NOR:NO NPL:NP NRU:NR NZL:NZ OMN:OM PAK:PK PAN:PA PER:PE PHL:PH
  PLW:PW PNG:PG POL:PL PRT:PT PRY:PY QAT:QA ROU:RO RUS:RU RWA:RW SAU:SA SEN:SN SGP:SG SLB:SB SLE:SL
  SLV:SV SRB:RS STP:ST SUR:SR SVK:SK SVN:SI SWE:SE SWZ:SZ SYC:SC TCA:TC TCD:TD THA:TH TJK:TJ TKM:TM
  TON:TO TTO:TT TUN:TN TUR:TR TWN:TW TZA:TZ UGA:UG UKR:UA URY:UY USA:US UZB:UZ VCT:VC VEN:VE VGB:VG
  VNM:VN VUT:VU XKS:XK YEM:YE ZAF:ZA ZMB:ZM ZWE:ZW
].to_h { |pair| pair.split(':') }.freeze

def utc_iso(stamp) = stamp && Time.iso8601(stamp).utc.iso8601

def aggregate_reviews
  out = []
  Dir[File.join(RAW, 'reviews', '*.json')].sort.each do |path|
    app = File.basename(path, '.json')
    doc = JSON.parse(File.read(path))
    responses = Array(doc['included']).select { |i| i['type'] == 'customerReviewResponses' }
                                      .to_h { |i| [i['id'], i['attributes'] || {}] }
    doc['data'].each do |r|
      a = r['attributes'] || {}
      resp = responses[r.dig('relationships', 'response', 'data', 'id')]
      out << { id: r['id'], app: app, cc: TERRITORY_ALPHA2.fetch(a['territory'].to_s, a['territory']),
               rating: a['rating'].to_i, title: a['title'], body: a['body'], nickname: a['reviewerNickname'],
               created: utc_iso(a['createdDate']),
               response: resp && { state: resp['state'], modified: utc_iso(resp['lastModifiedDate']) } }
    end
  rescue StandardError => e
    error("Rezensionen #{File.basename(path)}: #{e.message}")
  end
  out.sort_by { |r| r[:created].to_s }.reverse
end

# --- Star ratings per storefront ----------------------------------------------

# App Store Connect has an API for written reviews only, not for the star
# ratings without text, which are most of them. The public iTunes lookup has
# the average and the count per storefront, one request per country for all
# apps at once. Asked only for countries the sales archive has seen, since a
# rating needs a download first. The lookup allows roughly 20 requests a
# minute, hence the pause.
ITUNES_LOOKUP = 'https://itunes.apple.com/lookup'
LOOKUP_PAUSE = Float(ENV.fetch('LOOKUP_PAUSE', '3'))

def fetch_ratings(apps, countries)
  log("Sternebewertungen (#{countries.size} Länder) ...")
  ids = apps.map { |a| a[:id] }.join(',')
  snapshot = {}
  countries.sort.each_with_index do |cc, i|
    sleep(LOOKUP_PAUSE) if i.positive?
    query = URI.encode_www_form(id: ids, country: cc.downcase, entity: 'software')
    code, body = http_get("#{ITUNES_LOOKUP}?#{query}", auth: false)
    if code != 200
      error("Sternebewertungen #{cc}: HTTP #{code}")
      next
    end
    snapshot[cc] = Array(JSON.parse(body)['results']).each_with_object({}) do |r, h|
      n = r['userRatingCount'].to_i
      h[r['trackId'].to_s] = [r['averageUserRating'].to_f.round(2), n] if n.positive?
    end
  rescue StandardError => e
    error("Sternebewertungen #{cc}: #{e.message}")
  end
  return if snapshot.empty?

  write_atomic(File.join(RAW, 'ratings', "#{TODAY.iso8601}.json"), JSON.generate(snapshot))
end

# The latest average and count per country and app, plus every change of the
# count between two snapshots of the same country, which is what "new ratings
# in the period" is made of. A country missing from one day's snapshot (a
# failed request) is compared with its last known state instead of with zero.
def aggregate_ratings
  files = Dir[File.join(RAW, 'ratings', '*.json')].sort
  last = {}
  changes = []
  files.each do |path|
    day = File.basename(path, '.json')
    JSON.parse(File.read(path)).each do |cc, apps|
      if last.key?(cc)
        (apps.keys | last[cc].keys).each do |app|
          diff = apps.dig(app, 1).to_i - last[cc].dig(app, 1).to_i
          changes << [day, cc, app, diff] unless diff.zero?
        end
      end
      last[cc] = apps
    end
  rescue StandardError => e
    error("Sternebewertungen #{File.basename(path)}: #{e.message}")
  end
  latest = last.flat_map { |cc, apps| apps.map { |app, (avg, n)| [cc, app, avg, n] } }.sort
  { from: files.first&.then { |f| File.basename(f, '.json') }, to: files.last&.then { |f| File.basename(f, '.json') },
    latest: latest, changes: changes }
end

# --- Aggregation --------------------------------------------------------------

# Product type identifiers from Apple's sales report reference. The platform
# comes from the Device column instead: with Universal Purchase a Mac download
# of an iOS app arrives as type 1F with device "Desktop". "1-B" is an app
# bundle purchase; it carries the bundle's own Apple ID and is kept as an entry
# of its own, since its proceeds are not split across the member apps.
FIRST = %w[1 1F 1T 1E 1EP 1EU F1 1-B].freeze
REDOWNLOAD = %w[3 3F 3T F3].freeze
UPDATE = %w[7 7F 7T F7].freeze
IAP = %w[IA1 IA9 IAY IAC FI1 IA1-M IA9-M IAY-M].freeze

def platform(device)
  case device.to_s
  when 'Desktop' then :mac
  when /iPhone|iPad|iPod/ then :ios
  else :other
  end
end

def parse_tsv(text)
  rows = text.lines.map { |l| l.chomp.split("\t", -1) }
  head = rows.shift || []
  [head, rows]
end

# Reads one sales report into rows of
#   [day, app_id, country, ios, mac, other, redownloads, updates, iap, promo, proceeds_eur,
#    refunds, refunds_eur]
# keyed by the report's own Begin Date for daily reports.
#
# A refund arrives as negative units on the day Apple books it, not on the day
# of the purchase. It is counted apart, so downloads and purchases stay gross
# instead of dipping below zero on a refund day; proceeds stay net, as paid.
def sales_rows(text, fx, sku_to_app, fallback_day)
  head, rows = parse_tsv(text)
  col = ->(n) { head.index(n) }
  c = %w[SKU Product\ Type\ Identifier Units Developer\ Proceeds Country\ Code Currency\ of\ Proceeds
         Apple\ Identifier Promo\ Code Parent\ Identifier Device Begin\ Date].to_h { |n| [n, col.(n)] }
  missing = c.select { |_, v| v.nil? }.keys
  raise "Spalten fehlen: #{missing.join(', ')}" unless missing.empty?

  out = Hash.new { |h, k| h[k] = Array.new(10, 0.0) }
  unconverted = Hash.new(0.0)
  rows.each do |r|
    next if r.size < head.size - 2

    type = r[c['Product Type Identifier']].strip
    units = r[c['Units']].to_i
    app = if IAP.include?(type)
            sku_to_app[r[c['Parent Identifier']].strip]
          else
            r[c['Apple Identifier']].strip
          end
    next if app.nil? || app.empty?

    day = (Date.strptime(r[c['Begin Date']], '%m/%d/%Y') rescue fallback_day)
    key = [day.iso8601, app, r[c['Country Code']].strip]
    v = out[key]
    if units.negative?
      v[8] -= units
    elsif FIRST.include?(type)
      v[{ ios: 0, mac: 1, other: 2 }[platform(r[c['Device']])]] += units
      v[6] += units unless r[c['Promo Code']].strip.empty?
    elsif REDOWNLOAD.include?(type) then v[3] += units
    elsif UPDATE.include?(type) then v[4] += units
    elsif IAP.include?(type) then v[5] += units
    end
    proceeds = units * r[c['Developer Proceeds']].to_f
    next if proceeds.zero?

    currency = r[c['Currency of Proceeds']].strip
    amount = eur(fx, proceeds, currency, day)
    if amount
      v[7] += amount
      v[9] -= amount if units.negative?
    else
      unconverted[currency] += proceeds
    end
  end
  [out, unconverted]
end

# What the sales reports know about the catalogue: SKU -> app, in-app purchase
# -> parent app (finance reports list an in-app purchase under its own ID),
# and titles for IDs the apps endpoint does not return, such as bundles.
def collect_catalog
  sku_to_app = {}
  iap_rows = []
  titles = {}
  bundles = []
  Dir[File.join(RAW, 'sales', '{daily,yearly}', '*.tsv.gz')].sort.each do |path|
    head, rows = parse_tsv(gunzip(File.binread(path)))
    c = %w[SKU Apple\ Identifier Product\ Type\ Identifier Parent\ Identifier Title].to_h { |n| [n, head.index(n)] }
    next if c.values.any?(&:nil?)

    rows.each do |r|
      next if r.size < head.size - 2

      type, id = r[c['Product Type Identifier']].strip, r[c['Apple Identifier']].strip
      if IAP.include?(type)
        iap_rows << [id, r[c['Parent Identifier']].strip]
      else
        sku_to_app[r[c['SKU']].strip] = id
        titles[id] = r[c['Title']].strip
        bundles << id if type == '1-B'
      end
    end
  end
  iap_to_app = iap_rows.to_h { |id, parent| [id, sku_to_app[parent]] }.compact
  { sku_to_app: sku_to_app, iap_to_app: iap_to_app, titles: titles, bundles: bundles.uniq }
end

def aggregate_sales(fx, sku_to_app)
  daily = {}
  unconverted = Hash.new(0.0)
  daily_days = []
  Dir[File.join(RAW, 'sales', 'daily', '*.{tsv.gz,none}')].sort.each do |path|
    day = Date.iso8601(File.basename(path)[0, 10])
    daily_days << day
    next if path.end_with?('.none')

    rows, unc = sales_rows(gunzip(File.binread(path)), fx, sku_to_app, day)
    daily.merge!(rows) { |_, a, b| a.zip(b).map(&:sum) }
    unc.each { |k, v| unconverted[k] += v }
  rescue StandardError => e
    error("#{File.basename(path)}: #{e.message}")
  end

  # Yearly totals minus the archived days of the same year leave what happened
  # before the archive started. A yearly report does not split by day, so its
  # rows carry the year's first day and are summed per app.
  residual = Hash.new { |h, k| h[k] = Array.new(10, 0.0) }
  Dir[File.join(RAW, 'sales', 'yearly', '*.tsv.gz')].sort.each do |path|
    year = File.basename(path)[0, 4].to_i
    rows, = sales_rows(gunzip(File.binread(path)), fx, sku_to_app, Date.new(year, 1, 1))
    rows.each { |(_, app, _), v| residual[[year, app]] = residual[[year, app]].zip(v).map(&:sum) }
    daily.each do |(d, app, _), v|
      next unless d.start_with?(year.to_s)

      residual[[year, app]] = residual[[year, app]].zip(v).map { |a, b| a - b }
    end
  rescue StandardError => e
    error("#{File.basename(path)}: #{e.message}")
  end
  [daily, residual, unconverted, daily_days]
end

def aggregate_finance(fx, iap_to_app)
  periods = []
  Dir[File.join(RAW, 'finance', '*_FINANCE_DETAIL_Z1.tsv.gz')].sort.each do |path|
    key = File.basename(path)[0, 7]
    lines = gunzip(File.binread(path)).lines.map { |l| l.chomp.split("\t", -1) }
    start = Date.strptime(lines.find { |l| l[0] == 'Start Date' }[1], '%m/%d/%Y')
    finish = Date.strptime(lines.find { |l| l[0] == 'End Date' }[1], '%m/%d/%Y')
    hi = lines.index { |l| l[0] == 'Transaction Date' }
    head = lines[hi]
    c = %w[Apple\ Identifier Quantity Extended\ Partner\ Share Partner\ Share\ Currency Country\ of\ Sale].to_h { |n| [n, head.index(n)] }
    apps = Hash.new { |h, k| h[k] = { units: 0, eur: 0.0 } }
    unconverted = Hash.new(0.0)
    lines[(hi + 1)..].each do |r|
      break if r.size < head.size - 2 || r[0].to_s.empty?

      amount = r[c['Extended Partner Share']].to_f
      currency = r[c['Partner Share Currency']].strip
      # Converted at the period's last day: close to when Apple fixes its
      # rates for the payout, without pretending to know them.
      value = eur(fx, amount, currency, finish)
      id = r[c['Apple Identifier']].strip
      a = apps[iap_to_app[id] || id]
      a[:units] += r[c['Quantity']].to_i
      if value then a[:eur] += value else unconverted[currency] += amount end
    end
    periods << { key: key, start: start.iso8601, end: finish.iso8601,
                 apps: apps.transform_values { |v| { units: v[:units], eur: v[:eur].round(2) } },
                 unconverted: unconverted.transform_values { |v| v.round(2) } }
  rescue StandardError => e
    error("#{File.basename(path)}: #{e.message}")
  end
  periods.sort_by { |p| p[:start] }
end

# Analytics CSVs are summed per day, app and a few dimensions. The column names
# are looked up by header, and a report whose header lacks one is reported in
# meta instead of guessed. When several instances cover the same day (the
# snapshot and the ongoing request overlap), the latest processing date wins.
ANALYTICS_DIMENSIONS = {
  'app-downloads-standard' => ['Download Type', 'Source Type'],
  'app-downloads-detailed' => ['Download Type', 'Source Type', 'Source Info', 'Campaign'],
  'app-store-discovery-and-engagement-standard' => ['Event', 'Source Type'],
  'app-store-discovery-and-engagement-detailed' => ['Event', 'Campaign'],
  'app-store-installation-and-deletion-standard' => ['Event', 'Download Type'],
  'app-sessions-standard' => ['Device']
}.freeze
# The column that is summed. "Unique Devices" never is: the same device shows
# up on many days.
ANALYTICS_COUNT = Hash.new('Counts').merge('app-sessions-standard' => 'Sessions').freeze

def aggregate_analytics
  out = []
  notes = []
  files = Dir[File.join(RAW, 'analytics', '*', '*', '*.csv.gz')]
  files.group_by { |f| f.split('/')[-3, 2] }.each do |(app, report), paths|
    dims = ANALYTICS_DIMENSIONS[report]
    next unless dims

    by_day = {}
    paths.sort.each do |path|
      text = gunzip(File.binread(path))
      sep = text.lines.first.to_s.include?("\t") ? "\t" : ','
      rows = text.lines.map { |l| l.chomp.split(sep, -1).map { |v| v.delete('"') } }
      head = rows.shift || []
      date_i, count_i = head.index('Date'), head.index(ANALYTICS_COUNT[report])
      dim_i = dims.map { |d| head.index(d) }
      if date_i.nil? || count_i.nil? || dim_i.any?(&:nil?)
        notes << "#{report}: Spalten #{head.first(20).join(', ')}"
        break
      end
      rows.group_by { |r| r[date_i] }.each do |day, rs|
        by_day[day] = rs.group_by { |r| dim_i.map { |i| r[i] } }.transform_values { |g| g.sum { |r| r[count_i].to_i } }
      end
    rescue StandardError => e
      notes << "#{File.basename(path)}: #{e.message}"
    end
    by_day.each do |day, groups|
      groups.each { |dim, n| out << [day, app, report, *dim, n] }
    end
  end
  [out.sort, notes.uniq, files.size]
end

# --- Main ---------------------------------------------------------------------

def main
  FileUtils.mkdir_p([RAW, SITE])
  apps = api_all('/v1/apps?fields[apps]=name,bundleId&limit=200').map do |a|
    { id: a['id'], name: a.dig('attributes', 'name'), bundle_id: a.dig('attributes', 'bundleId') }
  end
  write_atomic(File.join(RAW, 'apps.json'), JSON.pretty_generate(apps))
  log("#{apps.size} Apps")

  steps = [-> { fetch_all_sales }, -> { fetch_all_finance }, -> { fetch_fx }, -> { fetch_analytics(apps) },
           -> { fetch_apple_ads }, -> { fetch_reviews(apps) }]
  steps.each do |step|
    step.call
  rescue StandardError => e
    error("#{e.class}: #{e.message}")
  end

  log('Rechne data.json ...')
  fx = load_fx
  catalog = collect_catalog
  daily, residual, unconverted, daily_days = aggregate_sales(fx, catalog[:sku_to_app])
  begin
    fetch_ratings(apps, daily.keys.map { |(_, _, cc)| cc }.uniq.reject(&:empty?))
  rescue StandardError => e
    error("#{e.class}: #{e.message}")
  end
  finance = aggregate_finance(fx, catalog[:iap_to_app])
  analytics, analytics_notes, analytics_files = aggregate_analytics
  ads, ads_campaigns, ads_accounts, ads_unconverted = aggregate_apple_ads(fx)
  reviews = aggregate_reviews
  ratings = aggregate_ratings

  # Entries are ordered by the first day they show up in any report, so a new
  # app is appended and never takes over the colour of an existing one. Apps
  # without any data yet come last and get no colour.
  # A residual that is only proceeds is conversion noise (the yearly report is
  # converted at one rate, the days at their own), not activity before the
  # archive, and would otherwise move first_seen and with it the colours.
  residual.select! { |_, v| [*v[0, 7], v[8]].any? { |n| n.round != 0 } }
  first_seen = {}
  seen = ->(id, day) { first_seen[id] = [first_seen[id], day].compact.min }
  residual.each_key { |(year, app)| seen.(app, "#{year}-01-01") }
  daily.each_key { |(day, app, _)| seen.(app, day) }
  finance.each { |p| p[:apps].each_key { |app| seen.(app, p[:start]) } }
  known = apps.to_h { |a| [a[:id], a[:name]] }
  entries = (known.keys | first_seen.keys).map do |id|
    { id: id, name: known[id] || catalog[:titles][id] || id, first_seen: first_seen[id],
      bundle: catalog[:bundles].include?(id) }
  end
  entries.sort_by! { |e| [e[:first_seen] || '9999', e[:id].to_i] }

  data = {
    meta: {
      generated_at: Time.now.utc.iso8601,
      daily_from: daily_days.min&.iso8601,
      daily_to: daily_days.max&.iso8601,
      fx_latest: fx[:days].last,
      fixed_costs_eur_per_year: FIXED_COSTS_EUR_PER_YEAR,
      unconverted_daily: unconverted.transform_values { |v| v.round(2) },
      analytics_files: analytics_files,
      analytics_notes: analytics_notes,
      ads_unconverted: ads_unconverted,
      errors: $errors,
      requests: $stats[:requests]
    },
    apps: entries,
    # [day, app, country, ios, mac, other, redownloads, updates, iap, promo, proceeds_eur, refunds, refunds_eur]
    daily: daily.sort.map { |(d, app, cc), v| [d, app, cc, *v[0, 7].map(&:to_i), v[7].round(2), v[8].to_i, v[9].round(2)] },
    # [year, app, ios, mac, other, redownloads, updates, iap, promo, proceeds_eur, refunds, refunds_eur]
    before_archive: residual.sort.map { |(year, app), v| [year, app, *v[0, 7].map(&:round), v[7].round(2), v[8].round, v[9].round(2)] },
    finance: finance,
    # [day, app, report, dimension values..., count]
    analytics: analytics,
    # [day, app, campaign, country, spend_eur, impressions, taps, installs, new_downloads]
    ads: ads,
    ads_campaigns: ads_campaigns,
    ads_accounts: ads_accounts,
    reviews: reviews,
    # latest: [country, app, average, count]; changes: [day, country, app, count difference]
    ratings: ratings
  }
  write_atomic(File.join(SITE, 'data.json'), JSON.generate(data))
  log("Fertig: #{data[:daily].size} Tageszeilen, #{finance.size} Abrechnungen, #{ads.size} Apple-Ads-Zeilen, " \
      "#{reviews.size} Rezensionen, #{ratings[:latest].size} Sternezeilen, " \
      "#{$stats[:requests]} Anfragen, #{$errors.size} Fehler")
  exit(1) unless $errors.empty?
end

main if $PROGRAM_NAME == __FILE__
