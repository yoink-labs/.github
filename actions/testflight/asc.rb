#!/usr/bin/ruby
# Tiny App Store Connect API client for the Yoink TestFlight pipeline.
# Uses only Ruby's standard library (macOS /usr/bin/ruby): no gems, no fastlane.
# Reads ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH from the environment.
# Never prints the key or the token. Never touches App Store review endpoints
# (appStoreVersionSubmissions / reviewSubmissions); the only review it can
# submit is TestFlight beta review (betaAppReviewSubmissions).
require 'net/http'
require 'json'
require 'openssl'
require 'base64'
require 'uri'

# macOS /usr/bin/ruby follows the process locale. The self-hosted runner
# often has none (US-ASCII), so What's New text with an em dash or other
# non-ASCII crashes in JSON.generate. Force UTF-8 for all file and JSON IO.
Encoding.default_external = Encoding::UTF_8
Encoding.default_internal = Encoding::UTF_8

API = 'https://api.appstoreconnect.apple.com'.freeze

class AscError < StandardError
  attr_reader :status, :body
  def initialize(status, body)
    @status = status; @body = body
    super("HTTP #{status}: #{summary}")
  end
  def summary
    errs = (JSON.parse(body)['errors'] rescue nil) || []
    errs.map { |e| [e['code'], e['title'], e['detail']].compact.join(' - ') }.join('; ')[0, 800]
  rescue StandardError
    body.to_s[0, 300]
  end
end

def b64url(s) Base64.urlsafe_encode64(s).delete('=') end

def token
  return @token if @token && @token_exp > Time.now.to_i + 60
  key = OpenSSL::PKey::EC.new(File.read(ENV.fetch('ASC_KEY_PATH')))
  now = Time.now.to_i
  @token_exp = now + 15 * 60
  header = { alg: 'ES256', kid: ENV.fetch('ASC_KEY_ID'), typ: 'JWT' }
  claims = { iss: ENV.fetch('ASC_ISSUER_ID'), iat: now, exp: @token_exp, aud: 'appstoreconnect-v1' }
  input = "#{b64url(header.to_json)}.#{b64url(claims.to_json)}"
  der = key.dsa_sign_asn1(OpenSSL::Digest::SHA256.digest(input))
  rs = OpenSSL::ASN1.decode(der).value.map { |i| i.value.to_s(2).rjust(32, "\x00") }.join
  @token = "#{input}.#{b64url(rs)}"
end

def req(method, path, body = nil, tries = 5)
  uri = URI(path.start_with?('http') ? path : API + path)
  klass = { get: Net::HTTP::Get, post: Net::HTTP::Post, patch: Net::HTTP::Patch }.fetch(method)
  r = klass.new(uri)
  r['Authorization'] = "Bearer #{token}"
  r['Content-Type'] = 'application/json'
  r.body = body.to_json if body
  res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 120) { |h| h.request(r) }
  code = res.code.to_i
  if (code == 429 || code >= 500) && tries > 1
    sleep(10); return req(method, path, body, tries - 1)
  end
  raise AscError.new(code, res.body) unless code.between?(200, 299)
  res.body.to_s.empty? ? {} : JSON.parse(res.body)
end

def get_all(path)
  out = []; nxt = path
  while nxt
    page = req(:get, nxt); out.concat(page['data'] || []); nxt = page.dig('links', 'next')
  end
  out
end

def q(s) URI.encode_www_form_component(s) end

def app_id(bundle)
  apps = req(:get, "/v1/apps?filter[bundleId]=#{q(bundle)}&limit=5")['data']
  app = apps.find { |a| a.dig('attributes', 'bundleId') == bundle }
  app && app['id']
end

def max_build(app)
  builds = get_all("/v1/builds?filter[app]=#{q(app)}&limit=200&fields[builds]=version")
  builds.map { |b| b.dig('attributes', 'version').to_s[/\A\d+/].to_i }.max || 0
end

def find_build(app, ver, num)
  path = "/v1/builds?filter[app]=#{q(app)}&filter[version]=#{q(num)}" \
         "&filter[preReleaseVersion.version]=#{q(ver)}&filter[preReleaseVersion.platform]=IOS&limit=5"
  req(:get, path)['data'].first
end

def wait_build(app, ver, num, timeout_min)
  deadline = Time.now + timeout_min.to_i * 60
  loop do
    b = find_build(app, ver, num)
    state = b && b.dig('attributes', 'processingState')
    $stderr.puts "  #{Time.now.strftime('%H:%M:%S')} build #{ver} (#{num}): #{state || 'not visible yet'}"
    return b['id'] if state == 'VALID'
    abort "Build #{num} processing ended as #{state}. Check the App Store Connect email for ITMS errors." if %w[FAILED INVALID].include?(state)
    abort "Timed out waiting for build #{num} to process." if Time.now > deadline
    sleep 30
  end
end

def groups(app) get_all("/v1/apps/#{app}/betaGroups?limit=200") end
def group_named(app, name) groups(app).find { |g| g.dig('attributes', 'name') == name } end

def ensure_groups(app, internal, external)
  have = groups(app).map { |g| g.dig('attributes', 'name') }
  [[internal, true], [external, false]].each do |name, is_internal|
    next if name.to_s.empty? || have.include?(name)
    attrs = { name: name, isInternalGroup: is_internal }
    attrs[:hasAccessToAllBuilds] = true if is_internal
    req(:post, '/v1/betaGroups', data: { type: 'betaGroups', attributes: attrs,
        relationships: { app: { data: { type: 'apps', id: app } } } })
    $stderr.puts "  created #{is_internal ? 'internal' : 'external'} group \"#{name}\""
  end
end

def set_notes(build, file)
  text = File.read(file).dup.force_encoding('UTF-8').scrub[0, 4000]
  locs = req(:get, "/v1/builds/#{build}/betaBuildLocalizations")['data']
  en = locs.find { |l| l.dig('attributes', 'locale') == 'en-US' }
  if en
    req(:patch, "/v1/betaBuildLocalizations/#{en['id']}",
        data: { type: 'betaBuildLocalizations', id: en['id'], attributes: { whatsNew: text } })
  else
    req(:post, '/v1/betaBuildLocalizations',
        data: { type: 'betaBuildLocalizations', attributes: { locale: 'en-US', whatsNew: text },
                relationships: { build: { data: { type: 'builds', id: build } } } })
  end
end

def add_to_group(group, build)
  req(:post, "/v1/betaGroups/#{group['id']}/relationships/builds", data: [{ type: 'builds', id: build }])
end

def distribute(app, build, internal, external, notes, submit_external)
  set_notes(build, notes)
  attrs = req(:get, "/v1/builds/#{build}")['data']['attributes']
  if attrs['usesNonExemptEncryption'].nil?
    if ENV['ASC_DECLARE_NO_NON_EXEMPT_ENCRYPTION'] == '1'
      req(:patch, "/v1/builds/#{build}", data: { type: 'builds', id: build, attributes: { usesNonExemptEncryption: false } })
      $stderr.puts '  export compliance: declared no non-exempt encryption (runner setting)'
    else
      $stderr.puts '::warning::Export compliance is unanswered, so testers cannot install yet. Add ITSAppUsesNonExemptEncryption to Info.plist.'
    end
  end
  detail = req(:get, "/v1/builds/#{build}/buildBetaDetail")['data']
  if detail && detail.dig('attributes', 'autoNotifyEnabled') == false
    req(:patch, "/v1/buildBetaDetails/#{detail['id']}",
        data: { type: 'buildBetaDetails', id: detail['id'], attributes: { autoNotifyEnabled: true } })
  end

  ig = group_named(app, internal) or abort "Internal group \"#{internal}\" not found."
  if ig.dig('attributes', 'hasAccessToAllBuilds')
    $stderr.puts "  internal: \"#{internal}\" gets every build automatically"
  else
    add_to_group(ig, build); $stderr.puts "  internal: added to \"#{internal}\""
  end
  return 0 if submit_external != '1'

  begin
    eg = group_named(app, external) or raise "External group \"#{external}\" not found."
    add_to_group(eg, build)
    $stderr.puts "  external: added to \"#{external}\""
    sub = (req(:get, "/v1/builds/#{build}/betaAppReviewSubmission")['data'] rescue nil)
    if sub
      $stderr.puts "  external: beta review already #{sub.dig('attributes', 'betaReviewState')}"
    else
      res = req(:post, '/v1/betaAppReviewSubmissions',
                data: { type: 'betaAppReviewSubmissions',
                        relationships: { build: { data: { type: 'builds', id: build } } } })
      $stderr.puts "  external: TestFlight beta review #{res.dig('data', 'attributes', 'betaReviewState')}"
    end
    0
  rescue AscError, RuntimeError => e
    # Typical causes: another build of this version is still in beta review,
    # the 6-submissions-per-24h limit, or missing Beta App Review info.
    $stderr.puts "::warning::External step skipped: #{e.message}"
    10
  end
end

def register_bundle(bundle, name)
  have = req(:get, "/v1/bundleIds?filter[identifier]=#{q(bundle)}")['data']
  return $stderr.puts("  bundle id #{bundle} already registered") if have.any? { |b| b.dig('attributes', 'identifier') == bundle }
  req(:post, '/v1/bundleIds', data: { type: 'bundleIds', attributes: { identifier: bundle, name: name, platform: 'IOS' } })
  $stderr.puts "  registered bundle id #{bundle}"
end

# Beta App Review info (needed once per app before the first external build).
def review_info(app, email, first, last, phone, feedback_email, description)
  req(:patch, "/v1/betaAppReviewDetails/#{app}",
      data: { type: 'betaAppReviewDetails', id: app,
              attributes: { contactEmail: email, contactFirstName: first, contactLastName: last,
                            contactPhone: phone, demoAccountRequired: false } })
  locs = req(:get, "/v1/apps/#{app}/betaAppLocalizations")['data']
  en = locs.find { |l| l.dig('attributes', 'locale') == 'en-US' }
  attrs = { feedbackEmail: feedback_email, description: description }
  if en
    req(:patch, "/v1/betaAppLocalizations/#{en['id']}", data: { type: 'betaAppLocalizations', id: en['id'], attributes: attrs })
  else
    req(:post, '/v1/betaAppLocalizations',
        data: { type: 'betaAppLocalizations', attributes: attrs.merge(locale: 'en-US'),
                relationships: { app: { data: { type: 'apps', id: app } } } })
  end
  $stderr.puts '  beta review contact + test info set'
end

begin
  cmd, *a = ARGV
  case cmd
  when 'app-id'        then (id = app_id(a[0])) ? puts(id) : exit(3)
  when 'max-build'     then puts max_build(a[0])
  when 'wait-build'    then puts wait_build(a[0], a[1], a[2], a[3] || 60)
  when 'ensure-groups' then ensure_groups(a[0], a[1], a[2])
  when 'distribute'    then exit distribute(*a[0, 6])
  when 'register-bundle' then register_bundle(a[0], a[1])
  when 'review-info'   then review_info(*a[0, 7])
  when 'apps'          then req(:get, '/v1/apps?limit=200')['data'].each { |x| puts [x['id'], x.dig('attributes', 'bundleId'), x.dig('attributes', 'name')].join("\t") }
  else abort 'usage: asc.rb app-id|max-build|wait-build|ensure-groups|distribute|register-bundle|review-info|apps ...'
  end
rescue AscError => e
  abort "App Store Connect API error: #{e.message}"
end
