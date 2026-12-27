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

  def write_cert(id, common_name, not_after, dir: "distribution")
    path = File.join(@root, "certs", dir, "#{id}.cer")
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, cert(common_name, not_after).to_der)
    FileUtils.touch(path.sub(/\.cer\z/, ".p12")) # a stand-in: match keeps each certificate's key beside it
    path
  end

  # A profile as Apple ships it: a plist inside a CMS signature, DER-encoded.
  def write_profile(name, expires_at, file: "AppStore_dev.kylejs.pillar.mobileprovision")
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
    path = File.join(@root, "profiles", "appstore", file)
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

  MAC_PROFILE = "AppStore_dev.kylejs.pillar.provisionprofile".freeze
  MAC_PROFILE_NAME = "match AppStore dev.kylejs.pillar macos".freeze

  def write_mac_items(installer_days:, profile_days:)
    write_cert("DIST", "Apple Distribution: Example Person (TEAM000000)", NOW + (200 * DAY))
    write_cert("INST", "3rd Party Mac Developer Installer: Example Person (TEAM000000)", NOW + (installer_days * DAY),
               dir: PillarSigning::INSTALLER_DIR)
    write_profile("match AppStore dev.kylejs.pillar", NOW + (200 * DAY))
    write_profile(MAC_PROFILE_NAME, NOW + (profile_days * DAY), file: MAC_PROFILE)
  end

  def test_the_check_reports_the_mac_installer_certificate_and_profile
    write_mac_items(installer_days: 20, profile_days: 100)
    items = PillarSigning.items(@root)
    assert_equal 4, items.count
    assert_equal "3rd Party Mac Developer Installer: Example Person (TEAM000000) (INST.cer)", items.first.name
    assert_includes items.map(&:name), MAC_PROFILE_NAME
    assert_equal ["3rd Party Mac Developer Installer: Example Person (TEAM000000) (INST.cer)"],
                 PillarSigning.expiring(items, 30, now: NOW).map(&:name)
  end

  def test_a_mac_profile_expiring_soon_fails_the_check
    write_mac_items(installer_days: 200, profile_days: 5)
    assert_equal [MAC_PROFILE_NAME], PillarSigning.expiring(PillarSigning.items(@root), 30, now: NOW).map(&:name)
  end

  def test_mac_items_all_fine_pass_the_check
    write_mac_items(installer_days: 200, profile_days: 200)
    assert_empty PillarSigning.expiring(PillarSigning.items(@root), 30, now: NOW)
  end

  def test_only_the_installer_certificate_is_renewed_for_expiring_soon
    installer = write_cert("INST", "installer", NOW + (10 * DAY), dir: PillarSigning::INSTALLER_DIR)
    dist = write_cert("DIST", "dist", NOW + (10 * DAY))
    asked = []
    original = ->(path) { asked << path; true }
    refute PillarSigning.mac_cert_valid?(installer, 30, original, now: NOW)
    assert PillarSigning.mac_cert_valid?(dist, 30, original, now: NOW)
    # The distribution certificate is judged by match's own test, never by the window.
    assert_equal [dist], asked
    assert PillarSigning.mac_cert_valid?(installer, 5, original, now: NOW)
  end

  def test_the_mac_lanes_need_a_good_apple_distribution_certificate
    assert_match(/no Apple Distribution certificate/, PillarSigning.distribution_problem(@root, 30, now: NOW))
    write_cert("DIST", "dist", NOW + (10 * DAY))
    assert_match(/renew_signing/, PillarSigning.distribution_problem(@root, 30, now: NOW))
    assert_nil PillarSigning.distribution_problem(@root, 5, now: NOW)
    # An installer certificate alone is not a distribution certificate.
    FileUtils.rm_rf(File.join(@root, "certs", "distribution"))
    write_cert("INST", "installer", NOW + (200 * DAY), dir: PillarSigning::INSTALLER_DIR)
    assert_match(/no Apple Distribution certificate/, PillarSigning.distribution_problem(@root, 0, now: NOW))
  end

  def test_a_distribution_certificate_without_its_key_stops_the_mac_lanes
    cer = write_cert("DIST", "dist", NOW + (200 * DAY))
    File.delete(cer.sub(/\.cer\z/, ".p12"))
    assert_match(/no key/, PillarSigning.distribution_problem(@root, 30, now: NOW))
  end

  def test_the_failure_names_only_the_lanes_the_expiring_items_need
    write_mac_items(installer_days: 20, profile_days: 100)
    items = PillarSigning.items(@root)
    assert_equal "`bundle exec fastlane renew_mac_signing`", PillarSigning.renew_lanes(items.select(&:mac).first(1))
    assert_equal "`bundle exec fastlane renew_signing`", PillarSigning.renew_lanes(items.reject(&:mac))
    assert_equal "`bundle exec fastlane renew_signing`, then `bundle exec fastlane renew_mac_signing`",
                 PillarSigning.renew_lanes(items)
  end

  def test_the_failure_passes_on_a_window_that_is_not_the_default
    write_mac_items(installer_days: 20, profile_days: 100)
    items = PillarSigning.items(@root)
    assert_equal "`bundle exec fastlane renew_signing days:60`, then `bundle exec fastlane renew_mac_signing days:60`",
                 PillarSigning.renew_lanes(items, 60)
    assert_equal "`bundle exec fastlane renew_signing days:0`", PillarSigning.renew_lanes(items.reject(&:mac), 0)
    assert_equal "`bundle exec fastlane renew_signing`", PillarSigning.renew_lanes(items.reject(&:mac), 30)
  end

  def test_the_mac_lanes_name_renew_signing_with_the_window_they_ran_with
    write_cert("DIST", "dist", NOW + (45 * DAY))
    assert_includes PillarSigning.distribution_problem(@root, 60, now: NOW), "`bundle exec fastlane renew_signing days:60`"
    write_cert("DIST2", "dist", NOW + (10 * DAY))
    assert_includes PillarSigning.distribution_problem(@root, 30, now: NOW), "`bundle exec fastlane renew_signing` first"
  end

  def test_the_check_passes_its_window_to_the_lanes_it_names
    assert_match(/PillarSigning\.renew_lanes\(expiring, days\)/, lane_body_in_platform("check_signing_expiry"))
  end

  def test_name_taken_is_sighs_message
    assert PillarSigning.name_taken?("The name 'match AppStore dev.kylejs.pillar' is already taken, and fail_on_name_taken is true")
    refute PillarSigning.name_taken?("maximum number of certificates")
  end

  # renew_signing may not make a timestamped profile (sigh's answer to a taken name, which scripts/testflight never
  # selects): it stops, and says what to delete.
  def test_renew_signing_stops_when_the_profile_name_is_taken
    assert_match(/fail_on_name_taken: true/, fastfile[/^def ios_renew_match.*?^end$/m])
    assert_match(/force: true/, fastfile[/^def ios_renew_match.*?^end$/m])
    assert_includes lane_body_in_platform("renew_signing"), "ios_renew_match"
    refute_match(/^\s*match\(/, lane_body_in_platform("renew_signing"))
    message = fastfile[/^def ios_renew_match.*?^end$/m]
    assert_includes message, "delete that profile"
    assert_includes message, "match AppStore \#{APP_ID}"
    assert_includes message, "renew_signing"
    assert_includes message, "new certificate"
  end

  # The Fastfile can't run here, so these read it: what must hold for the Mac lanes whatever match does.
  def fastfile
    File.read(File.expand_path("../Fastfile", __dir__))
  end

  def lane_body(name)
    fastfile[/^lane :#{name} do.*?^end$/m] || flunk("lane #{name} not found")
  end

  # A lane inside `platform :ios do`, indented two spaces.
  def lane_body_in_platform(name)
    fastfile[/^  lane :#{name} do.*?^  end$/m] || flunk("lane #{name} not found")
  end

  def test_the_mac_lanes_are_owner_only_and_check_the_shared_certificate_first
    %w[create_mac_signing renew_mac_signing].each do |name|
      body = lane_body(name)
      assert_match(/owner_only!\("#{name}"\)/, body)
      assert_operator body.index("mac_distribution_cert!"), :<, body.index("mac_match")
    end
  end

  def test_the_mac_match_call_uses_the_mac_platform_and_the_installer_certificate
    call = fastfile[/^def mac_match.*?^end$/m]
    assert_match(/platform: "macos"/, call)
    assert_match(/additional_cert_types: \["mac_installer_distribution"\]/, call)
    assert_match(/type: "appstore"/, call)
    assert_match(/fail_on_name_taken: true/, call)
    refute_match(/nuke|revoke!/, call.sub(/Do not run `match nuke`[^"]*/, ""))
  end

  def test_nothing_in_the_fastfile_names_the_match_repo
    refute_match(%r{https?://|git@}, fastfile)
  end
end
