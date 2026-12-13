# Tests ios/fastlane/signing.rb, the expiry logic of the check_signing_expiry and renew_signing lanes, against a
# made-up decrypted match repo: certificates and profiles this test signs itself. Standard library and minitest
# only, so it runs with any Ruby and no bundle: `ruby ios/fastlane/test/signing_test.rb`.
require "minitest/autorun"
require "openssl"
require "tmpdir"
require "fileutils"
require_relative "../signing"

class SigningTest < Minitest::Test
  NOW = Time.utc(2027, 6, 1, 12, 0, 0)
  DAY = PillarSigning::DAY

  def setup
    @root = Dir.mktmpdir("pillar-signing-test")
    @key = OpenSSL::PKey::EC.generate("prime256v1")
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def cert(common_name, not_after)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = rand(1..(2**32))
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=#{common_name}/O=Example")
    cert.public_key = @key
    cert.not_before = NOW - (300 * DAY)
    cert.not_after = not_after
    cert.sign(@key, OpenSSL::Digest.new("SHA256"))
    cert
  end

  def write_cert(id, common_name, not_after)
    path = File.join(@root, "certs", "distribution", "#{id}.cer")
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, cert(common_name, not_after).to_der)
    path
  end

  # A profile as Apple ships it: a plist inside a CMS signature, DER-encoded.
  def write_profile(name, expires_at)
    plist = <<~PLIST
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>AppIDName</key>
        <string>Pillar</string>
        <key>ExpirationDate</key>
        <date>#{expires_at.strftime('%Y-%m-%dT%H:%M:%SZ')}</date>
        <key>Name</key>
        <string>#{name}</string>
      </dict>
      </plist>
    PLIST
    signer = cert("Example Signer", NOW + (3650 * DAY))
    cms = OpenSSL::PKCS7.sign(signer, @key, plist, [], OpenSSL::PKCS7::BINARY)
    path = File.join(@root, "profiles", "appstore", "AppStore_dev.kylejs.pillar.mobileprovision")
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, cms.to_der)
    path
  end

  def test_reads_certificates_and_profiles_soonest_first
    write_cert("CERT1", "Apple Distribution: Example Person (TEAM000000)", NOW + (200 * DAY))
    write_profile("match AppStore dev.kylejs.pillar", NOW + (20 * DAY))
    items = PillarSigning.items(@root)
    assert_equal ["match AppStore dev.kylejs.pillar", "Apple Distribution: Example Person (TEAM000000) (CERT1.cer)"],
                 items.map(&:name)
    assert_equal NOW + (20 * DAY), items.first.expires_at
    assert_equal NOW + (200 * DAY), items.last.expires_at
  end

  def test_expiring_takes_what_ends_within_the_window_and_what_has_ended
    expired = PillarSigning::Item.new("expired", NOW - DAY)
    soon = PillarSigning::Item.new("in 30 days", NOW + (30 * DAY))
    later = PillarSigning::Item.new("in 31 days", NOW + (31 * DAY))
    assert_equal %w[expired in\ 30\ days], PillarSigning.expiring([expired, soon, later], 30, now: NOW).map(&:name)
    assert_empty PillarSigning.expiring([later], 30, now: NOW)
  end

  def test_a_profile_expiring_soon_fails_the_check_even_when_the_certificate_is_fine
    write_cert("CERT1", "Apple Distribution: Example Person (TEAM000000)", NOW + (200 * DAY))
    write_profile("match AppStore dev.kylejs.pillar", NOW + (10 * DAY))
    expiring = PillarSigning.expiring(PillarSigning.items(@root), 30, now: NOW)
    assert_equal ["match AppStore dev.kylejs.pillar"], expiring.map(&:name)
  end

  def test_nothing_expiring_passes_the_check
    write_cert("CERT1", "Apple Distribution: Example Person (TEAM000000)", NOW + (200 * DAY))
    write_profile("match AppStore dev.kylejs.pillar", NOW + (200 * DAY))
    assert_empty PillarSigning.expiring(PillarSigning.items(@root), 30, now: NOW)
  end

  def test_cert_expires_within_is_what_renew_signing_treats_as_invalid
    soon = write_cert("SOON", "Apple Distribution: soon", NOW + (10 * DAY))
    later = write_cert("LATER", "Apple Distribution: later", NOW + (60 * DAY))
    assert PillarSigning.cert_expires_within?(soon, 30, now: NOW)
    refute PillarSigning.cert_expires_within?(later, 30, now: NOW)
    # With no window it is match's own test: expired or not.
    refute PillarSigning.cert_expires_within?(soon, 0, now: NOW)
  end

  def test_line_shows_the_date_and_days_left
    item = PillarSigning::Item.new("match AppStore dev.kylejs.pillar", NOW + (12 * DAY))
    assert_equal "match AppStore dev.kylejs.pillar: expires 2027-06-13 (12 days)", PillarSigning.line(item, now: NOW)
  end

  def test_a_profile_without_dates_is_an_error
    path = write_profile("x", NOW)
    signer = cert("Example Signer", NOW + DAY)
    File.binwrite(path, OpenSSL::PKCS7.sign(signer, @key, "<plist></plist>", [], OpenSSL::PKCS7::BINARY).to_der)
    assert_raises(ArgumentError) { PillarSigning.profile(path) }
  end
end
