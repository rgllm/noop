#!/usr/bin/env ruby
# frozen_string_literal: true

# Minimal App Store Connect API client for the personal-fork TestFlight workflow
# (docs/PERSONAL_FORK.md). Ruby standard library only: it ships on every macOS and Ubuntu runner.
#
# Auth: ASC_KEY_PATH (.p8), ASC_KEY_ID, ASC_ISSUER_ID.
#
#   asc.rb app-id BUNDLE_ID
#   asc.rb next-build-number APP_ID
#   asc.rb wait-processed APP_ID VERSION BUILD_NUMBER   # prints the build id once VALID
#   asc.rb finalize BUILD_ID WHAT_TO_TEST               # export compliance + "What to Test"
#   asc.rb ensure-group APP_ID GROUP_NAME               # internal group, gets every build
#   asc.rb wait-available BUILD_ID                      # internal testers can install it
#   asc.rb expiry-check APP_ID MIN_DAYS                 # fail when the newest build expires soon

require "base64"
require "json"
require "net/http"
require "openssl"
require "time"

API = "https://api.appstoreconnect.apple.com"

def fail!(message)
  warn "::error::#{message}"
  exit 1
end

def b64url(bytes)
  Base64.urlsafe_encode64(bytes).delete("=")
end

def token
  @token ||= begin
    key_path, key_id, issuer = ENV.values_at("ASC_KEY_PATH", "ASC_KEY_ID", "ASC_ISSUER_ID")
    if [key_path, key_id, issuer].any? { |v| v.to_s.strip.empty? }
      fail!("App Store Connect credentials missing: set ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID " \
            "(environment 'testflight' secrets, see docs/PERSONAL_FORK.md).")
    end
    key = OpenSSL::PKey::EC.new(File.read(key_path))
    header = b64url({ alg: "ES256", kid: key_id.strip, typ: "JWT" }.to_json)
    now = Time.now.to_i
    claims = b64url({ iss: issuer.strip, iat: now, exp: now + 1100, aud: "appstoreconnect-v1" }.to_json)
    der = key.dsa_sign_asn1(OpenSSL::Digest::SHA256.digest("#{header}.#{claims}"))
    r, s = OpenSSL::ASN1.decode(der).value.map { |n| n.value.to_s(2).rjust(32, "\0")[-32, 32] }
    "#{header}.#{claims}.#{b64url(r + s)}"
  end
end

def request(method, path, body = nil)
  uri = URI(path.start_with?("http") ? path : API + path)
  req = Net::HTTP.const_get(method.capitalize).new(uri)
  req["Authorization"] = "Bearer #{token}"
  req["Content-Type"] = "application/json"
  req.body = body.to_json if body
  attempts = 0
  begin
    attempts += 1
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 60) { |http| http.request(req) }
    raise "HTTP #{res.code}" if res.code.to_i >= 500 || res.code == "429"
  rescue StandardError => e
    retry if attempts < 4 && sleep(5 * attempts)
    fail!("App Store Connect #{method} #{uri.path} failed after #{attempts} attempts: #{e.message}")
  end
  unless res.code.start_with?("2")
    fail!("App Store Connect #{method} #{uri.path} returned HTTP #{res.code}: #{res.body.to_s[0, 800]}")
  end
  res.body.to_s.empty? ? {} : JSON.parse(res.body)
end

def get_all(path)
  items = []
  while path
    page = request(:get, path)
    items.concat(page.fetch("data"))
    path = page.dig("links", "next")
  end
  items
end

def poll(what, timeout:, interval: 30)
  deadline = Time.now + timeout
  loop do
    result = yield
    return result if result
    fail!("Timed out after #{timeout / 60} min waiting for #{what}.") if Time.now > deadline
    sleep interval
  end
end

def app_id(bundle_id)
  app = request(:get, "/v1/apps?filter[bundleId]=#{bundle_id}").fetch("data").find do |a|
    a.dig("attributes", "bundleId") == bundle_id
  end
  fail!("No App Store Connect app for #{bundle_id}. Create it once (docs/PERSONAL_FORK.md, TestFlight setup).") unless app
  app["id"]
end

def next_build_number(app)
  numbers = get_all("/v1/builds?filter[app]=#{app}&limit=200&fields[builds]=version")
            .map { |b| Integer(b.dig("attributes", "version"), exception: false) }.compact
  (numbers.max || 0) + 1
end

def wait_processed(app, version, number)
  path = "/v1/builds?filter[app]=#{app}&filter[version]=#{number}" \
         "&filter[preReleaseVersion.version]=#{version}&fields[builds]=processingState"
  poll("App Store Connect to process build #{version} (#{number})", timeout: 60 * 60) do
    build = request(:get, path).fetch("data").first
    state = build&.dig("attributes", "processingState")
    puts "processing state: #{state || 'not visible yet'}"
    fail!("Build #{version} (#{number}) processing ended as #{state}.") if %w[FAILED INVALID].include?(state)
    build["id"] if state == "VALID"
  end
end

def finalize(build, what_to_test)
  # Export compliance (docs/PERSONAL_FORK.md): the app's only encryption is Apple-provided HTTPS,
  # Keychain storage and Oura BLE challenge-response authentication, which is exempt.
  request(:patch, "/v1/builds/#{build}",
          { data: { type: "builds", id: build, attributes: { usesNonExemptEncryption: false } } })
  existing = request(:get, "/v1/builds/#{build}/betaBuildLocalizations").fetch("data").first
  if existing
    request(:patch, "/v1/betaBuildLocalizations/#{existing['id']}",
            { data: { type: "betaBuildLocalizations", id: existing["id"], attributes: { whatsNew: what_to_test } } })
  else
    request(:post, "/v1/betaBuildLocalizations",
            { data: { type: "betaBuildLocalizations", attributes: { locale: "en-GB", whatsNew: what_to_test },
                      relationships: { build: { data: { type: "builds", id: build } } } } })
  end
  puts "Export compliance and What to Test set."
end

def ensure_group(app, name)
  group = get_all("/v1/apps/#{app}/betaGroups?limit=200").find do |g|
    g.dig("attributes", "isInternalGroup") && g.dig("attributes", "name") == name
  end
  group ||= request(:post, "/v1/betaGroups",
                    { data: { type: "betaGroups", attributes: { name: name, isInternalGroup: true,
                                                                hasAccessToAllBuilds: true },
                              relationships: { app: { data: { type: "apps", id: app } } } } }).fetch("data")
  unless group.dig("attributes", "hasAccessToAllBuilds")
    fail!("Internal group '#{name}' does not receive builds automatically. Enable automatic distribution in TestFlight.")
  end
  # With no testers a build stays READY_FOR_BETA_TESTING and never reaches anyone.
  if request(:get, "/v1/betaGroups/#{group['id']}/betaTesters?limit=1").fetch("data").empty?
    fail!("Internal group '#{name}' has no testers. Add yourself in App Store Connect → TestFlight → #{name}.")
  end
  puts group["id"]
end

def wait_available(build)
  poll("build #{build} to reach internal testers", timeout: 20 * 60) do
    state = request(:get, "/v1/builds/#{build}/buildBetaDetail").dig("data", "attributes", "internalBuildState")
    puts "internal build state: #{state}"
    fail!("Build #{build} is #{state}; it cannot reach internal testers.") if %w[PROCESSING_EXCEPTION EXPIRED].include?(state)
    state == "IN_BETA_TESTING"
  end
  puts "Build #{build} is available to internal TestFlight testers."
end

def expiry_check(app, min_days)
  builds = get_all("/v1/builds?filter[app]=#{app}&filter[expired]=false&filter[processingState]=VALID" \
                   "&sort=-uploadedDate&limit=1&fields[builds]=version,expirationDate,uploadedDate").first(1)
  fail!("No unexpired TestFlight build exists. Run the TestFlight workflow (docs/PERSONAL_FORK.md).") if builds.empty?
  attrs = builds.first.fetch("attributes")
  days = ((Time.parse(attrs.fetch("expirationDate")) - Time.now) / 86_400).floor
  puts "Newest build #{attrs['version']} expires in #{days} days (#{attrs['expirationDate']})."
  return if days >= min_days

  fail!("The newest TestFlight build expires in #{days} days and no newer build was published. " \
        "Check the TestFlight workflow's scheduled runs, then run it manually.")
end

command, *args = ARGV
case command
when "app-id" then puts app_id(*args)
when "next-build-number" then puts next_build_number(*args)
when "wait-processed" then puts wait_processed(*args)
when "finalize" then finalize(*args)
when "ensure-group" then ensure_group(*args)
when "wait-available" then wait_available(*args)
when "expiry-check" then expiry_check(args[0], Integer(args[1]))
else fail!("Unknown command #{command.inspect}. See the header of #{__FILE__}.")
end
