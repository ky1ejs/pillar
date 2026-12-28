# The expiry logic behind the Fastfile's signing lanes, kept to Ruby's standard library so its tests run with any
# Ruby and no gems: `ruby ios/fastlane/test/signing_test.rb` (scripts/test-scripts runs it).
#
# A match repo, once decrypted, holds certificates as certs/<type>/<id>.cer (DER) and profiles as
# profiles/<type>/<name>.mobileprovision, or .provisionprofile for the Mac app (a CMS-signed plist). Distribution
# certificates last a year, and a profile lasts no longer than the certificate it names. The iPhone and Mac apps
# share the Apple Distribution certificate in certs/distribution; the Mac installer certificate is in
# certs/mac_installer_distribution (decision 0127).
require "openssl"
require "time"

module PillarSigning
  DAY = 24 * 60 * 60
  # The window the lanes use when no days: is given.
  DEFAULT_DAYS = 30
  DISTRIBUTION_DIR = "distribution".freeze
  INSTALLER_DIR = "mac_installer_distribution".freeze

  # One certificate or profile and when it expires. mac is true for the Mac app's own items.
  Item = Struct.new(:name, :expires_at, :mac)

  module_function

  # The certificate at path (DER, as match stores it, or PEM).
  def certificate(path)
    OpenSSL::X509::Certificate.new(File.binread(path))
  end

  # True when the certificate at path has expired or expires within days of now.
  def cert_expires_within?(path, days, now: Time.now.utc)
    certificate(path).not_after.utc <= now + (days * DAY)
  end

  # The profile's Name and ExpirationDate, read from the plist inside its CMS signature. The signature isn't
  # checked: match decrypted the file, and only the dates are read.
  def profile(path)
    cms = OpenSSL::PKCS7.new(File.binread(path))
    # verify with NOVERIFY and NOSIGS checks nothing; it only makes openssl fill in the signed content.
    cms.verify([], OpenSSL::X509::Store.new, nil, OpenSSL::PKCS7::NOVERIFY | OpenSSL::PKCS7::NOSIGS)
    plist = cms.data.to_s
    name = plist[%r{<key>Name</key>\s*<string>([^<]*)</string>}, 1]
    date = plist[%r{<key>ExpirationDate</key>\s*<date>([^<]*)</date>}, 1]
    raise ArgumentError, "#{File.basename(path)} has no Name or ExpirationDate" if name.nil? || date.nil?

    Item.new(name, Time.iso8601(date).utc, File.extname(path) == ".provisionprofile")
  end

  # Every certificate and profile under a decrypted match repo, soonest to expire first.
  def items(root)
    certs = Dir[File.join(root, "certs", "*", "*.cer")].map do |path|
      cert = certificate(path)
      common_name = cert.subject.to_a.find { |key, _, _| key == "CN" }&.at(1)
      Item.new("#{common_name} (#{File.basename(path)})", cert.not_after.utc, installer_cert?(path))
    end
    profiles = Dir[File.join(root, "profiles", "*", "*.{mobileprovision,provisionprofile}")].map { |path| profile(path) }
    (certs + profiles).sort_by(&:expires_at)
  end

  # The items that have expired or expire within days of now.
  def expiring(items, days, now: Time.now.utc)
    deadline = now + (days * DAY)
    items.select { |item| item.expires_at <= deadline }
  end

  # The lanes that renew the expiring items, in order: renew_signing for the Apple Distribution certificate and the
  # iPhone app's items, then renew_mac_signing for the Mac app's, which exist only once create_mac_signing has run.
  # days is the window the check ran with.
  def renew_lanes(expiring, days = DEFAULT_DAYS)
    lanes = []
    lanes << "renew_signing" if expiring.any? { |item| !item.mac }
    lanes << "renew_mac_signing" if expiring.any?(&:mac)
    lanes.map { |lane| lane_command(lane, days) }.join(", then ")
  end

  # One lane as the owner types it. The renewal lanes take their window from days:, so one that isn't the default
  # is passed on, or the lane would judge the certificate by 30 days and leave what the check found.
  def lane_command(lane, days)
    days == DEFAULT_DAYS ? "`bundle exec fastlane #{lane}`" : "`bundle exec fastlane #{lane} days:#{days}`"
  end

  # True for the error sigh raises, with fail_on_name_taken, when Apple already holds a profile of the name it was
  # about to make (sigh/runner.rb create_profile!, fastlane 2.243.0).
  def name_taken?(message)
    message.include?("is already taken")
  end

  # One line per item: its name, its date and the whole days left (negative once expired).
  def line(item, now: Time.now.utc)
    left = ((item.expires_at - now) / DAY).floor
    "#{item.name}: expires #{item.expires_at.strftime('%Y-%m-%d')} (#{left} days)"
  end

  # True for a certificate in the Mac installer certificate's folder, the only one renew_mac_signing may replace.
  def installer_cert?(path)
    File.basename(File.dirname(path)) == INSTALLER_DIR
  end

  # What renew_mac_signing makes match's is_cert_valid? answer: an installer certificate counts as invalid, so match
  # replaces it, once it expires within days. Any other certificate, the Apple Distribution one the iPhone app also
  # signs with, is judged by match's own test (original, a callable), so it is never replaced for expiring soon.
  def mac_cert_valid?(path, days, original, now: Time.now.utc)
    return original.call(path) unless installer_cert?(path)

    !cert_expires_within?(path, days, now: now)
  end

  # Why the Mac lanes can't go on, or nil when the Apple Distribution certificate in a decrypted match repo is fine.
  # Both Mac lanes reuse that certificate and neither may make or replace it: it is the iPhone app's too.
  def distribution_problem(root, days, now: Time.now.utc)
    paths = Dir[File.join(root, "certs", DISTRIBUTION_DIR, "*.cer")]
    if paths.empty?
      return "The match repo holds no Apple Distribution certificate. Run `bundle exec fastlane create_signing` " \
             "first: the Mac app signs with the same certificate as the iPhone app."
    end
    if paths.any? { |path| !File.exist?(path.sub(/\.cer\z/, ".p12")) }
      return "An Apple Distribution certificate in the match repo has no key (.p12) beside it, so match would make " \
             "a second certificate. Restore the key from the repo's history first."
    end
    return nil if paths.none? { |path| cert_expires_within?(path, days, now: now) }

    "The Apple Distribution certificate expires within #{days} days or has expired. Run " \
      "#{lane_command('renew_signing', days)} first, which replaces it for both apps, then run this lane again."
  end
end
